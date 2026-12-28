import AppKit
import Carbon.HIToolbox
import IslandCore

private let signature: OSType = 0x4953_4C44  // ISLD
private func receiveHotKey(_ handler: EventHandlerCallRef?, _ event: EventRef?, _ context: UnsafeMutableRawPointer?)
    -> OSStatus
{
    guard let event, let context else { return OSStatus(eventNotHandledErr) }
    var id = EventHotKeyID()
    let err = GetEventParameter(
        event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
        MemoryLayout<EventHotKeyID>.size, nil, &id)
    guard err == noErr, id.signature == signature else { return OSStatus(eventNotHandledErr) }
    let receiver = Unmanaged<Shortcuts>.fromOpaque(context).takeUnretainedValue()
    let key = id.id
    MainActor.assumeIsolated { receiver.run(key, released: GetEventKind(event) == UInt32(kEventHotKeyReleased)) }
    return noErr
}

@MainActor final class Shortcuts {
    private var target: EventHandlerRef?
    private var handles = [UInt32: EventHotKeyRef]()
    private var commands = [UInt32: () -> Void]()
    private var mappings = [UInt32: KeyChord]()
    private unowned let model: IslandModel
    private var cycleTimer: Timer?
    private var didCycle = false
    private var localWatcher: Any?
    private var skipRegistration = false
    private var pressed = Set<UInt32>()
    var suspended = false {
        didSet {
            guard oldValue != suspended else { return }
            if suspended { clear() } else { sync() }
        }
    }
    var panelVisible: () -> Bool = { false }

