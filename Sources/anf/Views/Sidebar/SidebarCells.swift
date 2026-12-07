import AppKit

// MARK: - Cells

/// Section header with an optional "+" accessory (SSH).
final class SidebarHeaderCell: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("anf.sidebar.header")
    private let title = NSTextField(labelWithString: "")
    private let addButton = NSButton()
    private var onAdd: (() -> Void)?

    static func make(_ table: NSTableView) -> SidebarHeaderCell {
        (table.makeView(withIdentifier: id, owner: nil) as? SidebarHeaderCell) ?? SidebarHeaderCell()
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.id
        title.translatesAutoresizingMaskIntoConstraints = false
        title.font = .systemFont(ofSize: 11, weight: .semibold)
        title.textColor = .tertiaryLabelColor

        addButton.translatesAutoresizingMaskIntoConstraints = false
        addButton.bezelStyle = .inline
        addButton.isBordered = false
        addButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        addButton.contentTintColor = .secondaryLabelColor
        addButton.target = self
        addButton.action = #selector(addTapped)

        addSubview(title)
        addSubview(addButton)
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            addButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            addButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            addButton.widthAnchor.constraint(equalToConstant: 18),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(title: String, showsAdd: Bool, onAdd: @escaping () -> Void) {
        self.title.stringValue = title
        self.addButton.isHidden = !showsAdd
        self.onAdd = onAdd
    }

    @objc private func addTapped() { onAdd?() }
}

/// One sidebar row: icon + name (+ status dot), with the anf highlight pill.
final class SidebarRowCell: NSTableCellView {
    static let id = NSUserInterfaceItemIdentifier("anf.sidebar.row")
    private let pill = NSView()
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let dotView = NSView()
    private var normalTint: NSColor = .labelColor

    static func make(_ table: NSTableView) -> SidebarRowCell {
        (table.makeView(withIdentifier: id, owner: nil) as? SidebarRowCell) ?? SidebarRowCell()
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.id

        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 8
        pill.layer?.cornerCurve = .continuous

        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.symbolConfiguration = .init(pointSize: 12, weight: .regular)

        name.translatesAutoresizingMaskIntoConstraints = false
        name.font = .systemFont(ofSize: 13)
        name.lineBreakMode = .byTruncatingTail

        dotView.translatesAutoresizingMaskIntoConstraints = false
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 3.5

        addSubview(pill)
        addSubview(icon)
        addSubview(name)
        addSubview(dotView)
        NSLayoutConstraint.activate([
            pill.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            pill.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            pill.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            pill.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            name.trailingAnchor.constraint(lessThanOrEqualTo: dotView.leadingAnchor, constant: -6),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            dotView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            dotView.centerYAnchor.constraint(equalTo: centerYAnchor),
            dotView.widthAnchor.constraint(equalToConstant: 7),
            dotView.heightAnchor.constraint(equalToConstant: 7),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(text: String, symbol: String, tint: NSColor,
                   highlighted: Bool, dot: NSColor?) {
        name.stringValue = text
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        normalTint = tint
        setHighlighted(highlighted)
        dotView.isHidden = dot == nil
        dotView.layer?.backgroundColor = dot?.cgColor
    }

    /// Update selection colors without rebuilding the row during navigation.
    func setHighlighted(_ on: Bool) {
        name.textColor = on ? .controlAccentColor : .labelColor
        icon.contentTintColor = on ? .controlAccentColor : normalTint
        setAccessibilitySelected(on)
        pill.layer?.backgroundColor = on
            ? NSColor.labelColor.withAlphaComponent(0.12).cgColor
            : NSColor.clear.cgColor
    }
}
