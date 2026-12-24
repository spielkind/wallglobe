import SwiftUI

enum Layout {
    static let width: CGFloat = 420
    static let padding: CGFloat = 14
    static var previewWidth: CGFloat { width - 2 * padding }
}

/// The gallery panel's (and the reopen window's) content: the gallery and a footer. The settings have a window
/// of their own (`SettingsWindow`).
struct MenuView: View {
    @Environment(WallpaperStore.self) private var store
    /// Opens the settings window; the gallery panel or reopen window closes.
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Gallery()
                .onKeyPress(.leftArrow) { page(1, enabled: store.canShowOlder) }
                .onKeyPress(.rightArrow) { page(-1, enabled: store.canShowNewer) }
            Messages()
            Divider()
            HStack {
                Button("Settings…", systemImage: "gearshape", action: openSettings)
                    // Also without the Dock icon, when there is no app menu with ⌘,
                    .keyboardShortcut(",")
                Spacer()
                Group {
                    if let date = store.lastSuccessfulCheck {
                        let time = date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
                        Text("Checked \(time)")
                    } else {
                        Text("Not checked yet")
                    }
                }
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                .help("Last successful update")
                Divider().frame(height: 13)
                Button("Quit", systemImage: "power") { NSApp.terminate(nil) }
                    .labelStyle(.iconOnly).help("Quit")
                    .keyboardShortcut("q")
            }
            .buttonStyle(.borderless)
            .labelStyle(.titleAndIcon)
        }
        .padding(Layout.padding)
        .frame(width: Layout.width)
        .onAppear { store.menuOpened() }
        // Decoded previews are the largest memory use; they're cheap to recreate from the cache
        .onDisappear { store.menuClosed() }
    }

    private func page(_ offset: Int, enabled: Bool) -> KeyPress.Result {
        guard enabled else { return .ignored }
        store.select(offset: offset)
        return .handled
    }
}

/// The folder warning and the last error, in the menu and in the settings.
private struct Messages: View {
    @Environment(WallpaperStore.self) private var store

