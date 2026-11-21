---
name: coreaudio-debug
description: Diagnose CoreAudio process tap errors, permission issues (TCC/System Audio Recording), and routing state in MySound.
---

# CoreAudio Debugging Skill

This skill guides diagnostic and debugging procedures for CoreAudio process taps (`CATapDescription`), aggregate devices, and macOS TCC privacy permissions.

## Common Issues & Diagnostics

### 1. Process Tap Creation Failures (`OSStatus` Errors)
When `AudioHardwareCreateProcessTap` returns a non-zero OSStatus code:
- Check `~/Library/Logs/MySound.log` for runtime status codes:
  ```bash
  tail -n 100 ~/Library/Logs/MySound.log
  ```
- **Error `-50` (`paramErr`):** Invalid `CATapDescription` or targeting a PID that no longer produces audio.
- **Error `560947818` / `'!obj'` (`kAudioHardwareBadObjectError`):** The target `AudioObjectID` is invalid or defunct.
- **Error `560227702` / `'!dev'` (`kAudioHardwareBadDeviceError`):** The specified audio device ID or UID is invalid.
- **Error `1852797029` / `'nope'` (`kAudioHardwareIllegalOperationError`), `1701737535` / `'ent?'`, or `-66753`:** Missing System Audio Recording TCC permission or required entitlements.
- **Error `1937010544` / `'stop'` (`kAudioHardwareNotRunningError`):** Audio hardware service or device stream is inactive.

### 2. TCC / Permission Verification
MySound requires macOS System Audio Recording permission:
- Check entitlements embedded in the compiled app:
  ```bash
  codesign -d --entitlements - --xml build/MySound.app
  ```
  Ensure `com.apple.security.system-audio-capture` and `com.apple.security.device.audio-input` are `true`.
- Reset TCC permissions if testing clean onboarding state:
  ```bash
  tccutil reset All com.xuanmn.mysound
  ```

### 3. Real-Time Audio Safety Checklist
When modifying [AudioTapManager.swift](file:///Users/xuanmn/Developer/MySound/Sources/AudioTapManager.swift) or [AudioDSP.swift](file:///Users/xuanmn/Developer/MySound/Sources/AudioDSP.swift):
- [ ] No allocations (`malloc`, Swift `Array`/`String` copies) inside the IO render callback.
- [ ] No Obj-C messaging, Swift actor hops, logging (`print`/`NSLog`), or locks (`DispatchQueue.sync`, `OSAllocatedUnfairLock`, `os_unfair_lock`).
- [ ] Share gain and activity timestamps exclusively via relaxed atomics (`TapControl` / `RTAtomics.h`).
- [ ] Vector gain adjustments use Accelerate (`vDSP_vsmul` / `vDSP_vsma`).
