import Foundation

struct ThunderstorePackage: Codable, Identifiable, Sendable, Hashable {
    let uuid4: String
    let name: String
    let fullName: String
    let owner: String
    let packageURL: String
    let ratingScore: Int
    let categories: [String]
    let isDeprecated: Bool
    let isPinned: Bool
    let dateUpdated: String
    let versions: [ThunderstoreVersion]
    let totalDownloads: Int

    var id: String { uuid4 }

    var latestVersion: ThunderstoreVersion? {
        versions.first
    }

    init(
        uuid4: String,
        name: String,
        fullName: String,
        owner: String,
        packageURL: String,
        ratingScore: Int,
        categories: [String],
        isDeprecated: Bool,
        isPinned: Bool,
        dateUpdated: String,
        versions: [ThunderstoreVersion]
    ) {
        self.uuid4 = uuid4
        self.name = name
        self.fullName = fullName
        self.owner = owner
        self.packageURL = packageURL
        self.ratingScore = ratingScore
        self.categories = categories
        self.isDeprecated = isDeprecated
        self.isPinned = isPinned
        self.dateUpdated = dateUpdated
        self.versions = versions
        self.totalDownloads = versions.reduce(0) { $0 + $1.downloads }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let uuid4 = try container.decode(String.self, forKey: .uuid4)
        let name = try container.decode(String.self, forKey: .name)
        let fullName = try container.decode(String.self, forKey: .fullName)
        let owner = try container.decode(String.self, forKey: .owner)
        let packageURL = try container.decode(String.self, forKey: .packageURL)
        let ratingScore = try container.decode(Int.self, forKey: .ratingScore)
        let categories = try container.decode([String].self, forKey: .categories)
        let isDeprecated = try container.decode(Bool.self, forKey: .isDeprecated)
        let isPinned = try container.decode(Bool.self, forKey: .isPinned)
        let dateUpdated = try container.decode(String.self, forKey: .dateUpdated)
        let versions = try container.decode([ThunderstoreVersion].self, forKey: .versions)
        self.init(
            uuid4: uuid4,
            name: name,
            fullName: fullName,
            owner: owner,
            packageURL: packageURL,
            ratingScore: ratingScore,
            categories: categories,
            isDeprecated: isDeprecated,
            isPinned: isPinned,
            dateUpdated: dateUpdated,
            versions: versions
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(uuid4, forKey: .uuid4)
        try container.encode(name, forKey: .name)
        try container.encode(fullName, forKey: .fullName)
        try container.encode(owner, forKey: .owner)
        try container.encode(packageURL, forKey: .packageURL)
        try container.encode(ratingScore, forKey: .ratingScore)
        try container.encode(categories, forKey: .categories)
        try container.encode(isDeprecated, forKey: .isDeprecated)
        try container.encode(isPinned, forKey: .isPinned)
        try container.encode(dateUpdated, forKey: .dateUpdated)
        try container.encode(versions, forKey: .versions)
    }

    enum CodingKeys: String, CodingKey {
        case uuid4
        case name
        case fullName = "full_name"
        case owner
        case packageURL = "package_url"
        case ratingScore = "rating_score"
        case categories
        case isDeprecated = "is_deprecated"
        case isPinned = "is_pinned"
        case dateUpdated = "date_updated"
        case versions
    }
}

struct ThunderstoreVersion: Codable, Identifiable, Sendable, Hashable {
    let uuid4: String
    let name: String
    let fullName: String
    let versionNumber: String
    let description: String
    let downloadURL: String
    let downloads: Int
    let fileSize: Int
    let icon: String
    let dependencies: [String]
    let websiteURL: String
    let dateCreated: String

    var id: String { uuid4 }

    enum CodingKeys: String, CodingKey {
        case uuid4
        case name
        case fullName = "full_name"
        case versionNumber = "version_number"
        case description
        case downloadURL = "download_url"
        case downloads
        case fileSize = "file_size"
        case icon
        case dependencies
        case websiteURL = "website_url"
        case dateCreated = "date_created"
    }
}

struct DependencySpec: Sendable, Hashable {
    let fullName: String
    let version: String

    /// Splits `"Owner-PackageName-1.2.3"` on the last hyphen because owner/package names may contain hyphens.
    static func parse(_ raw: String) -> DependencySpec? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lastDash = trimmed.lastIndex(of: "-") else { return nil }
        let fullName = String(trimmed[..<lastDash])
        let version = String(trimmed[trimmed.index(after: lastDash)...])
        guard !fullName.isEmpty, !version.isEmpty else { return nil }
        return DependencySpec(fullName: fullName, version: version)
    }
}

