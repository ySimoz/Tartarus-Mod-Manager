import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Bindable var store: AppStore
    @State private var showingGamePicker = false
    @State private var showingPatchConfirm = false
    @State private var profilePendingDeletion: ModProfile?
    @State private var copiedSteamOption = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                settingsSection("Game installation") {
                    if let game = store.gameInstallation {
                        settingsRow("Location", value: game.appURL.path)
                        hairlineDivider
                        settingsRow("Version", value: game.version)
                        hairlineDivider
                        settingsRow("Architectures", value: game.architectures.joined(separator: ", "))
                        hairlineDivider
                        settingsRow("SHA-256", value: String(game.sha256.prefix(16)), monospaced: true)
                    } else {
                        Text("Hades II.app not found")
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                    }

                    hairlineDivider

                    HStack(spacing: 12) {
                        Button("Rescan") {
                            Task { await store.refreshGameDetection() }
                        }
                        Button("Choose Hades II.app") {
                            showingGamePicker = true
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }

                settingsSection("Launch") {
                    HStack(spacing: 16) {
                        Text("Launch mode")
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(.primary)

                        Spacer(minLength: 16)

                        GlassSegmentedPicker(
                            options: LaunchMode.allCases,
                            selection: $store.launchMode,
                            title: \.title
                        )
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                    if store.launchMode == .steam {
                        hairlineDivider

                        settingsRow(
                            "Steam options",
                            value: store.isSteamLaunchOptionConfigured ? "Configured" : "Not configured",
                            valueColor: store.isSteamLaunchOptionConfigured ? TartarusTheme.accent : .secondary
                        )

                        hairlineDivider

                        settingsRow("Launch option", value: store.steamLaunchOption, monospaced: true)

                        hairlineDivider

                        HStack(spacing: 12) {
                            if !store.isSteamLaunchOptionConfigured {
                                Button(store.isConfiguringSteam ? "Configuring..." : "Auto-configure Steam") {
                                    Task { await store.configureSteamLaunchOption() }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(TartarusTheme.accent)
                                .disabled(store.isConfiguringSteam)
                            }

                            Button(copiedSteamOption ? "Copied" : "Copy launch option") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(store.steamLaunchOption, forType: .string)
                                copiedSteamOption = true
                                Task {
                                    try? await Task.sleep(for: .seconds(1.5))
                                    copiedSteamOption = false
                                }
                            }

                            Button("Recheck") {
                                store.refreshSteamLaunchStatus()
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }
                }

                settingsSection("Mod updates") {
                    HStack(spacing: 16) {
                        Text("Update mode")
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(.primary)

                        Spacer(minLength: 16)

                        GlassSegmentedPicker(
                            options: ModUpdateMode.allCases,
                            selection: Binding(
                                get: { store.modUpdateMode },
                                set: { store.setModUpdateMode($0) }
                            ),
                            title: \.title
                        )
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)

                    hairlineDivider

                    settingsRow(
                        "Status",
                        value: updateStatusText,
                        valueColor: updateStatusColor
                    )

                    hairlineDivider

                    HStack(spacing: 12) {
                        Button(store.isCheckingForUpdates ? "Checking..." : "Check for updates") {
                            Task { await store.checkForUpdates() }
                        }
                        .disabled(store.isCheckingForUpdates || store.isUpdatingMods)

                        if !store.availableUpdates.isEmpty {
                            Button(store.isUpdatingMods ? "Updating..." : "Update all") {
                                Task { await store.updateAllMods() }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(TartarusTheme.accent)
                            .disabled(store.isBusyModifyingMods || store.isGameRunning)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }

                settingsSection("Native loader") {
                    if let dylib = store.loaderDylibURL {
                        settingsRow("Library", value: dylib.path)
                    } else {
                        Text("libHell2Modding.dylib missing")
                            .foregroundStyle(.red)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                    }
                }

                settingsSection("Binary signing") {
                    if let status = store.patchStatus {
                        settingsRow(
                            "Injection",
                            value: status.isInjectionReady ? "Ready" : "Patch required",
                            valueColor: status.isInjectionReady ? TartarusTheme.accent : .secondary
                        )
                        hairlineDivider
                        settingsRow("Details", value: status.detail)
                        hairlineDivider
                        settingsRow("Vanilla backup", value: status.hasBackup ? "Available" : "None")

                        if !status.isInjectionReady || status.hasBackup {
                            hairlineDivider

                            HStack(spacing: 12) {
                                if !status.isInjectionReady {
                                    Button("Patch binary") {
                                        showingPatchConfirm = true
                                    }
                                    .disabled(store.gameInstallation == nil)
                                }

                                if status.hasBackup {
                                    Button("Restore vanilla binary") {
                                        Task { await store.restoreVanillaBinary() }
                                    }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                        }
                    } else {
                        settingsRow("Injection", value: "Unavailable")
                    }
                }

                settingsSection("Mod library") {
                    settingsRow("Stored mods", value: "\(store.storedMods.count)")

                    if let dir = store.storeDirectory {
                        hairlineDivider
                        settingsRow("Location", value: dir.path, monospaced: true)
                    }

                    hairlineDivider

                    HStack(spacing: 12) {
                        Button("Reveal in Finder") {
                            if let dir = store.storeDirectory {
                                NSWorkspace.shared.activateFileViewerSelecting([dir])
                            }
                        }
                        .disabled(store.storeDirectory == nil)

                        Button("Clean up unused") {
                            Task { await store.cleanUpModLibrary() }
                        }
                        .disabled(store.isBusyModifyingMods || store.isGameRunning)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }

                settingsSection("Profiles") {
                    ForEach(Array(store.profiles.enumerated()), id: \.element.id) { index, profile in
                        if index > 0 {
                            hairlineDivider
                        }
                        profileRow(profile)
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 112)
        }
        .navigationTitle("Settings")
        .fileImporter(
            isPresented: $showingGamePicker,
            allowedContentTypes: [.applicationBundle],
            allowsMultipleSelection: false
        ) { result in
            if case let .success(urls) = result, let url = urls.first {
                Task { await store.setCustomGamePath(url) }
            }
        }
        .confirmationDialog(
            "Strip signature and ad-hoc sign Hades II?",
            isPresented: $showingPatchConfirm,
            titleVisibility: .visible
        ) {
            Button("Patch binary") {
                Task { await store.patchBinary(force: true) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(
            "Delete \(profilePendingDeletion?.name ?? "profile")?",
            isPresented: Binding(
                get: { profilePendingDeletion != nil },
                set: { if !$0 { profilePendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let profile = profilePendingDeletion {
                    profilePendingDeletion = nil
                    Task { await store.deleteProfile(profile) }
                }
            }
            Button("Cancel", role: .cancel) {
                profilePendingDeletion = nil
            }
        } message: {
            Text("This permanently deletes the profile folder and its installed mods.")
        }
    }

    private func profileRow(_ profile: ModProfile) -> some View {
        let isActive = profile.id == store.activeProfile?.id
        let dir = store.profileDirectories[profile.id]
        let canDelete = store.profiles.count > 1 && !(store.isGameRunning && isActive)
        let modCountLabel = profile.mods.count == 1 ? "1 mod" : "\(profile.mods.count) mods"

        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(profile.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)

                    if isActive {
                        Text("Active")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(TartarusTheme.accent)
                    }

                    Text(modCountLabel)
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                if let dir {
                    Text(dir.path)
                        .font(.system(size: 12).monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                Button {
                    if let dir {
                        NSWorkspace.shared.activateFileViewerSelecting([dir])
                    }
                } label: {
                    Image(systemName: "folder")
                        .frame(width: 20, height: 20)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .disabled(dir == nil)
                .help("Reveal in Finder")

                Button {
                    profilePendingDeletion = profile
                } label: {
                    Image(systemName: "trash")
                        .frame(width: 20, height: 20)
                        .foregroundStyle(canDelete ? TartarusTheme.softDanger : Color.secondary.opacity(0.4))
                }
                .buttonStyle(.borderless)
                .disabled(!canDelete)
                .help(canDelete ? "Delete profile" : (store.profiles.count <= 1 ? "At least one profile must remain" : "Stop the game before deleting the active profile"))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func settingsSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .padding(.leading, 4)

            VStack(alignment: .leading, spacing: 0) {
                content()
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
        }
    }

    private func settingsRow(
        _ label: String,
        value: String,
        monospaced: Bool = false,
        valueColor: Color = .secondary
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 20) {
            Text(label)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(.primary)

            Spacer(minLength: 16)

            Text(value)
                .font(monospaced ? .system(size: 12).monospaced() : .system(size: 13))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var updateStatusText: String {
        if store.isUpdatingMods {
            return "Updating mods..."
        }
        if store.isCheckingForUpdates {
            return "Checking..."
        }
        let count = store.availableUpdates.count
        if count > 0 {
            return count == 1 ? "1 update available" : "\(count) updates available"
        }
        if let checked = store.lastUpdateCheckDate {
            return "Up to date · \(checked.formatted(date: .omitted, time: .shortened))"
        }
        return "Not checked"
    }

    private var updateStatusColor: Color {
        if store.isUpdatingMods || !store.availableUpdates.isEmpty {
            return TartarusTheme.accent
        }
        return .secondary
    }

    private var hairlineDivider: some View {
        Rectangle()
            .fill(TartarusTheme.hairline)
            .frame(height: 1)
    }
}

struct GlassSegmentedPicker<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    let title: (Option) -> String

    @State private var dragOriginOffset: CGFloat?
    @State private var dragOffset: CGFloat?
    @State private var isDragging = false

    private let segmentWidth: CGFloat = 80
    private let segmentHeight: CGFloat = 28
    private let trackPadding: CGFloat = 2

    private var selectedIndex: Int {
        options.firstIndex(of: selection) ?? 0
    }

    private var restingOffset: CGFloat {
        CGFloat(selectedIndex) * segmentWidth
    }

    private var clampedOffset: CGFloat {
        Self.clampedOffset(dragOffset ?? restingOffset, segmentWidth: segmentWidth, count: options.count)
    }

    var body: some View {
        let innerWidth = CGFloat(max(options.count, 1)) * segmentWidth

        ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                ForEach(options) { option in
                    Text(title(option))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: segmentWidth, height: segmentHeight)
                }
            }
            .frame(width: innerWidth, height: segmentHeight)

            if !options.isEmpty {
                HStack(spacing: 0) {
                    ForEach(options) { option in
                        Text(title(option))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: segmentWidth, height: segmentHeight)
                    }
                }
                .frame(width: innerWidth, height: segmentHeight, alignment: .leading)
                .offset(x: -clampedOffset)
                .frame(width: segmentWidth, height: segmentHeight, alignment: .leading)
                .clipShape(Capsule())
                .tartarusGlassSurface(in: Capsule(), interactive: true, tint: TartarusTheme.accent.opacity(0.82))
                .offset(x: clampedOffset)
                .allowsHitTesting(false)
            }
        }
        .frame(width: innerWidth, height: segmentHeight)
        .contentShape(Capsule())
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { value in
                    guard !options.isEmpty else { return }
                    if !isDragging && abs(value.translation.width) >= 3 {
                        isDragging = true
                        if value.startLocation.x >= restingOffset && value.startLocation.x <= restingOffset + segmentWidth {
                            dragOriginOffset = restingOffset
                        } else {
                            let startIdx = Self.segmentIndex(
                                forLocationX: value.startLocation.x,
                                segmentWidth: segmentWidth,
                                count: options.count
                            )
                            dragOriginOffset = CGFloat(startIdx) * segmentWidth
                        }
                    }
                    if isDragging {
                        let origin = dragOriginOffset ?? restingOffset
                        dragOffset = Self.clampedOffset(
                            origin + value.translation.width,
                            segmentWidth: segmentWidth,
                            count: options.count
                        )
                    }
                }
                .onEnded { value in
                    guard !options.isEmpty else { return }
                    let targetIndex: Int
                    if isDragging {
                        targetIndex = Self.snappedIndex(
                            forOffset: dragOffset ?? restingOffset,
                            segmentWidth: segmentWidth,
                            count: options.count
                        )
                    } else {
                        targetIndex = Self.segmentIndex(
                            forLocationX: value.location.x,
                            segmentWidth: segmentWidth,
                            count: options.count
                        )
                    }

                    withAnimation(.easeOut(duration: 0.18)) {
                        if options.indices.contains(targetIndex) {
                            selection = options[targetIndex]
                        }
                        dragOffset = nil
                        dragOriginOffset = nil
                        isDragging = false
                    }
                }
        )
        .padding(trackPadding)
        .background(
            Capsule()
                .fill(TartarusTheme.controlFill)
        )
        .overlay(
            Capsule()
                .stroke(TartarusTheme.hairline, lineWidth: 1)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityValue(title(selection))
        .accessibilityAddTraits(.isButton)
        .accessibilityAdjustableAction { direction in
            guard options.count > 1 else { return }
            let current = selectedIndex
            let next: Int
            switch direction {
            case .increment:
                next = min(options.count - 1, current + 1)
            case .decrement:
                next = max(0, current - 1)
            @unknown default:
                return
            }
            withAnimation(.easeOut(duration: 0.18)) {
                selection = options[next]
            }
        }
    }

    static func clampedOffset(_ rawOffset: CGFloat, segmentWidth: CGFloat, count: Int) -> CGFloat {
        guard count > 1, segmentWidth > 0 else { return 0 }
        let maxOffset = CGFloat(count - 1) * segmentWidth
        return min(max(0, rawOffset), maxOffset)
    }

    static func segmentIndex(forLocationX x: CGFloat, segmentWidth: CGFloat, count: Int) -> Int {
        guard count > 1, segmentWidth > 0 else { return 0 }
        let raw = Int(floor(x / segmentWidth))
        return min(max(0, raw), count - 1)
    }

    static func snappedIndex(forOffset offset: CGFloat, segmentWidth: CGFloat, count: Int) -> Int {
        guard count > 1, segmentWidth > 0 else { return 0 }
        let clamped = clampedOffset(offset, segmentWidth: segmentWidth, count: count)
        let raw = Int((clamped / segmentWidth).rounded())
        return min(max(0, raw), count - 1)
    }
}
