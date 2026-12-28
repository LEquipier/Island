import AppKit
import IslandCore
import SwiftUI

@MainActor private final class ActionItem: NSMenuItem {
    var handler: () -> Void = {}
    init(_ title: String, symbol: String? = nil, active: Bool = false, key: String = "", action: @escaping () -> Void) {
        handler = action
        super.init(title: title, action: #selector(executeHandler), keyEquivalent: key)
        target = self
        state = active ? .on : .off
        if let symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: title) }
    }
    required init(coder: NSCoder) { super.init(coder: coder) }
    @objc private func executeHandler() { handler() }
}

@MainActor final class MenuController: NSObject, NSMenuDelegate {
    struct Glance: Equatable {
        let id: String
        let label: String
        let value: String
    }
    let model: IslandModel
    private var primary: NSStatusItem?
    private var glances = [String: NSStatusItem]()
    private var glanceModel = [Glance]()
    private var cachedText = ""
    var selectProvider: ((String) -> Void)?
    init(_ model: IslandModel) { self.model = model }
    func start() {
        let primary = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.primary = primary
        if let b = primary.button {
            b.image = Self.menuImage
            b.imagePosition = .imageOnly
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
            b.target = self
            b.action = #selector(click(_:))
            b.toolTip = "Island"
            b.setAccessibilityLabel("Island")
        }
        let mainMenu = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(
            ActionItem(tr("关于 Island", "About Island")) { [weak self] in self?.model.openSettings?(.about) })
        appMenu.addItem(
            ActionItem(tr("设置…", "Settings…"), key: ",") { [weak self] in self?.model.openSettings?(.general) })
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: tr("隐藏 Island", "Hide Island"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(ActionItem(tr("退出 Island", "Quit Island"), key: "q") { NSApp.terminate(nil) })
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)
        let edit = NSMenu(title: tr("编辑", "Edit"))
        for (zh, en, key, action) in [
            ("撤销", "Undo", "z", "undo:"), ("重做", "Redo", "Z", "redo:"), ("剪切", "Cut", "x", "cut:"),
            ("复制", "Copy", "c", "copy:"), ("粘贴", "Paste", "v", "paste:"), ("全选", "Select All", "a", "selectAll:"),
        ] {
            edit.addItem(withTitle: tr(zh, en), action: NSSelectorFromString(action), keyEquivalent: key)
        }
        let editItem = NSMenuItem(title: edit.title, action: nil, keyEquivalent: "")
        editItem.submenu = edit
        mainMenu.addItem(editItem)
        let windowMenu = NSMenu(title: tr("窗口", "Window"))
        windowMenu.addItem(
            withTitle: tr("关闭窗口", "Close Window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(
            withTitle: tr("最小化", "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        let windowItem = NSMenuItem(title: windowMenu.title, action: nil, keyEquivalent: "")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)
        NSApp.windowsMenu = windowMenu
        NSApp.mainMenu = mainMenu
        refresh()
    }
    private static var menuImage: NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            NSColor.black.setFill()
            for (row, line) in ["0100100", "1011010", "1111110", "1100110"].enumerated() {
                for (col, cell) in line.enumerated() where cell == "1" {
                    NSRect(x: CGFloat(col) * 2.4 + 1.5, y: CGFloat(row) * 2.4 + 4.2, width: 2.25, height: 2.25).fill()
                }
            }
            return true
        }
        image.isTemplate = true
        return image
    }
    func refresh() {
        let label =
            "Island · \(model.activeCount) " + tr("个会话", "sessions") + " · "
            + (model.leadingTask?.phase.action ?? tr("等待中", "Waiting"))
        if label != cachedText {
            primary?.button?.toolTip = label
            cachedText = label
        }
    }
    func showGlances(_ values: [Glance]) {
        guard values != glanceModel else { return }
        glanceModel = values
        for (id, item) in glances where !values.contains(where: { $0.id == id }) {
            NSStatusBar.system.removeStatusItem(item)
            glances.removeValue(forKey: id)
        }
        for g in values {
            let item = glances[g.id] ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            guard let button = item.button else { continue }
            glances[g.id] = item
            button.identifier = .init(g.id)
            button.toolTip = g.label + "  " + g.value
            button.setAccessibilityLabel(g.label + " " + g.value)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.target = self
            button.action = #selector(click(_:))
            let p = NSMutableParagraphStyle()
            p.alignment = .center
            let stacked = g.value.contains("\n")
            p.maximumLineHeight = stacked ? 10 : 15
            button.attributedTitle = NSAttributedString(
                string: String(g.label.prefix(1)) + " " + g.value,
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: stacked ? 9.5 : 11, weight: .semibold),
                    .paragraphStyle: p, .foregroundColor: NSColor.labelColor,
                ])
        }
    }
    @objc private func click(_ sender: NSStatusBarButton) {
        let item = glances.values.first(where: { $0.button === sender }) ?? primary
        if NSApp.currentEvent?.type != .rightMouseUp && !NSEvent.modifierFlags.contains(.control) {
            if let id = sender.identifier?.rawValue, glances[id] != nil {
                selectProvider?(id)
                model.expand(.usage)
                return
            }
            if !model.settings.showIsland && model.settings.enabled {
                if model.mode.expanded { model.collapse() } else { model.expand() }
                return
            }
        }
        guard let item else { return }
        let menu = NSMenu()
        menu.delegate = self
        let m = model
        func open(_ page: SettingsPage) { m.openSettings?(page) }
        menu.addItem(
            ActionItem(
                m.mode.expanded ? tr("收起面板", "Collapse") : tr("查看会话", "Show sessions"), symbol: "rectangle.stack"
            ) {
                m.mode.expanded ? m.collapse() : m.expand(.switcher)
            })
        menu.addItem(ActionItem(tr("用量", "Usage"), symbol: "gauge.with.dots.needle.67percent") { m.expand(.usage) })
        menu.addItem(ActionItem(tr("后台任务", "Background tasks"), symbol: "terminal") { m.expand(.background) })
        if !m.history.isEmpty {
            menu.addItem(ActionItem(tr("历史会话", "Session history"), symbol: "clock.arrow.circlepath") { m.expand(.history) })
        }
        if m.visible.count > 0 {
            let group = NSMenuItem(title: tr("前往会话", "Jump to session"), action: nil, keyEquivalent: "")
            let sessions = NSMenu()
            for session in m.visible.prefix(35) {
                let label = String(session.title.prefix(64)) + "   ·  " + session.current.agentName
                sessions.addItem(
                    ActionItem(label, symbol: session.current.isAttention ? "bell.fill" : "arrow.up.right") {
                        m.jump(session.current)
                    })
            }
            group.submenu = sessions
            menu.addItem(group)
        }
        menu.addItem(.separator())
        menu.addItem(
            ActionItem(tr("显示灵动岛", "Show Island"), active: m.settings.showIsland) { m.settings.showIsland.toggle() })
        menu.addItem(
            ActionItem(tr("登录时打开", "Launch at login"), active: m.settings.openAtLogin) {
                m.changeLoginState?(!m.settings.openAtLogin)
            })
        let display = NSMenuItem(title: tr("显示器", "Display"), action: nil, keyEquivalent: "")
        let items = NSMenu()
        for (id, name) in [("main", tr("主显示器", "Main display")), ("focus", tr("跟随焦点", "Follow focus"))] + m.displayNames
        {
            items.addItem(ActionItem(name, active: m.settings.screen == id) { m.settings.screen = id })
        }
        display.submenu = items
        menu.addItem(display)
        menu.addItem(
            ActionItem(
                m.muted ? tr("取消静音", "Unmute") : tr("静音", "Mute"), symbol: m.muted ? "speaker.wave.2" : "speaker.slash"
            ) { m.toggleMute() })
        menu.addItem(.separator())
        menu.addItem(ActionItem(tr("设置…", "Settings…"), symbol: "gearshape", key: ",") { open(.general) })
        menu.addItem(ActionItem(tr("连接 iPhone…", "Connect iPhone…"), symbol: "iphone") { open(.companion) })
        menu.addItem(
            ActionItem(tr("交互预览", "Interactive preview"), symbol: "play.rectangle") { m.startDemo?(.overview) })
        menu.addItem(
            ActionItem(tr("导出诊断报告…", "Export diagnostics…"), symbol: "doc.badge.gearshape") { m.exportDiagnostics?() })
        menu.addItem(ActionItem(tr("关于 Island", "About Island"), symbol: "info.circle") { open(.about) })
        menu.addItem(.separator())
        menu.addItem(ActionItem(tr("退出 Island", "Quit Island"), key: "q") { NSApp.terminate(nil) })
        item.menu = menu
        sender.performClick(nil)
    }
    func menuDidClose(_ menu: NSMenu) {
        for item in [primary].compactMap({ $0 }) + Array(glances.values) where item.menu === menu { item.menu = nil }
    }
    func stop() {
        for item in glances.values { NSStatusBar.system.removeStatusItem(item) }
        glances.removeAll()
        if let primary { NSStatusBar.system.removeStatusItem(primary) }
        primary = nil
    }
}
