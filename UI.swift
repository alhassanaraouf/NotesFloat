import Cocoa
import Carbon
import ServiceManagement

// Global shortcuts: show/hide (id 1, defaults "hk…") and quick capture (id 2, defaults "cap…").
enum HotKey {
    enum Kind: UInt32 {
        case toggle = 1, capture = 2
        var prefix: String { self == .toggle ? "hk" : "cap" }
    }
    static var refs: [UInt32: EventHotKeyRef] = [:]

    @discardableResult
    static func register(_ kind: Kind = .toggle) -> Bool {
        if let r = refs[kind.rawValue] { UnregisterEventHotKey(r); refs[kind.rawValue] = nil }
        let d = UserDefaults.standard
        var ref: EventHotKeyRef?
        let ok = RegisterEventHotKey(UInt32(d.integer(forKey: kind.prefix + "Code")), UInt32(d.integer(forKey: kind.prefix + "Mods")),
                                     EventHotKeyID(signature: 0x4E464C54, id: kind.rawValue), GetApplicationEventTarget(), 0, &ref) == noErr
        refs[kind.rawValue] = ref
        return ok
    }
}

struct Item {
    var title = ""
    var subtitle = ""
    var icon = ""
    var shortcut = ""
    var destructive = false
    var enabled = true
    var divider = false
    var header = false
    var body = ""  // searched, not shown; a matching excerpt replaces the subtitle
    var folded = ""  // `body` through Notes.fold, so searching it is a plain byte search
    var id = ""  // the note a row stands for (notes list), for actions on it
    var run: () -> Void = {}
}

final class ClosureButton: NSButton {
    var run: () -> Void = {}
    @objc func fire() { run() }
}

// Quiet icon button: no chrome until hovered, like Raycast's toolbar.
func button(_ symbol: String, _ tip: String, _ run: @escaping () -> Void) -> NSButton {
    let b = ClosureButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage(), target: nil, action: nil)
    b.target = b
    b.action = #selector(ClosureButton.fire)
    b.run = run
    b.toolTip = tip
    b.setAccessibilityLabel(tip.components(separatedBy: "  ").first)  // VoiceOver: "Bold", not "Bold ⌘B"
    b.bezelStyle = .accessoryBarAction
    b.showsBorderOnlyWhileMouseInside = true
    b.contentTintColor = .secondaryLabelColor
    b.symbolConfiguration = .init(pointSize: 13, weight: .medium)
    b.refusesFirstResponder = true  // clicking/Tab never parks a focus ring on toolbar icons; the editor keeps focus
    b.widthAnchor.constraint(equalToConstant: 28).isActive = true
    b.heightAnchor.constraint(equalToConstant: 26).isActive = true
    return b
}

final class ClickCatcher: NSView {
    var onClick: () -> Void = {}
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with e: NSEvent) { onClick() }
}

final class HoverView: NSView {
    var onHover: (Bool) -> Void = { _ in }
    var fill: NSColor? { didSet { needsDisplay = true } }  // theme background; nil lets the glass show
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = fill?.cgColor }  // resolves light/dark per appearance
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseEntered(with e: NSEvent) { onHover(true) }
    override func mouseExited(with e: NSEvent) { onHover(false) }
}

