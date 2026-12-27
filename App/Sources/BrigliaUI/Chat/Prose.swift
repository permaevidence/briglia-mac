import AppKit
import SwiftUI

struct Prose: View {
    let text: String
    let l: L
    var scale: CGFloat = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(MessageBlock.parse(text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .paragraph(let string):
                    Text(Self.inline(string, scale: scale)).lineSpacing(3)
                case .heading(let string):
                    Text(Self.inline(string, scale: scale)).font(Theme.body(15 * scale, weight: .semibold)).padding(.top, 2)
                case .bullets(let items):
                    list(items) { _ in "•" }
                case .numbered(let items):
                    list(items) { "\($0 + 1)." }
                case .code(let string):
                    CodeBlock(code: string, l: l, scale: scale)
                }
            }
        }
        .font(Theme.body(14 * scale))
        .foregroundStyle(Theme.ink)
        .tint(Theme.chestnut)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func list(_ items: [String], marker: @escaping (Int) -> String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(marker(index)).monospacedDigit().frame(minWidth: 14, alignment: .trailing)
                    Text(Self.inline(item, scale: scale)).lineSpacing(3)
                }
            }
        }
    }

    static func allows(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    static func inline(_ string: String, scale: CGFloat = 1) -> AttributedString {
        var result = MessageBlock.inline(string)
        for run in result.runs {
            if let url = run.link, !allows(url) { result[run.range].link = nil }
            if run.inlinePresentationIntent?.contains(.code) == true {
                result[run.range].font = Font.system(size: 13 * scale, design: .monospaced)
                result[run.range].backgroundColor = Theme.sunken
            }
        }
        return result
    }
}

private struct CodeBlock: View {
    let code: String
    let l: L
    var scale: CGFloat = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(code, forType: .string)
            } label: {
                Label(l("Copy code", "Copia codice"), systemImage: "doc.on.doc")
            }
            .font(Theme.body(11 * scale))
            .buttonStyle(.plain)
            .foregroundStyle(Theme.soft)
            .frame(maxWidth: .infinity, alignment: .trailing)
            Text(verbatim: code)
                .font(.system(size: 12 * scale, design: .monospaced))
                .textSelection(.enabled)
        }
        .padding(12)
        .background(Theme.sunken, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
