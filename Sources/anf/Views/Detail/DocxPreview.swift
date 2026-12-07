import SwiftUI

/// Native docx preview: headings, tables, lists and bold parsed straight from
/// the document XML and rendered as full-width dark-mode blocks — instant,
/// unlike Quick Look's paginated page image that re-renders per selection and
/// never fills the pane.
struct DocxPreview: View {
    let url: URL
    var fontSize: CGFloat = 14

    @State private var blocks: [DocxBlock]?

    var body: some View {
        Group {
            if let blocks, blocks.isEmpty {
                // Parse produced nothing (exotic/locked file) — text fallback.
                DocumentTextPreview(url: url, fontSize: fontSize)
            } else if let blocks {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: max(9, fontSize * 0.55)) {
                        ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                            view(for: block)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                }
                .background(Color(nsColor: .textBackgroundColor).opacity(0.6))
            } else {
                ProgressView().controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: url) {
            blocks = nil
            let target = url
            // Unzip + XML parse block their thread — preview queue, skipped
            // entirely when the selection moves on first (see PreviewWork).
            let result = await PreviewWork.run { _ -> Handoff<[DocxBlock]> in
                Handoff(target.pathExtension.lowercased() == "hwpx"
                    ? HwpxStructure.parse(hwpxAt: target)
                    : DocxStructure.parse(docxAt: target))
            }
            guard let parsed = result?.value, !Task.isCancelled else { return }
            blocks = parsed
        }
    }

    @ViewBuilder private func view(for block: DocxBlock) -> some View {
        switch block {
        case .header(let level, let text):
            let scale: CGFloat = [1.55, 1.32, 1.18, 1.08, 1.02, 1.0][min(level, 6) - 1]
            Text(text)
                .font(.system(size: fontSize * scale, weight: .bold))
                .padding(.top, level <= 2 ? fontSize * 0.7 : fontSize * 0.3)
                .textSelection(.enabled)
        case .paragraph(let runs):
            Text(attributed(runs))
                .lineSpacing(fontSize * 0.22)
                .textSelection(.enabled)
        case .listItem(let text, let level):
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text("•")
                    .font(.system(size: fontSize, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: fontSize * 1.3, alignment: .leading)
                Text(text)
                    .font(.system(size: fontSize))
                    .lineSpacing(fontSize * 0.22)
                    .textSelection(.enabled)
            }
            .padding(.leading, CGFloat(level) * fontSize * 1.2)
        case .table(let rows):
            // Not lazy (rows need a shared, content-sized grid), so the row
            // count is capped: a 5,000-row table used to build every cell —
            // each a selectable Text — on main the moment it scrolled into view.
            let limit = DocxTableLimit.split(rowCount: rows.count)
            VStack(spacing: 0) {
                ForEach(Array(rows.prefix(limit.shown).enumerated()), id: \.offset) { i, row in
                    if i > 0 { Divider() }
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(Array(row.enumerated()), id: \.offset) { j, cell in
                            if j > 0 { Divider() }
                            Text(cell)
                                .font(.system(size: fontSize))
                                .textSelection(.enabled)
                                .padding(.horizontal, 10).padding(.vertical, 7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                if limit.hidden > 0 {
                    Divider()
                    Text(L("… \(limit.hidden) more rows", "… 외 \(limit.hidden)개 행"))
                        .font(.system(size: fontSize - 1))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .background(Color.primary.opacity(0.03))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }

    private func attributed(_ runs: [(text: String, bold: Bool)]) -> AttributedString {
        var out = AttributedString()
        for r in runs {
            var a = AttributedString(r.text)
            a.font = .system(size: fontSize, weight: r.bold ? .bold : .regular)
            out += a
        }
        return out
    }
}

/// How many rows of one docx/hwpx table the inspector renders (tested). The
/// rest collapse into a "… N more rows" footer — the preview is for
/// recognizing a document, not reading a 5,000-row ledger.
enum DocxTableLimit {
    static let maxRows = 200

    static func split(rowCount: Int) -> (shown: Int, hidden: Int) {
        let shown = min(max(rowCount, 0), maxRows)
        return (shown, max(rowCount, 0) - shown)
    }
}