func keycaps(_ s: String) -> NSView {
    let stack = NSStackView()
    stack.spacing = 3
    stack.setHuggingPriority(.required, for: .horizontal)
    for ch in s {
        let l = NSTextField(labelWithString: String(ch))
        l.font = .systemFont(ofSize: 11, weight: .medium)
        l.textColor = .secondaryLabelColor
        l.translatesAutoresizingMaskIntoConstraints = false
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 5
        box.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
        box.addSubview(l)
        let snug = box.widthAnchor.constraint(equalToConstant: 20)  // keys stay square instead of stretching
        snug.priority = .defaultHigh
        NSLayoutConstraint.activate([
            box.heightAnchor.constraint(equalToConstant: 20),
            box.widthAnchor.constraint(greaterThanOrEqualTo: l.widthAnchor, constant: 10),
            snug,
            l.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            l.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
        stack.addArrangedSubview(box)
    }
    return stack
}

func label(_ s: String, _ size: CGFloat, _ weight: NSFont.Weight = .regular, _ color: NSColor = .labelColor) -> NSTextField {
    let l = NSTextField(labelWithString: s)
    l.font = .systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.lineBreakMode = .byTruncatingTail
    return l
}

// Raycast-style HUD: compact dark card with a colored icon badge; confirms an action, then fades. Click-through.
final class Toast: NSView {
    let icon = NSImageView()
    let badge = NSView()
    let text = label("", 12.5, .medium)
    let action = NSButton(title: "", target: nil, action: nil)
    var onAction: (() -> Void)?
    var pending: DispatchWorkItem?
    var lift: NSLayoutConstraint?  // bottom offset; animated for a small slide-up

    init() {
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)  // HUDs stay dark in light mode too
        wantsLayer = true
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.28
        layer?.shadowRadius = 10
        layer?.shadowOffset = CGSize(width: 0, height: -3)

        let card = NSVisualEffectView()
        card.material = .hudWindow
        card.state = .active
        card.blendingMode = .withinWindow
        card.wantsLayer = true
        card.layer?.cornerRadius = 10
        card.layer?.cornerCurve = .continuous
        card.layer?.masksToBounds = true
        card.layer?.borderWidth = 0.5
        card.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor

        badge.wantsLayer = true
        badge.layer?.cornerRadius = 9
        icon.symbolConfiguration = .init(pointSize: 9.5, weight: .bold)
        icon.contentTintColor = .white
        icon.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(icon)
        text.textColor = NSColor.white.withAlphaComponent(0.92)
        action.isBordered = false
        action.target = self
        action.action = #selector(tapped)
        action.isHidden = true
        let row = NSStackView(views: [badge, text, action])
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 8, left: 9, bottom: 8, right: 13)
        for v in [row, card] { v.translatesAutoresizingMaskIntoConstraints = false }
        card.addSubview(row)
        addSubview(card)
        NSLayoutConstraint.activate([
            badge.widthAnchor.constraint(equalToConstant: 18), badge.heightAnchor.constraint(equalToConstant: 18),
            icon.centerXAnchor.constraint(equalTo: badge.centerXAnchor), icon.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            row.topAnchor.constraint(equalTo: card.topAnchor), row.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: card.leadingAnchor), row.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            card.topAnchor.constraint(equalTo: topAnchor), card.bottomAnchor.constraint(equalTo: bottomAnchor),
            card.leadingAnchor.constraint(equalTo: leadingAnchor), card.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        alphaValue = 0
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ p: NSPoint) -> NSView? { onAction == nil ? nil : super.hitTest(p) }  // click-through unless it has a button
    @objc func tapped() { let a = onAction; onAction = nil; pending?.perform(); a?() }

    // `action` adds a button (e.g. Undo) and keeps the toast up longer so it can be reached.
    func show(_ message: String, _ symbol: String, _ tint: NSColor = .controlAccentColor, action: (String, () -> Void)? = nil) {
        text.stringValue = message
        onAction = action?.1
        action.map { self.action.attributedTitle = NSAttributedString(string: $0.0, attributes: [.foregroundColor: NSColor.systemYellow, .font: NSFont.systemFont(ofSize: 12.5, weight: .bold)]) }
        self.action.isHidden = action == nil
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        badge.layer?.backgroundColor = tint.cgColor
        if alphaValue == 0 { lift?.constant = -10 }
        NSAnimationContext.runAnimationGroup {
            $0.duration = 0.22
            $0.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 1
            lift?.animator().constant = -18
        }
        pending?.cancel()
        let fade = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup {
                $0.duration = 0.3
                self?.animator().alphaValue = 0
                self?.lift?.animator().constant = -14
            }
        }
        pending = fade
        DispatchQueue.main.asyncAfter(deadline: .now() + (action == nil ? 1.8 : 5), execute: fade)
    }
}

