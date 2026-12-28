import IslandCore
import QuartzCore
import SwiftUI

/// Measures a complete first layout plus one short run-loop iteration.
/// Uses a non-visible panel, synthetic events and no global hotkeys.
@main struct BenchPanel {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        for count in [5, 20, 120] {
            autoreleasepool { bench(count) }
        }
    }
    @MainActor static func bench(_ count: Int) {
        let model = IslandModel(preview: true)
        var measuredHeight = CGFloat.zero
        model.geometryChanged = { measuredHeight = $0 }
        model.geometry = .init(
            screenWidth: 1512, screenHeight: 982, physicalWidth: 185, physicalHeight: 32, desiredWidth: 648,
            desiredHeight: 420)
        let now = Date()
        for i in 0..<count {
            model.receive(
                .init(
                    agent: "codex", sessionID: "item-\(i)", phase: .working,
                    timestamp: now.addingTimeInterval(-Double(i)), cwd: "/Projects/scene", title: "Review layout #\(i)",
                    prompt: String(repeating: "检查桌面 UI 系统资源使用情况 ", count: 6), tool: "Edit",
                    command: "Views/MenuView.swift",
                    metadata: ["host": "Orca", "branch": "feat/dashboard", "contextPercent": "43"]))
        }
        let host = NSHostingView(rootView: NotchView(model: model))
        host.sizingOptions = []
        let frame = CGRect(x: -10000, y: -10000, width: 680, height: 500)
        let window = NSPanel(
            contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.setFrame(frame, display: true)
        defer {
            window.contentView = nil
            window.close()
        }
        @MainActor func pump(_ duration: Double) {
            let end = Date().addingTimeInterval(duration)
            repeat {
                host.layoutSubtreeIfNeeded()
                CATransaction.flush()
                RunLoop.main.run(until: Date().addingTimeInterval(0.001))
            } while Date() < end
            precondition(!window.isVisible)
        }
        @MainActor func scrolls(_ view: NSView) -> [NSScrollView] {
            let inner = view.subviews.flatMap { scrolls($0) }
            return (view as? NSScrollView).map { [$0] + inner } ?? inner
        }
        func mid(_ samples: [Double]) -> String { String(format: "%.2f", samples.sorted()[samples.count / 2]) }
        pump(0.10)
        var opening = [Double]()
        var move = [Double]()
        var change = [Double]()
        for turn in 0..<4 {
            let start = CACurrentMediaTime()
            model.expand(.switcher)
            pump(0.0)
            let first = (CACurrentMediaTime() - start) * 1000
            pump(0.045)
            if turn > 0 { opening.append(first) }
            for _ in 0..<min(12, count) {
                let t = CACurrentMediaTime()
                model.moveSelection(1)
                pump(0)
                if turn > 0 { move.append((CACurrentMediaTime() - t) * 1000) }
            }
            pump(0.04)
            model.select("codex:item-\(count-2)")
            pump(0.1)
            if turn == 3 {
                for sc in scrolls(host) {
                    print(
                        "items", count, "y", sc.documentVisibleRect.minY, "viewport", sc.documentVisibleRect.height,
                        "content", sc.documentView!.bounds.height, "panel", measuredHeight)
                }
            }
            for j in 0..<6 {
                let t = CACurrentMediaTime()
                model.receive(
                    .init(
                        agent: "codex", sessionID: "item-0", phase: .working, timestamp: Date(), tool: "Edit",
                        command: "Views/Menu\(j).swift"))
                pump(0)
                if turn > 0 { change.append((CACurrentMediaTime() - t) * 1000) }
            }
            model.collapse()
            pump(0.045)
        }
        print("sessions", count, "open", mid(opening), "move", mid(move), "event", mid(change))
    }
}