    var body: some View {
        if let warning = store.folderWarning {
            Label(warning, systemImage: "folder.badge.questionmark")
                .font(.caption)
                .foregroundStyle(.orange)
                .lineLimit(3)
        }
        if let warning = store.saveWarning {
            Label(warning, systemImage: "externaldrive.badge.exclamationmark")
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
    }
}

private struct Gallery: View {
    @Environment(WallpaperStore.self) private var store
    /// Where the share picker opens.
    @State private var shareAnchor = ViewAnchorBox()
    @State private var sharing: Task<Void, Never>?
    @State private var availability: ImageDimensions?
    @State private var checkedID: String?
    /// The image whose 4K original couldn't be loaded for a preview without asking.
    @State private var offered: String?
    /// Previews loaded on request; all cancelled when the menu closes.
    @State private var previewTasks: [Task<Void, Never>] = []
    /// The preview takes the keyboard focus when the gallery appears, so ← / → browse right away.
    @FocusState private var focused: Bool
    /// The focus was given to the preview once the window became key – only once per appearance, not
    /// again after every switch to a panel or another app.
    @State private var initialFocusDone = false
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        @Bindable var store = store
        HStack(spacing: 2) {
            if !store.favorites.isEmpty {
                Picker("Show", selection: $store.collection) {
                    Text("Recent").tag(WallpaperStore.Collection.recent)
                    Text("Favorites (\(store.favorites.count))").tag(WallpaperStore.Collection.favorites)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 224)
            } else {
                Text(store.source.label).font(.headline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if store.current != nil {
                pager("chevron.left", label: "Older image", offset: 1, enabled: store.canShowOlder)
                Group {
                    if store.outside != nil {
                        Text("Archive")
                    } else {
                        Text("\(store.index + 1) of \(store.gallery.count)")
                    }
                }
                .font(.caption.weight(.medium)).foregroundStyle(.secondary).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.8).frame(minWidth: 50)
                pager("chevron.right", label: "Newer image", offset: -1, enabled: store.canShowNewer)
            }
        }
        if let wallpaper = store.current {
            VStack(alignment: .leading, spacing: 10) {
                preview(wallpaper)
                VStack(alignment: .leading, spacing: 3) {
                    Text(wallpaper.title).font(.title3.weight(.semibold)).lineLimit(2).help(wallpaper.title)
                    // Without a title, that is the caption
                    if wallpaper.caption != wallpaper.title {
                        Text(wallpaper.caption).font(.subheadline).foregroundStyle(.secondary).lineLimit(3).help(wallpaper.caption)
                    }
                    HStack(spacing: 5) {
                        if let credit = wallpaper.credit {
                            Text(credit).lineLimit(1).truncationMode(.tail).help(credit)
                        }
                        Spacer(minLength: 3)
                        Group {
                            if checkedID != wallpaper.id {
                                Text("Checking…")
                            } else if let availability {
                                HStack(spacing: 4) {
                                    Image(systemName: "checkmark.circle").foregroundStyle(.green).accessibilityHidden(true)
                                    Text(verbatim: availability.label)
                                    Text("Available offline")
                                }
                            } else {
                                Label("Not downloaded", systemImage: "icloud.and.arrow.down")
                            }
                        }.fixedSize()
                    }
                    .font(.caption).foregroundStyle(.secondary).padding(.top, 4)
                }
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                actions(wallpaper)
            }
            // Also once a download for the preview ends – it may have been started before the menu was reopened
            .task(id: [
                wallpaper.id, store.collection.rawValue, "\(store.isLoadingPreviewDownload(wallpaper))",
            ]) {
                await store.preview(for: wallpaper)
            }
            // Not for every image that is only passed while browsing
            .task(id: wallpaper.id) {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                await store.loadMissingPreview(for: wallpaper)
                if !Task.isCancelled { offered = wallpaper.id }
            }
            .task(id: [wallpaper.id, store.folder.path, String(store.storageRevision)]) {
                checkedID = nil
                let size = await store.cachedSize(of: wallpaper)
                guard !Task.isCancelled else { return }
                availability = size
                checkedID = wallpaper.id
            }
            .onChange(of: wallpaper.id) { sharing?.cancel() }
            .defaultFocus($focused, true)
            // Once the panel or window is key – focus set before that is lost
            .onChange(of: controlActiveState, initial: true) { _, state in
                guard state == .key, !initialFocusDone else { return }
                initialFocusDone = true
                DispatchQueue.main.async { focused = true }
            }
            .onDisappear {
                sharing?.cancel()
                sharing = nil
                for task in previewTasks { task.cancel() }
                previewTasks = []
                initialFocusDone = false
            }
        } else {
            ContentUnavailableView {
                Label(store.refreshing ? "Loading…" : "No images yet", systemImage: "photo")
            } actions: {
                Button("Retry") { store.refresh(force: true) }.disabled(store.refreshing)
                FeedMenu()
            }
            // As high as with an image, so the window doesn't shrink and grow while another region loads
            .frame(height: Layout.previewWidth * 9 / 16 + 122)
        }
    }

