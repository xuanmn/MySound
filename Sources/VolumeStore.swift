import Foundation
import os

// =============================================================================
// MARK: - Thread-Safe Volume Store
// =============================================================================

/// `VolumeStore` provides a thread-safe, lock-protected dictionary mapping process IDs (PIDs)
/// to volume scalars (0.0...1.0), pre-mute volumes, and persisted per-bundle preferences.
///
/// Concurrency Design:
/// - In-memory state is guarded by `OSAllocatedUnfairLock` (heap-allocated stable lock address,
///   safe under Swift's Law of Exclusivity and Swift 6 strict concurrency).
/// - `UserDefaults` persistence is mirrored in memory and written outside the unfair lock on a
///   private serial queue so IPC never stalls the lock.
/// - Real-time audio threads do NOT call `VolumeStore`; they read per-tap gain atomically via `TapControl`.
final class VolumeStore: @unchecked Sendable {
    /// Shared singleton instance backed by standard UserDefaults.
    static let shared = VolumeStore()

    private struct State {
        var volumes: [pid_t: Float] = [:]
        var preMuteVolumes: [pid_t: Double] = [:]
        var persistentVolumes: [String: Double] = [:]
        var persistentPreMuteVolumes: [String: Double] = [:]
    }

    private static let userDefaultsKey = "MySound_SavedAppVolumes"
    private static let preMuteUserDefaultsKey = "MySound_SavedPreMuteVolumes"
    private let userDefaults: UserDefaults
    private let persistenceQueue = DispatchQueue(label: "com.xuanmn.mysound.volumestore.persistence")
    private let lock: OSAllocatedUnfairLock<State>

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        var initialState = State()
        if let dict = userDefaults.dictionary(forKey: Self.userDefaultsKey) {
            for (key, rawValue) in dict {
                if let val = rawValue as? Double {
                    initialState.persistentVolumes[key] = val
                } else if let num = rawValue as? NSNumber {
                    initialState.persistentVolumes[key] = num.doubleValue
                }
            }
        }
        if let preMuteDict = userDefaults.dictionary(forKey: Self.preMuteUserDefaultsKey) {
            for (key, rawValue) in preMuteDict {
                if let val = rawValue as? Double, val > 0.001 {
                    initialState.persistentPreMuteVolumes[key] = val
                } else if let num = rawValue as? NSNumber, num.doubleValue > 0.001 {
                    initialState.persistentPreMuteVolumes[key] = num.doubleValue
                }
            }
        }
        self.lock = OSAllocatedUnfairLock(initialState: initialState)
    }

    /// Returns `true` if any in-memory or persisted application volume is below unity (`< 0.999`).
    /// Allows high-frequency HAL `'piro'` listeners to skip workspace scans when all apps are at 100%.
    var hasNonUnityEntries: Bool {
        lock.withLock { state in
            state.volumes.values.contains(where: { $0 < 0.999 })
                || state.persistentVolumes.values.contains(where: { $0 < 0.999 })
        }
    }

    /// Retrieves the volume for a given PID. Defaults to 1.0 (100%) if not explicitly set.
    func get(_ pid: pid_t) -> Float {
        lock.withLock { $0.volumes[pid] ?? 1.0 }
    }

    /// Retrieves the explicitly configured in-memory volume for a given PID, or `nil` if not set.
    func getExplicit(_ pid: pid_t) -> Float? {
        lock.withLock { $0.volumes[pid] }
    }

    /// Updates the volume scalar for a given PID.
    func set(_ pid: pid_t, _ volume: Float) {
        lock.withLock { $0.volumes[pid] = volume }
    }

    /// Retrieves the last non-zero pre-mute volume for a given PID, or `nil` if none was recorded.
    func getPreMuteVolume(_ pid: pid_t) -> Double? {
        lock.withLock { $0.preMuteVolumes[pid] }
    }

    /// Stores the last non-zero pre-mute volume for a given PID so unmuting restores it across pause/resume.
    func setPreMuteVolume(_ pid: pid_t, _ volume: Double) {
        guard volume > 0.001 else { return }
        lock.withLock { $0.preMuteVolumes[pid] = volume }
    }

    /// Cleans up stored volume entry when an application terminates.
    func remove(_ pid: pid_t) {
        lock.withLock { state in
            state.volumes.removeValue(forKey: pid)
            state.preMuteVolumes.removeValue(forKey: pid)
        }
    }

    // MARK: - Persistent App Volume Storage

    /// Retrieves the saved persistent volume scalar (0.0...1.0) for a given bundle identifier.
    /// Defaults to `nil` if no preference was previously saved.
    func getPersistentVolume(for bundleID: String) -> Double? {
        lock.withLock { $0.persistentVolumes[bundleID] }
    }

    /// Saves the persistent volume scalar (0.0...1.0, including muted 0.0) for a given bundle identifier
    /// in memory and UserDefaults. `UserDefaults` writes execute outside the unfair lock on a dedicated serial queue.
    func setPersistentVolume(for bundleID: String, volume: Double) {
        let clamped = max(0.0, min(1.0, volume))
        persistenceQueue.sync {
            let snapshot: [String: Double] = lock.withLock { state in
                state.persistentVolumes[bundleID] = clamped
                return state.persistentVolumes
            }
            userDefaults.set(snapshot, forKey: Self.userDefaultsKey)
        }
    }

    /// Retrieves the saved persistent non-zero pre-mute volume for a given bundle identifier,
    /// allowing apps relaunched while muted (0.0) to restore their prior volume on unmute.
    func getPersistentPreMuteVolume(for bundleID: String) -> Double? {
        lock.withLock { $0.persistentPreMuteVolumes[bundleID] }
    }

    /// Saves the persistent non-zero pre-mute volume scalar for a given bundle identifier.
    /// Ignores muted/zero values so muting never overwrites the restoration target.
    func setPersistentPreMuteVolume(for bundleID: String, volume: Double) {
        let clamped = max(0.0, min(1.0, volume))
        guard clamped > 0.001 else { return }
        persistenceQueue.sync {
            let snapshot: [String: Double] = lock.withLock { state in
                state.persistentPreMuteVolumes[bundleID] = clamped
                return state.persistentPreMuteVolumes
            }
            userDefaults.set(snapshot, forKey: Self.preMuteUserDefaultsKey)
        }
    }
}