struct ResolvedInstallItem: Sendable, Hashable, Identifiable {
    let package: ThunderstorePackage
    let version: ThunderstoreVersion

    var id: String { package.fullName }
}

enum ModSource: String, Codable, Sendable, Hashable {
    case thunderstore
    case localZip
}

struct InstalledMod: Codable, Identifiable, Sendable, Hashable {
    let id: String
    let name: String
    let owner: String
    var version: String
    var description: String
    var isEnabled: Bool
    var dependencies: [String]
    var installedAt: Date
    var source: ModSource
    var windowsBinaries: [String]? = nil

    var detectedWindowsBinaries: [String] {
        let immediate = ModCompatibilityInspector.immediateClassification(for: id)
        if immediate == .compatible || immediate == .nativeShim {
            return []
        }
        return windowsBinaries ?? []
    }
}

struct StoredMod: Codable, Identifiable, Sendable, Hashable {
    let modID: String
    let name: String
    let owner: String
    let version: String
    let description: String
    let dependencies: [String]
    let source: ModSource
    let storedAt: Date
    var windowsBinaries: [String]? = nil

    var id: String { "\(modID.lowercased())@\(version.lowercased())" }

    var detectedWindowsBinaries: [String] {
        let immediate = ModCompatibilityInspector.immediateClassification(for: modID)
        if immediate == .compatible || immediate == .nativeShim {
            return []
        }
        return windowsBinaries ?? []
    }

    func toInstalledMod(isEnabled: Bool = true, installedAt: Date = Date()) -> InstalledMod {
        InstalledMod(
            id: modID,
            name: name,
            owner: owner,
            version: version,
            description: description,
            isEnabled: isEnabled,
            dependencies: dependencies,
            installedAt: installedAt,
            source: source,
            windowsBinaries: windowsBinaries
        )
    }
}

enum ModUpdateMode: String, CaseIterable, Identifiable, Sendable {
    case manual
    case automatic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .manual: return "Manual"
        case .automatic: return "Auto"
        }
    }
}

struct ModUpdate: Identifiable, Sendable, Hashable {
    let mod: InstalledMod
    let package: ThunderstorePackage
    let targetVersion: ThunderstoreVersion

    var id: String { mod.id }
    var currentVersion: String { mod.version }
    var latestVersion: String { targetVersion.versionNumber }

    static func isNewerVersion(_ candidate: String, than current: String) -> Bool {
        let normalizedCandidate = normalizeVersion(candidate)
        let normalizedCurrent = normalizeVersion(current)
        guard !normalizedCandidate.isEmpty,
              !normalizedCurrent.isEmpty,
              normalizedCandidate.caseInsensitiveCompare(normalizedCurrent) != .orderedSame else {
            return false
        }

        guard let lhs = parseSemVer(normalizedCandidate),
              let rhs = parseSemVer(normalizedCurrent) else {
            return normalizedCandidate.compare(normalizedCurrent, options: [.numeric, .caseInsensitive]) == .orderedDescending
        }

        let count = max(lhs.core.count, rhs.core.count)
        for index in 0 ..< count {
            let l = index < lhs.core.count ? lhs.core[index] : 0
            let r = index < rhs.core.count ? rhs.core[index] : 0
            if l != r {
                return l > r
            }
        }

        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil):
            return false
        case (nil, .some):
            return true
        case (.some, nil):
            return false
        case let (.some(lhsPre), .some(rhsPre)):
            let lhsParts = lhsPre.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            let rhsParts = rhsPre.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            let preCount = min(lhsParts.count, rhsParts.count)
            for index in 0 ..< preCount {
                let l = lhsParts[index]
                let r = rhsParts[index]
                if l == r { continue }
                let lInt = Int(l)
                let rInt = Int(r)
                switch (lInt, rInt) {
                case let (.some(li), .some(ri)):
                    return li > ri
                case (.some, nil):
                    return false
                case (nil, .some):
                    return true
                case (nil, nil):
                    return l > r
                }
            }
            return lhsParts.count > rhsParts.count
        }
    }

    private static func normalizeVersion(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        if let plusIndex = trimmed.firstIndex(of: "+") {
            trimmed = String(trimmed[..<plusIndex])
        }
        return trimmed
    }

    private static func parseSemVer(_ version: String) -> (core: [Int], prerelease: String?)? {
        let parts = version.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreSegments = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard !coreSegments.isEmpty else { return nil }
        var coreInts: [Int] = []
        coreInts.reserveCapacity(coreSegments.count)
        for segment in coreSegments {
            guard let value = Int(segment) else { return nil }
            coreInts.append(value)
        }
        let prerelease = parts.count > 1 && !parts[1].isEmpty ? String(parts[1]) : nil
        return (coreInts, prerelease)
    }
}
