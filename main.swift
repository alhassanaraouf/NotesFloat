// Raycast-Notes-style floating editor backed by Apple Notes.
// macOS has no API to make Notes' own window float, so we float our own panel and sync via AppleScript.
import Cocoa
import Carbon

class Panel: NSPanel { override var canBecomeKey: Bool { true } }

struct Cmd {
    let title: String
    let icon: String
    let key: String  // "⌃⌥⇧⌘" prefix + key, as built in the key monitor
    var destructive = false
    var enabled = true
    let run: () -> Void
    var label: String { key.replacingOccurrences(of: "=", with: "+").uppercased() }
}

final class App: NSObject, NSApplicationDelegate, NSTextViewDelegate {
    let panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 540),
                      styleMask: [.borderless, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
    let text = NSTextView(usingTextLayoutManager: false)  // TextKit 1: list markers live in the text, like HTML import makes them
    let scroll = NSScrollView()
    let switcher = Switcher()
    // Lists/menus are an overlay inside the note window: a separate window would take key focus and flip the
    // note's glass to its grey inactive look on every open/close.
    let scrim = ClickCatcher()
    let popupView = NSView()
    var root: HoverView!
    var popupHeight: CGFloat = 0
    let settings = Settings()
    let onboarding = Onboarding()
    let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let titleLabel = NSTextField(labelWithString: "")
    let statusLabel = NSTextField(labelWithString: "")
    let toast = Toast()
    var hiding = false
    var noteCache: [NoteRef] = []
    var browseToken: UUID?
    var dirty = false  // typed since the last save was queued
    var saving: [String] = []  // notes whose saves are queued but not finished
    let saver = Saver()
    let hud = HUD()
    var checklist: Bool?  // nil = couldn't read Notes' database
    lazy var shareButton = button("eye", "") { self.toggleSharing() }
    let toolbar = NSStackView()
    let formatBar = NSStackView()
    lazy var formatBarHeight = formatBar.heightAnchor.constraint(equalToConstant: 0)  // active only while sliding
    let body = NSFont.systemFont(ofSize: 14)
    let d = UserDefaults.standard
    lazy var editor: Editor = {
        let e = Editor(text)
        e.textColor = { Theme.current.text }
        return e
    }()

    var cur: (id: String, date: Date)?
    var name = ""
    var hard = false  // attachments/tables/images/locked: never write
    var locked = false  // password-protected: shows the locked placeholder instead of the editor
    var readOnlyWhy = ""  // why a hard read-only note can't be edited here ("Has images", …)
    var hasImages = false  // re-fit images when the width changes
    var imagesFitWidth: CGFloat = 0  // visible width the images were last fitted to
    lazy var lockedView = lockedPlaceholder { [unowned self] in reveal() }
    var browseMake: (([NoteRef]) -> [Item])?  // builds the notes list; kept to refresh it after list actions
    var recentlyDeleted = Set<String>()
    // Recently opened/saved/prefetched notes, ready to show without the ~10–15 ms AppleScript load and ~3–5 ms HTML
    // conversion. Freshness is checked before use (database date) and after (Apple Notes itself, in the background).
    var ready: [String: (body: NoteBody, text: NSAttributedString)] = [:]
    var readyOrder: [String] = []
    var prefetchWork: DispatchWorkItem?  // Notes' database can list a just-deleted note until Notes writes it
    var soft = false  // may hold checklists/tags/colors AppleScript can't round-trip: write only after ⌘E
    var lastHTML = ""
    var timer: Timer?
    var back: [String] = [], fwd: [String] = []

    var readOnly: Bool { cur == nil || hard || soft }
    var popupOpen = false  // set immediately on open/close; the view may still be fading out
    var editable: Bool { !popupOpen && !readOnly }
    var pins: [String] { d.stringArray(forKey: "pinned") ?? [] }

    // MARK: commands (drive both the ⌘K panel and keyboard shortcuts)

    var sections: [(String, [Cmd])] {
        let pinned = cur.map { pins.contains($0.id) } ?? false
        let hidden = d.bool(forKey: "hideShare")
        return [
            ("Note", [Cmd(title: "New Note", icon: "plus", key: "⌘n") { self.newNote() },
             Cmd(title: "Duplicate Note", icon: "plus.square.on.square", key: "⌘d", enabled: cur != nil && !hard) { self.cur.map { self.duplicate($0.id) } },
             Cmd(title: pinned ? "Unpin Note" : "Pin Note", icon: pinned ? "pin.slash" : "pin", key: "⇧⌘p", enabled: cur != nil) { self.cur.map { self.togglePin($0.id) } },
             Cmd(title: "Browse Notes", icon: "rectangle.stack", key: "⌘p") { self.browse() },
             Cmd(title: "Capture Into This Note", icon: "tray.and.arrow.down", key: "", enabled: cur != nil) { self.setCaptureNote() },
             Cmd(title: "Reload from Apple Notes", icon: "arrow.clockwise", key: "⌘r", enabled: cur != nil) { self.reload() },
             Cmd(title: "Go Back", icon: "arrow.backward.circle", key: "⌘[", enabled: !back.isEmpty) { self.go(-1) },
             Cmd(title: "Go Forward", icon: "arrow.forward.circle", key: "⌘]", enabled: !fwd.isEmpty) { self.go(1) }]),
            ("Share", [Cmd(title: "Copy Note As…", icon: "doc.on.clipboard", key: "⇧⌘c", enabled: cur != nil) { self.copyAs() },
             Cmd(title: "Copy Deeplink", icon: "link", key: "⇧⌘d", enabled: cur != nil) { self.cur.map { self.copyLink($0.id) } },
             Cmd(title: "Export…", icon: "square.and.arrow.up", key: "⇧⌘e", enabled: cur != nil) { self.export() },
             Cmd(title: "Open in Apple Notes", icon: "arrow.up.forward.app", key: "⌘o", enabled: cur != nil) { self.reveal() }]),
            ("Edit", [Cmd(title: "Find in Note", icon: "text.magnifyingglass", key: "⌘f") { self.find() },
             Cmd(title: "Format…", icon: "textformat", key: "⇧⌘,", enabled: !readOnly) { self.formatMenu() },
             Cmd(title: "Move List Item Up", icon: "arrow.up", key: "⌃⌘↑", enabled: !readOnly) { self.moveLine(up: true) },
             Cmd(title: "Move List Item Down", icon: "arrow.down", key: "⌃⌘↓", enabled: !readOnly) { self.moveLine(up: false) },
             Cmd(title: "Move to Folder…", icon: "folder", key: "", enabled: cur != nil) { self.cur.map { self.moveMenu($0.id) } }]
                + (soft && !hard ? [Cmd(title: checklist == true ? "Edit Anyway (checklists become bullets)" : "Edit Anyway",
                                        icon: "lock.open", key: "⌘e") { self.unlock() }] : [])),
            ("View", [Cmd(title: hidden ? "Show While Screen Sharing" : "Hide While Screen Sharing", icon: "video.slash", key: "⌥⌘h") { self.toggleSharing() },
             Cmd(title: "Toggle Format Bar", icon: "textformat.size", key: "⌥⌘,") { self.toggleFormatBar() },
             Cmd(title: "Change Theme…", icon: "paintpalette", key: "") { self.themeMenu() },
             Cmd(title: "Actual Size", icon: "1.magnifyingglass", key: "⌘0", enabled: scroll.magnification != 1) { self.zoom(0) },
             Cmd(title: "Zoom In", icon: "plus.magnifyingglass", key: "⌘=") { self.zoom(1) },
             Cmd(title: "Zoom Out", icon: "minus.magnifyingglass", key: "⌘-") { self.zoom(-1) }]),
            ("App", [Cmd(title: "Settings", icon: "gearshape", key: "⌘,") { self.settings.show() },
                     Cmd(title: "Check for Updates…", icon: "arrow.down.circle", key: "") { Updates.shared.checkNow() },
                     Cmd(title: "Welcome Guide", icon: "hand.wave", key: "") { self.onboarding.show() },
                     Cmd(title: "Quit NotesFloat", icon: "power", key: "⌘q") { NSApp.terminate(nil) }]),
            ("Trash", [Cmd(title: "Show Recently Deleted Notes", icon: "trash", key: "") { self.deletedMenu() },
                       Cmd(title: "Delete Note", icon: "trash", key: "⌃x", destructive: true, enabled: cur != nil) { self.cur.map { self.deleteNote($0.id) } }]),
        ]
    }

    // Actions on any note by id: the selected row in the notes list (shortcuts, ⌘K, right-click).
    func noteCmds(_ id: String) -> [Cmd] {
        let ref = noteCache.first { $0.id == id }, isLocked = ref?.locked ?? (id == cur?.id && locked)
        let pinned = pins.contains(id) || ref?.pinned == true
        return [
            Cmd(title: pinned ? "Unpin" : "Pin", icon: pinned ? "pin.slash" : "pin", key: "⇧⌘p") { self.togglePin(id) },
            Cmd(title: "Duplicate", icon: "plus.square.on.square", key: "⌘d", enabled: !isLocked) { self.duplicate(id) },
            Cmd(title: "Copy Deeplink", icon: "link", key: "⇧⌘d") { self.copyLink(id) },
            Cmd(title: "Move to Folder…", icon: "folder", key: "") { self.moveMenu(id, backToList: true) },
            Cmd(title: "Open in Apple Notes", icon: "arrow.up.forward.app", key: "⌘o") { self.reveal(id) },
            Cmd(title: "Delete", icon: "trash", key: "⌃x", destructive: true) { self.deleteNote(id) },
        ]
    }

    // ⌘K on a row: the note's actions; actions that keep you browsing return to the list.
    func noteActionsMenu(_ item: Item) {
        let stay: Set<String> = ["Pin", "Unpin", "Duplicate", "Copy Deeplink", "Delete"]
        present([Item(title: "Open", icon: "arrow.up.right.square", shortcut: "↵") { _ = self.open(item.id) }]
                + noteCmds(item.id).map { c in
                    Item(title: c.title, icon: c.icon, shortcut: c.label, destructive: c.destructive, enabled: c.enabled) {
                        c.run()
                        if stay.contains(c.title), !self.popupOpen { self.browse(select: c.title == "Delete" ? nil : item.id) }
                    }
                }, placeholder: "Actions for “\(item.title.isEmpty ? "Untitled" : item.title)”…")
    }

    var formatCmds: [Cmd] {
        [Cmd(title: "Title", icon: "textformat.size.larger", key: "⇧⌘t") { self.block(24, bold: true) },
         Cmd(title: "Heading", icon: "textformat.size", key: "⇧⌘h") { self.block(20, bold: true) },
         Cmd(title: "Subheading", icon: "textformat.size.smaller", key: "⇧⌘j") { self.block(16, bold: true) },
         Cmd(title: "Body", icon: "text.alignleft", key: "⇧⌘b") { self.block(14, bold: false) },
         Cmd(title: "Monostyled", icon: "chevron.left.forwardslash.chevron.right", key: "⇧⌘m") { self.block(13, bold: false, mono: true) },
         Cmd(title: "Bold", icon: "bold", key: "⌘b") { self.trait(.boldFontMask) },
         Cmd(title: "Italic", icon: "italic", key: "⌘i") { self.trait(.italicFontMask) },
         Cmd(title: "Underline", icon: "underline", key: "⌘u") { self.toggle(.underlineStyle) },
         Cmd(title: "Strikethrough", icon: "strikethrough", key: "⇧⌘x") { self.toggle(.strikethroughStyle) },
         Cmd(title: "Bulleted List", icon: "list.bullet", key: "⇧⌘7") { self.list(.disc) },
         Cmd(title: "Dashed List", icon: "list.dash", key: "⇧⌘8") { self.list(.hyphen) },
         Cmd(title: "Numbered List", icon: "list.number", key: "⇧⌘9") { self.list(.decimal) },
         Cmd(title: "Add Link…", icon: "link.badge.plus", key: "⇧⌘k") { self.addLink() }]
    }

    // Shortcut-only: editing keys a menu bar would normally provide, plus aliases.
    var hiddenCmds: [Cmd] {
        [("⌘x", "cut:"), ("⌘c", "copy:"), ("⌥⌘v", "pasteAsPlainText:"), ("⌘a", "selectAll:"), ("⌘z", "undo:"), ("⇧⌘z", "redo:")]
            .map { k, sel in Cmd(title: "", icon: "", key: k) { NSApp.sendAction(Selector(sel), to: nil, from: nil) } }
        + [Cmd(title: "", icon: "", key: "⌘v") { self.paste() },
           Cmd(title: "", icon: "", key: "⌘k") { self.actions() },
           Cmd(title: "", icon: "", key: "⌥⌘f") { self.browse() },
           Cmd(title: "", icon: "", key: "⇧⌘=") { self.zoom(1) },
           Cmd(title: "", icon: "", key: "⌘w") { self.hide() },
           Cmd(title: "", icon: "", key: "⌘q") { NSApp.terminate(nil) }]
    }

    func items(_ cmds: [Cmd]) -> [Item] {
        cmds.map { c in Item(title: c.title, icon: c.icon, shortcut: c.label, destructive: c.destructive, enabled: c.enabled, run: c.run) }
    }

    // MARK: setup

    func glass(_ content: NSView, radius: CGFloat) -> NSGlassEffectView {
        let g = NSGlassEffectView()
        g.cornerRadius = radius
        g.tintColor = NSColor.windowBackgroundColor.withAlphaComponent(0.55)  // keeps text legible over bright wallpapers
        g.contentView = content
        return g
    }

    // Glass clipped to a rounded shape, so the borderless window's shadow follows the corners instead of a rectangle.
    func rounded(_ content: NSView, radius: CGFloat) -> NSView {
        let clip = NSView()
        clip.wantsLayer = true
        clip.layer?.cornerRadius = radius
        clip.layer?.cornerCurve = .continuous
        clip.layer?.masksToBounds = true
        let g = glass(content, radius: radius)
        g.translatesAutoresizingMaskIntoConstraints = false
        clip.addSubview(g)
        NSLayoutConstraint.activate([
            g.topAnchor.constraint(equalTo: clip.topAnchor), g.bottomAnchor.constraint(equalTo: clip.bottomAnchor),
            g.leadingAnchor.constraint(equalTo: clip.leadingAnchor), g.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
        ])
        return clip
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.sharingType = d.bool(forKey: "hideShare") ? .none : .readOnly
        panel.isMovableByWindowBackground = true
        panel.minSize = NSSize(width: 300, height: 220)
        panel.center()
        panel.setFrameAutosaveName("NotesFloatWindow")

        root = HoverView()
        panel.contentView = rounded(root, radius: 18)
        NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: panel, queue: .main) { [unowned self] _ in
            panel.invalidateShadow()
            if popupOpen { placePopup(height: popupHeight) }
        }
        switcher.onClose = { [unowned self] in closeSwitcher() }
        switcher.onResize = { [unowned self] h in placePopup(height: h) }
        switcher.onSelect = { [unowned self] item in if popupKind == "notes", !item.id.isEmpty { prefetch(item.id) } }

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.alignment = .center
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let left = button("sidebar.left", "Browse Notes  ⌘P") { self.browse() }
        shareButton.setAccessibilityLabel("Hidden from screen sharing")
        let right = NSStackView(views: [button("square.and.pencil", "New Note  ⌘N") { self.newNote() },
                                        button("ellipsis.circle", "Actions  ⌘K") { self.actions() }])
        right.spacing = 2
        let center = NSStackView(views: [shareButton, titleLabel])  // share state stays visible, not just on hover
        center.spacing = 0
        for v in [left, center, right] { toolbar.addArrangedSubview(v) }
        updateShareButton()
        toolbar.distribution = .equalCentering
        toolbar.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 2, right: 10)
        // Fixed heights: the vertical column otherwise squeezes the bar to its label height and the 26pt buttons
        // overflow past the window's top edge (worse with the screen-sharing eye shown in the nested center stack).
        toolbar.heightAnchor.constraint(equalToConstant: 40).isActive = true
        center.heightAnchor.constraint(equalToConstant: 26).isActive = true
        left.alphaValue = 0
        right.alphaValue = 0
        root.onHover = { inside in
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                left.animator().alphaValue = inside ? 1 : 0
                right.animator().alphaValue = inside ? 1 : 0
            }
        }

        scroll.wantsLayer = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.allowsMagnification = true
        scroll.magnification = d.object(forKey: "zoom") as? CGFloat ?? 1
        scroll.documentView = text
        // Zoom = magnify + keep the text view as wide as the visible area, so text re-wraps instead of overflowing.
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.postsFrameChangedNotifications = true
        for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: scroll.contentView, queue: .main) { [unowned self] _ in
                lastInput = Date()  // scrolling counts as activity
                fitWidth()
            }
        }
        text.isVerticallyResizable = true
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView = true
        text.isRichText = true
        text.importsGraphics = false
        text.allowsUndo = true
        text.usesFindBar = true
        text.usesRolloverButtonForSelection = false  // no Markup/Services hover button over images (notes with images are read-only)
        text.drawsBackground = false
        text.font = body
        text.textColor = .textColor
        text.textContainerInset = NSSize(width: 22, height: 10)
        text.defaultParagraphStyle = Notes.paragraph
        text.delegate = self

        let fmt: [(String, String, () -> Void)] = [
            ("textformat", "Format…  ⇧⌘,", { self.formatMenu() }), ("bold", "Bold  ⌘B", { self.trait(.boldFontMask) }),
            ("italic", "Italic  ⌘I", { self.trait(.italicFontMask) }), ("underline", "Underline  ⌘U", { self.toggle(.underlineStyle) }),
            ("strikethrough", "Strikethrough  ⇧⌘X", { self.toggle(.strikethroughStyle) }), ("list.bullet", "Bulleted List  ⇧⌘7", { self.list(.disc) }),
            ("list.dash", "Dashed List  ⇧⌘8", { self.list(.hyphen) }), ("list.number", "Numbered List  ⇧⌘9", { self.list(.decimal) }),
            ("link", "Add Link  ⇧⌘K", { self.addLink() }),
        ]
        for (icon, tip, run) in fmt { formatBar.addArrangedSubview(button(icon, tip, run)) }
        formatBar.spacing = 2
        formatBar.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 8, right: 12)
        formatBar.isHidden = !(d.object(forKey: "formatBar") as? Bool ?? true)

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .center
        statusLabel.lineBreakMode = .byTruncatingTail

        let column = NSStackView(views: [toolbar, scroll, statusLabel, formatBar])
        column.orientation = .vertical
        column.spacing = 0
        column.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 6, right: 0)
        for v in [toolbar, scroll] { v.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true }
        column.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(column)
        toast.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(toast)
        NSLayoutConstraint.activate([
            toast.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            { toast.lift = toast.bottomAnchor.constraint(equalTo: scroll.bottomAnchor, constant: -22); return toast.lift! }(),
            toast.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -40),
        ])
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: root.topAnchor), column.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            column.leadingAnchor.constraint(equalTo: root.leadingAnchor), column.trailingAnchor.constraint(equalTo: root.trailingAnchor),
        ])

        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [unowned self] e in
            guard e.window === panel else { return e }
            lastInput = Date()
            if e.keyCode == 53 { popupOpen ? closeSwitcher() : hide(); return nil }  // Esc
            let f = e.modifierFlags
            if readOnly, cur != nil, e.window === panel, panel.firstResponder === text, f.isDisjoint(with: [.command, .control]),
               e.characters?.isEmpty == false, ![123, 124, 125, 126, 115, 119, 116, 121].contains(e.keyCode) {  // typing, not navigating
                locked ? toast.show("This note is locked — ⌘O opens it in Apple Notes", "lock.fill", .systemOrange)
                : hard ? toast.show("\(readOnlyWhy.isEmpty ? "Read-only here" : readOnlyWhy) — ⌘O to edit in Apple Notes", "lock.fill", .systemOrange)
                     : toast.show(checklist == true ? "Has checklists — ⌘E to edit anyway" : "Protected — ⌘E to edit anyway", "lock.fill", .systemOrange)
                return nil
            }
            guard f.contains(.command) || f.contains(.control) else { return e }
            let key = switch e.keyCode {
            case 51: "⌫"
            case 126: "↑"
            case 125: "↓"
            default: e.characters(byApplyingModifiers: [])?.lowercased() ?? ""
            }
            let k = (f.contains(.control) ? "⌃" : "") + (f.contains(.option) ? "⌥" : "") + (f.contains(.shift) ? "⇧" : "")
                + (f.contains(.command) ? "⌘" : "") + key
            if popupOpen, popupKind == "notes", let item = switcher.selected, !item.id.isEmpty {  // shortcuts act on the selected note
                if k == "⌘k" { noteActionsMenu(item); return nil }
                if let c = noteCmds(item.id).first(where: { $0.key == k }) {
                    c.enabled ? c.run() : toast.show("\(c.title) isn't available for this note", "nosign", .systemOrange)
                    return nil
                }
            }
            guard let c = (hiddenCmds + formatCmds + sections.flatMap(\.1)).first(where: { $0.key == k }) else { return e }
            if c.enabled {
                let editKey = ["⌘x", "⌘c", "⌘v", "⌥⌘v", "⌘a", "⌘z", "⇧⌘z"].contains(k)
                if popupOpen && !editKey { closeSwitcher() }
                c.run()
            } else {
                toast.show(c.title.isEmpty ? "Not available here" : "\(c.title) isn't available here", "nosign", .systemOrange)
            }
            return nil
        }

        // Overlay: a click-catcher over the note (click outside = close) and the list card above it.
        scrim.frame = root.bounds
        scrim.autoresizingMask = [.width, .height]
        scrim.onClick = { [unowned self] in closeSwitcher() }
        let card = NSVisualEffectView()
        card.material = .popover
        card.blendingMode = .withinWindow
        card.state = .active
        card.wantsLayer = true
        card.layer?.cornerRadius = 14
        card.layer?.cornerCurve = .continuous
        card.layer?.masksToBounds = true
        card.layer?.borderWidth = 0.5
        card.layer?.borderColor = NSColor.white.withAlphaComponent(0.1).cgColor
        card.autoresizingMask = [.width, .height]
        switcher.frame = card.bounds
        switcher.autoresizingMask = [.width, .height]
        card.addSubview(switcher)
        popupView.wantsLayer = true
        popupView.layer?.shadowColor = NSColor.black.cgColor
        popupView.layer?.shadowOpacity = 0.3
        popupView.layer?.shadowRadius = 16
        popupView.layer?.shadowOffset = CGSize(width: 0, height: -6)
        popupView.addSubview(card)
        for v in [scrim, popupView] { v.isHidden = true; root.addSubview(v) }
        root.addSubview(toast, positioned: .above, relativeTo: popupView)  // keep toasts (and Undo) above the list
        lockedView.translatesAutoresizingMaskIntoConstraints = false
        lockedView.isHidden = true
        root.addSubview(lockedView, positioned: .below, relativeTo: scrim)
        NSLayoutConstraint.activate([lockedView.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
                                     lockedView.centerYAnchor.constraint(equalTo: scroll.centerYAnchor, constant: -10)])

        status.button?.image = NSImage(systemSymbolName: "note.text", accessibilityDescription: "NotesFloat")
        let menu = NSMenu()
        menu.addItem(withTitle: "Show NotesFloat", action: #selector(showFromMenu), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Check for Updates…", action: #selector(checkUpdates), keyEquivalent: "").target = self
        menu.addItem(withTitle: "About NotesFloat", action: #selector(showAbout), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit NotesFloat", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        status.menu = menu

        HotKey.register(.toggle)
        HotKey.register(.capture)
        NSApp.servicesProvider = self  // Services menu: "Add to NotesFloat"
        NSUpdateDynamicServices()
        // Pick up edits made in Apple Notes: on focus, and every few seconds while visible.
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: panel, queue: .main) { [unowned self] _ in
            syncFromNotes(force: true)
        }
        Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [unowned self] _ in syncFromNotes() }
        // The first HTML import loads WebKit (~230 ms); pay that now instead of on the first hotkey press.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { _ = Notes.attributed("<div>warm-up</div>") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.warmUp() }  // likely notes, ready before you ask
        _ = Updates.shared.controller  // starts Sparkle's scheduled checks
        settings.onTheme = { [unowned self] in applyTheme() }
        settings.onWelcome = { [unowned self] in onboarding.show() }
        onboarding.onFinish = { [unowned self] in show() }
        applyTheme()
        if !d.bool(forKey: "onboarded") { onboarding.show() }  // first run: permissions before anything touches Notes
    }

    @objc func showFromMenu() { show() }
    @objc func showSettings() { settings.show() }
    @objc func showAbout() { About.show() }
    @objc func checkUpdates() { Updates.shared.checkNow() }

    func themeMenu() {
        present(Theme.all.map { t in
            Item(title: t.name, icon: t.id == Theme.current.id ? "checkmark.circle.fill" : "circle") {
                self.d.set(t.id, forKey: "theme")
                self.applyTheme()
                self.toast.show("\(t.name) theme", "paintpalette")
            }
        }, placeholder: "Choose a theme…")
    }

    func applyTheme() {
        if panel.isVisible {  // a quick dip and return, drawn live (snapshot transitions left stale strips of text)
            root.alphaValue = 0.55
            Motion.animate(0.2) { root.animator().alphaValue = 1 }
        }
        let t = Theme.current
        panel.appearance = t.appearance.map { NSAppearance(named: $0)! }
        root.fill = t.background
        text.insertionPointColor = t.accent
        text.selectedTextAttributes = [.backgroundColor: t.accent.withAlphaComponent(0.3)]
        text.linkTextAttributes = [.foregroundColor: t.accent, .underlineStyle: NSUnderlineStyle.single.rawValue, .cursor: NSCursor.pointingHand]
        text.typingAttributes[.foregroundColor] = t.text
        ready = [:]  // prepared in the old theme's text color
        readyOrder = []
        if let c = cur, !hard { reopenInPlace(c.id) }  // re-render existing text in the theme's colors
    }

    func application(_ app: NSApplication, open urls: [URL]) {  // notesfloat://open?id=…
        guard let id = urls.first.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) })?
            .queryItems?.first(where: { $0.name == "id" })?.value else { return }
        open(id)
        show()
    }

    // MARK: panel

    func togglePanel() { panel.isKeyWindow || popupOpen ? hide() : show() }

    func show() {
        lastInput = Date()  // background conversions wait until the window has faded in
        if let c = cur {
            if !panel.isVisible { verifyLater(c.id); DispatchQueue.main.async { [weak self] in self?.warmUp() } }  // show at once; verify and warm in the background
        } else {
            openLast()
        }
        let appearing = !panel.isVisible || hiding
        hiding = false
        if !panel.isVisible { panel.alphaValue = 0 }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(text)
        if appearing, let content = panel.contentView {
            Motion.settle(content)
            Motion.pop(content, scale: 0.97, duration: 0.2)
        }
        Motion.animate(0.16, { panel.animator().alphaValue = 1 }) { [self] in panel.invalidateShadow() }
    }

    func hide() {
        closeSwitcher()
        save()
        hiding = true
        if let content = panel.contentView { Motion.pop(content, scale: 0.98, duration: 0.12, out: true) }
        Motion.animate(0.12, { panel.animator().alphaValue = 0 }) { [self] in
            guard hiding else { return }  // shown again mid-fade: leave its animation alone
            if let content = panel.contentView { Motion.settle(content) }
            panel.orderOut(nil)
            panel.alphaValue = 1
        }
    }

    // Every list (notes, actions, sub-menus) goes through here.
    var popupKind = ""  // "actions" / "notes" / "" for sub-menus, so toolbar buttons can toggle their own popup
    var lastClosed = (kind: "", at: Date.distantPast)

    // ⌘K/⌘P while open: the key monitor closes the popup just before the action runs,
    // so "closed a moment ago by this same command" counts as open → stay closed.
    func toggling(_ kind: String) -> Bool {
        if popupOpen && popupKind == kind { closeSwitcher(); return true }
        return lastClosed.kind == kind && Date().timeIntervalSince(lastClosed.at) < 0.3
    }

    func present(_ items: [Item], placeholder: String, rowHeight: CGFloat = 34, kind: String = "", hints: String = Switcher.defaultHints,
                 onEmpty: ((String) -> Void)? = nil) {
        lastInput = Date()  // background conversions wait until the card has faded in
        popupKind = kind
        browseToken = nil
        switcher.rowMenu = kind == "notes" ? { [unowned self] item in
            noteCmds(item.id).map { c in MenuAction(c.title, c.icon, destructive: c.destructive, enabled: c.enabled, c.run) }
        } : nil
        switcher.open(items, placeholder: placeholder, context: cur == nil ? "NotesFloat" : name,
                      rowHeight: rowHeight, hints: hints, onEmpty: onEmpty)  // calls placePopup via onResize
        if !popupOpen {
            popupOpen = true
            scrim.isHidden = false
            Motion.settle(popupView)
            if popupView.isHidden { popupView.alphaValue = 0 }  // reopening mid-fade continues from where it is
            popupView.isHidden = false
            Motion.pop(popupView, scale: 0.97, dy: 6, duration: 0.18)
            Motion.animate(0.14) { popupView.animator().alphaValue = 1 }
        }
        panel.makeFirstResponder(switcher.field)
    }

    // Manual frames (no constraints), capped to the window, so the overlay can never resize the window.
    func placePopup(height: CGFloat) {
        popupHeight = height
        let b = root.bounds
        let h = min(height, b.height - 48)
        let frame = NSRect(x: 10, y: b.height - 40 - h, width: b.width - 20, height: h)
        // Glide when the results change while it's showing; snap when opening or while the window is being resized.
        if popupOpen, !popupView.isHidden, !panel.inLiveResize, popupView.frame.width == frame.width, popupView.frame != frame {
            Motion.animate(0.14, curve: Motion.slide) { popupView.animator().frame = frame }
        } else {
            popupView.frame = frame
        }
    }

    func closeSwitcher() {
        guard popupOpen else { return }
        popupOpen = false
        lastClosed = (popupKind, Date())
        scrim.isHidden = true  // clicks reach the note right away; the card just fades
        panel.makeFirstResponder(text)
        Motion.pop(popupView, scale: 0.98, duration: 0.1, out: true)
        Motion.animate(0.1, { popupView.animator().alphaValue = 0 }) { [self] in
            guard !popupOpen else { return }  // reopened mid-fade (e.g. ⌘K › sub-menu): leave its animation alone
            Motion.settle(popupView)
            popupView.isHidden = true
            popupView.alphaValue = 1
        }
    }

    func fitWidth() {
        let w = scroll.contentView.bounds.width
        if abs(text.frame.width - w) > 0.5 { text.setFrameSize(NSSize(width: w, height: text.frame.height)) }
        if hasImages, abs(w - imagesFitWidth) > 0.5 { fitImages() }  // AppKit may already have resized the text view
    }

    func fitImages() {
        imagesFitWidth = scroll.contentView.bounds.width
        let width = scroll.contentView.bounds.width - text.textContainerInset.width * 2 - 2 * (text.textContainer?.lineFragmentPadding ?? 5)
        hasImages = Notes.fitImages(text.textStorage!, width: width)
        if hasImages { text.layoutManager?.invalidateLayout(forCharacterRange: NSRange(location: 0, length: text.textStorage!.length), actualCharacterRange: nil) }
    }

    func actions() {
        if toggling("actions") { return }
        present(sections.flatMap { [Item(title: $0.0, header: true)] + items($0.1) }, placeholder: "Search for actions…", kind: "actions")
    }

    // Opens instantly from the last fetch, then refreshes in place.
    func browse(deleted: Bool = false, select: String? = nil) {
        if !deleted, select == nil, toggling("notes") { return }
        save()
        let rel = RelativeDateTimeFormatter()
        let make = { [unowned self] (all: [NoteRef]) -> [Item] in
            // ponytail: English folder name only (AppleScript fallback); the database path uses the folder type.
            let notes = all.filter { $0.deleted == deleted && !(recentlyDeleted.contains($0.id) && !deleted) }
            let p = Set(pins).union(notes.filter(\.pinned).map(\.id))  // ours + Apple Notes' pins, read fresh
            return (notes.filter { p.contains($0.id) } + notes.filter { !p.contains($0.id) }).map { n in
                Item(title: n.name,
                     subtitle: (n.id == cur?.id ? "Open now  ·  " : "") + (n.locked ? "Locked  ·  " : "")
                        + "\(n.folder)  ·  \(rel.localizedString(for: n.date, relativeTo: Date()))",
                     icon: n.locked ? "lock.fill" : p.contains(n.id) ? "pin.fill" : "note.text", body: n.text, folded: n.folded, id: n.id) {
                    let query = self.switcher.field.stringValue
                    if self.open(n.id) { self.jump(to: query) }
                }
            }
        }
        browseMake = deleted ? nil : make  // list actions only in the main notes list
        if noteCache.isEmpty { noteCache = Notes.list() }
        present(make(noteCache), placeholder: deleted ? "Search recently deleted…" : "Search notes…", rowHeight: 46, kind: deleted ? "" : "notes",
                hints: deleted ? Switcher.defaultHints : "↵ Open    ⌘K Actions    ⌃X Delete    esc Close",
                onEmpty: deleted ? nil : { [unowned self] q in newNote(q) })
        if let select { switcher.select(id: select) }
        let token = UUID()
        browseToken = token
        Notes.listLater { [self] fresh in
            let before = noteCache
            merge(fresh)
            warmUp()
            if popupOpen, browseToken == token, noteCache != before { switcher.update(make(noteCache), select: switcher.selected?.id) }
        }
    }

    // Notes' database lags behind our own saves: keep our newer version of a note until it catches up, so an
    // edited note doesn't jump back down the list.
    func merge(_ fresh: [NoteRef]) {
        let old = Dictionary(noteCache.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        noteCache = fresh.map { n in
            guard let o = old[n.id], o.deleted == n.deleted, o.date > n.date.addingTimeInterval(1) else { return n }
            return o
        }.sorted { $0.date > $1.date }
    }

    // After an action from the list: rebuild it in place and keep (or move) the selection.
    func refreshList(select id: String?) {
        guard popupOpen, popupKind == "notes", let make = browseMake else { return }
        switcher.update(make(noteCache), select: id)
    }

    func deletedMenu() { browse(deleted: true) }

    func formatMenu() { present(items(formatCmds), placeholder: "Format…") }

    func copyAs() {
        let s = text.attributedString()
        let put = { [self] (str: String, kind: String) in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(str, forType: .string)
            toast.show("Copied as \(kind)", "doc.on.clipboard")
        }
        present([Item(title: "Markdown", icon: "text.document") { put(Notes.markdown(s), "Markdown") },
                       Item(title: "Plain Text", icon: "doc.plaintext") { put(Notes.plain(s), "Plain Text") },
                       Item(title: "HTML", icon: "chevron.left.forwardslash.chevron.right") { put(Notes.html(s), "HTML") }],
                      placeholder: "Copy note as…")
    }

    func export() {
        let s = text.attributedString()
        present([Item(title: "Markdown (.md)", icon: "text.document") { self.write(Data(Notes.markdown(s).utf8), "md") },
                       Item(title: "Plain Text (.txt)", icon: "doc.plaintext") { self.write(Data(Notes.plain(s).utf8), "txt") },
                       Item(title: "PDF", icon: "doc.richtext") { self.write(self.pdf(), "pdf") }],
                      placeholder: "Export as…")
    }

    func moveMenu(_ id: String, backToList: Bool = false) {
        present(Notes.folders().map { f in
            Item(title: f.name, icon: "folder") {
                if Notes.move(id, to: f.id) {
                    if let i = self.noteCache.firstIndex(where: { $0.id == id }) {
                        let n = self.noteCache[i]
                        self.noteCache[i] = NoteRef(id: n.id, name: n.name, folder: f.name, date: n.date, text: n.text, folded: n.folded, pinned: n.pinned, locked: n.locked)
                    }
                    self.toast.show("Moved to \(f.name)", "folder")
                } else {
                    self.toast.show("Couldn't move the note", "exclamationmark.triangle.fill", .systemRed)
                }
                if backToList { self.browse(select: id) }
            }
        }, placeholder: "Move to folder…")
    }

    // MARK: notes

    @discardableResult
    func open(_ id: String, selectTitle: Bool = false, record: Bool = true) -> Bool {
        save()
        if saving.contains(id) {  // never load while our own write to it may still be in flight (other notes needn't wait)
            saver.flush()
            forget(id)
        }
        let cached = ready[id].flatMap { r in
            Notes.dbModDate(id).map { Notes.fresh($0, r.body.date) } ?? true ? r : nil  // database says it changed → reload
        }
        guard let n = cached?.body ?? Notes.load(id) else { return false }
        saver.expect(id, n.date)
        if record, let c = cur, c.id != id { back.append(c.id); fwd = [] }
        let switching = cur?.id != id && panel.isVisible
        d.set(id, forKey: "noteID")
        cur = (id, n.date)
        name = n.name
        (hard, soft, checklist) = risk(n, id)
        locked = n.locked
        readOnlyWhy = n.html.range(of: "<img", options: .caseInsensitive) != nil ? "Has images"
            : n.html.range(of: "<table", options: .caseInsensitive) != nil ? "Has a table"
            : n.attachments > 0 ? "Has attachments" : ""
        let converted = cached?.text ?? (n.locked ? NSAttributedString() : Notes.attributed(n.html))
        remember(id, n, converted)
        text.textStorage!.setAttributedString(converted)
        fitImages()  // shown scaled to fit; such notes stay read-only (saving would delete their images)
        lastHTML = Notes.html(text.attributedString())  // baseline: untouched notes are never rewritten
        dirty = false
        if !n.locked { liveTitle() }
        if checklist == true { showChecklists(id, modified: n.date) }
        text.undoManager?.removeAllActions()
        applyMode()
        let firstLine = (text.string as NSString).range(of: "\n").location
        text.setSelectedRange(NSRange(location: 0, length: selectTitle ? (firstLine == NSNotFound ? (text.string as NSString).length : firstLine) : 0))
        scroll.contentView.scroll(to: .zero)  // open at the top (reopenInPlace restores the old position after)
        scroll.reflectScrolledClipView(scroll.contentView)
        text.needsDisplay = true  // redraw everything: no strip of the previous note may survive
        if switching {  // a different note fades in, drawn live
            scroll.alphaValue = 0.25
            Motion.animate(0.16) { scroll.animator().alphaValue = 1 }
        }
        if cached != nil { verifyLater(id) }  // shown from memory: confirm with Apple Notes in the background
        return true
    }

    // MARK: ready notes (instant switching)

    func remember(_ id: String, _ body: NoteBody, _ text: NSAttributedString) {
        ready[id] = (body, text)
        readyOrder.removeAll { $0 == id }
        readyOrder.append(id)
        while readyOrder.count > 40 { ready[readyOrder.removeFirst()] = nil }  // ponytail: 40 notes (warm-up prepares 15)
    }

    func forget(_ id: String) {
        ready[id] = nil
        readyOrder.removeAll { $0 == id }
    }

    // Asks Apple Notes (off the main thread) whether the shown note changed since we loaded it; reloads if so.
    func verifyLater(_ id: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let date = Notes.eventModDate(id) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let c = cur, c.id == id, date != c.date, !dirty, !saving.contains(id) else { return }
                forget(id)
                reopenInPlace(id)
            }
        }
    }

    // Loads a note off the main thread (raw Apple Events) and converts it on the main thread, ready to open instantly.
    // Needs Notes' database to count attachments (what's safe to edit), and skips notes too big to convert quickly.
    // Doesn't start Apple Notes: if it isn't running, the load just fails.
    func prepare(_ id: String, whenIdle: Bool = false, done: (() -> Void)? = nil) {
        guard ready[id] == nil, id != cur?.id else { done?(); return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let loaded = Notes.eventLoad(id)
            DispatchQueue.main.async { [weak self] in self?.convert(id, loaded, whenIdle: whenIdle, done: done) }
        }
    }

    // Main-thread half of prepare. Warm-up (whenIdle) waits for a pause in typing/scrolling: a conversion can take a frame.
    func convert(_ id: String, _ loaded: (date: Date, locked: Bool, html: String)?, whenIdle: Bool, done: (() -> Void)?) {
        if whenIdle, panel.isVisible, Date().timeIntervalSince(lastInput) < 0.6 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.convert(id, loaded, whenIdle: whenIdle, done: done) }
            return
        }
        defer { done?() }
        guard let loaded, ready[id] == nil, loaded.html.utf8.count < 400_000,
              let attachments = loaded.locked ? 0 : Notes.attachmentCount(id, modified: loaded.date) else { return }
        let name = noteCache.first { $0.id == id }?.name ?? ""
        let body = NoteBody(name: name, date: loaded.date, attachments: attachments, locked: loaded.locked, html: loaded.html)
        remember(id, body, loaded.locked ? NSAttributedString() : Notes.attributed(loaded.html))
    }

    // The highlighted note in ⌘P is prepared once the selection rests, so ↵ shows it instantly.
    func prefetch(_ id: String) {
        prefetchWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.prepare(id) }
        prefetchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    // Prepares the notes you're most likely to open (pinned, then most recently edited), one at a time with a pause,
    // so the conversion work is spread out and never adds up to a visible hitch. Runs after launch, on showing the
    // window and when the list refreshes; already-ready notes are skipped, so repeats are cheap.
    var warmUpRun = 0
    var lastInput = Date.distantPast  // typing, keys or scrolling in the window: warm-up waits for a quiet moment
    func warmUp() {
        guard Notes.canReadDB else { return }  // without the database, preparing can't check attachments safely
        if noteCache.isEmpty {  // the first read decodes every note: off the main thread
            return Notes.listLater { [weak self] fresh in
                guard let self, !fresh.isEmpty else { return }
                merge(fresh)
                warmUp()
            }
        }
        let pinned = Set(pins).union(noteCache.filter(\.pinned).map(\.id))
        let candidates = noteCache.filter { !$0.deleted && !$0.locked && !recentlyDeleted.contains($0.id) }
        let order = candidates.filter { pinned.contains($0.id) } + candidates.filter { !pinned.contains($0.id) }
        let ids = order.map(\.id).filter { ready[$0] == nil && $0 != cur?.id }.prefix(15)
        warmUpRun += 1
        let run = warmUpRun
        func step(_ rest: ArraySlice<String>) {
            guard run == warmUpRun, let id = rest.first else { return }  // a newer warm-up took over
            // A conversion can take ~20 ms (one frame): while you're typing or scrolling, wait until you pause.
            if panel.isVisible, Date().timeIntervalSince(lastInput) < 0.6 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { step(rest) }
                return
            }
            prepare(id, whenIdle: true) { [weak self] in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { if self != nil { step(rest.dropFirst()) } }
            }
        }
        step(ids)
    }

    // What this editor can't safely write back. hard: attachments/tables/images/locked (never write);
    // soft: may hold checklists, tags or colors (write only after ⌘E). Checklists come from Notes' database when
    // readable; otherwise any list might be one.
    func risk(_ n: NoteBody, _ id: String) -> (hard: Bool, soft: Bool, checklist: Bool?) {
        let hard = n.locked || n.attachments > 0
            || n.html.range(of: "<(img|table|object)", options: [.regularExpression, .caseInsensitive]) != nil
        let checklist = Notes.hasChecklist(id, modified: n.date)
        let listRisk = checklist ?? (n.html.range(of: "<ul", options: .caseInsensitive) != nil)
        let soft = !(d.stringArray(forKey: "unlocked") ?? []).contains(id) && !wroteLast(id, n.date)
            && (listRisk || n.html.range(of: #"class=|color[:=]|(^|[\s>])#\w"#, options: .regularExpression) != nil)
        return (hard, soft, checklist)
    }

    // Opened from a content search: put the caret at the first match and flash it, like Spotlight.
    // Caret only, no selection, so typing straight away can't overwrite the match.
    func jump(to query: String) {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        let ns = text.string as NSString, opts: NSString.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let titleEnd = ns.range(of: "\n").location
        var r = ns.range(of: q, options: opts)
        if r.location == NSNotFound, let w = q.split(separator: " ").map(String.init).max(by: { $0.count < $1.count }) { r = ns.range(of: w, options: opts) }
        guard r.location != NSNotFound, titleEnd != NSNotFound, r.location > titleEnd else { return }  // title matches need no jump
        DispatchQueue.main.async { [self] in
            text.setSelectedRange(NSRange(location: r.location, length: 0))
            text.scrollRangeToVisible(r)
            text.showFindIndicator(for: r)
        }
    }

    func openLast() {
        if let id = d.string(forKey: "noteID"), open(id, record: false) { return }
        if let n = Notes.list().first(where: { !$0.deleted && !recentlyDeleted.contains($0.id) }), open(n.id, record: false) { return }
        if newNote(announce: false) { return }
        cur = nil
        locked = false
        text.textStorage!.setAttributedString(NSAttributedString(
            string: "Can't reach Apple Notes.\nAllow NotesFloat in System Settings › Privacy & Security › Automation, then reopen.",
            attributes: [.font: body, .foregroundColor: Theme.current.text]))
        applyMode()
    }

    @discardableResult
    func newNote(_ title: String = "", announce: Bool = true) -> Bool {
        guard let id = Notes.create("<h1>\(Notes.esc(title.isEmpty ? "New Note" : title))</h1>") else {
            if announce { toast.show("Couldn't create a note", "exclamationmark.triangle.fill", .systemRed) }
            return false
        }
        closeSwitcher()
        markWritten(id, Notes.modDate(id))
        let ok = open(id, selectTitle: title.isEmpty)
        if announce { toast.show("Note created", "square.and.pencil") }
        return ok
    }

    // Copies Apple Notes' own HTML (keeps its formatting), so only notes that HTML fully describes can be duplicated.
    func duplicate(_ id: String) {
        if id == cur?.id { save(wait: true) } else if saving.contains(id) { saver.flush() }
        guard let n = Notes.load(id) else { return toast.show("Couldn't read the note", "exclamationmark.triangle.fill", .systemRed) }
        let r = risk(n, id)
        if n.locked { return toast.show("Locked notes can only be duplicated in Apple Notes", "lock.fill", .systemOrange) }
        if r.hard || r.checklist == true {
            return toast.show("“\(n.name)” has checklists or attachments — duplicate it in Apple Notes", "exclamationmark.triangle.fill", .systemOrange)
        }
        guard let copy = Notes.create(n.html) else { return toast.show("Couldn't duplicate the note", "exclamationmark.triangle.fill", .systemRed) }
        if !r.soft { markWritten(copy, Notes.modDate(copy)) }  // a soft-locked original may hide checklists
        if popupOpen, popupKind == "notes" {  // stay in the list, on the new copy
            noteCache = Notes.list()
            refreshList(select: copy)
        } else {
            open(copy)
        }
        toast.show("Duplicated “\(n.name)”", "plus.square.on.square")
    }

    // Moves a note to Recently Deleted (recoverable 30 days), from the editor or the list; Undo moves it back.
    func deleteNote(_ id: String) {
        let title = noteCache.first { $0.id == id }?.name ?? (id == cur?.id ? name : "Note")
        let folder = Notes.folderID(of: id), wasOpen = id == cur?.id
        let next = popupOpen && popupKind == "notes" ? switcher.neighbor(of: id) : nil
        if wasOpen {
            timer?.invalidate()
            cur = nil
            d.removeObject(forKey: "noteID")
        }
        Notes.delete(id)
        forget(id)
        recentlyDeleted.insert(id)
        back.removeAll { $0 == id }
        fwd.removeAll { $0 == id }
        noteCache.removeAll { $0.id == id }
        if wasOpen { openLast() }
        refreshList(select: next)
        toast.show("Moved “\(title)” to Recently Deleted", "trash.fill", .systemRed, action: folder.map { f in ("Undo", { [unowned self] in
            guard Notes.move(id, to: f) else {
                return toast.show("Couldn't restore “\(title)” — it's in Recently Deleted", "exclamationmark.triangle.fill", .systemRed)
            }
            recentlyDeleted.remove(id)
            noteCache = Notes.list()
            if popupOpen, popupKind == "notes" { refreshList(select: id) } else if wasOpen { open(id) }
            toast.show("Restored “\(title)”", "arrow.uturn.backward")
        }) })
    }

    func go(_ dir: Int) {
        guard let c = cur, let id = dir < 0 ? back.popLast() : fwd.popLast() else { return }
        if dir < 0 { fwd.append(c.id) } else { back.append(c.id) }
        open(id, record: false)
    }

    func togglePin(_ id: String) {
        if !pins.contains(id), noteCache.first(where: { $0.id == id })?.pinned == true {
            return toast.show("Pinned in Apple Notes — unpin it there", "pin.fill", .systemOrange)  // Apple's pins are read-only to us
        }
        let pinned = pins.contains(id)
        d.set(pinned ? pins.filter { $0 != id } : pins + [id], forKey: "pinned")
        refreshList(select: id)
        toast.show(pinned ? "Unpinned" : "Pinned to top of list", pinned ? "pin.slash" : "pin.fill")
    }

    func reveal(_ id: String? = nil) {
        guard let id = id ?? cur?.id else { return }
        hide()
        Notes.reveal(id)
    }

    func unlock() {
        guard let c = cur, soft, !hard else { return }
        d.set((d.stringArray(forKey: "unlocked") ?? []) + [c.id], forKey: "unlocked")
        soft = false
        applyMode()
        toast.show("Editing enabled", "lock.open.fill")
    }

    func copyLink(_ noteID: String) {
        guard let id = noteID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("notesfloat://open?id=\(id)", forType: .string)
        toast.show("Deeplink copied", "link")
    }

    func toggleSharing() {
        d.set(!d.bool(forKey: "hideShare"), forKey: "hideShare")
        panel.sharingType = d.bool(forKey: "hideShare") ? .none : .readOnly
        updateShareButton()
        d.bool(forKey: "hideShare") ? toast.show("Hidden from screen sharing", "eye.slash.fill", .controlAccentColor)
                                    : toast.show("Visible in screen sharing", "eye")
    }

    func updateShareButton() {
        let hidden = d.bool(forKey: "hideShare")
        shareButton.image = NSImage(systemSymbolName: hidden ? "eye.slash.fill" : "eye", accessibilityDescription: nil)
        shareButton.contentTintColor = hidden ? .controlAccentColor : .tertiaryLabelColor
        shareButton.toolTip = "Hidden from screen sharing — click to show  ⌥⌘H"
        shareButton.isHidden = !hidden  // visible-to-sharing is the default; only flag the exception
    }

    // Slides by animating the bar's height (and opacity) frame by frame, so the bar and the note area move together;
    // it's only hidden once fully collapsed.
    var formatBarAnimation = 0
    func toggleFormatBar() {
        let showing = !(d.object(forKey: "formatBar") as? Bool ?? true)
        d.set(showing, forKey: "formatBar")
        guard !hard else { return applyMode() }  // no bar on notes we can't edit
        formatBarAnimation += 1
        let run = formatBarAnimation
        formatBar.wantsLayer = true
        formatBar.layer?.masksToBounds = true  // contents clip while it's shorter than its buttons
        let full = formatBar.fittingSize.height
        if showing {
            formatBarHeight.constant = 0
            formatBarHeight.isActive = true
            formatBar.alphaValue = 0
            formatBar.isHidden = false
            root.layoutSubtreeIfNeeded()
        } else {
            formatBarHeight.constant = formatBar.frame.height
            formatBarHeight.isActive = true
        }
        Motion.animate(0.26, curve: Motion.slide, {
            formatBarHeight.animator().constant = showing ? full : 0
            formatBar.animator().alphaValue = showing ? 1 : 0
            root.layoutSubtreeIfNeeded()
        }) { [self] in
            guard run == formatBarAnimation else { return }  // a newer toggle took over
            formatBarHeight.isActive = false
            if !showing { formatBar.isHidden = true }
            formatBar.alphaValue = 1
            applyMode()
        }
    }

    func zoom(_ step: Int) {
        scroll.magnification = step == 0 ? 1 : max(0.6, min(2.5, scroll.magnification + CGFloat(step) * 0.1))
        d.set(scroll.magnification, forKey: "zoom")
        fitWidth()
        toast.show("Zoom \(Int((scroll.magnification * 100).rounded()))%", "magnifyingglass")
    }

    func write(_ data: Data, _ ext: String) {
        let p = NSSavePanel()
        p.nameFieldStringValue = (name.isEmpty ? "Note" : name) + "." + ext
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK, let url = p.url else { return }
        do {
            try data.write(to: url)
            toast.show("Exported \(url.lastPathComponent)", "square.and.arrow.up")
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    // ponytail: one tall PDF page; paginate via NSPrintOperation if people print these.
    func pdf() -> Data {
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 10))
        tv.appearance = NSAppearance(named: .aqua)  // dark text on white regardless of system theme
        tv.textContainerInset = NSSize(width: 36, height: 36)
        tv.textStorage!.setAttributedString(text.attributedString())
        tv.isVerticallyResizable = true
        tv.sizeToFit()
        return tv.dataWithPDF(inside: tv.bounds)
    }

    func applyMode() {
        text.isEditable = !readOnly
        lockedView.isHidden = !locked  // over the (empty, read-only) editor, which keeps its space and the focus
        formatBar.isHidden = hard || !(d.object(forKey: "formatBar") as? Bool ?? true)  // nothing to format in notes we can't edit
        if !formatBar.isHidden, formatBar.alphaValue == 0, !NSAnimationContext.current.allowsImplicitAnimation { formatBar.alphaValue = 1 }
        panel.title = cur == nil ? "NotesFloat" : name
        titleLabel.stringValue = panel.title
        updateFooter()
    }

    func updateFooter() {
        statusLabel.stringValue = locked ? "" : hard ? "\(readOnlyWhy.isEmpty ? "Read-only" : readOnlyWhy + " — edit in Apple Notes")  ·  ⌘O"
            : !soft ? ""
            : checklist == true ? "Has checklists — editing turns them into bullets  ·  ⌘E Edit anyway"
            : checklist == nil ? "May contain checklists  ·  ⌘E Edit anyway"
            : "Has tags or colors this editor can't keep  ·  ⌘E Edit anyway"
    }

    // Checklists can only come from Apple Notes itself, which would bump the date; if we wrote last, it has none.
    func markWritten(_ id: String, _ date: Date?) {
        guard let date else { return }
        var own = d.dictionary(forKey: "written") as? [String: Double] ?? [:]
        own[id] = date.timeIntervalSince1970
        d.set(own, forKey: "written")
    }

    func wroteLast(_ id: String, _ date: Date) -> Bool {
        (d.dictionary(forKey: "written") as? [String: Double])?[id] == date.timeIntervalSince1970
    }

    // Apple Notes names a note after its first line; mirror that while typing.
    func liveTitle() {
        let first = (text.string.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? "").trimmingCharacters(in: .whitespaces)
        name = first.isEmpty ? "New Note" : first
        guard titleLabel.stringValue != name else { return }  // setting it re-lays out the toolbar: not on every keystroke
        panel.title = name
        titleLabel.stringValue = name
    }

    // Draw checklist items as ☐/☑ using Notes' database (AppleScript reports them as bullets). Display only:
    // the marker is stripped on save like any list marker, and checklist notes stay locked until ⌘E.
    func showChecklists(_ id: String, modified: Date) {
        guard let paras = Notes.listParas(id, modified: modified) else { return }
        let st = text.textStorage!, ns = st.string as NSString
        var markers: [NSRange] = []
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: [.byParagraphs, .substringNotRequired]) { _, p, _, _ in
            guard p.location < st.length,
                  (st.attribute(.paragraphStyle, at: p.location, effectiveRange: nil) as? NSParagraphStyle)?.textLists.isEmpty == false else { return }
            markers.append(NSRange(location: p.location, length: Notes.markerLength(ns, p)))
        }
        guard markers.count == paras.count else { return }  // layouts disagree: keep plain bullets rather than guess
        for (m, p) in zip(markers, paras).reversed() where p.style == 103 && m.length > 0 {
            var a = st.attributes(at: m.location, effectiveRange: nil)
            a[.foregroundColor] = p.done ? Theme.current.accent : NSColor.secondaryLabelColor
            st.replaceCharacters(in: m, with: NSAttributedString(string: "\t\(p.done ? "☑" : "☐")\t", attributes: a))
        }
    }

    // Re-read the note, keeping the caret and scroll position.
    func reopenInPlace(_ id: String) {
        let sel = text.selectedRange(), origin = scroll.contentView.bounds.origin
        guard open(id, record: false) else { return }
        let len = (text.string as NSString).length
        text.setSelectedRange(NSRange(location: min(sel.location, len), length: min(sel.length, len - min(sel.location, len))))
        scroll.contentView.scroll(to: origin)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    func reload() {
        guard let c = cur else { return }
        save(wait: true)
        forget(c.id)
        reopenInPlace(c.id)
        toast.show("Reloaded from Apple Notes", "arrow.clockwise")
    }

    // Polls cheaply: with database access, only ask Apple Notes (~12 ms, wakes Notes) when the note's row changed (~1 ms).
    // ponytail: edits Notes hasn't written to disk yet wait for the next write; focusing the window (force) asks anyway.
    var lastPolledDB: Double?
    func syncFromNotes(force: Bool = false) {
        guard panel.isVisible, !popupOpen, !dirty, let c = cur, !saving.contains(c.id) else { return }
        if !force, let db = Notes.dbModDate(c.id) {
            if db == lastPolledDB { return }
            lastPolledDB = db
        }
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Notes").isEmpty else { return }  // don't relaunch Notes
        // Ask Apple Notes off the main thread: it answers one request at a time, so a main-thread call could wait behind
        // background loads (warm-up, saves) and freeze the window (measured 50 ms).
        let id = c.id
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let date = Notes.eventModDate(id) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let c = cur, c.id == id, date != c.date, !dirty, !saving.contains(id), !popupOpen else { return }
                forget(id)
                reopenInPlace(id)
                toast.show("Updated from Apple Notes", "arrow.triangle.2.circlepath")
            }
        }
    }

    // Queues a background save (see Saver). `wait` blocks until it's written: before loading a note, reloading, or quitting.
    func save(wait: Bool = false) {
        timer?.invalidate()
        guard let c = cur, !readOnly else { if wait { saver.flush() }; return }
        let html = Notes.html(text.attributedString())
        guard html != lastHTML else { dirty = false; if wait { saver.flush() }; return }
        lastHTML = html
        dirty = false
        saving.append(c.id)
        let shown = NSAttributedString(attributedString: text.attributedString()), theme = Theme.current.id
        saver.save(c.id, html, wait: wait) { [weak self] r in self?.saved(c.id, html, r, shown: theme == Theme.current.id ? shown : nil) }
    }

    // `shown`: the text as it was when saved, so the ready copy needs no HTML conversion (~3–20 ms, on the main thread).
    func saved(_ id: String, _ html: String, _ r: Saver.Result, shown: NSAttributedString? = nil) {
        if let i = saving.firstIndex(of: id) { saving.remove(at: i) }
        switch r {
        case .saved(let date):
            stored(id, date, html, shown)
        case .conflict:
            // ponytail: edited elsewhere since we loaded; Notes wins and typing since the last save is dropped.
            forget(id)
            guard cur?.id == id else { return toast.show("A note changed in Apple Notes before it saved — kept that version", "arrow.triangle.2.circlepath", .systemOrange) }
            cur = nil
            open(id, record: false)
            toast.show("Updated from Apple Notes", "arrow.triangle.2.circlepath")
        case .failed:  // raw events can't start Notes; AppleScript can
            if Notes.save(id, html), let date = Notes.modDate(id) {
                saver.expect(id, date)
                stored(id, date, html, shown)
            } else {
                if cur?.id == id { lastHTML = "" }  // retry on the next save
                toast.show("Couldn't save — is Apple Notes running?", "exclamationmark.triangle.fill", .systemRed)
            }
        }
    }

    func stored(_ id: String, _ date: Date, _ html: String, _ shown: NSAttributedString?) {
        markWritten(id, date)
        if cur?.id == id { cur = (id, date) }
        if let shown, let r = ready[id] {  // the saved version is what a later switch back should show
            remember(id, NoteBody(name: r.body.name, date: date, attachments: r.body.attachments, locked: false, html: html), shown)
        } else { forget(id) }
        if let i = noteCache.firstIndex(where: { $0.id == id }) {  // most recently edited goes first, like Apple Notes
            let n = noteCache.remove(at: i), text = shown?.string ?? n.text
            noteCache.insert(NoteRef(id: id, name: id == cur?.id ? name : n.name, folder: n.folder, date: date, text: text,
                                     folded: shown == nil ? n.folded : Notes.fold(text), pinned: n.pinned, deleted: n.deleted, locked: n.locked), at: 0)
        }
    }

    // MARK: quick capture

    func setCaptureNote() {
        guard let c = cur else { return }
        d.set(c.id, forKey: "captureNoteID")
        toast.show("Quick capture now adds to “\(name)”", "tray.and.arrow.down.fill")
    }

    func captureFromHotKey() { capture(Access.selectedText() ?? NSPasteboard.general.string(forType: .string)) }

    @objc func captureService(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        capture(pboard.string(forType: .string))
    }

    // Appends text to the capture note (default: the open note) without showing the window.
    func capture(_ raw: String?) {
        let say = { [self] (m: String, s: String, t: NSColor) in panel.isVisible ? toast.show(m, s, t) : hud.show(m, s, t) }
        guard let snippet = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !snippet.isEmpty else {
            return say("Nothing to capture — select or copy some text", "text.badge.xmark", .systemOrange)
        }
        guard let id = d.string(forKey: "captureNoteID") ?? cur?.id ?? d.string(forKey: "noteID") else {
            return say("Open a note first, then capture into it", "tray", .systemOrange)
        }
        if id == cur?.id, !readOnly {  // the open note: append in the editor (undoable), then save
            let st = text.textStorage!
            let add = (st.length > 0 && !st.string.hasSuffix("\n") ? "\n" : "") + snippet
            let end = NSRange(location: st.length, length: 0)
            let plain = NSAttributedString(string: add, attributes: [.font: body, .foregroundColor: Theme.current.text, .paragraphStyle: Notes.paragraph])
            guard editor.put(plain, in: end, select: text.selectedRange()) else { return }
            save()
            return say("Added to “\(name)”", "tray.and.arrow.down.fill", .controlAccentColor)
        }
        if saving.contains(id) { saver.flush() }  // read it with our last edits in
        guard let n = Notes.load(id) else {
            d.removeObject(forKey: "captureNoteID")  // probably deleted
            return say("Couldn't find the capture note — choose one with ⌘K", "exclamationmark.triangle.fill", .systemRed)
        }
        let r = risk(n, id)
        guard !r.hard, !r.soft else { return say("Can't add to “\(n.name)”: it has content NotesFloat can't keep", "lock.fill", .systemOrange) }
        let html = n.html + snippet.components(separatedBy: "\n").map { $0.isEmpty ? "<div><br></div>" : "<div>\(Notes.esc($0))</div>" }.joined()
        saver.expect(id, n.date)
        saving.append(id)
        saver.save(id, html) { [weak self] result in
            self?.saved(id, html, result)
            if case .saved = result { say("Added to “\(n.name)”", "tray.and.arrow.down.fill", .controlAccentColor) }
        }
    }

    func textDidChange(_ n: Notification) {
        editor.renumber()  // keeps numbered lists 1, 2, 3 after any edit (no-op when nothing changed)
        editor.fixDirections()  // Arabic/Hebrew lines turn right-to-left as you type
        dirty = true
        liveTitle()
        timer?.invalidate()
        timer = .scheduledTimer(withTimeInterval: 0.8, repeats: false) { [unowned self] _ in save() }
    }

    func applicationWillTerminate(_ n: Notification) { save(wait: true) }

    // MARK: editing (behaviour lives in Editor; the app only gates it on `editable`)

    func textView(_ tv: NSTextView, shouldChangeTextIn r: NSRange, replacementString s: String?) -> Bool {
        guard editable, !editor.undoing else { return true }
        if let t = editor.blockTrigger(r, s) {  // "- " "1. " "# " … at a line start
            DispatchQueue.main.async { [self] in editor.startBlock(replacing: t.prefix, t.block) }  // after this keystroke settles
            return false
        }
        if let s, Editor.inlineTriggers.contains(s), r.length == 0 {  // a typed closing marker: **…** _…_ `…` [..](..)
            DispatchQueue.main.async { [self] in editor.inlineShortcut() }  // runs once the character is in
        }
        return !editor.intercept(r, s)
    }

    func textView(_ tv: NSTextView, willChangeSelectionFromCharacterRange old: NSRange, toCharacterRange new: NSRange) -> NSRange { editor.selection(old, new) }

    func textView(_ tv: NSTextView, shouldChangeTypingAttributes old: [String: Any], toAttributes new: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] { editor.typing(new) }

    func textView(_ tv: NSTextView, doCommandBy sel: Selector) -> Bool { editable && editor.command(sel) }

    // ⌘V: Markdown on the clipboard becomes formatted text; anything else (and ⌥⌘V) pastes as plain text.
    func paste() {
        guard panel.firstResponder === text, editable, let md = NSPasteboard.general.string(forType: .string), Notes.looksLikeMarkdown(md) else {
            NSApp.sendAction(#selector(NSTextView.pasteAsPlainText(_:)), to: nil, from: nil)
            return
        }
        let formatted = Notes.attributed(Notes.markdownHTML(md))
        editor.replace(text.selectedRange(), with: formatted)
        text.scrollRangeToVisible(text.selectedRange())
        toast.show("Pasted Markdown as formatting · ⌥⌘V pastes plain", "text.badge.checkmark")
    }

    func trait(_ t: NSFontTraitMask) { if editable { editor.trait(t) } }
    func toggle(_ key: NSAttributedString.Key) { if editable { editor.toggle(key) } }
    func block(_ size: CGFloat, bold: Bool, mono: Bool = false) { if editable { editor.block(size, bold: bold, mono: mono) } }
    func list(_ fmt: NSTextList.MarkerFormat) { if editable { editor.list(fmt) } }
    func moveLine(up: Bool) { if editable { editor.moveLine(up: up) } }

    // MARK: formatting

    func find() {
        let m = NSMenuItem()
        m.tag = NSTextFinder.Action.showFindInterface.rawValue
        text.performTextFinderAction(m)
    }

    func addLink() {
        guard editable else { return }
        let a = NSAlert()
        a.messageText = "Add Link"
        a.addButton(withTitle: "Add")
        a.addButton(withTitle: "Cancel")
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        f.placeholderString = "https://"
        if let s = NSPasteboard.general.string(forType: .string), s.hasPrefix("http") { f.stringValue = s }
        a.accessoryView = f
        a.window.initialFirstResponder = f
        a.beginSheetModal(for: panel) { [unowned self] resp in
            guard resp == .alertFirstButtonReturn else { return }
            guard let url = URL(string: f.stringValue), url.scheme != nil else { return toast.show("That doesn't look like a link", "link") }
            var r = text.selectedRange()
            if r.length == 0 {
                text.insertText(f.stringValue, replacementRange: r)
                r.length = (f.stringValue as NSString).length
            }
            guard text.shouldChangeText(in: r, replacementString: nil) else { return }
            text.textStorage!.addAttribute(.link, value: url, range: r)
            text.didChangeText()
        }
    }


}