// =============================================================================
// MARK: - Audio Activity Tracker
// =============================================================================

/// `AudioActivityTracker` tracks the most recent timestamp at which a process produced audible sound.
/// Used to display live "waveform" badges in the UI and clean up taps for idle/terminated applications.
final class AudioActivityTracker: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [pid_t: CFAbsoluteTime]())

    /// Records that the specified process produced non-silent audio right now.
    func recordActivity(for pid: pid_t) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.withLock { $0[pid] = now }
    }

    /// Checks if a process produced audio within the specified time window (default 1.0s).
    func isAudioActive(for pid: pid_t, window: TimeInterval = 1.0) -> Bool {
        guard window >= 0 else { return false }
        let now = CFAbsoluteTimeGetCurrent()
        return lock.withLock { lastActivity in
            guard let last = lastActivity[pid] else { return false }
            return (now - last) <= window
        }
    }

    /// Removes tracking for a terminated process.
    func remove(pid: pid_t) {
        lock.withLock { _ = $0.removeValue(forKey: pid) }
    }

    /// Drops entries whose last activity is older than `age` seconds.
    /// Activity is recorded for every audio-producing PID system-wide, so without pruning
    /// the table accumulates entries for every short-lived helper process ever seen.
    func prune(olderThan age: TimeInterval) {
        let cutoff = CFAbsoluteTimeGetCurrent() - age
        lock.withLock { lastActivity in
            lastActivity = lastActivity.filter { $0.value >= cutoff }
        }
    }
}

// =============================================================================
// MARK: - Per-Tap Real-Time Control Block
// =============================================================================

