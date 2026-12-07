import AppKit

enum PaletteSearch {
    // MARK: - fd (filenames, scoped to `root` and below)

    /// Every search below takes the caller's `cancel` flag: a superseded or
    /// closed search must kill its child process, not let it walk the tree to
    /// the end (on a dead mount: forever) behind a newer one.
    static func fdNames(root: URL, needle: String, cap: Int, cancel: CancelFlag? = nil) -> [URL]? {
        guard let fd = ExternalTools.path("fd") else { return nil }
        // Bounded like rg/mdfind: a home folder or an SMB share with no index hit
        // would otherwise be walked in full on every debounced keystroke.
        let lines = ExternalTools.run(fd, fdNameArgs(root: root, needle: needle, cap: cap),
                                      maxLines: cap, timeout: fdNamesTimeout, cancel: cancel)
        return lines.map { URL(fileURLWithPath: $0) }
    }

    static let fdNamesTimeout: TimeInterval = 5.0

    /// Full fd argv for a filename search. The needle is user-typed text, so it
    /// goes after `--`: without that a query starting with "-" was parsed as an
    /// fd OPTION (`--exec=…` would have been honoured). Pure → tested.
    static func fdNameArgs(root: URL, needle: String, cap: Int) -> [String] {
        let matcher = fdMatcherArgs(needle)
        return ["--color=never", "--absolute-path", "--no-ignore",
                "--type", "f", "--type", "d",
                "--max-results", "\(cap)"]
            + matcher.dropLast() + ["--"] + matcher.suffix(1) + [root.path]
    }

    /// fd takes a SINGLE pattern. For an ASCII needle a literal (`--fixed-strings`)
    /// is fastest and exact. But a Korean needle from the IME is NFC while many
    /// macOS filenames are stored NFD — a byte-literal NFC match silently misses
    /// them. When the two normalizations differ, OR both forms as a regex
    /// alternation (rgContent already does the equivalent with `-e`). Pure → tested.
    static func fdMatcherArgs(_ needle: String) -> [String] {
        let variants = normalizationVariants(needle)
        if variants.count == 1 { return ["--fixed-strings", variants[0]] }
        return [variants.map(regexEscapeLiteral).joined(separator: "|")]
    }

    /// Escape the regex metacharacters in a literal so the alternation matches the
    /// needle verbatim (Korean has none, but a needle can contain ., (, +, …).
    static func regexEscapeLiteral(_ s: String) -> String {
        var out = ""
        for ch in s {
            if "\\.+*?()|[]{}^$".contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    // MARK: - mdfind fallback (Spotlight, scoped to the folder via -onlyin)

    /// NFC + NFD forms of `s`, de-duplicated by raw bytes. Korean from the IME vs.
    /// on-disk text can differ only by normalization; byte matchers (rg) need both.
    /// NOTE: compare UTF-8 bytes, not the strings — Swift `==` is canonical, so
    /// `nfc == nfd` is always true for canonically equivalent forms.
    static func normalizationVariants(_ s: String) -> [String] {
        let nfc = s.precomposedStringWithCanonicalMapping
        let nfd = s.decomposedStringWithCanonicalMapping
        return Array(nfc.utf8) == Array(nfd.utf8) ? [nfc] : [nfc, nfd]
    }

    /// Filenames via Spotlight, scoped to `root`. Used when fd is not installed —
    /// `-onlyin` keeps it fast and free of global noise (Nix Store, system files).
    ///
    /// mdfind is run directly, not as `sh -c "mdfind … | head -n N"`: the line cap
    /// is enforced by the reader (which then kills mdfind), so there is no shell
    /// to quote for and no pipeline whose members outlive a timeout.
    static func mdfindNames(root: URL, needle: String, cap: Int, cancel: CancelFlag? = nil) -> [URL]? {
        guard FileManager.default.isExecutableFile(atPath: mdfindPath) else { return nil }
        let lines = ExternalTools.run(mdfindPath, mdfindNameArgs(root: root, needle: needle),
                                      maxLines: cap, timeout: 3.0, cancel: cancel)
        return mdfindPaths(lines)
    }

    private static let mdfindPath = "/usr/bin/mdfind"

    /// mdfind argv for a filename search. mdfind has no `--`, and reads a
    /// dash-leading word as an option EVEN as the value of `-name` (it then
    /// prints its usage text to stdout). Such a needle is sent as a query
    /// predicate instead, which can't start with a dash. Pure → tested.
    static func mdfindNameArgs(root: URL, needle: String) -> [String] {
        guard needle.hasPrefix("-") else { return ["-onlyin", root.path, "-name", needle] }
        return ["-onlyin", root.path, "kMDItemFSName == '*\(mdQueryLiteral(needle))*'cd"]
    }

    /// `s` made safe inside a single-quoted query-language literal: the quote
    /// would end it, a backslash would escape what follows.
    private static func mdQueryLiteral(_ s: String) -> String {
        s.replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\\", with: "\\\\")
    }

    /// Only absolute paths are results; anything else on stdout (mdfind writes
    /// its usage/diagnostics there) must not become a bogus row.
    private static func mdfindPaths(_ lines: [String]) -> [URL] {
        lines.filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0) }
    }

