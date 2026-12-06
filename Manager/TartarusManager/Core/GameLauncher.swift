import AppKit
import Darwin
import Foundation

enum LaunchMode: String, CaseIterable, Identifiable, Sendable {
    case direct
    case steam

    var id: String { rawValue }

    var title: String {
        switch self {
        case .direct: return "Direct"
        case .steam: return "Steam"
        }
    }
}

enum GameLauncherError: LocalizedError {
    case alreadyRunning
    case loaderDylibMissing

    var errorDescription: String? {
        switch self {
        case .alreadyRunning: return "Hades II is already running"
        case .loaderDylibMissing: return "libHell2Modding.dylib not found in app bundle or Loader/build"
        }
    }
}

enum SteamConfigError: LocalizedError {
    case steamIsRunning
    case steamConfigNotFound
    case hades2NotInSteamConfig

    var errorDescription: String? {
        switch self {
        case .steamIsRunning:
            return "Quit Steam before configuring Launch Options so Steam does not overwrite them on exit"
        case .steamConfigNotFound:
            return "No Steam localconfig.vdf found in ~/Library/Application Support/Steam/userdata"
        case .hades2NotInSteamConfig:
            return "Hades II (App ID 1145350) was not found in Steam's localconfig.vdf. Launch Hades II once through Steam first, then retry."
        }
    }
}

enum StopGameResult: Equatable, Sendable {
    case alreadyStopped
    case stoppedGracefully
    case stoppedForcefully
    case failed(remainingPIDs: [pid_t])
}