// A toast on its own little floating panel, for quick capture while the notes window is hidden.
final class HUD {
    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
    let toast = Toast()

    init() {
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let root = NSView()
        toast.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(toast)
        toast.lift = toast.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18)
        NSLayoutConstraint.activate([toast.centerXAnchor.constraint(equalTo: root.centerXAnchor), toast.lift!])
        panel.contentView = root
    }

    func show(_ message: String, _ symbol: String, _ tint: NSColor = .controlAccentColor) {
        toast.show(message, symbol, tint)
        panel.contentView!.layoutSubtreeIfNeeded()
        let size = NSSize(width: toast.fittingSize.width + 60, height: toast.fittingSize.height + 40)
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main!
        panel.setFrame(NSRect(x: screen.visibleFrame.midX - size.width / 2, y: screen.visibleFrame.maxY - size.height - 40,
                              width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in if self?.toast.alphaValue == 0 { self?.panel.orderOut(nil) } }
    }
}

// Rounded highlight that follows the mouse, Raycast-style.
final class RowView: NSTableRowView {
    var onHover: () -> Void = {}
    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseEntered(with e: NSEvent) { onHover() }
    override func drawSelection(in r: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.1).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 1), xRadius: 8, yRadius: 8).fill()
    }
}

// Searchable command list (⌘K, notes, sub-menus). Lives in its own child window so it never resizes the note.
final class MenuAction: NSMenuItem {
    var run: () -> Void = {}
    convenience init(_ title: String, _ symbol: String, destructive: Bool = false, enabled: Bool = true, _ run: @escaping () -> Void) {
        self.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        isEnabled = enabled
        if destructive { attributedTitle = NSAttributedString(string: title, attributes: [.foregroundColor: NSColor.systemRed]) }
        self.run = run
    }
    @objc func fire() { run() }
}

final class Switcher: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSMenuDelegate {
    let field = NSTextField()
    let table = NSTableView()
    let empty = label("No results", 13, .regular, .secondaryLabelColor)
    let context = label("", 11, .medium, .tertiaryLabelColor)
    var all: [Item] = [], shown: [Item] = []
    var rowHeight: CGFloat = 34
    var onEmpty: ((String) -> Void)?
    var onClose: () -> Void = {}
    var onResize: (CGFloat) -> Void = { _ in }
    var onSelect: (Item) -> Void = { _ in }
    var rowMenu: ((Item) -> [NSMenuItem])?  // right-click actions for a row (notes list)
    let hints = label("", 11, .medium, .tertiaryLabelColor)
    static let defaultHints = "↑↓ Navigate    ↵ Open    esc Close"
    var selected: Item? { ok(table.selectedRow) ? shown[table.selectedRow] : nil }

