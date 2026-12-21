import Foundation

/// Only the Xcode UI test host links this file. It never opens the live store.
enum UITestHost {
    static func makeStore() -> WallpaperStore {
        guard CommandLine.arguments.contains("--test-gallery"),
            let first = Bundle.main.url(forResource: "eye-of-the-sahara", withExtension: "jpg"),
            let second = Bundle.main.url(forResource: "iss-night", withExtension: "jpg")
        else { exit(64) }
        return Snapshot.makeStore(
            Snapshot.Request(
                directory: .temporaryDirectory, source: .bing, market: "en-US",
                samples: [
                    .init(file: first, title: "Eye of the Sahara"),
                    .init(file: second, title: "Southeast Asia at night"),
                ]))
    }
}
