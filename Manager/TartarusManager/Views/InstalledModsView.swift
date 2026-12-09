import SwiftUI
import UniformTypeIdentifiers

struct InstalledModsView: View {
    @Bindable var store: AppStore
    @State private var searchText = ""
    @State private var isDropTargeted = false
    @State private var showingImporter = false
    @State private var showingLibrarySheet = false
    @State private var modPendingRemoval: InstalledMod?
    @State private var modShowingDetails: InstalledMod?

    private var filteredMods: [InstalledMod] {
        let mods = store.activeProfile?.mods ?? []
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return mods }
        return mods.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.owner.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        let missing = store.activeProfile?.missingDependencies() ?? []
        let updates = store.availableUpdates
        let updatesByID = Dictionary(uniqueKeysWithValues: updates.map { ($0.id.lowercased(), $0) })
        Group {
            if let mods = store.activeProfile?.mods, !mods.isEmpty {
                VStack(spacing: 0) {
                    if store.needsFirstLaunchSetup && !store.setupBannerDismissed {
                        firstLaunchSetupBanner
                    }
                    if !updates.isEmpty {
                        updatesAvailableBanner(updates)
                    }
                    if !missing.isEmpty {
                        missingDependenciesBanner(missing)
                    }
                    List(filteredMods) { mod in
                        modRow(mod, update: updatesByID[mod.id.lowercased()])
                    }
                    .listStyle(.inset)
                    .contentMargins(.bottom, 112, for: .scrollContent)
                }
            } else {
                VStack(spacing: 0) {
                    if store.needsFirstLaunchSetup && !store.setupBannerDismissed {
                        firstLaunchSetupBanner
                    }
                    emptyState
                }
            }
        }
        .navigationTitle("Installed mods")
        .searchable(text: $searchText, placement: .toolbarPrincipal, prompt: "Search")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Task { await store.checkForUpdates() }
                } label: {
                    Label("Check for updates", systemImage: "arrow.clockwise")
                }
                .disabled(store.isCheckingForUpdates || store.isUpdatingMods)
                .help("Check for mod updates")

                Button {
                    showingLibrarySheet = true
                } label: {
                    Label("Add from library", systemImage: "books.vertical")
                }
                .disabled(store.storedMods.isEmpty || store.isGameRunning)
                .help(store.storedMods.isEmpty ? "No mods in shared library yet" : "Add mods from shared library")

                Button {
                    showingImporter = true
                } label: {
                    Label("Import .zip", systemImage: "square.and.arrow.down")
                }
            }
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.zip],
            allowsMultipleSelection: false
        ) { result in
            if case let .success(urls) = result, let url = urls.first {
                Task { await store.importLocalZip(url) }
            }
        }
        .confirmationDialog(
            "Remove \(modPendingRemoval?.name ?? "mod")?",
            isPresented: Binding(
                get: { modPendingRemoval != nil },
                set: { if !$0 { modPendingRemoval = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                if let mod = modPendingRemoval {
                    modPendingRemoval = nil
                    Task { await store.removeMod(mod) }
                }
            }
            Button("Cancel", role: .cancel) {
                modPendingRemoval = nil
            }
        } message: {
            let dependents = modPendingRemoval.flatMap { store.activeProfile?.enabledDependents(of: $0.id) } ?? []
            if !dependents.isEmpty {
                Text("Required by \(dependents.map(\.name).joined(separator: ", ")). Removing it will prevent those mods from loading.")
            } else {
                Text("This deletes the mod files from the active profile.")
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(TartarusTheme.accent, lineWidth: 2)
                    .padding(16)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
        .sheet(item: $modShowingDetails) { mod in
            InstalledModDetailSheet(store: store, mod: mod)
        }
        .sheet(isPresented: $showingLibrarySheet) {
            SharedLibrarySheet(store: store)
        }
    }

    private var firstLaunchSetupBanner: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "wrench.and.screwdriver")
                    .frame(width: 16, height: 16)
                    .foregroundStyle(TartarusTheme.accent)

                Text("Setup required")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)

                Spacer(minLength: 12)

                Button {
                    store.setupBannerDismissed = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.borderless)
                .help("Dismiss setup banner")
            }

            Rectangle()
                .fill(TartarusTheme.hairline)
                .frame(height: 1)

            VStack(alignment: .leading, spacing: 8) {
                if store.gameInstallation == nil {
                    HStack(spacing: 12) {
                        Text("Hades II.app not found")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)

                        Spacer(minLength: 8)

                        Button("Open Settings") {
                            store.destination = .settings
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                if store.patchStatus?.isInjectionReady == false {
                    HStack(spacing: 12) {
                        Text("Game binary requires ad-hoc signing for mod injection")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)

                        Spacer(minLength: 8)

                        Button(store.isPatchingBinary ? "Patching..." : "Patch binary") {
                            Task { await store.patchBinary(force: true) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .tint(TartarusTheme.accent)
                        .disabled(store.isPatchingBinary || store.gameInstallation == nil)
                    }
                }

                if store.launchMode == .steam && !store.isSteamLaunchOptionConfigured {
                    HStack(spacing: 12) {
                        Text("Steam launch option not configured (quit Steam first)")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)

                        Spacer(minLength: 8)

                        Button(store.isConfiguringSteam ? "Configuring..." : "Auto-configure Steam") {
                            Task { await store.configureSteamLaunchOption() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .tint(TartarusTheme.accent)
                        .disabled(store.isConfiguringSteam)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(TartarusTheme.controlFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(TartarusTheme.hairline, lineWidth: 1)
        )
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    private func missingDependenciesBanner(_ missing: [MissingDependencyIssue]) -> some View {
        let disabledCount = missing.filter(\.isInstalledButDisabled).count
        let title: String
        if disabledCount == missing.count {
            title = missing.count == 1 ? "Disabled dependency" : "Disabled dependencies"
        } else if disabledCount == 0 {
            title = missing.count == 1 ? "Missing dependency" : "Missing dependencies"
        } else {
            title = "Unresolved dependencies"
        }

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .frame(width: 16, height: 16)
                    .foregroundStyle(TartarusTheme.softDanger)

                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)

                Spacer(minLength: 12)

                Button(store.isRepairingDependencies ? "Fixing..." : "Fix dependencies") {
                    Task { await store.repairMissingDependencies() }
                }
                .buttonStyle(.borderedProminent)
                .tint(TartarusTheme.accent)
                .disabled(store.isRepairingDependencies || store.isBusyModifyingMods)
            }

            Rectangle()
                .fill(TartarusTheme.hairline)
                .frame(height: 1)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(missing) { issue in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(issue.dependencyID)
                            .font(.system(size: 12, weight: .medium).monospaced())
                            .foregroundStyle(.primary)

                        Text(issue.isInstalledButDisabled ? "Disabled" : "Missing")
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(TartarusTheme.softDanger)

                        Text("·")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)

                        Text("Needed by \(issue.requiredBy.joined(separator: ", "))")
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)

                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(TartarusTheme.controlFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(TartarusTheme.hairline, lineWidth: 1)
        )
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    private func updatesAvailableBanner(_ updates: [ModUpdate]) -> some View {
        let displayedUpdates = Array(updates.prefix(5))
        let remainingCount = updates.count - displayedUpdates.count

        return TartarusGlassContainer {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.down.circle")
                        .frame(width: 16, height: 16)
                        .foregroundStyle(TartarusTheme.accent)

                    Text(updates.count == 1 ? "1 mod update available" : "\(updates.count) mod updates available")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)

                    Spacer(minLength: 12)

                    Button(store.isUpdatingMods ? "Updating..." : "Update all") {
                        Task { await store.updateAllMods() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(TartarusTheme.accent)
                    .disabled(store.isBusyModifyingMods || store.isGameRunning)
                    .help(store.isGameRunning ? "Stop the game before updating mods" : "Download and install all mod updates")
                }

                Rectangle()
                    .fill(TartarusTheme.hairline)
                    .frame(height: 1)

                VStack(alignment: .leading, spacing: 8) {
                    ForEach(displayedUpdates) { update in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(update.mod.name)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Text("v\(update.currentVersion)")
                                .font(.system(size: 12).monospaced())
                                .monospacedDigit()
                                .foregroundStyle(.secondary)

                            Text("→")
                                .font(.system(size: 12))
                                .foregroundStyle(.tertiary)

                            Text("v\(update.latestVersion)")
                                .font(.system(size: 12).monospaced())
                                .monospacedDigit()
                                .foregroundStyle(TartarusTheme.accent)

                            Spacer(minLength: 0)
                        }
                    }

                    if remainingCount > 0 {
                        Text("\(remainingCount) more")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .tartarusGlassSurface(in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(TartarusTheme.hairline, lineWidth: 1)
            )
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    private func modRow(_ mod: InstalledMod, update: ModUpdate?) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "shippingbox")
                .frame(width: 20, height: 20)
                .foregroundStyle(mod.isEnabled ? TartarusTheme.accent : .secondary)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(mod.name)
                        .font(.body.weight(.medium))
                    Text("v\(mod.version)")
                        .font(.caption.monospaced())
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    if let update {
                        Text("→ v\(update.latestVersion)")
                            .font(.caption.monospaced())
                            .monospacedDigit()
                            .foregroundStyle(TartarusTheme.accent)
                    }
                    if !mod.detectedWindowsBinaries.isEmpty {
                        WindowsBinaryWarningButton(files: mod.detectedWindowsBinaries)
                    }
                }
                Text(mod.owner)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            if !mod.dependencies.isEmpty {
                Text("\(mod.dependencies.count) deps")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            if let update {
                if store.updatingModIDs.contains(mod.id) {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 20, height: 20)
                } else {
                    Button("Update") {
                        Task { await store.updateMod(update) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(TartarusTheme.accent)
                    .disabled(store.isBusyModifyingMods || store.isGameRunning)
                    .help(store.isGameRunning ? "Stop the game before updating mods" : "Update to v\(update.latestVersion)")
                }
            }

            Button {
                modShowingDetails = mod
            } label: {
                Image(systemName: "info.circle")
                    .frame(width: 20, height: 20)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Mod details")

            Toggle("", isOn: Binding(
                get: { mod.isEnabled },
                set: { enabled in
                    Task { await store.toggleMod(mod, enabled: enabled) }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .tint(TartarusTheme.accent)

            Button {
                modPendingRemoval = mod
            } label: {
                Image(systemName: "trash")
                    .frame(width: 20, height: 20)
                    .foregroundStyle(TartarusTheme.softDanger)
            }
            .buttonStyle(.borderless)
            .help("Remove mod")
        }
        .padding(.vertical, 4)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "shippingbox")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(.secondary)

            Text("No mods installed")
                .font(.headline.weight(.medium))

            HStack(spacing: 12) {
                Button("Browse Thunderstore") {
                    store.destination = .browse
                }
                .buttonStyle(.borderedProminent)
                .tint(TartarusTheme.accent)

                if !store.storedMods.isEmpty {
                    Button("Add from library") {
                        showingLibrarySheet = true
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.isGameRunning)
                }

                Button("Import .zip") {
                    showingImporter = true
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            accepted = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let data = item as? Data,
                      let url = URL(dataRepresentation: data, relativeTo: nil),
                      url.pathExtension.lowercased() == "zip" else {
                    return
                }
                Task { @MainActor in
                    await store.importLocalZip(url)
                }
            }
        }
        return accepted
    }
}

private struct InstalledModDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore
    let mod: InstalledMod

    @State private var readmeText: String?
    @State private var isLoadingReadme = false

    private var currentMod: InstalledMod {
        store.activeProfile?.mods.first { $0.id.caseInsensitiveCompare(mod.id) == .orderedSame } ?? mod
    }

    private var catalogPackage: ThunderstorePackage? {
        store.catalogPackage(for: currentMod.id)
    }

    var body: some View {
        let activeMod = currentMod
        let update = store.availableUpdate(for: activeMod)
        let isUpdatingThisMod = store.updatingModIDs.contains { $0.caseInsensitiveCompare(activeMod.id) == .orderedSame }
        let iconURL = catalogPackage?.latestVersion.flatMap { URL(string: $0.icon) }
        let storeURL = catalogPackage.flatMap { validWebURL($0.packageURL) }
        let webURL = catalogPackage?.latestVersion.flatMap { validWebURL($0.websiteURL) }
            .flatMap { $0 == storeURL ? nil : $0 }
        let installedLookup: [String: InstalledMod] = Dictionary(
            uniqueKeysWithValues: (store.activeProfile?.mods ?? []).map { ($0.id.lowercased(), $0) }
        )
        let resolvedReadme = (readmeText ?? catalogPackage.flatMap { store.cachedReadme(for: $0) })?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let summary = activeMod.description.trimmingCharacters(in: .whitespacesAndNewlines)

        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 16) {
                CachedAsyncImage(url: iconURL) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    Image(systemName: "shippingbox")
                        .foregroundStyle(.secondary)
                } failure: {
                    Image(systemName: "shippingbox")
                        .foregroundStyle(.secondary)
                }
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(TartarusTheme.hairline, lineWidth: 1)
                )

                VStack(alignment: .leading, spacing: 4) {
                    Text(activeMod.name)
                        .font(.title3.weight(.semibold))
                    Text("\(activeMod.owner) · v\(activeMod.version)")
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 12)

                if let update {
                    Button(isUpdatingThisMod ? "Updating..." : "Update to v\(update.latestVersion)") {
                        Task { await store.updateMod(update) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(TartarusTheme.accent)
                    .disabled(store.isBusyModifyingMods || store.isGameRunning)
                }

                if let pkg = catalogPackage {
                    Button("Open in Thunderstore") {
                        dismiss()
                        store.openPackageInThunderstore(pkg)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(TartarusTheme.accent)
                }

                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            Rectangle()
                .fill(TartarusTheme.hairline)
                .frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        Text(activeMod.source == .thunderstore ? "Thunderstore" : "Local .zip")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Text("·")
                            .font(.caption)
                            .foregroundStyle(.tertiary)

                        Text(activeMod.isEnabled ? "Enabled" : "Disabled")
                            .font(.caption)
                            .foregroundStyle(activeMod.isEnabled ? TartarusTheme.accent : .secondary)

                        Text("·")
                            .font(.caption)
                            .foregroundStyle(.tertiary)

                        Text(activeMod.installedAt.formatted(date: .abbreviated, time: .omitted))
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Spacer(minLength: 8)

                        if let storeURL {
                            Link(destination: storeURL) {
                                Label("Thunderstore", systemImage: "arrow.up.right")
                            }
                            .font(.caption)
                            .foregroundStyle(TartarusTheme.accent)
                        }

                        if let webURL {
                            Link(destination: webURL) {
                                Label("Website", systemImage: "arrow.up.right")
                            }
                            .font(.caption)
                            .foregroundStyle(TartarusTheme.accent)
                        }
                    }

                    if !activeMod.detectedWindowsBinaries.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle")
                                    .frame(width: 16, height: 16)
                                    .foregroundStyle(TartarusTheme.softDanger)

                                Text(activeMod.detectedWindowsBinaries.count == 1 ? "Windows binary detected" : "Windows binaries detected")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.primary)
                            }

                            Text("Cannot run natively on macOS. Lua parts of this mod may still work, but features calling these files will not.")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            ForEach(activeMod.detectedWindowsBinaries, id: \.self) { file in
                                Text(file)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.primary)
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(TartarusTheme.controlFill)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(TartarusTheme.hairline, lineWidth: 1)
                        )
                    }

                    if !activeMod.dependencies.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Dependencies")
                                .font(.subheadline.weight(.semibold))

                            ForEach(activeMod.dependencies, id: \.self) { dep in
                                let depKey = DependencySpec.parse(dep)?.fullName.lowercased() ?? dep.lowercased()
                                HStack {
                                    Text(dep)
                                        .font(.caption.monospaced())
                                    Spacer()
                                    if ThunderstoreAPI.nativeProvidedPackages.contains(depKey) {
                                        Text("Provided by native loader")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    } else if let installed = installedLookup[depKey] {
                                        Text(installed.isEnabled ? "Installed" : "Disabled")
                                            .font(.caption)
                                            .foregroundStyle(installed.isEnabled ? TartarusTheme.accent : TartarusTheme.softDanger)
                                    } else {
                                        Text("Missing")
                                            .font(.caption)
                                            .foregroundStyle(TartarusTheme.softDanger)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        .padding(12)
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(TartarusTheme.controlFill)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(TartarusTheme.hairline, lineWidth: 1)
                        )
                    }

                    Divider()

                    if !resolvedReadme.isEmpty {
                        MarkdownDocumentView(markdown: resolvedReadme)
                            .equatable()
                    } else if isLoadingReadme {
                        VStack(alignment: .leading, spacing: 12) {
                            if !summary.isEmpty {
                                MarkdownDocumentView(markdown: summary)
                                    .equatable()
                            }
                            ProgressView()
                                .controlSize(.small)
                        }
                    } else if !summary.isEmpty {
                        MarkdownDocumentView(markdown: summary)
                            .equatable()
                    } else {
                        Text("No description available")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(20)
            }
        }
        .frame(minWidth: 540, idealWidth: 620, minHeight: 420, idealHeight: 540)
        .task(id: mod.id) {
            readmeText = nil
            guard let pkg = catalogPackage else { return }
            if let cached = store.cachedReadme(for: pkg) {
                readmeText = cached
                return
            }
            isLoadingReadme = true
            defer { isLoadingReadme = false }
            readmeText = await store.fetchReadme(for: pkg)
        }
    }

    private func validWebURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }
}

private struct SharedLibrarySheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore
    @State private var searchText = ""

    private var filteredMods: [StoredMod] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return store.storedMods }
        return store.storedMods.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.owner.localizedCaseInsensitiveContains(query)
                || $0.modID.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        let installedByID: [String: InstalledMod] = Dictionary(
            uniqueKeysWithValues: (store.activeProfile?.mods ?? []).map { ($0.id.lowercased(), $0) }
        )
        let items = filteredMods

        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Text("Mod library")
                    .font(.title3.weight(.semibold))

                Spacer(minLength: 12)

                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            Rectangle()
                .fill(TartarusTheme.hairline)
                .frame(height: 1)

            HStack(spacing: 8) {
                TextField("Search", text: $searchText)
                    .textFieldStyle(.roundedBorder)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            Rectangle()
                .fill(TartarusTheme.hairline)
                .frame(height: 1)

            if items.isEmpty {
                Text(store.storedMods.isEmpty ? "No mods in library" : "No matching mods")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(items) { mod in
                    libraryRow(mod, installed: installedByID[mod.modID.lowercased()])
                }
                .listStyle(.inset)
            }
        }
        .frame(minWidth: 540, idealWidth: 620, minHeight: 420, idealHeight: 520)
        .task {
            await store.refreshStoredMods()
        }
    }

    private func libraryRow(_ mod: StoredMod, installed: InstalledMod?) -> some View {
        let isExactMatch = installed?.version.caseInsensitiveCompare(mod.version) == .orderedSame
        let isOtherVersion = installed != nil && !isExactMatch
        let usedIn = store.profilesUsing(mod).map(\.name)
        let isAdding = store.addingLibraryModIDs.contains(mod.id)
        let depActions: [LibraryInstallAction] = !isExactMatch
            ? (store.activeProfile.map {
                AppStore.planLibraryInstall(
                    for: mod,
                    into: $0,
                    storedMods: store.storedMods,
                    catalog: store.catalog
                ).dependencyActions
            } ?? [])
            : []
        let depSuffix = depActions.isEmpty ? "" : (depActions.count == 1 ? " (+1 dep)" : " (+\(depActions.count) deps)")
        let buttonTitle = isOtherVersion
            ? (depActions.isEmpty ? "Switch to v\(mod.version)" : "Switch\(depSuffix)")
            : "Add\(depSuffix)"
        let buttonHelp = store.isGameRunning
            ? "Stop the game before modifying mods"
            : (depActions.isEmpty
                ? "Add to active profile"
                : "Includes: \(depActions.map(\.displayName).joined(separator: ", "))")

        return HStack(spacing: 12) {
            Image(systemName: "shippingbox")
                .frame(width: 20, height: 20)
                .foregroundStyle(isExactMatch ? TartarusTheme.accent : .secondary)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(mod.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)

                    Text("v\(mod.version)")
                        .font(.caption.monospaced())
                        .monospacedDigit()
                        .foregroundStyle(.secondary)

                    if mod.source == .localZip {
                        Text("Local .zip")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if !mod.detectedWindowsBinaries.isEmpty {
                        WindowsBinaryWarningButton(files: mod.detectedWindowsBinaries)
                    }
                }

                HStack(spacing: 4) {
                    Text(mod.owner)
                    if !usedIn.isEmpty {
                        Text("· Used in \(usedIn.joined(separator: ", "))")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 12)

            if isExactMatch {
                Text("Installed")
                    .font(.caption)
                    .foregroundStyle(TartarusTheme.accent)
            } else if isAdding {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 20, height: 20)
            } else {
                Button(buttonTitle) {
                    Task { await store.installFromLibrary(mod) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(TartarusTheme.accent)
                .disabled(store.isBusyModifyingMods || store.isGameRunning)
                .help(buttonHelp)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct WindowsBinaryWarningButton: View {
    let files: [String]
    @State private var showingPopover = false

    var body: some View {
        let noun = files.count == 1 ? "binary" : "binaries"

        Button {
            showingPopover.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle")
                Text(files.count == 1 ? "Windows binary" : "Windows binaries")
            }
            .font(.caption)
            .foregroundStyle(TartarusTheme.softDanger)
        }
        .buttonStyle(.plain)
        .help("Contains Windows \(noun): \(files.joined(separator: ", "))")
        .popover(isPresented: $showingPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(TartarusTheme.softDanger)
                    Text(files.count == 1 ? "Windows binary detected" : "Windows binaries detected")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                }

                Text("Cannot run natively on macOS. Lua parts of this mod may still work, but features calling these files will not.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 4) {
                    ForEach(files, id: \.self) { file in
                        Text(file)
                            .font(.caption.monospaced())
                            .foregroundStyle(.primary)
                    }
                }
                .padding(8)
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
            .padding(12)
            .frame(width: 280)
        }
    }
}
