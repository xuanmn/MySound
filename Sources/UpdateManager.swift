import Foundation
import AppKit
import os

// MARK: - Data Models

/// `UpdateInfo` represents the lightweight JSON schema hosted at `version.json` on the main branch.
/// Used for quick and direct version discovery without hitting GitHub REST API rate limits.
struct UpdateInfo: Codable {
    /// The latest release version tag string (e.g. "1.3.0" or "v1.3.0").
    let version: String
    /// Direct HTTPS URL to download the new `.zip` archive.
    let downloadUrl: String
}

/// `GitHubAsset` models an individual release artifact attached to a GitHub Release.
struct GitHubAsset: Codable {
    /// File name of the asset (e.g. "MySound.zip").
    let name: String
    /// Direct public download link for the asset.
    let browserDownloadUrl: String
}

/// `GitHubRelease` represents the JSON response returned by the GitHub Releases API:
/// `GET https://api.github.com/repos/xuanmn/MySound/releases/latest`
struct GitHubRelease: Codable {
    /// Git tag name of the latest release (e.g. "v1.3.0").
    let tagName: String
    /// Web page URL for the release on GitHub.
    let htmlUrl: String
    /// List of binary assets attached to this release.
    let assets: [GitHubAsset]?
}

/// Typed errors for `UpdateManager`'s in-app update pipeline so security/integrity rejections
/// are strictly distinguished from operational/network failures and never auto-open a rejected URL.
enum UpdateError: LocalizedError, Equatable, Sendable {
    case downloadFailed(statusCode: Int)
    case extractionFailed
    case missingAppBundle
    case invalidBundle
    case untrustedRedirect(host: String?)
    case signatureVerificationFailed
    case unwritableDestination(path: String)
    case versionMismatch(extracted: String?, expected: String)
    case missingEntitlement
    case signingIdentityMismatch

    /// `true` when the update was blocked due to a security or integrity gate.
    /// Security rejections must NEVER open the download URL in a browser.
    var isSecurityRejection: Bool {
        switch self {
        case .invalidBundle, .untrustedRedirect, .signatureVerificationFailed, .missingEntitlement, .signingIdentityMismatch:
            return true
        case .downloadFailed, .extractionFailed, .missingAppBundle, .unwritableDestination, .versionMismatch:
            return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .downloadFailed(let statusCode):
            return "Failed to download update package (HTTP status \(statusCode)). Please ensure a release asset is published on GitHub."
        case .extractionFailed:
            return "Failed to extract update package."
        case .missingAppBundle:
            return "No .app bundle found inside update package."
        case .invalidBundle:
            return "Extracted update bundle is invalid or corrupted."
        case .untrustedRedirect(let host):
            if let host = host {
                return "Update download attempted to redirect to an untrusted host (\(host))."
            }
            return "Update download redirected to an untrusted host."
        case .signatureVerificationFailed:
            return "Downloaded update failed code signature verification."
        case .unwritableDestination(let path):
            return "Cannot write to \(path). Please update manually or move MySound.app to ~/Applications."
        case .versionMismatch(let extracted, let expected):
            return "Downloaded package version (\(extracted ?? "unknown")) does not match expected update (\(expected)). The GitHub release may still be publishing — please try again shortly."
        case .missingEntitlement:
            return "Downloaded update is missing required system-audio-capture entitlements."
        case .signingIdentityMismatch:
            return "Downloaded update was not signed by the same developer identity as the installed app."
        }
    }
}

// MARK: - Update Manager

/// `UpdateManager` manages automated update checking, downloading, extracting,
/// and seamless in-place application relaunching for MySound.
@MainActor
class UpdateManager: ObservableObject {
    /// Shared singleton instance accessible throughout the app.
    static let shared = UpdateManager()
    
    // Published UI state variables bound to SwiftUI views
    @Published var isUpdateAvailable = false
    @Published var latestVersion: String?
    @Published var updateURL: URL?
    @Published var isChecking = false
    @Published var isDownloading = false
    @Published var downloadProgress: Double = 0.0
    @Published var updateStatus: String?
    
    /// Primary endpoint: raw static version file in GitHub repository.
    private let versionURL = URL(string: "https://raw.githubusercontent.com/xuanmn/MySound/main/version.json")!
    
    /// Secondary fallback endpoint: official GitHub REST API for latest release.
    private let githubApiURL = URL(string: "https://api.github.com/repos/xuanmn/MySound/releases/latest")!