    init(model: IslandModel, testing: Bool = false) {
        self.model = model
        skipRegistration = testing
        guard !testing else { return }
        var types = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        InstallEventHandler(
            GetApplicationEventTarget(), receiveHotKey, 2, &types, Unmanaged.passUnretained(self).toOpaque(), &target)
        localWatcher = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            if let recording = self.model.settings.recordingKey, event.type == .keyDown {
                if event.keyCode == kVK_Escape {
                    self.model.settings.recordingKey = nil
                    return nil
                }
                let chord = KeyChord(Int(event.keyCode), event.modifierFlags)
                guard self.model.settings.record(chord, for: recording) else {
                    NSSound.beep()
                    return nil
                }
                self.model.settings.recordingKey = nil
                return nil
            }
            guard event.window is IslandPanel, self.panelVisible() else { return event }
            if event.type == .flagsChanged {
                self.updateModifierHints()
                return event
            }
            if self.model.handleKey(code: Int(event.keyCode), flags: event.modifierFlags, repeated: event.isARepeat) {
                return nil
            }
            return event
        }
    }
    func stop() {
        if let localWatcher {
            NSEvent.removeMonitor(localWatcher)
            self.localWatcher = nil
        }
        clear()
        if let target {
            RemoveEventHandler(target)
            self.target = nil
        }
    }
    private func clear() {
        cycleTimer?.invalidate()
        cycleTimer = nil
        didCycle = false
        for handle in handles.values { UnregisterEventHotKey(handle) }
        commands.removeAll()
        mappings.removeAll()
        handles.removeAll()
        pressed.removeAll()
    }
    func run(_ id: UInt32, released: Bool) {
        if released {
            pressed.remove(id)
            return
        }
        guard id < 100 || panelVisible() else { return }
        guard pressed.insert(id).inserted else { return }
        commands[id]?()
    }
    func sync() {
        let s = model.settings
        guard !suspended, s.enabled, s.shortcuts, s.recordingKey == nil, !skipRegistration else {
            clear()
            if model.shortcutConflict { model.shortcutConflict = false }
            return
        }
        var map = [UInt32: KeyChord]()
        var actions = [UInt32: () -> Void]()
        func add(_ id: UInt32, _ chord: KeyChord, _ fn: @escaping () -> Void) {
            guard !map.values.contains(chord) else { return }
            map[id] = chord
            actions[id] = fn
        }
        if s.switchShortcutActive { add(1, s.switchKey) { [weak self] in self?.toggle(reverse: false) } }
        if s.usageShortcutActive {
            add(2, s.usageKey) { [weak self] in
                self?.showOrCycleUsage()
            }
        }
        if s.reverseSwitcher && s.switchShortcutActive && model.mode == .switcher {
            add(3, KeyChord(Int(s.switchKey.key), s.switchKey.flags.union(.shift))) { [weak self] in
                self?.toggle(reverse: true)
            }
            add(5, KeyChord(kVK_ANSI_Grave, s.switchKey.flags)) { [weak self] in
                self?.toggle(reverse: true)
            }
        }
        let mode = model.mode
        if mode.expanded && panelVisible() && model.editingName == nil {
            let selected = model.current?.current
            let request = selected?.requestID
            if mode != .switcher && model.hover {
                add(4, KeyChord(kVK_Escape, [])) { [weak self] in
                    if let self, self.panelVisible() && self.model.hover {
                        _ = self.model.handleKey(code: kVK_Escape, flags: [])
                    }
                }
            }
            func panel(_ code: Int) {
                let chord = KeyChord(code, s.panelFlags)
                add(100 + UInt32(code), chord) { [weak self] in
                    guard let self, self.model.mode.expanded, self.model.current?.current.requestID == request else {
                        return
                    }
                    _ = self.model.handleKey(code: code, flags: chord.flags)
                }
            }
            if model.confirmingSession != nil {
                // Confirmation is a separate explicit click, with no decision hotkeys.
            } else if let composing = model.composingID, request == composing {
                let target: KeyTarget =
                    selected?.phase == .plan ? .feedback(composing) : .submit(composing, model.draft.index)
                if model.canUse(target) { panel(s.code(.submit)) }
            } else if mode.permitsSessionKeys {
                if mode.permitsNavigation { [kVK_UpArrow, kVK_DownArrow].forEach(panel) }
                panel(s.code(.jump))
                if let token = request, selected?.isWebRequest != true, model.visibleActions?.contains(token) == true {
                    if selected?.phase == .question {
                        let numbers = [
                            kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7,
                            kVK_ANSI_8, kVK_ANSI_9,
                        ]
                        for (idx, code) in numbers.enumerated()
                        where model.canUse(.option(token, model.draft.index, idx)) { panel(code) }
                        if model.canUse(.submit(token, model.draft.index)) { panel(s.code(.submit)) }
                    } else if model.canUse(.decision(token)) {
                        [s.code(.approve), s.code(.deny)].forEach(panel)
                        if selected?.metadata["allowSession"] == "true" { panel(s.code(.similar)) }
                    }
                }
            }
        }
        commands = actions
        guard mappings != map || handles.count != map.count else { return }
        for (id, handle) in handles where mappings[id] != map[id] {
            UnregisterEventHotKey(handle)
            handles.removeValue(forKey: id)
            pressed.remove(id)
        }
        mappings = map
        var conflict = false
        for (id, chord) in map where handles[id] == nil {
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                chord.key, chord.carbonFlags, EventHotKeyID(signature: signature, id: id), GetApplicationEventTarget(),
                0, &ref)
            if status == noErr, let ref { handles[id] = ref } else if id == 1 || id == 2 { conflict = true }
        }
        if model.shortcutConflict != conflict { model.shortcutConflict = conflict }
    }
    func showOrCycleUsage() {
        if model.mode == .usage && panelVisible() {
            model.cycleUsage?()
        } else {
            model.expand(.usage)
        }
    }
    private func toggle(reverse: Bool) {
        guard model.settings.enabled else { return }
        let holding = cycleTimer != nil
        if model.mode != .switcher {
            model.expand(.switcher)
            if reverse { model.moveSelection(-1) }
        } else if holding || reverse {
            model.moveSelection(reverse ? -1 : 1)
            didCycle = true
        } else {
            model.collapse()
            return
        }
        guard !holding else { return }
        let timer = Timer(timeInterval: 0.045, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let flags = NSEvent.modifierFlags
                let held = self.model.settings.switchKey.flags
                if self.model.mode != .switcher || !flags.isSuperset(of: held) {
                    self.cycleTimer?.invalidate()
                    self.cycleTimer = nil
                    if self.didCycle && self.model.mode == .switcher, let e = self.model.current?.current {
                        self.model.jump(e)
                    }
                    self.didCycle = false
                }
            }
        }
        cycleTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    func updateModifierHints() {
        let show = NSEvent.modifierFlags.contains(model.settings.panelFlags)
        if model.revealKeys != show { model.revealKeys = show }
    }
}
