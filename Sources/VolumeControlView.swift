import SwiftUI
import AppKit
import ServiceManagement
import CoreAudio
import AudioToolbox

// =============================================================================
// MARK: - Notifications
// =============================================================================

extension Notification.Name {
    /// Posted when CoreAudio HAL property listeners detect a change in system master volume or mute status.
    static let mySoundSystemVolumeChanged = Notification.Name("mySoundSystemVolumeChanged")
}

// =============================================================================
// MARK: - App Volume Model
// =============================================================================

/// `AppVolume` represents an individual running application row displayed in the MySound mixer.
struct AppVolume: Identifiable {
    /// Use the application's Process Identifier (PID) as its unique SwiftUI identity.
    var id: Int32 { pid }
    /// Operating system Process Identifier.
    let pid: pid_t
    /// Localized display name (e.g. "Spotify", "Google Chrome").
    let name: String
    /// Application bundle identifier for persistent settings (e.g. "com.spotify.client").
    let bundleIdentifier: String?
    /// Cached application icon image.
    let icon: NSImage
    /// Current volume scalar for this application (0.0...1.0).
    var volume: Double
}

// =============================================================================
// MARK: - App Manager
// =============================================================================

/// Sendable off-main discovery snapshot produced by `AppManager.discoverAudioApps(priorVolumes:)`,
/// allowing icon resolution (`NSImage`) to remain strictly isolated to `@MainActor`.
struct DiscoveredAppSnapshot: Sendable {
    let pid: pid_t
    let name: String
    let bundleIdentifier: String?
    let volume: Double
}

/// `AppManager` observes running macOS applications, determines which ones are actively producing audio,
/// and maintains the list of active application volume controls.
@MainActor
class AppManager: ObservableObject {
    /// Shared singleton instance.
    static let shared = AppManager()

    /// Published list of apps currently playing audio, bound to the SwiftUI view.
    @Published var apps: [AppVolume] = []

    /// PIDs that produced audible sound recently. Published only when it changes so rows
    /// re-render on actual state transitions rather than on a per-row timer.
    @Published var activePIDs: Set<pid_t> = []

    /// Optional refresh timer active ONLY while the popover window is open to animate live waveform states.
    nonisolated(unsafe) private var visibleTimer: Timer?

    /// Cancellable background discovery task & monotonic generation counter to discard stale completions.
    nonisolated(unsafe) private var pendingUpdateTask: Task<Void, Never>?
    private var updateGeneration: UInt64 = 0

    /// Main-actor icon cache keyed by bundleIdentifier to avoid repeated `.icns` disk reads.
    private let iconCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 100
        return cache
    }()

    init() {
        // Trigger immediate background app discovery & persistent-volume tap restoration
        // without blocking @MainActor during launch.
        scheduleAppsUpdate(immediate: true)

        // Listen for application lifecycle events from NSWorkspace
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(updateApps),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(updateApps),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )

        // Event-driven HAL notifications: listen for when processes start/stop audio output ('piro')
        AudioTapManager.shared.onProcessAudioStateChanged = { [weak self] in
            self?.updateApps()
        }
    }

    /// Activates a light timer only while the popover is open to refresh live waveform states.
    /// When popover is closed, all periodic timers are stopped (zero idle CPU wakeups).
    func setPopoverVisible(_ visible: Bool) {
        visibleTimer?.invalidate()
        visibleTimer = nil
        if visible {
            scheduleAppsUpdate(immediate: true)
            let t = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.updateApps()
                }
            }
            t.tolerance = 0.5
            visibleTimer = t
        }
    }

    deinit {
        visibleTimer?.invalidate()
        pendingUpdateTask?.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    /// Refreshes the list of active audio-producing applications asynchronously off the main thread.
    @objc func updateApps(notification: Notification? = nil) {
        if let terminatedApp = notification?.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           notification?.name == NSWorkspace.didTerminateApplicationNotification {
            let pid = terminatedApp.processIdentifier
            // Only remove tap/volume on termination of a regular GUI app (or direct tap owner).
            // Helper .app terminations (e.g., closing a Chrome tab) must never wipe a live parent's tap/mute state.
            if terminatedApp.activationPolicy == .regular || AudioTapManager.shared.activeTaps[pid] != nil {
                AudioTapManager.shared.removeTap(for: pid, keepVolume: false)
                VolumeStore.shared.remove(pid)
            }
        }
        scheduleAppsUpdate(immediate: false)
    }

    private func scheduleAppsUpdate(immediate: Bool) {
        pendingUpdateTask?.cancel()
        updateGeneration &+= 1
        let generation = updateGeneration
        let priorVolumes = Dictionary(self.apps.map { ($0.pid, $0.volume) }, uniquingKeysWith: { a, _ in a })

        pendingUpdateTask = Task { @MainActor [weak self] in
            if !immediate {
                // 50ms debounce prevents storm of updates if multiple HAL processes notify simultaneously
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { return }
            }

            // Run CoreAudio HAL & NSWorkspace enumeration on a nonisolated detached utility task
            // so Swift 6 never injects a @MainActor executor assertion on a background thread.
            let snapshots = await Task.detached(priority: .utility) {
                AppManager.discoverAudioApps(priorVolumes: priorVolumes)
            }.value

            guard !Task.isCancelled, let self = self, self.updateGeneration == generation else { return }
            self.applyDiscoveredApps(snapshots)
        }
    }

    /// Resolves icons on `@MainActor`, reconciles live slider edits, updates published state,
    /// and ensures taps exist for any non-unity apps.
    private func applyDiscoveredApps(_ snapshots: [DiscoveredAppSnapshot]) {
        let latestVolumes = Dictionary(self.apps.map { ($0.pid, $0.volume) }, uniquingKeysWith: { a, _ in a })
        let existingIcons = Dictionary(self.apps.map { ($0.pid, $0.icon) }, uniquingKeysWith: { a, _ in a })

        var reconciledApps: [AppVolume] = []
        reconciledApps.reserveCapacity(snapshots.count)

        for snap in snapshots {
            guard let icon = existingIcons[snap.pid] ?? cachedIcon(for: snap.pid, bundleIdentifier: snap.bundleIdentifier) else {
                continue
            }
            let volume: Double
            if let latest = latestVolumes[snap.pid] {
                volume = latest
            } else if let inMemory = VolumeStore.shared.getExplicit(snap.pid) {
                volume = Double(inMemory)
            } else {
                volume = snap.volume
            }
            reconciledApps.append(AppVolume(
                pid: snap.pid,
                name: snap.name,
                bundleIdentifier: snap.bundleIdentifier,
                icon: icon,
                volume: volume
            ))
        }

        let currentPIDs = self.apps.map { $0.pid }
        let newPIDs = reconciledApps.map { $0.pid }
        if currentPIDs != newPIDs {
            self.apps = reconciledApps
        }

        let newActive = Set(reconciledApps.lazy
            .filter { AudioTapManager.shared.isAudioActive(for: $0.pid, window: 1.2) }
            .map(\.pid))
        if newActive != self.activePIDs {
            self.activePIDs = newActive
        }

        // Only create taps for apps whose volume actually differs from 100%.
        // A tap at unity gain is pure overhead (aggregate device + RT IO proc + buffer copy).
        for app in reconciledApps where app.volume < 0.999 {
            AudioTapManager.shared.ensureTapCreated(for: app.pid, initialVolume: Float(app.volume))
        }
    }

    /// Retrieves an application's icon from the main-actor memory cache or loads it from its bundle.
    private func cachedIcon(for pid: pid_t, bundleIdentifier: String?) -> NSImage? {
        if let bundleID = bundleIdentifier {
            let key = bundleID as NSString
            if let cached = iconCache.object(forKey: key) {
                return cached
            }
            guard let icon = NSRunningApplication(processIdentifier: pid)?.icon else { return nil }
            iconCache.setObject(icon, forKey: key)
            return icon
        }
        return NSRunningApplication(processIdentifier: pid)?.icon
    }

    /// Queries running GUI applications off the main thread and cross-references them against
    /// active CoreAudio audio streams, returning strictly `Sendable` snapshots.
    nonisolated static func discoverAudioApps(priorVolumes: [pid_t: Double]) -> [DiscoveredAppSnapshot] {
        // Step 1: Query CoreAudio for all PIDs actively outputting audio
        let activeAudioPIDs = AudioTapManager.getAudioActivePIDs()

        // Step 2: Query NSWorkspace for regular GUI applications (ignoring background daemons)
        let runningApps = NSWorkspace.shared.runningApplications.filter { app in
            app.activationPolicy == .regular && activeAudioPIDs.contains(app.processIdentifier)
        }

        // Step 3: Build Sendable snapshots preserving prior slider edits or persistent preferences
        var snapshots: [DiscoveredAppSnapshot] = []
        snapshots.reserveCapacity(runningApps.count)
        for app in runningApps {
            guard let name = app.localizedName else { continue }
            let pid = app.processIdentifier
            let bundleID = app.bundleIdentifier
            let resolvedVolume: Double
            if let prior = priorVolumes[pid] {
                resolvedVolume = prior
            } else if let inMemory = VolumeStore.shared.getExplicit(pid) {
                resolvedVolume = Double(inMemory)
            } else if let bID = bundleID, let saved = VolumeStore.shared.getPersistentVolume(for: bID) {
                resolvedVolume = saved
            } else {
                resolvedVolume = 1.0
            }
            snapshots.append(DiscoveredAppSnapshot(
                pid: pid,
                name: name,
                bundleIdentifier: bundleID,
                volume: resolvedVolume
            ))
        }

        return snapshots.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
    }
}