    /// Human-readable GitHub Releases page opened on operational fallback (never auto-downloading a rejected `.zip`).
    nonisolated static let githubReleasesPageURL = URL(string: "https://github.com/xuanmn/MySound/releases")!
    
    /// Single shared ephemeral URLSession.
    ///
    /// Why ephemeral?
    /// - Prevents local and remote HTTP caching so update checks always see the freshest metadata.
    /// - Reuses underlying TCP/TLS connection pool across checks instead of spinning up new sessions.
    private nonisolated static let ephemeralSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: config)
    }()
    
    // MARK: - Update Checking
    
    /// Checks for newer releases asynchronously.
    /// - Parameter manual: If `true`, pops up user-facing alerts (used when triggered via Settings menu).
    ///                     If `false`, operates silently in the background (used on startup).
    func checkForUpdates(manual: Bool = false) {
        // Prevent concurrent checks or checking while already downloading
        guard !isChecking && !isDownloading else { return }
        
        isChecking = true
        
        Task {
            // Strategy 1: Attempt to fetch raw version.json (fastest, unmetered)
            if let updateInfo = await fetchVersionJson() {
                self.processUpdate(version: updateInfo.version, downloadUrl: updateInfo.downloadUrl, manual: manual)
                self.isChecking = false
                return
            }
            
            // Strategy 2: Fallback to GitHub Releases API if version.json is unavailable
            if let release = await fetchGitHubRelease() {
                let cleanVersion = release.tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
                // Locate the .zip asset in the release, or fallback to the GitHub HTML URL
                let zipAssetUrl = release.assets?.first(where: { $0.name.lowercased().hasSuffix(".zip") })?.browserDownloadUrl ?? release.htmlUrl
                self.processUpdate(version: cleanVersion, downloadUrl: zipAssetUrl, manual: manual)
                self.isChecking = false
                return
            }
            
            // Neither endpoint succeeded
            self.isChecking = false
            if manual {
                self.showErrorAlert(error: "Could not fetch update info. Push version.json to your main branch or create a Release on GitHub.")
            } else {
                AppLogger.shared.log("Update check: Remote version file not found on GitHub yet.")
            }
        }
    }
    
    /// Fetches and decodes the static `version.json` file from GitHub raw storage.
    private func fetchVersionJson() async -> UpdateInfo? {
        do {
            var request = URLRequest(url: versionURL)
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            let (data, response) = try await Self.ephemeralSession.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else { return nil }
            return try JSONDecoder().decode(UpdateInfo.self, from: data)
        } catch {
            return nil
        }
    }
    
    /// Fetches and decodes the latest release object from GitHub's REST API.
    private func fetchGitHubRelease() async -> GitHubRelease? {
        do {
            var request = URLRequest(url: githubApiURL)
            request.setValue("application/vnd.github.v3+json", forHTTPHeaderField: "Accept")
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            let (data, response) = try await Self.ephemeralSession.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else { return nil }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(GitHubRelease.self, from: data)
        } catch {
            return nil
        }
    }
    
    /// Compares the remote version with the local running app version and updates published properties.
    private func processUpdate(version: String, downloadUrl: String, manual: Bool) {
        let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        
        if Self.isVersionNewer(newVersion: version, currentVersion: currentVersion) {
            guard let parsedURL = URL(string: downloadUrl), Self.isTrustedUpdateURL(parsedURL) else {
                AppLogger.shared.log("Rejected untrusted update URL: \(downloadUrl)")
                if manual {
                    self.showErrorAlert(error: "Update metadata contained an untrusted download URL.")
                }
                return
            }
            self.isUpdateAvailable = true
            self.latestVersion = version
            self.updateURL = parsedURL
            
            if manual {
                self.showUpdateAlert(version: version)
            }
        } else if manual {
            self.showNoUpdateAlert()
        }
    }

    /// Validates that an update URL uses HTTPS on a trusted GitHub host for this repository,
    /// rejecting userinfo, non-443 ports, and raw or percent-encoded path traversal.
    /// - Parameter allowRedirectCDNHosts: Set to `true` ONLY when validating HTTP redirect targets
    ///   (GitHub release asset CDN hosts `objects.githubusercontent.com` and `release-assets.githubusercontent.com`).
    ///   Initial metadata URLs must originate from `github.com/xuanmn/MySound/...` or `raw.githubusercontent.com/xuanmn/MySound/...`.
    nonisolated static func isTrustedUpdateURL(_ url: URL, allowRedirectCDNHosts: Bool = false) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              (url.port == nil || url.port == 443),
              let host = url.host?.lowercased() else {
            return false
        }
        let decodedPath = url.path
        if url.pathComponents.contains("..") || decodedPath.split(separator: "/").contains("..") {
            return false
        }
        let normalizedPath = (decodedPath as NSString).standardizingPath.lowercased()
        if normalizedPath.split(separator: "/").contains("..") {
            return false
        }
        switch host {
        case "github.com", "raw.githubusercontent.com":
            return normalizedPath.hasPrefix("/xuanmn/mysound/")
        case "objects.githubusercontent.com", "release-assets.githubusercontent.com":
            return allowRedirectCDNHosts
        default:
            return false
        }
    }

    /// Parses XML entitlements output from `codesign -d --entitlements - --xml` and verifies that
    /// `com.apple.security.system-audio-capture` is explicitly set to boolean `true`.
    nonisolated static func hasSystemAudioCaptureEntitlement(inXML xml: String) -> Bool {
        let trimmed: Substring
        if let xmlStart = xml.range(of: "<?xml") {
            trimmed = xml[xmlStart.lowerBound...]
        } else if let plistStart = xml.range(of: "<plist") {
            trimmed = xml[plistStart.lowerBound...]
        } else {
            return false
        }
        guard let data = String(trimmed).data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let value = plist["com.apple.security.system-audio-capture"] as? Bool else {
            return false
        }
        return value
    }

    /// Determines whether an update failure should open the human-readable GitHub Releases page in a browser.
    /// Security/integrity rejections MUST return `false` so rejected artifacts are never handed to the user.
    nonisolated static func shouldOpenBrowserFallback(for error: Error) -> Bool {
        if let updateError = error as? UpdateError {
            return !updateError.isSecurityRejection
        }
        return true
    }

    private struct ParsedSemVer {
        let core: [Int]
        let prerelease: [String]
    }

    private nonisolated static func parseUnsignedDecimalInt<S: StringProtocol>(_ segment: S) -> Int? {
        guard !segment.isEmpty,
              segment.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        return Int(segment)
    }

    private nonisolated static func parseSemVer(_ raw: String) -> ParsedSemVer? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.first == "v" || trimmed.first == "V" {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }

        // Strip +build metadata (SemVer 2.0.0 §10: build metadata does not affect precedence)
        let withoutBuild = trimmed.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)[0]
        let parts = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let corePart = String(parts[0])
        let coreSegments = corePart.split(separator: ".", omittingEmptySubsequences: false)
        guard !coreSegments.isEmpty else { return nil }

        var coreInts: [Int] = []
        coreInts.reserveCapacity(coreSegments.count)
        for seg in coreSegments {
            guard let val = parseUnsignedDecimalInt(seg) else { return nil }
            coreInts.append(val)
        }

        let prerelease: [String]
        if parts.count > 1 {
            guard !parts[1].isEmpty else { return nil }
            let preSegments = parts[1].split(separator: ".", omittingEmptySubsequences: false)
            guard preSegments.allSatisfy({ !$0.isEmpty }) else { return nil }
            prerelease = preSegments.map(String.init)
        } else {
            prerelease = []
        }

        return ParsedSemVer(core: coreInts, prerelease: prerelease)
    }

    /// Compares two SemVer 2.0.0 strings (e.g. "2.0.0" > "2.0.0-beta.1" > "1.8.0").
    /// Handles optional leading "v"/"V", differing core segment lengths ("2.0" == "2.0.0"),
    /// prerelease precedence, and ignored "+build" metadata.
    nonisolated static func isVersionNewer(newVersion: String, currentVersion: String) -> Bool {
        guard let newSemVer = parseSemVer(newVersion),
              let currentSemVer = parseSemVer(currentVersion) else {
            return false
        }

        let maxCount = max(newSemVer.core.count, currentSemVer.core.count)
        for i in 0..<maxCount {
            let newComponent = i < newSemVer.core.count ? newSemVer.core[i] : 0
            let currentComponent = i < currentSemVer.core.count ? currentSemVer.core[i] : 0
            if newComponent > currentComponent { return true }
            if newComponent < currentComponent { return false }
        }

        // Core versions are equal — apply SemVer 2.0.0 §11 prerelease precedence
        let newPre = newSemVer.prerelease
        let curPre = currentSemVer.prerelease
        if newPre.isEmpty && curPre.isEmpty { return false }
        if newPre.isEmpty && !curPre.isEmpty { return true }  // Stable release > prerelease
        if !newPre.isEmpty && curPre.isEmpty { return false } // Prerelease < stable release

        let preMax = max(newPre.count, curPre.count)
        for i in 0..<preMax {
            if i >= curPre.count { return true }
            if i >= newPre.count { return false }
            let lhs = newPre[i]
            let rhs = curPre[i]
            if lhs == rhs { continue }
            switch (parseUnsignedDecimalInt(lhs), parseUnsignedDecimalInt(rhs)) {
            case let (lInt?, rInt?):
                return lInt > rInt
            case (_?, nil):
                return false // Numeric identifiers have lower precedence than non-numeric
            case (nil, _?):
                return true
            case (nil, nil):
                return lhs > rhs
            }
        }
        return false
    }

    /// Validates that an extracted bundle's `CFBundleShortVersionString` is strictly newer than the
    /// currently running version and not older than the expected remote release version (preventing
    /// downgrade/infinite update loops during CI release windows).
    nonisolated static func isExtractedVersionAcceptable(
        extractedVersion: String?,
        currentVersion: String,
        expectedVersion: String?
    ) -> Bool {
        guard let extracted = extractedVersion,
              parseSemVer(extracted) != nil,
              isVersionNewer(newVersion: extracted, currentVersion: currentVersion) else {
            return false
        }
        if let expected = expectedVersion, parseSemVer(expected) != nil {
            if isVersionNewer(newVersion: expected, currentVersion: extracted) {
                return false
            }
        }
        return true
    }

    /// Resolves the concrete ZIP download URL, preferring the immutable versioned tag URL
    /// (`/releases/download/v<ver>/MySound.zip`) when metadata points to `/releases/latest/download/`
    /// or a releases HTML page and a valid SemVer `expectedVersion` is known.
    nonisolated static func resolvedDownloadURL(from downloadURL: URL, expectedVersion: String?) -> URL {
        let cleanVer = expectedVersion?
            .trimmingCharacters(in: CharacterSet(charactersIn: "vV \t\n\r"))
        let hasValidVersion = cleanVer.flatMap { parseSemVer($0) } != nil

        let abs = downloadURL.absoluteString
        if abs.contains("github.com/xuanmn/MySound/releases/latest/download/"),
           hasValidVersion, let ver = cleanVer,
           let pinned = URL(string: "https://github.com/xuanmn/MySound/releases/download/v\(ver)/MySound.zip") {
            return pinned
        }
        if downloadURL.pathExtension.lowercased() == "zip" || abs.contains("/releases/download/") {
            return downloadURL
        }
        if abs.contains("github.com/xuanmn/MySound/releases") {
            if hasValidVersion, let ver = cleanVer,
               let pinned = URL(string: "https://github.com/xuanmn/MySound/releases/download/v\(ver)/MySound.zip") {
                return pinned
            }
            return URL(string: "https://github.com/xuanmn/MySound/releases/latest/download/MySound.zip") ?? downloadURL
        }
        return downloadURL
    }

    /// Parses the `TeamIdentifier=<id>` line from `codesign -dv` output, returning `nil` for ad-hoc / unset builds.
    nonisolated static func parseTeamIdentifier(fromCodesignOutput output: String) -> String? {
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("TeamIdentifier=") {
                let value = String(line.dropFirst("TeamIdentifier=".count)).trimmingCharacters(in: .whitespaces)
                if value.isEmpty || value.lowercased() == "not set" {
                    return nil
                }
                return value
            }
        }
        return nil
    }

    /// Enforces signing-identity continuity (failing closed on empty/unparseable `codesign -dv` output):
    /// - If the currently running app is signed with a non-adhoc Developer ID (`TeamIdentifier`),
    ///   the downloaded update MUST also be non-adhoc and signed by the exact same `TeamIdentifier`.
    /// - If the currently running app is explicitly recognized as `Signature=adhoc`, either ad-hoc or
    ///   Developer ID updates are accepted.
    /// - If the current bundle's signature metadata cannot be parsed as either ad-hoc or Developer ID,
    ///   fail closed (`false`).
    nonisolated static func isSigningIdentityCompatible(
        currentCodesignOutput: String,
        candidateCodesignOutput: String
    ) -> Bool {
        let currentIsAdhoc = currentCodesignOutput.contains("Signature=adhoc")
        let currentTeam = parseTeamIdentifier(fromCodesignOutput: currentCodesignOutput)
        let candidateIsAdhoc = candidateCodesignOutput.contains("Signature=adhoc")
        let candidateTeam = parseTeamIdentifier(fromCodesignOutput: candidateCodesignOutput)

        if currentIsAdhoc && currentTeam == nil {
            return candidateIsAdhoc || candidateTeam != nil
        }
        guard !currentIsAdhoc, let requiredTeam = currentTeam else {
            return false
        }
        guard !candidateIsAdhoc, let actualTeam = candidateTeam else {
            return false
        }
        return actualTeam == requiredTeam
    }

    /// Runs an external tool asynchronously off both `@MainActor` and the Swift cooperative pool,
    /// capturing exit status, stdout, and stderr without pipe-buffer deadlocks.
    private nonisolated static func runProcessCapture(
        executablePath: String,
        arguments: [String]
    ) async throws -> (status: Int32, stdout: String, stderr: String) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: executablePath)
                    process.arguments = arguments

                    let stdoutPipe = Pipe()
                    let stderrPipe = Pipe()
                    process.standardOutput = stdoutPipe
                    process.standardError = stderrPipe

                    try process.run()

                    // Drain stderr concurrently while reading stdout so neither pipe buffer can stall the child.
                    let stderrDataBox = OSAllocatedUnfairLock(initialState: Data())
                    let stderrGroup = DispatchGroup()
                    stderrGroup.enter()
                    DispatchQueue.global(qos: .utility).async {
                        let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                        stderrDataBox.withLock { $0 = data }
                        stderrGroup.leave()
                    }

                    let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    stderrGroup.wait()
                    process.waitUntilExit()

                    let stderrData = stderrDataBox.withLock { $0 }
                    let stdoutStr = String(data: stdoutData, encoding: .utf8) ?? ""
                    let stderrStr = String(data: stderrData, encoding: .utf8) ?? ""
                    continuation.resume(returning: (process.terminationStatus, stdoutStr, stderrStr))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Runs an external tool asynchronously without blocking @MainActor.
    private nonisolated static func runProcess(executablePath: String, arguments: [String]) async throws -> Int32 {
        let result = try await runProcessCapture(executablePath: executablePath, arguments: arguments)
        return result.status
    }
    
    // MARK: - In-App Update Pipeline
    
    /// Performs an in-place automatic update:
    /// 1. Downloads the update ZIP file using an uncached ephemeral session with real-time progress.
    /// 2. Extracts the ZIP using macOS `/usr/bin/ditto` (preserving code signatures and symlinks).
    /// 3. Validates the extracted `.app` bundle identity and code signature (`codesign --verify --deep --strict`).
    /// 4. Verifies destination path (handling DMG mounts and Gatekeeper App Translocation) and writability.
    /// 5. Executes a bounded replacement script with safe rollback and Developer-ID-preserving signing.
    func performInAppUpdate() {
        guard let downloadURL = updateURL, !isDownloading else { return }

        let zipURL = Self.resolvedDownloadURL(from: downloadURL, expectedVersion: latestVersion)
        let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let expectedVersion = latestVersion

        guard Self.isTrustedUpdateURL(zipURL) else {
            showErrorAlert(error: "Refused to download update from untrusted URL.")
            return
        }

        isDownloading = true
        downloadProgress = 0.0
        updateStatus = "Downloading update..."

        Task { [weak self] in
            guard let self else { return }
            // Ephemeral no-cache session prevents stale cached archives across releases.
            // Task-level URLSessionTaskDelegate tracks live download progress via task.progress
            // and intercepts every intermediate HTTP redirect before connecting.
            let taskDelegate = DownloadTaskDelegate { [weak self] progress in
                let clamped = max(0.0, min(1.0, progress))
                Task { @MainActor [weak self] in
                    self?.downloadProgress = clamped
                    self?.updateStatus = "Downloading update (\(Int(clamped * 100))%)..."
                }
            }
            let downloadConfig = URLSessionConfiguration.ephemeral
            downloadConfig.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            downloadConfig.urlCache = nil
            let downloadSession = URLSession(configuration: downloadConfig)
            var stagedZipURL: URL?
            var stagedExtractDir: URL?
            
            do {
                // Step 1: Stream download with per-task delegate for live progress & redirect validation
                var downloadRequest = URLRequest(url: zipURL)
                downloadRequest.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                let (tempFileURL, response) = try await downloadSession.download(for: downloadRequest, delegate: taskDelegate)
                // Track tempFileURL immediately so any early validation throw cleans it up in `catch`
                stagedZipURL = tempFileURL

                if let blockedURL = taskDelegate.blockedRedirectURL {
                    throw UpdateError.untrustedRedirect(host: blockedURL.host)
                }
                guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                    throw UpdateError.downloadFailed(statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0)
                }
                if let finalURL = response.url, !Self.isTrustedUpdateURL(finalURL, allowRedirectCDNHosts: true) {
                    throw UpdateError.untrustedRedirect(host: finalURL.host)
                }
                
                // Move downloaded temp file to a known temporary location
                let tempZipURL = FileManager.default.temporaryDirectory.appendingPathComponent("MySound_Update_\(UUID().uuidString).zip")
                try FileManager.default.moveItem(at: tempFileURL, to: tempZipURL)
                stagedZipURL = tempZipURL
                
                downloadSession.finishTasksAndInvalidate()
                
                await MainActor.run {
                    self.downloadProgress = 1.0
                    self.updateStatus = "Extracting update..."
                }
                
                // Step 2: Create a unique staging directory for extraction
                let tempExtractDir = FileManager.default.temporaryDirectory.appendingPathComponent("MySound_Update_\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: tempExtractDir, withIntermediateDirectories: true)
                stagedExtractDir = tempExtractDir
                
                // Extract using macOS `ditto -x -k` (preserves signatures, metadata, and symlinks)
                let dittoStatus = try await Self.runProcess(
                    executablePath: "/usr/bin/ditto",
                    arguments: ["-x", "-k", tempZipURL.path, tempExtractDir.path]
                )
                guard dittoStatus == 0 else {
                    throw UpdateError.extractionFailed
                }
                
                // Step 3: Validate the extracted .app bundle identity, version, code signature,
                //         signing-identity continuity, and required CoreAudio capture entitlement
                let fileManager = FileManager.default
                let contents = try fileManager.contentsOfDirectory(atPath: tempExtractDir.path)
                guard let appName = contents.first(where: { $0.hasSuffix(".app") }) else {
                    throw UpdateError.missingAppBundle
                }
                
                let newAppPath = tempExtractDir.appendingPathComponent(appName).path
                guard let extractedBundle = Bundle(path: newAppPath),
                      extractedBundle.executablePath != nil,
                      (Bundle.main.bundleIdentifier == nil || extractedBundle.bundleIdentifier == Bundle.main.bundleIdentifier) else {
                    throw UpdateError.invalidBundle
                }

                let extractedVersion = extractedBundle.infoDictionary?["CFBundleShortVersionString"] as? String
                guard Self.isExtractedVersionAcceptable(
                    extractedVersion: extractedVersion,
                    currentVersion: currentVersion,
                    expectedVersion: expectedVersion
                ) else {
                    throw UpdateError.versionMismatch(
                        extracted: extractedVersion,
                        expected: expectedVersion ?? "newer than \(currentVersion)"
                    )
                }

                await MainActor.run {
                    self.updateStatus = "Verifying update signature..."
                }
                let verifyStatus = try await Self.runProcess(
                    executablePath: "/usr/bin/codesign",
                    arguments: ["--verify", "--deep", "--strict", newAppPath]
                )
                guard verifyStatus == 0 else {
                    throw UpdateError.signatureVerificationFailed
                }

                let entCheck = try await Self.runProcessCapture(
                    executablePath: "/usr/bin/codesign",
                    arguments: ["-d", "--entitlements", "-", "--xml", newAppPath]
                )
                guard entCheck.status == 0,
                      Self.hasSystemAudioCaptureEntitlement(inXML: entCheck.stdout) else {
                    throw UpdateError.missingEntitlement
                }

                let currentSignInfo = try await Self.runProcessCapture(
                    executablePath: "/usr/bin/codesign",
                    arguments: ["-dv", Bundle.main.bundlePath]
                )
                let candidateSignInfo = try await Self.runProcessCapture(
                    executablePath: "/usr/bin/codesign",
                    arguments: ["-dv", newAppPath]
                )
                guard currentSignInfo.status == 0,
                      candidateSignInfo.status == 0,
                      Self.isSigningIdentityCompatible(
                          currentCodesignOutput: currentSignInfo.stderr + currentSignInfo.stdout,
                          candidateCodesignOutput: candidateSignInfo.stderr + candidateSignInfo.stdout
                      ) else {
                    throw UpdateError.signingIdentityMismatch
                }

                // Step 4: Resolve target installation path (handling mounted DMG volumes & Gatekeeper App Translocation)
                var currentAppPath = Bundle.main.bundlePath
                if currentAppPath.hasPrefix("/Volumes/") || currentAppPath.contains("/AppTranslocation/") {
                    let userAppsDir = NSHomeDirectory() + "/Applications"
                    let userAppsPath = userAppsDir + "/MySound.app"
                    let systemAppsPath = "/Applications/MySound.app"
                    if fileManager.fileExists(atPath: userAppsPath) {
                        currentAppPath = userAppsPath
                    } else if fileManager.isWritableFile(atPath: "/Applications") {
                        currentAppPath = systemAppsPath
                    } else {
                        try? fileManager.createDirectory(atPath: userAppsDir, withIntermediateDirectories: true)
                        currentAppPath = userAppsPath
                    }
                }

                let targetParentDir = (currentAppPath as NSString).deletingLastPathComponent
                guard fileManager.isWritableFile(atPath: targetParentDir) else {
                    throw UpdateError.unwritableDestination(path: targetParentDir)
                }
                
                let pid = ProcessInfo.processInfo.processIdentifier
                
                await MainActor.run {
                    self.updateStatus = "Installing & Relaunching..."
                }
                
                // Step 5: Self-replacement bash script.
                // - Bounded wait loop (max 30s) for current MySound process termination.
                // - Backs up existing bundle, moves new bundle into place (clearing any partial copy
                //   before rolling back on failure), clears quarantine, and refreshes signature ONLY
                //   for ad-hoc builds (never destroying Developer ID signatures or stripping entitlements).
                func shellEscape(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
                let backupAppPath = currentAppPath + ".bak"
                let entitlementsTmpPath = tempExtractDir.appendingPathComponent("entitlements.plist").path
                let relaunchScript = """
                TRIES=0
                while kill -0 \(pid) 2>/dev/null; do
                    TRIES=$((TRIES + 1))
                    if [ "$TRIES" -ge 150 ]; then
                        rm -rf \(shellEscape(tempExtractDir.path))
                        rm -f \(shellEscape(tempZipURL.path))
                        exit 1
                    fi
                    sleep 0.2
                done
                rm -rf \(shellEscape(backupAppPath))
                if [ ! -d \(shellEscape(currentAppPath)) ] || mv \(shellEscape(currentAppPath)) \(shellEscape(backupAppPath)); then
                    if mv \(shellEscape(newAppPath)) \(shellEscape(currentAppPath)); then
                        rm -rf \(shellEscape(backupAppPath))
                        xattr -rd com.apple.quarantine \(shellEscape(currentAppPath)) 2>/dev/null || true
                        CS_INFO=$(codesign -dv \(shellEscape(currentAppPath)) 2>&1 || true)
                        if grep -q "Signature=adhoc" <<< "$CS_INFO"; then
                            codesign -d --entitlements - --xml \(shellEscape(currentAppPath)) > \(shellEscape(entitlementsTmpPath)) 2>/dev/null || true
                            if [ -s \(shellEscape(entitlementsTmpPath)) ] && [ "$(plutil -extract 'com\\.apple\\.security\\.system-audio-capture' raw \(shellEscape(entitlementsTmpPath)) 2>/dev/null || true)" = "true" ]; then
                                codesign --force --deep --sign - --entitlements \(shellEscape(entitlementsTmpPath)) \(shellEscape(currentAppPath)) 2>/dev/null || true
                            fi
                        fi
                    elif [ -d \(shellEscape(backupAppPath)) ]; then
                        rm -rf \(shellEscape(currentAppPath))
                        mv \(shellEscape(backupAppPath)) \(shellEscape(currentAppPath))
                    fi
                fi
                open \(shellEscape(currentAppPath))
                rm -rf \(shellEscape(tempExtractDir.path))
                rm -f \(shellEscape(tempZipURL.path))
                """
                
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/bash")
                process.arguments = ["-c", relaunchScript]
                try process.run()
                
                // Terminate current app to allow the relaunch script to finish replacement
                await MainActor.run {
                    NSApplication.shared.terminate(nil)
                }
                
            } catch {
                // Clean up download session and any staged temporary files on failure
                downloadSession.invalidateAndCancel()
                if let extractDir = stagedExtractDir {
                    try? FileManager.default.removeItem(at: extractDir)
                }
                if let zipFile = stagedZipURL {
                    try? FileManager.default.removeItem(at: zipFile)
                }
                // Security/integrity rejections (including any blocked redirect even if URLSession
                // threw URLError.cancelled before returning a response) NEVER auto-open any URL.
                // Operational failures open the human-readable GitHub Releases page rather than a `.zip`.
                let effectiveError: Error = taskDelegate.blockedRedirectURL.map { UpdateError.untrustedRedirect(host: $0.host) } ?? error
                let allowBrowserFallback = Self.shouldOpenBrowserFallback(for: effectiveError)
                await MainActor.run {
                    self.isDownloading = false
                    self.updateStatus = nil
                    if allowBrowserFallback {
                        self.showErrorAlert(error: "Automatic update failed: \(effectiveError.localizedDescription)\n\nOpening the GitHub Releases page in your browser instead.")
                        NSWorkspace.shared.open(Self.githubReleasesPageURL)
                    } else {
                        self.showErrorAlert(error: "Update blocked for security: \(effectiveError.localizedDescription)")
                    }
                }
            }
        }
    }
    
    // MARK: - User Dialogs
    
    /// Displays a standard macOS alert notifying that an update is ready to install.
    private func showUpdateAlert(version: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Update Available"
        alert.informativeText = "A new version (\(version)) of MySound is available. Would you like to update and restart now?"
        alert.addButton(withTitle: "Update & Relaunch")
        alert.addButton(withTitle: "Later")
        
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            performInAppUpdate()
        }
    }
    
    /// Displays an alert when the app is already on the newest version.
    private func showNoUpdateAlert() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Up to Date"
        alert.informativeText = "You are running the latest version of MySound."
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
    
    /// Displays an error alert with descriptive message.
    private func showErrorAlert(error: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Update Failed"
        alert.informativeText = error
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

// MARK: - Download Task Progress & Redirect Validation

/// `DownloadTaskDelegate` attaches directly to `URLSession.download(for:delegate:)`,
/// observing live `task.progress.fractionCompleted` updates and validating every intermediate
/// HTTP redirect against `UpdateManager.isTrustedUpdateURL(_:)` before connecting.
final class DownloadTaskDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private struct State {
        var progressObservation: NSKeyValueObservation?
        var blockedRedirectURL: URL?
    }

    private let progressHandler: @Sendable (Double) -> Void
    private let lock = OSAllocatedUnfairLock(initialState: State())

    var blockedRedirectURL: URL? {
        lock.withLock { $0.blockedRedirectURL }
    }

    init(progressHandler: @escaping @Sendable (Double) -> Void) {
        self.progressHandler = progressHandler
    }

    deinit {
        let obs = lock.withLock { state -> NSKeyValueObservation? in
            let current = state.progressObservation
            state.progressObservation = nil
            return current
        }
        obs?.invalidate()
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let handler = self.progressHandler
        let observation = task.progress.observe(\.fractionCompleted, options: [.new]) { progress, _ in
            handler(max(0.0, min(1.0, progress.fractionCompleted)))
        }
        let previous = lock.withLock { state -> NSKeyValueObservation? in
            let old = state.progressObservation
            state.progressObservation = observation
            return old
        }
        previous?.invalidate()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let targetURL = request.url, UpdateManager.isTrustedUpdateURL(targetURL, allowRedirectCDNHosts: true) {
            completionHandler(request)
        } else {
            lock.withLock { $0.blockedRedirectURL = request.url }
            completionHandler(nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let obs = lock.withLock { state -> NSKeyValueObservation? in
            let current = state.progressObservation
            state.progressObservation = nil
            return current
        }
        obs?.invalidate()
    }
}

