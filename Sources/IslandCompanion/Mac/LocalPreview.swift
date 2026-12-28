#if os(macOS)
import Foundation
import IslandCore

/// Use the same no-symlink file reader on Mac as on remote devices. This
/// interface does not change any sharing grant and never contacts a device.
public struct LocalPreview: Sendable {
    public var name: String
    public var text: String?
    public var bitmap: Data?
    public var isPDF: Bool
    public static func read(_ reference: String, event: IslandEvent) throws -> LocalPreview {
        guard event.metadata["remote"] == nil, event.cwd.hasPrefix("/"),
            !event.cwd.contains("\0"), !reference.contains("\0"),
            reference.utf8.count < 1800,
            !["custom", "demo", "ssh"].contains(event.metadata["source"] ?? "")
        else { throw CompanionFailure.fileUnavailable }
        let project = try SharedProject(URL(fileURLWithPath: event.cwd, isDirectory: true))
        var selected = event
        selected.message = ""
        let references = CompanionFiles.references(event)
        guard references.contains(reference) else { throw CompanionFailure.fileUnavailable }
        selected.metadata["files"] = String(decoding: try JSONEncoder().encode([reference]), as: UTF8.self)
        guard let item = CompanionFiles.permits(event: selected, projects: [project]).first else {
            throw CompanionFailure.fileUnavailable
        }
        let loaded = try CompanionFiles.preview(item)
        return LocalPreview(
            name: item.document.name,
            text: item.document.kind == .text ? String(data: loaded.bytes, encoding: .utf8) : nil,
            bitmap: item.document.kind == .text ? nil : loaded.bytes, isPDF: item.document.kind == .pdf)
    }
}

extension CompanionCenter {
    /// When the notch is disabled, a live authorized phone may still accept a
    /// local interactive request. On disconnect control returns to the host.
    public func canHandle(_ event: IslandEvent) -> Bool {
        guard enabled, onReply != nil, event.metadata["remote"] == nil, event.metadata["source"] == "hook",
            let access = preferences.devices.first(where: {
                activeIDs.contains($0.id) && $0.access.details && $0.access.replies
            })?.access
        else { return false }
        var item = IslandSession(event: event)
        item.pending = [event]
        var candidate = CompanionBoard()
        let state = candidate.snapshot(
            [item], name: "", access: access, projects: [], allowFollowUp: { _ in false }, replyHandler: true)
        return state.sessions.first?.canReply == true
    }
}
#endif