    private func preview(_ wallpaper: Wallpaper) -> some View {
        // Fixed size: inside a MenuBarExtra window an aspect-ratio-only frame collapses to zero height
        Rectangle()
            .fill(.quaternary)
            .frame(width: Layout.previewWidth, height: Layout.previewWidth * 9 / 16)
            // The paging target: no system ring (it isn't a control; the buttons keep theirs), but a
            // highlight while it has the focus and the keyboard is used to navigate (see below)
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .overlay {
                if let image = store.previews[wallpaper.id] {
                    Image(nsImage: image).resizable().scaledToFill().transition(.opacity)
                        .accessibilityLabel(wallpaper.title)
                } else if store.isLoadingPreviewDownload(wallpaper) {
                    ProgressView().controlSize(.small)
                } else if store.failedPreviews.contains(wallpaper.id) {
                    Button("Retry", systemImage: "arrow.clockwise") { loadPreview(wallpaper) }
                } else if offered == wallpaper.id, store.needsPreviewDownload(wallpaper) {
                    // Spotlight has no small previews – on this connection, load the 4K image only when asked
                    Button("Show Preview (4K, ~2 MB)", systemImage: "arrow.down.circle") { loadPreview(wallpaper) }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .clipShape(.rect(cornerRadius: 12))
            .overlay {
                if focused && NSApp.isFullKeyboardAccessEnabled {
                    RoundedRectangle(cornerRadius: 12).strokeBorder(.tint, lineWidth: 3)
                }
            }
            .contentShape(.rect)
            // A single click only returns focus to the preview.
            .onTapGesture(count: 2) { Task { await store.openFullSize() } }
            // A click takes the focus back (e.g. from the selectable caption), so ← / → browse again
            .onTapGesture { focused = true }
            .help("Double-click to open full size")
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: "Open full size") { Task { await store.openFullSize() } }
            .overlay(alignment: .topLeading) {
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        if store.isShown(wallpaper) {
                            Image(systemName: "checkmark.circle.fill").accessibilityLabel("On the desktop")
                        }
                        Text(wallpaper.displayDay)
                    }
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .glassEffect()
                    // The favorites come from any source
                    if store.collection == .recent { FeedMenu() }
                }
                .padding(8)
                .padding(.trailing, 40)  // the star
            }
            .overlay(alignment: .topTrailing) {
                let favorite = store.isFavorite(wallpaper)
                Button {
                    store.toggleFavorite(wallpaper)
                } label: {
                    Label(favorite ? "Remove from Favorites" : "Add to Favorites", systemImage: favorite ? "star.fill" : "star")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(favorite ? AnyShapeStyle(.yellow) : AnyShapeStyle(.primary))
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .keyboardShortcut("d")
                .help(favorite ? "Remove from Favorites (⌘D)" : "Add to Favorites (⌘D)")
                .padding(8)
            }
            .animation(.easeInOut(duration: 0.2), value: store.previews[wallpaper.id] != nil)
    }

    /// A load started earlier for another image keeps going (it shows up when browsing back).
    private func loadPreview(_ wallpaper: Wallpaper) {
        previewTasks.append(Task { await store.preview(for: wallpaper, download: true) })
    }