// =============================================================================
// MARK: - Main Volume Control View
// =============================================================================

@MainActor
final class SettingsMenuCoordinator: NSObject {
    static let shared = SettingsMenuCoordinator()

    var onToggleLogin: (() -> Void)?
    var onOpenPermissions: (() -> Void)?
    var onCheckUpdates: (() -> Void)?
    var onOpenGitHub: (() -> Void)?

    @objc func toggleLogin() {
        onToggleLogin?()
    }

    @objc func openPermissions() {
        onOpenPermissions?()
    }

    @objc func checkUpdates() {
        onCheckUpdates?()
    }

    @objc func openGitHub() {
        onOpenGitHub?()
    }
}

/// `VolumeControlView` is the primary popover interface for MySound.
///
/// Sections:
/// - In-App Update Banner: Live progress when updating or prompt when a new version is found.
/// - Header: Output device picker, "Mute All" toggle, and Master System Volume slider.
/// - Permission Guidance Banner: Shown if System Audio Recording permission is not granted.
/// - Application Mixer List: Individual volume controls for each sound-producing app.
/// - Footer: Quit shortcut, version indicator, and Settings gear menu.
struct VolumeControlView: View {
    @State private var masterVolume: Double = 0.5
    @State private var previousMasterVolume: Double = 0.5
    @State private var isMasterMuted: Bool = false
    @State private var isMasterVolumeSupported: Bool = true
    @State private var isMasterMuteSupported: Bool = true
    @State private var isDraggingMasterSlider: Bool = false
    @State private var isLaunchAtLogin: Bool = false
    @State private var isQuitHovered: Bool = false
    @State private var isGearHovered: Bool = false
    @State private var isMasterMuteHovered: Bool = false
    @State private var isPopoverVisible: Bool = false

    // CoreAudio property listener blocks & addresses for real-time master volume sync
    @State private var volumeListenerAddress: AudioObjectPropertyAddress?
    @State private var volumeListenerBlock: AudioObjectPropertyListenerBlock?
    @State private var muteListenerAddress: AudioObjectPropertyAddress?
    @State private var muteListenerBlock: AudioObjectPropertyListenerBlock?
    /// Tracks the device ID on which volume/mute listeners were registered,
    /// so removal targets the correct device even after an output switch.
    @State private var listenedDeviceID: AudioDeviceID = 0

    @EnvironmentObject private var appManager: AppManager
    @EnvironmentObject private var tapManager: AudioTapManager
    @EnvironmentObject private var updateManager: UpdateManager

    /// Applies an authoritative hardware state snapshot directly to UI state without
    /// triggering user-initiated HAL writes or unmuting a muted device.
    private func syncMasterStateFromSystem(_ state: SystemVolumeState) {
        isMasterVolumeSupported = state.isVolumeSupported
        isMasterMuteSupported = state.isMuteSupported
        isMasterMuted = state.isMuted
        if state.isVolumeSupported && !isDraggingMasterSlider {
            let newVol = Double(state.volume)
            if abs(newVol - masterVolume) > 0.005 || (newVol <= 0.001) != (masterVolume <= 0.001) {
                masterVolume = newVol
            }
            if !state.isMuted && newVol > 0.001 {
                previousMasterVolume = newVol
            }
        }
    }

    /// Handles user-initiated master volume changes (slider drag, scroll, typed input, double-click, VoiceOver).
    private func applyUserMasterVolume(_ newValue: Double) {
        guard isMasterVolumeSupported else { return }
        let clamped = max(0.0, min(1.0, newValue))
        masterVolume = clamped
        if !isDraggingMasterSlider && clamped > 0.001 {
            previousMasterVolume = clamped
        }
        if clamped > 0.001 && isMasterMuted {
            isMasterMuted = false
        } else if clamped <= 0.001 {
            isMasterMuted = true
        }
        tapManager.setSystemVolumeScalar(Float(clamped))
    }

    /// Binding used by interactive master volume controls so only user edits write to CoreAudio.
    private var userMasterVolumeBinding: Binding<Double> {
        Binding(
            get: { masterVolume },
            set: { applyUserMasterVolume($0) }
        )
    }