actor GameLauncher {
    nonisolated static let steamAppID = "1145350"
    nonisolated static let gameBundleIdentifier = "com.supergiantgames.macos.hades2"
    private nonisolated static let zombieProcessStatus: UInt32 = 5 // SZOMB in <sys/proc.h>

    private var activeProcess: Process?
    private var logTailTask: Task<Void, Never>?
    private var steamMonitorTask: Task<Void, Never>?
    private var trackedSteamPID: pid_t?
    private var pendingSteamExitHandler: (@Sendable (Int32) -> Void)?
    private var lastExecutableURL: URL?
    private var sessionID: UInt64 = 0
    private var isTerminating = false

    nonisolated static func resolveDylibURL(override: URL? = nil) -> URL? {
        let fm = FileManager.default
        if let override, fm.fileExists(atPath: override.path) {
            return override
        }
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("libHell2Modding.dylib"),
           fm.fileExists(atPath: bundled.path) {
            return bundled
        }

        // Development fallback: walk up from bundle or cwd to locate Loader/build/libHell2Modding.dylib.
        let roots = [Bundle.main.bundleURL, URL(fileURLWithPath: fm.currentDirectoryPath)]
        for root in roots {
            var current = root
            for _ in 0 ..< 8 {
                let candidate = current.appendingPathComponent("Loader/build/libHell2Modding.dylib")
                if fm.fileExists(atPath: candidate.path) {
                    return candidate
                }
                let parent = current.deletingLastPathComponent()
                if parent.path == current.path { break }
                current = parent
            }
        }
        return nil
    }

    static var defaultLoaderLogURL: URL {
        SystemCommand.appSupportDirectory
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("loader.log")
    }

    nonisolated static func steamWrapperURL(in baseDirectory: URL = SystemCommand.appSupportDirectory) -> URL {
        baseDirectory.appendingPathComponent("steam-launch.sh")
    }

    nonisolated static func steamStateURL(in baseDirectory: URL = SystemCommand.appSupportDirectory) -> URL {
        baseDirectory.appendingPathComponent("steam-launch-state.env")
    }

    nonisolated static func steamPIDURL(in baseDirectory: URL = SystemCommand.appSupportDirectory) -> URL {
        baseDirectory.appendingPathComponent("steam-game.pid")
    }

    nonisolated static func steamLaunchOption(in baseDirectory: URL = SystemCommand.appSupportDirectory) -> String {
        "\"\(steamWrapperURL(in: baseDirectory).path)\" %command%"
    }

    @discardableResult
    nonisolated static func ensureSteamWrapperScript(in baseDirectory: URL = SystemCommand.appSupportDirectory) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let url = steamWrapperURL(in: baseDirectory)
        try steamWrapperScriptContents.write(to: url, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    nonisolated static func writeSteamLaunchState(
        modded: Bool,
        dylibURL: URL?,
        profileDirectory: URL,
        loaderLogURL: URL,
        timestamp: Int = Int(Date().timeIntervalSince1970),
        in baseDirectory: URL = SystemCommand.appSupportDirectory
    ) throws {
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let sanitize: (String) -> String = {
            $0.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
        }
        let lines = [
            "TARTARUS_MODE=\(modded ? "modded" : "vanilla")",
            "TARTARUS_DYLIB=\(sanitize(dylibURL?.path ?? ""))",
            "TARTARUS_PROFILE_DIR=\(sanitize(profileDirectory.path))",
            "TARTARUS_LOG_FILE=\(sanitize(loaderLogURL.path))",
            "TARTARUS_TIMESTAMP=\(timestamp)",
        ]
        try (lines.joined(separator: "\n") + "\n").write(
            to: steamStateURL(in: baseDirectory),
            atomically: true,
            encoding: .utf8
        )
    }

    nonisolated static func isSteamLaunchOptionConfigured(
        appID: String = steamAppID,
        steamDirectory: URL? = nil,
        wrapperFileName: String = "steam-launch.sh"
    ) -> Bool {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let steamRoot = steamDirectory ?? appSupport.appendingPathComponent("Steam", isDirectory: true)
        let userdataDir = steamRoot.appendingPathComponent("userdata", isDirectory: true)
        guard let users = try? fm.contentsOfDirectory(
            at: userdataDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        for userDir in users {
            let configURL = userDir.appendingPathComponent("config/localconfig.vdf")
            guard let text = try? String(contentsOf: configURL, encoding: .utf8) else { continue }
            if localConfigContainsWrapper(text, appID: appID, wrapperFileName: wrapperFileName) {
                return true
            }
        }
        return false
    }

    nonisolated static func localConfigContainsWrapper(
        _ contents: String,
        appID: String = steamAppID,
        wrapperFileName: String = "steam-launch.sh"
    ) -> Bool {
        let appHeader = "\"\(appID)\""
        var braceDepth = 0
        var pendingAppHeader = false
        var activeAppDepth: Int?

        for rawLine in contents.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            if trimmed == "{" {
                braceDepth += 1
                if pendingAppHeader {
                    activeAppDepth = braceDepth
                    pendingAppHeader = false
                }
                continue
            }

            if trimmed == "}" {
                if let targetDepth = activeAppDepth, braceDepth == targetDepth {
                    activeAppDepth = nil
                }
                braceDepth = max(0, braceDepth - 1)
                pendingAppHeader = false
                continue
            }

            pendingAppHeader = false
            if trimmed == appHeader {
                pendingAppHeader = true
                continue
            }

            if let targetDepth = activeAppDepth, braceDepth >= targetDepth {
                if trimmed.hasPrefix("\"LaunchOptions\"")
                    && trimmed.contains(wrapperFileName)
                    && trimmed.contains("%command%") {
                    return true
                }
            }
        }
        return false
    }

    @MainActor
    static func isSteamRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.valvesoftware.steam").isEmpty
    }

    nonisolated static func upsertLaunchOption(
        in contents: String,
        option: String,
        appID: String = steamAppID,
        wrapperFileName: String = "steam-launch.sh"
    ) -> String? {
        let lineSeparator = contents.contains("\r\n") ? "\r\n" : "\n"
        var lines = contents
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map(String.init)

        let appHeader = "\"\(appID)\""
        var braceDepth = 0
        var pendingAppHeader = false
        var activeAppDepth: Int?
        var openingBraceIndex: Int?
        var existingLaunchOptionsIndex: Int?
        var foundTargetBlock = false

        for idx in lines.indices {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            if trimmed == "{" {
                braceDepth += 1
                if pendingAppHeader {
                    activeAppDepth = braceDepth
                    openingBraceIndex = idx
                    foundTargetBlock = true
                    pendingAppHeader = false
                }
                continue
            }

            if trimmed == "}" {
                if let targetDepth = activeAppDepth, braceDepth == targetDepth {
                    break
                }
                braceDepth = max(0, braceDepth - 1)
                pendingAppHeader = false
                continue
            }

            pendingAppHeader = false
            if trimmed == appHeader {
                pendingAppHeader = true
                continue
            }

            if let targetDepth = activeAppDepth, braceDepth == targetDepth {
                if trimmed.hasPrefix("\"LaunchOptions\"") {
                    if trimmed.contains(wrapperFileName) && trimmed.contains("%command%") {
                        return contents
                    }
                    existingLaunchOptionsIndex = idx
                }
            }
        }

        guard foundTargetBlock, let openIdx = openingBraceIndex else {
            return nil
        }

        let escapedOption = option
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")

        if let existingIdx = existingLaunchOptionsIndex {
            let indent = String(lines[existingIdx].prefix { $0 == "\t" || $0 == " " })
            lines[existingIdx] = "\(indent)\"LaunchOptions\"\t\t\"\(escapedOption)\""
        } else {
            let braceIndent = String(lines[openIdx].prefix { $0 == "\t" || $0 == " " })
            let childIndent = braceIndent + "\t"
            lines.insert("\(childIndent)\"LaunchOptions\"\t\t\"\(escapedOption)\"", at: openIdx + 1)
        }

        return lines.joined(separator: lineSeparator)
    }

    @discardableResult
    static func configureSteamLaunchOption(
        appID: String = steamAppID,
        steamDirectory: URL? = nil,
        baseDirectory: URL = SystemCommand.appSupportDirectory,
        allowWhenSteamRunning: Bool = false
    ) async throws -> Int {
        _ = try ensureSteamWrapperScript(in: baseDirectory)
        if !allowWhenSteamRunning {
            let running = await MainActor.run { isSteamRunning() }
            if running {
                throw SteamConfigError.steamIsRunning
            }
        }

        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let steamRoot = steamDirectory ?? appSupport.appendingPathComponent("Steam", isDirectory: true)
        let userdataDir = steamRoot.appendingPathComponent("userdata", isDirectory: true)

        guard let users = try? fm.contentsOfDirectory(
            at: userdataDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            throw SteamConfigError.steamConfigNotFound
        }

        let configURLs = users
            .map { $0.appendingPathComponent("config/localconfig.vdf") }
            .filter { fm.fileExists(atPath: $0.path) }

        guard !configURLs.isEmpty else {
            throw SteamConfigError.steamConfigNotFound
        }

        let option = steamLaunchOption(in: baseDirectory)
        let wrapperName = steamWrapperURL(in: baseDirectory).lastPathComponent
        var updatedCount = 0

        for configURL in configURLs {
            guard let text = try? String(contentsOf: configURL, encoding: .utf8),
                  let updated = upsertLaunchOption(
                      in: text,
                      option: option,
                      appID: appID,
                      wrapperFileName: wrapperName
                  ) else {
                continue
            }

            if updated != text {
                let backupURL = configURL.deletingLastPathComponent().appendingPathComponent("localconfig.vdf.tartarus.bak")
                if !fm.fileExists(atPath: backupURL.path) {
                    try fm.copyItem(at: configURL, to: backupURL)
                }
                try updated.write(to: configURL, atomically: true, encoding: .utf8)
            }
            updatedCount += 1
        }

        guard updatedCount > 0 else {
            throw SteamConfigError.hades2NotInSteamConfig
        }
        return updatedCount
    }

    private nonisolated static let steamWrapperScriptContents = """
    #!/bin/sh
    # Auto-generated by Tartarus Mod Manager.
    SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
    STATE_FILE="$SCRIPT_DIR/steam-launch-state.env"
    PID_FILE="$SCRIPT_DIR/steam-game.pid"

    TARTARUS_MODE="vanilla"
    TARTARUS_DYLIB=""
    TARTARUS_PROFILE_DIR=""
    TARTARUS_LOG_FILE=""
    TARTARUS_TIMESTAMP="0"

    if [ -f "$STATE_FILE" ]; then
        while IFS='=' read -r key val; do
            case "$key" in
                TARTARUS_MODE) TARTARUS_MODE="$val" ;;
                TARTARUS_DYLIB) TARTARUS_DYLIB="$val" ;;
                TARTARUS_PROFILE_DIR) TARTARUS_PROFILE_DIR="$val" ;;
                TARTARUS_LOG_FILE) TARTARUS_LOG_FILE="$val" ;;
                TARTARUS_TIMESTAMP) TARTARUS_TIMESTAMP="$val" ;;
            esac
        done < "$STATE_FILE"
        rm -f "$STATE_FILE"
    fi

    TARGET="$1"
    shift

    if [ -d "$TARGET" ]; then
        case "$TARGET" in
            *.app|*.app/)
                APP_PATH="${TARGET%/}"
                EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP_PATH/Contents/Info.plist" 2>/dev/null)"
                if [ -n "$EXEC_NAME" ] && [ -x "$APP_PATH/Contents/MacOS/$EXEC_NAME" ]; then
                    TARGET="$APP_PATH/Contents/MacOS/$EXEC_NAME"
                elif [ -x "$APP_PATH/Contents/MacOS/Hades II" ]; then
                    TARGET="$APP_PATH/Contents/MacOS/Hades II"
                fi
                ;;
        esac
    fi

    COMBINED_DYLD="${DYLD_INSERT_LIBRARIES:-}"
    if [ -n "${STEAM_DYLD_INSERT_LIBRARIES:-}" ]; then
        if [ -n "$COMBINED_DYLD" ]; then
            COMBINED_DYLD="$STEAM_DYLD_INSERT_LIBRARIES:$COMBINED_DYLD"
        else
            COMBINED_DYLD="$STEAM_DYLD_INSERT_LIBRARIES"
        fi
    fi

    NOW="$(date +%s)"
    AGE=$((NOW - TARTARUS_TIMESTAMP))
    if [ "$TARTARUS_MODE" = "modded" ] && [ "$AGE" -ge 0 ] && [ "$AGE" -le 300 ] && [ -n "$TARTARUS_DYLIB" ] && [ -f "$TARTARUS_DYLIB" ]; then
        if [ -n "$COMBINED_DYLD" ]; then
            COMBINED_DYLD="$COMBINED_DYLD:$TARTARUS_DYLIB"
        else
            COMBINED_DYLD="$TARTARUS_DYLIB"
        fi
        export HELL2MODDING_PROFILE_DIR="$TARTARUS_PROFILE_DIR"
        export HELL2MODDING_LOG_FILE="$TARTARUS_LOG_FILE"
    else
        unset HELL2MODDING_PROFILE_DIR
        unset HELL2MODDING_LOG_FILE
    fi

    if [ -n "$COMBINED_DYLD" ]; then
        export DYLD_INSERT_LIBRARIES="$COMBINED_DYLD"
    fi

    echo "$$" > "$PID_FILE"
    cd "$(dirname -- "$TARGET")" 2>/dev/null || true
    exec "$TARGET" "$@"
    """

    func launch(
        executableURL: URL,
        profileDirectory: URL,
        modded: Bool,
        mode: LaunchMode = .direct,
        dylibOverride: URL? = nil,
        onLog: @escaping @Sendable (LogEntry) -> Void,
        onExit: @escaping @Sendable (Int32) -> Void
    ) throws {
        guard activeProcess == nil && steamMonitorTask == nil && !isTerminating else {
            throw GameLauncherError.alreadyRunning
        }

        lastExecutableURL = executableURL

        if mode == .steam {
            sessionID &+= 1
            let currentSessionID = sessionID
            try launchViaSteam(
                executableURL: executableURL,
                profileDirectory: profileDirectory,
                modded: modded,
                dylibOverride: dylibOverride,
                sessionID: currentSessionID,
                onLog: onLog,
                onExit: onExit
            )
            return
        }

        let loaderLogURL = Self.defaultLoaderLogURL
        let fm = FileManager.default
        try fm.createDirectory(at: loaderLogURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var environment = ProcessInfo.processInfo.environment
        environment["SteamAppId"] = "1145350"

        if modded {
            guard let dylibURL = Self.resolveDylibURL(override: dylibOverride) else {
                throw GameLauncherError.loaderDylibMissing
            }
            try? fm.removeItem(at: loaderLogURL)
            environment["DYLD_INSERT_LIBRARIES"] = dylibURL.path
            environment["HELL2MODDING_PROFILE_DIR"] = profileDirectory.path
            environment["HELL2MODDING_LOG_FILE"] = loaderLogURL.path
            onLog(LogEntry(stream: .system, message: "Injecting \(dylibURL.lastPathComponent) with profile \(profileDirectory.lastPathComponent)"))
        } else {
            environment.removeValue(forKey: "DYLD_INSERT_LIBRARIES")
            environment.removeValue(forKey: "HELL2MODDING_PROFILE_DIR")
            environment.removeValue(forKey: "HELL2MODDING_LOG_FILE")
            onLog(LogEntry(stream: .system, message: "Launching vanilla Hades II"))
        }

        let process = Process()
        process.executableURL = executableURL
        process.currentDirectoryURL = executableURL.deletingLastPathComponent()
        process.environment = environment

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        attachPipeHandler(stdoutPipe.fileHandleForReading, stream: .stdout, onLog: onLog)
        attachPipeHandler(stderrPipe.fileHandleForReading, stream: .stderr, tailingLoaderLog: modded, onLog: onLog)

        sessionID &+= 1
        let currentSessionID = sessionID
        process.terminationHandler = { [weak self] terminated in
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            let code = terminated.terminationStatus
            Task {
                await self?.handleTermination(
                    sessionID: currentSessionID,
                    status: code,
                    loaderLogURL: modded ? loaderLogURL : nil,
                    onLog: onLog,
                    onExit: onExit
                )
            }
        }

        try process.run()
        activeProcess = process

        if modded {
            startTailingLoaderLog(at: loaderLogURL, onLog: onLog)
        }
    }

    nonisolated static func processExecutablePath(pid: pid_t) -> String? {
        guard pid > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = Darwin.proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard len > 0 else { return nil }
        let bytes = buffer.prefix(Int(len)).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    nonisolated static func isProcessAlive(pid: pid_t) -> Bool {
        guard pid > 1, kill(pid, 0) == 0 else { return false }
        var bsdInfo = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let result = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, size)
        if result == size {
            return bsdInfo.pbi_status != zombieProcessStatus
        }
        return true
    }

    nonisolated static func matchesHadesExecutablePath(_ processPath: String, expectedExecutablePath: String?) -> Bool {
        guard !processPath.isEmpty else { return false }
        let standardized = URL(fileURLWithPath: processPath).standardizedFileURL.path
        let resolved = URL(fileURLWithPath: processPath).resolvingSymlinksInPath().path

        if let expected = expectedExecutablePath, !expected.isEmpty {
            let expectedURL = URL(fileURLWithPath: expected)
            let expectedStandardized = expectedURL.standardizedFileURL.path
            let expectedResolved = expectedURL.resolvingSymlinksInPath().path
            if standardized == expectedStandardized
                || standardized == expectedResolved
                || resolved == expectedStandardized
                || resolved == expectedResolved {
                return true
            }
        }

        return standardized.hasSuffix("/Hades II.app/Contents/MacOS/Hades II")
            || resolved.hasSuffix("/Hades II.app/Contents/MacOS/Hades II")
    }

    nonisolated static func isLikelyHadesProcess(pid: pid_t, expectedExecutablePath: String? = nil) -> Bool {
        guard pid > 1, pid != getpid() else { return false }
        guard let path = processExecutablePath(pid: pid) else { return false }
        return matchesHadesExecutablePath(path, expectedExecutablePath: expectedExecutablePath)
    }

    @MainActor
    static func matchesRunningApplication(_ app: NSRunningApplication, executableURL: URL?) -> Bool {
        let pid = app.processIdentifier
        guard !app.isTerminated, pid > 1, pid != getpid() else { return false }
        if app.bundleIdentifier == gameBundleIdentifier {
            return true
        }
        let expectedPath = executableURL?.standardizedFileURL.path
        if let appExecPath = app.executableURL?.path,
           matchesHadesExecutablePath(appExecPath, expectedExecutablePath: expectedPath) {
            return true
        }
        if let executableURL {
            let bundleURL = executableURL
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .standardizedFileURL
            if bundleURL.pathExtension == "app",
               app.bundleURL?.standardizedFileURL == bundleURL {
                return true
            }
        }
        return false
    }

    nonisolated static func scanProcessTableForHadesPIDs(expectedExecutablePath: String?) -> [pid_t] {
        let estimatedCount = Darwin.proc_listallpids(nil, 0)
        guard estimatedCount > 0 else { return [] }

        var pids = [pid_t](repeating: 0, count: Int(estimatedCount) + 128)
        let bufferSize = Int32(pids.count * MemoryLayout<pid_t>.stride)
        let actualCount = Darwin.proc_listallpids(&pids, bufferSize)
        guard actualCount > 0 else { return [] }

        let currentPID = getpid()
        var matches: Set<pid_t> = []
        for pid in pids.prefix(min(Int(actualCount), pids.count)) {
            guard pid > 1,
                  pid != currentPID,
                  isProcessAlive(pid: pid),
                  isLikelyHadesProcess(pid: pid, expectedExecutablePath: expectedExecutablePath) else {
                continue
            }
            matches.insert(pid)
        }
        return matches.sorted()
    }

    static func runningHadesPIDs(
        executableURL: URL?,
        pidFileURL: URL? = nil,
        includeWorkspaceLookup: Bool = true
    ) async -> [pid_t] {
        let expectedPath = executableURL?.standardizedFileURL.path
        var matches: Set<pid_t> = []

        if includeWorkspaceLookup {
            let workspacePIDs: [pid_t] = await MainActor.run {
                var found: Set<pid_t> = []
                for app in NSRunningApplication.runningApplications(withBundleIdentifier: gameBundleIdentifier) {
                    if !app.isTerminated, app.processIdentifier > 1 {
                        found.insert(app.processIdentifier)
                    }
                }
                for app in NSWorkspace.shared.runningApplications where matchesRunningApplication(app, executableURL: executableURL) {
                    found.insert(app.processIdentifier)
                }
                return Array(found)
            }
            for pid in workspacePIDs where isProcessAlive(pid: pid) {
                matches.insert(pid)
            }
        }

        if let pidFileURL,
           let text = try? String(contentsOf: pidFileURL, encoding: .utf8),
           let rawPID = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
           isProcessAlive(pid: rawPID),
           isLikelyHadesProcess(pid: rawPID, expectedExecutablePath: expectedPath) {
            matches.insert(rawPID)
        }

        for pid in scanProcessTableForHadesPIDs(expectedExecutablePath: expectedPath) {
            matches.insert(pid)
        }

        return matches.sorted()
    }

    static func hasRunningHadesProcess(executableURL: URL?) async -> Bool {
        !(await runningHadesPIDs(executableURL: executableURL, pidFileURL: steamPIDURL()).isEmpty)
    }

    func hasActiveSession() -> Bool {
        activeProcess != nil || steamMonitorTask != nil || isTerminating
    }

    @discardableResult
    func terminate(
        executableURL: URL? = nil,
        graceTimeout: Duration = .seconds(2),
        forceTimeout: Duration = .milliseconds(1500),
        pollInterval: Duration = .milliseconds(100),
        pidFileURL: URL? = nil,
        stateFileURL: URL? = nil,
        includeWorkspaceLookup: Bool = true,
        onLog: (@Sendable (LogEntry) -> Void)? = nil
    ) async -> StopGameResult {
        guard !isTerminating else { return .alreadyStopped }
        isTerminating = true
        defer { isTerminating = false }

        let hadActiveSteamMonitor = (steamMonitorTask != nil)
        let directProcess = activeProcess
        let directPID = directProcess?.isRunning == true ? directProcess?.processIdentifier : nil

        sessionID &+= 1
        steamMonitorTask?.cancel()
        steamMonitorTask = nil
        logTailTask?.cancel()
        logTailTask = nil
        pendingSteamExitHandler = nil

        let effectiveExecutableURL = executableURL ?? lastExecutableURL
        let expectedPath = effectiveExecutableURL?.standardizedFileURL.path
        let effectivePIDFileURL = pidFileURL ?? Self.steamPIDURL()
        let effectiveStateFileURL = stateFileURL ?? Self.steamStateURL()
        let fm = FileManager.default
        try? fm.removeItem(at: effectiveStateFileURL)

        var targets = await collectTargetPIDs(
            executableURL: effectiveExecutableURL,
            pidFileURL: effectivePIDFileURL,
            directPID: directPID,
            includeWorkspaceLookup: includeWorkspaceLookup
        )

        if targets.isEmpty, hadActiveSteamMonitor, fm.fileExists(atPath: effectivePIDFileURL.path) {
            // Brief window while steam-launch.sh replaces itself with Hades II via exec.
            try? await Task.sleep(for: .milliseconds(300))
            targets = await collectTargetPIDs(
                executableURL: effectiveExecutableURL,
                pidFileURL: effectivePIDFileURL,
                directPID: directPID,
                includeWorkspaceLookup: includeWorkspaceLookup
            )
        }

        guard !targets.isEmpty else {
            trackedSteamPID = nil
            activeProcess = nil
            try? fm.removeItem(at: effectivePIDFileURL)
            if hadActiveSteamMonitor {
                onLog?(LogEntry(stream: .system, message: "Cancelled pending Steam launch"))
            }
            return .alreadyStopped
        }

        let pidList = targets.sorted().map(String.init).joined(separator: ", ")
        onLog?(LogEntry(stream: .system, message: "Stopping Hades II (PID \(pidList))"))

        if includeWorkspaceLookup {
            await Self.signalRunningApplications(
                executableURL: effectiveExecutableURL,
                targetPIDs: targets,
                force: false
            )
        }
        if let directProcess, directProcess.isRunning {
            directProcess.terminate()
        }
        for pid in targets.sorted() {
            if pid == directPID || Self.isLikelyHadesProcess(pid: pid, expectedExecutablePath: expectedPath) {
                kill(pid, SIGTERM)
            }
        }

        var remaining = await waitForTargetsToExit(
            executableURL: effectiveExecutableURL,
            pidFileURL: effectivePIDFileURL,
            directPID: directPID,
            initialTargets: targets,
            includeWorkspaceLookup: includeWorkspaceLookup,
            timeout: graceTimeout,
            pollInterval: pollInterval
        )

        if remaining.isEmpty {
            trackedSteamPID = nil
            activeProcess = nil
            try? fm.removeItem(at: effectivePIDFileURL)
            onLog?(LogEntry(stream: .system, message: "Hades II stopped"))
            return .stoppedGracefully
        }

        let remainingList = remaining.sorted().map(String.init).joined(separator: ", ")
        onLog?(LogEntry(stream: .system, message: "Hades II did not exit gracefully; forcing quit (PID \(remainingList))"))

        if includeWorkspaceLookup {
            await Self.signalRunningApplications(
                executableURL: effectiveExecutableURL,
                targetPIDs: remaining,
                force: true
            )
        }
        for pid in remaining.sorted() {
            if pid == directPID || Self.isLikelyHadesProcess(pid: pid, expectedExecutablePath: expectedPath) {
                kill(pid, SIGKILL)
            }
        }

        remaining = await waitForTargetsToExit(
            executableURL: effectiveExecutableURL,
            pidFileURL: effectivePIDFileURL,
            directPID: directPID,
            initialTargets: remaining,
            includeWorkspaceLookup: includeWorkspaceLookup,
            timeout: forceTimeout,
            pollInterval: pollInterval
        )

        trackedSteamPID = nil
        try? fm.removeItem(at: effectivePIDFileURL)
        if activeProcess?.isRunning != true {
            activeProcess = nil
        }

        let finalRemaining = await collectTargetPIDs(
            executableURL: effectiveExecutableURL,
            pidFileURL: effectivePIDFileURL,
            directPID: directProcess?.isRunning == true ? directPID : nil,
            includeWorkspaceLookup: includeWorkspaceLookup
        )
        if finalRemaining.isEmpty {
            onLog?(LogEntry(stream: .system, message: "Hades II force-stopped"))
            return .stoppedForcefully
        }

        let failedList = finalRemaining.sorted().map(String.init).joined(separator: ", ")
        onLog?(LogEntry(stream: .stderr, message: "Failed to stop Hades II (PID \(failedList))"))
        return .failed(remainingPIDs: finalRemaining.sorted())
    }

    private func collectTargetPIDs(
        executableURL: URL?,
        pidFileURL: URL,
        directPID: pid_t?,
        includeWorkspaceLookup: Bool
    ) async -> Set<pid_t> {
        let expectedPath = executableURL?.standardizedFileURL.path
        var targets = Set(
            await Self.runningHadesPIDs(
                executableURL: executableURL,
                pidFileURL: pidFileURL,
                includeWorkspaceLookup: includeWorkspaceLookup
            )
        )
        if let pid = trackedSteamPID,
           Self.isProcessAlive(pid: pid),
           Self.isLikelyHadesProcess(pid: pid, expectedExecutablePath: expectedPath) {
            targets.insert(pid)
        }
        if let directPID, Self.isProcessAlive(pid: directPID) {
            targets.insert(directPID)
        }
        return targets
    }

    private func waitForTargetsToExit(
        executableURL: URL?,
        pidFileURL: URL,
        directPID: pid_t?,
        initialTargets: Set<pid_t>,
        includeWorkspaceLookup: Bool,
        timeout: Duration,
        pollInterval: Duration
    ) async -> Set<pid_t> {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        let expectedPath = executableURL?.standardizedFileURL.path

        func liveRemaining() async -> Set<pid_t> {
            var remaining = await collectTargetPIDs(
                executableURL: executableURL,
                pidFileURL: pidFileURL,
                directPID: directPID,
                includeWorkspaceLookup: includeWorkspaceLookup
            )
            for pid in initialTargets where Self.isProcessAlive(pid: pid) {
                if pid == directPID || Self.isLikelyHadesProcess(pid: pid, expectedExecutablePath: expectedPath) {
                    remaining.insert(pid)
                }
            }
            return remaining
        }

        var remaining = await liveRemaining()
        while !remaining.isEmpty && clock.now < deadline {
            try? await Task.sleep(for: pollInterval)
            remaining = await liveRemaining()
        }
        return remaining
    }

    @MainActor
    private static func signalRunningApplications(
        executableURL: URL?,
        targetPIDs: Set<pid_t>,
        force: Bool
    ) {
        var seenPIDs: Set<pid_t> = []
        let candidates = NSRunningApplication.runningApplications(withBundleIdentifier: gameBundleIdentifier)
            + NSWorkspace.shared.runningApplications.filter {
                targetPIDs.contains($0.processIdentifier) || matchesRunningApplication($0, executableURL: executableURL)
            }
        for app in candidates {
            let pid = app.processIdentifier
            guard !app.isTerminated, pid > 1, pid != getpid(), seenPIDs.insert(pid).inserted else { continue }
            if force {
                _ = app.forceTerminate()
            } else {
                _ = app.terminate()
            }
        }
    }

    private func launchViaSteam(
        executableURL: URL,
        profileDirectory: URL,
        modded: Bool,
        dylibOverride: URL?,
        sessionID: UInt64,
        onLog: @escaping @Sendable (LogEntry) -> Void,
        onExit: @escaping @Sendable (Int32) -> Void
    ) throws {
        try Self.ensureSteamWrapperScript()
        let loaderLogURL = Self.defaultLoaderLogURL
        let pidFileURL = Self.steamPIDURL()
        let fm = FileManager.default
        try fm.createDirectory(at: loaderLogURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: pidFileURL)

        let dylibURL: URL?
        if modded {
            guard let resolved = Self.resolveDylibURL(override: dylibOverride) else {
                throw GameLauncherError.loaderDylibMissing
            }
            try? fm.removeItem(at: loaderLogURL)
            dylibURL = resolved
        } else {
            dylibURL = nil
        }

        try Self.writeSteamLaunchState(
            modded: modded,
            dylibURL: dylibURL,
            profileDirectory: profileDirectory,
            loaderLogURL: loaderLogURL
        )

        let steamURL = "steam://run/\(Self.steamAppID)"
        let opener = Process()
        opener.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        opener.arguments = [steamURL]
        try opener.run()

        if modded {
            onLog(LogEntry(stream: .system, message: "Launching modded Hades II via Steam with profile \(profileDirectory.lastPathComponent)"))
            startTailingLoaderLog(at: loaderLogURL, onLog: onLog)
        } else {
            onLog(LogEntry(stream: .system, message: "Launching vanilla Hades II via Steam"))
        }

        pendingSteamExitHandler = onExit
        steamMonitorTask = Task { [weak self] in
            await self?.monitorSteamProcess(
                executableURL: executableURL,
                pidFileURL: pidFileURL,
                modded: modded,
                sessionID: sessionID,
                onLog: onLog
            )
        }
    }

    private func monitorSteamProcess(
        executableURL: URL,
        pidFileURL: URL,
        modded: Bool,
        sessionID: UInt64,
        onLog: @escaping @Sendable (LogEntry) -> Void
    ) async {
        let targetExecPath = executableURL.standardizedFileURL.path
        var resolvedPID: pid_t?
        var fallbackAppTicks = 0

        // Phase 1: Wait up to 60 seconds for Steam to start Hades II.
        for _ in 0 ..< 240 {
            if Task.isCancelled || self.sessionID != sessionID { return }

            if let text = try? String(contentsOf: pidFileURL, encoding: .utf8),
               let rawPID = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
               Self.isProcessAlive(pid: rawPID),
               Self.isLikelyHadesProcess(pid: rawPID, expectedExecutablePath: targetExecPath) {
                resolvedPID = rawPID
                break
            }

            let runningPID = await Self.runningHadesPIDs(executableURL: executableURL, pidFileURL: nil).first
            if let runningPID, runningPID > 0 {
                fallbackAppTicks += 1
                // Give the wrapper script up to 1.5s to flush and exec into Hades II before falling back.
                if fallbackAppTicks >= 6 {
                    resolvedPID = runningPID
                    if modded {
                        onLog(LogEntry(stream: .system, message: "Hades II started without Tartarus Steam wrapper — check Steam Launch Options in Settings"))
                    }
                    break
                }
            } else {
                fallbackAppTicks = 0
            }

            try? await Task.sleep(for: .milliseconds(250))
        }

        if Task.isCancelled || self.sessionID != sessionID { return }

        guard var activePID = resolvedPID else {
            onLog(LogEntry(stream: .system, message: "Timed out waiting for Steam to launch Hades II"))
            finishSteamSession(sessionID: sessionID, exitCode: -1)
            return
        }

        trackedSteamPID = activePID

        // Phase 2: Poll while the tracked process or any replacement Hades II process stays alive.
        while !Task.isCancelled && self.sessionID == sessionID {
            if Self.isProcessAlive(pid: activePID),
               Self.isLikelyHadesProcess(pid: activePID, expectedExecutablePath: targetExecPath) {
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }

            let replacements = await Self.runningHadesPIDs(executableURL: executableURL, pidFileURL: pidFileURL)
            if let nextPID = replacements.first {
                activePID = nextPID
                trackedSteamPID = nextPID
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }

            // Grace check in case Steamworks is restarting Hades II into a new process.
            try? await Task.sleep(for: .milliseconds(500))
            if Task.isCancelled || self.sessionID != sessionID { return }
            let postGrace = await Self.runningHadesPIDs(executableURL: executableURL, pidFileURL: pidFileURL)
            if let nextPID = postGrace.first {
                activePID = nextPID
                trackedSteamPID = nextPID
                continue
            }
            break
        }

        if Task.isCancelled || self.sessionID != sessionID { return }

        try? FileManager.default.removeItem(at: pidFileURL)
        onLog(LogEntry(stream: .system, message: "Hades II exited"))
        finishSteamSession(sessionID: sessionID, exitCode: 0)
    }

    private func finishSteamSession(sessionID: UInt64, exitCode: Int32) {
        guard self.sessionID == sessionID else { return }
        logTailTask?.cancel()
        logTailTask = nil
        steamMonitorTask = nil
        trackedSteamPID = nil
        let exitHandler = pendingSteamExitHandler
        pendingSteamExitHandler = nil
        exitHandler?(exitCode)
    }

    nonisolated static func shouldIgnorePipeLine(
        _ line: String,
        stream: LogEntry.Stream,
        tailingLoaderLog: Bool
    ) -> Bool {
        tailingLoaderLog && stream == .stderr && line.hasPrefix("[Hell2Modding]")
    }

    private func attachPipeHandler(
        _ handle: FileHandle,
        stream: LogEntry.Stream,
        tailingLoaderLog: Bool = false,
        onLog: @escaping @Sendable (LogEntry) -> Void
    ) {
        handle.readabilityHandler = { fileHandle in
            let data = fileHandle.availableData
            if data.isEmpty {
                fileHandle.readabilityHandler = nil
                return
            }
            let text = String(decoding: data, as: UTF8.self)
            for line in text.split(whereSeparator: \.isNewline) where !line.isEmpty {
                let message = String(line)
                if Self.shouldIgnorePipeLine(message, stream: stream, tailingLoaderLog: tailingLoaderLog) {
                    continue
                }
                onLog(LogEntry(stream: stream, message: message))
            }
        }
    }

    private func startTailingLoaderLog(at logURL: URL, onLog: @escaping @Sendable (LogEntry) -> Void) {
        logTailTask?.cancel()
        logTailTask = Task {
            var offset: UInt64 = 0
            while !Task.isCancelled {
                offset = Self.readNewLogLines(at: logURL, from: offset, onLog: onLog)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func handleTermination(
        sessionID: UInt64,
        status: Int32,
        loaderLogURL: URL?,
        onLog: @escaping @Sendable (LogEntry) -> Void,
        onExit: @escaping @Sendable (Int32) -> Void
    ) {
        guard self.sessionID == sessionID else { return }
        logTailTask?.cancel()
        logTailTask = nil
        if let loaderLogURL {
            _ = Self.readNewLogLines(at: loaderLogURL, from: 0, onLog: { _ in })
        }
        activeProcess = nil
        onLog(LogEntry(stream: .system, message: "Hades II exited with status \(status)"))
        onExit(status)
    }

    private nonisolated static func readNewLogLines(
        at url: URL,
        from offset: UInt64,
        onLog: @escaping @Sendable (LogEntry) -> Void
    ) -> UInt64 {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return offset
        }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: offset)
            let data = try handle.readToEnd() ?? Data()
            guard !data.isEmpty else { return offset }
            let text = String(decoding: data, as: UTF8.self)
            for line in text.split(whereSeparator: \.isNewline) where !line.isEmpty {
                onLog(LogEntry(stream: .loader, message: String(line)))
            }
            return offset + UInt64(data.count)
        } catch {
            return offset
        }
    }
}
