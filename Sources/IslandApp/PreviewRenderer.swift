import IslandCore
import SwiftUI

#if canImport(IslandUsage)
import IslandUsage
#endif

/// Render the shipping views into an offscreen window. No desktop capture or live data.
@MainActor enum PreviewRenderer {
    private static func settle(_ view: NSView, for duration: Double = 0.13) {
        let end = Date().addingTimeInterval(duration)
        repeat {
            view.layoutSubtreeIfNeeded()
            CATransaction.flush()
            RunLoop.main.run(until: min(end, Date().addingTimeInterval(0.008)))
        } while Date() < end
    }
    static func save<V: View>(_ view: V, size: CGSize, at url: URL, scale: Int = 2) throws {
        let frame = CGRect(origin: .zero, size: size)
        let host = NSHostingView(
            rootView: view.environment(\.controlActiveState, .key).frame(
                width: size.width, height: size.height, alignment: .top))
        host.sizingOptions = []
        let panel = NSPanel(
            contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.contentView = host
        host.frame = frame
        panel.setFrame(frame, display: true)
        settle(host)
        defer {
            panel.contentView = nil
            panel.close()
        }
        guard
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0)
        else { throw CocoaError(.fileWriteUnknown) }
        bitmap.size = size
        host.cacheDisplay(in: frame, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try png.write(to: url, options: .atomic)
    }

    static func render(
        _ directory: URL, scenes: [DemoScene] = DemoScene.allCases, localized: Bool = true, scale: Int = 2,
        wallpaper: Bool = false
    ) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for scene in scenes {
            try autoreleasepool {
                let model = IslandModel(preview: true)
                model.geometry = .init(
                    screenWidth: 1512, screenHeight: 982, physicalWidth: 185, physicalHeight: 32,
                    desiredWidth: model.settings.width)
                model.settings.showModel = !localized
                model.settings.showBranch = false
                #if canImport(IslandUsage)
                let preview = UsageCenter.preview()
                model.header = { AnyView(UsageHeader(center: preview, compact: $0)) }
                if scene == .usage { model.dashboard = { AnyView(UsageDashboard(center: preview)) } }
                #endif
                scene.seed(model, localized: localized)
                var height = CGFloat(0)
                model.geometryChanged = { height = $0 }
                let url = directory.appendingPathComponent(scene.rawValue + ".png")
                if wallpaper {
                    let canvas = ZStack(alignment: .top) {
                        BeamWallpaper()
                        LinearGradient(
                            colors: [.white.opacity(0.04), .clear, .black.opacity(0.15)], startPoint: .top,
                            endPoint: .bottom)
                        NotchView(model: model)
                    }
                    try save(
                        canvas,
                        size: CGSize(
                            width: 860,
                            height: scene == .compact || model.currentGlance != nil ? 144 : scene == .usage ? 500 : 438),
                        at: url, scale: scale)
                } else {
                    try save(NotchView(model: model), size: CGSize(width: 680, height: 580), at: url, scale: scale)
                }
                print("\(scene.rawValue) \(height)")
            }
        }
    }
}
