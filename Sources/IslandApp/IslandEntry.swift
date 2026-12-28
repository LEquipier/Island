import AppKit
import IslandCore
import SwiftUI

@main struct IslandEntry {
    @MainActor static func main() {
        let app = NSApplication.shared
        let argv = CommandLine.arguments
        if let n = argv.firstIndex(of: "--render-gallery"), n + 1 < argv.count {
            app.setActivationPolicy(.prohibited)
            let dir = URL(fileURLWithPath: argv[n + 1])
            let styles = argv.dropFirst(n + 2).compactMap(DemoScene.init(rawValue:))
            let en = argv.contains("--english")
            let language =
                argv.first(where: { $0.hasPrefix("--lang=") }).map { String($0.dropFirst(7)) }
                ?? (en ? "en" : "zh-Hans")
            var volatile = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            volatile["IslandLanguage"] = language
            UserDefaults.standard.setVolatileDomain(volatile, forName: UserDefaults.argumentDomain)
            let scale = argv.contains("--1x") ? 1 : 2
            do {
                let scenes = styles.isEmpty ? DemoScene.allCases : styles
                try PreviewRenderer.render(
                    dir, scenes: scenes, localized: !en, scale: scale, wallpaper: argv.contains("--wallpaper"))
                if argv.contains("--settings") {
                    let s = IslandModel(preview: true)
                    #if canImport(IslandIntegrations)
                    let runtime = IslandRuntime(.init(preview: true))
                    let capture = runtime.model
                    runtime.syncUsage()
                    #else
                    let capture = s
                    #endif
                    let pages = SettingsPage.allCases
                    for page in pages {
                        capture.selectedPage = page
                        let view = SettingsRoot(model: capture).environment(
                            \.colorScheme, argv.contains("--light") ? .light : .dark)
                        try PreviewRenderer.save(
                            view, size: .init(width: 720, height: 680),
                            at: dir.appendingPathComponent("settings-\(page.rawValue).png"), scale: scale)
                    }
                    try PreviewRenderer.save(
                        TourView(model: s, finish: {}).environment(\.colorScheme, .dark),
                        size: .init(width: 440, height: 643), at: dir.appendingPathComponent("welcome.png"),
                        scale: scale)
                    #if canImport(IslandIntegrations)
                    withExtendedLifetime(runtime) {}
                    #endif
                }
            } catch {
                fputs("\(error)\n", stderr)
                exit(1)
            }
            exit(0)
        }
        #if canImport(IslandIntegrations)
        let smoke = argv.contains("--probe")
        if smoke
            && (ProcessInfo.processInfo.environment["ISLAND_HOME"]?.hasPrefix("/") != true
                || IslandPaths.root.standardizedFileURL
                    == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
                        ".island", isDirectory: true
                    ).standardizedFileURL)
        {
            fputs("Provide a temporary ISLAND_HOME for --probe.\n", stderr)
            exit(64)
        }
        let runtime = IslandRuntime(.init(smoke: smoke, sessions: argv.contains("--read-only-sessions")))
        if smoke { app.setActivationPolicy(.prohibited) }
        if argv.contains("--relaunch") {
            RunLoop.main.run(until: Date().addingTimeInterval(1))
        }
        app.delegate = runtime
        withExtendedLifetime(runtime) { app.run() }
        #endif
    }
}
