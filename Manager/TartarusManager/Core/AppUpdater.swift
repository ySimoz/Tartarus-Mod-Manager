import Foundation

struct ReleaseNotesSummary: Equatable, Sendable {
    let compactMarkdown: String
    let fullMarkdown: String
    let isTruncated: Bool
}

struct AppUpdateRelease: Equatable, Sendable {
    let version: String
    let tagName: String
    let title: String
    let rawNotes: String
    let notes: ReleaseNotesSummary
    let publishedAt: Date?
    let releasePageURL: URL
    let assetName: String
    let downloadURL: URL
    let assetSize: Int64
    let expectedSHA256: String?
    let checksumsURL: URL?
}

enum AppUpdateInstallTargetStatus: Equatable, Sendable {
    case ready
    case readOnlyVolume(String)
    case appTranslocated(String)
    case notWritable(String)

    var canAutoInstall: Bool {
        self == .ready
    }

    var message: String? {
        switch self {
        case .ready:
            return nil
        case .readOnlyVolume:
            return "Move Tartarus Manager to Applications before updating, or download the latest release from GitHub."
        case .appTranslocated:
            return "Tartarus Manager is running from a quarantined location. Move it to Applications before updating, or download from GitHub."
        case .notWritable:
            return "Tartarus Manager cannot write to its installation folder. Download the latest release from GitHub to update manually."
        }
    }
}

enum AppUpdateInstallPhase: Equatable, Sendable {
    case idle
    case downloading(progress: Double?)
    case verifying
    case extracting
    case relaunching

    var isActive: Bool {
        self != .idle
    }

    var canCancel: Bool {
        switch self {
        case .downloading, .verifying, .extracting:
            return true
        case .idle, .relaunching:
            return false
        }
    }
}

struct PreparedAppUpdate: Sendable {
    let stagingRootURL: URL
    let stagedAppURL: URL
}

enum AppUpdaterError: LocalizedError {
    case httpError(Int)
    case invalidReleasePayload
    case missingUpdateAsset
    case invalidDownloadURL(String)
    case archiveTooLarge
    case downloadFailed(String)
    case checksumMismatch(expected: String, actual: String)
    case missingAppBundle
    case invalidBundleMetadata(String)
    case downgradeBlocked(staged: String, current: String)
    case missingNativeLoader
    case invalidCodeSignature(String)
    case unsafeBundleSymlink(String)
    case targetNotWritable(String)
    case helperLaunchFailed(String)

    var errorDescription: String? {
        switch self {
        case let .httpError(code):
            return "GitHub returned HTTP \(code)"
        case .invalidReleasePayload:
            return "Could not read release information from GitHub"
        case .missingUpdateAsset:
            return "Release archive not found in the latest GitHub release"
        case let .invalidDownloadURL(url):
            return "Rejected untrusted download URL: \(url)"
        case .archiveTooLarge:
            return "Update archive exceeds maximum allowed size"
        case let .downloadFailed(detail):
            return "Update download failed: \(detail)"
        case let .checksumMismatch(expected, actual):
            return "Update verification failed (expected \(expected.prefix(12)), got \(actual.prefix(12)))"
        case .missingAppBundle:
            return "Update archive does not contain TartarusManager.app"
        case let .invalidBundleMetadata(detail):
            return "Downloaded app bundle is invalid: \(detail)"
        case let .downgradeBlocked(staged, current):
            return "Update bundle version \(staged) is not newer than current \(current)"
        case .missingNativeLoader:
            return "Downloaded update is missing libHell2Modding.dylib"
        case let .invalidCodeSignature(detail):
            return "Update code signature check failed: \(detail)"
        case let .unsafeBundleSymlink(path):
            return "Update bundle contains unsafe symlink: \(path)"
        case let .targetNotWritable(detail):
            return detail
        case let .helperLaunchFailed(detail):
            return "Could not launch update helper: \(detail)"
        }
    }
}

