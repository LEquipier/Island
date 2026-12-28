#if canImport(IslandIntegrations)
import IslandCore
import IslandIntegrations
import Foundation

/// A health check only observes known install state. It never re-inserts a
/// removed handler or edits its trust. Look for newly broken registrations.
struct IntegrationSnapshot: Sendable {
    var missing = Set<String>()
    var roots = [String: [URL]]()
    init(_ states: [HookStatus]) {
        for item in states where item.installed {
            if !item.missingEvents.isEmpty { missing.insert(item.name) }
            if item.isCustom {
                let parent = item.path.deletingLastPathComponent()
                let home: URL
                switch item.agent {
                case "hermes": home = parent.deletingLastPathComponent().deletingLastPathComponent()
                case "grok": home = parent.deletingLastPathComponent()
                default: home = parent
                }
                roots[item.agent, default: []].append(home)
            }
        }
    }
}
#endif