    /// File contents via Spotlight, scoped to `root`. Fallback for ripgrep.
    static func mdfindContent(root: URL, needle: String, cap: Int, cancel: CancelFlag? = nil) -> [URL] {
        let clean = mdQueryLiteral(needle)
        guard !clean.isEmpty,
              FileManager.default.isExecutableFile(atPath: mdfindPath) else { return [] }
        let pred = "kMDItemTextContent == '*\(clean)*'cd"
        let lines = ExternalTools.run(mdfindPath, ["-onlyin", root.path, pred],
                                      maxLines: cap, timeout: 3.0, cancel: cancel)
        return mdfindPaths(lines)
    }

    // MARK: - FileManager fallback (filenames, last resort)

    static func fmNames(root: URL, needle: String,
                        maxDepth: Int, cap: Int, cancel: CancelFlag? = nil) -> [URL] {
        let fm = FileManager.default
        guard let en = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        var urls: [URL] = []
        for case let url as URL in en {
            if en.level > maxDepth { en.skipDescendants(); continue }
            // The flag, not Task.isCancelled: this runs on a GCD thread, where
            // there is no current Task and that check was always false.
            if cancel?.isSet == true || urls.count >= cap { break }
            if url.lastPathComponent.localizedCaseInsensitiveContains(needle) {
                urls.append(url)
            }
        }
        return urls
    }

    // MARK: - ripgrep (content)

    static func rgContent(root: URL, needle: String, cap: Int, cancel: CancelFlag? = nil) -> [URL]? {
        guard let rg = ExternalTools.path("rg") else { return nil }
        let lines = ExternalTools.run(rg, rgContentArgs(root: root, needle: needle),
                                      maxLines: cap, timeout: 3.0, cancel: cancel)
        return lines.map { URL(fileURLWithPath: $0) }
    }

    /// Full rg argv for a content search. Skip big files so content search never
    /// hangs. Search both Unicode normalizations (rg byte-matches; IME text may
    /// be NFC/NFD). Each needle is glued to its flag (`--regexp=<needle>`) so one
    /// starting with "-" can never be read as an rg option, and `--` ends the
    /// options before the path. Pure → tested.
    static func rgContentArgs(root: URL, needle: String) -> [String] {
        ["--color=never", "--files-with-matches", "--smart-case",
         "--max-count", "1", "--no-messages", "--max-filesize", "2M"]
            + normalizationVariants(needle).map { "--regexp=" + $0 }
            + ["--", root.path]
    }

    // MARK: - Document body search (hwpx / docx / pptx / xlsx / pdf)