    init() {
        super.init(frame: .zero)
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.font = .systemFont(ofSize: 15)
        field.delegate = self
        let glass = NSImageView(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)!)
        glass.contentTintColor = .tertiaryLabelColor
        glass.symbolConfiguration = .init(pointSize: 14, weight: .medium)
        let top = NSStackView(views: [glass, field])
        top.spacing = 10
        let lines = [NSBox(), NSBox()]
        lines.forEach { $0.boxType = .separator }
        table.addTableColumn(NSTableColumn(identifier: .init("n")))
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.intercellSpacing = .zero
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        let sv = NSScrollView()
        sv.documentView = table
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        sv.drawsBackground = false
        sv.contentInsets = NSEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
        table.menu = NSMenu()
        table.menu!.delegate = self
        let bottom = NSStackView(views: [context, NSView(), hints])
        context.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v in [top, lines[0], sv, empty, lines[1], bottom] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: topAnchor),
            top.heightAnchor.constraint(equalToConstant: 50),
            top.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            top.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            lines[0].topAnchor.constraint(equalTo: top.bottomAnchor),
            lines[0].leadingAnchor.constraint(equalTo: leadingAnchor),
            lines[0].trailingAnchor.constraint(equalTo: trailingAnchor),
            sv.topAnchor.constraint(equalTo: lines[0].bottomAnchor),
            sv.leadingAnchor.constraint(equalTo: leadingAnchor),
            sv.trailingAnchor.constraint(equalTo: trailingAnchor),
            sv.bottomAnchor.constraint(equalTo: lines[1].topAnchor),
            empty.centerXAnchor.constraint(equalTo: sv.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: sv.centerYAnchor),
            empty.widthAnchor.constraint(lessThanOrEqualTo: sv.widthAnchor, constant: -40),
            lines[1].leadingAnchor.constraint(equalTo: leadingAnchor),
            lines[1].trailingAnchor.constraint(equalTo: trailingAnchor),
            lines[1].bottomAnchor.constraint(equalTo: bottom.topAnchor),
            bottom.heightAnchor.constraint(equalToConstant: 32),
            bottom.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            bottom.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            bottom.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func open(_ items: [Item], placeholder: String, context: String, rowHeight: CGFloat = 34, hints: String = Switcher.defaultHints,
              onEmpty: ((String) -> Void)? = nil) {
        self.hints.stringValue = hints
        all = items
        self.rowHeight = rowHeight
        self.onEmpty = onEmpty
        self.context.stringValue = context
        field.placeholderString = placeholder
        field.stringValue = ""
        filter()
    }

    func update(_ items: [Item], select id: String?) {  // refresh in place, keeping the query and selection
        all = items
        filter(select: id)
    }

    func select(id: String) {
        if let r = shown.firstIndex(where: { $0.id == id && !id.isEmpty }), ok(r) { select(r) }
    }

    // The row after `id` (or before it, at the end): where the selection goes once `id` is gone.
    func neighbor(of id: String) -> String? {
        guard let i = shown.firstIndex(where: { $0.id == id }) else { return nil }
        return (shown[(i + 1)...].first { !$0.id.isEmpty } ?? shown[..<i].last { !$0.id.isEmpty })?.id
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard ok(table.clickedRow), let rowMenu else { return }
        select(table.clickedRow)
        rowMenu(shown[table.clickedRow]).forEach(menu.addItem)
    }

    func ok(_ r: Int) -> Bool { shown.indices.contains(r) && !shown[r].divider && !shown[r].header && shown[r].enabled }

    // Rows that appear or scroll under a resting mouse also report "entered"; only a mouse that moved since may select.
    var restingMouse = NSPoint.zero
    func hover(_ r: Int) {
        guard NSEvent.mouseLocation != restingMouse, ok(r), table.selectedRow != r else { return }
        table.selectRowIndexes([r], byExtendingSelection: false)
    }

    func select(_ r: Int) {
        restingMouse = NSEvent.mouseLocation
        table.selectRowIndexes([r], byExtendingSelection: false)
        table.scrollRowToVisible(r)
    }

    func filter(select id: String? = nil) {
        let q = field.stringValue
        if q.isEmpty {
            shown = all
        } else {  // title prefix, then title, then content matches
            let words = q.split(separator: " ").map(String.init), folded = words.map(Notes.fold)
            let hits: [Item] = all.compactMap { n in
                let head = n.title + " " + n.subtitle
                guard !n.divider, !n.header,
                      zip(words, folded).allSatisfy({ head.localizedStandardContains($0) || n.folded.range(of: $1, options: .literal) != nil }) else { return nil }
                var m = n
                if !words.allSatisfy({ head.localizedStandardContains($0) }),
                   let w = words.first(where: { !head.localizedStandardContains($0) }), let s = excerpt(n.body, w) { m.subtitle = s }
                return m
            }
            let ql = q.lowercased()
            shown = hits.filter { $0.title.lowercased().hasPrefix(ql) }
                + hits.filter { !$0.title.lowercased().hasPrefix(ql) && $0.title.localizedStandardContains(q) }
                + hits.filter { !$0.title.localizedStandardContains(q) }
        }
        table.reloadData()
        let keep = id.flatMap { id in shown.firstIndex { !id.isEmpty && $0.id == id } }
        if let r = keep ?? shown.indices.first(where: ok) { select(r) }
        empty.isHidden = !shown.isEmpty
        empty.stringValue = onEmpty == nil ? "No results" : q.isEmpty ? "No notes yet — ↵ creates one" : "No results — ↵ creates “\(q)”"
        let rows = shown.reduce(CGFloat(0)) { $0 + height($1) }
        onResize(51 + 12 + (shown.isEmpty ? 80 : rows) + 33)
    }

    func excerpt(_ body: String, _ word: String) -> String? {
        guard let r = body.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) else { return nil }
        let start = body.index(r.lowerBound, offsetBy: -24, limitedBy: body.startIndex) ?? body.startIndex
        let end = body.index(r.upperBound, offsetBy: 60, limitedBy: body.endIndex) ?? body.endIndex
        let mid = body[start..<end].replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return (start > body.startIndex ? "…" : "") + mid + (end < body.endIndex ? "…" : "")
    }

    func height(_ i: Item) -> CGFloat { i.divider ? 9 : i.header ? 28 : rowHeight }

    func controlTextDidChange(_ n: Notification) { filter() }

    func control(_ c: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(moveUp(_:)), #selector(moveDown(_:)):
            var r = table.selectedRow
            repeat { r += sel == #selector(moveUp(_:)) ? -1 : 1 } while shown.indices.contains(r) && !ok(r)
            if ok(r) { select(r) }
            return true
        case #selector(insertNewline(_:)):
            choose(table.selectedRow)
            return true
        default:
            return false
        }
    }

    @objc func clicked() { choose(table.clickedRow) }

    func choose(_ r: Int) {
        if ok(r) {
            let item = shown[r]
            onClose()
            item.run()
        } else if !shown.contains(where: { !$0.divider && !$0.header }), let onEmpty {
            onEmpty(field.stringValue)
        }
    }

    func tableViewSelectionDidChange(_ n: Notification) { if let s = selected { onSelect(s) } }

    func numberOfRows(in t: NSTableView) -> Int { shown.count }
    func tableView(_ t: NSTableView, heightOfRow r: Int) -> CGFloat { height(shown[r]) }
    func tableView(_ t: NSTableView, shouldSelectRow r: Int) -> Bool { ok(r) }

    func tableView(_ t: NSTableView, rowViewForRow r: Int) -> NSTableRowView? {
        let v = RowView()
        v.onHover = { [unowned self] in hover(r) }
        return v
    }

    func tableView(_ t: NSTableView, viewFor c: NSTableColumn?, row: Int) -> NSView? {
        let n = shown[row]
        let cell = NSView()
        let content: NSView
        if n.divider {
            let box = NSBox()
            box.boxType = .separator
            content = box
        } else if n.header {
            content = label(n.title, 11, .semibold, .tertiaryLabelColor)
        } else {
            let tint: NSColor = n.destructive ? .systemRed : .labelColor
            let title = label(n.title.isEmpty ? "Untitled" : n.title, 13, .regular, tint)
            title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let sub = label(n.subtitle, 11, .regular, .secondaryLabelColor)
            sub.isHidden = n.subtitle.isEmpty
            let text = NSStackView(views: [title, sub])
            text.orientation = .vertical
            text.alignment = .leading
            text.spacing = 2
            text.setHuggingPriority(.defaultLow, for: .horizontal)
            let icon = NSImageView(image: NSImage(systemSymbolName: n.icon, accessibilityDescription: nil) ?? NSImage())
            icon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
            icon.contentTintColor = n.destructive ? .systemRed : .secondaryLabelColor
            icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
            let row = NSStackView(views: [icon, text, keycaps(n.shortcut)])
            row.spacing = 10
            row.alphaValue = n.enabled ? 1 : 0.35
            content = row
        }
        content.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(content)
        NSLayoutConstraint.activate([
            n.header ? content.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -5)
                     : content.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            content.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: n.divider ? 0 : 16),
            content.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: n.divider ? 0 : -16),
        ])
        return cell
    }
}

