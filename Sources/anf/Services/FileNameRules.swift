import Foundation

/// The one gate every rename passes through (inline rename, the modal prompt,
/// batch find/replace, the AI rename panel). A "name" is a single path
/// component: the rename code builds `parent/<name>`, so a name carrying a
/// separator or a dot-segment is really a PATH — "../x" or "sub/x" silently
/// MOVED the file to another folder, out from under the listing.
///
/// On ":" — deliberately allowed. It is an ordinary byte in a POSIX name, and
/// anf lists POSIX names (what `ls` and the built-in terminal show). Finder is
/// the odd one out: it displays that byte as "/" and stores a typed "/" as
/// ":". We do NOT copy that translation: a typed "/" would come back as "a:b"
/// in our own listing, which is not what the user typed — so "/" is refused
/// with a clear message instead of being rewritten.
enum FileNameRules {
    enum Problem: Error, Equatable {
        case empty
        case dotSegment          // "." or ".." — the directory itself / its parent
        case containsSlash
        case containsNUL

        var message: String {
            switch self {
            case .empty:
                return L("The name can’t be empty.", "이름은 비워 둘 수 없습니다.")
            case .dotSegment:
                return L("“.” and “..” can’t be used as a name.", "“.”과 “..”은 이름으로 쓸 수 없습니다.")
            case .containsSlash:
                return L("A name can’t contain “/”.", "이름에는 “/”를 쓸 수 없습니다.")
            case .containsNUL:
                return L("A name can’t contain a null character.", "이름에는 널 문자를 쓸 수 없습니다.")
            }
        }
    }

    /// The trimmed name if it is usable as ONE path component, else why not.
    /// Pure — no filesystem access; length and volume-specific limits are left
    /// to the filesystem, whose error is reported as-is.
    static func validated(_ raw: String) -> Result<String, Problem> {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return .failure(.empty) }
        if name == "." || name == ".." { return .failure(.dotSegment) }
        if name.contains("/") { return .failure(.containsSlash) }
        if name.unicodeScalars.contains(where: { $0.value == 0 }) { return .failure(.containsNUL) }
        return .success(name)
    }
}
