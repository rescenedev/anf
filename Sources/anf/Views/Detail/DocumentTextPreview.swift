import SwiftUI
import PDFKit

/// Extracts plain text from ZIP+XML office documents (hwpx / docx / pptx / xlsx)
/// by unzipping the text-bearing XML and stripping tags, and from PDFs via
/// PDFKit. No QuickLook generator (e.g. 알한글) required — just a readable body.
enum DocumentText {
    static func canExtract(_ ext: String) -> Bool {
        ["hwpx", "docx", "pptx", "xlsx", "pdf"].contains(ext.lowercased())
    }

    /// Pages to walk per PDF — bounds extraction time on thousand-page scans.
    private static let pdfPageCap = 200

    /// `cancel`: set when the caller no longer wants the result (the inspector
    /// selection moved on). Extraction stops at the next stage boundary and the
    /// running `unzip` is killed; the partial result must then be discarded.
    static func extract(_ url: URL, cancel: CancelFlag? = nil) -> String? {
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" { return extractPDF(url, cancel: cancel) }
        guard canExtract(ext),
              FileManager.default.isExecutableFile(atPath: "/usr/bin/unzip") else { return nil }
        if ext == "xlsx" { return extractXLSX(url, cancel: cancel) }
        let pattern: String
        switch ext {
        case "hwpx": pattern = "Contents/*.xml"
        case "docx": pattern = "word/document.xml"
        case "pptx": pattern = "ppt/slides/*.xml"
        default:     pattern = "*.xml"
        }
        let cmd = "unzip -p \(shq(url.path)) \(shq(pattern)) 2>/dev/null"
        let raw = ExternalTools.run("/bin/sh", ["-c", cmd], maxLines: 200_000, timeout: 8, cancel: cancel)
            .joined(separator: "\n")
        guard !raw.isEmpty, cancel?.isSet != true else { return nil }
        return strip(raw)
    }

    private static func shq(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// PDFKit text layer (no OCR — image-only scans have no text to extract).
    private static func extractPDF(_ url: URL, cancel: CancelFlag? = nil) -> String? {
        guard let doc = PDFDocument(url: url), !doc.isLocked else { return nil }
        var parts: [String] = []
        for i in 0 ..< min(doc.pageCount, pdfPageCap) {
            if cancel?.isSet == true { return nil }
            if let s = doc.page(at: i)?.string, !s.isEmpty { parts.append(s) }
        }
        let joined = parts.joined(separator: "\n")
        return joined.isEmpty ? nil : joined
    }

    // MARK: - xlsx (spreadsheet body)

    /// Reconstruct an xlsx body cell-by-cell in row order, resolving shared-string
    /// indices against xl/sharedStrings.xml. The old path dumped ONLY sharedStrings
    /// with no separators, so every cell glued into one run-on line and numeric /
    /// inline-string sheets showed nothing. Internal so unit tests can drive it.
    static func extractXLSX(_ url: URL, cancel: CancelFlag? = nil) -> String? {
        let shared = xlsxSharedStrings(url, cancel: cancel)
        var lines: [String] = []
        let sheetCap = 8
        for sheet in unzipList(url, glob: "xl/worksheets/sheet*.xml", cancel: cancel).sorted().prefix(sheetCap) {
            if cancel?.isSet == true { return nil }
            guard let xml = unzipEntry(url, sheet, cancel: cancel) else { continue }
            for row in xlsxFragments(xml, tag: "row") {
                let cells = xlsxFragments(row.body, tag: "c").map { xlsxCellValue(attrs: $0.attrs, body: $0.body, shared: shared) }
                let line = cells.joined(separator: "\t")
                if !line.trimmingCharacters(in: .whitespaces).isEmpty { lines.append(line) }
            }
        }
        // Couldn't read a worksheet (unusual layout) but have strings → at least
        // show them one per line, still readable (no glue).
        if lines.isEmpty, !shared.isEmpty { lines = shared.filter { !$0.isEmpty } }
        let body = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? nil : body
    }

    private static func xlsxSharedStrings(_ url: URL, cancel: CancelFlag?) -> [String] {
        guard let xml = unzipEntry(url, "xl/sharedStrings.xml", cancel: cancel) else { return [] }
        // A shared string may be several rich-text runs: <si><r><t>a</t></r><r><t>b</t></r></si>.
        return xlsxFragments(xml, tag: "si").map { xlsxTexts(in: $0.body).joined() }
    }

    private static func xlsxCellValue(attrs: String, body: String, shared: [String]) -> String {
        switch xlsxTypeAttr(in: attrs) {
        case "s":   // shared-string index
            let v = xlsxFirstTag("v", in: body).trimmingCharacters(in: .whitespacesAndNewlines)
            if let i = Int(v), i >= 0, i < shared.count { return shared[i] }
            return ""
        case "inlineStr":
            return xlsxTexts(in: body).joined()
        default:    // "str" formula result, or numeric / boolean / date serial
            return decodeXMLEntities(xlsxFirstTag("v", in: body))
        }
    }

    /// Compiled once. These ran through `NSRegularExpression(pattern:)` per
    /// row AND per cell — a 50k-cell sheet compiled ~150k regexes, which cost
    /// far more than the matching itself.
    private static let xlsxFragmentRegexes: [String: NSRegularExpression] = {
        var out: [String: NSRegularExpression] = [:]
        for tag in ["row", "c", "si", "t", "v"] { out[tag] = xlsxFragmentRegex(tag) }
        return out
    }()
    private static let xlsxTypeAttrRegex = try? NSRegularExpression(pattern: "\\bt=\"([^\"]*)\"")

    private static func xlsxFragmentRegex(_ tag: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: "<\(tag)(\\s[^>]*)?>(.*?)</\(tag)>",
                                 options: [.dotMatchesLineSeparators])
    }