    private func pager(_ symbol: String, label: LocalizedStringKey, offset: Int, enabled: Bool) -> some View {
        Button {
            store.select(offset: offset)
        } label: {
            Label(label, systemImage: symbol)
                .labelStyle(.iconOnly).font(.caption.weight(.semibold))
                .frame(width: 32, height: 32).contentShape(.circle)
                .background(.quaternary, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(offset > 0 ? "Older (←)" : "Newer (→)")
    }

    private func actions(_ wallpaper: Wallpaper) -> some View {
        HStack(spacing: 6) {
            // Uses the desktop state the store read on opening the menu and after changes – no live query per redraw
            // The title may shrink a little rather than be cut off (longer in German)
            if store.isOnDesktop(wallpaper) {
                Label("Current wallpaper", systemImage: "checkmark").foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.8).layoutPriority(1)
            } else {
                Button("Set as Wallpaper") { store.applyCurrent() }
                    // The visible title is short (German drops the verb); VoiceOver reads the whole action. A key of
                    // its own that is its English text: an "en" translation would add an en.lproj to the app,
                    // which then lacks the Siri phrases
                    .accessibilityLabel(Text("Set as wallpaper"))
                    // Voice Control: the visible title as well as the full one
                    .accessibilityInputLabels([Text("Set as Wallpaper"), Text("Set as wallpaper")])
                    .lineLimit(1).minimumScaleFactor(0.8).layoutPriority(1)
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(store.isApplying)
                    .help("Set on all displays (↩)")
            }
            if store.hasMultipleDisplays {
                Menu {
                    ForEach(store.displays) { display in
                        Button(display.name) { store.applyCurrent(onDisplay: display) }
                    }
                } label: {
                    Image(systemName: "display.2")
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Set on one display")
                .accessibilityLabel("Set on one display")
            }
            Spacer(minLength: 0)
            if store.busy { ProgressView().controlSize(.small) }
            HStack(spacing: 5) {
                iconButton("shuffle", "Random Wallpaper") { Task { await store.applyRandom() } }
                iconButton("square.and.arrow.up", "Share…") { [store, shareAnchor] in
                    sharing?.cancel()
                    sharing = Task {
                        guard let file = await store.fileToShare(wallpaper), let view = shareAnchor.view,
                            view.window?.isVisible == true, !Task.isCancelled
                        else { return }
                        SharePicker.show(file, from: view, hold: store.hold)
                    }
                }
                .background(ViewAnchor(anchor: shareAnchor))
                iconButton("arrow.clockwise", "Refresh now (⌘R)") { store.refresh(force: true) }
                    .keyboardShortcut("r")
                    .disabled(store.refreshing)
                Menu {
                    Button("Set Image of the Day", systemImage: "sun.max") { Task { await store.applyNewest() } }
                    Divider()
                    Button("Open full size", systemImage: "arrow.up.left.and.arrow.down.right") { Task { await store.openFullSize() } }
                    Button("Learn more", systemImage: "info.circle") { store.openInfo() }.disabled(wallpaper.infoURL == nil)
                    Divider()
                    Button("Save a copy…", systemImage: "square.and.arrow.down") { store.requestSaveCopy() }
                        .keyboardShortcut("s")
                    Button("Show in Finder", systemImage: "folder") { Task { await store.revealInFinder() } }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 30, height: 30).background(.quaternary, in: Circle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .accessibilityLabel("More actions").help("More actions")
            }
            .fixedSize()
        }
        .font(.callout)
    }

    private func iconButton(_ symbol: String, _ help: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 30, height: 30).contentShape(.circle).background(.quaternary, in: Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The settings window's content. Only controls that open downward or not at all: a pop-up menu puts the
/// selected item over its button and so can reach up over the menu bar, where menu bar managers like
/// Bartender take any Wallglobe window for another menu bar item.
/// Source and region, to try out in the gallery: the desktop stays as it is.
private struct FeedMenu: View {
    @Environment(WallpaperStore.self) private var store

    var body: some View {
        // Choosing the current value again changes nothing
        let source = Binding(get: { store.source }, set: { if $0 != store.source { store.source = $0 } })
        let market = Binding(get: { store.market }, set: { if $0 != store.market { store.market = $0 } })
        let title = "\(store.source.label) · \(Self.regionName(store.market))"
        Menu {
            Picker("Source", selection: source) {
                ForEach(Source.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.inline)
            Picker("Region", selection: market) {
                ForEach(WallpaperClient.markets, id: \.self) { Text(verbatim: SettingsView.marketName($0)).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: title).lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.down").imageScale(.small)
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .contentShape(.capsule)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .glassEffect(.regular.interactive())
        .help("Source and region of the images. Your wallpaper stays for now.")
        .accessibilityLabel("Source and region").accessibilityValue(Text(verbatim: title))
    }

    /// "Germany", but "French (Canada)" where a region has several languages.
    private static func regionName(_ market: String) -> String {
        let region = market.suffix(3)
        guard WallpaperClient.markets.filter({ $0.hasSuffix(region) }).count == 1 else { return SettingsView.marketName(market) }
        return Locale.current.localizedString(forRegionCode: String(region.dropFirst())) ?? market
    }
}

struct SettingsView: View {
    static let width: CGFloat = 480
    @Environment(WallpaperStore.self) private var store
    /// Reports the height of the rows, which the window takes as its own (see `SettingsWindow`).
    var contentHeight: (CGFloat) -> Void = { _ in }
    @State private var storage: StoragePreview?
    @State private var proposed: Retention?
    @State private var measuring = false

    var body: some View {
        @Bindable var store = store
        Form {
            if store.folderWarning != nil || store.saveWarning != nil || store.errorMessage != nil {
                Section { Messages() }
            }
            Section {
                Picker("Source", selection: $store.source) {
                    ForEach(Source.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .explained("Where the images come from: Bing's image of the day (with the last 8 days) or Windows Spotlight (4K).")
                pullDown("Region", check: "Region", selection: $store.market, options: WallpaperClient.markets) {
                    Text(verbatim: Self.marketName($0))
                }
                .explained("Bing shows different images, titles and descriptions per country.")
                Text("Your wallpaper stays for now. To see the images and set one, open the gallery.")
                    .font(.caption).foregroundStyle(.secondary)
                if store.source == .bing {
                    Toggle("Download in 4K (UHD)", isOn: $store.uhd)
                        .toggleStyle(.switch)
                        .explained("Sharper on large and Retina displays; about 3–5 MB per image instead of 0.5 MB.")
                } else {
                    LabeledContent("Resolution") { Text("Always 4K (UHD)").foregroundStyle(.secondary) }
                }
            } header: {
                sectionTitle("Images", symbol: "photo.on.rectangle", color: .blue)
            }
            Section {
                Toggle("New image of the day", isOn: $store.autoChange)
                    .toggleStyle(.switch)
                    .explained(
                        "Sets each new image as wallpaper as soon as it is published. An image you pick stays until the next one appears.")
                pullDown("Rotate", check: "Rotate", selection: $store.rotation, options: WallpaperStore.rotationIntervals) {
                    Text(Self.rotationLabel($0))
                }
                .explained("Changes the wallpaper regularly to another image. Works offline with favorites or downloaded images.")
                if store.rotation > 0 {
                    Picker("Rotate through", selection: $store.rotationPool) {
                        Text("Recent images").tag(WallpaperStore.RotationPool.recent)
                        Text("Favorites").tag(WallpaperStore.RotationPool.favorites)
                        Text("Downloaded images").tag(WallpaperStore.RotationPool.downloaded)
                    }
                    .pickerStyle(.radioGroup)
                    .explained("The images rotation picks from: the recent images, your favorites or all downloaded images.")
                }
                Toggle("Different image on each display", isOn: $store.perDisplay)
                    .toggleStyle(.switch)
                    .explained(
                        "With several displays, automatic changes put a different image on each: the image of the day on the main display, the days before on the others."
                    )
                Toggle("Dim in Dark Mode", isOn: $store.dimInDarkMode)
                    .toggleStyle(.switch)
                    .explained(
                        "Adds a darker version of each image that macOS shows in Dark Mode – it switches by itself, like Apple's light and dark wallpapers."
                    )
            } header: {
                sectionTitle("Wallpaper", symbol: "display", color: .purple)
            }
            Section {
                LabeledContent("Folder") {
                    HStack(spacing: 4) {
                        Text(folderLabel)
                            .foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                            .help(store.folder.path(percentEncoded: false))
                        Button("Change…") { Task { await store.chooseFolder() } }.fixedSize()
                        if store.hasCustomFolder {
                            Button("Reset", systemImage: "arrow.uturn.backward") { store.resetFolder() }
                                .labelStyle(.iconOnly)
                                .help("Use ~/Pictures/Wallglobe")
                        }
                    }
                }
                .explained("Where the images are saved.")
                pullDown(
                    "Keep images for", check: "Retention",
                    selection: Binding(
                        get: { store.retention },
                        set: { value in
                            if value == .always { store.retention = value } else { proposed = value }
                        }),
                    options: Retention.allCases
                ) { Text($0.label) }
                HStack {
                    if let storage, storage.canEvaluate, !measuring {
                        Label {
                            if storage.removableCount > 0 {
                                Text("\(storage.removableCount) older files · \(size(storage.removableBytes))")
                            } else {
                                Text("No files to remove")
                            }
                        } icon: {
                            Image(systemName: "info.circle")
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    } else if measuring {
                        ProgressView().controlSize(.small)
                        Text("Checking storage…").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Storage estimate unavailable").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Preview…") { proposed = store.retention }.buttonStyle(.link)
                }
            } header: {
                HStack {
                    sectionTitle("Storage", symbol: "folder", color: .orange)
                    Spacer()
                    if let storage, !measuring {
                        Text("\(storage.count) files · \(size(storage.bytes))")
                            .font(.caption).fontWeight(.regular).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
            Section {
                LabeledContent("Menu bar icon") {
                    Picker("Menu bar icon", selection: $store.menuBarSymbol) {
                        ForEach(MenuBarSymbol.all) { symbol in
                            // A label per segment, shown as the icon: VoiceOver reads its name
                            Label {
                                Text(symbol.label)
                            } icon: {
                                if symbol.name == MenuBarSymbol.custom {
                                    Image(nsImage: StatusItemController.image(symbol.name)).resizable().scaledToFit().frame(
                                        width: 17, height: 16)
                                } else {
                                    Image(systemName: symbol.name)
                                }
                            }
                            .labelStyle(.iconOnly).help(Text(symbol.label)).tag(symbol.name)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                .explained("The symbol Wallglobe shows in the menu bar.")
                Toggle("Show Dock icon", isOn: $store.showDockIcon)
                    .toggleStyle(.switch)
                    .explained("Also shows Wallglobe in the Dock and the app switcher.")
                Toggle("Launch at login", isOn: $store.launchAtLogin)
                    .toggleStyle(.switch)
                    .explained("Starts Wallglobe when you log in, so new images arrive without opening it.")
                if store.launchAtLoginNeedsApproval {
                    Button("Allow in System Settings → Login Items & Extensions…", systemImage: "exclamationmark.circle") {
                        store.openLoginItemSettings()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            } header: {
                sectionTitle("General", symbol: "gearshape", color: .gray)
            } footer: {
                about
            }
        }
        .formStyle(.grouped)
        // The switch style goes on each toggle, never on the form: it would reach the pickers in the pull-down
        // menus, whose items then turn into switches – and the menus close as soon as they open (--ui-check)
        // Depends on the width only, never on the window's height – so resizing the window can't feed back
        .onScrollGeometryChange(for: CGFloat.self) {
            $0.contentSize.height + $0.contentInsets.top + $0.contentInsets.bottom
        } action: {
            contentHeight($1)
        }
        .frame(width: Self.width)
        .uiCheckSpace()
        .task(id: [
            store.folder.path, store.retention.rawValue, String(store.loginItemCheck),
            String(store.storageRevision), String(store.isApplying),
        ]) {
            measuring = true
            guard !store.isApplying else { return }
            let result = await store.storagePreview(for: store.retention)
            guard !Task.isCancelled else { return }
            storage = result
            measuring = false
        }
        .sheet(item: $proposed) { policy in
            CleanupPreview(policy: policy).environment(store)
        }
    }

    private func sectionTitle(_ name: LocalizedStringKey, symbol: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white).frame(width: 23, height: 23)
                .background(color.gradient, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityHidden(true)
            Text(name)
        }
    }

    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    private var folderLabel: String {
        #if DEBUG
            if Snapshot.isRequested { return Snapshot.folderLabel }
        #endif
        return Desktop.displayPath(store.folder)
    }

    static func marketName(_ market: String) -> String {
        Locale.current.localizedString(forIdentifier: market) ?? market
    }

    static func rotationLabel(_ minutes: Int) -> LocalizedStringKey {
        switch minutes {
        case 0: "Off"
        case 60: "Every hour"
        default: "Every \(minutes / 60) hours"
        }
    }

    /// Version from the bundle (set by scripts/build.sh), shown so bug reports can name it.
    private var about: some View {
        var version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        #if DEBUG
            if Snapshot.isRequested { version = Snapshot.version ?? version }
        #endif
        return HStack {
            Text(verbatim: "Wallglobe \(version)")
                .textSelection(.enabled)
            Spacer()
            Link("Source code", destination: URL(string: "https://github.com/spielkind/wallglobe")!)
                .foregroundStyle(.tint)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    /// A pull-down menu with the choices as checkmarked items: unlike a pop-up menu it opens below its
    /// button. Choosing the current value again changes nothing (a new region would reload the feed).
    private func pullDown<Value: Hashable>(
        _ title: LocalizedStringKey, check: String, selection: Binding<Value>, options: [Value], text: @escaping (Value) -> Text
    ) -> some View {
        let choice = Binding(
            get: { selection.wrappedValue },
            set: { if $0 != selection.wrappedValue { selection.wrappedValue = $0 } })
        return LabeledContent(title) {
            Menu {
                Picker(title, selection: choice) {
                    ForEach(options, id: \.self) { text($0).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                text(selection.wrappedValue)
            }
            .menuStyle(.button)
            .fixedSize()
            .accessibilityLabel(Text(title))
            .accessibilityValue(text(selection.wrappedValue))
            // Voice Control: the row's title as well as the choice shown on the button
            .accessibilityInputLabels([Text(title), text(selection.wrappedValue)])
            .uiCheckTarget(check)
        }
    }
}

private struct CleanupPreview: View {
    @Environment(WallpaperStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var estimate: StoragePreview?
    @State private var retry = 0
    @State private var confirmation: Task<Void, Never>?
    @State private var changed = false
    let policy: Retention

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Label("Storage preview", systemImage: "folder.fill").font(.title2.bold())
            LabeledContent("Keep images for") { Text(policy.label) }
            if let estimate {
                if estimate.canEvaluate {
                    let removed = estimate.removableBytes
                    let kept = estimate.bytes - removed
                    GeometryReader { proxy in
                        Capsule().fill(.orange)
                            .overlay(alignment: .leading) {
                                Rectangle().fill(.blue)
                                    .frame(width: proxy.size.width * CGFloat(kept) / CGFloat(max(estimate.bytes, 1)))
                            }.clipShape(Capsule())
                    }
                    .frame(height: 9).accessibilityHidden(true)
                    LabeledContent("Keep: \(estimate.count - estimate.removableCount) files") {
                        Text(kept, format: .byteCount(style: .file))
                    }
                    LabeledContent("Remove: \(estimate.removableCount) files") {
                        Text(removed, format: .byteCount(style: .file))
                    }
                } else {
                    Text("Storage estimate unavailable")
                }
            } else {
                ProgressView("Checking storage…").controlSize(.small)
            }
            Text("Estimates cover accessible Wallglobe downloads in all folders. Favorites, history and wallpapers in use are protected.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if policy != .always {
                Text("Applying this rule removes eligible files now and automatically in future. This cannot be undone.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if changed {
                Text("The files have changed. Review the updated estimate before applying.")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if confirmation != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) {
                    confirmation?.cancel()
                    dismiss()
                }.keyboardShortcut(.cancelAction)
                if estimate?.canEvaluate == false {
                    Button("Retry") { retry += 1 }
                } else if policy != .always {
                    Button("Apply rule", role: .destructive) {
                        guard let estimate, confirmation == nil else { return }
                        confirmation = Task {
                            let updated = await store.confirmRetention(estimate)
                            guard !Task.isCancelled else { return }
                            confirmation = nil
                            if let updated {
                                self.estimate = updated
                                changed = true
                            } else {
                                dismiss()
                            }
                        }
                    }
                    .disabled(estimate == nil || store.isApplying || confirmation != nil)
                }
            }
        }
        .padding(22).frame(width: 394)
        .onDisappear { confirmation?.cancel() }
        .task(id: [String(retry), store.folder.path, String(store.storageRevision), String(store.isApplying)]) {
            confirmation?.cancel()
            confirmation = nil
            if estimate != nil { changed = true }
            estimate = nil
            guard !store.isApplying else { return }
            if retry > 0 { await store.retryStorageReads() }
            let result = await store.storagePreview(for: policy)
            if !Task.isCancelled { estimate = result }
        }
    }
}

extension View {
    /// A short description: the tooltip over the row, read by VoiceOver as its hint.
    fileprivate func explained(_ help: LocalizedStringKey) -> some View {
        self.help(help).accessibilityHint(help)
    }
}

/// The AppKit view behind a SwiftUI view, for what AppKit shows relative to a view (the share picker).
final class ViewAnchorBox {
    weak var view: NSView?
}

struct ViewAnchor: NSViewRepresentable {
    let anchor: ViewAnchorBox

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { anchor.view = view }
}
