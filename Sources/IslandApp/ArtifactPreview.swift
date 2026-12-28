#if canImport(IslandCompanion)
import SwiftUI
import IslandCompanion
import IslandCore

struct ArtifactPreview: View {
    let event: IslandEvent
    let ref: String
    let reveal: () -> Void
    @State private var snapshot: LocalPreview?
    @State private var failed = false
    @State private var zoom = 1.0
    @State private var plainText = false
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text").foregroundStyle(.secondary)
                Text(snapshot?.name ?? (ref as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
                    .fontWeight(.medium)
                Spacer()
                if let value = snapshot {
                    if value.text != nil && value.name.hasSuffix(".md") {
                        Picker("", selection: $plainText) {
                            Text(tr("预览", "Preview")).tag(false)
                            Text(tr("原文", "Source")).tag(true)
                        }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    }
                    Button {
                        zoom = max(0.65, zoom - 0.15)
                    } label: {
                        Image(systemName: "minus.magnifyingglass")
                    }
                    Button {
                        zoom = min(3.0, zoom + 0.15)
                    } label: {
                        Image(systemName: "plus.magnifyingglass")
                    }
                }
                Button(action: reveal) { Image(systemName: "folder") }.help(tr("在访达中显示", "Show in Finder"))
            }.padding(.leading, 80).padding(.trailing, 16).frame(height: 49)
            Divider()
            if let value = snapshot {
                if let text = value.text {
                    ScrollView {
                        if value.name.hasSuffix(".md") && !plainText {
                            RichBody(content: text, size: 14 * zoom).padding(18).environment(\.colorScheme, .dark)
                        } else {
                            Text(text).font(.system(size: 12 * zoom, design: .monospaced))
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(18)
                        }
                    }.background(
                        value.name.hasSuffix(".md") && !plainText
                            ? Color(white: 0.09) : Color(nsColor: .textBackgroundColor))
                } else if let bytes = value.bitmap, let image = NSImage(data: bytes) {
                    GeometryReader { geo in
                        ScrollView([.vertical, .horizontal]) {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                                .frame(width: (geo.size.width - 28) * zoom, height: (geo.size.height - 28) * zoom)
                                .frame(minWidth: geo.size.width - 28, minHeight: geo.size.height - 28)
                                .padding(14)
                        }
                    }.background(Color.black.opacity(0.8))
                }
                Divider()
                HStack {
                    Text(value.isPDF ? tr("PDF 首页", "PDF · first page") : event.projectName)
                    Spacer()
                    Text(tr("只读", "Read-only"))
                }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16).frame(height: 28)
            } else if failed {
                ContentUnavailableView(
                    tr("无法预览这个文件", "Preview unavailable"), systemImage: "doc.badge.ellipsis",
                    description: Text(
                        tr(
                            "本地预览支持项目内由会话引用的文本、图片和 PDF 首页。文件可能已变更、过大或不在允许的范围内。",
                            "Preview supports referenced project text, images and the first page of a PDF. The file may be large, changed, protected or outside the project."
                        )))
            } else {
                ProgressView().frame(maxHeight: .infinity)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea()
            .task {
                let path = ref
                let source = event
                snapshot = await Task.detached(priority: .userInitiated) { try? LocalPreview.read(path, event: source) }
                    .value
                failed = snapshot == nil
            }
    }
}
#endif
