# MySound — AI Developer & Agent Guide

## 1. Tech Stack & Runtimes

- **Language & Runtime:** Swift 6 (`-swift-version 6 -strict-concurrency=complete`, compiled natively targeting macOS 14.2+ Sonoma & macOS 15.0+ Sequoia; Apple Silicon `arm64`).
- **Core Frameworks & APIs:**
  - `SwiftUI`: Menu bar popover window interface (`MenuBarExtra` with `.window` style).
  - `AppKit` / `Cocoa`: macOS lifecycle, `NSWorkspace` notifications (app launch/termination/wake), `NSImage` icon caching.
  - `CoreAudio` / `AudioToolbox`: macOS 14.2+ CoreAudio Process Taps (`CATapDescription`, `AudioHardwareCreateProcessTap`, `AudioHardwareCreateAggregateDevice`), Audio HAL listeners, dynamic aggregate output switching, `VirtualMainVolume` master control.
  - `Accelerate` (`vDSP`): Real-time SIMD audio buffer volume gain scaling and channel layout processing.
  - `ServiceManagement`: Native background login item management via `SMAppService`.
  - `Combine` / `Foundation`: Reactive state management (`ObservableObject`, `@Published`), ephemeral `URLSession` for un-cached update checks.
- **Dependency Management:** Zero external dependencies (no SPM, CocoaPods, or Carthage). All linking is against native macOS system SDK frameworks via `swiftc`.
- **Build & Distribution Tooling:** Standalone Bash scripts (`build.sh`, `install.sh`) leveraging `swiftc`, `codesign`, `diskutil`/`hdiutil`, `ditto`, `plutil`, and `xcrun notarytool`.

---

## 2. Key Commands

### Build & Package
```bash
# Build Apple Silicon (arm64) binary, ad-hoc sign, and package DMG + ZIP into build/
./build.sh

# Build and sign with an official Apple Developer ID certificate
DEVELOPER_ID="Developer ID Application: Your Name (ID)" ./build.sh

# Build, sign, and submit for Apple Notarization
NOTARIZE_PROFILE="MyProfile" DEVELOPER_ID="Developer ID Application: Your Name (ID)" ./build.sh
```

### Run & Manage Locally
```bash
# Launch local build from workspace
open build/MySound.app

# Terminate running MySound process
killall MySound 2>/dev/null || true

# Test 1-line installation script locally (installs to /Applications)
./install.sh
```

### Testing & Verification
```bash
# Run unit test suite (use -Onone so assert() statements are evaluated)
swiftc -Onone -swift-version 6 -strict-concurrency=complete -import-objc-header Sources/RTAtomics.h -o build/test_runner Sources/AppLogger.swift Sources/AudioDSP.swift Sources/VolumeStore.swift Sources/AudioOutputDevice.swift Sources/AudioTapManager.swift Sources/VolumeControlView.swift Sources/UpdateManager.swift Tools/test_runner.swift && ./build/test_runner
```

### Debugging & Diagnostics
```bash
# Stream live application and CoreAudio HAL diagnostic logs
tail -f ~/Library/Logs/MySound.log

# Verify code signature & active entitlements on the compiled bundle
codesign --verify --deep --strict build/MySound.app
codesign -d --entitlements - --xml build/MySound.app
```

---

## 3. Project Structure & Architecture

