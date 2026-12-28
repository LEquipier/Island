import SwiftUI
import AppKit

package struct UsageGroup<Content: View>: View {
    let title: String
    var note: String
    @ViewBuilder var content: () -> Content
    package init(_ title: String, _ note: String = "", @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.note = note
        self.content = content
    }
    package var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if !title.isEmpty {
                Text(title).font(.system(size: 13, weight: .semibold)).padding(.leading, 10)
            }
            VStack(alignment: .leading, spacing: 0) { content() }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10)
                .background(.primary.opacity(0.038), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.022)))
            if !note.isEmpty {
                Text(note).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct UsageRow<Content: View>: View {
    let title: String
    let caption: String
    @ViewBuilder var content: () -> Content
    init(_ title: String, _ caption: String = "", @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.caption = caption
        self.content = content
    }
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12.5, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                if !caption.isEmpty {
                    Text(caption).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            content().controlSize(.small)
        }
        .frame(minHeight: 18).padding(.vertical, 10)
    }
}

struct UsageToggle: View {
    let title: String
    @Binding var enabled: Bool
    var caption: String
    init(_ title: String, _ value: Binding<Bool>, _ caption: String = "") {
        self.title = title
        _enabled = value
        self.caption = caption
    }
    var body: some View {
        UsageRow(title, caption) {
            Toggle(title, isOn: $enabled).toggleStyle(.switch).labelsHidden().controlSize(.mini).accessibilityLabel(title)
        }
    }
}

func copyUsageText(_ value: String, secret: Bool = false) {
    let board = NSPasteboard.general
    board.clearContents()
    if secret {
        board.setString("", forType: .init("org.nspasteboard.ConcealedType"))
        board.setString("", forType: .init("org.nspasteboard.TransientType"))
    }
    board.setString(value, forType: .string)
}
