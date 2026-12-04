---
name: build-and-release
description: Build Apple Silicon (arm64) macOS binaries, sign with entitlements, package DMG & ZIP artifacts, and bump versions for MySound.
---

# Build and Release Skill

This skill guides the automated compilation, code-signing, packaging, and version bumping workflow for the MySound macOS application.

## Workflow

### 1. Update Version Information & Commit Conventions
If cutting a new release, bump the version string, pin `downloadUrl` to the matching release tag, and update release notes in [version.json](file:///Users/xuanmn/Developer/MySound/version.json):
```json
{
  "version": "2.1.1",
  "downloadUrl": "https://github.com/xuanmn/MySound/releases/download/v2.1.1/MySound.zip",
  "releaseNotes": "Summary of changes..."
}
```

When authoring commits and pull requests, use standard prefixes so GitHub's release notes engine ([.github/release.yml](file:///Users/xuanmn/Developer/MySound/.github/release.yml)) automatically groups them into feature categories:
- `feat:` or `feature:` → **🚀 New Features**
- `ui:` or `ux:` → **🎨 UI & User Experience**
- `perf:` or `audio:` → **⚡ Audio Engine & Performance**
- `fix:` or `bugfix:` → **🐛 Bug Fixes & Stability**
- `build:` or `ci:` → **📦 Build, Packaging & Distribution**
- `refactor:` or `chore:` → **🛠 Maintenance & Refactoring**


### 2. Compile Apple Silicon Binary and Package
Run the build script to compile the native `arm64` target, bundle the app, sign with entitlements, and produce DMG and ZIP installers:
```bash
./build.sh
```

For production builds with Developer ID & Notarization:
```bash
DEVELOPER_ID="Developer ID Application: Your Name (TEAM_ID)" NOTARIZE_PROFILE="YourProfile" ./build.sh
```

### 3. Verify Artifacts & Entitlements
Ensure all output artifacts exist and entitlements are properly embedded:
```bash
# Check generated outputs
ls -lh build/MySound.app build/MySound.dmg build/MySound.zip

# Verify security entitlements (audio capture, audio input, sandbox false)
codesign --verify --deep --strict build/MySound.app
codesign -d --entitlements - --xml build/MySound.app

# Verify Apple Silicon (arm64) architecture
file build/MySound.app/Contents/MacOS/MySound
lipo -info build/MySound.app/Contents/MacOS/MySound
```

### 4. Test Local Execution
Verify the newly compiled build opens cleanly without crashing:
```bash
killall MySound 2>/dev/null || true
open build/MySound.app
```
