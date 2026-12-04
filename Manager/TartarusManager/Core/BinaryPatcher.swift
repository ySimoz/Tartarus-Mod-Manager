import Foundation

enum BinaryPatcherError: LocalizedError {
    case backupMissing
    case backupCorrupted(expected: String, actual: String)
    case invalidExecutable(String)

    var errorDescription: String? {
        switch self {
        case .backupMissing:
            return "Vanilla backup not found"
        case let .backupCorrupted(expected, actual):
            return "Backup SHA-256 mismatch (\(actual.prefix(12)) != \(expected.prefix(12)))"
        case let .invalidExecutable(detail):
            return "Invalid game executable: \(detail)"
        }
    }
}

actor BinaryPatcher {
    struct PatchStatus: Sendable, Equatable {
        let isInjectionReady: Bool
        let hasHardenedRuntime: Bool
        let hasBackup: Bool
        let currentSHA256: String
        let detail: String
    }

    private let backupDirectory: URL
    private let fm = FileManager.default

    init(baseDirectory: URL = SystemCommand.appSupportDirectory) {
        self.backupDirectory = baseDirectory.appendingPathComponent("Backups", isDirectory: true)
    }

    private var backupBinaryURL: URL {
        backupDirectory.appendingPathComponent("Hades II.vanilla")
    }

    private var backupSHAURL: URL {
        backupDirectory.appendingPathComponent("Hades II.vanilla.sha256")
    }

    private static let validMachOMagics: Set<[UInt8]> = [
        [0xCF, 0xFA, 0xED, 0xFE],
        [0xFE, 0xED, 0xFA, 0xCF],
        [0xCA, 0xFE, 0xBA, 0xBE],
        [0xBE, 0xBA, 0xFE, 0xCA],
        [0xCE, 0xFA, 0xED, 0xFE],
        [0xFE, 0xED, 0xFA, 0xCE],
    ]

    nonisolated static func validateMachOExecutable(at url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true, values.isRegularFile == true else {
            throw BinaryPatcherError.invalidExecutable("Target must be a regular binary file")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let magicData = try handle.read(upToCount: 4),
              magicData.count == 4,
              validMachOMagics.contains(Array(magicData)) else {
            throw BinaryPatcherError.invalidExecutable("Target is not a Mach-O binary")
        }
    }

    func inspect(executableURL: URL) -> PatchStatus {
        let cs = try? SystemCommand.run("/usr/bin/codesign", arguments: ["-dvv", executableURL.path])
        let combined = (cs?.stdout ?? "") + "\n" + (cs?.stderr ?? "")
        let hasRuntime = combined.contains("(adhoc,runtime)") || combined.range(of: #"flags=0x[0-9a-f]+\([^)]*runtime"#, options: .regularExpression) != nil

        let ent = try? SystemCommand.run("/usr/bin/codesign", arguments: ["-d", "--entitlements", "-", "--xml", executableURL.path])
        let entText = ent?.stdout ?? ""
        let allowsDyld = entText.contains("com.apple.security.cs.allow-dyld-environment-variables")
            && entText.contains("com.apple.security.cs.disable-library-validation")

        let ready = !hasRuntime || allowsDyld
        let sha = (try? SystemCommand.sha256(of: executableURL)) ?? ""
        let hasBackup = fm.fileExists(atPath: backupBinaryURL.path) && fm.fileExists(atPath: backupSHAURL.path)

        let detail: String
        if !hasRuntime {
            detail = "Ad-hoc signed without Hardened Runtime"
        } else if allowsDyld {
            detail = "Hardened Runtime permits DYLD injection via entitlements"
        } else {
            detail = "Hardened Runtime blocks DYLD injection"
        }

        return PatchStatus(
            isInjectionReady: ready,
            hasHardenedRuntime: hasRuntime,
            hasBackup: hasBackup,
            currentSHA256: sha,
            detail: detail
        )
    }

    func patch(executableURL: URL, force: Bool = false) throws -> PatchStatus {
        try Self.validateMachOExecutable(at: executableURL)
        let current = inspect(executableURL: executableURL)
        if current.isInjectionReady && !force {
            return current
        }

        try fm.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: backupBinaryURL.path) {
            try fm.copyItem(at: executableURL, to: backupBinaryURL)
            let sha = try SystemCommand.sha256(of: backupBinaryURL)
            try sha.write(to: backupSHAURL, atomically: true, encoding: .utf8)
        }

        let removeRes = try SystemCommand.run("/usr/bin/codesign", arguments: ["--remove-signature", executableURL.path])
        if removeRes.exitCode != 0 {
            throw SystemCommandError.nonZeroExit(executable: "codesign --remove-signature", code: removeRes.exitCode, stderr: removeRes.stderr)
        }

        let signRes = try SystemCommand.run("/usr/bin/codesign", arguments: ["--force", "--sign", "-", executableURL.path])
        if signRes.exitCode != 0 {
            _ = try? restore(executableURL: executableURL)
            throw SystemCommandError.nonZeroExit(executable: "codesign --sign -", code: signRes.exitCode, stderr: signRes.stderr)
        }

        let verifyRes = try SystemCommand.run("/usr/bin/codesign", arguments: ["--verify", "--strict", executableURL.path])
        if verifyRes.exitCode != 0 {
            _ = try? restore(executableURL: executableURL)
            throw SystemCommandError.nonZeroExit(executable: "codesign --verify", code: verifyRes.exitCode, stderr: verifyRes.stderr)
        }

        return inspect(executableURL: executableURL)
    }

    func restore(executableURL: URL) throws -> PatchStatus {
        try Self.validateMachOExecutable(at: executableURL)
        guard fm.fileExists(atPath: backupBinaryURL.path),
              fm.fileExists(atPath: backupSHAURL.path) else {
            throw BinaryPatcherError.backupMissing
        }

        let expectedSHA = try String(contentsOf: backupSHAURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let actualBackupSHA = try SystemCommand.sha256(of: backupBinaryURL)
        guard expectedSHA == actualBackupSHA else {
            throw BinaryPatcherError.backupCorrupted(expected: expectedSHA, actual: actualBackupSHA)
        }

        let tempDest = executableURL.deletingLastPathComponent().appendingPathComponent(".Hades II.restore.\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tempDest) }
        try fm.copyItem(at: backupBinaryURL, to: tempDest)
        _ = try fm.replaceItemAt(executableURL, withItemAt: tempDest)

        let restoredSHA = try SystemCommand.sha256(of: executableURL)
        guard restoredSHA == expectedSHA else {
            throw BinaryPatcherError.backupCorrupted(expected: expectedSHA, actual: restoredSHA)
        }

        return inspect(executableURL: executableURL)
    }
}