// Shown instead of the editor for a locked (password-protected) note: only Apple Notes can open those.
func lockedPlaceholder(open: @escaping () -> Void) -> NSStackView {
    let icon = NSImageView(image: NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "Locked")!)
    icon.symbolConfiguration = .init(pointSize: 36, weight: .regular)  // medium: clear, not dominant
    icon.contentTintColor = .tertiaryLabelColor
    let title = label("This note is locked", 17, .semibold)
    let info = label("Locked notes open only in Apple Notes.", 13, .regular, .secondaryLabelColor)
    let b = ClosureButton(title: "Open in Apple Notes  ⌘O", target: nil, action: nil)
    b.target = b
    b.action = #selector(ClosureButton.fire)
    b.run = open
    b.bezelStyle = .push
    b.controlSize = .large
    let stack = NSStackView(views: [icon, title, info, b])
    stack.orientation = .vertical
    stack.spacing = 10
    stack.setCustomSpacing(16, after: icon)
    stack.setCustomSpacing(20, after: info)
    return stack
}

// Short, interruptible motion with a quick start and a soft landing. Scale/slide/cross-fade effects are Core
// Animation animations on the presentation only (the model never changes), so an interrupted one can't leave a view
// scaled or transparent. With Reduce Motion on, everything is instant.
enum Motion {
    static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static let ease = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)  // pops/fades: quick start, soft landing
    static let slide = CAMediaTimingFunction(name: .easeInEaseOut)  // things that move or resize: gentle both ends

    // Animates `changes` (animator()/implicit) over `duration`; instant with Reduce Motion.
    static func animate(_ duration: TimeInterval, curve: CAMediaTimingFunction = ease, _ changes: () -> Void, done: (() -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = reduced ? 0 : duration
            c.timingFunction = curve
            c.allowsImplicitAnimation = true
            changes()
        }, completionHandler: done)
    }

    // Scale around the view's centre (AppKit layers anchor at a corner), optionally nudged vertically.
    static func transform(_ layer: CALayer, scale: CGFloat, dy: CGFloat) -> CATransform3D {
        let b = layer.bounds, ax = (0.5 - layer.anchorPoint.x) * b.width, ay = (0.5 - layer.anchorPoint.y) * b.height
        var t = CATransform3DMakeTranslation(ax, ay + dy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        return CATransform3DTranslate(t, -ax, -ay, 0)
    }

    // Grows in from `scale` (and `dy`) to its real size. `out` shrinks towards it instead and holds there until
    // `settle` removes it, so a view that's being hidden doesn't flash back to full size first.
    static func pop(_ v: NSView, scale: CGFloat, dy: CGFloat = 0, duration: TimeInterval, out: Bool = false) {
        guard !reduced, let layer = v.layer else { return }
        let a = CABasicAnimation(keyPath: "transform")
        let t = NSValue(caTransform3D: transform(layer, scale: scale, dy: dy)), id = NSValue(caTransform3D: CATransform3DIdentity)
        a.fromValue = out ? id : t
        a.toValue = out ? t : id
        a.duration = duration
        a.timingFunction = ease
        if out { a.fillMode = .forwards; a.isRemovedOnCompletion = false }
        layer.add(a, forKey: "pop")
    }

    static func settle(_ v: NSView) { v.layer?.removeAnimation(forKey: "pop") }

    // Old content fades into new (note switches, theme changes).
    static func crossfade(_ v: NSView, _ duration: TimeInterval = 0.16) {
        guard !reduced, let layer = v.layer else { return }
        let t = CATransition()
        t.type = .fade
        t.duration = duration
        t.timingFunction = ease
        layer.add(t, forKey: "crossfade")
    }
}
