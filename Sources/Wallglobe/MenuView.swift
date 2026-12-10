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
            .task(id: wallpaper.id) { await store.preview(for: wallpaper) }
        } else {
            ContentUnavailableView {
                Label(store.busy ? "Loading…" : "No images yet", systemImage: "photo")
            } actions: {
                Button("Retry") { store.refresh(force: true) }.disabled(store.busy)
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
                } else if store.failedPreviews.contains(wallpaper.id) {
                    Button("Retry", systemImage: "arrow.clockwise") { Task { await store.preview(for: wallpaper) } }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .clipShape(.rect(cornerRadius: 12))
            .contentShape(.rect)
            // Double-click only: single clicks next to the arrows must not open the image
            .onTapGesture(count: 2) { Task { await store.openFullSize() } }
            .help("Double-click to open full size")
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
                    pager("chevron.left", offset: 1, enabled: store.index < store.history.count - 1)
                    Spacer()
                    pager("chevron.right", offset: -1, enabled: store.index > 0)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: store.previews[wallpaper.id] != nil)
    }

    private func pager(_ symbol: String, offset: Int, enabled: Bool) -> some View {
        Button {
            store.select(offset: offset)
        } label: {
            Image(systemName: symbol).font(.body.weight(.semibold))
                .frame(width: 32, height: 32)
                .glassEffect(.regular.interactive(), in: .circle)
                // Generous hit area around the visible circle
                .frame(width: 56, height: 96)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(offset > 0 ? .leftArrow : .rightArrow, modifiers: [])
        .opacity(enabled ? 1 : 0)
        .disabled(!enabled)
        .help(offset > 0 ? "Older (←)" : "Newer (→)")
    }

    private func actions(_ wallpaper: Wallpaper) -> some View {
        HStack(spacing: 6) {
            if isCurrent(wallpaper) {
                Label("Current wallpaper", systemImage: "checkmark").foregroundStyle(.secondary)
            } else {
                Button("Set as Wallpaper") { store.applyCurrent() }
                    .buttonStyle(.glassProminent)
                    .disabled(store.busy)
            }
            Spacer()
            if store.busy { ProgressView().controlSize(.small) }
            iconButton("arrow.up.left.and.arrow.down.right", "Open full size") { Task { await store.openFullSize() } }
            iconButton("info.circle", "Learn more") { store.openInfo() }
                .disabled(wallpaper.infoURL == nil)
            iconButton("square.and.arrow.down", "Save a copy…") { Task { await store.saveCopy() } }
            iconButton("folder", "Show in Finder") { Task { await store.revealInFinder() } }
            iconButton("arrow.clockwise", "Refresh now") { store.refresh(force: true) }
                .disabled(store.busy)
        }
        .font(.callout)
    }

    private func isCurrent(_ wallpaper: Wallpaper) -> Bool {
        wallpaper.id == store.appliedID && store.isOnDesktop(wallpaper)
    }

    private func iconButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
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
            toggle("Show Dock icon", $store.showDockIcon)
            toggle("Keep downloaded images", $store.keepArchive)
            row("Folder", divider: false) {
                HStack(spacing: 4) {
                    Text(Desktop.displayPath(store.folder))
                        .foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .help(store.folder.path(percentEncoded: false))
                    Button("Change…") { store.chooseFolder() }
                    if store.folder != Desktop.defaultFolder {
                        Button("Reset", systemImage: "arrow.uturn.backward") { store.resetFolder() }
                            .labelStyle(.iconOnly)
                            .help("Use ~/Pictures/Wallglobe")
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
    }

    private func row(_ title: String, divider: Bool = true, @ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(title)
                Spacer(minLength: 12)
                content().labelsHidden().fixedSize()
            }
            .frame(minHeight: 36)
            if divider { Divider() }
        }
    }

    private func toggle(_ title: String, _ isOn: Binding<Bool>) -> some View {
        row(title) {
            Toggle(title, isOn: isOn).toggleStyle(.switch).controlSize(.small)
        }
    }
}
