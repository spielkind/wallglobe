import ServiceManagement
import SwiftUI

enum Layout {
    static let width: CGFloat = 420
    static let padding: CGFloat = 14
    static var previewWidth: CGFloat { width - 2 * padding }
}

struct MenuView: View {
    @Environment(WallpaperStore.self) private var store
    @State private var showSettings: Bool

    init(showSettings: Bool = false) {
        _showSettings = State(initialValue: showSettings)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if showSettings {
                SettingsView()
            } else {
                Gallery()
            }
            if let warning = store.folderWarning {
                Label(warning, systemImage: "folder.badge.questionmark")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(3)
            }
            if let error = store.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(3)
            }
            Divider()
            HStack {
                Button(showSettings ? "Done" : "Settings…", systemImage: showSettings ? "chevron.left" : "gearshape") {
                    withAnimation(.snappy) { showSettings.toggle() }
                }
                Spacer()
                Button("Quit", systemImage: "power") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            }
            .buttonStyle(.borderless)
            .labelStyle(.titleAndIcon)
        }
        .padding(Layout.padding)
        .frame(width: Layout.width)
        .onAppear { store.menuOpened() }
        // Decoded previews are the largest memory use; they're cheap to recreate from the cache
        .onDisappear { store.releasePreviews() }
    }
}

private struct Gallery: View {
    @Environment(WallpaperStore.self) private var store

    var body: some View {
        if let wallpaper = store.current {
            VStack(alignment: .leading, spacing: 10) {
                preview(wallpaper)
                VStack(alignment: .leading, spacing: 3) {
                    Text(wallpaper.title).font(.headline)
                    Text(wallpaper.caption).font(.subheadline).foregroundStyle(.secondary)
                    if let credit = wallpaper.credit {
                        Text(credit).font(.caption).foregroundStyle(.tertiary)
                    }
                }
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                actions(wallpaper)
            }
            .task(id: [wallpaper.id, String(store.menuOpenCount)]) { await store.preview(for: wallpaper) }
        } else {
            ContentUnavailableView {
                Label(store.refreshing ? "Loading…" : "No images yet", systemImage: "photo")
            } actions: {
                Button("Retry") { store.refresh(force: true) }.disabled(store.refreshing)
            }
            .frame(height: 200)
        }
    }