```
MySound/
├── AGENT.md                 # Agent context, architecture guide, and conventions
├── .agentignore             # Files/folders excluded from agent context
├── Entitlements.plist       # macOS security entitlements (audio capture, audio input, sandbox disabled)
├── version.json             # Single source of truth for release versioning and changelog
├── build.sh                 # Apple Silicon (arm64) compiler, bundler, code signer, and DMG/ZIP packager
├── install.sh               # 1-line curl/bash installer for end-users
├── Resources/               # Application icons (.icns, .png) and assets
└── Sources/
    ├── App.swift            # Main entry point (@main MySoundApp); menu bar extra popover setup & NSApplicationDelegateAdaptor for clean shutdown
    ├── AppLogger.swift      # Lightweight async file logger to ~/Library/Logs/MySound.log with rotation
    ├── AudioDSP.swift       # Pure real-time Float32 SIMD audio buffer processor & C IOProc callback
    ├── AudioOutputDevice.swift # Hardware audio output device model (AudioDeviceID, name, UID, icon)
    ├── AudioTapManager.swift# CoreAudio engine: Process Taps, HAL lifecycle recovery, device routing & master volume/mute
    ├── RTAtomics.h          # C11/Clang relaxed atomic load/store helpers bridged into TapControl
    ├── VolumeStore.swift    # OSAllocatedUnfairLock volume store, activity tracker & atomic TapControl
    ├── VolumeControlView.swift # SwiftUI UI: AppManager (off-main discovery), master & per-app sliders, output picker
    └── UpdateManager.swift  # Auto-updater: version.json & GitHub Releases fetching, verified ZIP extraction & relaunch
```

### Core Architecture Flow
1. **Audio Tap Lifecycle (`AudioTapManager.swift`)**:
   - Intercepts audio output of running apps by PID using `CATapDescription` (`AudioHardwareCreateProcessTap`).
   - Mutes default app output and routes intercepted buffers into a virtual Aggregate Device targeting the selected physical output.
   - Applies volume gain scaling on raw PCM buffers inside the real-time audio callback using `vDSP_vsmul`.
2. **App Discovery & UI State (`VolumeControlView.swift` / `AppManager`)**:
   - `AppManager` monitors active audio processes using event-driven CoreAudio HAL (`'piro'`) & `NSWorkspace` notifications, plus a 2.0s timer active only while the popover is visible.
   - State flows down to SwiftUI view hierarchy via `ObservableObject` singletons (`AudioTapManager.shared`, `AppManager.shared`, `UpdateManager.shared`).
3. **Distribution & Version Sync (`version.json` + `build.sh`)**:
   - `version.json` defines the canonical version string. `build.sh` extracts this version at compile time to stamp `Info.plist`.

---

## 4. Coding Standards & Invariants

- **Swift Concurrency & Actor Isolation:**
  - UI updates and `@Published` properties MUST be executed on `@MainActor`.
  - Non-isolated state shared across threads must conform to `Sendable` or `@unchecked Sendable` with explicit lock synchronization (e.g., `VolumeStore` and `AudioActivityTracker` using `OSAllocatedUnfairLock`).
  - Never capture `@MainActor` context inside non-`@Sendable` background work items or CoreAudio C/Obj-C callbacks (use `Task.detached` and `@convention(c)` `AudioDeviceCreateIOProcID`).
- **Real-Time Audio Safety Rules (`AudioTapManager.swift`, `AudioDSP.swift`):**
  - The CoreAudio IO callback runs on a high-priority real-time thread.
  - **NEVER** allocate memory (`malloc`, Swift `Array`/`String` copies), call Objective-C runtime methods, invoke Swift actor hops, log, or acquire locks in the audio callback.
  - Use `TapControl` (`RTAtomics.h` relaxed atomics) for lock-free per-tap gain and activity reads/writes in the audio callback, and `VolumeStore` (`OSAllocatedUnfairLock`) for non-RT thread-safe state synchronization.
- **Error Handling & Resilience:**
  - Check CoreAudio `OSStatus` codes explicitly; log failures via `AppLogger.shared.log(...)` and provide graceful fallbacks.
  - In `UpdateManager.swift`, try unmetered static `version.json` first before falling back to rate-limited GitHub REST API.
- **Formatting & Style:**
  - Structure all Swift files with clear `// MARK: - <Section Name>` dividers.
  - Document all public and internal classes, structs, and methods with three-slash docstrings (`///`).
  - Follow standard Swift naming conventions: PascalCase for types/protocols, camelCase for properties/methods.
