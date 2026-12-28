import IslandCore
import SwiftUI

struct RichBody: View {
    let content: String
    var size: CGFloat
    var openFile: ((String) -> Void)?
    private enum Block {
        case heading(String, Int)
        case body(String)
        case code(String, String)
        case rule
        case bullet(String, String)
        case quote(String)
        case table(String)
    }
    private func blocks() -> [Block] {
        let lines = content.prefix(90000).components(separatedBy: .newlines)
        var result = [Block]()
        var fence: String?
        var syntax = ""
        var buffer = [String]()
        var table = [String]()
        func flushTable() {
            if !table.isEmpty { result.append(.table(table.joined(separator: "\n"))) }
            table.removeAll()
        }
        for raw in lines.prefix(1600) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if let marker = fence {
                if line.hasPrefix(marker) {
                    result.append(.code(syntax, buffer.joined(separator: "\n")))
                    buffer.removeAll()
                    fence = nil
                } else {
                    buffer.append(raw)
                }
                continue
            }
            if line.hasPrefix("|"), line.hasSuffix("|"), line.count > 2 {
                table.append(line)
                continue
            }
            flushTable()
            if line.hasPrefix("\u{60}\u{60}\u{60}") || line.hasPrefix("~~~") {
                fence = String(line.prefix(3))
                syntax = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            } else if line == "---" || line == "***" || line == "___" {
                result.append(.rule)
            } else if line.hasPrefix("#"), let space = line.firstIndex(of: " "),
                line[..<space].allSatisfy({ $0 == "#" })
            {
                result.append(
                    .heading(String(line[line.index(after: space)...]), line.distance(from: line.startIndex, to: space))
                )
            } else if ["- ", "* ", "+ "].contains(String(line.prefix(2))) {
                let rest = String(line.dropFirst(2))
                if rest.lowercased().hasPrefix("[x] ") {
                    result.append(.bullet("☑", String(rest.dropFirst(4))))
                } else if rest.hasPrefix("[ ] ") {
                    result.append(.bullet("☐", String(rest.dropFirst(4))))
                } else {
                    result.append(.bullet("•", rest))
                }
            } else if let space = line.firstIndex(of: " "), line[..<space].last == ".", line[..<space].count > 1,
                line[..<space].dropLast().allSatisfy(\.isNumber)
            {
                result.append(.bullet(String(line[..<space]), String(line[line.index(after: space)...])))
            } else if line.hasPrefix("> ") {
                result.append(.quote(String(line.dropFirst(2))))
            } else {
                result.append(.body(line))
            }
        }
        flushTable()
        if !buffer.isEmpty { result.append(.code(syntax, buffer.joined(separator: "\n"))) }
        return result
    }
    private func inline(_ value: String) -> Text {
        var string =
            (try? AttributedString(markdown: value, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(value)
        for run in string.runs where run.inlinePresentationIntent?.contains(.code) == true {
            string[run.range].font = .system(size: max(9, size - 0.3), design: .monospaced)
            string[run.range].foregroundColor = .white.opacity(0.92)
            string[run.range].backgroundColor = .white.opacity(0.11)
        }
        let ns = String(string.characters)
        if ns.contains("://") || ns.contains("localhost:") || ns.contains("127.0.0.1:") {
            let pattern = #"(?:https?://|(?:localhost|127\.0\.0\.1):[0-9]+)[^\s<>()\u0060\]\u3002\uff0c]*"#
            if let regex = try? NSRegularExpression(pattern: pattern) {
                for match in regex.matches(in: ns, range: NSRange(ns.startIndex..., in: ns)) {
                    guard let range = Range(match.range, in: ns), let portion = Range(range, in: string) else {
                        continue
                    }
                    let link = String(ns[range]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;"))
                    if string[portion].link == nil {
                        string[portion].link = URL(string: link.contains("://") ? link : "http://" + link)
                    }
                }
            }
        }
        return Text(string)
    }
    var body: some View {
        let oversized =
            content.utf8.count > 48_000 || content.split(separator: "\n", omittingEmptySubsequences: false).count > 1550
        let rows = oversized ? [] : blocks()
        if oversized {
            RawTextView(text: content, pointSize: size)
                .frame(height: 220)
        }
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let text, let depth):
                    inline(text).font(.system(size: size + CGFloat(max(1, 5 - depth)), weight: .bold)).padding(.top, 3)
                case .body(let text):
                    if text.isEmpty { Color.clear.frame(height: size * 0.45) } else { inline(text) }
                case .bullet(let marker, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(marker).foregroundStyle(.white.opacity(0.7))
                        inline(text)
                    }
                case .code(let lang, let text):
                    if lang == "diff" || lang == "patch" {
                        DiffBlock(path: "", diff: text, size: size)
                    } else {
                        CodeBlock(language: lang, source: text, size: size)
                    }
                case .quote(let text):
                    inline(text).foregroundStyle(.secondary).padding(.leading, 9)
                        .overlay(alignment: .leading) { Rectangle().fill(.white.opacity(0.3)).frame(width: 2) }
                case .table(let text):
                    let rows = text.split(separator: "\n").map {
                        $0.split(separator: "|", omittingEmptySubsequences: false).dropFirst().dropLast().map {
                            $0.trimmingCharacters(in: .whitespaces)
                        }
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                            ForEach(Array(rows.enumerated()), id: \.offset) { idx, cells in
                                if idx == 1 && cells.allSatisfy({ $0.allSatisfy { $0 == "-" || $0 == ":" } }) {
                                    Divider()
                                } else {
                                    GridRow {
                                        ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                                            inline(cell).fontWeight(idx == 0 ? .bold : .regular)
                                        }
                                    }
                                }
                            }
                        }.padding(8)
                    }.background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 6))
                case .rule: Divider()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(
            \.openURL,
            OpenURLAction { url in
                if (url.isFileURL || url.scheme == nil) && url.host == nil, let openFile {
                    openFile(url.path)
                    return .handled
                }
                if url.isFileURL, let openFile, url.host?.isEmpty != false {
                    openFile(url.path)
                    return .handled
                }
                if ["https", "http"].contains(url.scheme?.lowercased() ?? "") { return .systemAction }
                return .discarded
            }
        )
        .font(.system(size: size)).foregroundStyle(.white.opacity(0.84)).tint(.sky)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
    }
}