    private func preview(_ wallpaper: Wallpaper) -> some View {
        // Fixed size: inside a MenuBarExtra window an aspect-ratio-only frame collapses to zero height
        Rectangle()
            .fill(.quaternary)
            .frame(width: Layout.previewWidth, height: Layout.previewWidth * 9 / 16)
            .overlay {
                if let image = store.previews[wallpaper.id] {
                    Image(nsImage: image).resizable().scaledToFill().transition(.opacity)
                        .accessibilityLabel(wallpaper.title)
                } else if store.failedPreviews.contains(wallpaper.id) {
                    Button("Retry", systemImage: "arrow.clockwise") { Task { await store.preview(for: wallpaper, download: true) } }
                } else if store.needsPreviewDownload(wallpaper) {
                    // Spotlight has no small previews – load the 4K image only when asked
                    Button("Show Preview (4K, ~4 MB)", systemImage: "arrow.down.circle") {
                        Task { await store.preview(for: wallpaper, download: true) }
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .clipShape(.rect(cornerRadius: 12))
            .contentShape(.rect)
            // Double-click only: single clicks next to the arrows must not open the image
            .onTapGesture(count: 2) { Task { await store.openFullSize() } }
            .help("Double-click to open full size")
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: "Open full size") { Task { await store.openFullSize() } }
            .overlay(alignment: .topLeading) {
                HStack(spacing: 4) {
                    if isCurrent(wallpaper) { Image(systemName: "checkmark.circle.fill") }
                    Text(wallpaper.displayDay)
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 8).padding(.vertical, 4)
                .glassEffect()
                .padding(8)
            }
            .overlay {
                HStack {
                    pager("chevron.left", label: "Older image", offset: 1, enabled: store.index < store.history.count - 1)
                    Spacer()
                    pager("chevron.right", label: "Newer image", offset: -1, enabled: store.index > 0)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: store.previews[wallpaper.id] != nil)
    }

    private func pager(_ symbol: String, label: LocalizedStringKey, offset: Int, enabled: Bool) -> some View {
        Button {
            store.select(offset: offset)
        } label: {
            Label(label, systemImage: symbol).labelStyle(.iconOnly).font(.body.weight(.semibold))
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .controlSize(.large)
        // Generous hit area around the visible button
        .frame(width: 56, height: 96)
        .contentShape(.rect)
        .keyboardShortcut(offset > 0 ? .leftArrow : .rightArrow, modifiers: [])
        .opacity(enabled ? 1 : 0)
        .disabled(!enabled)
        .accessibilityHidden(!enabled)
        .help(offset > 0 ? "Older (←)" : "Newer (→)")
    }

    private func actions(_ wallpaper: Wallpaper) -> some View {
        HStack(spacing: 6) {
            if isCurrent(wallpaper) {
                Label("Current wallpaper", systemImage: "checkmark").foregroundStyle(.secondary)
            } else {
                Button("Set as Wallpaper") { store.applyCurrent() }
                    .buttonStyle(.glassProminent)
                    .disabled(store.isApplying)
            }
            Spacer()
            if store.busy { ProgressView().controlSize(.small) }
            iconButton("arrow.up.left.and.arrow.down.right", "Open full size") { Task { await store.openFullSize() } }
            iconButton("info.circle", "Learn more") { store.openInfo() }
                .disabled(wallpaper.infoURL == nil)
            iconButton("square.and.arrow.down", "Save a copy…") { Task { await store.saveCopy() } }
            iconButton("folder", "Show in Finder") { Task { await store.revealInFinder() } }
            iconButton("arrow.clockwise", "Refresh now") { store.refresh(force: true) }
                .disabled(store.refreshing)
        }
        .font(.callout)
    }

    /// Uses the desktop state the store read on opening the menu and after changes – not a live query per redraw.
    private func isCurrent(_ wallpaper: Wallpaper) -> Bool {
        wallpaper.id == store.appliedID && store.isOnDesktop(wallpaper)
    }

    private func iconButton(_ symbol: String, _ help: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 22, height: 22) }
            .buttonStyle(.borderless)
            .help(help)
            .accessibilityLabel(help)
    }
}

private struct SettingsView: View {
    @Environment(WallpaperStore.self) private var store

    // Plain rows instead of a grouped Form: a Form is a scroll view, which has no reliable
    // intrinsic height inside a MenuBarExtra window.
    var body: some View {
        @Bindable var store = store
        VStack(spacing: 0) {
            row("Source") {
                Picker("Source", selection: $store.source) {
                    ForEach(Source.allCases) { Text($0.label).tag($0) }
                }
            }
            row("Region") {
                Picker("Region", selection: $store.market) {
                    ForEach(WallpaperClient.markets, id: \.self) { market in
                        Text(Locale.current.localizedString(forIdentifier: market) ?? market).tag(market)
                    }
                }
            }
            row("Menu bar icon") {
                Picker("Menu bar icon", selection: $store.menuBarSymbol) {
                    ForEach(MenuBarSymbol.all) { symbol in
                        Image(systemName: symbol.name).help(symbol.label).accessibilityLabel(symbol.label).tag(symbol.name)
                    }
                }
                .pickerStyle(.segmented)
            }
            toggle("Download in 4K (UHD)", $store.uhd)
            toggle("Change wallpaper automatically", $store.autoChange)
            toggle("Launch at login", $store.launchAtLogin)
            if store.launchAtLoginNeedsApproval {
                Button("Allow in System Settings → Login Items…", systemImage: "exclamationmark.circle") {
                    SMAppService.openSystemSettingsLoginItems()
                }
                .buttonStyle(.link)
                .font(.caption)
                .padding(.vertical, 6)
            }
            toggle("Show Dock icon", $store.showDockIcon)
            toggle("Keep downloaded images", $store.keepArchive)
            row("Folder", divider: false, fixedSize: false) {
                HStack(spacing: 4) {
                    Text(Desktop.displayPath(store.folder))
                        .foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .help(store.folder.path(percentEncoded: false))
                    Button("Change…") { store.chooseFolder() }.fixedSize()
                    if store.hasCustomFolder {
                        Button("Reset", systemImage: "arrow.uturn.backward") { store.resetFolder() }
                            .labelStyle(.iconOnly)
                            .help("Use ~/Pictures/Wallglobe")
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .labeledContentStyle(SettingsRowStyle())
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
        about
    }

    /// Version from the bundle (set by scripts/build.sh), shown so bug reports can name it.
    private var about: some View {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info?["CFBundleVersion"] as? String
        return HStack {
            Text("Wallglobe \(version)" + (build.map { " (\($0))" } ?? ""))
                .textSelection(.enabled)
                .help("Version (build)")
            Spacer()
            Link("Source code", destination: URL(string: "https://github.com/spielkind/wallglobe")!)
                .foregroundStyle(.tint)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
    }

    /// LabeledContent ties the title to its control for VoiceOver.
    private func row(_ title: LocalizedStringKey, divider: Bool = true, fixedSize: Bool = true, @ViewBuilder content: () -> some View)
        -> some View
    {
        VStack(spacing: 0) {
            LabeledContent {
                if fixedSize { content().labelsHidden().fixedSize() } else { content().labelsHidden() }
            } label: {
                Text(title).fixedSize()
            }
            .frame(minHeight: 36)
            if divider { Divider() }
        }
    }

    private func toggle(_ title: LocalizedStringKey, _ isOn: Binding<Bool>) -> some View {
        row(title) {
            Toggle(title, isOn: isOn).toggleStyle(.switch).controlSize(.small)
        }
    }
}

/// Title on the left, control on the right – LabeledContent keeps them together for VoiceOver.
private struct SettingsRowStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label
            Spacer(minLength: 12)
            configuration.content
        }
    }
}
