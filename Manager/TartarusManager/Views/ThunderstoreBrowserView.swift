import AppKit
import SwiftUI

struct ThunderstoreBrowserView: View {
    @Bindable var store: AppStore

    var body: some View {
        HSplitView {
            ThunderstorePackageListView(store: store)
                .frame(minWidth: 260, idealWidth: 360)

            ThunderstorePackageDetailView(store: store)
                .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Thunderstore")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await store.loadCatalog(forceRefresh: true) }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(store.isLoadingCatalog)
            }
        }
        .onChange(of: store.selectedPackageID) { _, newValue in
            guard let id = newValue,
                  let pkg = store.activeCatalog.first(where: { $0.id == id }) else {
                return
            }
            Task { await store.loadReadme(for: pkg) }
        }
        .onAppear {
            store.startCompatibilitySweepIfNeeded()
        }
        .onDisappear {
            store.stopCompatibilitySweep()
        }
        .onChange(of: store.catalog.count) { _, _ in
            store.startCompatibilitySweepIfNeeded()
        }
    }
}

private struct ThunderstorePackageListView: View {
    @Bindable var store: AppStore
    @State private var searchText = ""

    private var filteredPackages: [ThunderstorePackage] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let active = store.activeCatalog
        guard !query.isEmpty else { return active }
        return active.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.owner.localizedCaseInsensitiveContains(query)
                || ($0.latestVersion?.description.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    var body: some View {
        let packages = filteredPackages
        let selectedID = packages.first { $0.id == store.selectedPackageID }?.id ?? packages.first?.id
        let installedIDs = Set((store.activeProfile?.mods ?? []).map { $0.id.lowercased() })
        let updateIDs = Set(store.availableUpdates.map { $0.id.lowercased() })

        ZStack {
            if store.isLoadingCatalog && store.activeCatalog.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if packages.isEmpty {
                Text("No mods found")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(packages) { pkg in
                            let key = pkg.fullName.lowercased()
                            Button {
                                store.selectedPackageID = pkg.id
                            } label: {
                                ThunderstorePackageRow(
                                    package: pkg,
                                    isSelected: pkg.id == selectedID,
                                    isInstalled: installedIDs.contains(key),
                                    hasUpdate: updateIDs.contains(key),
                                    compatibility: store.compatibility(for: pkg)
                                )
                                .equatable()
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 4)
                    .padding(.bottom, 112)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .top, spacing: 0) {
            ThunderstoreSearchField(text: $searchText, prompt: "Search")
                .padding(.leading, 12)
                .padding(.trailing, 20)
                .padding(.top, 10)
                .padding(.bottom, 8)
        }
    }
}

private struct ThunderstorePackageRow: View, Equatable {
    let package: ThunderstorePackage
    let isSelected: Bool
    let isInstalled: Bool
    let hasUpdate: Bool
    let compatibility: ModCompatibility?

    var body: some View {
        HStack(spacing: 12) {
            CachedAsyncImage(url: URL(string: package.latestVersion?.icon ?? "")) { image in
                image.resizable().aspectRatio(contentMode: .fill)
            } placeholder: {
                Image(systemName: "shippingbox")
                    .foregroundStyle(.secondary)
            } failure: {
                Image(systemName: "shippingbox")
                    .foregroundStyle(.secondary)
            }
            .frame(width: 32, height: 32)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(TartarusTheme.hairline, lineWidth: 1)
            )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(package.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    if hasUpdate {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.caption)
                            .foregroundStyle(TartarusTheme.accent)
                            .help("Update available")
                    } else if isInstalled {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(TartarusTheme.accent)
                    }
                    if case .incompatibleWindows = compatibility {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(TartarusTheme.softDanger)
                            .help("Contains Windows binaries")
                    }
                }
                HStack(spacing: 8) {
                    Text(package.owner)
                        .lineLimit(1)
                    if let ver = package.latestVersion?.versionNumber {
                        Text("v\(ver)")
                            .monospacedDigit()
                    }
                    if compatibility == .nativeProvided {
                        Text("Built-in")
                            .font(.caption2)
                    } else if compatibility == .managerNotNeeded {
                        Text("Windows tool")
                            .font(.caption2)
                    } else if compatibility == .nativeShim {
                        Text("Adapted")
                            .font(.caption2)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Text(package.totalDownloads.formatted())
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? TartarusTheme.accentSubtle : .clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: 8))
    }
}

private struct ThunderstorePackageDetailView: View {
    @Bindable var store: AppStore

    @MainActor
    private static let isoWithFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    @MainActor
    private static let isoStandard: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    @ViewBuilder
    var body: some View {
        if let pkg = store.selectedPackage, let latest = pkg.latestVersion {
            let isInstalled = store.activeProfile?.mods.contains { $0.id.caseInsensitiveCompare(pkg.fullName) == .orderedSame } ?? false
            let pendingUpdate = store.availableUpdates.first { $0.package.fullName.caseInsensitiveCompare(pkg.fullName) == .orderedSame }
            let isInstalling = store.installingPackageID == pkg.id
            let isUpdatingThisMod = pendingUpdate.map { update in
                store.updatingModIDs.contains { $0.caseInsensitiveCompare(update.id) == .orderedSame }
            } ?? false
            let installedIDs = Set((store.activeProfile?.mods ?? []).map { $0.id.lowercased() })
            let readmeText = store.selectedPackageReadme?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let summaryText = latest.description.trimmingCharacters(in: .whitespacesAndNewlines)
            let storeURL = validWebURL(pkg.packageURL)
            let webURL = validWebURL(latest.websiteURL).flatMap { $0 == storeURL ? nil : $0 }
            let compat = store.selectedPackageCompatibility

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(alignment: .center, spacing: 16) {
                        CachedAsyncImage(url: URL(string: latest.icon)) { image in
                            image.resizable().aspectRatio(contentMode: .fill)
                        } placeholder: {
                            Image(systemName: "shippingbox")
                                .foregroundStyle(.secondary)
                        } failure: {
                            Image(systemName: "shippingbox")
                                .foregroundStyle(.secondary)
                        }
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(TartarusTheme.hairline, lineWidth: 1)
                        )

                        VStack(alignment: .leading, spacing: 4) {
                            Text(pkg.name)
                                .font(.title2.weight(.semibold))
                            Text("\(pkg.owner) · v\(latest.versionNumber)")
                                .font(.callout)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        if let pendingUpdate {
                            Button {
                                Task { await store.updateMod(pendingUpdate) }
                            } label: {
                                if isUpdatingThisMod || isInstalling {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Text("Update to v\(pendingUpdate.latestVersion)")
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(TartarusTheme.accent)
                            .disabled(store.isBusyModifyingMods || store.isGameRunning)
                        } else {
                            Button {
                                Task { await store.installPackageWithDependencies(pkg) }
                            } label: {
                                if isInstalling {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Text(isInstalled ? "Reinstall" : "Install with dependencies")
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(TartarusTheme.accent)
                            .disabled(store.isBusyModifyingMods)
                        }
                    }

                    HStack(spacing: 12) {
                        Label(pkg.totalDownloads.formatted(), systemImage: "arrow.down.circle")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)

                        if latest.fileSize > 0 {
                            Text(ByteCountFormatter.string(fromByteCount: Int64(latest.fileSize), countStyle: .file))
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }

                        if let updatedDate = formattedUpdatedDate(pkg.dateUpdated) {
                            Text(updatedDate)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if !pkg.categories.isEmpty {
                            Text(pkg.categories.joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        if let compat {
                            compatibilityBadge(compat)
                        }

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

                    if !summaryText.isEmpty && !readmeText.isEmpty && readmeText != summaryText {
                        Text(summaryText)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }

                    if case let .incompatibleWindows(files) = compat {
                        windowsBinaryWarningCard(files: files)
                    }

                    if !latest.dependencies.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Dependencies")
                                .font(.subheadline.weight(.semibold))

                            ForEach(latest.dependencies, id: \.self) { dep in
                                let spec = DependencySpec.parse(dep)
                                let depKey = spec?.fullName.lowercased() ?? dep.lowercased()
                                HStack {
                                    Text(dep)
                                        .font(.caption.monospaced())
                                    Spacer()
                                    if ThunderstoreAPI.nativeProvidedPackages.contains(depKey) {
                                        Text("Provided by native loader")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    } else if installedIDs.contains(depKey) {
                                        Text("Installed")
                                            .font(.caption)
                                            .foregroundStyle(TartarusTheme.accent)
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

                    MarkdownDocumentView(markdown: readmeText.isEmpty ? summaryText : readmeText)
                        .equatable()
                }
                .padding(24)
                .padding(.bottom, 112)
            }
        } else {
            Text("Select a package")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    private func formattedUpdatedDate(_ isoString: String) -> String? {
        if let date = Self.isoWithFractional.date(from: isoString) {
            return date.formatted(date: .abbreviated, time: .omitted)
        }
        if let date = Self.isoStandard.date(from: isoString) {
            return date.formatted(date: .abbreviated, time: .omitted)
        }
        return nil
    }

    @ViewBuilder
    private func compatibilityBadge(_ compat: ModCompatibility) -> some View {
        switch compat {
        case .compatible:
            Label("macOS compatible", systemImage: "checkmark.circle")
                .font(.caption)
                .foregroundStyle(TartarusTheme.accent)
        case .nativeProvided:
            Label("Provided by native loader", systemImage: "checkmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .managerNotNeeded:
            Label("Not needed with Tartarus", systemImage: "minus.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .nativeShim:
            Label("Adapted for macOS", systemImage: "checkmark.circle")
                .font(.caption)
                .foregroundStyle(TartarusTheme.accent)
        case .incompatibleWindows:
            Label("Windows binaries", systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(TartarusTheme.softDanger)
        case .unverified:
            Label("Unverified archive", systemImage: "questionmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func windowsBinaryWarningCard(files: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .frame(width: 16, height: 16)
                    .foregroundStyle(TartarusTheme.softDanger)

                Text("Windows binaries detected")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
            }

            Text("These files cannot run in native macOS Hades II:")
                .font(.caption)
                .foregroundStyle(.secondary)

            ForEach(files, id: \.self) { file in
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
}

private struct ThunderstoreSearchField: View {
    @Binding var text: String
    let prompt: String
    @State private var isFocused = false
    @State private var focusRequestID = 0

    var body: some View {
        TartarusGlassContainer {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .allowsHitTesting(false)

                ThunderstoreSearchInputRepresentable(
                    text: $text,
                    prompt: prompt,
                    isFocused: $isFocused,
                    focusRequestID: focusRequestID
                )
                .frame(maxWidth: .infinity)
                .frame(height: 18)

                if !text.isEmpty {
                    Button {
                        text = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear search")
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32)
            .background(
                Color.clear
                    .contentShape(Capsule())
                    .onTapGesture {
                        focusRequestID += 1
                    }
            )
            .tartarusGlassSurface(in: Capsule(), interactive: true)
            .overlay(
                Capsule()
                    .stroke(
                        isFocused ? TartarusTheme.accent.opacity(0.65) : .clear,
                        lineWidth: 1
                    )
                    .allowsHitTesting(false)
            )
        }
    }
}

final class ThunderstoreSearchInputField: NSTextField {
    var onFocusChange: ((Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        isBordered = false
        isBezeled = false
        drawsBackground = false
        focusRingType = .none
        usesSingleLineMode = true
        lineBreakMode = .byClipping
        font = .systemFont(ofSize: 13)
        textColor = .labelColor
        cell?.wraps = false
        cell?.isScrollable = true
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    func applyFieldEditorStyle() {
        guard let editor = currentEditor() as? NSTextView else { return }
        editor.insertionPointColor = TartarusTheme.nsAccent
        editor.selectedTextAttributes = [
            .backgroundColor: TartarusTheme.nsAccentSelection,
            .foregroundColor: NSColor.labelColor,
        ]
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            applyFieldEditorStyle()
            onFocusChange?(true)
        }
        return accepted
    }

    override func textDidBeginEditing(_ notification: Notification) {
        super.textDidBeginEditing(notification)
        applyFieldEditorStyle()
    }

    override func textDidChange(_ notification: Notification) {
        super.textDidChange(notification)
        applyFieldEditorStyle()
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        onFocusChange?(false)
    }
}

private struct ThunderstoreSearchInputRepresentable: NSViewRepresentable {
    @Binding var text: String
    let prompt: String
    @Binding var isFocused: Bool
    let focusRequestID: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> ThunderstoreSearchInputField {
        let field = ThunderstoreSearchInputField(frame: .zero)
        field.placeholderString = prompt
        field.stringValue = text
        field.delegate = context.coordinator
        field.onFocusChange = { [weak coordinator = context.coordinator, weak field] focused in
            coordinator?.handleFocusChange(focused, for: field)
        }
        return field
    }

    func updateNSView(_ nsView: ThunderstoreSearchInputField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if nsView.placeholderString != prompt {
            nsView.placeholderString = prompt
        }
        if focusRequestID != context.coordinator.lastFocusRequestID {
            context.coordinator.lastFocusRequestID = focusRequestID
            if nsView.currentEditor() == nil {
                DispatchQueue.main.async { [weak nsView] in
                    guard let nsView, nsView.currentEditor() == nil else { return }
                    nsView.window?.makeFirstResponder(nsView)
                }
            }
        }
    }

    static func dismantleNSView(_ nsView: ThunderstoreSearchInputField, coordinator: Coordinator) {
        coordinator.removeOutsideClickMonitor()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: ThunderstoreSearchInputRepresentable
        var lastFocusRequestID = 0
        nonisolated(unsafe) private var outsideClickMonitor: Any?

        init(parent: ThunderstoreSearchInputRepresentable) {
            self.parent = parent
        }

        deinit {
            if let monitor = outsideClickMonitor {
                NSEvent.removeMonitor(monitor)
            }
        }

        func handleFocusChange(_ focused: Bool, for textField: ThunderstoreSearchInputField?) {
            if parent.isFocused != focused {
                parent.isFocused = focused
            }

            if focused {
                guard outsideClickMonitor == nil, let textField else { return }
                outsideClickMonitor = NSEvent.addLocalMonitorForEvents(
                    matching: [.leftMouseDown, .rightMouseDown]
                ) { [weak self, weak textField] event in
                    MainActor.assumeIsolated {
                        guard let self,
                              let textField,
                              let window = textField.window,
                              event.window === window else {
                            return
                        }
                        let point = textField.convert(event.locationInWindow, from: nil)
                        if !textField.bounds.insetBy(dx: -32, dy: -7).contains(point) {
                            window.makeFirstResponder(nil)
                            self.handleFocusChange(false, for: textField)
                        }
                    }
                    return event
                }
            } else {
                removeOutsideClickMonitor()
            }
        }

        func removeOutsideClickMonitor() {
            if let monitor = outsideClickMonitor {
                NSEvent.removeMonitor(monitor)
                outsideClickMonitor = nil
            }
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? ThunderstoreSearchInputField else { return }
            parent.text = field.stringValue
            field.applyFieldEditorStyle()
        }

        func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                control.window?.makeFirstResponder(nil)
                handleFocusChange(false, for: control as? ThunderstoreSearchInputField)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                if let field = control as? ThunderstoreSearchInputField, !field.stringValue.isEmpty {
                    field.stringValue = ""
                    parent.text = ""
                }
                control.window?.makeFirstResponder(nil)
                handleFocusChange(false, for: control as? ThunderstoreSearchInputField)
                return true
            default:
                return false
            }
        }
    }
}
