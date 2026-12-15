import AppKit
import SwiftUI
import XCTest
@testable import TartarusManager

final class TartarusManagerTests: XCTestCase {
    func testParseLibraryFoldersVDF() {
        let sampleVDF = """
        "libraryfolders"
        {
            "0"
            {
                "path"		"/Users/test/Library/Application Support/Steam"
                "label"		""
            }
            "1"
            {
                "path"		"/Volumes/SSD\\\\Games/SteamLibrary"
            }
        }
        """

        let paths = GameDetector.parseLibraryFoldersVDF(sampleVDF)
        XCTAssertEqual(paths.map(\.path), [
            "/Users/test/Library/Application Support/Steam",
            "/Volumes/SSD\\Games/SteamLibrary",
        ])
    }

    func testResolveDependenciesTopologicalOrderAndCycles() {
        let loaderPkg = makePackage(owner: "Hell2Modding", name: "Hell2Modding", version: "1.0.125", deps: [])
        let chalkOld = ThunderstoreVersion(
            uuid4: UUID().uuidString, name: "Chalk", fullName: "SGG_Modding-Chalk-1.0.0", versionNumber: "1.0.0",
            description: "Old", downloadURL: "https://example.com/chalk-1.0.0.zip", downloads: 100, fileSize: 1024,
            icon: "", dependencies: [], websiteURL: "", dateCreated: "2025-01-01T00:00:00Z"
        )
        let chalkLatest = ThunderstoreVersion(
            uuid4: UUID().uuidString, name: "Chalk", fullName: "SGG_Modding-Chalk-2.1.2", versionNumber: "2.1.2",
            description: "Latest", downloadURL: "https://example.com/chalk-2.1.2.zip", downloads: 100, fileSize: 1024,
            icon: "", dependencies: [], websiteURL: "", dateCreated: "2026-01-01T00:00:00Z"
        )
        let basePkg = ThunderstorePackage(
            uuid4: UUID().uuidString, name: "Chalk", fullName: "SGG_Modding-Chalk", owner: "SGG_Modding",
            packageURL: "https://thunderstore.io/c/hades-ii/p/SGG_Modding/Chalk/", ratingScore: 1, categories: [],
            isDeprecated: false, isPinned: false, dateUpdated: "2026-01-01T00:00:00Z",
            versions: [chalkLatest, chalkOld]
        )
        let midPkg = makePackage(
            owner: "SGG_Modding",
            name: "ModUtil",
            version: "4.0.1",
            deps: ["SGG_Modding-Chalk-1.0.0", "Hell2Modding-Hell2Modding-1.0.125"]
        )
        let topPkg = makePackage(
            owner: "Author",
            name: "Cool-Mod",
            version: "1.2.0",
            deps: ["SGG_Modding-ModUtil-4.0.1", "SGG_Modding-Chalk-2.1.2"]
        )
        let cycleA = makePackage(owner: "Test", name: "CycleA", version: "1.0.0", deps: ["Test-CycleB-1.0.0"])
        let cycleB = makePackage(owner: "Test", name: "CycleB", version: "1.0.0", deps: ["Test-CycleA-1.0.0"])

        let catalog = [loaderPkg, basePkg, midPkg, topPkg, cycleA, cycleB]
        let plan = ThunderstoreAPI.resolveDependencies(for: topPkg, catalog: catalog)

        XCTAssertEqual(plan.map(\.package.fullName), [
            "SGG_Modding-Chalk",
            "SGG_Modding-ModUtil",
            "Author-Cool-Mod",
        ])
        XCTAssertEqual(plan.first?.version.versionNumber, "2.1.2")

        let cyclePlan = ThunderstoreAPI.resolveDependencies(for: cycleA, catalog: catalog)
        XCTAssertEqual(Set(cyclePlan.map(\.package.fullName)), ["Test-CycleA", "Test-CycleB"])
    }

    func testProfileManagerLifecycleAndToggle() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tartarus-tests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let manager = ProfileManager(baseDirectory: tempRoot)
        let initial = try await manager.loadProfiles()
        XCTAssertEqual(initial.count, 1)
        XCTAssertEqual(initial[0].name, "Default")

        let defaultDir = try await manager.profileDirectory(for: initial[0].id)
        for sub in ["plugins", "plugins_disabled", "plugins_data", "config"] {
            XCTAssertTrue(fm.fileExists(atPath: defaultDir.appendingPathComponent(sub).path))
        }

        // Create a real zip archive with a Thunderstore manifest.json, plugins/main.lua, and plugins_data/*.pkg.
        let stagingDir = tempRoot.appendingPathComponent("staging", isDirectory: true)
        let stagingPlugins = stagingDir.appendingPathComponent("plugins", isDirectory: true)
        let stagingData = stagingDir.appendingPathComponent("plugins_data", isDirectory: true)
        try fm.createDirectory(at: stagingPlugins, withIntermediateDirectories: true)
        try fm.createDirectory(at: stagingData, withIntermediateDirectories: true)
        let manifestJSON = """
        {"name": "TestMod", "author": "Tester", "version_number": "1.0.0", "description": "Demo", "dependencies": []}
        """
        try manifestJSON.write(to: stagingDir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try "print('hello')".write(to: stagingPlugins.appendingPathComponent("main.lua"), atomically: true, encoding: .utf8)
        try Data("PKG".utf8).write(to: stagingData.appendingPathComponent("Tester-TestMod.pkg"))

        let zipURL = tempRoot.appendingPathComponent("TestMod.zip")
        let zipResult = try SystemCommand.run("/usr/bin/ditto", arguments: ["-c", "-k", stagingDir.path, zipURL.path])
        XCTAssertEqual(zipResult.exitCode, 0)

        let afterInstall = try await manager.installZip(zipURL, into: initial[0].id, metadata: nil)
        XCTAssertEqual(afterInstall.mods.count, 1)
        XCTAssertEqual(afterInstall.mods[0].id, "Tester-TestMod")
        XCTAssertTrue(fm.fileExists(atPath: defaultDir.appendingPathComponent("plugins/Tester-TestMod/main.lua").path))
        XCTAssertTrue(fm.fileExists(atPath: defaultDir.appendingPathComponent("plugins_data/Tester-TestMod/Tester-TestMod.pkg").path))

        let afterDisable = try await manager.setModEnabled("Tester-TestMod", enabled: false, in: initial[0].id)
        XCTAssertFalse(afterDisable.mods[0].isEnabled)
        XCTAssertFalse(fm.fileExists(atPath: defaultDir.appendingPathComponent("plugins/Tester-TestMod").path))
        XCTAssertTrue(fm.fileExists(atPath: defaultDir.appendingPathComponent("plugins_disabled/Tester-TestMod").path))

        let afterEnable = try await manager.setModEnabled("Tester-TestMod", enabled: true, in: initial[0].id)
        XCTAssertTrue(afterEnable.mods[0].isEnabled)
        XCTAssertTrue(fm.fileExists(atPath: defaultDir.appendingPathComponent("plugins/Tester-TestMod").path))

        let second = try await manager.createProfile(name: "Speedrun")
        let allProfiles = try await manager.loadProfiles()
        XCTAssertEqual(allProfiles.count, 2)

        try await manager.deleteProfile(id: second.id)
        let remaining = try await manager.loadProfiles()
        XCTAssertEqual(remaining.count, 1)
    }

    func testRenameProfilePreservesModsAndUpdatesDirectory() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tartarus-rename-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let manager = ProfileManager(baseDirectory: tempRoot)
        let initial = try await manager.loadProfiles()
        let defaultID = initial[0].id
        let defaultDir = try await manager.profileDirectory(for: defaultID)

        let markerMod = defaultDir.appendingPathComponent("plugins/MarkerMod", isDirectory: true)
        try fm.createDirectory(at: markerMod, withIntermediateDirectories: true)
        try "return 1".write(to: markerMod.appendingPathComponent("main.lua"), atomically: true, encoding: .utf8)

        let renamed = try await manager.renameProfile(id: defaultID, to: "Speedrun")
        XCTAssertEqual(renamed.name, "Speedrun")
        let renamedDir = try await manager.profileDirectory(for: defaultID)
        XCTAssertEqual(renamedDir.lastPathComponent, "Speedrun")
        XCTAssertTrue(fm.fileExists(atPath: renamedDir.appendingPathComponent("plugins/MarkerMod/main.lua").path))

        let reloaded = try await manager.loadProfiles()
        XCTAssertEqual(reloaded.map(\.name), ["Speedrun"])

        let lowercased = try await manager.renameProfile(id: defaultID, to: "speedrun")
        XCTAssertEqual(lowercased.name, "speedrun")
        let lowerDir = try await manager.profileDirectory(for: defaultID)
        XCTAssertEqual(lowerDir.lastPathComponent, "speedrun")
        XCTAssertTrue(fm.fileExists(atPath: lowerDir.appendingPathComponent("plugins/MarkerMod/main.lua").path))