if CommandLine.arguments.contains("--test") { runSelfTests() }

// One-time carry-over of settings (shortcut, pins, last note…) from earlier identifiers, newest first.
if !UserDefaults.standard.bool(forKey: "migratedSettings") {
    for oldID in ["app.notesfloat.NotesFloat", "local.notesfloat"] {
        for (k, v) in UserDefaults.standard.persistentDomain(forName: oldID) ?? [:] where UserDefaults.standard.object(forKey: k) == nil {
            UserDefaults.standard.set(v, forKey: k)
        }
    }
    UserDefaults.standard.set(true, forKey: "migratedSettings")
}
UserDefaults.standard.register(defaults: ["hkCode": kVK_ANSI_N, "hkMods": controlKey | optionKey, "hkLabel": "⌃⌥N",
                                          "capCode": kVK_ANSI_N, "capMods": controlKey | optionKey | shiftKey, "capLabel": "⌃⌥⇧N"])
let app = App()
var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
    var hk = EventHotKeyID()
    GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                      MemoryLayout<EventHotKeyID>.size, nil, &hk)
    hk.id == HotKey.Kind.capture.rawValue ? app.captureFromHotKey() : app.togglePanel()
    return noErr
}, 1, &spec, nil, nil)
NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.delegate = app
NSApplication.shared.run()
