import AppKit
import Darwin
import Foundation
import Observation

enum SidebarDestination: String, CaseIterable, Identifiable, Hashable {
    case home
    case installed
    case browse
    case console
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return "Home"
        case .installed: return "Installed mods"
        case .browse: return "Thunderstore"
        case .console: return "Console"
        case .settings: return "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .home: return "house"
        case .installed: return "shippingbox"
        case .browse: return "arrow.down.circle"
        case .console: return "terminal"
        case .settings: return "gearshape"
        }
    }
}

enum LibraryInstallAction: Equatable, Sendable {
    case enableInstalled(modID: String, name: String)
    case cloneStored(StoredMod)
    case downloadThunderstore(ResolvedInstallItem)

    var displayName: String {
        switch self {
        case let .enableInstalled(_, name):
            return name
        case let .cloneStored(stored):
            return stored.name
        case let .downloadThunderstore(item):
            return item.package.name
        }
    }
}

struct LibraryInstallPlan: Equatable, Sendable {
    let actions: [LibraryInstallAction]
    let unresolvedDependencies: [String]

    var dependencyActions: [LibraryInstallAction] {
        Array(actions.dropLast())
    }
}

@MainActor
@Observable
final class AppStore {
    var destination: SidebarDestination = .home
    var profiles: [ModProfile] = []
    var activeProfileID: UUID? {
        didSet {
            if let activeProfileID {
                userDefaults.set(activeProfileID.uuidString, forKey: Self.activeProfileIDKey)
            } else {
                userDefaults.removeObject(forKey: Self.activeProfileIDKey)
            }
        }
    }
    private(set) var profileDirectories: [UUID: URL] = [:]
    var storedMods: [StoredMod] = []
    private(set) var storeDirectory: URL?

    var gameInstallation: GameInstallation?
    var patchStatus: BinaryPatcher.PatchStatus?
    var loaderDylibURL: URL?

    var catalog: [ThunderstorePackage] = []
    private(set) var activeCatalog: [ThunderstorePackage] = []
    private var catalogByLowercasedFullName: [String: ThunderstorePackage] = [:]
    var isLoadingCatalog = false
    var isCheckingForUpdates = false
    var isUpdatingMods = false
    var updatingModIDs: Set<String> = []
    var lastUpdateCheckDate: Date?
    var availableAppUpdate: AppUpdateRelease?
    var showingAppUpdateSheet = false
    var isCheckingForAppUpdate = false
    var appUpdateInstallPhase: AppUpdateInstallPhase = .idle
    var appUpdateError: String?
    private var appUpdateInstallTask: Task<Void, Never>?
    var installingPackageID: String?
    var isRepairingDependencies = false
    var isAddingFromLibrary = false
    var addingLibraryModIDs: Set<String> = []
    var setupBannerDismissed = false
    var showingInitialSetupPrompt = false
    var isRunningInitialSetup = false
    var isConfiguringSteam = false
    var isPatchingBinary = false
    var selectedPackageID: String?
    var selectedPackageReadme: String?
    private(set) var selectedPackageCompatibility: ModCompatibility?

    var isGameRunning = false
    var isStoppingGame = false
    var logs: [LogEntry] = []
    private(set) var errorLogCount = 0
    var errorMessage: String?
    private(set) var isSteamLaunchOptionConfigured = false
    var packageCompatibility: [String: ModCompatibility] = [:]
    private var readmeCache: [String: String] = [:]
    private var compatibilitySweepTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var workspaceObservers: [NSObjectProtocol] = []

    var launchMode: LaunchMode {
        didSet {
            userDefaults.set(launchMode.rawValue, forKey: Self.launchModeKey)
        }
    }

    var modUpdateMode: ModUpdateMode {
        didSet {
            userDefaults.set(modUpdateMode.rawValue, forKey: Self.modUpdateModeKey)
        }
    }

    var customGamePath: URL? {
        didSet {
            userDefaults.set(customGamePath?.path, forKey: Self.customGamePathKey)
        }
    }

    var hasCompletedInitialSetup: Bool {
        didSet {
            userDefaults.set(hasCompletedInitialSetup, forKey: Self.hasCompletedInitialSetupKey)
        }
    }

    private static let activeProfileIDKey = "TartarusManager.activeProfileID"
    private static let launchModeKey = "TartarusManager.launchMode"
    private static let modUpdateModeKey = "TartarusManager.modUpdateMode"
    private static let customGamePathKey = "TartarusManager.customGamePath"
    private static let legacyCustomGamePathKey = "OlympusManager.customGamePath"
    private static let hasCompletedInitialSetupKey = "TartarusManager.hasCompletedInitialSetup"

    private let userDefaults: UserDefaults
    private let detector = GameDetector()
    private let thunderstore = ThunderstoreAPI()
    private let profileManager: ProfileManager
    private let patcher = BinaryPatcher()
    private let launcher = GameLauncher()
    private let appUpdater: AppUpdater

    init(
        userDefaults: UserDefaults = .standard,
        profileManager: ProfileManager = ProfileManager(),
        appUpdater: AppUpdater = AppUpdater()
    ) {
        self.userDefaults = userDefaults
        self.profileManager = profileManager
        self.appUpdater = appUpdater
        SystemCommand.migrateLegacyAppSupportIfNeeded()
        if let rawProfileID = userDefaults.string(forKey: Self.activeProfileIDKey),
           let storedProfileID = UUID(uuidString: rawProfileID) {
            activeProfileID = storedProfileID
        }
        if let rawMode = userDefaults.string(forKey: Self.launchModeKey),
           let storedMode = LaunchMode(rawValue: rawMode) {
            launchMode = storedMode
        } else {
            launchMode = .direct
        }
        if let rawUpdateMode = userDefaults.string(forKey: Self.modUpdateModeKey),
           let storedUpdateMode = ModUpdateMode(rawValue: rawUpdateMode) {
            modUpdateMode = storedUpdateMode
        } else {
            modUpdateMode = .manual
        }
        if let savedPath = userDefaults.string(forKey: Self.customGamePathKey) {
            customGamePath = URL(fileURLWithPath: savedPath)
        } else if let legacyPath = userDefaults.string(forKey: Self.legacyCustomGamePathKey) {
            userDefaults.set(legacyPath, forKey: Self.customGamePathKey)
            customGamePath = URL(fileURLWithPath: legacyPath)
        }
        hasCompletedInitialSetup = userDefaults.bool(forKey: Self.hasCompletedInitialSetupKey)
        loaderDylibURL = GameLauncher.resolveDylibURL()
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
    }