        do {
            _ = try await manager.renameProfile(id: defaultID, to: "   ")
            XCTFail("Expected invalidProfileName error")
        } catch let error as ProfileManagerError {
            guard case .invalidProfileName = error else {
                return XCTFail("Unexpected ProfileManagerError: \(error)")
            }
        }
    }

    func testProfileDirectoriesAndNonActiveDeletion() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tartarus-dirs-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let manager = ProfileManager(baseDirectory: tempRoot)
        let initial = try await manager.loadProfiles()
        let defaultProfile = try XCTUnwrap(initial.first)
        let speedrunProfile = try await manager.createProfile(name: "Speedrun")

        let dirs = try await manager.profileDirectories()
        XCTAssertEqual(dirs.count, 2)
        XCTAssertEqual(dirs[defaultProfile.id]?.lastPathComponent, "Default")
        XCTAssertEqual(dirs[speedrunProfile.id]?.lastPathComponent, "Speedrun")

        try await manager.deleteProfile(id: defaultProfile.id)
        let remainingDirs = try await manager.profileDirectories()
        XCTAssertEqual(remainingDirs.count, 1)
        XCTAssertNil(remainingDirs[defaultProfile.id])
        XCTAssertEqual(remainingDirs[speedrunProfile.id]?.lastPathComponent, "Speedrun")

        do {
            try await manager.deleteProfile(id: speedrunProfile.id)
            XCTFail("Expected cannotDeleteLastProfile error")
        } catch let error as ProfileManagerError {
            guard case .cannotDeleteLastProfile = error else {
                return XCTFail("Unexpected ProfileManagerError: \(error)")
            }
        }
    }

    func testBOMManifestConfigPreservationAndConservativeSubdirUnwrap() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tartarus-bom-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let manager = ProfileManager(baseDirectory: tempRoot)
        let initial = try await manager.loadProfiles()
        let defaultDir = try await manager.profileDirectory(for: initial[0].id)

        // Pre-seed a user-customized config file that reinstalls must preserve.
        let userConfig = defaultDir.appendingPathComponent("config/ModCfg.toml")
        try "user_value = true\n".write(to: userConfig, atomically: true, encoding: .utf8)

        let staging = tempRoot.appendingPathComponent("staging", isDirectory: true)
        let scriptsSubdir = staging.appendingPathComponent("plugins/scripts", isDirectory: true)
        let cfgDir = staging.appendingPathComponent("config", isDirectory: true)
        try fm.createDirectory(at: scriptsSubdir, withIntermediateDirectories: true)
        try fm.createDirectory(at: cfgDir, withIntermediateDirectories: true)

        // Write BOM-prefixed manifest.json.
        let manifestBody = Data("{\"name\":\"CfgMod\",\"author\":\"Dev\",\"version_number\":\"1.0.0\",\"dependencies\":[]}".utf8)
        var bomManifest = Data([0xEF, 0xBB, 0xBF])
        bomManifest.append(manifestBody)
        try bomManifest.write(to: staging.appendingPathComponent("manifest.json"))

        try "return 1".write(to: scriptsSubdir.appendingPathComponent("helper.lua"), atomically: true, encoding: .utf8)
        try "default_value = true\n".write(to: cfgDir.appendingPathComponent("ModCfg.toml"), atomically: true, encoding: .utf8)
        try "new_cfg = 42\n".write(to: cfgDir.appendingPathComponent("ExtraCfg.toml"), atomically: true, encoding: .utf8)

        let zipURL = tempRoot.appendingPathComponent("CfgMod.zip")
        let zipResult = try SystemCommand.run("/usr/bin/ditto", arguments: ["-c", "-k", staging.path, zipURL.path])
        XCTAssertEqual(zipResult.exitCode, 0)

        let installed = try await manager.installZip(zipURL, into: initial[0].id, metadata: nil)
        XCTAssertEqual(installed.mods.first?.id, "Dev-CfgMod")
        XCTAssertTrue(fm.fileExists(atPath: defaultDir.appendingPathComponent("plugins/Dev-CfgMod/scripts/helper.lua").path))
        XCTAssertEqual(try String(contentsOf: userConfig, encoding: .utf8), "user_value = true\n")
        XCTAssertEqual(try String(contentsOf: defaultDir.appendingPathComponent("config/ExtraCfg.toml"), encoding: .utf8), "new_cfg = 42\n")
    }

    func testLegacyAppSupportMigration() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("tartarus-mig-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let legacyDir = base.appendingPathComponent("OlympusManager/Profiles/Default", isDirectory: true)
        try fm.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try "marker".write(to: legacyDir.appendingPathComponent("marker.txt"), atomically: true, encoding: .utf8)

        SystemCommand.migrateLegacyAppSupportIfNeeded(in: base)
        XCTAssertFalse(fm.fileExists(atPath: base.appendingPathComponent("OlympusManager").path))
        XCTAssertTrue(fm.fileExists(atPath: base.appendingPathComponent("TartarusManager/Profiles/Default/marker.txt").path))

        // Second migration when legacy reappears should be a no-op because TartarusManager exists.
        try fm.createDirectory(at: base.appendingPathComponent("OlympusManager"), withIntermediateDirectories: true)
        SystemCommand.migrateLegacyAppSupportIfNeeded(in: base)
        XCTAssertTrue(fm.fileExists(atPath: base.appendingPathComponent("OlympusManager").path))
    }

    func testSteamLaunchWrapperAndLocalConfigDetection() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tartarus-steam-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let wrapperURL = try GameLauncher.ensureSteamWrapperScript(in: tempRoot)
        XCTAssertTrue(fm.isExecutableFile(atPath: wrapperURL.path))

        let fakeDylib = tempRoot.appendingPathComponent("libHell2Modding.dylib")
        try Data("stub".utf8).write(to: fakeDylib)

        let profileDir = tempRoot.appendingPathComponent("Profiles/Speedrun", isDirectory: true)
        let logURL = tempRoot.appendingPathComponent("Logs/loader.log")
        let mockGame = tempRoot.appendingPathComponent("mock-game.sh")
        let mockScript = """
        #!/bin/sh
        echo "PROFILE=${HELL2MODDING_PROFILE_DIR:-}"
        echo "LOG=${HELL2MODDING_LOG_FILE:-}"
        echo "PID_EXISTS=$([ -f "\(tempRoot.path)/steam-game.pid" ] && echo yes || echo no)"
        """
        try mockScript.write(to: mockGame, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockGame.path)

        try GameLauncher.writeSteamLaunchState(
            modded: true,
            dylibURL: fakeDylib,
            profileDirectory: profileDir,
            loaderLogURL: logURL,
            in: tempRoot
        )

        let moddedRun = try SystemCommand.run(wrapperURL.path, arguments: [mockGame.path])
        XCTAssertEqual(moddedRun.exitCode, 0)
        XCTAssertTrue(moddedRun.stdout.contains("PROFILE=\(profileDir.path)"))
        XCTAssertTrue(moddedRun.stdout.contains("LOG=\(logURL.path)"))
        XCTAssertTrue(moddedRun.stdout.contains("PID_EXISTS=yes"))
        XCTAssertFalse(fm.fileExists(atPath: GameLauncher.steamStateURL(in: tempRoot).path))

        // Second run without rewriting state must fall back cleanly to vanilla.
        let vanillaRun = try SystemCommand.run(wrapperURL.path, arguments: [mockGame.path])
        XCTAssertEqual(vanillaRun.exitCode, 0)
        XCTAssertTrue(vanillaRun.stdout.contains("PROFILE=\n"))
        XCTAssertTrue(vanillaRun.stdout.contains("LOG=\n"))

        let configuredVDF = """
        "UserLocalConfigStore"
        {
            "Software"
            {
                "Valve"
                {
                    "Steam"
                    {
                        "apps"
                        {
                            "1145350"
                            {
                                "LaunchOptions"		"\\"/Users/test/Library/Application Support/TartarusManager/steam-launch.sh\\" %command%"
                            }
                        }
                    }
                }
            }
        }
        """
        XCTAssertTrue(GameLauncher.localConfigContainsWrapper(configuredVDF))

        let missingOptionVDF = """
        "UserLocalConfigStore"
        {
            "apps"
            {
                "1145350"
                {
                    "OverlayAppEnable"		"1"
                }
            }
        }
        """
        XCTAssertFalse(GameLauncher.localConfigContainsWrapper(missingOptionVDF))

        let wrongAppVDF = """
        "UserLocalConfigStore"
        {
            "apps"
            {
                "1030300"
                {
                    "LaunchOptions"		"\\"/Users/test/Library/Application Support/TartarusManager/steam-launch.sh\\" %command%"
                }
                "1145350"
                {
                    "OverlayAppEnable"		"1"
                }
            }
        }
        """
        XCTAssertFalse(GameLauncher.localConfigContainsWrapper(wrongAppVDF))
    }

    func testMissingDependenciesAndDependentsDetection() {
        let now = Date()
        let chalk = InstalledMod(
            id: "SGG_Modding-Chalk", name: "Chalk", owner: "SGG_Modding", version: "2.1.2",
            description: "", isEnabled: true,
            dependencies: ["Hell2Modding-Hell2Modding-1.0.26"],
            installedAt: now, source: .thunderstore
        )
        let sjsonDisabled = InstalledMod(
            id: "SGG_Modding-SJSON", name: "SJSON", owner: "SGG_Modding", version: "1.0.3",
            description: "", isEnabled: false,
            dependencies: ["Hell2Modding-Hell2Modding-1.0.22"],
            installedAt: now, source: .thunderstore
        )
        let demonDaemon = InstalledMod(
            id: "SGG_Modding-DemonDaemon", name: "DemonDaemon", owner: "SGG_Modding", version: "1.1.1",
            description: "", isEnabled: true,
            dependencies: [
                "SGG_Modding-ReLoad-1.0.1",
                "SGG_Modding-SJSON-1.0.0",
                "SGG_Modding-Chalk-2.0.0",
                "Hell2Modding-Hell2Modding-1.0.26",
            ],
            installedAt: now, source: .thunderstore
        )
        let damageMeter = InstalledMod(
            id: "Jowday-DamageMeter", name: "DamageMeter", owner: "Jowday", version: "2.9.16",
            description: "", isEnabled: true,
            dependencies: ["SGG_Modding-SJSON-1.0.0", "SGG_Modding-Chalk-2.0.2"],
            installedAt: now, source: .thunderstore
        )
        let disabledModWithMissingDep = InstalledMod(
            id: "Test-DisabledMod", name: "DisabledMod", owner: "Test", version: "1.0.0",
            description: "", isEnabled: false,
            dependencies: ["Author-NonExistent-1.0.0", "SGG_Modding-Chalk-2.0.0"],
            installedAt: now, source: .thunderstore
        )

        let profile = ModProfile(
            id: UUID(),
            name: "Default",
            createdAt: now,
            mods: [chalk, sjsonDisabled, demonDaemon, damageMeter, disabledModWithMissingDep]
        )

        let issues = profile.missingDependencies()
        XCTAssertEqual(issues, [
            MissingDependencyIssue(dependencyID: "SGG_Modding-ReLoad", isInstalledButDisabled: false, requiredBy: ["DemonDaemon"]),
            MissingDependencyIssue(dependencyID: "SGG_Modding-SJSON", isInstalledButDisabled: true, requiredBy: ["DamageMeter", "DemonDaemon"]),
        ])

        let chalkDependents = profile.enabledDependents(of: "SGG_Modding-Chalk")
        XCTAssertEqual(chalkDependents.map(\.id), ["Jowday-DamageMeter", "SGG_Modding-DemonDaemon"])
    }

    @MainActor
    func testThunderstoreSearchInputFieldStylingAndFocusResign() throws {
        let field = ThunderstoreSearchInputField(frame: NSRect(x: 0, y: 0, width: 260, height: 18))
        XCTAssertEqual(field.focusRingType, .none)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 60),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView?.addSubview(field)

        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertEqual(editor.insertionPointColor, TartarusTheme.nsAccent)
        XCTAssertEqual(
            editor.selectedTextAttributes[.backgroundColor] as? NSColor,
            TartarusTheme.nsAccentSelection
        )

        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertNil(field.currentEditor())
    }

    @MainActor
    func testThunderstoreSearchFieldKeepsFocusWhenResultsToggleEmpty() throws {
        func findSearchField(in view: NSView) -> ThunderstoreSearchInputField? {
            if let field = view as? ThunderstoreSearchInputField {
                return field
            }
            for subview in view.subviews {
                if let found = findSearchField(in: subview) {
                    return found
                }
            }
            return nil
        }

        let version = ThunderstoreVersion(
            uuid4: UUID().uuidString,
            name: "DemoMod",
            fullName: "Author-DemoMod-1.0.0",
            versionNumber: "1.0.0",
            description: "Test package",
            downloadURL: "https://example.com/Author-DemoMod.zip",
            downloads: 100,
            fileSize: 1024,
            icon: "",
            dependencies: [],
            websiteURL: "",
            dateCreated: "2026-01-01T00:00:00Z"
        )
        let pkg = ThunderstorePackage(
            uuid4: UUID().uuidString,
            name: "DemoMod",
            fullName: "Author-DemoMod",
            owner: "Author",
            packageURL: "https://thunderstore.io/c/hades-ii/p/Author/DemoMod/",
            ratingScore: 1,
            categories: [],
            isDeprecated: false,
            isPinned: false,
            dateUpdated: "2026-01-01T00:00:00Z",
            versions: [version]
        )

        let store = AppStore()
        store.activeCatalog = [pkg]
        store.packageCompatibility[pkg.id] = .compatible

        let hostingView = NSHostingView(rootView: ThunderstoreBrowserView(store: store))
        hostingView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = hostingView
        window.makeKeyAndOrderFront(nil)
        hostingView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        let initialField = try XCTUnwrap(findSearchField(in: hostingView))
        XCTAssertTrue(window.makeFirstResponder(initialField))
        let editor = try XCTUnwrap(initialField.currentEditor() as? NSTextView)

        editor.string = "DemoModx"
        editor.didChangeText()
        hostingView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        XCTAssertTrue(findSearchField(in: hostingView) === initialField)
        XCTAssertNotNil(initialField.currentEditor())

        editor.string = "DemoMod"
        editor.didChangeText()
        hostingView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        XCTAssertTrue(findSearchField(in: hostingView) === initialField)
        XCTAssertNotNil(initialField.currentEditor())
    }

    func testMarkdownParserBlocksAndHTMLCleanup() {
        let markdown = """
        <!-- hidden comment
        still hidden -->
        # Mod Title

        <h2>HTML Subtitle</h2>

        [![Badge](https://img.shields.io/badge/v1-green)](https://thunderstore.io) ![Preview](https://example.com/preview.png) ![Bad](javascript:alert(1))

        <img src="https://example.com/banner.png" alt="Banner" /> ![Local](file:///etc/passwd)

        Visit <a href="https://example.com/docs">the docs</a> and <strong>read carefully</strong>.

        > Important note

        ---

        - First item
          - Nested item
        - [x] Done task
        - [ ] Open task
        1. Ordered step

        ```lua
        # comment inside code
            local x = 1
        ```

        | Name | Status | Count |
        | :--- | :---: | ---: |
        | Chalk | Ready | 42 |

        <details>
        <summary>Changelog</summary>

        - Fixed bug

        </details>
        """

        let blocks = MarkdownParser.parse(markdown)

        XCTAssertEqual(blocks, [
            .heading(level: 1, text: "Mod Title"),
            .heading(level: 2, text: "HTML Subtitle"),
            .imageRow([
                MarkdownImage(
                    url: URL(string: "https://img.shields.io/badge/v1-green")!,
                    alt: "Badge",
                    linkURL: URL(string: "https://thunderstore.io")!
                ),
                MarkdownImage(
                    url: URL(string: "https://example.com/preview.png")!,
                    alt: "Preview",
                    linkURL: nil
                ),
            ]),
            .imageRow([
                MarkdownImage(
                    url: URL(string: "https://example.com/banner.png")!,
                    alt: "Banner",
                    linkURL: nil
                ),
            ]),
            .paragraph("Visit [the docs](https://example.com/docs) and **read carefully**."),
            .blockquote("Important note"),
            .horizontalRule,
            .list([
                MarkdownListItem(level: 0, marker: .bullet, text: "First item"),
                MarkdownListItem(level: 1, marker: .bullet, text: "Nested item"),
                MarkdownListItem(level: 0, marker: .task(checked: true), text: "Done task"),
                MarkdownListItem(level: 0, marker: .task(checked: false), text: "Open task"),
                MarkdownListItem(level: 0, marker: .ordered(1), text: "Ordered step"),
            ]),
            .codeBlock(language: "lua", code: "# comment inside code\n    local x = 1"),
            .table(
                headers: ["Name", "Status", "Count"],
                alignments: [.leading, .center, .trailing],
                rows: [["Chalk", "Ready", "42"]]
            ),
            .details(
                summary: "Changelog",
                blocks: [
                    .list([MarkdownListItem(level: 0, marker: .bullet, text: "Fixed bug")]),
                ]
            ),
        ])
    }

    @MainActor
    func testSessionImageCacheHitSkipsNetwork() async {
        let cache = SessionImageCache(session: URLSession(configuration: .ephemeral))
        let url = URL(string: "https://cache-test.invalid/icon.png")!
        let sampleImage = NSImage(size: NSSize(width: 1, height: 1))

        XCTAssertNil(cache.cachedImage(for: url))
        cache.store(sampleImage, for: url, cost: 4)

        XCTAssertTrue(cache.cachedImage(for: url) === sampleImage)
        let loaded = await cache.loadImage(for: url)
        XCTAssertTrue(loaded === sampleImage)

        cache.removeAll()
        XCTAssertNil(cache.cachedImage(for: url))
    }

    func testZipCentralDirectoryParsingAndWindowsBinaryDetection() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tartarus-compat-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        XCTAssertEqual(ModCompatibilityInspector.immediateClassification(for: "Hell2Modding-Hell2Modding"), .nativeProvided)
        XCTAssertEqual(ModCompatibilityInspector.immediateClassification(for: "ebkr-r2modman"), .managerNotNeeded)
        XCTAssertNil(ModCompatibilityInspector.immediateClassification(for: "Author-PureLua"))

        // Clean Lua-only zip
        let luaStage = tempRoot.appendingPathComponent("lua_stage/plugins", isDirectory: true)
        try fm.createDirectory(at: luaStage, withIntermediateDirectories: true)
        try "{\"name\":\"PureLua\",\"author\":\"Author\",\"version_number\":\"1.0.0\",\"dependencies\":[]}"
            .write(to: tempRoot.appendingPathComponent("lua_stage/manifest.json"), atomically: true, encoding: .utf8)
        try "return 1".write(to: luaStage.appendingPathComponent("main.lua"), atomically: true, encoding: .utf8)
        let luaZip = tempRoot.appendingPathComponent("PureLua.zip")
        let luaZipRes = try SystemCommand.run("/usr/bin/ditto", arguments: ["-c", "-k", tempRoot.appendingPathComponent("lua_stage").path, luaZip.path])
        XCTAssertEqual(luaZipRes.exitCode, 0)

        let luaTail = try Data(contentsOf: luaZip)
        let luaEntries = try XCTUnwrap(ModCompatibilityInspector.parseZipCentralDirectoryEntries(from: luaTail))
        XCTAssertEqual(ModCompatibilityInspector.classify(filePaths: luaEntries), .compatible)

        // Windows DLL zip
        let dllStage = tempRoot.appendingPathComponent("dll_stage/plugins", isDirectory: true)
        try fm.createDirectory(at: dllStage, withIntermediateDirectories: true)
        try "{\"name\":\"NativeMod\",\"author\":\"Author\",\"version_number\":\"1.0.0\",\"dependencies\":[]}"
            .write(to: tempRoot.appendingPathComponent("dll_stage/manifest.json"), atomically: true, encoding: .utf8)
        try "return 1".write(to: dllStage.appendingPathComponent("main.lua"), atomically: true, encoding: .utf8)
        try Data("MZ".utf8).write(to: dllStage.appendingPathComponent("helper.dll"))
        let dllZip = tempRoot.appendingPathComponent("NativeMod.zip")
        let dllZipRes = try SystemCommand.run("/usr/bin/ditto", arguments: ["-c", "-k", tempRoot.appendingPathComponent("dll_stage").path, dllZip.path])
        XCTAssertEqual(dllZipRes.exitCode, 0)

        let dllTail = try Data(contentsOf: dllZip)
        let dllEntries = try XCTUnwrap(ModCompatibilityInspector.parseZipCentralDirectoryEntries(from: dllTail))
        let dllCompat = ModCompatibilityInspector.classify(filePaths: dllEntries)
        guard case let .incompatibleWindows(files) = dllCompat else {
            return XCTFail("Expected incompatibleWindows, got \(dllCompat)")
        }
        XCTAssertTrue(files.contains { $0.hasSuffix("helper.dll") })

        // Install DLL zip via ProfileManager and check recorded windowsBinaries
        let manager = ProfileManager(baseDirectory: tempRoot.appendingPathComponent("manager", isDirectory: true))
        let profiles = try await manager.loadProfiles()
        let installedProfile = try await manager.installZip(dllZip, into: profiles[0].id, metadata: nil)
        let installedMod = try XCTUnwrap(installedProfile.mods.first)
        XCTAssertTrue(installedMod.detectedWindowsBinaries.contains { $0.hasSuffix("helper.dll") })

        // Legacy JSON without windowsBinaries decodes cleanly
        let legacyJSON = """
        {"id":"Author-OldMod","name":"OldMod","owner":"Author","version":"1.0.0","description":"","isEnabled":true,"dependencies":[],"installedAt":"2026-01-01T00:00:00Z","source":"thunderstore"}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let legacyDecoded = try decoder.decode(InstalledMod.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacyDecoded.detectedWindowsBinaries, [])
    }

    func testLogEntrySeverityClassification() {
        XCTAssertEqual(
            LogEntry(stream: .loader, message: "[Hell2Modding] Plugin runtime error (zerp-BoonOverflowFix): ...").severity,
            .error
        )
        XCTAssertEqual(
            LogEntry(stream: .loader, message: "[Hell2Modding] [Lua:ERROR] boom").severity,
            .error
        )
        XCTAssertEqual(
            LogEntry(stream: .loader, message: "[Hell2Modding] on_all_mods_loaded callback error: nil").severity,
            .error
        )
        XCTAssertEqual(
            LogEntry(stream: .stderr, message: "dyld failure").severity,
            .error
        )
        XCTAssertEqual(
            LogEntry(stream: .loader, message: "[Hell2Modding] [Lua:WARN] something").severity,
            .warning
        )
        XCTAssertEqual(
            LogEntry(stream: .loader, message: "[Hell2Modding] Loaded plugin: zerp-DreamDiveTweaks").severity,
            .normal
        )
        XCTAssertEqual(
            LogEntry(stream: .stderr, message: "[Hell2Modding] Loaded plugin: zerp-DreamDiveTweaks").severity,
            .normal
        )
        XCTAssertEqual(
            LogEntry(stream: .stderr, message: "[Hell2Modding] [Lua:ERROR] boom").severity,
            .error
        )
        XCTAssertEqual(
            LogEntry(stream: .stderr, message: "[Hell2Modding] [Lua:WARN] something").severity,
            .warning
        )
        XCTAssertEqual(
            LogEntry(stream: .stderr, message: "Setting breakpad minidump AppID = 1145350").severity,
            .normal
        )
        XCTAssertEqual(
            LogEntry(stream: .stderr, message: "SteamInternal_SetMinidumpSteamID: Caching Steam ID: 76561198000000000").severity,
            .normal
        )
        XCTAssertTrue(
            GameLauncher.shouldIgnorePipeLine("[Hell2Modding] Loaded plugin: Foo", stream: .stderr, tailingLoaderLog: true)
        )
        XCTAssertFalse(
            GameLauncher.shouldIgnorePipeLine("[Hell2Modding] Loaded plugin: Foo", stream: .stderr, tailingLoaderLog: false)
        )
        XCTAssertFalse(
            GameLauncher.shouldIgnorePipeLine("dyld failure", stream: .stderr, tailingLoaderLog: true)
        )
    }

    @MainActor
    func testPerformanceCachesAndErrorCountTracking() throws {
        let v1 = ThunderstoreVersion(
            uuid4: UUID().uuidString, name: "Demo", fullName: "Owner-Demo-1.0.0", versionNumber: "1.0.0",
            description: "First", downloadURL: "https://example.com/1.zip", downloads: 120, fileSize: 100,
            icon: "", dependencies: [], websiteURL: "", dateCreated: "2026-01-01T00:00:00Z"
        )
        let v2 = ThunderstoreVersion(
            uuid4: UUID().uuidString, name: "Demo", fullName: "Owner-Demo-1.1.0", versionNumber: "1.1.0",
            description: "Second", downloadURL: "https://example.com/2.zip", downloads: 80, fileSize: 100,
            icon: "", dependencies: [], websiteURL: "", dateCreated: "2026-01-02T00:00:00Z"
        )
        let pkg = ThunderstorePackage(
            uuid4: UUID().uuidString, name: "Demo", fullName: "Owner-Demo", owner: "Owner",
            packageURL: "https://thunderstore.io/c/hades-ii/p/Owner/Demo/", ratingScore: 5,
            categories: ["Mods"], isDeprecated: false, isPinned: false,
            dateUpdated: "2026-01-02T00:00:00Z", versions: [v2, v1]
        )
        XCTAssertEqual(pkg.totalDownloads, 200)

        let encoded = try JSONEncoder().encode(pkg)
        let decoded = try JSONDecoder().decode(ThunderstorePackage.self, from: encoded)
        XCTAssertEqual(decoded.totalDownloads, 200)

        let mdCache = MarkdownRenderCache.shared
        mdCache.removeAll()
        let sampleMD = "# Heading\n\nSome **bold** text.\n\n- One\n- Two"
        let firstBlocks = mdCache.blocks(for: sampleMD)
        let cachedBlocks = mdCache.blocks(for: sampleMD)
        XCTAssertEqual(firstBlocks, MarkdownParser.parse(sampleMD))
        XCTAssertEqual(cachedBlocks, firstBlocks)

        let store = AppStore()
        XCTAssertEqual(store.errorLogCount, 0)
        store.appendLog(LogEntry(stream: .loader, message: "[Hell2Modding] Loaded plugin"))
        store.appendLog(LogEntry(stream: .loader, message: "[Hell2Modding] [Lua:WARN] minor"))
        store.appendLog(LogEntry(stream: .loader, message: "[Hell2Modding] Plugin runtime error (test): boom"))
        store.appendLog(LogEntry(stream: .stderr, message: "dyld error"))
        XCTAssertEqual(store.errorLogCount, 2)

        for idx in 0..<2_000 {
            store.appendLog(LogEntry(stream: .stdout, message: "line \(idx)"))
        }
        XCTAssertEqual(store.logs.count, 2_000)
        XCTAssertEqual(store.errorLogCount, 0)

        store.appendLog(LogEntry(stream: .stderr, message: "late error"))
        XCTAssertEqual(store.errorLogCount, 1)
        store.clearLogs()
        XCTAssertEqual(store.errorLogCount, 0)
    }

    func testModVersionComparison() {
        XCTAssertTrue(ModUpdate.isNewerVersion("1.2.0", than: "1.1.9"))
        XCTAssertTrue(ModUpdate.isNewerVersion("1.10.0", than: "1.2.0"))
        XCTAssertTrue(ModUpdate.isNewerVersion("2.0.0", than: "1.9.9"))
        XCTAssertFalse(ModUpdate.isNewerVersion("1.0.0", than: "2.0.0"))
        XCTAssertFalse(ModUpdate.isNewerVersion("1.2.0", than: "1.2.0"))

        XCTAssertFalse(ModUpdate.isNewerVersion("v1.2.0", than: "1.2.0"))
        XCTAssertTrue(ModUpdate.isNewerVersion("v1.2.1", than: "1.2.0"))

        XCTAssertFalse(ModUpdate.isNewerVersion("1.2", than: "1.2.0"))
        XCTAssertTrue(ModUpdate.isNewerVersion("1.2.1", than: "1.2"))

        XCTAssertTrue(ModUpdate.isNewerVersion("1.0.0", than: "1.0.0-beta.1"))
        XCTAssertFalse(ModUpdate.isNewerVersion("1.0.0-beta.1", than: "1.0.0"))
        XCTAssertTrue(ModUpdate.isNewerVersion("1.0.0-beta.10", than: "1.0.0-beta.2"))
    }

    @MainActor
    func testAvailableUpdatesDetection() {
        let now = Date()
        let outdated = InstalledMod(
            id: "owner-OutdatedMod",
            name: "OutdatedMod",
            owner: "Owner",
            version: "1.0.0",
            description: "",
            isEnabled: true,
            dependencies: [],
            installedAt: now,
            source: .thunderstore
        )
        let current = InstalledMod(
            id: "Owner-CurrentMod",
            name: "CurrentMod",
            owner: "Owner",
            version: "2.1.0",
            description: "",
            isEnabled: true,
            dependencies: [],
            installedAt: now,
            source: .thunderstore
        )
        let ahead = InstalledMod(
            id: "Owner-AheadMod",
            name: "AheadMod",
            owner: "Owner",
            version: "3.0.0",
            description: "",
            isEnabled: true,
            dependencies: [],
            installedAt: now,
            source: .thunderstore
        )
        let localMod = InstalledMod(
            id: "Owner-LocalSameID",
            name: "LocalSameID",
            owner: "Owner",
            version: "1.0.0",
            description: "",
            isEnabled: true,
            dependencies: [],
            installedAt: now,
            source: .localZip
        )
        let deprecated = InstalledMod(
            id: "Owner-DeprecatedMod",
            name: "DeprecatedMod",
            owner: "Owner",
            version: "1.0.0",
            description: "",
            isEnabled: true,
            dependencies: [],
            installedAt: now,
            source: .thunderstore
        )

        let deprecatedVer = ThunderstoreVersion(
            uuid4: UUID().uuidString, name: "DeprecatedMod", fullName: "Owner-DeprecatedMod-2.0.0",
            versionNumber: "2.0.0", description: "Test", downloadURL: "https://example.com/dep.zip",
            downloads: 10, fileSize: 100, icon: "", dependencies: [], websiteURL: "", dateCreated: "2026-01-01T00:00:00Z"
        )
        let deprecatedPkg = ThunderstorePackage(
            uuid4: UUID().uuidString, name: "DeprecatedMod", fullName: "Owner-DeprecatedMod", owner: "Owner",
            packageURL: "https://thunderstore.io/c/hades-ii/p/Owner/DeprecatedMod/", ratingScore: 1,
            categories: [], isDeprecated: true, isPinned: false,
            dateUpdated: "2026-01-01T00:00:00Z", versions: [deprecatedVer]
        )

        let catalog = [
            makePackage(owner: "Owner", name: "OutdatedMod", version: "1.2.0", deps: []),
            makePackage(owner: "Owner", name: "CurrentMod", version: "2.1.0", deps: []),
            makePackage(owner: "Owner", name: "AheadMod", version: "2.5.0", deps: []),
            makePackage(owner: "Owner", name: "LocalSameID", version: "2.0.0", deps: []),
            deprecatedPkg,
        ]

        let profile = ModProfile(
            id: UUID(),
            name: "Default",
            createdAt: now,
            mods: [outdated, current, ahead, localMod, deprecated]
        )

        let updates = AppStore.availableUpdates(for: profile, catalog: catalog)
        XCTAssertEqual(updates.count, 1)
        XCTAssertEqual(updates.first?.id, "owner-OutdatedMod")
        XCTAssertEqual(updates.first?.currentVersion, "1.0.0")
        XCTAssertEqual(updates.first?.latestVersion, "1.2.0")
    }

    func testModUpdatePreservesDisabledStateAndConfig() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tartarus-update-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let manager = ProfileManager(baseDirectory: tempRoot)
        let initial = try await manager.loadProfiles()
        let profileID = initial[0].id
        let profileDir = try await manager.profileDirectory(for: profileID)

        func buildModZip(version: String, configValue: String, zipName: String) throws -> URL {
            let stage = tempRoot.appendingPathComponent("stage-\(version)", isDirectory: true)
            let plugins = stage.appendingPathComponent("plugins", isDirectory: true)
            let config = stage.appendingPathComponent("config", isDirectory: true)
            try fm.createDirectory(at: plugins, withIntermediateDirectories: true)
            try fm.createDirectory(at: config, withIntermediateDirectories: true)
            try "return '\(version)'".write(to: plugins.appendingPathComponent("main.lua"), atomically: true, encoding: .utf8)
            try configValue.write(to: config.appendingPathComponent("Tester-Updatable.toml"), atomically: true, encoding: .utf8)
            let zipURL = tempRoot.appendingPathComponent(zipName)
            let res = try SystemCommand.run("/usr/bin/ditto", arguments: ["-c", "-k", stage.path, zipURL.path])
            XCTAssertEqual(res.exitCode, 0)
            return zipURL
        }

        let v1Zip = try buildModZip(version: "1.0.0", configValue: "default = true\n", zipName: "v1.zip")
        let v1Meta = InstalledMod(
            id: "Tester-Updatable", name: "Updatable", owner: "Tester", version: "1.0.0",
            description: "v1", isEnabled: true, dependencies: [], installedAt: Date(), source: .thunderstore
        )
        _ = try await manager.installZip(v1Zip, into: profileID, metadata: v1Meta)
        _ = try await manager.setModEnabled("Tester-Updatable", enabled: false, in: profileID)

        let userConfigURL = profileDir.appendingPathComponent("config/Tester-Updatable.toml")
        try "user_custom = 99\n".write(to: userConfigURL, atomically: true, encoding: .utf8)

        let v2Zip = try buildModZip(version: "2.0.0", configValue: "default = false\n", zipName: "v2.zip")
        let v2Meta = InstalledMod(
            id: "Tester-Updatable", name: "Updatable", owner: "Tester", version: "2.0.0",
            description: "v2", isEnabled: false, dependencies: [], installedAt: Date(), source: .thunderstore
        )
        let afterUpdate = try await manager.installZip(v2Zip, into: profileID, metadata: v2Meta)

        XCTAssertEqual(afterUpdate.mods.count, 1)
        XCTAssertEqual(afterUpdate.mods[0].version, "2.0.0")
        XCTAssertFalse(afterUpdate.mods[0].isEnabled)
        XCTAssertFalse(fm.fileExists(atPath: profileDir.appendingPathComponent("plugins/Tester-Updatable").path))
        XCTAssertTrue(fm.fileExists(atPath: profileDir.appendingPathComponent("plugins_disabled/Tester-Updatable/main.lua").path))
        XCTAssertEqual(try String(contentsOf: profileDir.appendingPathComponent("plugins_disabled/Tester-Updatable/main.lua"), encoding: .utf8), "return '2.0.0'")
        XCTAssertEqual(try String(contentsOf: userConfigURL, encoding: .utf8), "user_custom = 99\n")
    }

    @MainActor
    func testGlassSegmentedPickerClickAndDragGeometry() {
        let width: CGFloat = 80

        XCTAssertEqual(GlassSegmentedPicker<LaunchMode>.clampedOffset(-24, segmentWidth: width, count: 2), 0)
        XCTAssertEqual(GlassSegmentedPicker<LaunchMode>.clampedOffset(42, segmentWidth: width, count: 2), 42)
        XCTAssertEqual(GlassSegmentedPicker<LaunchMode>.clampedOffset(140, segmentWidth: width, count: 2), 80)

        XCTAssertEqual(GlassSegmentedPicker<LaunchMode>.segmentIndex(forLocationX: -10, segmentWidth: width, count: 2), 0)
        XCTAssertEqual(GlassSegmentedPicker<LaunchMode>.segmentIndex(forLocationX: 35, segmentWidth: width, count: 2), 0)
        XCTAssertEqual(GlassSegmentedPicker<LaunchMode>.segmentIndex(forLocationX: 95, segmentWidth: width, count: 2), 1)
        XCTAssertEqual(GlassSegmentedPicker<LaunchMode>.segmentIndex(forLocationX: 250, segmentWidth: width, count: 2), 1)

        XCTAssertEqual(GlassSegmentedPicker<LaunchMode>.snappedIndex(forOffset: 20, segmentWidth: width, count: 2), 0)
        XCTAssertEqual(GlassSegmentedPicker<LaunchMode>.snappedIndex(forOffset: 41, segmentWidth: width, count: 2), 1)
        XCTAssertEqual(GlassSegmentedPicker<LaunchMode>.snappedIndex(forOffset: 79, segmentWidth: width, count: 2), 1)
    }

    @MainActor
    func testLaunchDockDefaultExpandedState() {
        for destination in SidebarDestination.allCases {
            XCTAssertFalse(LaunchDockView.defaultExpandedState(for: destination))
        }
    }

    func testSecurityPathSanitizationAndContainment() throws {
        XCTAssertEqual(ProfileManager.sanitizePathComponent(".."), "Unnamed")
        XCTAssertEqual(ProfileManager.sanitizePathComponent("."), "Unnamed")
        XCTAssertEqual(ProfileManager.sanitizePathComponent(".hidden"), "hidden")
        XCTAssertEqual(ProfileManager.sanitizePathComponent("../../etc/passwd"), "etc-passwd")
        XCTAssertEqual(ProfileManager.sanitizePathComponent("a/b\\c:d\0"), "a-b-c-d")
        XCTAssertEqual(ProfileManager.sanitizePathComponent(String(repeating: "x", count: 300)).count, 128)

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tartarus-sec-path-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let nested = root.appendingPathComponent("plugins/ValidMod", isDirectory: true)
        XCTAssertNoThrow(try ProfileManager.assertContained(nested, inside: root))
        XCTAssertThrowsError(try ProfileManager.assertContained(root, inside: root))
        XCTAssertThrowsError(try ProfileManager.assertContained(root.deletingLastPathComponent(), inside: root))

        let outside = fm.temporaryDirectory.appendingPathComponent("tartarus-outside-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: outside) }

        let symlink = root.appendingPathComponent("escape")
        try fm.createSymbolicLink(at: symlink, withDestinationURL: outside)
        XCTAssertThrowsError(try ProfileManager.assertContained(symlink.appendingPathComponent("file.lua"), inside: root))
    }

    func testSecurityZipSlipAndSymlinkRejection() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tartarus-sec-zip-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let manager = ProfileManager(baseDirectory: tempRoot)
        let profiles = try await manager.loadProfiles()
        let profileID = try XCTUnwrap(profiles.first?.id)
        let profileDir = try await manager.profileDirectory(for: profileID)

        // 1. Zip archive with ../ path traversal entry.
        let slipZip = tempRoot.appendingPathComponent("slip.zip")
        let makeSlip = try SystemCommand.run(
            "/usr/bin/python3",
            arguments: [
                "-c",
                "import zipfile, sys; z = zipfile.ZipFile(sys.argv[1], 'w'); z.writestr('../evil.txt', 'pwn'); z.close()",
                slipZip.path,
            ]
        )
        XCTAssertEqual(makeSlip.exitCode, 0)

        do {
            _ = try await manager.installZip(slipZip, into: profileID, metadata: nil)
            XCTFail("Expected unsafeArchive error for zip-slip archive")
        } catch let error as ProfileManagerError {
            guard case .unsafeArchive = error else {
                return XCTFail("Unexpected ProfileManagerError: \(error)")
            }
        }
        XCTAssertFalse(fm.fileExists(atPath: tempRoot.appendingPathComponent("evil.txt").path))

        // 2. Zip archive containing a symlink entry.
        let stage = tempRoot.appendingPathComponent("symstage", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: stage.appendingPathComponent("link.txt").path, withDestinationPath: "/etc/hosts")
        let symlinkZip = tempRoot.appendingPathComponent("symlink.zip")
        let makeSym = try SystemCommand.run(
            "/usr/bin/zip",
            arguments: ["--symlinks", "-rq", symlinkZip.path, stage.path]
        )
        XCTAssertEqual(makeSym.exitCode, 0)

        do {
            _ = try await manager.installZip(symlinkZip, into: profileID, metadata: nil)
            XCTFail("Expected unsafeArchive error for symlink archive")
        } catch let error as ProfileManagerError {
            guard case .unsafeArchive = error else {
                return XCTFail("Unexpected ProfileManagerError: \(error)")
            }
        }
        let installedPlugins = try fm.contentsOfDirectory(atPath: profileDir.appendingPathComponent("plugins").path)
        XCTAssertTrue(installedPlugins.isEmpty)

        XCTAssertThrowsError(try ProfileManager.validateZipEntryNames(["C:\\Windows\\system32\\cmd.exe"]))
        XCTAssertThrowsError(try ProfileManager.validateZipEntryNames(["/abs/path.lua"]))
        XCTAssertThrowsError(try ProfileManager.validateZipEntryNames(Array(repeating: "a.lua", count: 50_001)))
    }

    func testSecurityURLAllowlistAndImageGuard() throws {
        XCTAssertNotNil(ThunderstoreAPI.validatedDownloadURL(from: "https://thunderstore.io/package/download/Owner/Mod/1.0.0/"))
        XCTAssertNotNil(ThunderstoreAPI.validatedDownloadURL(from: "https://gcdn.thunderstore.io/live/repository/packages/Mod-1.0.0.zip"))
        XCTAssertNil(ThunderstoreAPI.validatedDownloadURL(from: "http://thunderstore.io/mod.zip"))
        XCTAssertNil(ThunderstoreAPI.validatedDownloadURL(from: "file:///etc/passwd"))
        XCTAssertNil(ThunderstoreAPI.validatedDownloadURL(from: "https://evil.com/mod.zip"))
        XCTAssertNil(ThunderstoreAPI.validatedDownloadURL(from: "https://thunderstore.io.evil.com/mod.zip"))

        XCTAssertTrue(SessionImageCache.isAllowedImageURL(try XCTUnwrap(URL(string: "https://example.com/icon.png"))))
        XCTAssertTrue(SessionImageCache.isAllowedImageURL(try XCTUnwrap(URL(string: "http://example.com/icon.png"))))
        XCTAssertFalse(SessionImageCache.isAllowedImageURL(try XCTUnwrap(URL(string: "file:///etc/hosts"))))
        XCTAssertFalse(SessionImageCache.isAllowedImageURL(try XCTUnwrap(URL(string: "javascript:alert(1)"))))
    }

    func testStressSystemCommandLargeConcurrentPipes() throws {
        let script = "import sys; sys.stdout.write('A' * 262144); sys.stdout.flush(); sys.stderr.write('B' * 262144); sys.stderr.flush()"
        let result = try SystemCommand.run("/usr/bin/python3", arguments: ["-c", script])
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout.count, 262_144)
        XCTAssertEqual(result.stderr.count, 262_144)
    }

    func testSecurityBinaryPatcherValidation() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tartarus-sec-bin-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let textFile = tempRoot.appendingPathComponent("not-macho.txt")
        try "hello world".write(to: textFile, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try BinaryPatcher.validateMachOExecutable(at: textFile))

        let machoFile = tempRoot.appendingPathComponent("valid-macho")
        try Data([0xCF, 0xFA, 0xED, 0xFE, 0x00, 0x00, 0x00, 0x00]).write(to: machoFile)
        XCTAssertNoThrow(try BinaryPatcher.validateMachOExecutable(at: machoFile))

        let linkFile = tempRoot.appendingPathComponent("symlink-macho")
        try fm.createSymbolicLink(at: linkFile, withDestinationURL: machoFile)
        XCTAssertThrowsError(try BinaryPatcher.validateMachOExecutable(at: linkFile))
    }

    func testStressMarkdownDeepNestingAndLargeDocument() {
        let deepOpen = String(repeating: "<details><summary>Layer</summary>\n", count: 100)
        let deepClose = String(repeating: "</details>\n", count: 100)
        let deepBlocks = MarkdownParser.parse(deepOpen + "Inner text\n" + deepClose)
        XCTAssertFalse(deepBlocks.isEmpty)

        let line = "# Section Heading\n\nParagraph text with [link](https://thunderstore.io) and **bold**.\n\n"
        let repeatCount = (350_000 / line.count) + 1
        let largeDoc = String(repeating: line, count: repeatCount)
        let largeBlocks = MarkdownParser.parse(largeDoc)
        XCTAssertFalse(largeBlocks.isEmpty)
    }

    @MainActor
    func testStressLogBufferAndLargeDependencyGraph() {
        let store = AppStore()
        for idx in 0 ..< 5_000 {
            if idx % 2 == 0 {
                store.appendLog(LogEntry(stream: .stderr, message: "real failure \(idx)"))
            } else {
                store.appendLog(LogEntry(stream: .loader, message: "[Hell2Modding] info \(idx)"))
            }
        }
        XCTAssertEqual(store.logs.count, 2_000)
        XCTAssertEqual(store.errorLogCount, 1_000)

        var packages: [ThunderstorePackage] = []
        for idx in 0 ..< 100 {
            var deps: [String] = []
            if idx > 0 {
                deps.append("Owner-Pkg\(idx - 1)-1.0.0")
            }
            if idx == 0 {
                deps.append("Owner-Pkg99-1.0.0")
            }
            packages.append(makePackage(owner: "Owner", name: "Pkg\(idx)", version: "1.0.0", deps: deps))
        }

        let resolved = ThunderstoreAPI.resolveDependencies(for: packages[99], catalog: packages)
        XCTAssertEqual(resolved.count, 100)
        XCTAssertEqual(resolved.first?.package.fullName, "Owner-Pkg0")
        XCTAssertEqual(resolved.last?.package.fullName, "Owner-Pkg99")
    }

    func testSteamLocalConfigUpsertAndAutoConfigure() async throws {
        let option = "\"/Users/test/Library/Application Support/TartarusManager/steam-launch.sh\" %command%"

        let noOptionVDF = """
        "UserLocalConfigStore"
        {
        \t"Software"
        \t{
        \t\t"Valve"
        \t\t{
        \t\t\t"Steam"
        \t\t\t{
        \t\t\t\t"apps"
        \t\t\t\t{
        \t\t\t\t\t"1145350"
        \t\t\t\t\t{
        \t\t\t\t\t\t"cloud"
        \t\t\t\t\t\t{
        \t\t\t\t\t\t\t"last_sync_state"\t\t"synchronized"
        \t\t\t\t\t\t}
        \t\t\t\t\t\t"LastPlayed"\t\t"1700000000"
        \t\t\t\t\t}
        \t\t\t\t}
        \t\t\t}
        \t\t}
        \t}
        }
        """

        let inserted = try XCTUnwrap(GameLauncher.upsertLaunchOption(in: noOptionVDF, option: option))
        XCTAssertTrue(GameLauncher.localConfigContainsWrapper(inserted))
        XCTAssertEqual(GameLauncher.upsertLaunchOption(in: inserted, option: option), inserted)

        let existingOtherVDF = """
        "UserLocalConfigStore"
        {
        \t"apps"
        \t{
        \t\t"1030300"
        \t\t{
        \t\t\t"LaunchOptions"\t\t"keep-this"
        \t\t}
        \t\t"1145350"
        \t\t{
        \t\t\t"LaunchOptions"\t\t"WINEDLLOVERRIDES=foo %command%"
        \t\t}
        \t}
        }
        """
        let replaced = try XCTUnwrap(GameLauncher.upsertLaunchOption(in: existingOtherVDF, option: option))
        XCTAssertTrue(GameLauncher.localConfigContainsWrapper(replaced))
        XCTAssertTrue(replaced.contains("\"LaunchOptions\"\t\t\"keep-this\""))
        XCTAssertFalse(replaced.contains("WINEDLLOVERRIDES=foo"))

        XCTAssertNil(GameLauncher.upsertLaunchOption(in: "\"UserLocalConfigStore\"\n{\n\t\"apps\"\n\t{\n\t}\n}", option: option))

        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tartarus-steam-cfg-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let steamDir = tempRoot.appendingPathComponent("Steam", isDirectory: true)
        let configDir = steamDir.appendingPathComponent("userdata/12345/config", isDirectory: true)
        let supportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)

        let configURL = configDir.appendingPathComponent("localconfig.vdf")
        try noOptionVDF.write(to: configURL, atomically: true, encoding: .utf8)

        XCTAssertFalse(GameLauncher.isSteamLaunchOptionConfigured(steamDirectory: steamDir))
        let count = try await GameLauncher.configureSteamLaunchOption(
            steamDirectory: steamDir,
            baseDirectory: supportDir,
            allowWhenSteamRunning: true
        )
        XCTAssertEqual(count, 1)
        XCTAssertTrue(GameLauncher.isSteamLaunchOptionConfigured(steamDirectory: steamDir))
        XCTAssertTrue(fm.fileExists(atPath: configDir.appendingPathComponent("localconfig.vdf.tartarus.bak").path))
        XCTAssertTrue(fm.fileExists(atPath: GameLauncher.steamWrapperURL(in: supportDir).path))
    }

    func testShouldPresentInitialSetupPolicy() {
        XCTAssertFalse(
            AppStore.shouldPresentInitialSetup(
                hasCompletedInitialSetup: true,
                gameFound: false,
                isInjectionReady: false,
                isSteamLaunchOptionConfigured: false
            )
        )
        XCTAssertFalse(
            AppStore.shouldPresentInitialSetup(
                hasCompletedInitialSetup: false,
                gameFound: true,
                isInjectionReady: true,
                isSteamLaunchOptionConfigured: true
            )
        )
        XCTAssertTrue(
            AppStore.shouldPresentInitialSetup(
                hasCompletedInitialSetup: false,
                gameFound: false,
                isInjectionReady: true,
                isSteamLaunchOptionConfigured: true
            )
        )
        XCTAssertTrue(
            AppStore.shouldPresentInitialSetup(
                hasCompletedInitialSetup: false,
                gameFound: true,
                isInjectionReady: false,
                isSteamLaunchOptionConfigured: true
            )
        )
        XCTAssertTrue(
            AppStore.shouldPresentInitialSetup(
                hasCompletedInitialSetup: false,
                gameFound: true,
                isInjectionReady: true,
                isSteamLaunchOptionConfigured: false
            )
        )
    }

    func testSharedStoreClonesAcrossProfilesAndIsolatesMutations() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tartarus-store-clone-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let manager = ProfileManager(baseDirectory: tempRoot)
        let initial = try await manager.loadProfiles()
        let profileA = try XCTUnwrap(initial.first)
        let profileADir = try await manager.profileDirectory(for: profileA.id)

        let zipURL = try makeTestModZip(
            in: tempRoot,
            owner: "Tester",
            name: "SharedMod",
            version: "1.0.0",
            luaBody: "return 'v1'",
            dataPayload: Data("ORIGINAL_DATA".utf8),
            configBody: "enabled = true\n"
        )

        let installedA = try await manager.installZip(zipURL, into: profileA.id, metadata: nil)
        XCTAssertEqual(installedA.mods.count, 1)

        let hasStored = await manager.hasStoredMod(id: "Tester-SharedMod", version: "1.0.0")
        XCTAssertTrue(hasStored)
        let storedList = try await manager.listStoredMods()
        XCTAssertEqual(storedList.map(\.id), ["tester-sharedmod@1.0.0"])

        // Mutate Profile A's config and plugins_data; Profile B must receive clean original payloads.
        let profileAConfig = profileADir.appendingPathComponent("config/SharedMod.toml")
        let profileAData = profileADir.appendingPathComponent("plugins_data/Tester-SharedMod/asset.pkg")
        try "enabled = false\n".write(to: profileAConfig, atomically: true, encoding: .utf8)
        try Data("MUTATED_DATA".utf8).write(to: profileAData)

        let profileB = try await manager.createProfile(name: "Speedrun")
        let profileBDir = try await manager.profileDirectory(for: profileB.id)
        let installedB = try await manager.installStoredMod(id: "Tester-SharedMod", version: "1.0.0", into: profileB.id)
        XCTAssertEqual(installedB.mods.map(\.id), ["Tester-SharedMod"])

        XCTAssertEqual(
            try String(contentsOf: profileBDir.appendingPathComponent("plugins/Tester-SharedMod/main.lua"), encoding: .utf8),
            "return 'v1'"
        )
        XCTAssertEqual(
            try Data(contentsOf: profileBDir.appendingPathComponent("plugins_data/Tester-SharedMod/asset.pkg")),
            Data("ORIGINAL_DATA".utf8)
        )
        XCTAssertEqual(
            try String(contentsOf: profileBDir.appendingPathComponent("config/SharedMod.toml"), encoding: .utf8),
            "enabled = true\n"
        )

        // Profile A's edits remain untouched.
        XCTAssertEqual(try String(contentsOf: profileAConfig, encoding: .utf8), "enabled = false\n")
        XCTAssertEqual(try Data(contentsOf: profileAData), Data("MUTATED_DATA".utf8))
    }

    func testSharedStorePrunesUnreferencedVersionsOnRemoveUpgradeAndDelete() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tartarus-store-prune-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let manager = ProfileManager(baseDirectory: tempRoot)
        let initialProfiles = try await manager.loadProfiles()
        let profileA = try XCTUnwrap(initialProfiles.first)
        let profileB = try await manager.createProfile(name: "Alt")

        let zipV1 = try makeTestModZip(
            in: tempRoot,
            owner: "Tester",
            name: "ModA",
            version: "1.0.0",
            luaBody: "return 1"
        )
        let zipV2 = try makeTestModZip(
            in: tempRoot,
            owner: "Tester",
            name: "ModA",
            version: "2.0.0",
            luaBody: "return 2"
        )

        _ = try await manager.installZip(zipV1, into: profileA.id, metadata: nil)
        _ = try await manager.installStoredMod(id: "Tester-ModA", version: "1.0.0", into: profileB.id)

        // Removing from Profile A keeps v1.0.0 because Profile B still references it.
        _ = try await manager.removeMod("Tester-ModA", from: profileA.id)
        let keptAfterRemove = await manager.hasStoredMod(id: "Tester-ModA", version: "1.0.0")
        XCTAssertTrue(keptAfterRemove)

        // Upgrading Profile B to v2.0.0 prunes v1.0.0 and stores v2.0.0.
        _ = try await manager.installZip(zipV2, into: profileB.id, metadata: nil)
        let hasV1AfterUpgrade = await manager.hasStoredMod(id: "Tester-ModA", version: "1.0.0")
        let hasV2AfterUpgrade = await manager.hasStoredMod(id: "Tester-ModA", version: "2.0.0")
        XCTAssertFalse(hasV1AfterUpgrade)
        XCTAssertTrue(hasV2AfterUpgrade)

        // Deleting Profile B leaves v2.0.0 unreferenced and prunes it.
        try await manager.deleteProfile(id: profileB.id)
        let hasV2AfterDelete = await manager.hasStoredMod(id: "Tester-ModA", version: "2.0.0")
        XCTAssertFalse(hasV2AfterDelete)
    }

    func testSharedStoreBackfillsLegacyProfiles() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tartarus-store-backfill-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let defaultDir = tempRoot.appendingPathComponent("Profiles/Default", isDirectory: true)
        let pluginsDir = defaultDir.appendingPathComponent("plugins/Legacy-Mod", isDirectory: true)
        let dataDir = defaultDir.appendingPathComponent("plugins_data/Legacy-Mod", isDirectory: true)
        let configDir = defaultDir.appendingPathComponent("config", isDirectory: true)
        let disabledDir = defaultDir.appendingPathComponent("plugins_disabled", isDirectory: true)
        for dir in [pluginsDir, dataDir, configDir, disabledDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        try "return 'legacy'".write(to: pluginsDir.appendingPathComponent("main.lua"), atomically: true, encoding: .utf8)
        try Data("BIN".utf8).write(to: dataDir.appendingPathComponent("data.bin"))

        let legacyMod = InstalledMod(
            id: "Legacy-Mod",
            name: "Mod",
            owner: "Legacy",
            version: "1.0.0",
            description: "Old install",
            isEnabled: true,
            dependencies: [],
            installedAt: Date(timeIntervalSince1970: 1_700_000_000),
            source: .thunderstore
        )
        let legacyProfile = ModProfile(
            id: UUID(),
            name: "Default",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            mods: [legacyMod]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let profileData = try encoder.encode(legacyProfile)
        try profileData.write(to: defaultDir.appendingPathComponent("profile.json"), options: .atomic)

        let manager = ProfileManager(baseDirectory: tempRoot)
        let stored = try await manager.listStoredMods()
        XCTAssertEqual(stored.map(\.id), ["legacy-mod@1.0.0"])

        let profileB = try await manager.createProfile(name: "Fresh")
        let profileBDir = try await manager.profileDirectory(for: profileB.id)
        let installedB = try await manager.installStoredMod(id: "Legacy-Mod", version: "1.0.0", into: profileB.id)
        XCTAssertEqual(installedB.mods.map(\.id), ["Legacy-Mod"])
        XCTAssertEqual(
            try String(contentsOf: profileBDir.appendingPathComponent("plugins/Legacy-Mod/main.lua"), encoding: .utf8),
            "return 'legacy'"
        )
        XCTAssertEqual(
            try Data(contentsOf: profileBDir.appendingPathComponent("plugins_data/Legacy-Mod/data.bin")),
            Data("BIN".utf8)
        )
    }

    func testStoreFolderNameSanitization() {
        let unsafe = ProfileManager.storeFolderName(modID: "../Evil/Mod:Name", version: "../../1.2.3")
        XCTAssertFalse(unsafe.contains("/"))
        XCTAssertFalse(unsafe.contains(".."))
        XCTAssertFalse(unsafe.contains(":"))
        XCTAssertTrue(unsafe.hasSuffix("@1.2.3"))

        let longID = String(repeating: "A", count: 200)
        let capped = ProfileManager.storeFolderName(modID: longID, version: "12.34.56")
        XCTAssertLessThanOrEqual(capped.count, 128)
        XCTAssertTrue(capped.hasSuffix("@12.34.56"))
    }

    private func makeTestModZip(
        in root: URL,
        owner: String,
        name: String,
        version: String,
        luaBody: String,
        dataPayload: Data? = nil,
        configBody: String? = nil
    ) throws -> URL {
        let fm = FileManager.default
        let staging = root.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        let pluginsDir = staging.appendingPathComponent("plugins", isDirectory: true)
        try fm.createDirectory(at: pluginsDir, withIntermediateDirectories: true)

        let manifestJSON = """
        {"name": "\(name)", "author": "\(owner)", "version_number": "\(version)", "description": "Test mod", "dependencies": []}
        """
        try manifestJSON.write(to: staging.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try luaBody.write(to: pluginsDir.appendingPathComponent("main.lua"), atomically: true, encoding: .utf8)

        if let dataPayload {
            let dataDir = staging.appendingPathComponent("plugins_data", isDirectory: true)
            try fm.createDirectory(at: dataDir, withIntermediateDirectories: true)
            try dataPayload.write(to: dataDir.appendingPathComponent("asset.pkg"))
        }

        if let configBody {
            let cfgDir = staging.appendingPathComponent("config", isDirectory: true)
            try fm.createDirectory(at: cfgDir, withIntermediateDirectories: true)
            try configBody.write(to: cfgDir.appendingPathComponent("\(name).toml"), atomically: true, encoding: .utf8)
        }

        let zipURL = root.appendingPathComponent("\(owner)-\(name)-\(version).zip")
        let result = try SystemCommand.run("/usr/bin/ditto", arguments: ["-c", "-k", staging.path, zipURL.path])
        XCTAssertEqual(result.exitCode, 0)
        return zipURL
    }

    private func makePackage(owner: String, name: String, version: String, deps: [String]) -> ThunderstorePackage {
        let fullName = "\(owner)-\(name)"
        let ver = ThunderstoreVersion(
            uuid4: UUID().uuidString,
            name: name,
            fullName: "\(fullName)-\(version)",
            versionNumber: version,
            description: "Test",
            downloadURL: "https://example.com/\(fullName).zip",
            downloads: 100,
            fileSize: 1024,
            icon: "",
            dependencies: deps,
            websiteURL: "",
            dateCreated: "2026-01-01T00:00:00Z"
        )
        return ThunderstorePackage(
            uuid4: UUID().uuidString,
            name: name,
            fullName: fullName,
            owner: owner,
            packageURL: "https://thunderstore.io/c/hades-ii/p/\(owner)/\(name)/",
            ratingScore: 1,
            categories: [],
            isDeprecated: false,
            isPinned: false,
            dateUpdated: "2026-01-01T00:00:00Z",
            versions: [ver]
        )
    }

    func testTartarusFlameShapeBoundsMatchLogoSVG() {
        let path = TartarusFlameShape().path(in: CGRect(x: 0, y: 0, width: 240, height: 240))
        let bounds = path.boundingRect

        XCTAssertEqual(bounds.minX, 50.0, accuracy: 3.0)
        XCTAssertEqual(bounds.maxX, 190.0, accuracy: 3.0)
        XCTAssertEqual(bounds.minY, 30.0, accuracy: 3.0)
        XCTAssertEqual(bounds.maxY, 220.0, accuracy: 3.0)
    }

    func testStartupAnimationTimingAndFadeAway() {
        let duration = StartupAnimationMath.ignitionDuration
        XCTAssertGreaterThanOrEqual(duration, 1.4)
        XCTAssertLessThanOrEqual(duration, 1.8)

        let startOpacity = StartupAnimationMath.backdropOpacity(at: 0.0, duration: duration)
        let midOpacity = StartupAnimationMath.backdropOpacity(at: duration * 0.4, duration: duration)
        let endOpacity = StartupAnimationMath.backdropOpacity(at: duration, duration: duration)

        XCTAssertEqual(startOpacity, 1.0, accuracy: 0.001)
        XCTAssertEqual(midOpacity, 1.0, accuracy: 0.001)
        XCTAssertEqual(endOpacity, 0.0, accuracy: 0.001)
        XCTAssertFalse(endOpacity.isNaN)

        let embers = StartupAnimationMath.emberParticles()
        XCTAssertFalse(embers.isEmpty)
        XCTAssertTrue(embers.allSatisfy { !$0.verticalDrift.isNaN && $0.life > 0 && $0.radius > 0 })
    }

    func testHomeOutlineArrivalTraceLifecycle() {
        let dur = StartupAnimationMath.homeOutlineDuration
        let atStart = StartupAnimationMath.outlineTraceTrim(at: 0.0, duration: dur)
        XCTAssertEqual(atStart.start, 0.0, accuracy: 0.001)
        XCTAssertEqual(atStart.end, 0.0, accuracy: 0.001)
        XCTAssertEqual(atStart.opacity, 0.0, accuracy: 0.001)

        let atMid = StartupAnimationMath.outlineTraceTrim(at: 0.65, duration: dur)
        XCTAssertGreaterThan(atMid.start, 0.0)
        XCTAssertLessThan(atMid.end, 1.0)
        XCTAssertGreaterThan(atMid.end, atMid.start)
        XCTAssertGreaterThan(atMid.opacity, 0.5)

        let atCloseTailErase = StartupAnimationMath.outlineTraceTrim(at: 1.20, duration: dur)
        XCTAssertEqual(atCloseTailErase.end, 1.0, accuracy: 0.001)
        XCTAssertGreaterThan(atCloseTailErase.start, 0.0)
        XCTAssertLessThan(atCloseTailErase.start, 1.0)

        let atEnd = StartupAnimationMath.outlineTraceTrim(at: dur, duration: dur)
        XCTAssertEqual(atEnd.start, 1.0, accuracy: 0.001)
        XCTAssertEqual(atEnd.end, 1.0, accuracy: 0.001)
        XCTAssertEqual(atEnd.opacity, 0.0, accuracy: 0.001)
    }

    @MainActor
    func testAppStoreDefaultsToHomeDestination() {
        let store = AppStore()
        XCTAssertEqual(store.destination, .home)
    }

    func testHomeStaggeredRiseStagesAndTiming() {
        let totalDur = StartupAnimationMath.homeRevealTotalDuration
        XCTAssertNotEqual(HomeArrivalPhase.waitingForSplash, .completed)

        for t in [0.0, 0.60] {
            for element in HomeRevealElement.allCases {
                let motion = StartupAnimationMath.homeElementMotion(element: element, at: t)
                XCTAssertEqual(motion.opacity, 0.0, accuracy: 0.001)
            }
        }

        let tileMid = StartupAnimationMath.homeElementMotion(element: .tile, at: 1.08)
        let titleMid = StartupAnimationMath.homeElementMotion(element: .title, at: 1.08)
        let primaryMid = StartupAnimationMath.homeElementMotion(element: .primaryAction, at: 1.08)
        let secondaryMid = StartupAnimationMath.homeElementMotion(element: .secondaryAction, at: 1.08)
        XCTAssertGreaterThan(tileMid.opacity, titleMid.opacity)
        XCTAssertGreaterThan(titleMid.opacity, primaryMid.opacity)
        XCTAssertGreaterThan(primaryMid.opacity, secondaryMid.opacity)
        XCTAssertGreaterThan(secondaryMid.opacity, 0.0)
        XCTAssertGreaterThan(secondaryMid.offsetY, 0.0)

        for element in HomeRevealElement.allCases {
            let done = StartupAnimationMath.homeElementMotion(element: element, at: totalDur)
            XCTAssertEqual(done, .resting)
        }

        XCTAssertEqual(StartupAnimationMath.outlineTraceTrim(at: totalDur).opacity, 0.0, accuracy: 0.001)
    }

    func testLaunchButtonMotionMetricsStates() {
        for role in [LaunchButtonRole.secondary, .primary] {
            let resting = LaunchButtonVisualMetrics.resolve(
                role: role,
                isHovered: false,
                isPressed: false,
                isEnabled: true,
                reduceMotion: false
            )
            XCTAssertEqual(resting.scale, 1.0, accuracy: 0.001)
            XCTAssertEqual(resting.offsetY, 0.0, accuracy: 0.001)

            let hovered = LaunchButtonVisualMetrics.resolve(
                role: role,
                isHovered: true,
                isPressed: false,
                isEnabled: true,
                reduceMotion: false
            )
            XCTAssertGreaterThan(hovered.scale, 1.0)
            XCTAssertLessThan(hovered.offsetY, 0.0)
            XCTAssertGreaterThan(hovered.borderHighlight, 0.0)

            let pressed = LaunchButtonVisualMetrics.resolve(
                role: role,
                isHovered: true,
                isPressed: true,
                isEnabled: true,
                reduceMotion: false
            )
            XCTAssertLessThan(pressed.scale, 1.0)

            let disabled = LaunchButtonVisualMetrics.resolve(
                role: role,
                isHovered: true,
                isPressed: true,
                isEnabled: false,
                reduceMotion: false
            )
            XCTAssertEqual(disabled, .neutral)

            let reduced = LaunchButtonVisualMetrics.resolve(
                role: role,
                isHovered: true,
                isPressed: false,
                isEnabled: true,
                reduceMotion: true
            )
            XCTAssertEqual(reduced.scale, 1.0, accuracy: 0.001)
            XCTAssertEqual(reduced.offsetY, 0.0, accuracy: 0.001)
            XCTAssertGreaterThan(reduced.borderHighlight, 0.0)
        }
    }

    func testHadesProcessPathMatching() {
        let customExec = "/Users/test/Games/Hades II.app/Contents/MacOS/Hades II"
        XCTAssertTrue(GameLauncher.matchesHadesExecutablePath(customExec, expectedExecutablePath: customExec))
        XCTAssertTrue(GameLauncher.matchesHadesExecutablePath(
            "/Volumes/External/Library/steamapps/common/Hades II.app/Contents/MacOS/Hades II",
            expectedExecutablePath: nil
        ))
        XCTAssertTrue(GameLauncher.matchesHadesExecutablePath(
            "/tmp/symlink-check/Hades II.app/Contents/MacOS/Hades II",
            expectedExecutablePath: "/private/tmp/symlink-check/Hades II.app/Contents/MacOS/Hades II"
        ))

        XCTAssertFalse(GameLauncher.matchesHadesExecutablePath(
            "/Applications/Steam.app/Contents/MacOS/steam_osx",
            expectedExecutablePath: customExec
        ))
        XCTAssertFalse(GameLauncher.matchesHadesExecutablePath(
            "/bin/sh",
            expectedExecutablePath: customExec
        ))
        XCTAssertFalse(GameLauncher.matchesHadesExecutablePath(
            "/Users/test/Hades II Helper",
            expectedExecutablePath: customExec
        ))
    }

    func testTerminateStopsGracefulAndStubbornProcesses() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tartarus-stop-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let srcURL = tempRoot.appendingPathComponent("mock_hades.c")
        let mockExec = tempRoot.appendingPathComponent("MockHadesII")
        let stubSource = """
        #include <signal.h>
        #include <string.h>
        #include <unistd.h>
        int main(int argc, char **argv) {
            if (argc > 1 && strcmp(argv[1], "--ignore-term") == 0) {
                signal(SIGTERM, SIG_IGN);
            }
            while (1) { pause(); }
            return 0;
        }
        """
        try stubSource.write(to: srcURL, atomically: true, encoding: .utf8)
        let compileResult = try SystemCommand.run("/usr/bin/clang", arguments: ["-O0", "-o", mockExec.path, srcURL.path])
        XCTAssertEqual(compileResult.exitCode, 0, compileResult.stderr)

        let pidFileURL = tempRoot.appendingPathComponent("steam-game.pid")
        let stateFileURL = tempRoot.appendingPathComponent("steam-launch-state.env")
        let launcher = GameLauncher()

        // 1. Detached process that honors SIGTERM (simulating Steam-launched game).
        let gracefulProc = Process()
        gracefulProc.executableURL = mockExec
        gracefulProc.arguments = []
        try gracefulProc.run()
        defer {
            if gracefulProc.isRunning {
                kill(gracefulProc.processIdentifier, SIGKILL)
            }
            gracefulProc.waitUntilExit()
        }

        try? await Task.sleep(for: .milliseconds(50))
        let discoveredGraceful = await GameLauncher.runningHadesPIDs(
            executableURL: mockExec,
            pidFileURL: pidFileURL,
            includeWorkspaceLookup: false
        )
        XCTAssertTrue(discoveredGraceful.contains(gracefulProc.processIdentifier))

        let gracefulResult = await launcher.terminate(
            executableURL: mockExec,
            graceTimeout: .seconds(2),
            forceTimeout: .seconds(1),
            pollInterval: .milliseconds(50),
            pidFileURL: pidFileURL,
            stateFileURL: stateFileURL,
            includeWorkspaceLookup: false
        )
        XCTAssertEqual(gracefulResult, .stoppedGracefully)
        gracefulProc.waitUntilExit()
        XCTAssertFalse(GameLauncher.isProcessAlive(pid: gracefulProc.processIdentifier))

        // 2. Stubborn process ignoring SIGTERM -> must escalate to SIGKILL and clean up steam files.
        try "TARTARUS_MODE=modded\n".write(to: stateFileURL, atomically: true, encoding: .utf8)

        let stubbornProc = Process()
        stubbornProc.executableURL = mockExec
        stubbornProc.arguments = ["--ignore-term"]
        try stubbornProc.run()
        defer {
            if stubbornProc.isRunning {
                kill(stubbornProc.processIdentifier, SIGKILL)
            }
            stubbornProc.waitUntilExit()
        }

        try "\(stubbornProc.processIdentifier)\n".write(to: pidFileURL, atomically: true, encoding: .utf8)
        // Give the stub enough time to install `signal(SIGTERM, SIG_IGN)` before SIGTERM arrives.
        try? await Task.sleep(for: .milliseconds(100))

        let forcedResult = await launcher.terminate(
            executableURL: mockExec,
            graceTimeout: .milliseconds(300),
            forceTimeout: .seconds(1),
            pollInterval: .milliseconds(50),
            pidFileURL: pidFileURL,
            stateFileURL: stateFileURL,
            includeWorkspaceLookup: false
        )
        XCTAssertEqual(forcedResult, .stoppedForcefully)
        stubbornProc.waitUntilExit()
        XCTAssertFalse(GameLauncher.isProcessAlive(pid: stubbornProc.processIdentifier))
        XCTAssertFalse(fm.fileExists(atPath: pidFileURL.path))
        XCTAssertFalse(fm.fileExists(atPath: stateFileURL.path))
    }

    func testLibraryInstallPlanResolvesStoredDisabledAndThunderstoreDeps() {
        let now = Date()
        func makeStored(id: String, name: String, owner: String, version: String, deps: [String]) -> StoredMod {
            StoredMod(
                modID: id,
                name: name,
                owner: owner,
                version: version,
                description: "Stored",
                dependencies: deps,
                source: .thunderstore,
                storedAt: now
            )
        }

        let enabledInstalled = InstalledMod(
            id: "Owner-EnabledDep",
            name: "EnabledDep",
            owner: "Owner",
            version: "1.0.0",
            description: "",
            isEnabled: true,
            dependencies: [],
            installedAt: now,
            source: .thunderstore
        )
        let disabledInstalled = InstalledMod(
            id: "Owner-DisabledDep",
            name: "DisabledDep",
            owner: "Owner",
            version: "1.0.0",
            description: "",
            isEnabled: false,
            dependencies: ["Owner-CatalogTransitive-1.0.0"],
            installedAt: now,
            source: .thunderstore
        )
        let profile = ModProfile(
            id: UUID(),
            name: "Target",
            createdAt: now,
            mods: [enabledInstalled, disabledInstalled]
        )

        let storedOlder = makeStored(id: "Owner-StoredDep", name: "StoredDep", owner: "Owner", version: "1.0.0", deps: [])
        let storedNewer = makeStored(
            id: "Owner-StoredDep",
            name: "StoredDep",
            owner: "Owner",
            version: "2.0.0",
            deps: ["Owner-CycleA-1.0.0"]
        )
        let cycleA = makeStored(
            id: "Owner-CycleA",
            name: "CycleA",
            owner: "Owner",
            version: "1.0.0",
            deps: ["Owner-StoredDep-2.0.0"]
        )
        let rootMod = makeStored(
            id: "Owner-RootMod",
            name: "RootMod",
            owner: "Owner",
            version: "1.5.0",
            deps: [
                "Hell2Modding-Hell2Modding-1.0.0",
                "Owner-EnabledDep-1.0.0",
                "Owner-DisabledDep-1.0.0",
                "Owner-StoredDep-1.0.0",
                "Owner-CatalogDep-1.0.0",
                "Owner-MissingDep-1.0.0",
            ]
        )

        let catalog = [
            makePackage(owner: "Owner", name: "CatalogTransitive", version: "1.2.0", deps: []),
            makePackage(owner: "Owner", name: "CatalogDep", version: "3.0.0", deps: ["Owner-CatalogTransitive-1.0.0"]),
        ]

        let plan = AppStore.planLibraryInstall(
            for: rootMod,
            into: profile,
            storedMods: [storedOlder, storedNewer, cycleA, rootMod],
            catalog: catalog
        )

        XCTAssertEqual(plan.unresolvedDependencies, ["Owner-MissingDep"])
        XCTAssertEqual(plan.dependencyActions.count, 5)
        XCTAssertEqual(plan.actions.last, .cloneStored(rootMod))

        // Verify order: transitive deps before dependents, native/enabled skipped, newest stored chosen, cycles broken cleanly.
        let summary = plan.actions.map { action -> String in
            switch action {
            case let .enableInstalled(modID, _):
                return "enable:\(modID)"
            case let .cloneStored(stored):
                return "clone:\(stored.modID)@\(stored.version)"
            case let .downloadThunderstore(item):
                return "download:\(item.package.fullName)@\(item.version.versionNumber)"
            }
        }
        XCTAssertEqual(summary, [
            "download:Owner-CatalogTransitive@1.2.0",
            "enable:Owner-DisabledDep",
            "clone:Owner-CycleA@1.0.0",
            "clone:Owner-StoredDep@2.0.0",
            "download:Owner-CatalogDep@3.0.0",
            "clone:Owner-RootMod@1.5.0",
        ])
    }

    @MainActor
    func testWindowsBinaryWarningLogSeverity() {
        let store = AppStore()
        let entry = LogEntry(
            stream: .system,
            message: "Warning: MelSkinHelper contains Windows binary (colormap.exe) that cannot run natively on macOS"
        )
        XCTAssertEqual(entry.severity, .warning)
        store.appendLog(entry)
        XCTAssertEqual(store.errorLogCount, 0)
    }

    func testNativeShimmedPackageIsCompatible() {
        XCTAssertEqual(
            ModCompatibilityInspector.immediateClassification(for: "zerp-MelSkin"),
            .nativeShim
        )
        XCTAssertEqual(
            ModCompatibilityInspector.immediateClassification(for: "zerp-MelSkinHelper"),
            .nativeShim
        )
        let installed = InstalledMod(
            id: "zerp-MelSkinHelper",
            name: "MelSkinHelper",
            owner: "zerp",
            version: "0.2.0",
            description: "Helper",
            isEnabled: true,
            dependencies: [],
            installedAt: Date(),
            source: .thunderstore,
            windowsBinaries: ["colormap.exe"]
        )
        XCTAssertEqual(installed.detectedWindowsBinaries, [])

        let stored = StoredMod(
            modID: "zerp-MelSkinHelper",
            name: "MelSkinHelper",
            owner: "zerp",
            version: "0.2.0",
            description: "Helper",
            dependencies: [],
            source: .thunderstore,
            storedAt: Date(),
            windowsBinaries: ["colormap.exe"]
        )
        XCTAssertEqual(stored.detectedWindowsBinaries, [])
    }

    @MainActor
    func testActiveProfilePersistsAcrossAppStoreLaunchesAndFallsBackOnDelete() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tartarus-profile-persist-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let suiteName = "com.tartarus.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let profileManager = ProfileManager(baseDirectory: tempRoot)
        let firstLaunch = AppStore(userDefaults: defaults, profileManager: profileManager)
        await firstLaunch.reloadProfiles()
        XCTAssertEqual(firstLaunch.activeProfile?.name, "Default")

        await firstLaunch.createProfile(name: "Personal")
        let personalProfile = try XCTUnwrap(firstLaunch.profiles.first { $0.name == "Personal" })
        XCTAssertEqual(firstLaunch.activeProfile?.id, personalProfile.id)

        // Switching back to Default then back to Personal persists the latest choice.
        let defaultProfile = try XCTUnwrap(firstLaunch.profiles.first { $0.name == "Default" })
        firstLaunch.selectProfile(defaultProfile.id)
        XCTAssertEqual(firstLaunch.activeProfile?.id, defaultProfile.id)
        firstLaunch.selectProfile(personalProfile.id)
        XCTAssertEqual(firstLaunch.activeProfile?.id, personalProfile.id)

        // Simulate closing and reopening the app with the same persisted defaults + disk profiles.
        let secondLaunch = AppStore(userDefaults: defaults, profileManager: profileManager)
        await secondLaunch.reloadProfiles()
        XCTAssertEqual(secondLaunch.activeProfile?.id, personalProfile.id)
        XCTAssertEqual(secondLaunch.activeProfile?.name, "Personal")

        // Delete the selected profile and confirm subsequent launch falls back cleanly to Default.
        await secondLaunch.deleteProfile(personalProfile)
        let thirdLaunch = AppStore(userDefaults: defaults, profileManager: profileManager)
        await thirdLaunch.reloadProfiles()
        XCTAssertEqual(thirdLaunch.activeProfile?.id, defaultProfile.id)
        XCTAssertEqual(thirdLaunch.activeProfile?.name, "Default")
    }

    func testAppUpdaterParsesGitHubReleaseAndFiltersVersions() throws {
        let validDigest = String(repeating: "a", count: 64)
        let payloadJSON = """
        {
          "tag_name": "v0.1.4",
          "name": "Tartarus Mod Manager v0.1.4",
          "body": "## What's New in v0.1.4\\n\\n- **Profile persistence:** Remembers active profile.",
          "draft": false,
          "prerelease": false,
          "html_url": "https://github.com/ySimoz/Tartarus-Mod-Manager/releases/tag/v0.1.4",
          "published_at": "2026-12-10T10:00:00Z",
          "assets": [
            {
              "name": "TartarusManager-0.1.4-arm64.dmg",
              "size": 4200000,
              "browser_download_url": "https://github.com/ySimoz/Tartarus-Mod-Manager/releases/download/v0.1.4/TartarusManager-0.1.4-arm64.dmg"
            },
            {
              "name": "TartarusManager-0.1.4-arm64.zip",
              "size": 3650000,
              "browser_download_url": "https://github.com/ySimoz/Tartarus-Mod-Manager/releases/download/v0.1.4/TartarusManager-0.1.4-arm64.zip",
              "digest": "sha256:\(validDigest.uppercased())"
            },
            {
              "name": "SHA256SUMS.txt",
              "size": 196,
              "browser_download_url": "https://github.com/ySimoz/Tartarus-Mod-Manager/releases/download/v0.1.4/SHA256SUMS.txt"
            }
          ]
        }
        """
        let data = Data(payloadJSON.utf8)

        let parsed = try XCTUnwrap(AppUpdater.parseRelease(from: data, currentVersion: "0.1.3"))
        XCTAssertEqual(parsed.version, "0.1.4")
        XCTAssertEqual(parsed.tagName, "v0.1.4")
        XCTAssertEqual(parsed.assetName, "TartarusManager-0.1.4-arm64.zip")
        XCTAssertEqual(parsed.expectedSHA256, validDigest)
        XCTAssertEqual(parsed.checksumsURL?.lastPathComponent, "SHA256SUMS.txt")
        XCTAssertNotNil(parsed.publishedAt)

        // Same or newer current versions must not offer an update.
        XCTAssertNil(try AppUpdater.parseRelease(from: data, currentVersion: "0.1.4"))
        XCTAssertNil(try AppUpdater.parseRelease(from: data, currentVersion: "0.2.0"))

        // Draft and prerelease payloads are ignored.
        let draftData = Data(payloadJSON.replacingOccurrences(of: "\"draft\": false", with: "\"draft\": true").utf8)
        XCTAssertNil(try AppUpdater.parseRelease(from: draftData, currentVersion: "0.1.3"))
        let preData = Data(payloadJSON.replacingOccurrences(of: "\"prerelease\": false", with: "\"prerelease\": true").utf8)
        XCTAssertNil(try AppUpdater.parseRelease(from: preData, currentVersion: "0.1.3"))

        // Untrusted download hosts or non-HTTPS URLs are rejected.
        let insecureJSON = payloadJSON.replacingOccurrences(
            of: "https://github.com/ySimoz/Tartarus-Mod-Manager/releases/download/v0.1.4/TartarusManager-0.1.4-arm64.zip",
            with: "http://github.com/ySimoz/Tartarus-Mod-Manager/releases/download/v0.1.4/TartarusManager-0.1.4-arm64.zip"
        )
        XCTAssertThrowsError(try AppUpdater.parseRelease(from: Data(insecureJSON.utf8), currentVersion: "0.1.3"))

        let evilHostJSON = payloadJSON.replacingOccurrences(
            of: "https://github.com/ySimoz/Tartarus-Mod-Manager/releases/download/v0.1.4/TartarusManager-0.1.4-arm64.zip",
            with: "https://evil.example.com/TartarusManager-0.1.4-arm64.zip"
        )
        XCTAssertThrowsError(try AppUpdater.parseRelease(from: Data(evilHostJSON.utf8), currentVersion: "0.1.3"))
    }

    func testAppUpdaterCompressesLongReleaseNotesAndStripsBoilerplate() {
        let longBody = """
        ## What's New in v0.1.4

        ### New Features

        - **Remember active profile:** Keeps your selected profile across app launches and falls back to Default if removed.
          - Sub-bullet implementation detail hidden in compact mode.
        - **Self-update control:** Automatically checks GitHub Releases on launch with an update popup and sidebar trigger that preserves your **important workflow** when updating across releases even with very long descriptions attached to a single bullet entry.
        - **Fast download verification:** Verifies SHA-256 digests cleanly.
        - **Clean atomic swap:** Stages alongside Applications.
        - **Automatic relaunch:** Reopens the updated app.
        - **Rollback safety:** Restores previous bundle on failure.
        - **Seventh bullet:** Should be trimmed out of compact summary.

        ## System Requirements

        - **Mac:** Apple Silicon (`arm64`)

        ## First Open on macOS (Gatekeeper)

        ### Option 1 — System Settings

        1. Open System Settings.

        ### Option 2 — Terminal

        ```sh
        xattr -cr /Applications/TartarusManager.app
        ```

        ## Checksums (SHA-256)

        ```
        0000  TartarusManager-0.1.4-arm64.zip
        ```
        """

        let notes = AppUpdater.prepareReleaseNotes(longBody)
        XCTAssertTrue(notes.isTruncated)
        XCTAssertFalse(notes.fullMarkdown.contains("System Requirements"))
        XCTAssertFalse(notes.fullMarkdown.contains("First Open on macOS"))
        XCTAssertFalse(notes.fullMarkdown.contains("Checksums"))
        XCTAssertFalse(notes.fullMarkdown.contains("xattr -cr"))
        XCTAssertTrue(notes.fullMarkdown.contains("Seventh bullet"))

        XCTAssertFalse(notes.compactMarkdown.contains("Sub-bullet implementation detail"))
        XCTAssertFalse(notes.compactMarkdown.contains("Seventh bullet"))
        XCTAssertTrue(notes.compactMarkdown.contains("Remember active profile"))
        XCTAssertTrue(notes.compactMarkdown.contains("Rollback safety"))
    }

    func testAppUpdaterSHA256SumsParsing() {
        let hash1 = String(repeating: "1", count: 64)
        let hash2 = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
        let sums = """
        \(hash1)  TartarusManager-0.1.4-arm64.dmg
        \(hash2) *tartarusmanager-0.1.4-arm64.zip
        not-a-valid-hex  TartarusManager-0.1.4-arm64.zip
        """

        XCTAssertEqual(AppUpdater.parseSHA256Sums(sums, forFilename: "TartarusManager-0.1.4-arm64.zip"), hash2)
        XCTAssertEqual(AppUpdater.parseSHA256Sums(sums, forFilename: "TartarusManager-0.1.4-arm64.dmg"), hash1)
        XCTAssertNil(AppUpdater.parseSHA256Sums(sums, forFilename: "missing.zip"))
    }

    func testAppUpdaterInstallTargetStatusDetection() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tartarus-target-status-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let writableTarget = tempRoot.appendingPathComponent("TartarusManager.app", isDirectory: true)
        XCTAssertEqual(AppUpdater.installTargetStatus(for: writableTarget), .ready)

        let translocated = URL(fileURLWithPath: "/private/var/folders/xx/abc/AppTranslocation/UUID/d/TartarusManager.app")
        XCTAssertEqual(AppUpdater.installTargetStatus(for: translocated), .appTranslocated(translocated.path))

        let dmgVolume = URL(fileURLWithPath: "/Volumes/Tartarus Manager/TartarusManager.app")
        XCTAssertEqual(AppUpdater.installTargetStatus(for: dmgVolume), .readOnlyVolume(dmgVolume.path))
    }

    func testAppUpdaterValidatesStagedBundleAndRunsAtomicSwapScript() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tartarus-swap-test-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = tempRoot.appendingPathComponent("Cache", isDirectory: true)
        let updatesDir = tempRoot.appendingPathComponent("Updates", isDirectory: true)
        let stagingRoot = updatesDir.appendingPathComponent("staging-test", isDirectory: true)
        let installParent = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: installParent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        func buildSignedApp(
            at appURL: URL,
            bundleID: String = "com.tartarus.manager",
            version: String,
            includeDylib: Bool = true
        ) throws {
            let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
            let resourcesDir = appURL.appendingPathComponent("Contents/Resources", isDirectory: true)
            try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: resourcesDir, withIntermediateDirectories: true)

            let plist: [String: Any] = [
                "CFBundleIdentifier": bundleID,
                "CFBundleName": "TartarusManager",
                "CFBundleExecutable": "TartarusManager",
                "CFBundleShortVersionString": version,
                "CFBundleVersion": "99",
                "CFBundlePackageType": "APPL",
            ]
            let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try plistData.write(to: appURL.appendingPathComponent("Contents/Info.plist"))

            let execURL = macOSDir.appendingPathComponent("TartarusManager")
            try "#!/bin/sh\nexit 0\n".write(to: execURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o755))], ofItemAtPath: execURL.path)

            if includeDylib {
                try Data("dylib".utf8).write(to: resourcesDir.appendingPathComponent("libHell2Modding.dylib"))
            }

            let sign = try SystemCommand.run("/usr/bin/codesign", arguments: ["--force", "--deep", "--sign", "-", appURL.path])
            XCTAssertEqual(sign.exitCode, 0, sign.stderr)
        }

        let stagedApp = stagingRoot.appendingPathComponent("TartarusManager.app", isDirectory: true)
        try buildSignedApp(at: stagedApp, version: "9.9.9")

        // Validation succeeds when version is strictly newer and bundle/signature/dylib are intact.
        XCTAssertNoThrow(try AppUpdater.validateStagedApp(at: stagedApp, currentVersion: "0.1.3"))

        // Downgrade / equal version is rejected.
        XCTAssertThrowsError(try AppUpdater.validateStagedApp(at: stagedApp, currentVersion: "9.9.9"))

        // Wrong bundle ID is rejected.
        let wrongIDApp = tempRoot.appendingPathComponent("WrongID.app", isDirectory: true)
        try buildSignedApp(at: wrongIDApp, bundleID: "com.other.app", version: "9.9.9")
        XCTAssertThrowsError(try AppUpdater.validateStagedApp(at: wrongIDApp, currentVersion: "0.1.3"))

        // Missing loader dylib is rejected.
        let noDylibApp = tempRoot.appendingPathComponent("NoDylib.app", isDirectory: true)
        try buildSignedApp(at: noDylibApp, version: "9.9.9", includeDylib: false)
        XCTAssertThrowsError(try AppUpdater.validateStagedApp(at: noDylibApp, currentVersion: "0.1.3"))

        // Target existing app gets atomically replaced once the parent PID exits.
        let targetApp = installParent.appendingPathComponent("TartarusManager.app", isDirectory: true)
        try buildSignedApp(at: targetApp, version: "0.1.3")
        try "old".write(to: targetApp.appendingPathComponent("Contents/Resources/legacy.txt"), atomically: true, encoding: .utf8)

        let dummyParent = Process()
        dummyParent.executableURL = URL(fileURLWithPath: "/bin/sleep")
        dummyParent.arguments = ["0.3"]
        try dummyParent.run()

        let updater = AppUpdater(cacheDirectory: cacheDir, updatesDirectory: updatesDir)
        let prepared = PreparedAppUpdate(stagingRootURL: stagingRoot, stagedAppURL: stagedApp)
        try await updater.launchSwapAndRelaunch(
            prepared: prepared,
            targetAppURL: targetApp,
            parentPID: dummyParent.processIdentifier,
            skipRelaunch: true
        )

        dummyParent.waitUntilExit()

        let targetPlistURL = targetApp.appendingPathComponent("Contents/Info.plist")
        var updatedVersion: String?
        for _ in 0 ..< 40 {
            if let data = try? Data(contentsOf: targetPlistURL),
               let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               let version = dict["CFBundleShortVersionString"] as? String,
               version == "9.9.9",
               !fm.fileExists(atPath: stagingRoot.path) {
                updatedVersion = version
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }

        XCTAssertEqual(updatedVersion, "9.9.9")
        XCTAssertFalse(fm.fileExists(atPath: targetApp.appendingPathComponent("Contents/Resources/legacy.txt").path))
        XCTAssertFalse(fm.fileExists(atPath: stagingRoot.path))

        await updater.cleanupStaleStagingDirectories()
        XCTAssertTrue(fm.fileExists(atPath: updatesDir.appendingPathComponent(".metadata_never_index").path))
    }

    func testDownloadPackageRejectsDeclaredOversizedArchiveBeforeNetwork() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("tartarus-oversized-dl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let api = ThunderstoreAPI(cacheDirectory: tempRoot)
        let version = ThunderstoreVersion(
            uuid4: UUID().uuidString,
            name: "BigMod",
            fullName: "Author-BigMod-1.0.0",
            versionNumber: "1.0.0",
            description: "Too large",
            downloadURL: "https://thunderstore.io/package/download/Author/BigMod/1.0.0/",
            downloads: 1,
            fileSize: Int(ThunderstoreAPI.maxArchiveBytes + 1),
            icon: "",
            dependencies: [],
            websiteURL: "",
            dateCreated: "2026-01-01T00:00:00Z"
        )
        let package = ThunderstorePackage(
            uuid4: UUID().uuidString,
            name: "BigMod",
            fullName: "Author-BigMod",
            owner: "Author",
            packageURL: "https://thunderstore.io/c/hades-ii/p/Author/BigMod/",
            ratingScore: 0,
            categories: [],
            isDeprecated: false,
            isPinned: false,
            dateUpdated: "2026-01-01T00:00:00Z",
            versions: [version]
        )
        let item = ResolvedInstallItem(package: package, version: version)

        do {
            _ = try await api.downloadPackage(item)
            XCTFail("Expected ThunderstoreError.archiveTooLarge")
        } catch let error as ThunderstoreError {
            guard case .archiveTooLarge = error else {
                return XCTFail("Unexpected ThunderstoreError: \(error)")
            }
        }
    }

    func testAppUpdaterCheckForUpdateBypassesURLCache() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("tartarus-updater-cache-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = tempRoot.appendingPathComponent("Cache", isDirectory: true)
        let updatesDir = tempRoot.appendingPathComponent("Updates", isDirectory: true)
        try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: updatesDir, withIntermediateDirectories: true)
        defer {
            CapturingURLProtocol.setHandler(nil)
            try? fm.removeItem(at: tempRoot)
        }

        let payload = """
        {
          "tag_name": "v0.1.5",
          "name": "Tartarus Mod Manager v0.1.5",
          "body": "## What's New in v0.1.5\\n\\n### Fixed\\n- Large mod support.",
          "draft": false,
          "prerelease": false,
          "html_url": "https://github.com/ySimoz/Tartarus-Mod-Manager/releases/tag/v0.1.5",
          "published_at": "2026-12-15T09:49:32Z",
          "assets": [
            {
              "name": "TartarusManager-0.1.5-arm64.zip",
              "browser_download_url": "https://github.com/ySimoz/Tartarus-Mod-Manager/releases/download/v0.1.5/TartarusManager-0.1.5-arm64.zip",
              "size": 3714724,
              "digest": "sha256:d836758d73f77bd15713ef6c4d03a354d30b0510b6b8c61c40247fd96fc7e3e5"
            }
          ]
        }
        """.data(using: .utf8)!

        let lock = NSLock()
        nonisolated(unsafe) var capturedCachePolicy: URLRequest.CachePolicy?
        CapturingURLProtocol.setHandler { request in
            lock.lock()
            capturedCachePolicy = request.cachePolicy
            lock.unlock()
            let response = HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["ETag": "\"v015-etag\""]
            )!
            return (response, payload)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CapturingURLProtocol.self]
        let session = URLSession(configuration: config)
        let updater = AppUpdater(cacheDirectory: cacheDir, updatesDirectory: updatesDir, session: session)

        let release = try await updater.checkForUpdate(currentVersion: "0.1.4", forceRefresh: false)
        XCTAssertEqual(capturedCachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(release?.version, "0.1.5")
    }
}

private final class CapturingURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: Handler?

    static func setHandler(_ newHandler: Handler?) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let activeHandler = Self.handler
        Self.lock.unlock()
        guard let activeHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try activeHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