    /// ripgrep treats these as binary (ZIP+XML — or PDF), so search their
    /// bodies via DocumentText (unzip for office files, PDFKit for PDFs) and
    /// match in Swift. Matching is done in Swift (not piped to `grep`) for two
    /// reasons: Swift string comparison is Unicode-canonical, so it's immune to
    /// NFC/NFD differences between IME input and document text; and it avoids
    /// depending on a `grep` that may be shadowed or misconfigured in the app's
    /// spawn environment. Bounded by file count + per-file page caps so it
    /// stays fast.
    static func docContent(root: URL, needle: String, cap: Int, cancel: CancelFlag? = nil) -> [URL] {
        guard let fd = ExternalTools.path("fd"),
              FileManager.default.isExecutableFile(atPath: "/usr/bin/unzip") else { return [] }
        var args = ["--color=never", "--absolute-path", "--type", "f"]
        for ext in ["hwpx", "docx", "pptx", "xlsx", "pdf"] { args += ["--extension", ext] }
        let scanLimit = 80
        args += ["--max-results", "\(scanLimit)", ".", root.path]
        let files = ExternalTools.run(fd, args, maxLines: scanLimit, timeout: 2.0, cancel: cancel)
        guard !files.isEmpty, cancel?.isSet != true else { return [] }

        let lock = NSLock()
        var matched: [URL] = []
        DispatchQueue.concurrentPerform(iterations: files.count) { i in
            // A superseded sweep stops at the next file instead of extracting
            // (unzip/PDFKit) the remaining ones on every core.
            if cancel?.isSet == true { return }
            lock.lock(); let enough = matched.count >= cap; lock.unlock()
            if enough { return }
            let url = URL(fileURLWithPath: files[i])
            // Extract only the text-bearing parts and match in Swift (Unicode-
            // canonical, immune to NFC/NFD differences). Bodies are cached by
            // mtime, so only the first query of a session pays for extraction.
            guard let body = DocumentTextCache.shared.text(for: url) else { return }
            if body.localizedCaseInsensitiveContains(needle) {
                lock.lock(); if matched.count < cap { matched.append(url) }; lock.unlock()
            }
        }
        return matched
    }

    // MARK: - Image text search (on-device OCR)

    /// Match images whose RECOGNIZED text contains `needle`. Mirrors docContent:
    /// fd to enumerate images, Vision OCR (cached by mtime) to read them, and a
    /// Unicode-canonical Swift match (NFC/NFD-immune, important for Korean OCR).
    /// OCR is heavy, so the scan count is capped tighter than the doc sweep and
    /// the first cold pass is what pays; later queries hit the cache.
    static func imageContent(root: URL, needle: String, cap: Int, cancel: CancelFlag? = nil) -> [URL] {
        guard AIFeatures.enabled else { return [] }   // image search is an AI feature
        // VISUAL matches ("강아지"/"음식") come from the persistent VisualIndex —
        // instant and full-coverage even on a 10k-photo library (on-the-fly
        // classification couldn't scale). The index builds in the background on
        // folder entry; results grow as it fills.
        var matched = VisualIndex.shared.search(query: needle, root: root, cap: cap)
        if matched.count >= cap { return matched }

        // TEXT-in-image (OCR) stays on-demand + bounded — OCR'ing 10k images
        // eagerly would take hours, so only the first `ocrLimit` get read here.
        let ocrLimit = 80
        let files = imageFiles(under: root, limit: ocrLimit, cancel: cancel)
        let seen = NSMutableSet(array: matched.map(\.path))
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: files.count) { i in
            if cancel?.isSet == true { return }    // superseded: skip the remaining OCR passes
            lock.lock(); let enough = matched.count >= cap; lock.unlock()
            if enough { return }
            let url = files[i]
            guard let text = OCRTextCache.shared.text(for: url),
                  text.localizedCaseInsensitiveContains(needle) else { return }
            lock.lock()
            if matched.count < cap, !seen.contains(url.path) {
                seen.add(url.path); matched.append(url)
            }
            lock.unlock()
        }
        return matched
    }

    /// Breadth-first getattrlistbulk walk collecting up to `limit` image files
    /// under `root`. Depth-bounded and count-bounded so a huge tree can't make
    /// the cold OCR sweep wander; BFS so near files (the likely targets) win.
    static func imageFiles(under root: URL, limit: Int, maxDepth: Int = 6,
                           cancel: CancelFlag? = nil) -> [URL] {
        var out: [URL] = []
        var queue: [(path: String, depth: Int)] = [(root.path, 0)]
        var head = 0
        while head < queue.count, out.count < limit, cancel?.isSet != true {
            let (dir, depth) = queue[head]; head += 1
            guard let entries = FastDirRead.list(path: dir) else { continue }
            for e in entries where !e.isHidden {
                let full = dir + "/" + e.name
                if e.isDir {
                    if depth < maxDepth { queue.append((full, depth + 1)) }
                } else if OCRService.imageExtensions.contains((e.name as NSString).pathExtension.lowercased()) {
                    out.append(URL(fileURLWithPath: full))
                    if out.count >= limit { break }
                }
            }
        }
        return out
    }
}