    var activeProfile: ModProfile? {
        profiles.first { $0.id == activeProfileID } ?? profiles.first
    }

    var activeProfileDirectory: URL? {
        activeProfile.flatMap { profileDirectories[$0.id] }
    }

    var isBusyModifyingMods: Bool {
        installingPackageID != nil || isRepairingDependencies || isUpdatingMods || isAddingFromLibrary
    }

    var isInstallingAppUpdate: Bool {
        appUpdateInstallPhase.isActive
    }

    var canCancelAppUpdate: Bool {
        appUpdateInstallPhase.canCancel
    }

    var appUpdateTargetStatus: AppUpdateInstallTargetStatus {
        AppUpdater.installTargetStatus(for: Bundle.main.bundleURL)
    }

    var needsFirstLaunchSetup: Bool {
        gameInstallation == nil
            || patchStatus?.isInjectionReady == false
            || (launchMode == .steam && !isSteamLaunchOptionConfigured)
    }

    nonisolated static func shouldPresentInitialSetup(
        hasCompletedInitialSetup: Bool,
        gameFound: Bool,
        isInjectionReady: Bool,
        isSteamLaunchOptionConfigured: Bool
    ) -> Bool {
        guard !hasCompletedInitialSetup else { return false }
        return !gameFound || !isInjectionReady || !isSteamLaunchOptionConfigured
    }

    var availableUpdates: [ModUpdate] {
        Self.availableUpdates(for: activeProfile, catalogByID: catalogByLowercasedFullName)
    }

    func availableUpdate(for mod: InstalledMod) -> ModUpdate? {
        availableUpdates.first { $0.id.caseInsensitiveCompare(mod.id) == .orderedSame }
    }

    static func availableUpdates(for profile: ModProfile?, catalog: [ThunderstorePackage]) -> [ModUpdate] {
        var lookup: [String: ThunderstorePackage] = [:]
        lookup.reserveCapacity(catalog.count)
        for pkg in catalog {
            lookup[pkg.fullName.lowercased()] = pkg
        }
        return availableUpdates(for: profile, catalogByID: lookup)
    }

    private static func availableUpdates(
        for profile: ModProfile?,
        catalogByID: [String: ThunderstorePackage]
    ) -> [ModUpdate] {
        guard let profile, !catalogByID.isEmpty else { return [] }
        var updates: [ModUpdate] = []
        for mod in profile.mods where mod.source == .thunderstore {
            guard let pkg = catalogByID[mod.id.lowercased()],
                  !pkg.isDeprecated,
                  let latest = pkg.latestVersion,
                  ModUpdate.isNewerVersion(latest.versionNumber, than: mod.version) else {
                continue
            }
            updates.append(ModUpdate(mod: mod, package: pkg, targetVersion: latest))
        }
        return updates.sorted {
            $0.mod.name.localizedCaseInsensitiveCompare($1.mod.name) == .orderedAscending
        }
    }

    func setModUpdateMode(_ mode: ModUpdateMode) {
        modUpdateMode = mode
        if mode == .automatic && !availableUpdates.isEmpty && !isGameRunning && !isBusyModifyingMods {
            Task { await updateAllMods(triggeredAutomatically: true) }
        }
    }

    func selectProfile(_ id: UUID) {
        activeProfileID = id
        if modUpdateMode == .automatic && !availableUpdates.isEmpty && !isGameRunning && !isBusyModifyingMods {
            Task { await updateAllMods(triggeredAutomatically: true) }
        }
    }

    var selectedPackage: ThunderstorePackage? {
        activeCatalog.first { $0.id == selectedPackageID } ?? activeCatalog.first
    }

    private func refreshProfileDirectories() async {
        profileDirectories = (try? await profileManager.profileDirectories()) ?? [:]
    }

    func refreshStoredMods() async {
        storedMods = (try? await profileManager.listStoredMods()) ?? []
        storeDirectory = try? await profileManager.storeDirectory()
    }

    func profilesUsing(_ storedMod: StoredMod) -> [ModProfile] {
        profiles.filter { profile in
            profile.mods.contains {
                $0.id.caseInsensitiveCompare(storedMod.modID) == .orderedSame
                    && $0.version.caseInsensitiveCompare(storedMod.version) == .orderedSame
            }
        }
    }

    var steamLaunchOption: String {
        GameLauncher.steamLaunchOption()
    }

    func refreshSteamLaunchStatus() {
        _ = try? GameLauncher.ensureSteamWrapperScript()
        isSteamLaunchOptionConfigured = GameLauncher.isSteamLaunchOptionConfigured()
    }

    func bootstrap() async {
        startGameProcessObservation()
        refreshSteamLaunchStatus()
        await reloadProfiles()
        Task {
            await appUpdater.cleanupStaleStagingDirectories()
            await checkForAppUpdate(automatic: true)
        }
        await refreshGameDetection()
        if Self.shouldPresentInitialSetup(
            hasCompletedInitialSetup: hasCompletedInitialSetup,
            gameFound: gameInstallation != nil,
            isInjectionReady: patchStatus?.isInjectionReady ?? false,
            isSteamLaunchOptionConfigured: isSteamLaunchOptionConfigured
        ) {
            showingInitialSetupPrompt = true
        } else if !hasCompletedInitialSetup {
            hasCompletedInitialSetup = true
        }
        if catalog.isEmpty {
            await loadCatalog(forceRefresh: false)
        }
    }

