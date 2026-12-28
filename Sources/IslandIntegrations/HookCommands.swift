import Foundation
import IslandCore

extension IslandCommand {
    static func configure(_ arguments: [String], paths: IntegrationPaths, helperURL: URL?) -> Result {
        let command = arguments.dropFirst().first ?? "list"
        let args = Array(arguments.dropFirst(2))
        let manager = HookManager(home:paths.home,helperURL:helperURL,root:paths.root)
        func printJSON(_ value: Any) -> Result { Result(IntegrationFiles.text(value,pretty:true) + "\n") }
        do {
            switch command {
            case "templates":
                return printJSON(try templates(observeOnly:args.contains("--observe-only")))
            case "list", "status":
                let statuses = manager.statuses()
                if args.contains("--json") {
                    return printJSON(statuses.map { row -> HookJSON in
                        ["id":row.id,"agent":row.agent,"name":row.name,"detected":row.detected,"installed":row.installed,
                         "interactive":row.interactive,"conflict":row.conflict,"manual":row.manual,"issues":row.issues,
                         "path":row.path.path,"events":row.events,"missingEvents":row.missingEvents]
                    })
                }
                let lines = statuses.map { row -> String in
                    let category = row.installed ? (row.interactive ? "connected" : "observing") :
                        (row.manual ? "manual" : (row.detected ? "detected" : "not detected"))
                    let flags = row.issues + (row.conflict ? ["interactive hook conflict"] : [])
                    return [row.id,category,flags.joined(separator:", ")].joined(separator:"\t")
                }
                return Result(lines.joined(separator:"\n") + "\n")
            case "prepare":
                try manager.prepareHelper()
                return Result(manager.helperURL.path + "\n")
            case "add":
                guard args.count == 2, args[1].hasPrefix("/") else { throw IntegrationError.invalid("hooks add <agent> <absolute-directory>") }
                let id = try manager.addConfiguration(args[0],directory:URL(fileURLWithPath:args[1],isDirectory:true))
                return Result(id + "\n")
            case "remove-all":
                guard args == ["--yes"] else { throw IntegrationError.invalid("hooks remove-all --yes") }
                try manager.removeAll()
                return Result("OK\n")
            case "install","repair","restore","remove","forget":
                if command == "install", args.count == 3, args[0] == "dsh",args[1] == "--profile" {
                    try manager.installDSH(profile:args[2])
                    return Result("OK\n")
                }
                guard let id = args.first, args.count == 1 || (command == "install" && args.dropFirst() == ["--observe-only"]) else {
                    throw IntegrationError.invalid("hooks \(command) <id>")
                }
                switch command {
                case "install": try manager.install(id,observeOnly:args.contains("--observe-only"))
                case "remove": try manager.remove(id)
                case "forget": try manager.forgetConfiguration(id)
                default: try manager.repair(id)
                }
                return Result("OK\n")
            default: throw IntegrationError.invalid(command)
            }
        } catch {
            return Result(status:1,error:error.localizedDescription)
        }
    }

    /// Export a host-independent build artifact. Use a fixed synthetic home
    /// so packaging never reads the current user's hook files or credentials.
    static func templates(observeOnly: Bool) throws -> HookJSON {
        let home = URL(fileURLWithPath:"/__ISLAND_BUILD_PROFILE__",isDirectory:true)
        let paths = IntegrationPaths(home:home)
        func replace(_ value: String) -> String {
            value.replacingOccurrences(of:paths.helper.path,with:"__ISLAND_HELPER__")
                .replacingOccurrences(of:paths.root.path,with:"__ISLAND_ROOT__")
        }
        var all = HookJSON()
        for spec in HookCatalog.all where ![.manual,.editor].contains(spec.format) {
            var handlers = HookJSON()
            var files = [HookJSON]()
            let observer = observeOnly || !spec.canApprove
            if spec.format.jsonFile {
                for event in spec.events {
                    let template = spec.handler(paths:paths,event:event,observeOnly:observer)
                    handlers[event] = template.mapValues { value -> Any in
                        if let string = value as? String { return replace(string) }
                        return value
                    }
                }
            } else if spec.format.tomlFile {
                let content = replace(HookBlock.toml(spec,paths:paths))
                files.append(["path":spec.folder + "/" + spec.file,"content":content,"append":true])
            } else {
                let outputs = try PluginFiles.render(spec,paths:paths,observeOnly:observer)
                for file in outputs {
                    guard file.url.path.hasPrefix(home.path + "/") else { throw IntegrationError.unsafePath(file.url.path) }
                    let relative = String(file.url.path.dropFirst(home.path.count + 1))
                    files.append(["path":relative, "content":replace(String(decoding:file.data,as:UTF8.self)), "append":file.append])
                }
            }
            all[spec.id] = ["agent":spec.agent,"format":spec.format.rawValue,"folder":spec.folder,"file":spec.file,
                            "path":spec.folder + "/" + spec.file,"events":spec.events,"handlers":handlers,"files":files,
                            "interactive":!observer, "name":spec.name,"binaries":spec.binaries] as HookJSON
        }
        return all
    }
}
