import AppKit

/// Decides how the table reconciles a listing change. Pulled out of the
/// coordinator so the decision is unit-testable — the Myers diff
/// (`difference(from:)`) is O(N·D), and a sort flip produces the worst case
/// (same 26k IDs, edit distance ≈ 2N → seconds of main-thread beachball), so
/// it must NEVER be fed a reorder.
enum ListDiff {
    enum Strategy: Equatable { case visibleRefresh, reload, incremental }

    static func strategy(old: [FileItem.ID], new: [FileItem.ID]) -> Strategy {
        if new == old { return .visibleRefresh }
        guard !old.isEmpty else { return .reload }
        let oldSet = Set(old), newSet = Set(new)
        let common = newSet.intersection(oldSet).count
        // Mostly-different listing (navigation, filter) → nothing to animate.
        guard common * 2 > max(new.count, old.count) else { return .reload }
        // Same IDs in a different order (sort change) → the diff would be the
        // pathological case, and an animated 26k-row shuffle is useless anyway.
        if common == new.count, common == old.count { return .reload }
        // Bound the diff by ABSOLUTE size, not just the ratio above: in a 26k
        // folder a filter keeping 14k rows (or trashing 10k) is ">50% common"
        // with an edit distance ≈12k — Myers is O(N·D) on main, followed by 12k
        // animated removeRows: seconds of beachball. This count is the diff's
        // edit distance when the survivors kept their order (checked next), so
        // it is known before Myers runs.
        let changes = (old.count - common) + (new.count - common)
        guard changes <= maxAnimatedChanges else { return .reload }
        // A few rows added/removed AND the rest reordered (a sort flip landing
        // with an FSEvents insert) would still feed Myers a ≈2N edit distance.
        // Only animate when the surviving rows are in the same relative order.
        guard old.filter(newSet.contains) == new.filter(oldSet.contains) else { return .reload }
        // Small membership change (file created/renamed/deleted) → animate.
        return .incremental
    }

    /// Most rows the table will insert/remove with animation in one update.
    /// Past this nobody can follow the animation anyway; a plain reloadData
    /// (selection re-applied by the caller, scroll position kept) is instant.
    static let maxAnimatedChanges = 300
}

/// Rounded, inset selection highlight drawn by hand: the system `.inset` style
/// renders it correctly in a lone pane but falls back to square full-bleed rows
/// when the pane is narrow (horizontal scrolling) — custom drawing is identical
/// everywhere.
final class RoundedRowView: NSTableRowView {
    /// Finder-style zebra striping: every other row gets a faint wash so the eye
    /// can follow a row across the date/size columns. Translucent (textColor at
    /// 4%) so the under-window blur keeps showing through in both appearances.
    var stripe = false {
        didSet { if stripe != oldValue { needsDisplay = true } }
    }

    /// False when this row's pane isn't the focused one in a split layout, so its
    /// selection draws muted instead of accent-blue (issue #59: both panes looked
    /// equally selected). Single-pane and the active pane stay emphasized.
    var paneActive = true {
        didSet { if paneActive != oldValue && isSelected { needsDisplay = true } }
    }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        guard stripe else { return }
        NSColor.textColor.withAlphaComponent(0.04).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 1), xRadius: 7, yRadius: 7).fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let rect = bounds.insetBy(dx: 6, dy: 1)
        // Finder-style: accent blue whenever the window is key (so clicking a
        // disclosure triangle or the sidebar doesn't drop it to gray); muted when
        // the whole window is inactive, OR when this is the unfocused pane of a
        // split (issue #59 — only the focused pane shows the emphasized selection).
        let key = (window?.isKeyWindow ?? false) && paneActive
        let color = key
            ? NSColor.selectedContentBackgroundColor
            : NSColor.unemphasizedSelectedContentBackgroundColor
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
    }
}