    func reloadProfiles() async {
        do {
            let loaded = try await profileManager.loadProfiles()
            profiles = loaded
            if activeProfileID == nil || !loaded.contains(where: { $0.id == activeProfileID }) {
                activeProfileID = loaded.first?.id
            }
            await refreshProfileDirectories()
            await refreshStoredMods()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func createProfile(name: String) async {
        do {
            let created = try await profileManager.createProfile(name: name)
            profiles.append(created)
            activeProfileID = created.id
            await refreshProfileDirectories()
            await refreshStoredMods()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func renameActiveProfile(to newName: String) async {
        guard let profile = activeProfile else { return }
        if isGameRunning {
            errorMessage = "Stop the game before renaming the active profile"
            return
        }
        do {
            let updated = try await profileManager.renameProfile(id: profile.id, to: newName)
            if let idx = profiles.firstIndex(where: { $0.id == updated.id }) {
                profiles[idx] = updated
            }
            await refreshProfileDirectories()
            await refreshStoredMods()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func deleteProfile(_ profile: ModProfile) async {
        if isGameRunning && profile.id == activeProfile?.id {
            errorMessage = "Stop the game before deleting the active profile"
            return
        }
        do {
            try await profileManager.deleteProfile(id: profile.id)
            await reloadProfiles()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func refreshGameDetection() async {
        refreshSteamLaunchStatus()
        loaderDylibURL = GameLauncher.resolveDylibURL()
        let found = await detector.detectGame(customPath: customGamePath)
        gameInstallation = found
        if let exe = found?.executableURL {
            patchStatus = await patcher.inspect(executableURL: exe)
        } else {
            patchStatus = nil
        }
        await refreshRunningGameState()
    }

    private func startGameProcessObservation() {
        guard workspaceObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter

        let launchObserver = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if GameLauncher.matchesRunningApplication(app, executableURL: self.gameInstallation?.executableURL) {
                    self.isGameRunning = true
                }
            }
        }

        let terminateObserver = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if GameLauncher.matchesRunningApplication(app, executableURL: self.gameInstallation?.executableURL) {
                    await self.refreshRunningGameState()
                }
            }
        }

        workspaceObservers = [launchObserver, terminateObserver]
    }

    func refreshRunningGameState() async {
        let activeSession = await launcher.hasActiveSession()
        let hasRunningProcess = await GameLauncher.hasRunningHadesProcess(executableURL: gameInstallation?.executableURL)
        isGameRunning = activeSession || hasRunningProcess
    }

    func setCustomGamePath(_ url: URL) async {
        customGamePath = url
        await refreshGameDetection()
    }

    func loadCatalog(forceRefresh: Bool, runAutoUpdates: Bool = true) async {
        guard !isLoadingCatalog else { return }
        isLoadingCatalog = true

        if forceRefresh {
            readmeCache.removeAll()
        }

        var didLoadCatalog = false
        do {
            let packages = try await thunderstore.fetchPackages(forceRefresh: forceRefresh)
            let sorted = packages.sorted { $0.totalDownloads > $1.totalDownloads }
            catalog = sorted
            var lookup: [String: ThunderstorePackage] = [:]
            lookup.reserveCapacity(sorted.count)
            for pkg in sorted {
                lookup[pkg.fullName.lowercased()] = pkg
            }
            catalogByLowercasedFullName = lookup
            activeCatalog = sorted.filter { !$0.isDeprecated }
            let cachedCompat = await thunderstore.loadCachedCompatibility()
            var hydrated: [String: ModCompatibility] = [:]
            for pkg in catalog {
                if let known = ModCompatibilityInspector.immediateClassification(for: pkg.fullName) {
                    hydrated[pkg.id] = known
                } else if let latest = pkg.latestVersion {
                    let key = ThunderstoreAPI.compatibilityKey(
                        fullName: pkg.fullName,
                        version: latest.versionNumber
                    )
                    if let hit = cachedCompat[key] {
                        hydrated[pkg.id] = hit
                    }
                }
            }
            packageCompatibility = hydrated

            if selectedPackageID == nil {
                selectedPackageID = activeCatalog.first?.id
            }
            selectedPackageCompatibility = selectedPackage.flatMap { compatibility(for: $0) }
            if let selected = selectedPackage {
                await loadReadme(for: selected)
            }
            lastUpdateCheckDate = Date()
            didLoadCatalog = true
        } catch {
            errorMessage = error.localizedDescription
        }

        isLoadingCatalog = false

        if didLoadCatalog && runAutoUpdates && modUpdateMode == .automatic && !availableUpdates.isEmpty {
            await updateAllMods(triggeredAutomatically: true)
        }
    }

    func compatibility(for package: ThunderstorePackage) -> ModCompatibility? {
        packageCompatibility[package.id] ?? ModCompatibilityInspector.immediateClassification(for: package.fullName)
    }

    func checkCompatibility(for package: ThunderstorePackage) async {
        if let existing = packageCompatibility[package.id] {
            if selectedPackage?.id == package.id {
                selectedPackageCompatibility = existing
            }
            return
        }
        let result = await thunderstore.inspectCompatibility(for: package)
        packageCompatibility[package.id] = result
        if selectedPackage?.id == package.id {
            selectedPackageCompatibility = result
        }
    }

    func startCompatibilitySweepIfNeeded() {
        guard compatibilitySweepTask == nil else { return }
        let pending = activeCatalog.filter { packageCompatibility[$0.id] == nil }
        guard !pending.isEmpty else { return }

        let api = thunderstore
        compatibilitySweepTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else {
                self?.compatibilitySweepTask = nil
                return
            }

            var pendingBatch: [String: ModCompatibility] = [:]
            var lastFlush = ContinuousClock.now

            await withTaskGroup(of: (String, ModCompatibility).self) { group in
                var iterator = pending.makeIterator()
                for _ in 0..<3 {
                    guard let next = iterator.next() else { break }
                    group.addTask {
                        let compat = await api.inspectCompatibility(for: next, persistImmediately: false)
                        return (next.id, compat)
                    }
                }

                for await (id, compat) in group {
                    if Task.isCancelled {
                        group.cancelAll()
                        break
                    }
                    pendingBatch[id] = compat
                    let now = ContinuousClock.now
                    if pendingBatch.count >= 12 || (now - lastFlush >= .milliseconds(800) && !pendingBatch.isEmpty) {
                        self?.applyCompatibilityBatch(pendingBatch)
                        pendingBatch.removeAll(keepingCapacity: true)
                        lastFlush = now
                        await api.flushCompatibilityCache()
                    }
                    if let next = iterator.next() {
                        group.addTask {
                            let nextCompat = await api.inspectCompatibility(for: next, persistImmediately: false)
                            return (next.id, nextCompat)
                        }
                    }
                }
            }

            if !pendingBatch.isEmpty {
                self?.applyCompatibilityBatch(pendingBatch)
            }
            await api.flushCompatibilityCache()
            self?.compatibilitySweepTask = nil
        }
    }

    private func applyCompatibilityBatch(_ batch: [String: ModCompatibility]) {
        guard !batch.isEmpty else { return }
        for (id, compat) in batch {
            packageCompatibility[id] = compat
        }
        if let selectedID = selectedPackage?.id, let updated = batch[selectedID] {
            selectedPackageCompatibility = updated
        }
    }

    func stopCompatibilitySweep() {
        compatibilitySweepTask?.cancel()
        compatibilitySweepTask = nil
    }

    func catalogPackage(for modID: String) -> ThunderstorePackage? {
        catalogByLowercasedFullName[modID.lowercased()]
            ?? catalog.first { $0.fullName.caseInsensitiveCompare(modID) == .orderedSame }
    }

    func cachedReadme(for package: ThunderstorePackage) -> String? {
        guard let latest = package.latestVersion else { return nil }
        return readmeCache[readmeCacheKey(package: package, version: latest.versionNumber)]
    }

    func fetchReadme(for package: ThunderstorePackage) async -> String? {
        guard let latest = package.latestVersion else { return nil }
        let key = readmeCacheKey(package: package, version: latest.versionNumber)
        if let cached = readmeCache[key] {
            return cached
        }
        let fetched = await thunderstore.fetchReadme(
            owner: package.owner,
            name: package.name,
            version: latest.versionNumber
        )
        if let fetched {
            readmeCache[key] = fetched
        }
        return fetched
    }

    func loadReadme(for package: ThunderstorePackage) async {
        selectedPackageCompatibility = compatibility(for: package)
        if packageCompatibility[package.id] == nil {
            Task { await checkCompatibility(for: package) }
        }
        guard package.latestVersion != nil else {
            selectedPackageReadme = nil
            return
        }
        if let cached = cachedReadme(for: package) {
            selectedPackageReadme = cached
            return
        }
        selectedPackageReadme = nil
        let readme = await fetchReadme(for: package)
        if selectedPackageID == package.id {
            selectedPackageReadme = readme
        }
    }

    func openPackageInThunderstore(_ package: ThunderstorePackage) {
        selectedPackageID = package.id
        selectedPackageCompatibility = compatibility(for: package)
        destination = .browse
        if let cached = cachedReadme(for: package) {
            selectedPackageReadme = cached
        } else {
            selectedPackageReadme = nil
            Task { await loadReadme(for: package) }
        }
    }

    private func readmeCacheKey(package: ThunderstorePackage, version: String) -> String {
        "\(package.owner)/\(package.name)/\(version)".lowercased()
    }

    func installPackageWithDependencies(_ package: ThunderstorePackage) async {
        guard let profile = activeProfile, !isBusyModifyingMods else { return }
        installingPackageID = package.id
        defer { installingPackageID = nil }

        let plan = ThunderstoreAPI.resolveDependencies(for: package, catalog: catalog)
        do {
            var updatedProfile = profile
            for item in plan {
                updatedProfile = try await installResolvedItem(item, into: profile.id)
            }
            replaceProfile(updatedProfile)
            let touchedIDs = Set(plan.map { $0.package.fullName.lowercased() })
            logWindowsBinaryWarnings(for: updatedProfile.mods.filter { touchedIDs.contains($0.id.lowercased()) })
            await refreshStoredMods()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func checkForUpdates() async {
        guard !isCheckingForUpdates && !isUpdatingMods else { return }
        isCheckingForUpdates = true
        defer { isCheckingForUpdates = false }

        await loadCatalog(forceRefresh: true, runAutoUpdates: false)
        lastUpdateCheckDate = Date()

        let updates = availableUpdates
        if updates.isEmpty {
            appendLog(LogEntry(stream: .system, message: "All installed mods are up to date"))
        } else {
            let summary = updates.count == 1 ? "Found 1 mod update" : "Found \(updates.count) mod updates"
            appendLog(LogEntry(stream: .system, message: summary))
            if modUpdateMode == .automatic {
                await updateAllMods(triggeredAutomatically: true)
            }
        }
    }

    func updateMod(_ update: ModUpdate) async {
        guard !isBusyModifyingMods, let profile = activeProfile else { return }
        if isGameRunning {
            errorMessage = "Stop the game before updating mods"
            return
        }

        isUpdatingMods = true
        updatingModIDs = [update.id]
        defer {
            isUpdatingMods = false
            updatingModIDs.removeAll()
        }

        await applyUpdates([update], in: profile, triggeredAutomatically: false)
    }

    func updateAllMods(triggeredAutomatically: Bool = false) async {
        guard !isBusyModifyingMods, let profile = activeProfile else { return }
        let updates = availableUpdates
        guard !updates.isEmpty else { return }
        if isGameRunning {
            if triggeredAutomatically {
                appendLog(LogEntry(stream: .system, message: "Skipping automatic mod updates while Hades II is running"))
            } else {
                errorMessage = "Stop the game before updating mods"
            }
            return
        }

        isUpdatingMods = true
        updatingModIDs = Set(updates.map(\.id))
        defer {
            isUpdatingMods = false
            updatingModIDs.removeAll()
        }

        await applyUpdates(updates, in: profile, triggeredAutomatically: triggeredAutomatically)
    }

    private func applyUpdates(
        _ updates: [ModUpdate],
        in profile: ModProfile,
        triggeredAutomatically: Bool
    ) async {
        var existingByKey: [String: InstalledMod] = [:]
        for mod in profile.mods {
            existingByKey[mod.id.lowercased()] = mod
        }

        var seen: Set<String> = []
        var itemsToInstall: [(item: ResolvedInstallItem, isEnabled: Bool, previousVersion: String?)] = []

        for update in updates {
            let targetKey = update.package.fullName.lowercased()
            let targetEnabled = existingByKey[targetKey]?.isEnabled ?? update.mod.isEnabled
            let plan = ThunderstoreAPI.resolveDependencies(
                for: update.package,
                version: update.targetVersion,
                catalog: catalog
            )

            for item in plan {
                let key = item.package.fullName.lowercased()
                guard !seen.contains(key) else { continue }
                if key == targetKey {
                    seen.insert(key)
                    itemsToInstall.append((item, targetEnabled, existingByKey[key]?.version ?? update.currentVersion))
                } else if let existingDep = existingByKey[key] {
                    if ModUpdate.isNewerVersion(item.version.versionNumber, than: existingDep.version) {
                        seen.insert(key)
                        itemsToInstall.append((item, existingDep.isEnabled, existingDep.version))
                    }
                } else if targetEnabled {
                    seen.insert(key)
                    itemsToInstall.append((item, true, nil))
                }
            }
        }

        var updatedProfile = profile
        var updatedCount = 0
        var failures: [String] = []

        for entry in itemsToInstall {
            let packageName = entry.item.package.fullName
            do {
                if let previous = entry.previousVersion {
                    appendLog(LogEntry(stream: .system, message: "Updating \(packageName) \(previous) -> \(entry.item.version.versionNumber)"))
                } else {
                    appendLog(LogEntry(stream: .system, message: "Installing new dependency \(packageName) \(entry.item.version.versionNumber)"))
                }
                updatedProfile = try await installResolvedItem(entry.item, into: profile.id, isEnabled: entry.isEnabled)
                replaceProfile(updatedProfile)
                updatedCount += 1
            } catch {
                let detail = "\(entry.item.package.name): \(error.localizedDescription)"
                failures.append(detail)
                appendLog(LogEntry(stream: .stderr, message: "Update failed for \(detail)"))
            }
            updatingModIDs = updatingModIDs.filter { $0.caseInsensitiveCompare(packageName) != .orderedSame }
        }

        if updatedCount > 0 {
            await refreshStoredMods()
            appendLog(LogEntry(stream: .system, message: updatedCount == 1 ? "Updated 1 mod" : "Updated \(updatedCount) mods"))
        }
        if !failures.isEmpty && !triggeredAutomatically {
            errorMessage = "Failed to update: \(failures.joined(separator: "; "))"
        }
    }

    func repairMissingDependencies() async {
        guard let profile = activeProfile,
              !isRepairingDependencies,
              !isBusyModifyingMods else {
            return
        }
        let issues = profile.missingDependencies()
        guard !issues.isEmpty else { return }

        isRepairingDependencies = true
        defer { isRepairingDependencies = false }

        var updatedProfile = profile
        do {
            var remainingIterations = updatedProfile.mods.count
            while remainingIterations > 0 {
                let disabledIssues = updatedProfile.missingDependencies().filter(\.isInstalledButDisabled)
                if disabledIssues.isEmpty { break }
                remainingIterations -= 1
                for issue in disabledIssues {
                    updatedProfile = try await profileManager.setModEnabled(issue.dependencyID, enabled: true, in: profile.id)
                }
            }

            let uninstalled = updatedProfile.missingDependencies().filter { !$0.isInstalledButDisabled }
            var unresolved: [String] = []

            if !uninstalled.isEmpty {
                if catalog.isEmpty {
                    await loadCatalog(forceRefresh: false, runAutoUpdates: false)
                }
                var lookup: [String: ThunderstorePackage] = [:]
                for pkg in catalog {
                    lookup[pkg.fullName.lowercased()] = pkg
                }
                var installedIDs = Set(updatedProfile.mods.filter(\.isEnabled).map { $0.id.lowercased() })

                for issue in uninstalled {
                    guard let pkg = lookup[issue.dependencyID.lowercased()] else {
                        unresolved.append(issue.dependencyID)
                        continue
                    }
                    let plan = ThunderstoreAPI.resolveDependencies(for: pkg, catalog: catalog)
                    for item in plan {
                        let key = item.package.fullName.lowercased()
                        guard !installedIDs.contains(key) else { continue }
                        updatedProfile = try await installResolvedItem(item, into: profile.id)
                        installedIDs.insert(key)
                    }
                }
            }

            replaceProfile(updatedProfile)
            await refreshStoredMods()
            if !unresolved.isEmpty {
                errorMessage = "Could not find dependencies on Thunderstore: \(unresolved.joined(separator: ", "))"
            }
        } catch {
            replaceProfile(updatedProfile)
            errorMessage = error.localizedDescription
        }
    }

    private func installResolvedItem(_ item: ResolvedInstallItem, into profileID: UUID, isEnabled: Bool = true) async throws -> ModProfile {
        if await profileManager.hasStoredMod(id: item.package.fullName, version: item.version.versionNumber) {
            appendLog(LogEntry(stream: .system, message: "Installing \(item.package.fullName) \(item.version.versionNumber) from shared library"))
            return try await profileManager.installStoredMod(
                id: item.package.fullName,
                version: item.version.versionNumber,
                into: profileID,
                isEnabled: isEnabled
            )
        }
        appendLog(LogEntry(stream: .system, message: "Downloading \(item.package.fullName) \(item.version.versionNumber)"))
        let zipURL = try await thunderstore.downloadPackage(item)
        let metadata = InstalledMod(
            id: item.package.fullName,
            name: item.package.name,
            owner: item.package.owner,
            version: item.version.versionNumber,
            description: item.version.description,
            isEnabled: isEnabled,
            dependencies: item.version.dependencies,
            installedAt: Date(),
            source: .thunderstore
        )
        let updated = try await profileManager.installZip(zipURL, into: profileID, metadata: metadata)
        try? FileManager.default.removeItem(at: zipURL)
        return updated
    }

    nonisolated static func planLibraryInstall(
        for root: StoredMod,
        into profile: ModProfile,
        storedMods: [StoredMod],
        catalog: [ThunderstorePackage]
    ) -> LibraryInstallPlan {
        var storedByID: [String: StoredMod] = [:]
        for item in storedMods {
            let key = item.modID.lowercased()
            if let existing = storedByID[key] {
                if ModUpdate.isNewerVersion(item.version, than: existing.version) {
                    storedByID[key] = item
                }
            } else {
                storedByID[key] = item
            }
        }

        var catalogByID: [String: ThunderstorePackage] = [:]
        for pkg in catalog {
            catalogByID[pkg.fullName.lowercased()] = pkg
        }

        var installedByID: [String: InstalledMod] = [:]
        for mod in profile.mods {
            installedByID[mod.id.lowercased()] = mod
        }

        var actions: [LibraryInstallAction] = []
        var unresolved: [String] = []
        var unresolvedKeys: Set<String> = []
        var visited: Set<String> = []
        var visiting: Set<String> = []

        func visitDependency(depKey: String, rawFullName: String) {
            if ThunderstoreAPI.nativeProvidedPackages.contains(depKey)
                || visited.contains(depKey)
                || visiting.contains(depKey) {
                return
            }

            if let existing = installedByID[depKey] {
                if existing.isEnabled {
                    visited.insert(depKey)
                    return
                }
                visiting.insert(depKey)
                for rawDep in existing.dependencies {
                    guard let spec = DependencySpec.parse(rawDep) else { continue }
                    visitDependency(depKey: spec.fullName.lowercased(), rawFullName: spec.fullName)
                }
                visiting.remove(depKey)
                visited.insert(depKey)
                actions.append(.enableInstalled(modID: existing.id, name: existing.name))
                return
            }

            if let depStored = storedByID[depKey] {
                visiting.insert(depKey)
                for rawDep in depStored.dependencies {
                    guard let spec = DependencySpec.parse(rawDep) else { continue }
                    visitDependency(depKey: spec.fullName.lowercased(), rawFullName: spec.fullName)
                }
                visiting.remove(depKey)
                visited.insert(depKey)
                actions.append(.cloneStored(depStored))
                return
            }

            if let depPkg = catalogByID[depKey], let latest = depPkg.latestVersion {
                visiting.insert(depKey)
                for rawDep in latest.dependencies {
                    guard let spec = DependencySpec.parse(rawDep) else { continue }
                    visitDependency(depKey: spec.fullName.lowercased(), rawFullName: spec.fullName)
                }
                visiting.remove(depKey)
                visited.insert(depKey)
                actions.append(.downloadThunderstore(ResolvedInstallItem(package: depPkg, version: latest)))
                return
            }

            visited.insert(depKey)
            if unresolvedKeys.insert(depKey).inserted {
                unresolved.append(rawFullName)
            }
        }

        let rootKey = root.modID.lowercased()
        visiting.insert(rootKey)
        for rawDep in root.dependencies {
            guard let spec = DependencySpec.parse(rawDep) else { continue }
            visitDependency(depKey: spec.fullName.lowercased(), rawFullName: spec.fullName)
        }
        visiting.remove(rootKey)
        visited.insert(rootKey)
        actions.append(.cloneStored(root))

        return LibraryInstallPlan(actions: actions, unresolvedDependencies: unresolved)
    }

    func installFromLibrary(_ storedMod: StoredMod) async {
        guard let profile = activeProfile, !isBusyModifyingMods else { return }
        if isGameRunning {
            errorMessage = "Stop the game before modifying mods"
            return
        }

        isAddingFromLibrary = true
        addingLibraryModIDs.insert(storedMod.id)
        defer {
            isAddingFromLibrary = false
            addingLibraryModIDs.remove(storedMod.id)
        }

        var plan = Self.planLibraryInstall(
            for: storedMod,
            into: profile,
            storedMods: storedMods,
            catalog: catalog
        )
        if !plan.unresolvedDependencies.isEmpty && catalog.isEmpty {
            await loadCatalog(forceRefresh: false, runAutoUpdates: false)
            plan = Self.planLibraryInstall(
                for: storedMod,
                into: profile,
                storedMods: storedMods,
                catalog: catalog
            )
        }

        var updatedProfile = profile
        var touchedIDs: Set<String> = []
        do {
            for action in plan.actions {
                switch action {
                case let .enableInstalled(modID, _):
                    updatedProfile = try await profileManager.setModEnabled(modID, enabled: true, in: profile.id)
                    touchedIDs.insert(modID.lowercased())
                case let .cloneStored(item):
                    updatedProfile = try await profileManager.installStoredMod(
                        id: item.modID,
                        version: item.version,
                        into: profile.id,
                        isEnabled: true
                    )
                    touchedIDs.insert(item.modID.lowercased())
                case let .downloadThunderstore(item):
                    updatedProfile = try await installResolvedItem(item, into: profile.id, isEnabled: true)
                    touchedIDs.insert(item.package.fullName.lowercased())
                }
            }
            replaceProfile(updatedProfile)
            await refreshStoredMods()
            let depCount = plan.dependencyActions.count
            let depSuffix = depCount == 0 ? "" : (depCount == 1 ? " (+1 dependency)" : " (+\(depCount) dependencies)")
            appendLog(LogEntry(stream: .system, message: "Added \(storedMod.name) v\(storedMod.version) from shared library\(depSuffix)"))
            logWindowsBinaryWarnings(for: updatedProfile.mods.filter { touchedIDs.contains($0.id.lowercased()) })
            if !plan.unresolvedDependencies.isEmpty {
                errorMessage = "Added \(storedMod.name), but could not find dependencies: \(plan.unresolvedDependencies.joined(separator: ", "))"
            }
        } catch {
            replaceProfile(updatedProfile)
            await refreshStoredMods()
            errorMessage = error.localizedDescription
        }
    }

    func cleanUpModLibrary() async {
        guard !isBusyModifyingMods && !isGameRunning else { return }
        let removedStore = (try? await profileManager.pruneUnreferencedStoreEntries()) ?? 0
        let removedZips = await thunderstore.clearDownloadCache()
        await refreshStoredMods()
        let total = removedStore + removedZips
        if total == 0 {
            appendLog(LogEntry(stream: .system, message: "Mod library is already clean"))
        } else {
            let unit = total == 1 ? "item" : "items"
            appendLog(LogEntry(stream: .system, message: "Cleaned up \(total) unused \(unit) from mod library"))
        }
    }

    func importLocalZip(_ zipURL: URL) async {
        guard let profile = activeProfile else { return }
        let beforeInstalledAt = Dictionary(
            uniqueKeysWithValues: profile.mods.map { ($0.id.lowercased(), $0.installedAt) }
        )
        let didStartAccess = zipURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess { zipURL.stopAccessingSecurityScopedResource() }
        }
        do {
            let updated = try await profileManager.installZip(zipURL, into: profile.id, metadata: nil)
            replaceProfile(updated)
            let changedMods = updated.mods.filter { beforeInstalledAt[$0.id.lowercased()] != $0.installedAt }
            logWindowsBinaryWarnings(for: changedMods)
            await refreshStoredMods()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func toggleMod(_ mod: InstalledMod, enabled: Bool) async {
        guard let profile = activeProfile else { return }
        do {
            let updated = try await profileManager.setModEnabled(mod.id, enabled: enabled, in: profile.id)
            replaceProfile(updated)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeMod(_ mod: InstalledMod) async {
        guard let profile = activeProfile else { return }
        do {
            let updated = try await profileManager.removeMod(mod.id, from: profile.id)
            replaceProfile(updated)
            await refreshStoredMods()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func patchBinary(force: Bool = false) async {
        guard let exe = gameInstallation?.executableURL, !isPatchingBinary else { return }
        isPatchingBinary = true
        defer { isPatchingBinary = false }
        do {
            patchStatus = try await patcher.patch(executableURL: exe, force: force)
            await refreshGameDetection()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func configureSteamLaunchOption() async {
        guard !isConfiguringSteam else { return }
        isConfiguringSteam = true
        defer { isConfiguringSteam = false }
        do {
            let count = try await GameLauncher.configureSteamLaunchOption()
            refreshSteamLaunchStatus()
            appendLog(LogEntry(
                stream: .system,
                message: count == 1
                    ? "Configured Steam launch option in 1 localconfig.vdf"
                    : "Configured Steam launch option in \(count) localconfig.vdf files"
            ))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func skipInitialSetup() {
        hasCompletedInitialSetup = true
        showingInitialSetupPrompt = false
    }

    func runInitialSetup(patchBinary: Bool, configureSteam: Bool) async -> String? {
        guard !isRunningInitialSetup else { return nil }
        isRunningInitialSetup = true
        defer { isRunningInitialSetup = false }

        let needsPatch = patchBinary && patchStatus?.isInjectionReady != true
        let needsSteam = configureSteam && !isSteamLaunchOptionConfigured

        if needsSteam && GameLauncher.isSteamRunning() {
            return SteamConfigError.steamIsRunning.localizedDescription
        }

        if needsPatch {
            guard let exe = gameInstallation?.executableURL else {
                return "Hades II.app not found. Choose Hades II.app first or set up manually."
            }
            isPatchingBinary = true
            defer { isPatchingBinary = false }
            do {
                patchStatus = try await patcher.patch(executableURL: exe, force: true)
                await refreshGameDetection()
            } catch {
                await refreshGameDetection()
                return error.localizedDescription
            }
        }

        if needsSteam {
            isConfiguringSteam = true
            defer { isConfiguringSteam = false }
            do {
                let count = try await GameLauncher.configureSteamLaunchOption()
                refreshSteamLaunchStatus()
                launchMode = .steam
                appendLog(LogEntry(
                    stream: .system,
                    message: count == 1
                        ? "Configured Steam launch option in 1 localconfig.vdf"
                        : "Configured Steam launch option in \(count) localconfig.vdf files"
                ))
            } catch {
                refreshSteamLaunchStatus()
                return error.localizedDescription
            }
        }

        hasCompletedInitialSetup = true
        showingInitialSetupPrompt = false
        return nil
    }

    func restoreVanillaBinary() async {
        guard let exe = gameInstallation?.executableURL else { return }
        do {
            patchStatus = try await patcher.restore(executableURL: exe)
            await refreshGameDetection()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func launchGame(modded: Bool) async {
        guard let game = gameInstallation, let profile = activeProfile else {
            errorMessage = "Hades II installation not detected"
            return
        }
        if await GameLauncher.hasRunningHadesProcess(executableURL: game.executableURL) {
            isGameRunning = true
            errorMessage = GameLauncherError.alreadyRunning.localizedDescription
            return
        }
        do {
            let profileDir = try await profileManager.profileDirectory(for: profile.id)
            if modded {
                let missing = profile.missingDependencies()
                if !missing.isEmpty {
                    let affectedNames = Set(missing.flatMap(\.requiredBy))
                        .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
                        .joined(separator: ", ")
                    appendLog(LogEntry(
                        stream: .stderr,
                        message: "Missing dependencies: \(missing.map(\.dependencyID).joined(separator: ", ")) (required by \(affectedNames))"
                    ))
                }
                logWindowsBinaryWarnings(for: profile.mods.filter(\.isEnabled))
            }
            isGameRunning = true
            try await launcher.launch(
                executableURL: game.executableURL,
                profileDirectory: profileDir,
                modded: modded,
                mode: launchMode,
                dylibOverride: loaderDylibURL,
                onLog: { [weak self] entry in
                    Task { @MainActor in
                        self?.appendLog(entry)
                    }
                },
                onExit: { [weak self] _ in
                    Task { @MainActor in
                        await self?.refreshRunningGameState()
                    }
                }
            )
        } catch {
            isGameRunning = false
            errorMessage = error.localizedDescription
        }
    }

    func stopGame() async {
        guard !isStoppingGame else { return }
        isStoppingGame = true
        defer { isStoppingGame = false }

        let result = await launcher.terminate(
            executableURL: gameInstallation?.executableURL,
            onLog: { [weak self] entry in
                Task { @MainActor in
                    self?.appendLog(entry)
                }
            }
        )
        await refreshRunningGameState()

        if case let .failed(remainingPIDs) = result {
            let pidList = remainingPIDs.map(String.init).joined(separator: ", ")
            errorMessage = "Could not stop Hades II (PID \(pidList)). Try Force Quit from Activity Monitor."
        }
    }

    func clearLogs() {
        logs.removeAll()
        errorLogCount = 0
    }

    func appendLog(_ entry: LogEntry) {
        logs.append(entry)
        if entry.severity == .error {
            errorLogCount += 1
        }
        if logs.count > 2_000 {
            let overflow = logs.count - 2_000
            let evictedErrors = logs.prefix(overflow).count(where: { $0.severity == .error })
            if evictedErrors > 0 {
                errorLogCount = max(0, errorLogCount - evictedErrors)
            }
            logs.removeFirst(overflow)
        }
    }

    private func logWindowsBinaryWarnings(for mods: [InstalledMod]) {
        for mod in mods {
            let files = mod.detectedWindowsBinaries
            guard !files.isEmpty else { continue }
            let noun = files.count == 1 ? "binary" : "binaries"
            appendLog(LogEntry(
                stream: .system,
                message: "Warning: \(mod.name) contains Windows \(noun) (\(files.joined(separator: ", "))) that cannot run natively on macOS"
            ))
        }
    }

    private func replaceProfile(_ updated: ModProfile) {
        if let idx = profiles.firstIndex(where: { $0.id == updated.id }) {
            profiles[idx] = updated
        }
    }

    // MARK: - App Updates

    func checkForAppUpdate(automatic: Bool) async {
        guard !isCheckingForAppUpdate else { return }
        isCheckingForAppUpdate = true
        defer { isCheckingForAppUpdate = false }

        do {
            if let release = try await appUpdater.checkForUpdate(
                currentVersion: TartarusTheme.appVersion,
                forceRefresh: !automatic
            ) {
                availableAppUpdate = release
                if automatic {
                    showingAppUpdateSheet = true
                }
            } else {
                availableAppUpdate = nil
            }
        } catch {
            if !automatic {
                appUpdateError = error.localizedDescription
            }
        }
    }

    func presentAppUpdateSheet() {
        guard availableAppUpdate != nil else { return }
        appUpdateError = nil
        showingAppUpdateSheet = true
    }

    func dismissAppUpdateSheet() {
        guard !isInstallingAppUpdate else { return }
        showingAppUpdateSheet = false
        appUpdateError = nil
    }

    func cancelAppUpdate() {
        if isInstallingAppUpdate {
            guard canCancelAppUpdate else { return }
            appUpdateInstallTask?.cancel()
            appUpdateInstallTask = nil
            appUpdateInstallPhase = .idle
            appUpdateError = nil
        }
        showingAppUpdateSheet = false
    }

    func installAvailableAppUpdate() async {
        guard let release = availableAppUpdate, !isInstallingAppUpdate else { return }
        guard !isGameRunning else {
            appUpdateError = "Stop Hades II before installing the update."
            return
        }

        let status = appUpdateTargetStatus
        guard status.canAutoInstall else {
            appUpdateError = status.message
            return
        }

        appUpdateError = nil
        appUpdateInstallPhase = .downloading(progress: nil)

        let installTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var prepared: PreparedAppUpdate?
            do {
                let result = try await self.appUpdater.prepareUpdateForInstall(
                    release: release,
                    currentVersion: TartarusTheme.appVersion
                ) { phase in
                    self.appUpdateInstallPhase = phase
                }
                prepared = result
                try Task.checkCancellation()

                self.appUpdateInstallPhase = .relaunching
                try await self.appUpdater.launchSwapAndRelaunch(
                    prepared: result,
                    targetAppURL: Bundle.main.bundleURL
                )
                self.terminateForAppUpdate()
            } catch is CancellationError {
                if let prepared {
                    await self.appUpdater.removeStagingDirectory(at: prepared.stagingRootURL)
                }
                self.appUpdateInstallPhase = .idle
                self.appUpdateInstallTask = nil
            } catch {
                if let prepared {
                    await self.appUpdater.removeStagingDirectory(at: prepared.stagingRootURL)
                }
                self.appUpdateInstallPhase = .idle
                self.appUpdateInstallTask = nil
                self.appUpdateError = error.localizedDescription
                self.appendLog(LogEntry(stream: .stderr, message: "App update failed: \(error.localizedDescription)"))
            }
        }
        appUpdateInstallTask = installTask
        await installTask.value
    }

    private func terminateForAppUpdate() {
        userDefaults.synchronize()
        showingAppUpdateSheet = false
        for window in NSApplication.shared.windows {
            if let sheetParent = window.sheetParent {
                sheetParent.endSheet(window)
            }
        }
        NSApplication.shared.terminate(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            Darwin.exit(0)
        }
    }
}
