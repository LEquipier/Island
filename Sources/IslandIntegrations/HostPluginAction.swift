import Foundation
import IslandCore

public enum HostPluginAction: String, Sendable {
    case enable, disable, restartGateway
}

struct HostPluginControl {
    var definition: HookDefinition
    var paths: IntegrationPaths
    var override: URL? = nil
    var executable: URL? {
        guard ["hermes","openclaw"].contains(definition.agent) else { return nil }
        if paths.home.path != FileManager.default.homeDirectoryForCurrentUser.path { return override }
        let candidates = [paths.home.appendingPathComponent(".local/bin"),paths.home.appendingPathComponent(".bun/bin"),
                          URL(fileURLWithPath:"/opt/homebrew/bin"), URL(fileURLWithPath:"/usr/local/bin")]
        return candidates.map { $0.appendingPathComponent(definition.agent) }.first { FileManager.default.isExecutableFile(atPath:$0.path) }
    }

    func execute(_ action: HostPluginAction) throws {
        guard let executable else { throw IntegrationError.invalid(definition.name + " CLI") }
        let args: [String]
        switch action {
        case .enable: args = ["plugins","enable","island"]
        case .disable: args = ["plugins","disable","island"]
        case .restartGateway:
            guard definition.agent == "openclaw" else { throw IntegrationError.invalid(definition.name) }
            args = ["gateway","restart","--safe"]
        }
        let profile = definition.folderURL(paths.home)
        var env = [String:String]()
        if definition.agent == "hermes" { env["HERMES_HOME"] = profile.path }
        else {
            env["OPENCLAW_STATE_DIR"] = profile.path
            env["OPENCLAW_CONFIG_PATH"] = profile.appendingPathComponent("openclaw.json").path
        }
        _ = try LocalProgram.run(executable,arguments:args,paths:paths,timeLimit:45,additionalEnvironment:env)
    }
}