    /// Toggles system master mute without zeroing the underlying hardware volume scalar.
    private func toggleMasterMute() {
        guard isMasterVolumeSupported || isMasterMuteSupported else { return }
        if isMasterMuted {
            if isMasterVolumeSupported && masterVolume <= 0.001 {
                let restored = previousMasterVolume > 0.001 ? previousMasterVolume : 0.5
                isMasterMuted = false
                masterVolume = restored
                tapManager.setSystemVolumeScalar(Float(restored))
                tapManager.setSystemMute(false)
            } else {
                isMasterMuted = false
                tapManager.setSystemMute(false)
            }
        } else {
            if masterVolume > 0.001 {
                previousMasterVolume = masterVolume
            }
            isMasterMuted = true
            if isMasterMuteSupported {
                tapManager.setSystemMute(true)
            } else if isMasterVolumeSupported {
                masterVolume = 0
                tapManager.setSystemVolumeScalar(0)
            }
        }
    }

    /// Returns `true` if all active applications are currently muted.
    private var isAllMuted: Bool {
        !appManager.apps.isEmpty && appManager.apps.allSatisfy { $0.volume <= 0.001 }
    }

    /// Toggles all applications between muted (0%) and their previously saved volumes,
    /// persisting both muted state and pre-mute restoration levels across app/MySound relaunch.
    private func toggleMuteAll() {
        if isAllMuted {
            // Unmute: Restore previous in-memory pre-mute volume, persisted pre-mute volume, or non-zero persistent default
            for i in 0..<appManager.apps.count {
                let pid = appManager.apps[i].pid
                let bundleID = appManager.apps[i].bundleIdentifier
                let restored = tapManager.volumeStore.getPreMuteVolume(pid)
                    ?? bundleID.flatMap { tapManager.volumeStore.getPersistentPreMuteVolume(for: $0) }
                    ?? bundleID.flatMap { tapManager.volumeStore.getPersistentVolume(for: $0) }.flatMap { $0 > 0.001 ? $0 : nil }
                    ?? 1.0
                let target = restored > 0.001 ? restored : 1.0
                appManager.apps[i].volume = target
                tapManager.setVolume(for: pid, volume: Float(target))
                if let bundleID = bundleID {
                    tapManager.volumeStore.setPersistentVolume(for: bundleID, volume: target)
                }
            }
        } else {
            // Mute All: Save current non-zero volumes (in-memory + persistent) and persist 0.0 muted state
            for i in 0..<appManager.apps.count {
                let pid = appManager.apps[i].pid
                let bundleID = appManager.apps[i].bundleIdentifier
                if appManager.apps[i].volume > 0.001 {
                    tapManager.volumeStore.setPreMuteVolume(pid, appManager.apps[i].volume)
                    if let bundleID = bundleID {
                        tapManager.volumeStore.setPersistentPreMuteVolume(for: bundleID, volume: appManager.apps[i].volume)
                    }
                }
                if let bundleID = bundleID {
                    tapManager.volumeStore.setPersistentVolume(for: bundleID, volume: 0.0)
                }
                appManager.apps[i].volume = 0
                tapManager.setVolume(for: pid, volume: 0)
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // -----------------------------------------------------------------
            // MARK: Update Banner
            // -----------------------------------------------------------------
            if updateManager.isDownloading {
                // Active download progress
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .foregroundColor(.blue)
                        Text(updateManager.updateStatus ?? "Updating...")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(.blue)
                        Spacer()
                    }
                    ProgressView(value: updateManager.downloadProgress)
                        .progressViewStyle(.linear)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.blue.opacity(0.1))
                Divider()
            } else if updateManager.isUpdateAvailable {
                // Update ready prompt button
                Button(action: {
                    updateManager.performInAppUpdate()
                }) {
                    HStack {
                        Image(systemName: "arrow.down.square.fill")
                        Text("Update Available (\(updateManager.latestVersion ?? ""))")
                        Spacer()
                        Text("Update Now")
                            .font(.caption)
                            .fontWeight(.semibold)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.blue.opacity(0.1))
                    .foregroundColor(.blue)
                }
                .buttonStyle(.plain)
                Divider()
            }

            // -----------------------------------------------------------------
            // MARK: Header & Master Volume (Wrapping Flow Capsules)
            // -----------------------------------------------------------------
            VStack(alignment: .leading, spacing: 8) {
                // Top Row: Dynamic 1-Click Selectable Wrapping Device Capsules & Mute All
                HStack(alignment: .top, spacing: 6) {
                    WrappingHStack(horizontalSpacing: 6, verticalSpacing: 6) {
                        if tapManager.availableOutputDevices.isEmpty {
                            OutputDeviceChip(
                                device: tapManager.currentOutputDevice ?? AudioOutputDevice(id: 0, name: "Output Device", uid: "default"),
                                isSelected: true,
                                onSelect: {}
                            )
                        } else {
                            ForEach(tapManager.availableOutputDevices) { device in
                                OutputDeviceChip(
                                    device: device,
                                    isSelected: tapManager.currentOutputDevice?.id == device.id,
                                    onSelect: {
                                        withAnimation(.easeInOut(duration: 0.15)) {
                                            tapManager.setDefaultOutputDevice(device)
                                        }
                                    }
                                )
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if !appManager.apps.isEmpty {
                        Button(action: toggleMuteAll) {
                            Text(isAllMuted ? "Unmute All" : "Mute All")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(.blue)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isAllMuted ? "Unmute all running applications" : "Mute all running applications")
                    }
                }
                .padding(.horizontal, 4)

                // Master Volume Slider Row: [Speaker Mute Button] [Slider] [Percentage]
                HStack(spacing: 8) {
                    // Master Speaker Mute Button
                    Button(action: toggleMasterMute) {
                        Image(systemName: isMasterMuted ? "speaker.slash.fill" : "speaker.wave.3.fill")
                            .foregroundColor(
                                (!isMasterVolumeSupported && !isMasterMuteSupported)
                                    ? .secondary.opacity(0.4)
                                    : (isMasterMuted ? .red : (isMasterMuteHovered ? .primary : .secondary))
                            )
                            .font(.system(size: 12))
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!isMasterVolumeSupported && !isMasterMuteSupported)
                    .onHover { hovering in
                        withAnimation(.easeInOut(duration: 0.12)) {
                            isMasterMuteHovered = hovering
                        }
                    }
                    .accessibilityLabel(isMasterMuted ? "Unmute system master volume" : "Mute system master volume")

                    // Custom Master Volume Slider
                    BoxySlider(
                        value: userMasterVolumeBinding,
                        tint: !isMasterVolumeSupported ? Color.gray.opacity(0.25) : (isMasterMuted ? Color.gray.opacity(0.35) : .blue),
                        onEditingChanged: { editing in
                            if editing {
                                isDraggingMasterSlider = true
                                if masterVolume > 0.001 {
                                    previousMasterVolume = masterVolume
                                }
                            } else {
                                isDraggingMasterSlider = false
                                if masterVolume > 0.001 {
                                    previousMasterVolume = masterVolume
                                }
                            }
                        },
                        onDoubleClick: {
                            applyUserMasterVolume(1.0)
                        }
                    )
                    .disabled(!isMasterVolumeSupported)
                    .opacity(isMasterVolumeSupported ? 1.0 : 0.45)
                    .accessibilityLabel("System Master Volume")
                    .accessibilityValue(isMasterVolumeSupported ? "\(Int(masterVolume * 100)) percent" : "Fixed output volume")
                    .accessibilityAdjustableAction { direction in
                        guard isMasterVolumeSupported else { return }
                        switch direction {
                        case .increment:
                            applyUserMasterVolume(min(masterVolume + 0.05, 1.0))
                        case .decrement:
                            applyUserMasterVolume(max(masterVolume - 0.05, 0.0))
                        @unknown default:
                            break
                        }
                    }

                    // Editable percentage readout (or Fixed label when hardware volume is unsupported)
                    if isMasterVolumeSupported {
                        EditableVolumeText(
                            volume: userMasterVolumeBinding,
                            isMuted: isMasterMuted,
                            onScrollStateChanged: { scrolling in
                                if scrolling {
                                    isDraggingMasterSlider = true
                                    if masterVolume > 0.001 {
                                        previousMasterVolume = masterVolume
                                    }
                                } else {
                                    isDraggingMasterSlider = false
                                    if masterVolume > 0.001 {
                                        previousMasterVolume = masterVolume
                                    }
                                }
                            }
                        )
                    } else {
                        Text("Fixed")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundColor(.secondary.opacity(0.6))
                            .frame(width: 36, height: 20, alignment: .trailing)
                            .help("Hardware volume control is not supported by this output device")
                    }
                }
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 6)
            .padding(.top, 8)
            .padding(.bottom, 6)
            .background(Color(NSColor.controlBackgroundColor).opacity(0.35))
            .onAppear {
                isPopoverVisible = true
                syncMasterStateFromSystem(tapManager.getSystemVolumeState())

                // Set up event-driven CoreAudio property listeners for master volume
                setupVolumeListeners()

                // Asynchronously query Launch at Login status
                Task { @MainActor in
                    checkLaunchAtLoginStatus()
                }
            }
            .onDisappear {
                isPopoverVisible = false
                // Remove listeners when the popover closes to conserve system resources
                removeVolumeListeners()
            }

            Divider()

            // -----------------------------------------------------------------
            // MARK: Permission Guidance Banner
            // -----------------------------------------------------------------
            if tapManager.isPermissionDenied {
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "lock.shield.fill")
                            .foregroundColor(.orange)
                            .font(.system(size: 16))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("System Audio Access Required")
                                .font(.caption)
                                .fontWeight(.semibold)
                                .foregroundColor(.primary)
                            Text("Grant Screen & System Audio Recording permission to adjust per-app volume.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    HStack(spacing: 8) {
                        Button(action: {
                            AudioTapManager.openSystemAudioPermissionSettings()
                        }) {
                            HStack(spacing: 4) {
                                Text("Open System Settings")
                                    .font(.caption)
                                    .fontWeight(.medium)
                                Image(systemName: "arrow.up.forward.app")
                                    .font(.caption2)
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.blue)
                            .cornerRadius(6)
                        }
                        .buttonStyle(.plain)

                        Button(action: {
                            tapManager.retryPermissionCheck()
                        }) {
                            Text("Check Again")
                                .font(.caption)
                                .fontWeight(.medium)
                                .foregroundColor(.primary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(Color.primary.opacity(0.1))
                                .cornerRadius(6)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(10)
                .background(Color.orange.opacity(0.12))
                .cornerRadius(8)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                Divider()
            }

            // -----------------------------------------------------------------
            // MARK: App Volume Mixer List
            // -----------------------------------------------------------------
            VStack(spacing: 0) {
                if appManager.apps.isEmpty {
                    // Empty state when no app is playing sound
                    VStack(spacing: 8) {
                        Image(systemName: "speaker.wave.2.slash.fill")
                            .font(.system(size: 26))
                            .foregroundColor(.secondary.opacity(0.6))
                        Text("No Audio Playing")
                            .font(.subheadline)
                            .fontWeight(.semibold)
                            .foregroundColor(.primary)
                        Text("Start sound in an app (e.g. Spotify, Chrome) to control its volume.")
                            .font(.caption2)
                            .multilineTextAlignment(.center)
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 20)

                        Button(action: {
                            AudioTapManager.openSystemAudioPermissionSettings()
                        }) {
                            Text("Check Permissions")
                                .font(.caption2)
                                .foregroundColor(.blue)
                                .underline()
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 2)
                    }
                    .padding(.vertical, 24)
                    .transition(.opacity)
                } else {
                    // List of apps currently producing sound
                    if appManager.apps.count <= 6 {
                        appRows
                            .transition(.opacity)
                    } else {
                        ScrollView(.vertical, showsIndicators: true) {
                            appRows
                        }
                        .frame(maxHeight: 280)
                        .transition(.opacity)
                    }
                }
            }
            .frame(width: 330)
            .animation(.easeInOut(duration: 0.2), value: appManager.apps.map { $0.pid })
            .onAppear {
                if tapManager.isPermissionDenied {
                    tapManager.retryPermissionCheck()
                }
                // Starts the live refresh timer and kicks off an immediate background app query
                appManager.setPopoverVisible(true)
            }
            .onDisappear {
                appManager.setPopoverVisible(false)
            }
            // Note: taps are not torn down when an app drops off the list (e.g. paused).
            // AudioTapManager's cleanup timer removes them on quit or after a long idle period,
            // avoiding costly aggregate-device rebuilds on every pause/resume.

            Divider()

            // -----------------------------------------------------------------
            // MARK: Footer (Quit & Version)
            // -----------------------------------------------------------------
            HStack(spacing: 8) {
                // Quit Button with Power Icon, ⌘Q Shortcut & Hover Effect
                Button(action: {
                    tapManager.removeAllTaps()
                    NSApplication.shared.terminate(nil)
                }) {
                    HStack(spacing: 6) {
                        Image(systemName: "power")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Quit")
                            .font(.caption)
                            .fontWeight(.medium)
                        Text("⌘Q")
                            .font(.caption2)
                            .foregroundColor(isQuitHovered ? .red.opacity(0.8) : .secondary.opacity(0.6))
                    }
                    .foregroundColor(isQuitHovered ? .red : .secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(isQuitHovered ? Color.red.opacity(0.1) : Color.clear)
                    .cornerRadius(6)
                }
                .buttonStyle(.plain)
                .keyboardShortcut("q", modifiers: .command)
                .accessibilityLabel("Quit MySound, Command Q")
                .onHover { hovering in
                    withAnimation(.easeInOut(duration: 0.12)) {
                        isQuitHovered = hovering
                    }
                }

                Spacer()

                // Subtle In-App Version Readout
                if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, !version.isEmpty {
                    Text("v\(version)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundColor(.secondary.opacity(0.5))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.04))
                        .cornerRadius(4)
                }

                // Settings Gear Button with Outline Box Hover Effect
                Button(action: {
                    showSettingsMenu()
                }) {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(isGearHovered ? .primary : .secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(isGearHovered ? Color.white.opacity(0.12) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(isGearHovered ? Color.white.opacity(0.18) : Color.clear, lineWidth: 0.5)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings")
                .onHover { hovering in
                    withAnimation(.easeInOut(duration: 0.1)) {
                        isGearHovered = hovering
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(NSColor.controlBackgroundColor).opacity(0.5))
        }
        .frame(width: 330)
        .background(VisualEffectView(material: .popover, blendingMode: .behindWindow))
        .preferredColorScheme(.dark)
        // Observe system volume change notifications posted from CoreAudio property listeners
        .onReceive(NotificationCenter.default.publisher(for: .mySoundSystemVolumeChanged)) { notification in
            if let state = notification.userInfo?["state"] as? SystemVolumeState {
                syncMasterStateFromSystem(state)
            }
        }
        // Re-register volume listeners when the default output device changes while popover is open
        .onChange(of: tapManager.currentOutputDevice?.id) { _, _ in
            if isPopoverVisible {
                setupVolumeListeners()
            }
            syncMasterStateFromSystem(tapManager.getSystemVolumeState())
        }
        // Re-register volume listeners after coreaudiod restarts even if the device ID matches
        .onChange(of: tapManager.halGeneration) { _, _ in
            if isPopoverVisible {
                setupVolumeListeners()
            }
            syncMasterStateFromSystem(tapManager.getSystemVolumeState())
        }
    }

    // -------------------------------------------------------------------------
    /// Per-app volume rows, shared by the compact and scrolling list layouts.
    private var appRows: some View {
        VStack(spacing: 3) {
            ForEach($appManager.apps) { $app in
                AppVolumeRow(
                    app: $app,
                    onVolumeChange: { newVolume in
                        tapManager.setVolume(for: app.pid, volume: newVolume)
                    },
                    onVolumeCommit: { finalVolume in
                        let vol = Double(finalVolume)
                        if finalVolume > 0.001 {
                            tapManager.volumeStore.setPreMuteVolume(app.pid, vol)
                            if let bundleID = app.bundleIdentifier {
                                tapManager.volumeStore.setPersistentPreMuteVolume(for: bundleID, volume: vol)
                                tapManager.volumeStore.setPersistentVolume(for: bundleID, volume: vol)
                            }
                        } else if let bundleID = app.bundleIdentifier {
                            tapManager.volumeStore.setPersistentVolume(for: bundleID, volume: 0.0)
                        }
                    }
                )
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
    }

    // -------------------------------------------------------------------------
    /// Registers or unregisters the app with macOS ServiceManagement for Launch at Login.
    private func toggleLaunchAtLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {
            AppLogger.shared.log("Could not update launch at login status: \(error)")
            checkLaunchAtLoginStatus()
        }
    }

    /// Queries the current Launch at Login registration status.
    private func checkLaunchAtLoginStatus() {
        isLaunchAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// Generates a crisp vector status dot image for NSMenuItem indicators.
    private func makeStatusDot(color: NSColor) -> NSImage {
        let size = NSSize(width: 14, height: 14)
        let image = NSImage(size: size, flipped: false) { rect in
            let dotDiameter: CGFloat = 8
            let dotRect = NSRect(
                x: (rect.width - dotDiameter) / 2,
                y: (rect.height - dotDiameter) / 2,
                width: dotDiameter,
                height: dotDiameter
            )
            color.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            return true
        }
        image.isTemplate = false
        return image
    }

    /// Displays the native macOS dropdown settings menu anchored to the gear button.
    private func showSettingsMenu() {
        let coordinator = SettingsMenuCoordinator.shared
        coordinator.onToggleLogin = {
            let nextState = !isLaunchAtLogin
            isLaunchAtLogin = nextState
            toggleLaunchAtLogin(nextState)
        }
        coordinator.onOpenPermissions = {
            AudioTapManager.openSystemAudioPermissionSettings()
        }
        coordinator.onCheckUpdates = {
            updateManager.checkForUpdates(manual: true)
        }
        coordinator.onOpenGitHub = {
            if let url = URL(string: "https://github.com/xuanmn/MySound") {
                NSWorkspace.shared.open(url)
            }
        }

        let menu = NSMenu()

        // 1. Start on Login
        let loginItem = NSMenuItem(
            title: "Start on Login",
            action: #selector(SettingsMenuCoordinator.toggleLogin),
            keyEquivalent: ""
        )
        loginItem.target = coordinator
        loginItem.image = isLaunchAtLogin
            ? makeStatusDot(color: .systemGreen)
            : makeStatusDot(color: NSColor(white: 0.55, alpha: 0.45))
        menu.addItem(loginItem)

        // 2. System Audio Permission
        let permItem = NSMenuItem(
            title: "System Audio Permission",
            action: #selector(SettingsMenuCoordinator.openPermissions),
            keyEquivalent: ""
        )
        permItem.target = coordinator
        permItem.image = !tapManager.isPermissionDenied
            ? makeStatusDot(color: .systemGreen)
            : makeStatusDot(color: .systemOrange)
        menu.addItem(permItem)

        menu.addItem(NSMenuItem.separator())

        // 3. Check for Updates
        let symConfig = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
        let updateItem = NSMenuItem(
            title: updateManager.isChecking ? "Checking for Updates..." : "Check for Updates",
            action: #selector(SettingsMenuCoordinator.checkUpdates),
            keyEquivalent: ""
        )
        updateItem.target = coordinator
        updateItem.isEnabled = !updateManager.isChecking && !updateManager.isDownloading
        updateItem.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil)?
            .withSymbolConfiguration(symConfig)
        menu.addItem(updateItem)

        // 4. GitHub Repository
        let gitHubItem = NSMenuItem(
            title: "GitHub Repository",
            action: #selector(SettingsMenuCoordinator.openGitHub),
            keyEquivalent: ""
        )
        gitHubItem.target = coordinator
        gitHubItem.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)?
            .withSymbolConfiguration(symConfig)
        menu.addItem(gitHubItem)

        // Anchor menu directly below the window so it drops down without taking up room on the app
        guard let window = NSApp.currentEvent?.window ?? NSApp.keyWindow ?? NSApp.windows.first(where: { $0.isVisible }),
              let contentView = window.contentView else { return }

        let menuSize = menu.size
        let rightMargin: CGFloat = 16
        let gap: CGFloat = 8

        let targetX = max(10, contentView.bounds.width - menuSize.width - rightMargin)
        let targetY: CGFloat = contentView.isFlipped ? (contentView.bounds.height + gap) : -gap

        menu.popUp(positioning: nil, at: NSPoint(x: targetX, y: targetY), in: contentView)
    }



    // MARK: - CoreAudio Volume/Mute Property Listeners
    // Event-driven callbacks replace polling timers, using zero CPU when idle.

    /// Registers CoreAudio HAL property listeners on the default output device for volume and mute state.
    private func setupVolumeListeners() {
        removeVolumeListeners() // Clean up any stale listeners on the previously tracked device

        guard let defaultOutputDeviceID = readDefaultOutputDeviceID() else { return }

        // Store the device ID so removeVolumeListeners() targets the correct device
        listenedDeviceID = defaultOutputDeviceID

        // Volume and mute changes re-read the full independent hardware state snapshot
        let block: AudioObjectPropertyListenerBlock = { [weak tapManager] _, _ in
            guard let tapManager = tapManager else { return }
            Task { @MainActor in
                let state = tapManager.getSystemVolumeState()
                NotificationCenter.default.post(name: .mySoundSystemVolumeChanged, object: nil, userInfo: ["state": state])
            }
        }

        // Volume property listener: prefer VirtualMainVolume, else VolumeScalar (main or channel 1)
        var volAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if !AudioObjectHasProperty(defaultOutputDeviceID, &volAddr) {
            volAddr.mSelector = kAudioDevicePropertyVolumeScalar
            if !AudioObjectHasProperty(defaultOutputDeviceID, &volAddr) {
                volAddr.mElement = 1
            }
        }
        if AudioObjectHasProperty(defaultOutputDeviceID, &volAddr),
           AudioObjectAddPropertyListenerBlock(defaultOutputDeviceID, &volAddr, DispatchQueue.main, block) == noErr {
            volumeListenerAddress = volAddr
            volumeListenerBlock = block
        }

        // Mute property listener
        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if !AudioObjectHasProperty(defaultOutputDeviceID, &muteAddr) {
            muteAddr.mElement = 1
        }
        if AudioObjectHasProperty(defaultOutputDeviceID, &muteAddr),
           AudioObjectAddPropertyListenerBlock(defaultOutputDeviceID, &muteAddr, DispatchQueue.main, block) == noErr {
            muteListenerAddress = muteAddr
            muteListenerBlock = block
        }
    }

    /// Unregisters CoreAudio volume and mute property listeners from the device they were registered on.
    private func removeVolumeListeners() {
        let deviceID = listenedDeviceID
        guard deviceID != 0 else { return }

        if var volAddr = volumeListenerAddress, let block = volumeListenerBlock {
            AudioObjectRemovePropertyListenerBlock(deviceID, &volAddr, DispatchQueue.main, block)
            volumeListenerAddress = nil
            volumeListenerBlock = nil
        }
        if var muteAddr = muteListenerAddress, let block = muteListenerBlock {
            AudioObjectRemovePropertyListenerBlock(deviceID, &muteAddr, DispatchQueue.main, block)
            muteListenerAddress = nil
            muteListenerBlock = nil
        }
        listenedDeviceID = 0
    }
}

// =============================================================================
// MARK: - Wrapping HStack Layout
// =============================================================================

/// A custom SwiftUI `Layout` that arranges subviews horizontally and wraps to subsequent lines
/// when available horizontal width is exceeded.
struct WrappingHStack: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let width = proposal.width ?? 330
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            let itemWidth = min(size.width, width)
            if currentX + itemWidth > width && currentX > 0 {
                maxRowWidth = max(maxRowWidth, currentX - horizontalSpacing)
                currentX = 0
                currentY += lineHeight + verticalSpacing
                lineHeight = 0
            }
            lineHeight = max(lineHeight, size.height)
            currentX += itemWidth + horizontalSpacing
        }
        maxRowWidth = max(maxRowWidth, currentX > 0 ? currentX - horizontalSpacing : 0)

        return CGSize(width: min(width, maxRowWidth), height: currentY + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        var currentX: CGFloat = bounds.minX
        var currentY: CGFloat = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            let itemWidth = min(size.width, bounds.width)
            if currentX + itemWidth > bounds.maxX && currentX > bounds.minX {
                currentX = bounds.minX
                currentY += lineHeight + verticalSpacing
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: currentX, y: currentY), proposal: ProposedViewSize(width: itemWidth, height: size.height))
            lineHeight = max(lineHeight, size.height)
            currentX += itemWidth + horizontalSpacing
        }
    }
}

// =============================================================================
// MARK: - Output Device Chip
// =============================================================================

/// `OutputDeviceChip` renders an individual interactive output device capsule button
/// with device-specific SF Symbol, localized device name, active state indicator,
/// and smooth hover brightening.
struct OutputDeviceChip: View {
    let device: AudioOutputDevice
    let isSelected: Bool
    let onSelect: () -> Void
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 5) {
                Image(systemName: device.iconName)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                    .foregroundColor(isSelected ? .primary : (isHovered ? .primary : .secondary))

                Text(device.name)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                    .foregroundColor(isSelected ? .primary : (isHovered ? .primary : .secondary))
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                Capsule(style: .continuous)
                    .fill(isSelected ? Color.primary.opacity(0.14) : (isHovered ? Color.primary.opacity(0.08) : Color.primary.opacity(0.04)))
            )
            .overlay(
                Capsule(style: .continuous)
                    .stroke(isSelected ? Color.primary.opacity(0.12) : Color.clear, lineWidth: 0.5)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .accessibilityLabel("\(device.name)\(isSelected ? ", currently active" : ", click to select")")
    }
}

// =============================================================================
// MARK: - App Volume Row
// =============================================================================

/// `AppVolumeRow` renders a polished 1-line application row with its icon, localized app name,
/// per-app speaker mute button, dynamic state-responsive custom slider, and percentage readout.
struct AppVolumeRow: View {
    @Binding var app: AppVolume
    var onVolumeChange: (Float) -> Void
    var onVolumeCommit: (Float) -> Void
    @EnvironmentObject private var appManager: AppManager
    @State private var previousVolume: Double = 0.5
    @State private var isHovered: Bool = false
    @State private var isScrubbing: Bool = false

    private func handleScrubStateChange(_ scrubbing: Bool) {
        if scrubbing {
            if !isScrubbing {
                isScrubbing = true
                if app.volume > 0.001 {
                    previousVolume = app.volume
                    VolumeStore.shared.setPreMuteVolume(app.pid, app.volume)
                    if let bundleID = app.bundleIdentifier {
                        VolumeStore.shared.setPersistentPreMuteVolume(for: bundleID, volume: app.volume)
                    }
                }
            }
        } else if isScrubbing {
            isScrubbing = false
            if app.volume > 0.001 {
                previousVolume = app.volume
            }
            onVolumeCommit(Float(app.volume))
        }
    }

    var body: some View {
        Group {
            let isActive = app.volume > 0.001 && appManager.activePIDs.contains(app.pid)
            let sliderTint: Color = {
                if app.volume <= 0.001 {
                    return Color.gray.opacity(0.3)
                } else if isActive {
                    return Color.blue
                } else {
                    return Color.secondary.opacity(0.35)
                }
            }()
            let speakerColor: Color = {
                if app.volume <= 0.001 {
                    return .red
                } else if isActive {
                    return .blue
                } else {
                    return .secondary
                }
            }()

            HStack(spacing: 5) {
                // Application Icon with Native Tooltip
                Image(nsImage: app.icon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 18, height: 18)
                    .cornerRadius(3)
                    .opacity(app.volume <= 0.001 ? 0.4 : 1.0)
                    .help(app.name)

                // Localized Application Name (full width without truncation)
                Text(app.name)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundColor(app.volume <= 0.001 ? .secondary.opacity(0.6) : (isActive ? .primary : .primary.opacity(0.85)))
                    .frame(width: 94, alignment: .leading)
                    .help(app.name)

                // Per-app Speaker Mute Button
                Button(action: {
                    if app.volume > 0.001 {
                        previousVolume = app.volume
                        VolumeStore.shared.setPreMuteVolume(app.pid, app.volume)
                        if let bundleID = app.bundleIdentifier {
                            VolumeStore.shared.setPersistentPreMuteVolume(for: bundleID, volume: app.volume)
                            VolumeStore.shared.setPersistentVolume(for: bundleID, volume: 0.0)
                        }
                        app.volume = 0
                    } else {
                        let restored = VolumeStore.shared.getPreMuteVolume(app.pid)
                            ?? app.bundleIdentifier.flatMap { VolumeStore.shared.getPersistentPreMuteVolume(for: $0) }
                            ?? app.bundleIdentifier.flatMap { VolumeStore.shared.getPersistentVolume(for: $0) }.flatMap { $0 > 0.001 ? $0 : nil }
                            ?? previousVolume
                        app.volume = restored > 0.001 ? restored : 0.5
                    }
                }) {
                    Image(systemName: app.volume <= 0.001 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .foregroundColor(speakerColor)
                        .font(.system(size: 11))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(app.volume <= 0.001 ? "Unmute \(app.name)" : "Mute \(app.name)")

                // Custom Application Volume Slider with Dynamic Accent Tint
                BoxySlider(
                    value: $app.volume,
                    tint: sliderTint,
                    onEditingChanged: handleScrubStateChange,
                    onDoubleClick: {
                        app.volume = 1.0
                    }
                )
                    .accessibilityLabel("\(app.name) volume")
                    .accessibilityValue("\(Int(app.volume * 100)) percent")
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment:
                            app.volume = min(app.volume + 0.05, 1.0)
                        case .decrement:
                            app.volume = max(app.volume - 0.05, 0.0)
                        @unknown default:
                            break
                        }
                    }
                    .animation(.easeInOut(duration: 0.2), value: isActive)

                // Editable percentage readout (click-to-type & hover scroll)
                EditableVolumeText(
                    volume: $app.volume,
                    isMuted: app.volume <= 0.001,
                    onScrollStateChanged: handleScrubStateChange
                )
            }
            .onChange(of: app.volume) { oldValue, newValue in
                onVolumeChange(Float(newValue))
                if !isScrubbing {
                    if newValue > 0.001 {
                        previousVolume = newValue
                    } else if oldValue > 0.001 {
                        previousVolume = oldValue
                        VolumeStore.shared.setPreMuteVolume(app.pid, oldValue)
                        if let bundleID = app.bundleIdentifier {
                            VolumeStore.shared.setPersistentPreMuteVolume(for: bundleID, volume: oldValue)
                        }
                    }
                    onVolumeCommit(Float(newValue))
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(isHovered ? Color.primary.opacity(0.05) : Color.clear)
            .cornerRadius(6)
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.12)) {
                    isHovered = hovering
                }
            }
            .animation(.easeInOut(duration: 0.15), value: app.volume <= 0.001)
            .onAppear {
                if app.volume > 0.001 {
                    previousVolume = app.volume
                    VolumeStore.shared.setPreMuteVolume(app.pid, app.volume)
                } else if let savedPreMute = VolumeStore.shared.getPreMuteVolume(app.pid)
                            ?? app.bundleIdentifier.flatMap({ VolumeStore.shared.getPersistentPreMuteVolume(for: $0) }),
                          savedPreMute > 0.001 {
                    previousVolume = savedPreMute
                }
            }
        }
    }
}

// =============================================================================
// MARK: - Editable Volume Text & Scroll Wheel Component
// =============================================================================

/// `ScrollWheelReceiverView` is an AppKit NSView that captures scroll wheel deltas and clicks,
/// and automatically sets a pointing hand cursor on hover.
final class ScrollWheelReceiverView: NSView {
    var onScroll: ((Double) -> Void)?
    var onClick: (() -> Void)?

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY
        if abs(delta) > 0.02 {
            let change: Double
            if event.hasPreciseScrollingDeltas {
                change = Double(delta) * 0.003
            } else {
                change = delta > 0 ? 0.02 : -0.02
            }
            onScroll?(change)
        } else {
            super.scrollWheel(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }
}

/// Bridges `ScrollWheelReceiverView` into SwiftUI.
struct ScrollWheelListener: NSViewRepresentable {
    var onScroll: (Double) -> Void
    var onClick: () -> Void

    func makeNSView(context: Context) -> ScrollWheelReceiverView {
        let view = ScrollWheelReceiverView()
        view.onScroll = onScroll
        view.onClick = onClick
        return view
    }

    func updateNSView(_ nsView: ScrollWheelReceiverView, context: Context) {
        nsView.onScroll = onScroll
        nsView.onClick = onClick
    }
}

/// `EditableVolumeText` displays the volume percentage readout and allows users to:
/// 1. Hover to reveal a subtle interactive badge with pointing hand cursor.
/// 2. Scroll with trackpad or mouse wheel to scrub volume smoothly.
/// 3. Click to open an inline numeric text field and type any exact percentage (0-100).
struct EditableVolumeText: View {
    @Binding var volume: Double
    var isMuted: Bool = false
    var onScrollStateChanged: ((Bool) -> Void)? = nil

    @State private var isHovered: Bool = false
    @State private var isEditing: Bool = false
    @State private var textInput: String = ""
    @State private var scrollSettleWorkItem: DispatchWorkItem?
    @FocusState private var isFocused: Bool

    var body: some View {
        ZStack {
            if isEditing {
                // Inline Numeric Input Field
                HStack(spacing: 0) {
                    TextField("", text: $textInput)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .multilineTextAlignment(.trailing)
                        .textFieldStyle(.plain)
                        .frame(width: 24)
                        .focused($isFocused)
                        .onChange(of: textInput) { _, newValue in
                            let sanitized = String(newValue.filter { $0.isASCII && $0.isNumber }.prefix(3))
                            if sanitized != newValue {
                                textInput = sanitized
                            }
                        }
                        .onSubmit {
                            commitEdit()
                        }
                        .onExitCommand {
                            cancelEdit()
                        }
                    Text("%")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 3)
                .padding(.vertical, 2)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(4)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color.blue, lineWidth: 1.2)
                )
                .shadow(color: Color.black.opacity(0.25), radius: 1, x: 0, y: 1)
            } else {
                // Formatted Percentage Readout with Scroll & Click Interceptor
                HStack(spacing: 0) {
                    Text("\(Int(round(volume * 100)))%")
                        .font(.system(size: 11, weight: .regular, design: .monospaced))
                        .foregroundColor(isMuted || volume <= 0.001 ? .secondary.opacity(0.5) : (isHovered ? .primary : .secondary))
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isHovered ? Color.white.opacity(0.12) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(isHovered ? Color.white.opacity(0.18) : Color.clear, lineWidth: 0.5)
                )
                .overlay(
                    ScrollWheelListener(
                        onScroll: { change in
                            if scrollSettleWorkItem == nil {
                                onScrollStateChanged?(true)
                            }
                            scrollSettleWorkItem?.cancel()
                            volume = min(1.0, max(0.0, volume + change))
                            let settle = DispatchWorkItem {
                                scrollSettleWorkItem = nil
                                onScrollStateChanged?(false)
                            }
                            scrollSettleWorkItem = settle
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: settle)
                        },
                        onClick: {
                            startEditing()
                        }
                    )
                )
                .onHover { hovering in
                    withAnimation(.easeInOut(duration: 0.1)) {
                        isHovered = hovering
                    }
                }
                .help("Click to type (0–100%) or scroll to adjust")
            }
        }
        .frame(width: 36, height: 20, alignment: .trailing)
        .onChange(of: isFocused) { _, focused in
            if !focused && isEditing {
                commitEdit()
            }
        }
        .onDisappear {
            if scrollSettleWorkItem != nil {
                scrollSettleWorkItem?.cancel()
                scrollSettleWorkItem = nil
                onScrollStateChanged?(false)
            }
        }
    }

    private func startEditing() {
        textInput = "\(Int(round(volume * 100)))"
        isEditing = true
        DispatchQueue.main.async {
            isFocused = true
        }
    }

    private func commitEdit() {
        let sanitized = textInput.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "%", with: "")
        if let intVal = Int(sanitized) {
            let clamped = min(100, max(0, intVal))
            volume = Double(clamped) / 100.0
        }
        isEditing = false
        isFocused = false
    }

    private func cancelEdit() {
        isEditing = false
        isFocused = false
    }
}

// =============================================================================
// MARK: - Custom macOS Boxy Slider Component
// =============================================================================

/// `BoxySlider` is a custom SwiftUI slider styled to match modern macOS system sliders:
/// - 4px continuous capsule horizontal track.
/// - Circular adaptive macOS knob handle with subtle drop shadow, hover brightening, and scale-on-drag physics.
/// - Smooth drag gesture with snap-to-edge boundaries.
struct BoxySlider: View {
    @Binding var value: Double
    var tint: Color = .blue
    var onEditingChanged: ((Bool) -> Void)? = nil
    var onDoubleClick: (() -> Void)? = nil