    /// `<tag …>body</tag>` fragments (attrs + body), self-closing tags skipped.
    private static func xlsxFragments(_ xml: String, tag: String) -> [(attrs: String, body: String)] {
        guard let re = xlsxFragmentRegexes[tag] ?? xlsxFragmentRegex(tag) else { return [] }
        let ns = xml as NSString
        return re.matches(in: xml, range: NSRange(location: 0, length: ns.length)).map { m in
            let a = m.range(at: 1).location != NSNotFound ? ns.substring(with: m.range(at: 1)) : ""
            return (a, ns.substring(with: m.range(at: 2)))
        }
    }

    private static func xlsxTexts(in xml: String) -> [String] {
        xlsxFragments(xml, tag: "t").map { decodeXMLEntities($0.body) }
    }

    private static func xlsxFirstTag(_ tag: String, in body: String) -> String {
        xlsxFragments(body, tag: tag).first?.body ?? ""
    }

    /// The cell's `t="…"` type attribute ("s", "inlineStr", "str", …).
    private static func xlsxTypeAttr(in attrs: String) -> String {
        guard let re = xlsxTypeAttrRegex else { return "" }
        let ns = attrs as NSString
        if let m = re.firstMatch(in: attrs, range: NSRange(location: 0, length: ns.length)) {
            return ns.substring(with: m.range(at: 1))
        }
        return ""
    }

    private static func unzipEntry(_ url: URL, _ entry: String, cancel: CancelFlag?) -> String? {
        let cmd = "unzip -p \(shq(url.path)) \(shq(entry)) 2>/dev/null"
        let raw = ExternalTools.run("/bin/sh", ["-c", cmd], maxLines: 200_000, timeout: 8, cancel: cancel)
            .joined(separator: "\n")
        return raw.isEmpty ? nil : raw
    }

    private static func unzipList(_ url: URL, glob: String, cancel: CancelFlag?) -> [String] {
        let cmd = "unzip -Z1 \(shq(url.path)) \(shq(glob)) 2>/dev/null"
        return ExternalTools.run("/bin/sh", ["-c", cmd], maxLines: 1000, timeout: 8, cancel: cancel)
            .filter { !$0.isEmpty }
    }

    /// XML entity decode, `&amp;` LAST so "&amp;lt;" doesn't collapse to "<".
    private static func decodeXMLEntities(_ s: String) -> String {
        var t = s
        for (k, v) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"),
                       ("&#10;", "\n"), ("&#9;", "\t"), ("&amp;", "&")] {
            t = t.replacingOccurrences(of: k, with: v)
        }
        return t
    }

    /// Internal (not private) so unit tests can exercise tag/entity stripping.
    static func strip(_ s: String) -> String {
        var t = s
        // Paragraph boundaries → newlines (HWPML / OOXML / ODF).
        for end in ["</hp:p>", "</w:p>", "</a:p>", "</text:p>"] {
            t = t.replacingOccurrences(of: end, with: "\n")
        }
        // Drop all remaining tags.
        t = t.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        // Decode common entities.
        for (k, v) in ["&lt;": "<", "&gt;": ">", "&quot;": "\"",
                       "&apos;": "'", "&#10;": "\n", "&#9;": "\t", "&amp;": "&"] {
            t = t.replacingOccurrences(of: k, with: v)
        }
        t = t.replacingOccurrences(of: "&#[0-9]+;", with: " ", options: .regularExpression)
        // Trim lines, collapse runs of blank lines.
        var out: [String] = []
        var blank = false
        for line in t.split(separator: "\n", omittingEmptySubsequences: false) {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.isEmpty { if !blank { out.append("") }; blank = true }
            else { out.append(l); blank = false }
        }
        return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Inspector preview for office documents: shows the extracted body text.
struct DocumentTextPreview: View {
    let url: URL
    var fontSize: CGFloat = 12.5
    @State private var text: String?
    @State private var loading = true

    var body: some View {
        Group {
            if loading {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("Extracting text…", "본문 추출 중…")).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            } else if let text, !text.isEmpty {
                // TextKit, not one big SwiftUI Text: Text lays out the WHOLE
                // body before painting, which hitched the arrow keys on long
                // documents (same fix as the json/plain-text previews).
                PlainTextScrollView(text: text, fontSize: fontSize)
                    .background(Color(nsColor: .textBackgroundColor).opacity(0.6))
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "doc.text").font(.system(size: 26)).foregroundStyle(.tertiary)
                    Text(L("No text to preview", "미리볼 텍스트가 없습니다")).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) {
            loading = true
            let target = url
            // unzip + waitUntilExit / the cache's NSCondition wait block their
            // thread: preview queue, not the cooperative pool (see PreviewWork).
            let result = await PreviewWork.run { cancel in
                DocumentTextCache.shared.text(for: target, cancel: cancel)
            }
            guard let extracted = result, !Task.isCancelled else { return }
            text = extracted
            loading = false
        }
    }
}