actor AppUpdater {
    private struct GitHubReleasePayload: Decodable {
        struct Asset: Decodable {
            let name: String
            let size: Int64
            let browserDownloadURL: String
            let digest: String?

            enum CodingKeys: String, CodingKey {
                case name
                case size
                case browserDownloadURL = "browser_download_url"
                case digest
            }
        }

        let tagName: String
        let name: String?
        let body: String?
        let draft: Bool
        let prerelease: Bool
        let htmlURL: String
        let publishedAt: String?
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name
            case body
            case draft
            case prerelease
            case htmlURL = "html_url"
            case publishedAt = "published_at"
            case assets
        }
    }

    private struct CacheMetadata: Codable {
        let etag: String?
        let checkedAt: Date
    }

    static let latestReleaseEndpoint = URL(
        string: "https://api.github.com/repos/ySimoz/Tartarus-Mod-Manager/releases/latest"
    )!
    nonisolated static let maxArchiveBytes: Int64 = 256 * 1024 * 1024
    private static let allowedHosts: Set<String> = ["github.com"]
    private static let allowedHostSuffixes = [".github.com", ".githubusercontent.com"]

    private static let boilerplateSectionPrefixes = [
        "system requirements",
        "first open",
        "gatekeeper",
        "checksums",
        "sha-256",
        "installation",
        "install",
    ]

    private static let swapScriptContents = """
    #!/bin/sh
    set -eu
    trap '' HUP

    PARENT_PID="$1"
    TARGET_APP="$2"
    STAGED_APP="$3"
    STAGING_ROOT="$4"
    LOG_FILE="$5"

    exec >> "$LOG_FILE" 2>&1
    echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] Starting update swap (helper=$$ parent=$PARENT_PID)"

    WAITED=0
    while kill -0 "$PARENT_PID" 2>/dev/null; do
        if [ "$WAITED" -ge 150 ]; then
            echo "Timed out waiting for parent PID $PARENT_PID"
            exit 1
        fi
        sleep 0.2
        WAITED=$((WAITED + 1))
    done

    if [ ! -d "$STAGED_APP" ]; then
        echo "Staged app missing: $STAGED_APP"
        exit 1
    fi

    NEW_APP="${TARGET_APP}.tartarus-new-$$"
    BACKUP_APP="${TARGET_APP}.tartarus-backup-$$"
    rm -rf "$NEW_APP" "$BACKUP_APP"

    if ! /bin/sh -c '/usr/bin/ditto "$1" "$2"' _ "$STAGED_APP" "$NEW_APP"; then
        echo "Failed to stage new app copy at $NEW_APP"
        rm -rf "$NEW_APP" || true
        exit 1
    fi

    if [ -e "$TARGET_APP" ]; then
        if ! mv "$TARGET_APP" "$BACKUP_APP"; then
            echo "Failed to move current app to backup"
            rm -rf "$NEW_APP" || true
            exit 1
        fi
    fi

    if ! mv "$NEW_APP" "$TARGET_APP"; then
        echo "Failed to move new app into place; rolling back"
        if [ -e "$BACKUP_APP" ] && [ ! -e "$TARGET_APP" ]; then
            mv "$BACKUP_APP" "$TARGET_APP" || true
        fi
        rm -rf "$NEW_APP" || true
        exit 1
    fi

    /usr/bin/xattr -dr com.apple.quarantine "$TARGET_APP" 2>/dev/null || true
    /usr/bin/touch "$TARGET_APP" 2>/dev/null || true
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$TARGET_APP" 2>/dev/null || true
    rm -rf "$BACKUP_APP" "$STAGING_ROOT" || true

    sleep 0.3
    if [ "${TARTARUS_UPDATER_SKIP_RELAUNCH:-0}" != "1" ]; then
        echo "Relaunching $TARGET_APP"
        /usr/bin/open -n "$TARGET_APP"
    fi
    echo "Update swap completed"
    """

    private let cacheDirectory: URL
    private let updatesDirectory: URL
    private let session: URLSession

    init(
        cacheDirectory: URL = SystemCommand.appSupportDirectory.appendingPathComponent("Cache", isDirectory: true),
        updatesDirectory: URL = SystemCommand.appSupportDirectory.appendingPathComponent("Updates", isDirectory: true),
        session: URLSession = .shared
    ) {
        self.cacheDirectory = cacheDirectory
        self.updatesDirectory = updatesDirectory
        self.session = session
    }

    private var cachedReleaseURL: URL {
        cacheDirectory.appendingPathComponent("app_update_release.json")
    }

    private var cachedMetaURL: URL {
        cacheDirectory.appendingPathComponent("app_update.meta.json")
    }

    private func ensureSpotlightIgnored() {
        let markerURL = updatesDirectory.appendingPathComponent(".metadata_never_index")
        if !FileManager.default.fileExists(atPath: markerURL.path) {
            FileManager.default.createFile(atPath: markerURL.path, contents: nil)
        }
    }

    func cleanupStaleStagingDirectories() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: updatesDirectory.path) else { return }
        ensureSpotlightIgnored()
        if let entries = try? fm.contentsOfDirectory(
            at: updatesDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for entry in entries where entry.lastPathComponent.hasPrefix("staging-") {
                try? ProfileManager.assertContained(entry, inside: updatesDirectory)
                try? fm.removeItem(at: entry)
            }
        }

        let logURL = updatesDirectory.appendingPathComponent("update.log")
        if let attrs = try? fm.attributesOfItem(atPath: logURL.path),
           let size = attrs[.size] as? NSNumber,
           size.int64Value > 256 * 1024,
           let data = try? Data(contentsOf: logURL) {
            let tail = data.suffix(64 * 1024)
            try? tail.write(to: logURL, options: .atomic)
        }
    }

    func removeStagingDirectory(at url: URL) {
        try? ProfileManager.assertContained(url, inside: updatesDirectory)
        try? FileManager.default.removeItem(at: url)
    }

    func checkForUpdate(currentVersion: String, forceRefresh: Bool = false) async throws -> AppUpdateRelease? {
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)

        var request = URLRequest(url: Self.latestReleaseEndpoint)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 12
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("TartarusManager/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let existingMeta = loadCacheMetadata()
        if !forceRefresh,
           let etag = existingMeta?.etag,
           FileManager.default.fileExists(atPath: cachedReleaseURL.path) {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AppUpdaterError.httpError(-1)
        }

        if http.statusCode == 304, let cached = try? Data(contentsOf: cachedReleaseURL) {
            saveCacheMetadata(CacheMetadata(etag: existingMeta?.etag, checkedAt: Date()))
            return try Self.parseRelease(from: cached, currentVersion: currentVersion)
        }

        guard (200 ..< 300).contains(http.statusCode) else {
            throw AppUpdaterError.httpError(http.statusCode)
        }

        try data.write(to: cachedReleaseURL, options: .atomic)
        let newEtag = http.value(forHTTPHeaderField: "ETag")
        saveCacheMetadata(CacheMetadata(etag: newEtag, checkedAt: Date()))
        return try Self.parseRelease(from: data, currentVersion: currentVersion)
    }

    func prepareUpdateForInstall(
        release: AppUpdateRelease,
        currentVersion: String,
        allowedBundleIDs: Set<String> = AppUpdater.defaultAllowedBundleIDs(),
        onPhase: @escaping @Sendable @MainActor (AppUpdateInstallPhase) -> Void
    ) async throws -> PreparedAppUpdate {
        let fm = FileManager.default
        try fm.createDirectory(at: updatesDirectory, withIntermediateDirectories: true)
        ensureSpotlightIgnored()
        let stagingRoot = updatesDirectory.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

        var cleanupOnExit = true
        defer {
            if cleanupOnExit {
                try? fm.removeItem(at: stagingRoot)
            }
        }

        let zipURL = stagingRoot.appendingPathComponent("update.zip")
        try await Self.downloadArchive(from: release.downloadURL, to: zipURL) { fraction in
            Task { @MainActor in
                onPhase(.downloading(progress: fraction))
            }
        }

        try Task.checkCancellation()
        await MainActor.run {
            onPhase(.verifying)
        }

        let actualSHA256 = try SystemCommand.sha256(of: zipURL).lowercased()
        let expectedSHA256: String?
        if let direct = release.expectedSHA256 {
            expectedSHA256 = direct.lowercased()
        } else if let checksumsURL = release.checksumsURL {
            expectedSHA256 = try await fetchExpectedSHA256(from: checksumsURL, forFilename: release.assetName)
        } else {
            expectedSHA256 = nil
        }

        if let expectedSHA256, actualSHA256 != expectedSHA256 {
            throw AppUpdaterError.checksumMismatch(expected: expectedSHA256, actual: actualSHA256)
        }

        try ProfileManager.validateZipArchive(
            at: zipURL,
            maxEntryCount: 10_000,
            maxArchiveBytes: Self.maxArchiveBytes
        )

        try Task.checkCancellation()
        await MainActor.run {
            onPhase(.extracting)
        }

        let extractedDir = stagingRoot.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extractedDir, withIntermediateDirectories: true)
        let extractResult = try SystemCommand.run(
            "/usr/bin/ditto",
            arguments: ["-xk", "--rsrc", zipURL.path, extractedDir.path]
        )
        guard extractResult.exitCode == 0 else {
            let detail = extractResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AppUpdaterError.downloadFailed(detail.isEmpty ? "Archive extraction failed" : detail)
        }

        let stagedAppURL = try Self.locateAppBundle(in: extractedDir)
        try Self.validateStagedApp(
            at: stagedAppURL,
            currentVersion: currentVersion,
            allowedBundleIDs: allowedBundleIDs
        )

        cleanupOnExit = false
        return PreparedAppUpdate(stagingRootURL: stagingRoot, stagedAppURL: stagedAppURL)
    }

    func launchSwapAndRelaunch(
        prepared: PreparedAppUpdate,
        targetAppURL: URL,
        parentPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        skipRelaunch: Bool = false
    ) throws {
        let targetStatus = Self.installTargetStatus(for: targetAppURL)
        guard targetStatus.canAutoInstall else {
            throw AppUpdaterError.targetNotWritable(
                targetStatus.message ?? "Install location is not writable"
            )
        }

        let fm = FileManager.default
        try fm.createDirectory(at: updatesDirectory, withIntermediateDirectories: true)

        let scriptURL = updatesDirectory.appendingPathComponent("apply_update.sh")
        try Self.swapScriptContents.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o700))], ofItemAtPath: scriptURL.path)

        let logURL = updatesDirectory.appendingPathComponent("update.log")
        if !fm.fileExists(atPath: logURL.path) {
            fm.createFile(atPath: logURL.path, contents: nil)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            scriptURL.path,
            String(parentPID),
            targetAppURL.standardizedFileURL.path,
            prepared.stagedAppURL.standardizedFileURL.path,
            prepared.stagingRootURL.standardizedFileURL.path,
            logURL.standardizedFileURL.path,
        ]
        var env = ProcessInfo.processInfo.environment
        if skipRelaunch {
            env["TARTARUS_UPDATER_SKIP_RELAUNCH"] = "1"
        }
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            throw AppUpdaterError.helperLaunchFailed(error.localizedDescription)
        }
    }

    // MARK: - Nonisolated Parsing, Notes & Validation

    nonisolated static func defaultAllowedBundleIDs() -> Set<String> {
        var ids: Set<String> = ["com.tartarus.manager"]
        if let currentID = Bundle.main.bundleIdentifier, !currentID.isEmpty {
            ids.insert(currentID)
        }
        return ids
    }

    nonisolated static func validateDownloadURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return nil
        }
        if allowedHosts.contains(host) || allowedHostSuffixes.contains(where: { host.hasSuffix($0) }) {
            return url
        }
        return nil
    }

    nonisolated static func parseRelease(from data: Data, currentVersion: String) throws -> AppUpdateRelease? {
        let decoder = JSONDecoder()
        let payload: GitHubReleasePayload
        do {
            payload = try decoder.decode(GitHubReleasePayload.self, from: data)
        } catch {
            throw AppUpdaterError.invalidReleasePayload
        }

        if payload.draft || payload.prerelease {
            return nil
        }

        let normalizedVersion = normalizeVersionTag(payload.tagName)
        guard !normalizedVersion.isEmpty else {
            throw AppUpdaterError.invalidReleasePayload
        }
        guard ModUpdate.isNewerVersion(normalizedVersion, than: currentVersion) else {
            return nil
        }

        guard let asset = selectZipAsset(from: payload.assets),
              let downloadURL = validateDownloadURL(asset.browserDownloadURL) else {
            throw AppUpdaterError.missingUpdateAsset
        }

        let pageURL = validateDownloadURL(payload.htmlURL)
            ?? URL(string: "https://github.com/ySimoz/Tartarus-Mod-Manager/releases/latest")!

        let checksumsURL = payload.assets
            .first { $0.name.caseInsensitiveCompare("SHA256SUMS.txt") == .orderedSame }
            .flatMap { validateDownloadURL($0.browserDownloadURL) }

        let expectedSHA256 = parseAssetDigest(asset.digest)
        let rawBody = payload.body ?? ""
        let notes = prepareReleaseNotes(rawBody)

        let publishedAt: Date?
        if let rawDate = payload.publishedAt {
            let formatter = ISO8601DateFormatter()
            publishedAt = formatter.date(from: rawDate)
        } else {
            publishedAt = nil
        }

        let cleanTitle = (payload.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return AppUpdateRelease(
            version: normalizedVersion,
            tagName: payload.tagName,
            title: cleanTitle.isEmpty ? "Tartarus Mod Manager v\(normalizedVersion)" : cleanTitle,
            rawNotes: rawBody,
            notes: notes,
            publishedAt: publishedAt,
            releasePageURL: pageURL,
            assetName: asset.name,
            downloadURL: downloadURL,
            assetSize: asset.size,
            expectedSHA256: expectedSHA256,
            checksumsURL: checksumsURL
        )
    }

    nonisolated static func parseSHA256Sums(_ contents: String, forFilename filename: String) -> String? {
        let lines = contents
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2 else { continue }

            let hex = String(parts[0]).lowercased()
            guard isValidSHA256Hex(hex) else { continue }

            var candidateName = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if candidateName.hasPrefix("*") {
                candidateName.removeFirst()
            }
            if candidateName.hasPrefix("./") {
                candidateName.removeFirst(2)
            }
            if candidateName.caseInsensitiveCompare(filename) == .orderedSame {
                return hex
            }
        }
        return nil
    }

    nonisolated static func prepareReleaseNotes(_ raw: String) -> ReleaseNotesSummary {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var cleanedLines: [String] = []
        var skippingBoilerplate = false
        var inFence = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
            }

            if !inFence, let heading = parseMarkdownHeading(trimmed) {
                let headingLower = heading.title.lowercased()
                if boilerplateSectionPrefixes.contains(where: { headingLower.hasPrefix($0) }) {
                    skippingBoilerplate = true
                    continue
                }
                if heading.level <= 2 {
                    skippingBoilerplate = false
                }
            }

            if skippingBoilerplate {
                continue
            }

            if cleanedLines.isEmpty {
                if trimmed.isEmpty {
                    continue
                }
                if let heading = parseMarkdownHeading(trimmed),
                   heading.level == 1 || heading.title.lowercased().hasPrefix("what's new") {
                    continue
                }
            }

            cleanedLines.append(line)
        }

        let fullMarkdown = collapseBlankLines(cleanedLines).trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedFull = fullMarkdown.isEmpty ? "New release available." : fullMarkdown
        let (compactMarkdown, wasTrimmed) = buildCompactNotes(from: resolvedFull)
        let finalCompact = compactMarkdown.isEmpty ? resolvedFull : compactMarkdown
        let isTruncated = wasTrimmed && finalCompact != resolvedFull

        return ReleaseNotesSummary(
            compactMarkdown: finalCompact,
            fullMarkdown: resolvedFull,
            isTruncated: isTruncated
        )
    }

    nonisolated static func installTargetStatus(for appURL: URL) -> AppUpdateInstallTargetStatus {
        let standardized = appURL.standardizedFileURL
        let path = standardized.path
        if path.contains("/AppTranslocation/") {
            return .appTranslocated(path)
        }

        let parentURL = standardized.deletingLastPathComponent()
        let volumeReadOnly = (try? standardized.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == true
        let isParentWritable = FileManager.default.isWritableFile(atPath: parentURL.path)

        if volumeReadOnly || (path.hasPrefix("/Volumes/") && !isParentWritable) {
            return .readOnlyVolume(path)
        }
        if !isParentWritable {
            return .notWritable(path)
        }
        return .ready
    }

    nonisolated static func locateAppBundle(in extractedDir: URL) throws -> URL {
        let fm = FileManager.default
        let directPreferred = extractedDir.appendingPathComponent("TartarusManager.app", isDirectory: true)
        if fm.fileExists(atPath: directPreferred.path) {
            return directPreferred
        }

        let topLevel = try fm.contentsOfDirectory(
            at: extractedDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        if let directApp = topLevel.first(where: { $0.pathExtension.lowercased() == "app" }) {
            return directApp
        }

        for dir in topLevel {
            let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            guard isDir else { continue }
            let nested = (try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            if let preferred = nested.first(where: { $0.lastPathComponent == "TartarusManager.app" }) {
                return preferred
            }
            if let anyApp = nested.first(where: { $0.pathExtension.lowercased() == "app" }) {
                return anyApp
            }
        }

        throw AppUpdaterError.missingAppBundle
    }

    nonisolated static func validateStagedApp(
        at appURL: URL,
        currentVersion: String,
        allowedBundleIDs: Set<String> = AppUpdater.defaultAllowedBundleIDs()
    ) throws {
        let fm = FileManager.default
        let resolvedAppRoot = appURL.resolvingSymlinksInPath().standardizedFileURL

        if let enumerator = fm.enumerator(
            at: appURL,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
        ) {
            for case let item as URL in enumerator {
                let values = try item.resourceValues(forKeys: [.isSymbolicLinkKey])
                if values.isSymbolicLink == true {
                    let target = item.resolvingSymlinksInPath().standardizedFileURL
                    if target.path != resolvedAppRoot.path {
                        do {
                            try ProfileManager.assertContained(target, inside: resolvedAppRoot)
                        } catch {
                            throw AppUpdaterError.unsafeBundleSymlink(item.lastPathComponent)
                        }
                    }
                }
            }
        }

        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let plistData = try? Data(contentsOf: plistURL),
              let rawPlist = try? PropertyListSerialization.propertyList(from: plistData, format: nil),
              let plist = rawPlist as? [String: Any] else {
            throw AppUpdaterError.invalidBundleMetadata("Missing Contents/Info.plist")
        }

        guard let bundleID = plist["CFBundleIdentifier"] as? String,
              allowedBundleIDs.contains(bundleID) else {
            let found = (plist["CFBundleIdentifier"] as? String) ?? "unknown"
            throw AppUpdaterError.invalidBundleMetadata("Unexpected bundle identifier '\(found)'")
        }

        guard let stagedVersion = plist["CFBundleShortVersionString"] as? String,
              !stagedVersion.isEmpty else {
            throw AppUpdaterError.invalidBundleMetadata("Missing CFBundleShortVersionString")
        }

        guard ModUpdate.isNewerVersion(stagedVersion, than: currentVersion) else {
            throw AppUpdaterError.downgradeBlocked(staged: stagedVersion, current: currentVersion)
        }

        guard let executableName = plist["CFBundleExecutable"] as? String,
              !executableName.isEmpty else {
            throw AppUpdaterError.invalidBundleMetadata("Missing CFBundleExecutable")
        }

        let executableURL = appURL
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
            .appendingPathComponent(executableName)
        try ProfileManager.assertContained(executableURL, inside: appURL)
        guard fm.isExecutableFile(atPath: executableURL.path) else {
            throw AppUpdaterError.invalidBundleMetadata("Executable '\(executableName)' is missing")
        }

        let dylibURL = appURL.appendingPathComponent("Contents/Resources/libHell2Modding.dylib")
        guard fm.fileExists(atPath: dylibURL.path) else {
            throw AppUpdaterError.missingNativeLoader
        }

        _ = try? SystemCommand.run("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", appURL.path])

        let signResult = try SystemCommand.run("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", appURL.path])
        guard signResult.exitCode == 0 else {
            let detail = signResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AppUpdaterError.invalidCodeSignature(detail.isEmpty ? "exit \(signResult.exitCode)" : detail)
        }
    }

    // MARK: - Private Helpers

    private func fetchExpectedSHA256(from url: URL, forFilename filename: String) async throws -> String? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            return nil
        }
        let text = String(decoding: data, as: UTF8.self)
        return Self.parseSHA256Sums(text, forFilename: filename)
    }

    private func loadCacheMetadata() -> CacheMetadata? {
        guard let data = try? Data(contentsOf: cachedMetaURL) else { return nil }
        return try? JSONDecoder().decode(CacheMetadata.self, from: data)
    }

    private func saveCacheMetadata(_ meta: CacheMetadata) {
        if let data = try? JSONEncoder().encode(meta) {
            try? data.write(to: cachedMetaURL, options: .atomic)
        }
    }

    private nonisolated static func selectZipAsset(from assets: [GitHubReleasePayload.Asset]) -> GitHubReleasePayload.Asset? {
        let zipAssets = assets.filter { $0.name.lowercased().hasSuffix(".zip") }
        if let preferred = zipAssets.first(where: {
            let lower = $0.name.lowercased()
            return lower.contains("tartarusmanager") && lower.hasSuffix("-arm64.zip")
        }) {
            return preferred
        }
        if let armZip = zipAssets.first(where: { $0.name.lowercased().contains("arm64") }) {
            return armZip
        }
        return zipAssets.first(where: { $0.name.lowercased().contains("tartarusmanager") })
    }

    private nonisolated static func normalizeVersionTag(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        return trimmed
    }

    private nonisolated static func parseAssetDigest(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.hasPrefix("sha256:") else { return nil }
        let hex = String(trimmed.dropFirst("sha256:".count))
        return isValidSHA256Hex(hex) ? hex : nil
    }

    private nonisolated static func isValidSHA256Hex(_ raw: String) -> Bool {
        guard raw.count == 64 else { return false }
        return raw.unicodeScalars.allSatisfy {
            ($0.value >= 48 && $0.value <= 57) || ($0.value >= 97 && $0.value <= 102)
        }
    }

    private nonisolated static func parseMarkdownHeading(_ trimmed: String) -> (level: Int, title: String)? {
        guard trimmed.hasPrefix("#") else { return nil }
        let hashes = trimmed.prefix { $0 == "#" }
        guard (1 ... 6).contains(hashes.count) else { return nil }
        let rest = trimmed.dropFirst(hashes.count)
        guard rest.first == " " || rest.first == "\t" else { return nil }
        let title = rest.trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? nil : (hashes.count, title)
    }

    private nonisolated static func collapseBlankLines(_ lines: [String]) -> String {
        var out: [String] = []
        var previousBlank = false
        for line in lines {
            let isBlank = line.trimmingCharacters(in: .whitespaces).isEmpty
            if isBlank {
                if !previousBlank {
                    out.append("")
                }
                previousBlank = true
            } else {
                out.append(line)
                previousBlank = false
            }
        }
        return out.joined(separator: "\n")
    }

    private nonisolated static func buildCompactNotes(from fullMarkdown: String) -> (String, Bool) {
        let maxItems = 6
        let maxBulletChars = 180

        let lines = fullMarkdown.components(separatedBy: "\n")
        var output: [String] = []
        var pendingHeading: String?
        var keptItems = 0
        var wasTrimmed = false
        var inFence = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                wasTrimmed = true
                continue
            }
            if inFence {
                wasTrimmed = true
                continue
            }

            if trimmed.isEmpty {
                continue
            }

            if trimmed.hasPrefix("|") {
                wasTrimmed = true
                continue
            }

            if let heading = parseMarkdownHeading(trimmed) {
                if keptItems >= maxItems {
                    wasTrimmed = true
                    continue
                }
                let prefix = String(repeating: "#", count: max(heading.level, 3))
                pendingHeading = "\(prefix) \(heading.title)"
                continue
            }

            let leadingSpaces = line.prefix { $0 == " " || $0 == "\t" }.count
            if let bulletPrefix = topLevelBulletPrefix(trimmed) {
                if leadingSpaces >= 2 {
                    wasTrimmed = true
                    continue
                }
                if keptItems >= maxItems {
                    wasTrimmed = true
                    continue
                }

                if let heading = pendingHeading {
                    if !output.isEmpty {
                        output.append("")
                    }
                    output.append(heading)
                    pendingHeading = nil
                }

                let body = String(trimmed.dropFirst(bulletPrefix.count)).trimmingCharacters(in: .whitespaces)
                let (shortBody, clipped) = truncateMarkdownLine(body, limit: maxBulletChars)
                if clipped {
                    wasTrimmed = true
                }
                output.append("- \(shortBody)")
                keptItems += 1
                continue
            }

            if keptItems >= maxItems {
                wasTrimmed = true
                continue
            }

            if let heading = pendingHeading {
                if !output.isEmpty {
                    output.append("")
                }
                output.append(heading)
                pendingHeading = nil
            }
            let (shortParagraph, clipped) = truncateMarkdownLine(trimmed, limit: maxBulletChars)
            if clipped {
                wasTrimmed = true
            }
            output.append(shortParagraph)
            keptItems += 1
        }

        if pendingHeading != nil {
            wasTrimmed = true
        }

        return (output.joined(separator: "\n"), wasTrimmed)
    }

    private nonisolated static func topLevelBulletPrefix(_ trimmed: String) -> String? {
        if trimmed.hasPrefix("- ") { return "- " }
        if trimmed.hasPrefix("* ") { return "* " }
        return nil
    }

    private nonisolated static func truncateMarkdownLine(_ text: String, limit: Int) -> (String, Bool) {
        guard text.count > limit else { return (text, false) }
        let cutoffIndex = text.index(text.startIndex, offsetBy: max(1, limit - 3))
        var prefix = String(text[..<cutoffIndex])
        if let lastSpace = prefix.lastIndex(of: " "), prefix.distance(from: prefix.startIndex, to: lastSpace) > limit / 2 {
            prefix = String(prefix[..<lastSpace])
        }
        prefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)

        // Balance inline bold/code delimiters if truncation split a formatted span.
        let boldCount = prefix.components(separatedBy: "**").count - 1
        if boldCount % 2 == 1 {
            if let range = prefix.range(of: "**", options: .backwards) {
                prefix.removeSubrange(range)
            }
        }
        let backtickCount = prefix.filter { $0 == "`" }.count
        if backtickCount % 2 == 1 {
            if let idx = prefix.lastIndex(of: "`") {
                prefix.remove(at: idx)
            }
        }

        prefix = prefix.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,;:-")))
        return ("\(prefix)...", true)
    }

    private nonisolated static func downloadArchive(
        from url: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws {
        let delegate = ArchiveDownloadDelegate(
            destinationURL: destinationURL,
            maxBytes: maxArchiveBytes,
            onProgress: onProgress
        )
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        let downloadSession = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { downloadSession.finishTasksAndInvalidate() }

        let task = downloadSession.downloadTask(with: url)
        delegate.attach(task: task)

        try await withTaskCancellationHandler {
            try await delegate.start()
        } onCancel: {
            delegate.cancel()
        }
    }
}