    @State private var isHovered: Bool = false
    @State private var isDragging: Bool = false

    private let trackHeight: CGFloat = 4
    private let thumbSize: CGFloat = 13

    var body: some View {
        GeometryReader { geometry in
            let totalWidth = geometry.size.width
            let usableWidth = max(totalWidth - thumbSize, 1)
            let percent = max(0, min(1, CGFloat(value)))
            let thumbX = percent * usableWidth
            let fillWidth = max(trackHeight, percent * usableWidth + (thumbSize / 2))

            ZStack(alignment: .leading) {
                // Background Track (Inactive Bar)
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.12))
                    .frame(height: trackHeight)

                // Filled Track (Active Color Bar)
                Capsule(style: .continuous)
                    .fill(tint)
                    .frame(width: fillWidth, height: trackHeight)

                // Circular Dark Mode Knob Handle
                Circle()
                    .fill(Color(white: 0.92))
                    .overlay(
                        Circle()
                            .stroke(isDragging || isHovered ? tint : Color.black.opacity(0.2), lineWidth: isDragging ? 1.5 : 1)
                    )
                    .shadow(color: Color.black.opacity(isDragging ? 0.35 : 0.2), radius: isDragging ? 2.5 : 1.5, x: 0, y: 1)
                    .frame(width: thumbSize, height: thumbSize)
                    .scaleEffect(isDragging ? 1.15 : (isHovered ? 1.08 : 1.0))
                    .animation(.easeInOut(duration: 0.12), value: isDragging)
                    .animation(.easeInOut(duration: 0.12), value: isHovered)
                    .offset(x: thumbX)
            }
            .frame(height: max(thumbSize + 4, 18), alignment: .center)
            .contentShape(Rectangle())
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.12)) {
                    isHovered = hovering
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        if !isDragging {
                            isDragging = true
                            onEditingChanged?(true)
                        }
                        let locationX = gesture.location.x - (thumbSize / 2)
                        var newPercent = max(0, min(1, Double(locationX / usableWidth)))
                        // Snap to clean 0% or 100% near edges
                        if newPercent < 0.005 {
                            newPercent = 0.0
                        } else if newPercent > 0.995 {
                            newPercent = 1.0
                        }
                        value = newPercent
                    }
                    .onEnded { _ in
                        if isDragging {
                            isDragging = false
                            onEditingChanged?(false)
                        }
                    }
            )
            .highPriorityGesture(
                TapGesture(count: 2).onEnded {
                    if isDragging {
                        isDragging = false
                        onEditingChanged?(false)
                    }
                    onDoubleClick?()
                }
            )
        }
        .frame(height: max(thumbSize + 4, 18))
        .onDisappear {
            if isDragging {
                isDragging = false
                onEditingChanged?(false)
            }
        }
    }
}



// =============================================================================
// MARK: - Native Frosted Glass Visual Effect
// =============================================================================

/// `VisualEffectView` bridges AppKit's `NSVisualEffectView` to SwiftUI, providing native macOS
/// frosted-glass popover materials and translucency behind the window.
struct VisualEffectView: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.appearance = NSAppearance(named: .darkAqua)
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.appearance = NSAppearance(named: .darkAqua)
    }
}
