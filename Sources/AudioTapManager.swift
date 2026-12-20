import Foundation
import CoreAudio
import AudioToolbox
import AppKit

// =============================================================================
// MARK: - HAL Property Helpers
// =============================================================================

/// 'piro' -> `kAudioProcessPropertyIsRunningOutput` (not exported by all SDK versions).
let kProcessIsRunningOutputSelector = AudioObjectPropertySelector(0x7069726f)

/// Builds a property address with global scope / main element defaults.
@inline(__always)
func halAddress(_ selector: AudioObjectPropertySelector,
                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
}

/// Reads the system-wide list of CoreAudio process objects. Returns an empty array on failure.
/// Slices the returned array to the actual byte count written by the HAL.
func readProcessObjectList() -> [AudioObjectID] {
    let system = AudioObjectID(kAudioObjectSystemObject)
    var address = halAddress(kAudioHardwarePropertyProcessObjectList)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
    let capacity = Int(size) / MemoryLayout<AudioObjectID>.size
    var ids = [AudioObjectID](repeating: 0, count: capacity)
    guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
    let actualCount = min(capacity, Int(size) / MemoryLayout<AudioObjectID>.size)
    return Array(ids.prefix(actualCount))
}

/// Reads the streams (`AudioStreamID`s) belonging to a CoreAudio device on the specified scope.
func readDeviceStreams(_ deviceID: AudioObjectID, scope: AudioObjectPropertyScope) -> [AudioObjectID] {
    var address = halAddress(kAudioDevicePropertyStreams, scope: scope)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
    let capacity = Int(size) / MemoryLayout<AudioObjectID>.size
    var streamIDs = [AudioObjectID](repeating: 0, count: capacity)
    guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &streamIDs) == noErr else { return [] }
    let actualCount = min(capacity, Int(size) / MemoryLayout<AudioObjectID>.size)
    return Array(streamIDs.prefix(actualCount))
}

/// Reads the number of `AudioBuffer` slots exposed by a CoreAudio device on the specified scope
/// via `kAudioDevicePropertyStreamConfiguration` (matching `inInputData` / `outOutputData` layout).
func readStreamConfigurationBufferCount(_ deviceID: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
    var address = halAddress(kAudioDevicePropertyStreamConfiguration, scope: scope)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
          Int(size) >= MemoryLayout<UInt32>.size else {
        return 0
    }
    let rawBuf = UnsafeMutableRawPointer.allocate(
        byteCount: Int(size),
        alignment: MemoryLayout<AudioBufferList>.alignment
    )
    defer { rawBuf.deallocate() }
    guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, rawBuf) == noErr else {
        return 0
    }
    return Int(rawBuf.assumingMemoryBound(to: AudioBufferList.self).pointee.mNumberBuffers)
}

/// Reads the native `AudioStreamBasicDescription` exposed by a process tap (`kAudioTapPropertyFormat`).
@available(macOS 14.2, *)
func readTapFormat(_ tapID: AudioObjectID) -> AudioStreamBasicDescription? {
    var address = halAddress(kAudioTapPropertyFormat)
    var asbd = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    guard AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd) == noErr else {
        return nil
    }
    return asbd
}

/// Disables the leading `disabledLeadingStreams` input streams (physical sub-device microphone/loopback)
/// on an aggregate device's IOProc via `kAudioDevicePropertyIOProcStreamUsage`, enabling only the
/// process tap input stream(s) so duplex output devices never activate hardware microphones or route
/// live mic input into speakers.
func configureAggregateInputStreamUsage(
    aggID: AudioObjectID,
    procID: AudioDeviceIOProcID,
    disabledLeadingStreams: Int
) -> OSStatus {
    guard disabledLeadingStreams > 0 else { return noErr }
    let aggInputStreams = readDeviceStreams(aggID, scope: kAudioDevicePropertyScopeInput)
    guard aggInputStreams.count > disabledLeadingStreams else {
        return OSStatus(kAudioHardwareBadStreamError)
    }

    var usageAddr = halAddress(kAudioDevicePropertyIOProcStreamUsage, scope: kAudioDevicePropertyScopeInput)
    let streamArrayOffset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!
    let minSize = streamArrayOffset + aggInputStreams.count * MemoryLayout<UInt32>.size
    var propSize: UInt32 = 0
    let sizeStatus = AudioObjectGetPropertyDataSize(aggID, &usageAddr, 0, nil, &propSize)
    let allocSize = max(minSize, sizeStatus == noErr ? Int(propSize) : 0)

    let rawBuf = UnsafeMutableRawPointer.allocate(
        byteCount: allocSize,
        alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment
    )
    defer { rawBuf.deallocate() }
    rawBuf.initializeMemory(as: UInt8.self, repeating: 0, count: allocSize)

    let usagePtr = rawBuf.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
    usagePtr.pointee.mIOProc = unsafeBitCast(procID, to: UnsafeMutableRawPointer.self)

    var readSize = UInt32(allocSize)
    let totalStreams: Int
    if AudioObjectGetPropertyData(aggID, &usageAddr, 0, nil, &readSize, rawBuf) == noErr,
       Int(usagePtr.pointee.mNumberStreams) > disabledLeadingStreams,
       streamArrayOffset + Int(usagePtr.pointee.mNumberStreams) * MemoryLayout<UInt32>.size <= allocSize {
        totalStreams = Int(usagePtr.pointee.mNumberStreams)
    } else {
        totalStreams = aggInputStreams.count
        usagePtr.pointee.mNumberStreams = UInt32(totalStreams)
    }

    guard totalStreams > disabledLeadingStreams else {
        return OSStatus(kAudioHardwareBadStreamError)
    }

    let flagsPtr = rawBuf.advanced(by: streamArrayOffset).assumingMemoryBound(to: UInt32.self)
    for idx in 0..<totalStreams {
        flagsPtr[idx] = (idx < disabledLeadingStreams) ? 0 : 1
    }

    let writeSize = UInt32(streamArrayOffset + totalStreams * MemoryLayout<UInt32>.size)
    return AudioObjectSetPropertyData(aggID, &usageAddr, 0, nil, writeSize, rawBuf)
}

/// Reads the PID owning a CoreAudio process object.
func readProcessPID(_ processObject: AudioObjectID) -> pid_t? {
    var address = halAddress(kAudioProcessPropertyPID)
    var pid: pid_t = 0
    var size = UInt32(MemoryLayout<pid_t>.size)
    return AudioObjectGetPropertyData(processObject, &address, 0, nil, &size, &pid) == noErr ? pid : nil
}

/// Reads the current system default output device ID.
func readDefaultOutputDeviceID() -> AudioDeviceID? {
    var address = halAddress(kAudioHardwarePropertyDefaultOutputDevice)
    var deviceID = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr else { return nil }
    return deviceID
}

/// Sets the system default output device.
func writeDefaultOutputDeviceID(_ deviceID: AudioDeviceID) -> OSStatus {
    var address = halAddress(kAudioHardwarePropertyDefaultOutputDevice)
    var id = deviceID
    return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &id)
}

/// Reads a CFString-valued property (e.g. name, UID) from a CoreAudio object.
func readStringProperty(_ objectID: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var address = halAddress(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = withUnsafeMutablePointer(to: &value) { ptr in
        AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, ptr)
    }
    guard status == noErr, let string = value?.takeRetainedValue() else { return nil }
    return string as String
}

/// Checks whether a CoreAudio object supports and allows writing to a given property address.
func isHALPropertySettable(_ objectID: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
    var addr = address
    guard AudioObjectHasProperty(objectID, &addr) else { return false }
    var settable: DarwinBoolean = false
    guard AudioObjectIsPropertySettable(objectID, &addr, &settable) == noErr else { return false }
    return settable.boolValue
}

// =============================================================================
// MARK: - System Volume State Model
// =============================================================================

/// Snapshot of the default physical output device's master volume & mute capabilities/values.
/// Keeps hardware volume scalar independent from the mute flag and reports fixed-gain devices (e.g., HDMI/optical).
struct SystemVolumeState: Equatable, Sendable {
    let volume: Float
    let isMuted: Bool
    let isVolumeSupported: Bool
    let isMuteSupported: Bool
}

// =============================================================================
// MARK: - Audio Tap Manager
// =============================================================================

/// `AudioTapManager` is the core audio engine of MySound.
///
/// Responsibilities:
/// 1. Intercepting per-app audio using macOS 14.2+ CoreAudio Process Taps (`CATapDescription`).
/// 2. Creating Aggregate Devices linking intercepted taps back to physical output devices.
/// 3. Verifying input/output Float32 PCM layouts and applying real-time SIMD DSP scaling (`AudioDSP`).
/// 4. Listening for hardware changes (default device switches, plug/unplug, sample-rate changes,
///    `coreaudiod` restarts, sleep/wake, and audio process life cycles).
/// 5. Controlling global master volume and system mute states independently.
@MainActor
class AudioTapManager: NSObject, ObservableObject {
    /// Shared singleton instance.
    static let shared = AudioTapManager()

    /// Holds the active CoreAudio resources associated with an intercepted application.
    struct TapState {
        let tapID: AudioObjectID
        let aggregateID: AudioObjectID
        let procID: AudioDeviceIOProcID
        let objectIDs: [AudioObjectID]
        let createdAt: CFAbsoluteTime
        /// Lock-free atomic gain/activity & verified buffer layout shared with the real-time IO proc.
        let control: TapControl
    }

    /// Map of active process taps keyed strictly by main GUI application PID (`mainPID`).
    @Published var activeTaps: [pid_t: TapState] = [:] {
        didSet { updateCleanupTimerState() }
    }
    /// Currently selected default output device.
    @Published var currentOutputDevice: AudioOutputDevice?
    /// List of all detected output-capable audio devices on the system.
    @Published var availableOutputDevices: [AudioOutputDevice] = []
    /// Set to `true` when `AudioHardwareCreateProcessTap` fails with a TCC / entitlement permission error;
    /// cleared automatically once a tap or permission probe succeeds.
    @Published var isPermissionDenied: Bool = false
    /// Monotonic counter incremented whenever `coreaudiod` restarts, signaling views to re-register HAL listeners.
    @Published var halGeneration: UInt64 = 0

    /// UserDefaults key for storing user's preferred output device UID.
    private let preferredOutputDeviceUIDKey = "MySoundPreferredOutputDeviceUID"

    /// Tracks known device UIDs between HAL callbacks to distinguish reconnected devices from existing devices.
    private var previousKnownDeviceUIDs: Set<String> = []

    /// Short failure backoff per `mainPID` so repeated `'piro'` notifications do not spam tap creation.
    private var tapCreationBackoff: [pid_t: CFAbsoluteTime] = [:]
    private let tapCreationBackoffInterval: TimeInterval = 5.0

    /// Debounced rebuild task for sleep/wake and hardware sample-rate changes.
    nonisolated(unsafe) private var pendingTapRebuildTask: Task<Void, Never>?
    /// Bounded retry task and tracked PIDs for taps that fail transiently during device switch,
    /// Bluetooth handshake, wake, or `coreaudiod` restart (preserved across rapid back-to-back rebuilds).
    nonisolated(unsafe) private var pendingTapRetryTask: Task<Void, Never>?
    private var pendingRetryPIDs: Set<pid_t> = []

