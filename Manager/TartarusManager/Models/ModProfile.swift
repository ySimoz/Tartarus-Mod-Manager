import Foundation

struct MissingDependencyIssue: Identifiable, Sendable, Equatable {
    let dependencyID: String
    let isInstalledButDisabled: Bool
    let requiredBy: [String]

    var id: String { dependencyID.lowercased() }
}

struct ModProfile: Codable, Identifiable, Sendable, Hashable {
    let id: UUID
    var name: String
    let createdAt: Date
    var mods: [InstalledMod]

    var enabledModCount: Int {
        mods.filter(\.isEnabled).count
    }

    /// Finds required non-native dependencies of enabled mods that are missing or disabled.
    func missingDependencies() -> [MissingDependencyIssue] {
        var lookup: [String: InstalledMod] = [:]
        for mod in mods {
            lookup[mod.id.lowercased()] = mod
        }

        var missingByKey: [String: (id: String, disabled: Bool, requiredBy: Set<String>)] = [:]
        for mod in mods where mod.isEnabled {
            for rawDep in mod.dependencies {
                guard let spec = DependencySpec.parse(rawDep) else { continue }
                let key = spec.fullName.lowercased()
                if ThunderstoreAPI.nativeProvidedPackages.contains(key) {
                    continue
                }
                if let existing = lookup[key], existing.isEnabled {
                    continue
                }
                let existing = lookup[key]
                let canonicalID = existing?.id ?? spec.fullName
                let isDisabled = existing != nil
                var entry = missingByKey[key] ?? (id: canonicalID, disabled: isDisabled, requiredBy: [])
                entry.requiredBy.insert(mod.name)
                missingByKey[key] = entry
            }
        }

        return missingByKey.values
            .map { entry in
                MissingDependencyIssue(
                    dependencyID: entry.id,
                    isInstalledButDisabled: entry.disabled,
                    requiredBy: entry.requiredBy.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
                )
            }
            .sorted { $0.dependencyID.localizedCaseInsensitiveCompare($1.dependencyID) == .orderedAscending }
    }

    /// Returns enabled mods that declare a dependency on `modID`.
    func enabledDependents(of modID: String) -> [InstalledMod] {
        let target = modID.lowercased()
        return mods
            .filter { mod in
                guard mod.isEnabled, mod.id.lowercased() != target else { return false }
                return mod.dependencies.contains { rawDep in
                    DependencySpec.parse(rawDep)?.fullName.lowercased() == target
                }
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

struct GameInstallation: Sendable, Equatable {
    let appURL: URL
    let executableURL: URL
    let version: String
    let architectures: [String]
    let sha256: String
}

struct LogEntry: Identifiable, Sendable {
    enum Stream: String, Sendable {
        case stdout
        case stderr
        case loader
        case system
    }

    enum Severity: Sendable, Equatable {
        case normal
        case warning
        case error
    }

    let id: UUID
    let timestamp: Date
    let stream: Stream
    let message: String
    let severity: Severity

    private static func classifySeverity(stream: Stream, message: String) -> Severity {
        let lower = message.lowercased()
        if stream == .stderr {
            if lower.contains("setting breakpad minidump")
                || lower.contains("steaminternal_setminidumpsteamid")
                || lower.contains("[s_api] steamapi_init(): loaded") {
                return .normal
            }
            if !lower.hasPrefix("[hell2modding]") {
                return .error
            }
        }
        if lower.contains("[lua:error]")
            || lower.contains("plugin runtime error")
            || lower.contains("plugin load error")
            || lower.contains("callback error")
            || lower.contains("sjson hook error")
            || lower.contains("init exception:")
            || lower.contains("missing dependencies:")
            || lower.contains("] error:")
            || lower.hasPrefix("error:")
            || (lower.contains("on_import.") && lower.contains("error")) {
            return .error
        }
        if lower.contains("[lua:warn]")
            || lower.contains("without tartarus steam wrapper")
            || lower.contains("timed out waiting for steam")
            || lower.contains("windows binar") {
            return .warning
        }
        return .normal
    }

    init(id: UUID = UUID(), timestamp: Date = Date(), stream: Stream, message: String) {
        self.id = id
        self.timestamp = timestamp
        self.stream = stream
        self.message = message
        self.severity = Self.classifySeverity(stream: stream, message: message)
    }
}
