import Foundation

/// Only the Xcode UI test host links this file. It never opens the live store.
enum UITestHost {
    static func makeStore() -> WallpaperStore {
        guard CommandLine.arguments.contains("--test-gallery"),
            let first = Bundle.main.url(forResource: "eye-of-the-sahara", withExtension: "jpg"),
            let second = Bundle.main.url(forResource: "iss-night", withExtension: "jpg")
        else { exit(64) }
        let store = Snapshot.makeStore(
            Snapshot.Request(
                directory: .temporaryDirectory, source: .bing, market: "en-US",
                samples: [
                    .init(file: first, title: "Eye of the Sahara"),
                    .init(file: second, title: "Southeast Asia at night"),
                ]))
        addOlderImages(to: store, from: [first, second])
        return store
    }

    /// Ten images the feed no longer has, as downloaded weeks ago: in the folder and the archive.
    private static func addOlderImages(to store: WallpaperStore, from files: [URL]) {
        let older = (1...10).map { i in
            let url = URL(string: "https://www.bing.com/th?id=OHR.Archived\(i)_UHD.jpg")!
            let day = Wallpaper.dayFormat.string(from: .now.addingTimeInterval(-Double(30 + i) * 24 * 60 * 60))
            return Wallpaper(
                source: .bing, id: "bing-archived-\(i)", name: "Archived\(i)", title: "Archived \(i)", caption: "", credit: nil,
                infoURL: nil, day: day, uhdURL: url, hdURL: url, thumbnailURL: nil)
        }
        do {
            try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
            for (i, image) in older.enumerated() {
                try FileManager.default.copyItem(at: files[i % 2], to: store.folder.appending(path: image.fileName(uhd: true)))
            }
        } catch { exit(65) }
        store.library.addToArchive(older)
    }
}
