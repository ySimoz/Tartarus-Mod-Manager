import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum TartarusTheme {
    static let accent = Color(red: 0.09, green: 0.51, blue: 0.38)
    static let accentSubtle = Color(red: 0.09, green: 0.51, blue: 0.38).opacity(0.16)
    static let nsAccent = NSColor(srgbRed: 0.09, green: 0.51, blue: 0.38, alpha: 1.0)
    static let nsAccentSelection = NSColor(srgbRed: 0.09, green: 0.51, blue: 0.38, alpha: 0.32)
    static let softDanger = Color(red: 0.954, green: 0.322, blue: 0.385).opacity(0.83)
    static let hairline = Color.primary.opacity(0.08)
    static let controlFill = Color.primary.opacity(0.06)

    static var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.1.4"
    }

    static var appVersionDisplay: String {
        #if DEBUG
        return "v\(appVersion) · Debug"
        #else
        return "v\(appVersion)"
        #endif
    }
}

struct TartarusGlassContainer<Content: View>: View {
    private let spacing: CGFloat?
    @ViewBuilder private let content: () -> Content

    init(spacing: CGFloat? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        if #available(macOS 26.0, *) {
            if let spacing {
                GlassEffectContainer(spacing: spacing, content: content)
            } else {
                GlassEffectContainer(content: content)
            }
        } else {
            content()
        }
    }
}

extension View {
    @ViewBuilder
    func tartarusGlassSurface<S: InsettableShape>(
        in shape: S,
        interactive: Bool = false,
        tint: Color? = nil
    ) -> some View {
        if #available(macOS 26.0, *) {
            let base = tint.map { Glass.regular.tint($0) } ?? Glass.regular
            glassEffect(interactive ? base.interactive() : base, in: shape)
        } else if let tint {
            background(shape.fill(tint))
        } else {
            background(shape.fill(.ultraThinMaterial))
                .overlay(
                    shape.stroke(TartarusTheme.hairline, lineWidth: 1)
                        .allowsHitTesting(false)
                )
        }
    }
}

struct MainSplitView: View {
    @Bindable var store: AppStore
    var isStartupSplashPresented: Bool = false
    var homeArrivalPhase: HomeArrivalPhase = .completed
    var onHomeOutlineFinished: @MainActor () -> Void = {}
    @State private var showingNewProfileSheet = false
    @State private var newProfileName = ""
    @State private var showingRenameProfileSheet = false
    @State private var renameProfileName = ""