private final class ArchiveDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let destinationURL: URL
    private let maxBytes: Int64
    private let onProgress: @Sendable (Double?) -> Void

    private var task: URLSessionDownloadTask?
    private var continuation: CheckedContinuation<Void, Error>?
    private var terminalError: Error?
    private var didFinish = false
    private var lastReportedFraction: Double = -1

    init(
        destinationURL: URL,
        maxBytes: Int64,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) {
        self.destinationURL = destinationURL
        self.maxBytes = maxBytes
        self.onProgress = onProgress
    }

    func attach(task: URLSessionDownloadTask) {
        lock.lock()
        self.task = task
        lock.unlock()
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            let task = self.task
            lock.unlock()
            task?.resume()
        }
    }

    func cancel() {
        lock.lock()
        let task = self.task
        if terminalError == nil {
            terminalError = CancellationError()
        }
        lock.unlock()
        task?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url,
              AppUpdater.validateDownloadURL(url.absoluteString) != nil else {
            lock.lock()
            if terminalError == nil {
                terminalError = AppUpdaterError.invalidDownloadURL(request.url?.absoluteString ?? "unknown")
            }
            lock.unlock()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > maxBytes {
            lock.lock()
            if terminalError == nil {
                terminalError = AppUpdaterError.archiveTooLarge
            }
            lock.unlock()
            downloadTask.cancel()
            return
        }

        if totalBytesExpectedToWrite > 0 {
            if totalBytesExpectedToWrite > maxBytes {
                lock.lock()
                if terminalError == nil {
                    terminalError = AppUpdaterError.archiveTooLarge
                }
                lock.unlock()
                downloadTask.cancel()
                return
            }

            let fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
            var shouldEmit = false
            lock.lock()
            if lastReportedFraction < 0 || fraction - lastReportedFraction >= 0.01 || fraction >= 1.0 {
                lastReportedFraction = fraction
                shouldEmit = true
            }
            lock.unlock()
            if shouldEmit {
                onProgress(fraction)
            }
        } else {
            var shouldEmit = false
            lock.lock()
            if lastReportedFraction < 0 {
                lastReportedFraction = 0
                shouldEmit = true
            }
            lock.unlock()
            if shouldEmit {
                onProgress(nil)
            }
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200 ..< 300).contains(http.statusCode) {
            lock.lock()
            if terminalError == nil {
                terminalError = AppUpdaterError.httpError(http.statusCode)
            }
            lock.unlock()
            return
        }

        let fm = FileManager.default
        do {
            try? fm.removeItem(at: destinationURL)
            try fm.moveItem(at: location, to: destinationURL)
        } catch {
            lock.lock()
            if terminalError == nil {
                terminalError = AppUpdaterError.downloadFailed(error.localizedDescription)
            }
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let cont: CheckedContinuation<Void, Error>?
        let resolvedError: Error?

        lock.lock()
        if didFinish {
            cont = nil
            resolvedError = nil
        } else {
            didFinish = true
            cont = continuation
            continuation = nil
            if let terminalError {
                resolvedError = terminalError
            } else if let error {
                let nsError = error as NSError
                if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                    resolvedError = CancellationError()
                } else {
                    resolvedError = AppUpdaterError.downloadFailed(error.localizedDescription)
                }
            } else {
                resolvedError = nil
            }
        }
        lock.unlock()

        if let resolvedError {
            cont?.resume(throwing: resolvedError)
        } else {
            cont?.resume(returning: ())
        }
    }
}
