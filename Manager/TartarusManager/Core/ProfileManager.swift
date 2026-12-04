import Foundation

enum ProfileManagerError: LocalizedError {
    case profileNotFound
    case cannotDeleteLastProfile
    case invalidProfileName
    case zipExtractionFailed(String)
    case unsafeArchive(String)
    case unsafePath(String)

    var errorDescription: String? {
        switch self {
        case .profileNotFound: return "Profile not found"
        case .cannotDeleteLastProfile: return "At least one profile must remain"
        case .invalidProfileName: return "Profile name cannot be empty"
        case let .zipExtractionFailed(detail): return "Could not extract mod archive: \(detail)"
        case let .unsafeArchive(detail): return "Mod archive rejected for safety: \(detail)"
        case let .unsafePath(detail): return "Unsafe path rejected: \(detail)"
        }
    }
}

actor ProfileManager {
    private struct ThunderstoreZipManifest: Decodable {
        let name: String?
        let author: String?
        let namespace: String?
        let versionNumber: String?
        let description: String?
        let dependencies: [String]?

        enum CodingKeys: String, CodingKey {
            case name
            case author
            case namespace
            case versionNumber = "version_number"
            case description
            case dependencies
        }
    }

    let baseDirectory: URL
    private let fm = FileManager.default

    init(baseDirectory: URL = SystemCommand.appSupportDirectory) {
        self.baseDirectory = baseDirectory
    }

    private var profilesRoot: URL {
        baseDirectory.appendingPathComponent("Profiles", isDirectory: true)
    }

    func loadProfiles() throws -> [ModProfile] {
        try fm.createDirectory(at: profilesRoot, withIntermediateDirectories: true)

        let entries = try fm.contentsOfDirectory(
            at: profilesRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )

        var loaded: [ModProfile] = []
        let decoder = makeDecoder()
        for dir in entries {
            let manifestURL = dir.appendingPathComponent("profile.json")
            guard fm.fileExists(atPath: manifestURL.path),
                  let data = try? Data(contentsOf: manifestURL),
                  let profile = try? decoder.decode(ModProfile.self, from: data) else {
                continue
            }
            try ensureLayout(at: dir)
            loaded.append(profile)
        }

        if loaded.isEmpty {
            let defaultProfile = try createProfile(name: "Default")
            return [defaultProfile]
        }

        return loaded.sorted { $0.createdAt < $1.createdAt }
    }

    func createProfile(name: String) throws -> ModProfile {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ProfileManagerError.invalidProfileName
        }

        try fm.createDirectory(at: profilesRoot, withIntermediateDirectories: true)
        let dir = uniqueDirectory(for: trimmed)
        try ensureLayout(at: dir)

        let profile = ModProfile(id: UUID(), name: trimmed, createdAt: Date(), mods: [])
        try save(profile, to: dir)
        return profile
    }

    func renameProfile(id: UUID, to newName: String) throws -> ModProfile {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ProfileManagerError.invalidProfileName
        }
        guard let currentDir = try findDirectory(for: id) else {
            throw ProfileManagerError.profileNotFound
        }

        var profile = try loadProfile(from: currentDir)
        if profile.name == trimmed {
            return profile
        }

        profile.name = trimmed
        let sanitized = Self.sanitizePathComponent(trimmed)
        let desiredDir = profilesRoot.appendingPathComponent(sanitized, isDirectory: true)
        let finalDir: URL

        if currentDir.standardizedFileURL.path == desiredDir.standardizedFileURL.path {
            finalDir = currentDir
        } else if currentDir.lastPathComponent.caseInsensitiveCompare(sanitized) == .orderedSame {
            // Two-step rename handles case-only changes on case-insensitive APFS.
            let tempDir = profilesRoot.appendingPathComponent(".tartarus-rename-\(UUID().uuidString)", isDirectory: true)
            try Self.assertContained(currentDir, inside: profilesRoot)
            try Self.assertContained(tempDir, inside: profilesRoot)
            try Self.assertContained(desiredDir, inside: profilesRoot)
            try fm.moveItem(at: currentDir, to: tempDir)
            try fm.moveItem(at: tempDir, to: desiredDir)
            finalDir = desiredDir
        } else {
            let targetDir = uniqueDirectory(for: trimmed)
            try Self.assertContained(currentDir, inside: profilesRoot)
            try Self.assertContained(targetDir, inside: profilesRoot)
            try fm.moveItem(at: currentDir, to: targetDir)
            finalDir = targetDir
        }

        try save(profile, to: finalDir)
        return profile
    }

    func deleteProfile(id: UUID) throws {
        let profiles = try loadProfiles()
        guard profiles.count > 1 else {
            throw ProfileManagerError.cannotDeleteLastProfile
        }
        guard let dir = try findDirectory(for: id) else {
            throw ProfileManagerError.profileNotFound
        }
        try Self.assertContained(dir, inside: profilesRoot)
        try fm.removeItem(at: dir)
    }

    func profileDirectory(for id: UUID) throws -> URL {
        guard let dir = try findDirectory(for: id) else {
            throw ProfileManagerError.profileNotFound
        }
        try ensureLayout(at: dir)
        return dir
    }

    func profileDirectories() throws -> [UUID: URL] {
        guard fm.fileExists(atPath: profilesRoot.path) else { return [:] }
        let entries = try fm.contentsOfDirectory(
            at: profilesRoot,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        let decoder = makeDecoder()
        var map: [UUID: URL] = [:]
        for dir in entries {
            let manifestURL = dir.appendingPathComponent("profile.json")
            guard let data = try? Data(contentsOf: manifestURL),
                  let profile = try? decoder.decode(ModProfile.self, from: data) else {
                continue
            }
            map[profile.id] = dir
        }
        return map
    }

    func installZip(_ zipURL: URL, into profileID: UUID, metadata: InstalledMod? = nil) throws -> ModProfile {
        guard let profileDir = try findDirectory(for: profileID) else {
            throw ProfileManagerError.profileNotFound
        }
        try ensureLayout(at: profileDir)
        try Self.validateZipArchive(at: zipURL)

        let tempDir = fm.temporaryDirectory.appendingPathComponent("tartarus-extract-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let extractResult = try SystemCommand.run("/usr/bin/ditto", arguments: ["-xk", zipURL.path, tempDir.path])
        if extractResult.exitCode != 0 {
            throw ProfileManagerError.zipExtractionFailed(extractResult.stderr)
        }
        try Self.validateExtractedTree(at: tempDir)

        let resolvedMod = metadata ?? parseLocalManifest(in: tempDir, zipURL: zipURL)
        let modFolderName = Self.sanitizePathComponent(resolvedMod.id)

        let pluginsDir = profileDir.appendingPathComponent("plugins", isDirectory: true)
        let disabledDir = profileDir.appendingPathComponent("plugins_disabled", isDirectory: true)
        let enabledModDir = pluginsDir.appendingPathComponent(modFolderName, isDirectory: true)
        let disabledModDir = disabledDir.appendingPathComponent(modFolderName, isDirectory: true)
        let targetDir = resolvedMod.isEnabled ? enabledModDir : disabledModDir

        try Self.assertContained(enabledModDir, inside: pluginsDir)
        try Self.assertContained(disabledModDir, inside: disabledDir)
        try? fm.removeItem(at: enabledModDir)
        try? fm.removeItem(at: disabledModDir)

        let payloadSource = resolvePayloadDirectory(in: tempDir, modFolderName: modFolderName)
        try fm.copyItem(at: payloadSource, to: targetDir)

        let rootManifest = tempDir.appendingPathComponent("manifest.json")
        let targetManifest = targetDir.appendingPathComponent("manifest.json")
        if fm.fileExists(atPath: rootManifest.path), !fm.fileExists(atPath: targetManifest.path) {
            try? fm.copyItem(at: rootManifest, to: targetManifest)
        }

        var dataTargetDir: URL?
        if let dataSource = resolvePluginsDataDirectory(in: tempDir, modFolderName: modFolderName) {
            let dataRoot = profileDir.appendingPathComponent("plugins_data", isDirectory: true)
            let dataTarget = dataRoot.appendingPathComponent(modFolderName, isDirectory: true)
            try Self.assertContained(dataTarget, inside: dataRoot)
            try? fm.removeItem(at: dataTarget)
            try fm.copyItem(at: dataSource, to: dataTarget)
            dataTargetDir = dataTarget
        }

        if let configSource = resolveConfigDirectory(in: tempDir) {
            let configTarget = profileDir.appendingPathComponent("config", isDirectory: true)
            try copyMissingFiles(from: configSource, to: configTarget)
        }

        var finalMod = resolvedMod
        if ModCompatibilityInspector.immediateClassification(for: resolvedMod.id) == nil {
            var detected = Set(ModCompatibilityInspector.scanDirectoryForWindowsBinaries(at: targetDir))
            if let dataTargetDir {
                detected.formUnion(ModCompatibilityInspector.scanDirectoryForWindowsBinaries(at: dataTargetDir))
            }
            let sorted = detected.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            finalMod.windowsBinaries = sorted.isEmpty ? nil : Array(sorted.prefix(10))
        } else {
            finalMod.windowsBinaries = nil
        }

        var profile = try loadProfile(from: profileDir)
        if let idx = profile.mods.firstIndex(where: { $0.id.caseInsensitiveCompare(finalMod.id) == .orderedSame }) {
            profile.mods[idx] = finalMod
        } else {
            profile.mods.append(finalMod)
        }
        profile.mods.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        try save(profile, to: profileDir)
        return profile
    }

    func setModEnabled(_ modID: String, enabled: Bool, in profileID: UUID) throws -> ModProfile {
        guard let profileDir = try findDirectory(for: profileID) else {
            throw ProfileManagerError.profileNotFound
        }
        try ensureLayout(at: profileDir)

        var profile = try loadProfile(from: profileDir)
        let folderName = Self.sanitizePathComponent(modID)
        let pluginsRoot = profileDir.appendingPathComponent("plugins", isDirectory: true)
        let disabledRoot = profileDir.appendingPathComponent("plugins_disabled", isDirectory: true)
        let enabledURL = pluginsRoot.appendingPathComponent(folderName, isDirectory: true)
        let disabledURL = disabledRoot.appendingPathComponent(folderName, isDirectory: true)

        try Self.assertContained(enabledURL, inside: pluginsRoot)
        try Self.assertContained(disabledURL, inside: disabledRoot)

        if enabled, fm.fileExists(atPath: disabledURL.path) {
            try? fm.removeItem(at: enabledURL)
            try fm.moveItem(at: disabledURL, to: enabledURL)
        } else if !enabled, fm.fileExists(atPath: enabledURL.path) {
            try? fm.removeItem(at: disabledURL)
            try fm.moveItem(at: enabledURL, to: disabledURL)
        }

        if let idx = profile.mods.firstIndex(where: { $0.id.caseInsensitiveCompare(modID) == .orderedSame }) {
            profile.mods[idx].isEnabled = enabled
        }
        try save(profile, to: profileDir)
        return profile
    }

    func removeMod(_ modID: String, from profileID: UUID) throws -> ModProfile {
        guard let profileDir = try findDirectory(for: profileID) else {
            throw ProfileManagerError.profileNotFound
        }

        let folderName = Self.sanitizePathComponent(modID)
        let pluginsRoot = profileDir.appendingPathComponent("plugins", isDirectory: true)
        let disabledRoot = profileDir.appendingPathComponent("plugins_disabled", isDirectory: true)
        let dataRoot = profileDir.appendingPathComponent("plugins_data", isDirectory: true)
        let enabledURL = pluginsRoot.appendingPathComponent(folderName, isDirectory: true)
        let disabledURL = disabledRoot.appendingPathComponent(folderName, isDirectory: true)
        let dataURL = dataRoot.appendingPathComponent(folderName, isDirectory: true)

        try Self.assertContained(enabledURL, inside: pluginsRoot)
        try Self.assertContained(disabledURL, inside: disabledRoot)
        try Self.assertContained(dataURL, inside: dataRoot)

        try? fm.removeItem(at: enabledURL)
        try? fm.removeItem(at: disabledURL)
        try? fm.removeItem(at: dataURL)

        var profile = try loadProfile(from: profileDir)
        profile.mods.removeAll { $0.id.caseInsensitiveCompare(modID) == .orderedSame }
        try save(profile, to: profileDir)
        return profile
    }

    // MARK: - Helpers

    private func ensureLayout(at profileDir: URL) throws {
        for sub in ["plugins", "plugins_disabled", "plugins_data", "config"] {
            try fm.createDirectory(at: profileDir.appendingPathComponent(sub, isDirectory: true), withIntermediateDirectories: true)
        }
    }

    private func uniqueDirectory(for profileName: String) -> URL {
        let baseName = Self.sanitizePathComponent(profileName)
        var candidate = profilesRoot.appendingPathComponent(baseName, isDirectory: true)
        var suffix = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = profilesRoot.appendingPathComponent("\(baseName)-\(suffix)", isDirectory: true)
            suffix += 1
        }
        return candidate
    }

    private func findDirectory(for id: UUID) throws -> URL? {
        guard fm.fileExists(atPath: profilesRoot.path) else { return nil }
        let entries = try fm.contentsOfDirectory(at: profilesRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        let decoder = makeDecoder()
        for dir in entries {
            let manifestURL = dir.appendingPathComponent("profile.json")
            guard let data = try? Data(contentsOf: manifestURL),
                  let profile = try? decoder.decode(ModProfile.self, from: data) else {
                continue
            }
            if profile.id == id {
                return dir
            }
        }
        return nil
    }

    private func loadProfile(from dir: URL) throws -> ModProfile {
        let data = try Data(contentsOf: dir.appendingPathComponent("profile.json"))
        return try makeDecoder().decode(ModProfile.self, from: data)
    }

    private func save(_ profile: ModProfile, to dir: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(profile)
        try data.write(to: dir.appendingPathComponent("profile.json"), options: .atomic)
    }

    private func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    nonisolated static func sanitizePathComponent(_ raw: String) -> String {
        let scalarView = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        var cleaned = String(String.UnicodeScalarView(scalarView))
            .replacingOccurrences(of: "..", with: "")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") || cleaned.hasPrefix("-") {
            cleaned.removeFirst()
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count > 128 {
            cleaned = String(cleaned.prefix(128))
        }
        return cleaned.isEmpty ? "Unnamed" : cleaned
    }

    private nonisolated static func canonicalResolvedURL(_ url: URL) -> URL {
        let fm = FileManager.default
        var current = url.standardizedFileURL
        var trailingComponents: [String] = []
        while !fm.fileExists(atPath: current.path)
                && ((try? current.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                break
            }
            trailingComponents.append(current.lastPathComponent)
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for component in trailingComponents.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL
    }

    nonisolated static func assertContained(_ candidate: URL, inside root: URL) throws {
        var rootPath = canonicalResolvedURL(root).path
        if rootPath.count > 1, rootPath.hasSuffix("/") {
            rootPath.removeLast()
        }
        var candidatePath = canonicalResolvedURL(candidate).path
        if candidatePath.count > 1, candidatePath.hasSuffix("/") {
            candidatePath.removeLast()
        }
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        guard candidatePath.hasPrefix(prefix) else {
            throw ProfileManagerError.unsafePath(candidate.lastPathComponent)
        }
    }

    nonisolated static func validateZipEntryNames(_ entries: [String], maxEntryCount: Int = 5_000) throws {
        guard entries.count <= maxEntryCount else {
            throw ProfileManagerError.unsafeArchive("Archive contains too many entries")
        }
        for entry in entries {
            if entry.contains("\0") || entry.hasPrefix("/") || entry.hasPrefix("\\") {
                throw ProfileManagerError.unsafeArchive("Archive contains invalid path '\(entry)'")
            }
            if entry.count >= 2 {
                let first = entry[entry.startIndex]
                let second = entry[entry.index(after: entry.startIndex)]
                if first.isASCII, first.isLetter, second == ":" {
                    throw ProfileManagerError.unsafeArchive("Archive contains drive-qualified path '\(entry)'")
                }
            }
            let components = entry.split { $0 == "/" || $0 == "\\" }
            if components.contains(where: { $0 == ".." }) {
                throw ProfileManagerError.unsafeArchive("Archive contains path traversal '\(entry)'")
            }
        }
    }

    nonisolated static func validateZipArchive(
        at zipURL: URL,
        maxEntryCount: Int = 5_000,
        maxArchiveBytes: Int64 = 256 * 1024 * 1024
    ) throws {
        let values = try zipURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isSymbolicLink != true, values.isRegularFile == true else {
            throw ProfileManagerError.unsafeArchive("Archive is not a regular file")
        }
        let size = Int64(values.fileSize ?? 0)
        guard size > 0, size <= maxArchiveBytes else {
            throw ProfileManagerError.unsafeArchive("Archive size out of allowed bounds")
        }
        if let entries = ModCompatibilityInspector.readZipEntryNames(at: zipURL) {
            try validateZipEntryNames(entries, maxEntryCount: maxEntryCount)
        }
    }

    nonisolated static func validateExtractedTree(
        at root: URL,
        maxFileCount: Int = 5_000,
        maxTotalBytes: Int64 = 512 * 1024 * 1024
    ) throws {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey],
            options: []
        ) else {
            throw ProfileManagerError.unsafeArchive("Could not inspect extracted archive")
        }

        var fileCount = 0
        var totalBytes: Int64 = 0
        for case let item as URL in enumerator {
            let values = try item.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
            if values.isSymbolicLink == true {
                throw ProfileManagerError.unsafeArchive("Archive contains symbolic links")
            }
            try assertContained(item, inside: root)
            fileCount += 1
            if fileCount > maxFileCount {
                throw ProfileManagerError.unsafeArchive("Archive contains too many files")
            }
            if values.isRegularFile == true {
                totalBytes += Int64(values.fileSize ?? 0)
                if totalBytes > maxTotalBytes {
                    throw ProfileManagerError.unsafeArchive("Archive exceeds maximum extracted size")
                }
            }
        }
    }

    private func resolvePayloadDirectory(in extractRoot: URL, modFolderName: String) -> URL {
        let romPlugins = extractRoot.appendingPathComponent("ReturnOfModding/plugins", isDirectory: true)
        if fm.fileExists(atPath: romPlugins.path) {
            return unwrapSingleSubdirectoryIfNeeded(romPlugins, modFolderName: modFolderName)
        }
        let directPlugins = extractRoot.appendingPathComponent("plugins", isDirectory: true)
        if fm.fileExists(atPath: directPlugins.path) {
            return unwrapSingleSubdirectoryIfNeeded(directPlugins, modFolderName: modFolderName)
        }
        return extractRoot
    }

    private func resolveConfigDirectory(in extractRoot: URL) -> URL? {
        let candidates = [
            extractRoot.appendingPathComponent("ReturnOfModding/config", isDirectory: true),
            extractRoot.appendingPathComponent("config", isDirectory: true),
        ]
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }

    private func copyMissingFiles(from sourceDir: URL, to destinationDir: URL) throws {
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        let children = try fm.contentsOfDirectory(
            at: sourceDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )
        for item in children {
            let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true {
                throw ProfileManagerError.unsafeArchive("Archive contains symbolic links")
            }
            let isDir = values?.isDirectory == true
            let safeName = Self.sanitizePathComponent(item.lastPathComponent)
            let target = destinationDir.appendingPathComponent(safeName, isDirectory: isDir)
            try Self.assertContained(target, inside: destinationDir)
            if isDir {
                try copyMissingFiles(from: item, to: target)
            } else if !fm.fileExists(atPath: target.path) {
                try fm.copyItem(at: item, to: target)
            }
        }
    }

    private func resolvePluginsDataDirectory(in extractRoot: URL, modFolderName: String) -> URL? {
        let candidates = [
            extractRoot.appendingPathComponent("ReturnOfModding/plugins_data", isDirectory: true),
            extractRoot.appendingPathComponent("plugins_data", isDirectory: true),
        ]
        for dir in candidates where fm.fileExists(atPath: dir.path) {
            if let children = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ),
            children.count == 1,
            (try? children[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
            children[0].lastPathComponent.caseInsensitiveCompare(modFolderName) == .orderedSame {
                return children[0]
            }
            return dir
        }
        return nil
    }

    private func unwrapSingleSubdirectoryIfNeeded(_ dir: URL, modFolderName: String) -> URL {
        guard let children = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ),
        children.count == 1,
        (try? children[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            return dir
        }
        let child = children[0]
        let matchesModName = child.lastPathComponent.caseInsensitiveCompare(modFolderName) == .orderedSame
        let hasMainLua = fm.fileExists(atPath: child.appendingPathComponent("main.lua").path)
        let hasManifest = fm.fileExists(atPath: child.appendingPathComponent("manifest.json").path)
        return (matchesModName || hasMainLua || hasManifest) ? child : dir
    }

    private func parseLocalManifest(in extractRoot: URL, zipURL: URL) -> InstalledMod {
        let manifestURL = extractRoot.appendingPathComponent("manifest.json")
        if let rawData = try? Data(contentsOf: manifestURL) {
            let cleanData = rawData.starts(with: [0xEF, 0xBB, 0xBF]) ? Data(rawData.dropFirst(3)) : rawData
            if let manifest = try? JSONDecoder().decode(ThunderstoreZipManifest.self, from: cleanData),
               let name = manifest.name, !name.isEmpty {
                let owner = manifest.author ?? manifest.namespace ?? "Local"
                let id = "\(owner)-\(name)"
                return InstalledMod(
                    id: id,
                    name: name,
                    owner: owner,
                    version: manifest.versionNumber ?? "1.0.0",
                    description: manifest.description ?? "",
                    isEnabled: true,
                    dependencies: manifest.dependencies ?? [],
                    installedAt: Date(),
                    source: .localZip
                )
            }
        }

        let baseName = zipURL.deletingPathExtension().lastPathComponent
        return InstalledMod(
            id: "Local-\(baseName)",
            name: baseName,
            owner: "Local",
            version: "1.0.0",
            description: "",
            isEnabled: true,
            dependencies: [],
            installedAt: Date(),
            source: .localZip
        )
    }
}
