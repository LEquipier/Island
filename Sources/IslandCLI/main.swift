import Darwin
import Foundation
import IslandCore
import IslandIntegrations
import IslandUsage
import IslandRemote

// The host may interpret *any* stdout content as an answer. Keep all command
// diagnostics away from event stdout, including while the GUI is offline.
private let arguments = Array(CommandLine.arguments.dropFirst())
private let wantsInput = arguments.first == "usage" || arguments.contains("--source") || arguments.contains("--validate")
private let limit = 1 << 20

private func readInput() -> Data {
    guard wantsInput, isatty(STDIN_FILENO) == 0 else { return Data() }
    var buffer = Data()
    do {
        while buffer.count <= limit {
            let next = try FileHandle.standardInput.read(upToCount: min(limit + 1 - buffer.count, 65536))
            guard let next, !next.isEmpty else { break }
            buffer.append(next)
        }
    } catch { return Data() }
    return buffer
}

private func run() -> Int32 {
    if arguments.first == "ssh" { return RemoteLogin.run(arguments:Array(arguments.dropFirst())) }
    let bytes = readInput()
    if arguments.first == "usage" {
        guard bytes.count <= limit else { return 1 }
        let result = UsageBridge.handle(arguments: arguments, stdin: bytes, root: IslandPaths.root)
        FileHandle.standardOutput.write(Data(result.output.utf8))
        return result.status
    }
    let result = IslandCommand.run(arguments: arguments, stdin: bytes, helperURL: Bundle.main.executableURL)
    FileHandle.standardOutput.write(Data(result.output.utf8))
    if !result.error.isEmpty { FileHandle.standardError.write(Data((result.error + "\n").utf8)) }
    return result.status
}

exit(run())
