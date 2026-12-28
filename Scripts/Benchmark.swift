import Foundation

/// Offline event fixture for repeatable comparisons of session filtering,
/// sorting, updates and grouping. No files, network or live agent activity.
@main struct SessionBenchmark {
    static func main() {
        var board = SessionBoard()
        let stamp = Date(timeIntervalSince1970: 1_800_000_000)
        let jobs = (0..<120).map { i -> IslandEvent in
            let isChild = i >= 90
            let metadata = isChild ? ["parentID": "task-\(i % 15)"] : [:]
            return IslandEvent(
                agent: "codex", sessionID: "task-\(i)", phase: .working,
                timestamp: stamp.addingTimeInterval(Double(i)), cwd: "/tmp/IslandExample",
                prompt: String(repeating: "实现筛选、收藏和上下文提示。Implement filtering and pinned sessions. ", count: 14),
                tool: "Read", command: "Sources/Home.swift", metadata: metadata)
        }
        for e in jobs { board.ingest(e) }
        var sum = 0
        var times = [Double]()
        for j in 0..<5 {
            let start = ProcessInfo.processInfo.systemUptime
            for i in 0..<200 {
                var e = jobs[(i * 7) % jobs.count]
                e.timestamp = stamp.addingTimeInterval(121 + Double(i + j * 200))
                e.command = "Sources/File\(i).swift"
                board.ingest(e)
                let rows = board.visible
                sum += rows.count
                for row in rows.prefix(10) {
                    sum += board.children(of: row.id).count
                    sum += row.title.utf8.count
                }
            }
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        print("120 sessions, 200 events per pass, median (ms)", String(format: "%.3f", times.sorted()[2]), "check", sum)
    }
}
