import Foundation

actor GameDetector {
    static func parseLibraryFoldersVDF(_ content: String) -> [URL] {
        var urls: [URL] = []
        var seen: Set<String> = []

        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("\"path\"") else { continue }
            let parts = line.split(separator: "\"", omittingEmptySubsequences: false)
            // Expected layout: ["", "path", "\t\t", "<value>", ""]
            guard parts.count >= 4 else { continue }
            let unescaped = String(parts[3]).replacingOccurrences(of: "\\\\", with: "\\")
            guard !unescaped.isEmpty, seen.insert(unescaped).inserted else { continue }
            urls.append(URL(fileURLWithPath: unescaped, isDirectory: true))
        }
        return urls
    }

    func detectGame(customPath: URL? = nil) -> GameInstallation? {
        if let customPath, let installation = inspectCandidate(customPath) {
            return installation
        }

        let steamVDF = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Steam/steamapps/libraryfolders.vdf")
        guard let vdfContent = try? String(contentsOf: steamVDF, encoding: .utf8) else {
            return nil
        }

        for libraryURL in Self.parseLibraryFoldersVDF(vdfContent) {
            let appURL = libraryURL
                .appendingPathComponent("steamapps/common/Hades II/Hades II.app", isDirectory: true)
            if let installation = inspectCandidate(appURL) {
                return installation
            }
        }
        return nil
    }

    private func inspectCandidate(_ url: URL) -> GameInstallation? {
        let appURL: URL
        if url.pathExtension == "app" {
            appURL = url
        } else if url.lastPathComponent == "Hades II",
                  url.deletingLastPathComponent().lastPathComponent == "MacOS" {
            appURL = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        } else {
            return nil
        }

        let exeURL = appURL.appendingPathComponent("Contents/MacOS/Hades II")
        guard FileManager.default.isExecutableFile(atPath: exeURL.path) else {
            return nil
        }

        let archs: [String]
        if let lipo = try? SystemCommand.run("/usr/bin/lipo", arguments: ["-archs", exeURL.path]),
           lipo.exitCode == 0 {
            archs = lipo.stdout.split(whereSeparator: \.isWhitespace).map(String.init)
        } else {
            archs = []
        }

        let version = readBundleVersion(appURL: appURL)
        let sha256 = (try? SystemCommand.sha256(of: exeURL)) ?? ""

        return GameInstallation(
            appURL: appURL,
            executableURL: exeURL,
            version: version,
            architectures: archs,
            sha256: sha256
        )
    }

    private func readBundleVersion(appURL: URL) -> String {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return "Unknown"
        }
        if let short = plist["CFBundleShortVersionString"] as? String, !short.isEmpty {
            return short
        }
        if let build = plist["CFBundleVersion"] as? String, !build.isEmpty {
            return build
        }
        return "Unknown"
    }
}
