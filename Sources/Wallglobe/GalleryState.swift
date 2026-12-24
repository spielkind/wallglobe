/// A cursor over the store's lists.
struct GalleryState {
    enum Collection: String, CaseIterable, Identifiable {
        case recent, favorites
        var id: String { rawValue }
    }

    private(set) var collection: Collection = .recent {
        didSet {
            if collection != oldValue { index = 0 }
            outside = nil
        }
    }
    private(set) var index = 0
    /// An archive pick leaves the cursor at the image to return to.
    private(set) var outside: Wallpaper?
    /// The user looked around. The place in the list doesn't tell: they may be back at the first image.
    private var browsed = false
    /// The user switched the feed or refreshed while at the newest image: new ones are shown from the newest on.
    private(set) var followsNewest = false

    func items(history: [Wallpaper], favorites: [Wallpaper]) -> [Wallpaper] {
        collection == .favorites ? favorites : history
    }

    func current(in items: [Wallpaper]) -> Wallpaper? {
        outside ?? (items.indices.contains(index) ? items[index] : nil)
    }

    func canShowOlder(in items: [Wallpaper]) -> Bool { outside != nil ? !items.isEmpty : index < items.count - 1 }
    var canShowNewer: Bool { outside == nil && index > 0 }

    mutating func followNewest() {
        if collection == .recent, outside == nil, index == 0 { followsNewest = true }
    }

    private mutating func userBrowsed() {
        browsed = true
        followsNewest = false
    }

    mutating func select(offset: Int, in items: [Wallpaper]) {
        userBrowsed()
        if outside != nil {
            outside = nil
            return
        }
        index = min(max(index + offset, 0), max(items.count - 1, 0))
    }

    mutating func focus(_ wallpaper: Wallpaper, history: [Wallpaper], favorites: [Wallpaper]) {
        userBrowsed()
        if let i = Self.index(of: wallpaper, in: items(history: history, favorites: favorites)) {
            outside = nil
            index = i
        } else if let i = Self.index(of: wallpaper, in: history) {
            collection = .recent
            index = i
        } else if let i = favorites.firstIndex(where: { $0.id == wallpaper.id }) {
            collection = .favorites
            index = i
        } else {
            outside = wallpaper
        }
    }

    mutating func show(_ requested: Collection, hasFavorites: Bool) {
        userBrowsed()
        collection = requested == .favorites && !hasFavorites ? .recent : requested
    }

    /// Opens the gallery at the image on screen, unless the user was faster.
    mutating func restore(_ wallpaper: Wallpaper?, in history: [Wallpaper]) {
        guard !browsed, let wallpaper, let i = Self.index(of: wallpaper, in: history) else { return }
        index = i
    }

    /// The image itself, or the same photo from another region.
    private static func index(of wallpaper: Wallpaper, in items: [Wallpaper]) -> Int? {
        items.firstIndex { $0.id == wallpaper.id } ?? items.firstIndex { $0.photo == wallpaper.photo }
    }

    /// The image at the cursor, also while an archive pick is shown.
    func listed(in items: [Wallpaper]) -> Wallpaper? { items.indices.contains(index) ? items[index] : nil }

    /// Leaves an archive pick, for the images of another feed or a new daily image.
    mutating func showList() {
        if collection == .recent { outside = nil }
    }

    mutating func selectRecent(_ id: String?, in history: [Wallpaper]) {
        guard collection == .recent else { return }
        index = id.flatMap { id in history.firstIndex { $0.id == id } } ?? 0
    }

    /// A check brought a list: the place is kept, unless there is something new to follow.
    mutating func listChecked(selected id: String?, isNew: Bool, in history: [Wallpaper]) {
        selectRecent(followsNewest && isNew ? nil : id, in: history)
        followsNewest = false
    }

    mutating func favoriteAdded() {
        if collection == .favorites { index += 1 }
    }

    mutating func updateFavorites(_ favorites: [Wallpaper], keeping id: String? = nil) {
        guard collection == .favorites else { return }
        if favorites.isEmpty {
            collection = .recent
        } else {
            index = min(id.flatMap { id in favorites.firstIndex { $0.id == id } } ?? index, favorites.count - 1)
        }
    }
}