    var body: some View {
        NavigationSplitView {
            MainSidebarView(
                store: store,
                onRenameProfile: {
                    renameProfileName = store.activeProfile?.name ?? ""
                    showingRenameProfileSheet = true
                },
                onNewProfile: {
                    newProfileName = ""
                    showingNewProfileSheet = true
                }
            )
        } detail: {
            MainDetailView(
                store: store,
                homeArrivalPhase: homeArrivalPhase,
                onHomeOutlineFinished: onHomeOutlineFinished
            )
            .overlay(alignment: .bottom) {
                if store.destination != .home {
                    LaunchDockView(store: store)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 16)
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: store.destination) { _, newDestination in
            if newDestination != .home, homeArrivalPhase == .animating {
                onHomeOutlineFinished()
            }
        }
        .alert(
            "Action failed",
            isPresented: Binding(
                get: { store.errorMessage != nil },
                set: { if !$0 { store.errorMessage = nil } }
            ),
            actions: {
                Button("Dismiss", role: .cancel) { store.errorMessage = nil }
            },
            message: {
                Text(store.errorMessage ?? "")
            }
        )
        .sheet(isPresented: $showingNewProfileSheet) {
            newProfileSheet
        }
        .sheet(isPresented: $showingRenameProfileSheet) {
            renameProfileSheet
        }
        .sheet(
            isPresented: Binding(
                get: { store.showingInitialSetupPrompt },
                set: { presented in
                    if !presented {
                        store.skipInitialSetup()
                    }
                }
            )
        ) {
            FirstLaunchSetupSheet(store: store)
        }
        .sheet(
            isPresented: Binding(
                get: {
                    store.showingAppUpdateSheet
                        && store.availableAppUpdate != nil
                        && !isStartupSplashPresented
                        && !store.showingInitialSetupPrompt
                },
                set: { presented in
                    if !presented {
                        store.dismissAppUpdateSheet()
                    }
                }
            )
        ) {
            if let update = store.availableAppUpdate {
                AppUpdateSheet(store: store, update: update)
            }
        }
    }

    private var newProfileSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New profile")
                .font(.headline.weight(.semibold))

            TextField("Profile name", text: $newProfileName)
                .textFieldStyle(.roundedBorder)
                .frame(width: 280)

            HStack {
                Spacer()
                Button("Cancel") {
                    showingNewProfileSheet = false
                }
                Button("Create") {
                    let name = newProfileName
                    showingNewProfileSheet = false
                    Task { await store.createProfile(name: name) }
                }
                .buttonStyle(.borderedProminent)
                .tint(TartarusTheme.accent)
                .disabled(newProfileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
    }

    private var renameProfileSheet: some View {
        let trimmed = renameProfileName.trimmingCharacters(in: .whitespacesAndNewlines)
        let unchanged = trimmed == (store.activeProfile?.name ?? "")

        return VStack(alignment: .leading, spacing: 16) {
            Text("Rename profile")
                .font(.headline.weight(.semibold))

            TextField("Profile name", text: $renameProfileName)
                .textFieldStyle(.roundedBorder)
                .frame(width: 280)

            HStack {
                Spacer()
                Button("Cancel") {
                    showingRenameProfileSheet = false
                }
                Button("Rename") {
                    let name = renameProfileName
                    showingRenameProfileSheet = false
                    Task { await store.renameActiveProfile(to: name) }
                }
                .buttonStyle(.borderedProminent)
                .tint(TartarusTheme.accent)
                .disabled(trimmed.isEmpty || unchanged)
            }
        }
        .padding(20)
    }
}

private struct MainSidebarView: View {
    @Bindable var store: AppStore
    let onRenameProfile: () -> Void
    let onNewProfile: () -> Void

    private let primaryDestinations: [SidebarDestination] = [.home, .installed, .browse, .console]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text("Profiles")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)

                    Spacer(minLength: 8)

                    Button(action: onRenameProfile) {
                        Image(systemName: "pencil")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(TartarusTheme.controlFill)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(TartarusTheme.hairline, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .opacity((store.activeProfile == nil || store.isGameRunning) ? 0.45 : 1)
                    .disabled(store.activeProfile == nil || store.isGameRunning)
                    .help("Rename profile")

                    Button(action: onNewProfile) {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(TartarusTheme.controlFill)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(TartarusTheme.hairline, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("New profile")
                }

                profileSwitcher
            }

            Spacer()
                .frame(height: 4)

            VStack(spacing: 4) {
                ForEach(primaryDestinations) { item in
                    sidebarNavButton(item)
                }
            }

            Spacer(minLength: 16)

            VStack(spacing: 12) {
                sidebarNavButton(.settings)
                VStack(spacing: 8) {
                    appVersionFooter
                    if let update = store.availableAppUpdate {
                        appUpdateSidebarButton(update)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 16)
        .frame(maxHeight: .infinity, alignment: .top)
        .navigationSplitViewColumnWidth(min: 220, ideal: 248, max: 280)
    }

    private func sidebarNavButton(_ item: SidebarDestination) -> some View {
        let isSelected = store.destination == item

        return Button {
            store.destination = item
        } label: {
            HStack(spacing: 10) {
                Image(systemName: item.systemImage)
                    .frame(width: 16, height: 16)
                    .foregroundStyle(isSelected ? TartarusTheme.accent : .secondary)

                Text(item.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)

                Spacer(minLength: 8)

                if item == .installed, !store.availableUpdates.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.caption2)
                        Text("\(store.availableUpdates.count)")
                            .font(.caption)
                            .monospacedDigit()
                    }
                    .foregroundStyle(TartarusTheme.accent)
                }

                if let count = badgeCount(for: item) {
                    Text("\(count)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? TartarusTheme.accentSubtle : .clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    private var profileSwitcher: some View {
        Menu {
            ForEach(store.profiles) { profile in
                Button {
                    store.selectProfile(profile.id)
                } label: {
                    if profile.id == store.activeProfile?.id {
                        Label(profile.name, systemImage: "checkmark")
                    } else {
                        Text(profile.name)
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Text(store.activeProfile?.name ?? "Default")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(TartarusTheme.controlFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.primary.opacity(0.12), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .frame(maxWidth: .infinity)
    }

    private var appVersionFooter: some View {
        HStack(spacing: 8) {
            Text("Tartarus Mod Manager")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Text(TartarusTheme.appVersionDisplay)
                .font(.system(size: 12, weight: .regular).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(TartarusTheme.hairline, lineWidth: 1)
        )
    }

    private func appUpdateSidebarButton(_ update: AppUpdateRelease) -> some View {
        Button {
            store.presentAppUpdateSheet()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(TartarusTheme.accent)
                    .frame(width: 16, height: 16)

                Text(store.isInstallingAppUpdate ? "Updating..." : "Update to v\(update.version)")
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(TartarusTheme.accentSubtle)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(TartarusTheme.hairline, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    private func badgeCount(for destination: SidebarDestination) -> Int? {
        switch destination {
        case .home:
            return nil
        case .installed:
            return store.activeProfile?.mods.count
        case .browse:
            return store.catalog.isEmpty ? nil : store.catalog.count
        case .console:
            return store.logs.isEmpty ? nil : store.logs.count
        case .settings:
            return nil
        }
    }
}

private struct MainDetailView: View {
    @Bindable var store: AppStore
    let homeArrivalPhase: HomeArrivalPhase
    let onHomeOutlineFinished: @MainActor () -> Void

    var body: some View {
        switch store.destination {
        case .home:
            HomeView(
                store: store,
                arrivalPhase: homeArrivalPhase,
                onArrivalOutlineFinished: onHomeOutlineFinished
            )
        case .installed:
            InstalledModsView(store: store)
        case .browse:
            ThunderstoreBrowserView(store: store)
        case .console:
            ConsoleView(store: store)
        case .settings:
            SettingsView(store: store)
        }
    }
}

struct LaunchDockView: View {
    @Bindable var store: AppStore
    @Namespace private var dockNamespace
    @State private var isExpanded: Bool

    private static let morphAnimation: Animation = .easeOut(duration: 0.28)

    static func defaultExpandedState(for destination: SidebarDestination) -> Bool {
        false
    }

    init(store: AppStore) {
        self.store = store
        _isExpanded = State(initialValue: Self.defaultExpandedState(for: store.destination))
    }

    var body: some View {
        let launchDisabled = store.gameInstallation == nil
        let moddedDisabled = launchDisabled || store.loaderDylibURL == nil

        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 16) {
                ZStack(alignment: isExpanded ? .center : .trailing) {
                    if isExpanded {
                        expandedDock(launchDisabled: launchDisabled, moddedDisabled: moddedDisabled)
                            .frame(maxWidth: 724)
                            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
                            .glassEffectID("launchDock", in: dockNamespace)
                            .glassEffectTransition(.matchedGeometry)
                    } else {
                        collapsedDrop
                            .glassEffect(.regular.interactive(), in: Circle())
                            .glassEffectID("launchDock", in: dockNamespace)
                            .glassEffectTransition(.matchedGeometry)
                    }
                }
                .frame(maxWidth: .infinity, alignment: isExpanded ? .center : .trailing)
            }
            .onChange(of: store.destination) { _, newDestination in
                withAnimation(Self.morphAnimation) {
                    isExpanded = Self.defaultExpandedState(for: newDestination)
                }
            }
        } else {
            ZStack(alignment: isExpanded ? .center : .trailing) {
                if isExpanded {
                    expandedDock(launchDisabled: launchDisabled, moddedDisabled: moddedDisabled)
                        .frame(maxWidth: 724)
                        .tartarusGlassSurface(in: RoundedRectangle(cornerRadius: 24))
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottomTrailing)))
                } else {
                    collapsedDrop
                        .tartarusGlassSurface(in: Circle(), interactive: true)
                        .transition(.opacity.combined(with: .scale(scale: 0.85, anchor: .bottomTrailing)))
                }
            }
            .frame(maxWidth: .infinity, alignment: isExpanded ? .center : .trailing)
            .onChange(of: store.destination) { _, newDestination in
                withAnimation(Self.morphAnimation) {
                    isExpanded = Self.defaultExpandedState(for: newDestination)
                }
            }
        }
    }

    private func expandedDock(launchDisabled: Bool, moddedDisabled: Bool) -> some View {
        HStack(spacing: 16) {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(store.activeProfile?.name ?? "Default")
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Text("·")
                    .foregroundStyle(.tertiary)
                Text(modCountLabel)
                    .font(.system(size: 13))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            if store.isGameRunning {
                TartarusLaunchButton(
                    title: store.isStoppingGame ? "Stopping..." : "Stop game",
                    systemImage: nil,
                    role: .primary,
                    width: 168,
                    height: 40
                ) {
                    Task { await store.stopGame() }
                }
                .disabled(store.isStoppingGame)
            } else {
                HStack(spacing: 12) {
                    TartarusLaunchButton(
                        title: "Launch vanilla",
                        systemImage: "play.fill",
                        role: .secondary,
                        width: 164,
                        height: 40
                    ) {
                        Task { await store.launchGame(modded: false) }
                    }
                    .disabled(launchDisabled)

                    TartarusLaunchButton(
                        title: "Launch modded",
                        systemImage: "play.fill",
                        role: .primary,
                        width: 164,
                        height: 40
                    ) {
                        Task { await store.launchGame(modded: true) }
                    }
                    .disabled(moddedDisabled)
                }
            }

            Button {
                withAnimation(Self.morphAnimation) {
                    isExpanded = false
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .background(
                        Circle()
                            .fill(TartarusTheme.controlFill)
                    )
                    .overlay(
                        Circle()
                            .stroke(TartarusTheme.hairline, lineWidth: 1)
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Minimize launch bar")
            .accessibilityLabel("Minimize launch bar")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var collapsedDrop: some View {
        Button {
            withAnimation(Self.morphAnimation) {
                isExpanded = true
            }
        } label: {
            Image(systemName: store.isGameRunning ? "stop.fill" : "play.fill")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(TartarusTheme.accent)
                .offset(x: store.isGameRunning ? 0 : 1.5)
                .frame(width: 48, height: 48)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(store.isGameRunning ? "Show launch bar (Hades II running)" : "Show launch bar")
        .accessibilityLabel("Expand launch bar")
    }

    private var statusColor: Color {
        if store.isGameRunning { return .green }
        if store.gameInstallation != nil { return TartarusTheme.accent }
        return .secondary
    }

    private var modCountLabel: String {
        let count = store.activeProfile?.enabledModCount ?? 0
        return count == 1 ? "1 mod active" : "\(count) mods active"
    }
}

private struct FirstLaunchSetupSheet: View {
    @Bindable var store: AppStore
    @State private var includeBinaryPatch = true
    @State private var includeSteamSetup = true
    @State private var isSteamRunning = false
    @State private var showingGamePicker = false
    @State private var setupError: String?

    private var needsBinaryPatch: Bool {
        store.patchStatus?.isInjectionReady != true
    }

    private var needsSteamSetup: Bool {
        !store.isSteamLaunchOptionConfigured
    }

    private var willPatchBinary: Bool {
        needsBinaryPatch && includeBinaryPatch
    }

    private var willConfigureSteam: Bool {
        needsSteamSetup && includeSteamSetup
    }

    private var canRunSetup: Bool {
        !store.isRunningInitialSetup
            && (willPatchBinary || willConfigureSteam)
            && !(willPatchBinary && store.gameInstallation == nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("First-time setup")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)

                Text("Choose what Tartarus Manager configures now. You can change these anytime in Settings.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 0) {
                gameInstallationRow

                hairlineDivider

                binaryPatchRow

                hairlineDivider

                steamSetupRow
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(TartarusTheme.controlFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(TartarusTheme.hairline, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10))

            if let setupError {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .frame(width: 16, height: 16)
                        .foregroundStyle(TartarusTheme.softDanger)

                    Text(setupError)
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(TartarusTheme.controlFill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(TartarusTheme.hairline, lineWidth: 1)
                )
            }

            HStack(spacing: 12) {
                Spacer()

                Button("Set up manually") {
                    store.skipInitialSetup()
                }
                .disabled(store.isRunningInitialSetup)

                Button(store.isRunningInitialSetup ? "Setting up..." : "Run setup") {
                    setupError = nil
                    isSteamRunning = GameLauncher.isSteamRunning()
                    Task {
                        let error = await store.runInitialSetup(
                            patchBinary: willPatchBinary,
                            configureSteam: willConfigureSteam
                        )
                        setupError = error
                        isSteamRunning = GameLauncher.isSteamRunning()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(TartarusTheme.accent)
                .disabled(!canRunSetup)
            }
        }
        .padding(24)
        .frame(width: 480)
        .interactiveDismissDisabled(store.isRunningInitialSetup)
        .onAppear {
            isSteamRunning = GameLauncher.isSteamRunning()
        }
        .fileImporter(
            isPresented: $showingGamePicker,
            allowedContentTypes: [.applicationBundle],
            allowsMultipleSelection: false
        ) { result in
            if case let .success(urls) = result, let url = urls.first {
                Task { await store.setCustomGamePath(url) }
            }
        }
    }

    private var gameInstallationRow: some View {
        HStack(spacing: 12) {
            if let game = store.gameInstallation {
                Image(systemName: "checkmark.circle")
                    .frame(width: 16, height: 16)
                    .foregroundStyle(TartarusTheme.accent)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Hades II detected")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)

                    Text(game.appURL.path)
                        .font(.system(size: 11).monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)
            } else {
                Image(systemName: "exclamationmark.triangle")
                    .frame(width: 16, height: 16)
                    .foregroundStyle(TartarusTheme.softDanger)

                Text("Hades II.app not found")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)

                Spacer(minLength: 8)

                Button("Choose...") {
                    showingGamePicker = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(store.isRunningInitialSetup)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var binaryPatchRow: some View {
        if !needsBinaryPatch {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle")
                    .frame(width: 16, height: 16)
                    .foregroundStyle(TartarusTheme.accent)

                Text("Patch Hades II binary")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)

                Spacer(minLength: 8)

                Text("Ready")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(TartarusTheme.accent)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        } else {
            Toggle(isOn: $includeBinaryPatch) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Patch Hades II binary")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)

                    Text("Saves a vanilla backup and ad-hoc signs the binary so macOS can load mods.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.checkbox)
            .tint(TartarusTheme.accent)
            .disabled(store.gameInstallation == nil || store.isRunningInitialSetup)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    @ViewBuilder
    private var steamSetupRow: some View {
        if !needsSteamSetup {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle")
                    .frame(width: 16, height: 16)
                    .foregroundStyle(TartarusTheme.accent)

                Text("Configure Steam launch option")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)

                Spacer(minLength: 8)

                Text("Configured")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(TartarusTheme.accent)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: $includeSteamSetup) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Configure Steam launch option")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)

                        Text("Backs up localconfig.vdf and sets Launch mode to Steam. Playing directly from Steam still launches vanilla.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.checkbox)
                .tint(TartarusTheme.accent)
                .disabled(store.isRunningInitialSetup)

                if willConfigureSteam && isSteamRunning {
                    HStack(spacing: 8) {
                        Text("Quit Steam before running setup, or uncheck to configure manually later")
                            .font(.system(size: 12))
                            .foregroundStyle(TartarusTheme.softDanger)
                            .fixedSize(horizontal: false, vertical: true)

                        Spacer(minLength: 8)

                        Button("Recheck") {
                            isSteamRunning = GameLauncher.isSteamRunning()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(store.isRunningInitialSetup)
                    }
                    .padding(.leading, 20)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    private var hairlineDivider: some View {
        Rectangle()
            .fill(TartarusTheme.hairline)
            .frame(height: 1)
    }
}
