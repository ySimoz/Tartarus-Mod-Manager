import CryptoKit
import Foundation

struct CommandResult: Sendable {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

enum SystemCommandError: LocalizedError {
    case nonZeroExit(executable: String, code: Int32, stderr: String)

    var errorDescription: String? {
        switch self {
        case let .nonZeroExit(executable, code, stderr):
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.isEmpty {
                return "\(executable) exited with code \(code)"
            }
            return "\(executable) failed (\(code)): \(detail)"
        }
    }
}

enum SystemCommand {
    static var appSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("TartarusManager", isDirectory: true)
    }

    static func migrateLegacyAppSupportIfNeeded(in baseDirectory: URL? = nil) {
        let fm = FileManager.default
        let base = baseDirectory
            ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let legacyDir = base.appendingPathComponent("OlympusManager", isDirectory: true)
        let currentDir = base.appendingPathComponent("TartarusManager", isDirectory: true)
        guard !fm.fileExists(atPath: currentDir.path), fm.fileExists(atPath: legacyDir.path) else {
            return
        }
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        try? fm.moveItem(at: legacyDir, to: currentDir)
    }

    private final class DataBox: @unchecked Sendable {
        var data = Data()
    }

    static func run(_ executablePath: String, arguments: [String]) throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()

        let outBox = DataBox()
        let errBox = DataBox()
        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .userInitiated)

        group.enter()
        queue.async {
            outBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        group.enter()
        queue.async {
            errBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        group.wait()
        process.waitUntilExit()

        return CommandResult(
            exitCode: process.terminationStatus,
            stdout: String(decoding: outBox.data, as: UTF8.self),
            stderr: String(decoding: errBox.data, as: UTF8.self)
        )
    }

    static func sha256(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