/// Plain-data real-time control block allocated at a stable heap address and passed directly
/// as `inClientData` to `AudioDeviceCreateIOProcID`.
///
/// Holding only scalar/value fields (no Swift class references) lets `mySoundAudioDeviceIOProc`
/// read gain, read immutable format metadata, and publish activity timestamps with zero ARC
/// retain/release calls, zero witness-table lookups, zero allocations, and zero locks.
struct RTControlBlock {
    var gainBits: UInt32
    var lastActiveTicks: UInt64
    let format: AudioTapFormat
}

/// `TapControl` owns the heap-allocated `RTControlBlock` for a single process tap.
///
/// Memory Safety:
/// - `gainBits` and `lastActiveTicks` inside `rtBlock` are accessed strictly via C11/Clang
///   relaxed atomics (`RTAtomics.h`) through raw byte offsets, preventing compiler tearing,
///   Swift exclusivity issues, and data-race UB under `-O -whole-module-optimization`.
/// - `format` is an immutable value initialized before `AudioDeviceCreateIOProcID`.
final class TapControl: @unchecked Sendable {
    private let rtBlock = UnsafeMutablePointer<RTControlBlock>.allocate(capacity: 1)

    /// Raw pointer passed directly as `inClientData` to `AudioDeviceCreateIOProcID`.
    /// Valid for the entire lifetime of `TapControl` (extended across stop/destroy via `withExtendedLifetime`).
    var rtClientData: UnsafeMutableRawPointer {
        UnsafeMutableRawPointer(rtBlock)
    }

    /// Verified input/output Float32 buffer layout for this tap's aggregate device.
    var format: AudioTapFormat {
        rtBlock.pointee.format
    }

    private var gainBitsPointer: UnsafeMutablePointer<UInt32> {
        UnsafeMutableRawPointer(rtBlock)
            .advanced(by: MemoryLayout<RTControlBlock>.offset(of: \.gainBits)!)
            .assumingMemoryBound(to: UInt32.self)
    }

    private var lastActiveTicksPointer: UnsafeMutablePointer<UInt64> {
        UnsafeMutableRawPointer(rtBlock)
            .advanced(by: MemoryLayout<RTControlBlock>.offset(of: \.lastActiveTicks)!)
            .assumingMemoryBound(to: UInt64.self)
    }

    /// Precomputed conversion factor from `mach_absolute_time()` ticks to seconds.
    private static let ticksToSeconds: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        guard tb.denom > 0 else { return 1.0 / 1_000_000_000.0 }
        return Double(tb.numer) / (Double(tb.denom) * 1_000_000_000.0)
    }()

    init(gain: Float, format: AudioTapFormat = .defaultNonInterleavedStereo) {
        rtBlock.initialize(to: RTControlBlock(gainBits: gain.bitPattern, lastActiveTicks: 0, format: format))
        // Resolve lazy static on setup thread so RT thread never hits dispatch_once.
        _ = Self.ticksToSeconds
    }

    deinit {
        rtBlock.deinitialize(count: 1)
        rtBlock.deallocate()
    }

    /// Current linear gain (0.0...1.0). Safe to read/write atomically across threads.
    var gain: Float {
        get { Float(bitPattern: mysound_atomic_load_u32(gainBitsPointer)) }
        set { mysound_atomic_store_u32(gainBitsPointer, newValue.bitPattern) }
    }

    /// Records that the tapped process produced audible sound right now.
    /// Safe to call from any thread: single relaxed atomic store, zero locks, zero allocations.
    @inline(__always)
    func recordActivity() {
        mysound_atomic_store_u64(lastActiveTicksPointer, mach_absolute_time())
    }

    /// Checks if the process produced audio within the specified time window (in seconds).
    func isAudioActive(window: TimeInterval) -> Bool {
        guard window >= 0 else { return false }
        let last = mysound_atomic_load_u64(lastActiveTicksPointer)
        guard last > 0 else { return false }
        let now = mach_absolute_time()
        guard now >= last else { return false }
        let elapsedSeconds = Double(now - last) * Self.ticksToSeconds
        return elapsedSeconds <= window
    }
}