struct CodeBlock: View {
    let language: String, source: String
    let size: CGFloat
    @State private var copied = false
    private func colored() -> AttributedString {
        let text = String(source.prefix(48000))
        var value = AttributedString(text)
        let tokens: [(String, Color)] = [
            (
                #"\b(func|let|const|var|def|return|class|struct|if|else|true|false|in|from|import|async|await|public|private|new|throw|switch|case|enum|interface|for|while|guard|nil|null|type)\b"#,
                .purple
            ),
            (#"\b[0-9]+(?:\.[0-9]+)?\b"#, .tangerine),
            (#""[^"\n]*"|'[^'\n]*'"#, .seafoam),
            (#"(?m)(?:^|\s)(?://|#\s).*$"#, .secondaryInk),
        ]
        if text.count < 8000 {
            for (pattern, color) in tokens {
                guard let rx = try? NSRegularExpression(pattern: pattern) else { continue }
                for hit in rx.matches(in: text, range: NSRange(text.startIndex..., in: text)).prefix(300) {
                    if let span = Range(hit.range, in: text), let range = Range(span, in: value) {
                        value[range].foregroundColor = color
                    }
                }
            }
        }
        return value
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(language).font(.system(size: 10, weight: .medium))
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(source, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.system(size: 10))
                }
                .buttonStyle(.plain).help(tr("复制", "Copy"))
            }.padding(.horizontal, 9).frame(height: 22).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(colored()).font(.system(size: max(9, size - 0.2), design: .monospaced)).textSelection(.enabled)
                    .padding(9)
            }.background(.black.opacity(0.4))
        }.background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 6)).clipShape(
            RoundedRectangle(cornerRadius: 6))
    }
}

struct DiffBlock: View {
    let path: String
    let diff: String
    var size: CGFloat
    private struct Line: Identifiable {
        var id: Int, text: String, number: Int?, kind: String
        var ink: Color { kind == "+" ? .seafoam : (kind == "-" ? .rose : kind == "@" ? .sky : .secondaryInk) }
    }
    private var lines: [Line] {
        var old = 1
        var new = 1
        var result = [Line]()
        for (idx, raw) in diff.prefix(140000).components(separatedBy: "\n").prefix(2500).enumerated() {
            if raw.hasPrefix("--- ") || raw.hasPrefix("+++ ") || raw.hasPrefix("diff --git ") { continue }
            let start = String(raw.prefix(1))
            if raw.hasPrefix("@@") {
                let fields = raw.split(separator: " ")
                if fields.count >= 3 {
                    old = Int(fields[1].dropFirst().prefix(while: \.isNumber)) ?? old
                    new = Int(fields[2].dropFirst().prefix(while: \.isNumber)) ?? new
                }
                result.append(.init(id: idx, text: raw, number: nil, kind: "@"))
            } else {
                result.append(.init(id: idx, text: raw, number: start == "-" ? old : new, kind: start))
                if start != "+" { old += 1 }
                if start != "-" { new += 1 }
            }
        }
        return result
    }
    var body: some View {
        let oversized =
            diff.split(separator: "\n", omittingEmptySubsequences: false).count > 2400 || diff.utf8.count > 90000
        let rows = oversized ? [] : lines
        let plus = rows.filter { $0.kind == "+" }.count
        let minus = rows.filter { $0.kind == "-" }.count
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if !path.isEmpty {
                    Text(path).foregroundStyle(.white.opacity(0.8)).lineLimit(1).truncationMode(.middle)
                }
                if !oversized {
                    Text("+\(plus)").foregroundStyle(Color.seafoam)
                    Text("−\(minus)").foregroundStyle(Color.rose)
                }
                Spacer()
            }.font(.system(size: size - 0.2, weight: .medium, design: .monospaced)).padding(.horizontal, 9).padding(
                .vertical, 5)
            if oversized { RawTextView(text: diff, pointSize: size).frame(height: 220) }
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(row.number.map { String($0) } ?? "").opacity(0.55).frame(width: 31, alignment: .trailing)
                        Text(row.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .foregroundStyle(row.ink)
                    .background(row.ink.opacity(["+", "-", "@"].contains(row.kind) ? 0.115 : 0))
                }
            }.font(.system(size: size - 0.25, design: .monospaced))
        }
        .background(.white.opacity(0.064))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(0.05)))
    }
}

/// Preserve exact, selectable content for large plans and patches rather
/// than constructing thousands of SwiftUI rows or truncating a request.
private struct RawTextView: NSViewRepresentable {
    let text: String
    let pointSize: CGFloat
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        if let control = scroll.documentView as? NSTextView {
            control.isEditable = false
            control.isSelectable = true
            control.isRichText = false
            control.drawsBackground = false
            control.textColor = .white
            control.textContainerInset = NSSize(width: 7, height: 7)
            control.textContainer?.widthTracksTextView = true
        }
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let control = scroll.documentView as? NSTextView else { return }
        control.font = NSFont.monospacedSystemFont(ofSize: pointSize, weight: .regular)
        if control.string != text {
            control.string = text
            control.scrollToBeginningOfDocument(nil)
        }
    }
}