    /// Dynamically resolved pointer to private `responsibility_get_pid_responsible_for_pid` symbol in libproc.
    /// This allows mapping sandboxed helper processes (like Chrome Helper or Safari WebContent) to their parent app.
    private nonisolated static let getResponsiblePID: (@convention(c) (pid_t) -> pid_t)? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -1), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (pid_t) -> pid_t).self)
    }()

    /// Safely resolves the LaunchServices-responsible parent PID, filtering out error returns (`-1` or `0`).
    nonisolated static func responsiblePID(for pid: pid_t) -> pid_t? {
        guard pid > 0, let resp = getResponsiblePID?(pid), resp > 0 else { return nil }
        return resp
    }

    /// Normalizes a raw `responsibility_get_pid_responsible_for_pid` return value so `-1` / `<= 0` never
    /// poisons PID matching sets or activity tracking.
    nonisolated static func sanitizedResponsiblePID(_ rawPID: pid_t?) -> pid_t? {
        guard let pid = rawPID, pid > 0 else { return nil }
        return pid
    }

    /// Lock-protected volume lookup table shared across UI and helper threads.
    let volumeStore = VolumeStore.shared
    /// Lock-protected activity tracker for visual audio waveform indicators.
    nonisolated static let activityTracker = AudioActivityTracker()

    // MARK: - Permissions

    /// Returns `true` if the CoreAudio `OSStatus` indicates missing System Audio Recording TCC
    /// permission or audio-capture entitlements.
    nonisolated static func isPermissionError(_ status: OSStatus) -> Bool {
        status == OSStatus(kAudioHardwareIllegalOperationError) // 'nope' (1852797029)
            || status == 1701737535                             // 'ent?' (missing entitlement / TCC)
            || status == -66753                                 // CoreAudio TCC capture denied
            || status == -54                                    // permErr
    }

    /// Probes whether System Audio Recording permission is now granted by creating and immediately
    /// destroying a non-muting private tap (never touches output hardware or interrupts audio).
    /// Intended for recovery checks after `isPermissionDenied` becomes `true`.
    func retryPermissionCheck() {
        guard #available(macOS 14.2, *) else { return }
        let probeDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        probeDesc.uuid = UUID()
        probeDesc.muteBehavior = .unmuted
        probeDesc.isPrivate = true

        var probeTapID: AudioObjectID = 0
        let status = AudioHardwareCreateProcessTap(probeDesc, &probeTapID)
        if status == noErr {
            _ = AudioHardwareDestroyProcessTap(probeTapID)
            isPermissionDenied = false
            tapCreationBackoff.removeAll()
            AppLogger.shared.log("System Audio Recording permission verified via probe.")
            onProcessAudioStateChanged?()
        } else if Self.isPermissionError(status) {
            isPermissionDenied = true
            AppLogger.shared.log("System Audio Recording permission probe denied (status: \(status)).")
        }
    }

    /// Opens the appropriate System Settings Privacy pane for granting System Audio Recording permissions.
    nonisolated static func openSystemAudioPermissionSettings() {
        // macOS 15+ has a dedicated "System Audio Recording Only" privacy pane
        if #available(macOS 15.0, *) {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SystemAudioRecording") {
                NSWorkspace.shared.open(url)
                return
            }
        }
        // macOS 14 groups System Audio Recording under "Screen & System Audio Recording"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Listener Addresses & Blocks
    nonisolated(unsafe) private var processListListenerAddress: AudioObjectPropertyAddress?
    nonisolated(unsafe) private var processListListenerBlock: AudioObjectPropertyListenerBlock?
    nonisolated(unsafe) private var outputDeviceListenerAddress: AudioObjectPropertyAddress?
    nonisolated(unsafe) private var outputDeviceListenerBlock: AudioObjectPropertyListenerBlock?
    nonisolated(unsafe) private var hardwareDevicesListenerAddress: AudioObjectPropertyAddress?
    nonisolated(unsafe) private var hardwareDevicesListenerBlock: AudioObjectPropertyListenerBlock?
    nonisolated(unsafe) private var serviceRestartedListenerAddress: AudioObjectPropertyAddress?
    nonisolated(unsafe) private var serviceRestartedListenerBlock: AudioObjectPropertyListenerBlock?

    /// Hardware sample-rate listener on the currently active physical output device.
    nonisolated(unsafe) private var sampleRateListenerDeviceID: AudioDeviceID = 0
    nonisolated(unsafe) private var sampleRateListenerAddress: AudioObjectPropertyAddress?
    nonisolated(unsafe) private var sampleRateListenerBlock: AudioObjectPropertyListenerBlock?

    /// Sleep/wake notification observer token.
    nonisolated(unsafe) private var wakeObserver: NSObjectProtocol?

    /// Active process AudioObjectIDs currently monitored for output state changes ('piro').
    nonisolated(unsafe) private var monitoredProcessIDs: Set<AudioObjectID> = []
    nonisolated(unsafe) private var processOutputListenerBlock: AudioObjectPropertyListenerBlock?

    /// Callback invoked when any application starts or stops producing sound.
    var onProcessAudioStateChanged: (@MainActor () -> Void)?

    nonisolated(unsafe) private var cleanupTimer: Timer?

    override init() {
        super.init()
        refreshOutputDevices()
        setupProcessListListener()
        setupHardwareListeners()
        setupWakeObserver()
    }

    // MARK: - Periodic Cleanup

    /// Seconds of silence after which an idle tap is torn down.
    /// Long enough to survive pause/resume without rebuilding the aggregate device,
    /// short enough that a silent tap doesn't keep the output hardware awake indefinitely.
    private let idleTapTeardownWindow: TimeInterval = 30.0

    /// Runs the cleanup timer only while taps exist, so an idle app has zero periodic wakeups.
    private func updateCleanupTimerState() {
        if activeTaps.isEmpty {
            cleanupTimer?.invalidate()
            cleanupTimer = nil
        } else if cleanupTimer == nil {
            let timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.cleanupInactiveTaps()
                }
            }
            timer.tolerance = 2.0
            cleanupTimer = timer
        }
    }

    /// Evaluates active taps (keyed by `mainPID`) and tears down any whose apps are closed,
    /// inactive, or restored to 100% volume. Preserves in-memory volume whenever the main app
    /// is still running (even if a transient helper process exited).
    func cleanupInactiveTaps() {
        let now = CFAbsoluteTimeGetCurrent()
        let currentActivePIDs = Array(activeTaps.keys)
        for mainPID in currentActivePIDs {
            guard let state = activeTaps[mainPID] else { continue }

            // Give newly created taps a 5-second grace period before cleanup can touch them.
            if now - state.createdAt < 5.0 { continue }

            let isAppRunning = NSRunningApplication(processIdentifier: mainPID) != nil
                || (kill(mainPID, 0) == 0 || errno == EPERM)
            let isStreamRunning = state.objectIDs.contains { Self.isProcessRunningOutput($0) }
            let isAudioActive = state.control.isAudioActive(window: idleTapTeardownWindow) || isStreamRunning
            let vol = volumeStore.get(mainPID)
            let isMuted = vol <= 0.001
            let isAtUnity = vol >= 0.999

            if !isAppRunning || (!isAudioActive && !isMuted) || isAtUnity {
                removeTap(for: mainPID, keepVolume: isAppRunning)
            }
        }
    }

    // MARK: - Process Responsibility Resolution

    /// Maps a given PID (which might be a helper sub-process) to its main top-level GUI application PID.
    ///
    /// Multi-process apps like Google Chrome, Discord, Spotify, or games launched from Terminal/Steam play
    /// sound from helper processes. Resolution checks bundle-path containment (disambiguating multi-instance
    /// apps via `ppid`/`responsiblePID`) and the POSIX parent chain BEFORE LaunchServices `responsiblePID`,
    /// preventing a launcher (Terminal/IDE/Steam) from hijacking a child GUI app's helpers.
    func getMainAppPID(for targetPID: pid_t) -> pid_t {
        guard targetPID > 0 else { return targetPID }
        // Fast path: direct regular application match without scanning all running apps
        if let app = NSRunningApplication(processIdentifier: targetPID), app.activationPolicy == .regular {
            return targetPID
        }
        return Self.resolveMainAppPID(for: targetPID, using: ProcessOwnershipSnapshot())
    }

    /// Resolves a PID to its canonical owning `.regular` GUI application PID using a pre-built snapshot.
    private nonisolated static func resolveMainAppPID(
        for targetPID: pid_t,
        using snapshot: ProcessOwnershipSnapshot
    ) -> pid_t {
        guard targetPID > 0 else { return targetPID }
        if snapshot.regularAppPIDs.contains(targetPID) {
            return targetPID
        }
        let procPath = getPath(for: targetPID)
        let ownership = resolveProcessOwnership(for: targetPID, procPath: procPath, snapshot: snapshot)
        if let owner = resolveOwnerRegularPID(
            processPID: targetPID,
            processIsRegular: false,
            bundleOwnerRegularPID: ownership.bundleOwner,
            ancestorRegularPID: ownership.ancestorOwner,
            rawProcessResponsiblePID: ownership.rawRespPID,
            responsibleAppIsRegular: ownership.respIsRegular
        ) {
            return owner
        }
        return targetPID
    }

    // MARK: - CoreAudio HAL Event Listeners

    /// Registers a listener for system-wide process list changes (`kAudioHardwarePropertyProcessObjectList`).
    private func setupProcessListListener() {
        if var oldAddr = processListListenerAddress, let oldBlock = processListListenerBlock {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &oldAddr, DispatchQueue.main, oldBlock)
            processListListenerAddress = nil
            processListListenerBlock = nil
        }

        var address = halAddress(kAudioHardwarePropertyProcessObjectList)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.syncMonitoredProcessObjects()
                self.refreshActiveTaps()
                self.onProcessAudioStateChanged?()
            }
        }
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, block)
        processListListenerAddress = address
        processListListenerBlock = block

        syncMonitoredProcessObjects()
    }

    /// Immediately restores taps for any outputting CoreAudio process objects whose owning app
    /// has a saved non-unity (or muted) volume, without waiting for UI debounce timers.
    /// Hoists the workspace snapshot once per pass and short-circuits when all apps are at 100%.
    private func restoreSavedTapsForRunningProcesses<S: Sequence>(_ processObjectIDs: S) where S.Element == AudioObjectID {
        guard !isPermissionDenied, volumeStore.hasNonUnityEntries else { return }

        var candidatePIDs: [pid_t] = []
        var seenRawPIDs = Set<pid_t>()
        for procObjID in processObjectIDs where Self.isProcessRunningOutput(procObjID) {
            guard let pid = readProcessPID(procObjID), pid > 0, seenRawPIDs.insert(pid).inserted else { continue }
            candidatePIDs.append(pid)
        }
        guard !candidatePIDs.isEmpty else { return }

        let snapshot = ProcessOwnershipSnapshot()
        let now = CFAbsoluteTimeGetCurrent()
        var seenMainPIDs = Set<pid_t>()
        var failedPIDs: [pid_t] = []

        for pid in candidatePIDs {
            let mainPID = Self.resolveMainAppPID(for: pid, using: snapshot)
            guard seenMainPIDs.insert(mainPID).inserted else { continue }
            guard activeTaps[mainPID] == nil else { continue }
            if let lastFailure = tapCreationBackoff[mainPID],
               (now - lastFailure) < tapCreationBackoffInterval {
                continue
            }
            let savedVolume: Float?
            if let inMemory = volumeStore.getExplicit(mainPID) {
                savedVolume = inMemory
            } else if let bundleID = snapshot.runningAppIndex[mainPID]?.bundleIdentifier,
                      let persisted = volumeStore.getPersistentVolume(for: bundleID) {
                savedVolume = Float(persisted)
            } else {
                savedVolume = nil
            }
            if let vol = savedVolume, vol < 0.999 {
                ensureTapCreated(for: mainPID, initialVolume: vol)
                if activeTaps[mainPID] == nil && !isPermissionDenied {
                    failedPIDs.append(mainPID)
                }
            }
        }
        if !failedPIDs.isEmpty {
            scheduleTapCreationRetry(for: failedPIDs)
        }
    }

    /// Synchronizes listeners for 'piro' (running output) on all CoreAudio HAL process objects.
    private func syncMonitoredProcessObjects() {
        let currentProcessIDs = readProcessObjectList()
        let currentSet = Set(currentProcessIDs)
        let newlyAdded = currentSet.subtracting(monitoredProcessIDs)
        let removed = monitoredProcessIDs.subtracting(currentSet)

        var piroAddr = halAddress(kProcessIsRunningOutputSelector)

        if processOutputListenerBlock == nil {
            processOutputListenerBlock = { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.restoreSavedTapsForRunningProcesses(self.monitoredProcessIDs)
                    self.onProcessAudioStateChanged?()
                }
            }
        }

        guard let block = processOutputListenerBlock else { return }

        // Remove listeners from defunct process objects
        for id in removed {
            AudioObjectRemovePropertyListenerBlock(id, &piroAddr, DispatchQueue.main, block)
            monitoredProcessIDs.remove(id)
        }

        // Add listeners to new process objects
        var registeredNewlyAdded: [AudioObjectID] = []
        for id in newlyAdded {
            if AudioObjectAddPropertyListenerBlock(id, &piroAddr, DispatchQueue.main, block) == noErr {
                monitoredProcessIDs.insert(id)
                registeredNewlyAdded.append(id)
            }
        }

        // Immediately tap newly registered processes that are already outputting (e.g., after relaunch or coreaudiod restart)
        if !registeredNewlyAdded.isEmpty {
            restoreSavedTapsForRunningProcesses(registeredNewlyAdded)
        }
    }

    /// Registers listeners for default output device changes, device plug/unplug events,
    /// and `coreaudiod` service restarts (`kAudioHardwarePropertyServiceRestarted`).
    private func setupHardwareListeners() {
        let system = AudioObjectID(kAudioObjectSystemObject)

        if var oldAddr = outputDeviceListenerAddress, let oldBlock = outputDeviceListenerBlock {
            AudioObjectRemovePropertyListenerBlock(system, &oldAddr, DispatchQueue.main, oldBlock)
        }
        if var oldAddr = hardwareDevicesListenerAddress, let oldBlock = hardwareDevicesListenerBlock {
            AudioObjectRemovePropertyListenerBlock(system, &oldAddr, DispatchQueue.main, oldBlock)
        }
        if var oldAddr = serviceRestartedListenerAddress, let oldBlock = serviceRestartedListenerBlock {
            AudioObjectRemovePropertyListenerBlock(system, &oldAddr, DispatchQueue.main, oldBlock)
        }

        // Default output device change listener
        var defaultDevAddr = halAddress(kAudioHardwarePropertyDefaultOutputDevice)
        let outputBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refreshOutputDevices()
            }
        }
        AudioObjectAddPropertyListenerBlock(system, &defaultDevAddr, DispatchQueue.main, outputBlock)
        outputDeviceListenerAddress = defaultDevAddr
        outputDeviceListenerBlock = outputBlock

        // Hardware device list change listener (e.g. connecting headphones or DAC)
        var devicesAddr = halAddress(kAudioHardwarePropertyDevices)
        let devicesBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refreshOutputDevices()
            }
        }
        AudioObjectAddPropertyListenerBlock(system, &devicesAddr, DispatchQueue.main, devicesBlock)
        hardwareDevicesListenerAddress = devicesAddr
        hardwareDevicesListenerBlock = devicesBlock

        // coreaudiod restart listener ('srst')
        var restartedAddr = halAddress(kAudioHardwarePropertyServiceRestarted)
        let restartedBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.handleCoreAudioServiceRestart()
            }
        }
        AudioObjectAddPropertyListenerBlock(system, &restartedAddr, DispatchQueue.main, restartedBlock)
        serviceRestartedListenerAddress = restartedAddr
        serviceRestartedListenerBlock = restartedBlock
    }

    /// Observes system wake events so aggregate devices halted across sleep/wake are cleanly rebuilt.
    private func setupWakeObserver() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                AppLogger.shared.log("System woke from sleep — refreshing output devices and rebuilding active taps.")
                self?.scheduleTapRebuild(delayMs: 500, refreshDevices: true)
            }
        }
    }

    /// Registers a nominal sample-rate listener on the currently active physical output device.
    /// Rebuilds active aggregate taps when Bluetooth/USB devices switch sample rates (e.g. AirPods A2DP <-> HFP).
    private func updateSampleRateListener(for deviceID: AudioDeviceID?) {
        if sampleRateListenerDeviceID != 0,
           var oldAddr = sampleRateListenerAddress,
           let oldBlock = sampleRateListenerBlock {
            AudioObjectRemovePropertyListenerBlock(sampleRateListenerDeviceID, &oldAddr, DispatchQueue.main, oldBlock)
        }
        sampleRateListenerDeviceID = 0
        sampleRateListenerAddress = nil
        sampleRateListenerBlock = nil

        guard let deviceID = deviceID, deviceID != 0 else { return }

        var addr = halAddress(kAudioDevicePropertyNominalSampleRate, scope: kAudioObjectPropertyScopeGlobal)
        if !AudioObjectHasProperty(deviceID, &addr) {
            addr = halAddress(kAudioDevicePropertyNominalSampleRate, scope: kAudioDevicePropertyScopeOutput)
        }
        guard AudioObjectHasProperty(deviceID, &addr) else { return }

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self = self, !self.activeTaps.isEmpty || !self.pendingRetryPIDs.isEmpty else { return }
                AppLogger.shared.log("Output device nominal sample rate changed — scheduling tap rebuild.")
                self.scheduleTapRebuild(delayMs: 150, refreshDevices: false)
            }
        }
        if AudioObjectAddPropertyListenerBlock(deviceID, &addr, DispatchQueue.main, block) == noErr {
            sampleRateListenerDeviceID = deviceID
            sampleRateListenerAddress = addr
            sampleRateListenerBlock = block
        }
    }

    /// Coalesces wake / sample-rate tap rebuilds to avoid redundant teardown/recreation storms.
    private func scheduleTapRebuild(delayMs: Int, refreshDevices: Bool) {
        pendingTapRebuildTask?.cancel()
        pendingTapRebuildTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, let self = self else { return }
            var alreadyRecreated = false
            if refreshDevices {
                alreadyRecreated = self.refreshOutputDevices()
            }
            // If refreshOutputDevices() already recreated taps (UID or AudioDeviceID changed), don't rebuild twice.
            if !alreadyRecreated && (!self.activeTaps.isEmpty || !self.pendingRetryPIDs.isEmpty) {
                self.recreateAllTaps()
            }
        }
    }

    /// Schedules bounded retries when tap recreation fails transiently (e.g., during Bluetooth A2DP
    /// handshake, USB DAC wake re-enumeration, or `coreaudiod` restart), so muted/attenuated apps
    /// do not permanently lose volume control while the popover is closed.
    private func scheduleTapCreationRetry(for pids: [pid_t]) {
        guard !pids.isEmpty, !isPermissionDenied else { return }
        pendingRetryPIDs.formUnion(pids)
        pendingTapRetryTask?.cancel()
        pendingTapRetryTask = Task { @MainActor [weak self] in
            for delayMs in [500, 1500, 3000] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled, let self = self else { return }
                if self.isPermissionDenied {
                    self.pendingRetryPIDs.removeAll()
                    return
                }

                let candidates = Array(self.pendingRetryPIDs)
                var stillFailed = Set<pid_t>()
                for pid in candidates {
                    guard self.activeTaps[pid] == nil else { continue }
                    guard self.volumeStore.get(pid) < 0.999 else { continue }
                    let isRunning = NSRunningApplication(processIdentifier: pid) != nil
                        || (kill(pid, 0) == 0 || errno == EPERM)
                    guard isRunning else { continue }

                    self.tapCreationBackoff.removeValue(forKey: pid)
                    self.createTap(for: pid)
                    if self.isPermissionDenied {
                        self.pendingRetryPIDs.removeAll()
                        return
                    }
                    if self.activeTaps[pid] == nil {
                        stillFailed.insert(pid)
                    }
                }
                self.pendingRetryPIDs = stillFailed
                if stillFailed.isEmpty { return }
            }
            self?.pendingRetryPIDs.removeAll()
        }
    }

    /// Re-initializes HAL listeners and rebuilds active taps after `coreaudiod` restarts.
    private func handleCoreAudioServiceRestart() {
        AppLogger.shared.log("coreaudiod restarted — re-registering HAL listeners and rebuilding taps.")
        pendingTapRebuildTask?.cancel()
        pendingTapRetryTask?.cancel()
        let previouslyTappedPIDs = Array(Set(activeTaps.keys).union(pendingRetryPIDs))
        pendingRetryPIDs.removeAll()
        // Old HAL object IDs are invalidated across a coreaudiod restart.
        for pid in previouslyTappedPIDs {
            removeTap(for: pid, keepVolume: true)
        }
        monitoredProcessIDs.removeAll()
        sampleRateListenerDeviceID = 0
        sampleRateListenerAddress = nil
        sampleRateListenerBlock = nil
        tapCreationBackoff.removeAll()

        refreshOutputDevices()
        setupProcessListListener()
        setupHardwareListeners()
        halGeneration &+= 1

        var failedPIDs: [pid_t] = []
        for pid in previouslyTappedPIDs {
            if volumeStore.get(pid) < 0.999 && activeTaps[pid] == nil {
                createTap(for: pid)
                if activeTaps[pid] == nil && !isPermissionDenied {
                    failedPIDs.append(pid)
                }
            }
        }
        if !failedPIDs.isEmpty {
            scheduleTapCreationRetry(for: failedPIDs)
        }
        onProcessAudioStateChanged?()
    }

    /// Refreshes available output devices and recreates taps if the active output device changed.
    /// - Returns: `true` if `recreateAllTaps()` was invoked during this refresh.
    @discardableResult
    func refreshOutputDevices() -> Bool {
        let devices = getAvailableOutputDevices()
        let currentUIDs = Set(devices.map { $0.uid })
        let newlyConnectedUIDs = previousKnownDeviceUIDs.isEmpty ? [] : currentUIDs.subtracting(previousKnownDeviceUIDs)
        previousKnownDeviceUIDs = currentUIDs

        var current = getDefaultOutputDeviceFromList(devices)

        // Auto-restore preferred device ONLY if it was disconnected and just reconnected
        if let preferredUID = UserDefaults.standard.string(forKey: preferredOutputDeviceUIDKey),
           newlyConnectedUIDs.contains(preferredUID),
           let preferredDevice = devices.first(where: { $0.uid == preferredUID }),
           current?.uid != preferredUID {
            if writeDefaultOutputDeviceID(preferredDevice.id) == noErr {
                current = preferredDevice
                resetSystemVolumeCache()
                AppLogger.shared.log("Auto-restored newly reconnected preferred output device: \(preferredDevice.name) (\(preferredUID))")
            }
        }

        let deviceChanged = self.currentOutputDevice?.uid != current?.uid
        let deviceIDChanged = self.currentOutputDevice?.id != current?.id
        if deviceChanged || deviceIDChanged {
            resetSystemVolumeCache()
        }
        self.availableOutputDevices = devices
        self.currentOutputDevice = current

        if deviceIDChanged || sampleRateListenerDeviceID != (current?.id ?? 0) {
            updateSampleRateListener(for: current?.id)
        }

        // If the current device is present, record it as user's active preference
        // (unless the preferred device is merely disconnected)
        if let currentUID = current?.uid {
            if let preferredUID = UserDefaults.standard.string(forKey: preferredOutputDeviceUIDKey) {
                if currentUIDs.contains(preferredUID) {
                    UserDefaults.standard.set(currentUID, forKey: preferredOutputDeviceUIDKey)
                }
            } else {
                UserDefaults.standard.set(currentUID, forKey: preferredOutputDeviceUIDKey)
            }
        }

        if (deviceChanged || deviceIDChanged) && current != nil && (!activeTaps.isEmpty || !pendingRetryPIDs.isEmpty) {
            // Re-bind all active taps (and any pending transient retries) to the new physical output device
            recreateAllTaps()
            return true
        }
        return false
    }

    /// Destroys and recreates all process taps (e.g. when switching from Speakers to Headphones).
    func recreateAllTaps() {
        pendingTapRetryTask?.cancel()
        let currentPIDs = Array(Set(activeTaps.keys).union(pendingRetryPIDs))
        pendingRetryPIDs.removeAll()
        for pid in currentPIDs {
            removeTap(for: pid, keepVolume: true)
        }
        var failedPIDs: [pid_t] = []
        for pid in currentPIDs {
            if volumeStore.get(pid) < 0.999 {
                tapCreationBackoff.removeValue(forKey: pid)
                createTap(for: pid)
                if activeTaps[pid] == nil && !isPermissionDenied {
                    failedPIDs.append(pid)
                }
            }
        }
        if !failedPIDs.isEmpty {
            scheduleTapCreationRetry(for: failedPIDs)
        }
    }

    /// Pure predicate deciding whether an active tap must be rebuilt for an updated set of
    /// process `AudioObjectID`s. Only returns `true` when at least one NEW object ID appeared;
    /// shrinking sets (e.g., closing one browser tab) do not disrupt remaining active streams.
    nonisolated static func shouldRecreateTapForObjectIDChange(
        existingObjectIDs: [AudioObjectID],
        currentObjectIDs: [AudioObjectID]
    ) -> Bool {
        guard !currentObjectIDs.isEmpty else { return false }
        return !Set(currentObjectIDs).isSubset(of: Set(existingObjectIDs))
    }

    /// Checks active taps to see if newly spawned audio processes belong to an already-tapped app.
    private func refreshActiveTaps() {
        let currentPIDs = Array(activeTaps.keys)
        var failedPIDs: [pid_t] = []
        for mainPID in currentPIDs {
            guard let state = activeTaps[mainPID] else { continue }
            let currentObjectIDs = getAudioObjectIDs(for: mainPID)
            if Self.shouldRecreateTapForObjectIDChange(
                existingObjectIDs: state.objectIDs,
                currentObjectIDs: currentObjectIDs
            ) {
                removeTap(for: mainPID, keepVolume: true)
                tapCreationBackoff.removeValue(forKey: mainPID)
                createTap(for: mainPID)
                if activeTaps[mainPID] == nil && !isPermissionDenied {
                    failedPIDs.append(mainPID)
                }
            }
        }
        if !failedPIDs.isEmpty {
            scheduleTapCreationRetry(for: failedPIDs)
        }
    }

    // MARK: - Tap & Volume Management

    /// Ensures a tap is created for a given PID if not already established, optionally applying an initial volume.
    func ensureTapCreated(for targetPID: pid_t, initialVolume: Float? = nil) {
        let mainPID = getMainAppPID(for: targetPID)
        if let initialVolume = initialVolume {
            volumeStore.set(mainPID, initialVolume)
        }
        let effectiveVol = volumeStore.get(mainPID)
        if effectiveVol >= 0.999 {
            // Unity gain: keep native audio path
            return
        }
        if activeTaps[mainPID] == nil {
            createTap(for: mainPID)
        } else {
            syncTapGain(mainPID: mainPID)
        }
    }

    /// Updates the volume multiplier (0.0...1.0) for a target application PID.
    func setVolume(for targetPID: pid_t, volume: Float) {
        let mainPID = getMainAppPID(for: targetPID)
        // Explicit user interaction resets any prior tap-creation failure backoff.
        tapCreationBackoff.removeValue(forKey: mainPID)
        volumeStore.set(mainPID, volume)

        if volume >= 0.999 {
            // If restored to 100%, tear down any active tap to return to native zero-latency output
            // while keeping pre-mute state intact until app termination.
            if activeTaps[mainPID] != nil {
                removeTap(for: mainPID, keepVolume: true)
            }
            return
        }

        if activeTaps[mainPID] == nil {
            createTap(for: mainPID)
        } else {
            syncTapGain(mainPID: mainPID)
        }
    }

    /// Pushes the current stored volume into the tap's real-time atomic control block.
    private func syncTapGain(mainPID: pid_t) {
        guard let state = activeTaps[mainPID] else { return }
        state.control.gain = volumeStore.get(mainPID)
    }

    // MARK: - Stream Format Inspection & Verification

    /// Reads the virtual `AudioStreamBasicDescription` for a specific `AudioStreamID`, or for a
    /// device on the specified scope when `streamID` is nil.
    private func readStreamFormat(
        deviceID: AudioObjectID,
        scope: AudioObjectPropertyScope,
        streamID explicitStreamID: AudioObjectID? = nil
    ) -> (streamID: AudioObjectID?, asbd: AudioStreamBasicDescription)? {
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)

        if let streamID = explicitStreamID {
            var streamAddr = halAddress(kAudioStreamPropertyVirtualFormat)
            if AudioObjectGetPropertyData(streamID, &streamAddr, 0, nil, &size, &asbd) == noErr {
                return (streamID, asbd)
            }
            return nil
        }

        let streams = readDeviceStreams(deviceID, scope: scope)
        if let streamID = streams.first {
            var streamAddr = halAddress(kAudioStreamPropertyVirtualFormat)
            if AudioObjectGetPropertyData(streamID, &streamAddr, 0, nil, &size, &asbd) == noErr {
                return (streamID, asbd)
            }
        }

        var devStreamFmtAddr = halAddress(kAudioDevicePropertyStreamFormat, scope: scope)
        size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        if AudioObjectGetPropertyData(deviceID, &devStreamFmtAddr, 0, nil, &size, &asbd) == noErr {
            return (streams.first, asbd)
        }

        var devVirtFmtAddr = halAddress(kAudioStreamPropertyVirtualFormat, scope: scope)
        size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        if AudioObjectGetPropertyData(deviceID, &devVirtFmtAddr, 0, nil, &size, &asbd) == noErr {
            return (streams.first, asbd)
        }

        return nil
    }

    /// Attempts to switch a non-Float32 stream to 32-bit Float Linear PCM while preserving its
    /// sample rate, channel count, and interleaving mode.
    private func ensureFloat32VirtualFormat(
        deviceID: AudioObjectID,
        scope: AudioObjectPropertyScope,
        streamID explicitStreamID: AudioObjectID? = nil
    ) -> AudioStreamBasicDescription? {
        guard let initial = readStreamFormat(deviceID: deviceID, scope: scope, streamID: explicitStreamID) else {
            return nil
        }
        if AudioStreamLayout.isFloat32LinearPCM(initial.asbd) {
            return initial.asbd
        }

        let channels = max(UInt32(1), initial.asbd.mChannelsPerFrame)
        let isNonInterleaved = (initial.asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let bytesPerFrame: UInt32 = isNonInterleaved ? 4 : (4 * channels)
        var targetFormat = AudioStreamBasicDescription(
            mSampleRate: initial.asbd.mSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | (isNonInterleaved ? kAudioFormatFlagIsNonInterleaved : 0),
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)

        if let streamID = initial.streamID {
            var streamAddr = halAddress(kAudioStreamPropertyVirtualFormat)
            _ = AudioObjectSetPropertyData(streamID, &streamAddr, 0, nil, size, &targetFormat)
        } else {
            var devAddr = halAddress(kAudioStreamPropertyVirtualFormat, scope: scope)
            _ = AudioObjectSetPropertyData(deviceID, &devAddr, 0, nil, size, &targetFormat)
        }

        guard let verified = readStreamFormat(deviceID: deviceID, scope: scope, streamID: explicitStreamID),
              AudioStreamLayout.isFloat32LinearPCM(verified.asbd) else {
            return nil
        }
        return verified.asbd
    }

    /// Resolves and validates both input (tap) and output (hardware) virtual stream formats on
    /// an aggregate device, skipping any leading sub-device microphone/loopback streams on duplex devices.
    /// Returns `nil` if either side is not verified 32-bit Float Linear PCM or if buffer layout is invalid.
    @available(macOS 14.2, *)
    private func resolveAggregateTapFormat(
        aggID: AudioObjectID,
        tapID: AudioObjectID,
        subDeviceInputStreamCount: Int,
        subDeviceInputBufferCount: Int
    ) -> AudioTapFormat? {
        let aggInputStreams = readDeviceStreams(aggID, scope: kAudioDevicePropertyScopeInput)
        let aggInputBufferCount = readStreamConfigurationBufferCount(aggID, scope: kAudioDevicePropertyScopeInput)

        if subDeviceInputStreamCount > 0 || subDeviceInputBufferCount > 0 {
            guard subDeviceInputBufferCount > 0, aggInputBufferCount > subDeviceInputBufferCount else {
                AppLogger.shared.log("Aborting duplex tap: invalid input buffer layout (subDeviceStreams=\(subDeviceInputStreamCount), subDeviceBuffers=\(subDeviceInputBufferCount), aggBuffers=\(aggInputBufferCount)).")
                return nil
            }
        }

        let inASBD: AudioStreamBasicDescription
        if aggInputStreams.count > subDeviceInputStreamCount {
            let tapStreamID = aggInputStreams[subDeviceInputStreamCount]
            if let streamASBD = ensureFloat32VirtualFormat(
                deviceID: aggID,
                scope: kAudioDevicePropertyScopeInput,
                streamID: tapStreamID
            ) {
                inASBD = streamASBD
            } else if let tapPropASBD = readTapFormat(tapID), AudioStreamLayout.isFloat32LinearPCM(tapPropASBD) {
                inASBD = tapPropASBD
            } else {
                AppLogger.shared.log("Aborting tap: aggregate tap input stream (aggID \(aggID), stream \(tapStreamID)) is not 32-bit Float Linear PCM.")
                return nil
            }
        } else if subDeviceInputStreamCount == 0,
                  let fallbackASBD = ensureFloat32VirtualFormat(deviceID: aggID, scope: kAudioDevicePropertyScopeInput) {
            inASBD = fallbackASBD
        } else if let tapPropASBD = readTapFormat(tapID), AudioStreamLayout.isFloat32LinearPCM(tapPropASBD) {
            inASBD = tapPropASBD
        } else {
            AppLogger.shared.log("Aborting tap: aggregate input stream (aggID \(aggID)) is not 32-bit Float Linear PCM.")
            return nil
        }

        guard let outASBD = ensureFloat32VirtualFormat(deviceID: aggID, scope: kAudioDevicePropertyScopeOutput) else {
            AppLogger.shared.log("Aborting tap: aggregate output stream (aggID \(aggID)) is not 32-bit Float Linear PCM.")
            return nil
        }
        return AudioTapFormat(
            input: AudioStreamLayout(asbd: inASBD),
            output: AudioStreamLayout(asbd: outASBD),
            inputBufferOffset: subDeviceInputBufferCount
        )
    }

    // MARK: - Tap Creation Engine

    /// Creates and activates a Process Tap + Aggregate Device pipeline for the target application.
    ///
    /// Pipeline Architecture:
    /// 1. `CATapDescription`: Identifies the target process's AudioObjectIDs and sets mute behavior.
    /// 2. `AudioHardwareCreateProcessTap`: Hooks into the CoreAudio HAL server.
    /// 3. `AudioHardwareCreateAggregateDevice`: Creates a virtual output device linking the tap input
    ///    to the physical output device with clock sync and drift compensation.
    /// 4. Format inspection: Verifies both tap input and hardware output streams are 32-bit Float Linear PCM,
    ///    computes the sub-device input buffer offset for duplex devices, and disables sub-device input streams
    ///    on the IOProc via `kAudioDevicePropertyIOProcStreamUsage`.
    /// 5. `AudioDeviceCreateIOProcID` (C function pointer) + `AudioDeviceStart`: Runs lock-free real-time DSP.
    private func createTap(for targetPID: pid_t) {
        guard #available(macOS 14.2, *) else {
            AppLogger.shared.log("Process taps require macOS 14.2 or later.")
            return
        }
        let mainPID = getMainAppPID(for: targetPID)
        if activeTaps[mainPID] != nil { return }
        if let lastFailure = tapCreationBackoff[mainPID],
           (CFAbsoluteTimeGetCurrent() - lastFailure) < tapCreationBackoffInterval {
            return
        }

        guard let outputDeviceID = readDefaultOutputDeviceID(),
              let outputDeviceUID = readStringProperty(outputDeviceID, kAudioDevicePropertyDeviceUID) else {
            AppLogger.shared.log("Could not get default output device UID for PID \(mainPID)")
            return
        }

        // Measure any hardware input streams on the physical output device (duplex USB headsets/interfaces,
        // Bluetooth HFP, BlackHole) so we disable them on the IOProc and slice inInputData past them.
        let subDeviceInputStreamCount = readDeviceStreams(outputDeviceID, scope: kAudioDevicePropertyScopeInput).count
        let subDeviceInputBufferCount = subDeviceInputStreamCount > 0
            ? readStreamConfigurationBufferCount(outputDeviceID, scope: kAudioDevicePropertyScopeInput)
            : 0

        let objectIDs = getAudioObjectIDs(for: mainPID)
        AppLogger.shared.log("createTap for main PID \(mainPID) -> found \(objectIDs.count) AudioObjectIDs")
        guard !objectIDs.isEmpty else {
            AppLogger.shared.log("No AudioObjectIDs found for main PID \(mainPID). Tap creation skipped.")
            return
        }

        // Prevent duplicate tap creation on object IDs already being processed
        let allTappedObjectIDs = Set(activeTaps.values.flatMap { $0.objectIDs })
        if !Set(objectIDs).isDisjoint(with: allTappedObjectIDs) {
            AppLogger.shared.log("Skipping tap for main PID \(mainPID) - objectIDs already tapped.")
            return
        }

        let tapDescription = CATapDescription(stereoMixdownOfProcesses: objectIDs)
        tapDescription.uuid = UUID()
        tapDescription.deviceUID = outputDeviceUID

        var tapID: AudioObjectID = 0
        var status: OSStatus = -1

        // ---------------------------------------------------------------------
        // Cascading Tap Creation Strategy:
        // Stage 1: .muted + isPrivate (Optimal — silences original audio at source, routes solely through IO proc)
        // Stage 2: .muted + !isPrivate (Fallback for systems where private taps are restricted)
        // Never fall back to .unmuted: routing an unmuted tap through an aggregate device
        // outputs a delayed duplicate stream alongside the original 100% hardware stream.
        // ---------------------------------------------------------------------
        tapDescription.muteBehavior = .muted
        tapDescription.isPrivate = true
        status = AudioHardwareCreateProcessTap(tapDescription, &tapID)
        if status != noErr {
            AppLogger.shared.log("Tap creation failed (status \(status)) with muted+private")
            tapDescription.isPrivate = false
            status = AudioHardwareCreateProcessTap(tapDescription, &tapID)
        }

        guard status == noErr else {
            AppLogger.shared.log("All AudioHardwareCreateProcessTap attempts failed for PID \(mainPID) (final status: \(status))")
            tapCreationBackoff[mainPID] = CFAbsoluteTimeGetCurrent()
            if Self.isPermissionError(status) {
                isPermissionDenied = true
            }
            return
        }

        // Tap succeeded: clear permission-denied banner and backoff state
        if isPermissionDenied {
            isPermissionDenied = false
        }
        tapCreationBackoff.removeValue(forKey: mainPID)
        AppLogger.shared.log("AudioHardwareCreateProcessTap succeeded for PID \(mainPID) (mute=\(tapDescription.muteBehavior.rawValue), private=\(tapDescription.isPrivate))")

        // ---------------------------------------------------------------------
        // Aggregate Device Descriptor:
        // Combines the physical sub-device (clock master) and the tap sub-tap into a single clock domain.
        // Drift compensation is omitted on the clock-master sub-device (where it is a no-op).
        // ---------------------------------------------------------------------
        let aggUID = UUID().uuidString
        var aggregateDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MySound-Tap-\(mainPID)" as NSString,
            kAudioAggregateDeviceUIDKey: aggUID as NSString,
            kAudioAggregateDeviceMainSubDeviceKey: outputDeviceUID as NSString,
            kAudioAggregateDeviceClockDeviceKey: outputDeviceUID as NSString,
            kAudioAggregateDeviceIsPrivateKey: kCFBooleanTrue as Any,
            kAudioAggregateDeviceIsStackedKey: kCFBooleanTrue as Any,
            kAudioAggregateDeviceTapAutoStartKey: kCFBooleanTrue as Any,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputDeviceUID as NSString]
            ] as NSArray,
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: tapDescription.uuid.uuidString as NSString]
            ] as NSArray
        ]

        var aggID: AudioObjectID = 0
        status = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &aggID)

        if status != noErr {
            AppLogger.shared.log("Aggregate stage 1 failed (status \(status)), retrying without TapAutoStartKey...")
            aggregateDesc.removeValue(forKey: kAudioAggregateDeviceTapAutoStartKey)
            status = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &aggID)
        }

        if status != noErr {
            AppLogger.shared.log("Aggregate stage 2 failed (status \(status)), retrying without IsStacked...")
            aggregateDesc.removeValue(forKey: kAudioAggregateDeviceIsStackedKey)
            status = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &aggID)
        }

        if status != noErr {
            AppLogger.shared.log("Aggregate stage 3 failed (status \(status)), retrying without IsPrivate...")
            aggregateDesc.removeValue(forKey: kAudioAggregateDeviceIsPrivateKey)
            status = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &aggID)
        }

        guard status == noErr else {
            AppLogger.shared.log("All aggregate device creation attempts failed for PID \(mainPID) with final status: \(status)")
            _ = AudioHardwareDestroyProcessTap(tapID)
            tapCreationBackoff[mainPID] = CFAbsoluteTimeGetCurrent()
            return
        }
        AppLogger.shared.log("Aggregate device created successfully for PID \(mainPID) (aggID: \(aggID))")

        // Inspect and verify both tap input and hardware output virtual formats before starting IO
        guard let tapFormat = resolveAggregateTapFormat(
            aggID: aggID,
            tapID: tapID,
            subDeviceInputStreamCount: subDeviceInputStreamCount,
            subDeviceInputBufferCount: subDeviceInputBufferCount
        ) else {
            _ = AudioHardwareDestroyAggregateDevice(aggID)
            _ = AudioHardwareDestroyProcessTap(tapID)
            tapCreationBackoff[mainPID] = CFAbsoluteTimeGetCurrent()
            return
        }

        // ---------------------------------------------------------------------
        // Real-Time Audio IO Callback:
        // Executed by CoreAudio on a dedicated real-time high-priority thread via a
        // nonisolated @convention(c) function pointer + plain RTControlBlock pointer
        // (zero @MainActor checks, zero ARC retain/release, zero witness-table locks).
        // ---------------------------------------------------------------------
        let control = TapControl(gain: volumeStore.get(mainPID), format: tapFormat)
        var procID: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcID(
            aggID,
            mySoundAudioDeviceIOProc,
            control.rtClientData,
            &procID
        )

        // Start aggregate device audio playback
        if status == noErr, let proc = procID {
            // On duplex output devices, disable the physical sub-device's input stream(s) on this IOProc
            // so CoreAudio never activates the microphone or feeds live mic audio into speakers.
            if subDeviceInputStreamCount > 0 {
                let usageStatus = configureAggregateInputStreamUsage(
                    aggID: aggID,
                    procID: proc,
                    disabledLeadingStreams: subDeviceInputStreamCount
                )
                if usageStatus != noErr {
                    AppLogger.shared.log("Failed to disable \(subDeviceInputStreamCount) sub-device input stream(s) on duplex aggregate device \(aggID) (status: \(usageStatus)); aborting tap.")
                    withExtendedLifetime(control) {
                        _ = AudioDeviceDestroyIOProcID(aggID, proc)
                    }
                    _ = AudioHardwareDestroyAggregateDevice(aggID)
                    _ = AudioHardwareDestroyProcessTap(tapID)
                    tapCreationBackoff[mainPID] = CFAbsoluteTimeGetCurrent()
                    return
                }
            }

            let tapState = TapState(
                tapID: tapID,
                aggregateID: aggID,
                procID: proc,
                objectIDs: objectIDs,
                createdAt: CFAbsoluteTimeGetCurrent(),
                control: control
            )
            activeTaps[mainPID] = tapState

            // Record activity immediately so the cleanup timer does not prematurely destroy the tap
            control.recordActivity()
            Self.activityTracker.recordActivity(for: mainPID)

            let startStatus = AudioDeviceStart(aggID, proc)
            if startStatus != noErr {
                AppLogger.shared.log("AudioDeviceStart failed for PID \(mainPID) with status: \(startStatus)")
                activeTaps.removeValue(forKey: mainPID)
                withExtendedLifetime(control) {
                    _ = AudioDeviceDestroyIOProcID(aggID, proc)
                }
                _ = AudioHardwareDestroyAggregateDevice(aggID)
                _ = AudioHardwareDestroyProcessTap(tapID)
                tapCreationBackoff[mainPID] = CFAbsoluteTimeGetCurrent()
            } else {
                pendingRetryPIDs.remove(mainPID)
                AppLogger.shared.log("Successfully created and started process tap for main PID \(mainPID) (in: nonInterleaved=\(tapFormat.input.isNonInterleaved) ch=\(tapFormat.input.channelsPerFrame) offset=\(tapFormat.inputBufferOffset), out: nonInterleaved=\(tapFormat.output.isNonInterleaved) ch=\(tapFormat.output.channelsPerFrame))")
            }
        } else {
            AppLogger.shared.log("AudioDeviceCreateIOProcID failed for PID \(mainPID) with status: \(status)")
            _ = AudioHardwareDestroyAggregateDevice(aggID)
            _ = AudioHardwareDestroyProcessTap(tapID)
            tapCreationBackoff[mainPID] = CFAbsoluteTimeGetCurrent()
        }
    }

    // MARK: - Tap Teardown

    /// Pure guard preventing a terminating helper process from tearing down a still-running parent's tap/volume.
    nonisolated static func shouldBlockHelperTerminationRemoval(
        targetPID: pid_t,
        mainPID: pid_t,
        keepVolume: Bool,
        isMainAppRunning: Bool
    ) -> Bool {
        !keepVolume && mainPID != targetPID && isMainAppRunning
    }

    /// Stops audio, destroys IO procs, and removes the aggregate device and tap for a given PID.
    /// - Parameter keepVolume: If `true`, retains the PID's volume in `VolumeStore` (used during idle teardown or device switches).
    func removeTap(for targetPID: pid_t, keepVolume: Bool = false) {
        let mainPID = activeTaps[targetPID] != nil ? targetPID : getMainAppPID(for: targetPID)
        let isParentRunning = (mainPID != targetPID) && (
            NSRunningApplication(processIdentifier: mainPID) != nil
                || (kill(mainPID, 0) == 0 || errno == EPERM)
        )
        if Self.shouldBlockHelperTerminationRemoval(
            targetPID: targetPID,
            mainPID: mainPID,
            keepVolume: keepVolume,
            isMainAppRunning: isParentRunning
        ) {
            return
        }
        guard let state = activeTaps.removeValue(forKey: mainPID) else {
            if !keepVolume {
                volumeStore.remove(mainPID)
                tapCreationBackoff.removeValue(forKey: mainPID)
                pendingRetryPIDs.remove(mainPID)
            }
            return
        }

        // Keep `state.control` alive explicitly until CoreAudio confirms the IOProc is stopped and destroyed.
        withExtendedLifetime(state.control) {
            _ = AudioDeviceStop(state.aggregateID, state.procID)
            _ = AudioDeviceDestroyIOProcID(state.aggregateID, state.procID)
        }
        _ = AudioHardwareDestroyAggregateDevice(state.aggregateID)
        _ = AudioHardwareDestroyProcessTap(state.tapID)

        Self.activityTracker.remove(pid: mainPID)
        if !keepVolume {
            volumeStore.remove(mainPID)
            tapCreationBackoff.removeValue(forKey: mainPID)
            pendingRetryPIDs.remove(mainPID)
        }
    }

    /// Tears down all active taps upon quit or output device reconfiguration.
    func removeAllTaps() {
        pendingTapRebuildTask?.cancel()
        pendingTapRetryTask?.cancel()
        pendingRetryPIDs.removeAll()
        for pid in Array(activeTaps.keys) {
            removeTap(for: pid)
        }
    }

    deinit {
        pendingTapRebuildTask?.cancel()
        pendingTapRetryTask?.cancel()
        cleanupTimer?.invalidate()
        if let observer = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        if sampleRateListenerDeviceID != 0,
           var addr = sampleRateListenerAddress,
           let block = sampleRateListenerBlock {
            AudioObjectRemovePropertyListenerBlock(sampleRateListenerDeviceID, &addr, DispatchQueue.main, block)
        }
        if let block = processOutputListenerBlock {
            var piroAddr = halAddress(kProcessIsRunningOutputSelector)
            for id in monitoredProcessIDs {
                AudioObjectRemovePropertyListenerBlock(id, &piroAddr, DispatchQueue.main, block)
            }
            monitoredProcessIDs.removeAll()
        }
        let system = AudioObjectID(kAudioObjectSystemObject)
        if var addr = processListListenerAddress, let block = processListListenerBlock {
            AudioObjectRemovePropertyListenerBlock(system, &addr, DispatchQueue.main, block)
        }
        if var addr = outputDeviceListenerAddress, let block = outputDeviceListenerBlock {
            AudioObjectRemovePropertyListenerBlock(system, &addr, DispatchQueue.main, block)
        }
        if var addr = hardwareDevicesListenerAddress, let block = hardwareDevicesListenerBlock {
            AudioObjectRemovePropertyListenerBlock(system, &addr, DispatchQueue.main, block)
        }
        if var addr = serviceRestartedListenerAddress, let block = serviceRestartedListenerBlock {
            AudioObjectRemovePropertyListenerBlock(system, &addr, DispatchQueue.main, block)
        }
    }

    // MARK: - Output Device Helpers

    /// Checks if a given application or process produced audio recently.
    /// Prefers the lock-free TapControl if a tap is active, falling back to the tracker.
    func isAudioActive(for targetPID: pid_t, window: TimeInterval = 1.2) -> Bool {
        let mainPID = getMainAppPID(for: targetPID)
        if let tap = activeTaps[mainPID] {
            return tap.control.isAudioActive(window: window)
        }
        return Self.activityTracker.isAudioActive(for: targetPID, window: window) ||
               Self.activityTracker.isAudioActive(for: mainPID, window: window)
    }

    /// Queries the CoreAudio HAL for all available output devices, filtering out MySound virtual tap devices.
    func getAvailableOutputDevices() -> [AudioOutputDevice] {
        var address = halAddress(kAudioHardwarePropertyDevices)
        var propertySize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &propertySize) == noErr,
              propertySize > 0 else {
            return []
        }

        let deviceCapacity = Int(propertySize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCapacity)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &propertySize, &deviceIDs) == noErr else {
            return []
        }
        let actualDeviceCount = min(deviceCapacity, Int(propertySize) / MemoryLayout<AudioDeviceID>.size)

        var outputDevices: [AudioOutputDevice] = []

        for deviceID in deviceIDs.prefix(actualDeviceCount) {
            // Check if device has output streams
            var streamAddr = halAddress(kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeOutput)
            var streamSize: UInt32 = 0
            if AudioObjectGetPropertyDataSize(deviceID, &streamAddr, 0, nil, &streamSize) != noErr || streamSize == 0 {
                continue
            }

            // Get device name
            guard let deviceName = readStringProperty(deviceID, kAudioObjectPropertyName) else {
                continue
            }

            // Filter out MySound tap aggregate devices from the user-facing device list
            if deviceName.hasPrefix("MySound-Tap-") {
                continue
            }

            // Get device UID
            let deviceUID = readStringProperty(deviceID, kAudioDevicePropertyDeviceUID) ?? ""

            // Get transport type
            var transportAddr = halAddress(kAudioDevicePropertyTransportType)
            var transportTypeFourCC: UInt32 = 0
            var transportSize = UInt32(MemoryLayout<UInt32>.size)
            let transportStatus = AudioObjectGetPropertyData(deviceID, &transportAddr, 0, nil, &transportSize, &transportTypeFourCC)
            let transportType: AudioDeviceTransportType = (transportStatus == noErr) ? .from(fourCC: transportTypeFourCC) : .unknown

            outputDevices.append(AudioOutputDevice(id: deviceID, name: deviceName, uid: deviceUID, transportType: transportType))
        }

        return outputDevices
    }

    /// Resolves the default output device from a pre-fetched device list, avoiding redundant HAL enumeration.
    private func getDefaultOutputDeviceFromList(_ devices: [AudioOutputDevice]) -> AudioOutputDevice? {
        guard let defaultOutputDeviceID = readDefaultOutputDeviceID() else { return nil }
        return devices.first(where: { $0.id == defaultOutputDeviceID })
    }

    /// Switches the system-wide default output device to the specified hardware device.
    func setDefaultOutputDevice(_ device: AudioOutputDevice) {
        guard currentOutputDevice?.id != device.id else { return }
        let status = writeDefaultOutputDeviceID(device.id)
        if status == noErr {
            self.currentOutputDevice = device
            resetSystemVolumeCache()
            updateSampleRateListener(for: device.id)
            UserDefaults.standard.set(device.uid, forKey: preferredOutputDeviceUIDKey)
            AppLogger.shared.log("Switched default output device to \(device.name) (\(device.uid))")
            // Re-bind all active taps to the new physical output device
            recreateAllTaps()
        } else {
            AppLogger.shared.log("Failed to set default output device \(device.name) (status: \(status))")
        }
    }

    // MARK: - System Master Volume & Mute Helpers

    /// Cached last applied system volume and mute status to avoid redundant HAL IPC during continuous slider scrubbing.
    private var lastAppliedSystemVolume: Float?
    private var lastAppliedSystemMute: Bool?
    private var lastAppliedDeviceID: AudioDeviceID?

    private func resetSystemVolumeCache() {
        lastAppliedDeviceID = nil
        lastAppliedSystemVolume = nil
        lastAppliedSystemMute = nil
    }

    /// Resolves the default output device ID, preferring the cached value for efficiency.
    private func resolveDefaultOutputDeviceID() -> AudioDeviceID? {
        currentOutputDevice?.id ?? readDefaultOutputDeviceID()
    }

    /// Reads the current physical output device's scalar volume, mute flag, and hardware support flags
    /// independently so muting never obscures the underlying hardware scalar.
    func getSystemVolumeState() -> SystemVolumeState {
        guard let deviceID = resolveDefaultOutputDeviceID() else {
            return SystemVolumeState(volume: 0.5, isMuted: false, isVolumeSupported: false, isMuteSupported: false)
        }
        lastAppliedDeviceID = deviceID

        // 1. Read hardware volume scalar & settability (prefer VirtualMainVolume like macOS Control Center)
        var volume: Float = 0.0
        var isVolumeSupported = false

        var virtualVolAddr = halAddress(
            kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            scope: kAudioDevicePropertyScopeOutput,
            element: kAudioObjectPropertyElementMain
        )
        var volSize = UInt32(MemoryLayout<Float32>.size)
        if AudioObjectHasProperty(deviceID, &virtualVolAddr),
           AudioObjectGetPropertyData(deviceID, &virtualVolAddr, 0, nil, &volSize, &volume) == noErr {
            isVolumeSupported = isHALPropertySettable(deviceID, virtualVolAddr)
        } else {
            for element in [kAudioObjectPropertyElementMain, UInt32(1), UInt32(2)] {
                var volAddr = halAddress(kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: element)
                var size = UInt32(MemoryLayout<Float32>.size)
                var val: Float32 = 0
                if AudioObjectHasProperty(deviceID, &volAddr),
                   AudioObjectGetPropertyData(deviceID, &volAddr, 0, nil, &size, &val) == noErr {
                    volume = val
                    isVolumeSupported = isHALPropertySettable(deviceID, volAddr)
                    break
                }
            }
        }

        // 2. Read hardware mute flag & settability independently
        var isMuted = false
        var isMuteSupported = false
        for element in [kAudioObjectPropertyElementMain, UInt32(1), UInt32(2)] {
            var muteAddr = halAddress(kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, element: element)
            guard AudioObjectHasProperty(deviceID, &muteAddr) else { continue }
            if isHALPropertySettable(deviceID, muteAddr) {
                isMuteSupported = true
            }
            var muteVal: UInt32 = 0
            var muteSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(deviceID, &muteAddr, 0, nil, &muteSize, &muteVal) == noErr, muteVal == 1 {
                isMuted = true
            }
        }

        if !isMuteSupported && isVolumeSupported {
            isMuted = (volume <= 0.001)
        }

        lastAppliedSystemVolume = isVolumeSupported ? volume : nil
        lastAppliedSystemMute = isMuted

        return SystemVolumeState(
            volume: volume,
            isMuted: isMuted,
            isVolumeSupported: isVolumeSupported,
            isMuteSupported: isMuteSupported
        )
    }

    /// Sets the hardware master output scalar volume (0.0...1.0) without zeroing it on mute toggles.
    /// Raising volume above 0% automatically unmutes hardware (matching macOS Control Center).
    func setSystemVolumeScalar(_ volume: Float) {
        guard let deviceID = resolveDefaultOutputDeviceID() else { return }
        let clamped = max(0.0, min(1.0, volume))

        if lastAppliedDeviceID != deviceID {
            lastAppliedDeviceID = deviceID
            lastAppliedSystemVolume = nil
            lastAppliedSystemMute = nil
        }

        let shouldSetVolume = (lastAppliedSystemVolume == nil || abs(lastAppliedSystemVolume! - clamped) >= 0.001)
        if shouldSetVolume {
            lastAppliedSystemVolume = clamped
            var vol = clamped
            let virtualAddr = halAddress(
                kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                scope: kAudioDevicePropertyScopeOutput,
                element: kAudioObjectPropertyElementMain
            )
            if isHALPropertySettable(deviceID, virtualAddr) {
                var addr = virtualAddr
                _ = AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &vol)
            } else {
                for element in [kAudioObjectPropertyElementMain, UInt32(1), UInt32(2)] {
                    var volAddr = halAddress(kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: element)
                    if isHALPropertySettable(deviceID, volAddr) {
                        _ = AudioObjectSetPropertyData(deviceID, &volAddr, 0, nil, UInt32(MemoryLayout<Float32>.size), &vol)
                    }
                }
            }
        }

        // Unmute automatically when scrubbing above 0% (even on a cold mute cache after device switch),
        // and mute when dragged cleanly to 0%
        if clamped > 0.001 && lastAppliedSystemMute != false {
            setSystemMute(false)
        } else if clamped <= 0.001 && lastAppliedSystemMute != true {
            setSystemMute(true)
        }
    }

    /// Toggles the hardware mute flag (`kAudioDevicePropertyMute`) WITHOUT mutating the stored
    /// hardware scalar volume, so keyboard F10 / Control Center unmute restores the exact level.
    func setSystemMute(_ muted: Bool) {
        guard let deviceID = resolveDefaultOutputDeviceID() else { return }

        if lastAppliedDeviceID != deviceID {
            lastAppliedDeviceID = deviceID
            lastAppliedSystemVolume = nil
            lastAppliedSystemMute = nil
        }

        guard lastAppliedSystemMute != muted else { return }
        lastAppliedSystemMute = muted

        var muteVal: UInt32 = muted ? 1 : 0
        for element in [kAudioObjectPropertyElementMain, UInt32(1), UInt32(2)] {
            var muteAddr = halAddress(kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, element: element)
            if isHALPropertySettable(deviceID, muteAddr) {
                _ = AudioObjectSetPropertyData(deviceID, &muteAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &muteVal)
            }
        }
    }

    // MARK: - Process Tree & Ownership Helpers

    /// Resolves the POSIX parent process ID (`ppid`) using `proc_pidinfo(PROC_PIDTBSDINFO)`.
    private nonisolated static func parentPID(for pid: pid_t) -> pid_t? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let actualSize = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, expectedSize)
        guard actualSize == expectedSize, info.pbi_ppid > 0 else { return nil }
        return pid_t(info.pbi_ppid)
    }

    /// Walks the POSIX parent-process chain up to `maxDepth` hops and returns the nearest
    /// ancestor present in `regularAppPIDs` (stopping before PID 1 or cycles).
    private nonisolated static func nearestRegularAncestorPID(
        for pid: pid_t,
        regularAppPIDs: Set<pid_t>,
        maxDepth: Int = 8
    ) -> pid_t? {
        var current = pid
        var visited: Set<pid_t> = [pid]
        for _ in 0..<maxDepth {
            guard let ppid = parentPID(for: current), ppid > 1, visited.insert(ppid).inserted else {
                return nil
            }
            if regularAppPIDs.contains(ppid) {
                return ppid
            }
            current = ppid
        }
        return nil
    }

    /// Lightweight per-pass snapshot of running `.regular` GUI applications, grouping bundle paths
    /// to support multi-instance `.app` disambiguation without repeated `NSWorkspace` IPC.
    private struct ProcessOwnershipSnapshot {
        let runningAppIndex: [pid_t: NSRunningApplication]
        let regularAppPIDs: Set<pid_t>
        let bundlePathIndex: [(path: String, pids: [pid_t])]

        init(runningApps: [NSRunningApplication] = NSWorkspace.shared.runningApplications) {
            var appIndex: [pid_t: NSRunningApplication] = [:]
            var regularPIDs = Set<pid_t>()
            var groupedPaths: [String: [pid_t]] = [:]
            appIndex.reserveCapacity(runningApps.count)
            for app in runningApps {
                let pid = app.processIdentifier
                appIndex[pid] = app
                if app.activationPolicy == .regular {
                    regularPIDs.insert(pid)
                    if let bundlePath = app.bundleURL?.standardized.path.lowercased(), !bundlePath.isEmpty {
                        groupedPaths[bundlePath, default: []].append(pid)
                    }
                }
            }
            self.runningAppIndex = appIndex
            self.regularAppPIDs = regularPIDs
            self.bundlePathIndex = groupedPaths
                .map { (path: $0.key, pids: $0.value) }
                .sorted { $0.path.count > $1.path.count }
        }
    }

    /// Returns all `.regular` GUI app PIDs whose bundle contains `procPath` (longest-prefix match).
    private nonisolated static func findMatchingBundlePIDs(
        for procPath: String?,
        in bundlePathIndex: [(path: String, pids: [pid_t])]
    ) -> [pid_t] {
        guard let rawPath = procPath, !rawPath.isEmpty else { return [] }
        let normalizedPath = URL(fileURLWithPath: rawPath).standardized.path.lowercased()
        for entry in bundlePathIndex {
            if normalizedPath == entry.path || normalizedPath.hasPrefix(entry.path + "/") {
                return entry.pids
            }
        }
        return []
    }

    /// Disambiguates bundle-path ownership when multiple `.regular` instances of the same `.app`
    /// (e.g., `open -n /Applications/VLC.app` or dual browser profiles) run concurrently:
    /// - Single instance: returns that PID directly (preserving launcher-spawned helper isolation).
    /// - Multiple instances: prefers `ancestorRegularPID`, then `rawProcessResponsiblePID` if in
    ///   `matchingPIDs`, falling back to `matchingPIDs.first`.
    nonisolated static func disambiguateBundleOwnerPID(
        matchingPIDs: [pid_t],
        ancestorRegularPID: pid_t?,
        rawProcessResponsiblePID: pid_t?
    ) -> pid_t? {
        guard !matchingPIDs.isEmpty else { return nil }
        if matchingPIDs.count == 1 {
            return matchingPIDs[0]
        }
        if let ancestor = sanitizedResponsiblePID(ancestorRegularPID), matchingPIDs.contains(ancestor) {
            return ancestor
        }
        if let resp = sanitizedResponsiblePID(rawProcessResponsiblePID), matchingPIDs.contains(resp) {
            return resp
        }
        return matchingPIDs[0]
    }

    /// Resolves bundle-path, POSIX ancestor, and LaunchServices responsibility signals for a non-regular PID
    /// against a pre-built `ProcessOwnershipSnapshot`.
    private nonisolated static func resolveProcessOwnership(
        for pid: pid_t,
        procPath: String?,
        snapshot: ProcessOwnershipSnapshot
    ) -> (bundleOwner: pid_t?, ancestorOwner: pid_t?, rawRespPID: pid_t?, respIsRegular: Bool) {
        let matchingBundlePIDs = findMatchingBundlePIDs(for: procPath, in: snapshot.bundlePathIndex)
        if matchingBundlePIDs.count == 1 {
            return (matchingBundlePIDs[0], nil, nil, false)
        }
        let ancestorOwner = nearestRegularAncestorPID(for: pid, regularAppPIDs: snapshot.regularAppPIDs)
        if matchingBundlePIDs.count > 1 {
            let needsResp = !(ancestorOwner.map { matchingBundlePIDs.contains($0) } ?? false)
            let rawRespPID = needsResp ? getResponsiblePID?(pid) : nil
            let respIsRegular = sanitizedResponsiblePID(rawRespPID).map { snapshot.regularAppPIDs.contains($0) } ?? false
            let disambiguated = disambiguateBundleOwnerPID(
                matchingPIDs: matchingBundlePIDs,
                ancestorRegularPID: ancestorOwner,
                rawProcessResponsiblePID: rawRespPID
            )
            return (disambiguated, ancestorOwner, rawRespPID, respIsRegular)
        }
        let rawRespPID = ancestorOwner == nil ? getResponsiblePID?(pid) : nil
        let respIsRegular = sanitizedResponsiblePID(rawRespPID).map { snapshot.regularAppPIDs.contains($0) } ?? false
        return (nil, ancestorOwner, rawRespPID, respIsRegular)
    }

    /// Resolves the single canonical owning `.regular` GUI application PID for a candidate process:
    /// 1. Direct `.regular` app owns itself (never inherited by a launcher).
    /// 2. Executable residing inside a `.regular` app bundle belongs to that app (overrides launcher `respPID`).
    /// 3. Nearest `.regular` ancestor in the POSIX `ppid` chain (overrides launcher `respPID` for multi-process child apps).
    /// 4. LaunchServices `responsiblePID` fallback (handles XPC/WebKit services launched by `launchd`).
    nonisolated static func resolveOwnerRegularPID(
        processPID: pid_t,
        processIsRegular: Bool,
        bundleOwnerRegularPID: pid_t?,
        ancestorRegularPID: pid_t?,
        rawProcessResponsiblePID: pid_t?,
        responsibleAppIsRegular: Bool
    ) -> pid_t? {
        guard processPID > 0 else { return nil }
        if processIsRegular {
            return processPID
        }
        if let bundleOwner = sanitizedResponsiblePID(bundleOwnerRegularPID) {
            return bundleOwner
        }
        if let ancestorOwner = sanitizedResponsiblePID(ancestorRegularPID) {
            return ancestorOwner
        }
        if responsibleAppIsRegular, let respOwner = sanitizedResponsiblePID(rawProcessResponsiblePID) {
            return respOwner
        }
        return nil
    }

    /// Iteratively lists child process IDs spawned under a parent process (up to maxDepth levels),
    /// stopping traversal at any distinct regular GUI application so launchers/terminals/IDEs
    /// never capture independent GUI applications spawned from them.
    private func getChildPIDs(
        parentPID: pid_t,
        regularAppPIDs: Set<pid_t>,
        maxDepth: Int = 8
    ) -> Set<pid_t> {
        var allPIDs = Set<pid_t>()
        var queue: [(pid: pid_t, depth: Int)] = [(parentPID, 0)]
        var visited: Set<pid_t> = [parentPID]
        var head = 0

        while head < queue.count {
            let (currentPID, depth) = queue[head]
            head += 1
            if depth >= maxDepth { continue }

            let bufferSize = proc_listchildpids(currentPID, nil, 0)
            guard bufferSize > 0 else { continue }
            let count = Int(bufferSize) / MemoryLayout<pid_t>.size
            var childPIDs = [pid_t](repeating: 0, count: count)
            let actualSize = proc_listchildpids(currentPID, &childPIDs, bufferSize)
            guard actualSize > 0 else { continue }
            let actualCount = min(count, Int(actualSize) / MemoryLayout<pid_t>.size)
            for i in 0..<actualCount {
                let child = childPIDs[i]
                if child != parentPID && regularAppPIDs.contains(child) {
                    continue
                }
                if visited.insert(child).inserted {
                    allPIDs.insert(child)
                    queue.append((child, depth + 1))
                }
            }
        }
        return allPIDs
    }

    /// Pure matching predicate deciding whether a candidate CoreAudio process belongs to a target tap,
    /// isolating distinct regular apps and their helpers (including multi-process GUI apps launched from
    /// Terminal/IDE/Steam) and rejecting invalid responsibility PIDs (`-1`/`0`).
    nonisolated static func shouldMatchAudioProcess(
        processPID: pid_t,
        rawProcessResponsiblePID: pid_t?,
        processIsRegular: Bool,
        responsibleAppIsRegular: Bool,
        pidsToMatch: Set<pid_t>,
        childPIDs: Set<pid_t>,
        processBundleID: String?,
        targetBundleID: String?,
        processPath: String?,
        targetBundlePath: String?,
        targetBundleName: String?,
        bundleOwnerRegularPID: pid_t? = nil,
        ancestorRegularPID: pid_t? = nil
    ) -> Bool {
        guard processPID > 0 else { return false }
        if pidsToMatch.contains(processPID) {
            return true
        }

        if let ownerRegularPID = resolveOwnerRegularPID(
            processPID: processPID,
            processIsRegular: processIsRegular,
            bundleOwnerRegularPID: bundleOwnerRegularPID,
            ancestorRegularPID: ancestorRegularPID,
            rawProcessResponsiblePID: rawProcessResponsiblePID,
            responsibleAppIsRegular: responsibleAppIsRegular
        ) {
            return pidsToMatch.contains(ownerRegularPID)
        }

        // Unowned non-regular process: allow direct non-regular responsible PID, child tree,
        // bundle-ID prefix, and bundle-path fallbacks.
        if let respPID = sanitizedResponsiblePID(rawProcessResponsiblePID), pidsToMatch.contains(respPID) {
            return true
        }
        if childPIDs.contains(processPID) {
            return true
        }
        if let procBundleID = processBundleID?.lowercased(),
           let targetBundleID = targetBundleID?.lowercased(),
           (procBundleID == targetBundleID || procBundleID.hasPrefix(targetBundleID + ".")) {
            return true
        }
        if let procPath = processPath?.lowercased() {
            if let targetBundlePath = targetBundlePath?.lowercased(), !targetBundlePath.isEmpty,
               procPath.hasPrefix(targetBundlePath + "/") || procPath == targetBundlePath {
                return true
            }
            if let targetBundleName = targetBundleName?.lowercased(), !targetBundleName.isEmpty,
               procPath.contains("/" + targetBundleName + ".app/") {
                return true
            }
        }
        return false
    }

    /// Finds all CoreAudio AudioObjectIDs associated with a target process.
    ///
    /// Uses canonical regular-app ownership (direct regular PID > bundle-path containment >
    /// POSIX parent chain > LaunchServices `responsiblePID`) so multi-process GUI apps launched from
    /// Terminal/IDE/Steam capture their own helpers without cross-matching their launcher or siblings.
    private func getAudioObjectIDs(for targetPID: pid_t) -> [AudioObjectID] {
        let processIDs = readProcessObjectList()
        guard !processIDs.isEmpty else { return [] }

        let snapshot = ProcessOwnershipSnapshot()
        let mainPID = Self.resolveMainAppPID(for: targetPID, using: snapshot)
        let runningAppIndex = snapshot.runningAppIndex
        let regularAppPIDs = snapshot.regularAppPIDs

        // Key match set strictly to `mainPID` (plus `targetPID` if non-regular). Never pull in an
        // unrelated `.regular` launcher (e.g., Terminal/IDE/Steam) via `responsiblePID(for: mainPID)`.
        var pidsToMatch = Set<pid_t>()
        if mainPID > 0 {
            pidsToMatch.insert(mainPID)
        }
        if targetPID > 0 && (targetPID == mainPID || !regularAppPIDs.contains(targetPID)) {
            pidsToMatch.insert(targetPID)
        }

        var childPIDs = getChildPIDs(parentPID: mainPID, regularAppPIDs: regularAppPIDs)
        if targetPID != mainPID && !regularAppPIDs.contains(targetPID) {
            childPIDs.formUnion(getChildPIDs(parentPID: targetPID, regularAppPIDs: regularAppPIDs))
        }

        let targetApp = runningAppIndex[mainPID] ?? runningAppIndex[targetPID]
        let targetBundleID = targetApp?.bundleIdentifier?.lowercased()
        let targetBundlePath = targetApp?.bundleURL?.standardized.path.lowercased()
        let targetBundleName = targetApp?.bundleURL?.deletingPathExtension().lastPathComponent.lowercased()

        var matchingIDs: [AudioObjectID] = []
        for processID in processIDs {
            guard let processPID = readProcessPID(processID), processPID > 0 else { continue }
            if pidsToMatch.contains(processPID) {
                matchingIDs.append(processID)
                continue
            }

            let processApp = runningAppIndex[processPID]
            let processIsRegular = processApp?.activationPolicy == .regular
            // Distinct regular GUI apps never cross-match another tap (skip path/parent syscalls)
            if processIsRegular {
                continue
            }

            let procPath = Self.getPath(for: processPID)
            let ownership = Self.resolveProcessOwnership(for: processPID, procPath: procPath, snapshot: snapshot)

            if Self.shouldMatchAudioProcess(
                processPID: processPID,
                rawProcessResponsiblePID: ownership.rawRespPID,
                processIsRegular: false,
                responsibleAppIsRegular: ownership.respIsRegular,
                pidsToMatch: pidsToMatch,
                childPIDs: childPIDs,
                processBundleID: processApp?.bundleIdentifier,
                targetBundleID: targetBundleID,
                processPath: procPath,
                targetBundlePath: targetBundlePath,
                targetBundleName: targetBundleName,
                bundleOwnerRegularPID: ownership.bundleOwner,
                ancestorRegularPID: ownership.ancestorOwner
            ) {
                matchingIDs.append(processID)
            }
        }
        return matchingIDs
    }

    /// Resolves the filesystem executable path for a given process ID using `proc_pidpath`.
    private nonisolated static func getPath(for pid: pid_t) -> String? {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(MAXPATHLEN)) { buf in
            guard let base = buf.baseAddress, proc_pidpath(pid, base, UInt32(MAXPATHLEN)) > 0 else { return nil }
            return String(cString: base)
        }
    }

    /// Inspects whether an AudioObjectID is actively outputting sound to hardware.
    /// Uses CoreAudio FourCC selector `0x7069726f` ('piro' -> `kAudioProcessPropertyIsRunningOutput`).
    nonisolated static func isProcessRunningOutput(_ processID: AudioObjectID) -> Bool {
        var isRunning: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = halAddress(kProcessIsRunningOutputSelector)
        if AudioObjectGetPropertyData(processID, &addr, 0, nil, &size, &isRunning) == noErr {
            return isRunning != 0
        }
        return false
    }

    /// Activity entries older than this are dropped. Must exceed every query window used
    /// (largest is `idleTapTeardownWindow` = 30s), so pruning never changes a result.
    private nonisolated static let activityRetention: TimeInterval = 60

    /// Discovers all process IDs that are currently playing (or very recently played) sound.
    ///
    /// Resolves each audio process to its canonical owning `.regular` GUI application (direct regular
    /// PID > bundle-path containment > POSIX parent chain > LaunchServices `responsiblePID`) so activity
    /// from an app launched via Terminal/IDE/Steam never falsely activates the launcher or silent siblings.
    ///
    /// - Returns: Set of active process IDs (including mapped main application PIDs).
    nonisolated static func getAudioActivePIDs() -> Set<pid_t> {
        activityTracker.prune(olderThan: activityRetention)
        let processIDs = readProcessObjectList()
        guard !processIDs.isEmpty else { return [] }

        var activePIDs = Set<pid_t>()
        let snapshot = ProcessOwnershipSnapshot()

        for processID in processIDs {
            guard let processPID = readProcessPID(processID), processPID > 0 else { continue }
            let isRegular = snapshot.regularAppPIDs.contains(processPID)

            let ownerPID: pid_t?
            if isRegular {
                ownerPID = processPID
            } else {
                let procPath = getPath(for: processPID)
                let ownership = resolveProcessOwnership(for: processPID, procPath: procPath, snapshot: snapshot)
                let respPID = sanitizedResponsiblePID(ownership.rawRespPID)
                ownerPID = resolveOwnerRegularPID(
                    processPID: processPID,
                    processIsRegular: false,
                    bundleOwnerRegularPID: ownership.bundleOwner,
                    ancestorRegularPID: ownership.ancestorOwner,
                    rawProcessResponsiblePID: ownership.rawRespPID,
                    responsibleAppIsRegular: ownership.respIsRegular
                ) ?? respPID
            }

            let isHardwarePlaying = isProcessRunningOutput(processID)
            if isHardwarePlaying {
                activityTracker.recordActivity(for: processPID)
                if let ownerPID = ownerPID, ownerPID != processPID {
                    activityTracker.recordActivity(for: ownerPID)
                }
            }

            let isOwnerActive = ownerPID.map { activityTracker.isAudioActive(for: $0, window: 1.0) } ?? false
            let isRecentlyActive = isHardwarePlaying
                || activityTracker.isAudioActive(for: processPID, window: 1.0)
                || isOwnerActive

            if isRecentlyActive {
                activePIDs.insert(processPID)
                if let ownerPID = ownerPID {
                    activePIDs.insert(ownerPID)
                }
            }
        }
        return activePIDs
    }
}
