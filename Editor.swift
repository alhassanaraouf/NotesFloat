// Apple Notes-style editing on an NSTextView: lists (auto-start, continue, nest, renumber), headings, inline
// formatting, moving lines. Holds no app state, so the self-test drives it without a window.
// List items carry their marker as text ("\t•\t", "\t3.\t"), the way AppKit's HTML import produces them.
import Cocoa

final class Editor {
    let text: NSTextView
    let body = NSFont.systemFont(ofSize: 14)
    var textColor: () -> NSColor = { .textColor }
    private var renumbering = false
    private var own = false  // an edit of ours is under way
    var undoing: Bool { text.undoManager?.isUndoing == true || text.undoManager?.isRedoing == true }

    private var edited: NSRange?  // covers what changed since the last fixDirections
    private var recount = true  // lines or markers may have changed since the last renumber
    private var withinLine = false  // `intercept` saw that the change about to be made can't do that

    init(_ text: NSTextView) {
        self.text = text
        edited = NSRange(location: 0, length: storage.length)
        NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil) { [weak self] n in
            guard let self, let st = n.object as? NSTextStorage else { return }
            if !withinLine { recount = true }
            withinLine = false
            let new = st.editedRange, old = edited ?? new
            let from = min(old.location, new.location)  // an earlier change may have moved by up to this one's growth
            edited = NSRange(location: from, length: max(NSMaxRange(old) + max(0, st.changeInLength), NSMaxRange(new)) - from)
        }
    }

    var storage: NSTextStorage { text.textStorage! }

    // One undoable edit of our own, caret or selection included; `intercept` leaves these alone.
    @discardableResult
    func put(_ s: NSAttributedString, in r: NSRange, select: NSRange) -> Bool {
        let outer = own
        own = true
        defer { own = outer }
        guard text.shouldChangeText(in: r, replacementString: s.string) else { return false }
        storage.replaceCharacters(in: r, with: s)
        text.setSelectedRange(select)  // before didChangeText, so renumbering shifts it along
        text.didChangeText()
        text.typingAttributes = typing(text.typingAttributes)
        return true
    }

    // MARK: keeping markers whole

    private func para(_ loc: Int) -> NSRange { (text.string as NSString).paragraphRange(for: NSRange(location: loc, length: 0)) }

    // Where the text of the line at `loc` starts: after its marker, if it's a list item.
    private func textStart(_ loc: Int) -> Int { listItem(at: loc).map { $0.para.location + $0.marker } ?? para(loc).location }

    private func font(_ s: NSAttributedString, _ loc: Int) -> NSFont? { loc < s.length ? s.attribute(.font, at: loc, effectiveRange: nil) as? NSFont : nil }
    private func isHeading(_ f: NSFont?) -> Bool { (f?.pointSize ?? 0) >= 15.5 }

    // Every change AppKit is about to make (typing, all delete keys, cut, paste) passes here first. One that would cut
    // into a marker, join lines around one or leave a list line without one is made by `replace` instead: returns true.
    func intercept(_ r: NSRange, _ s: String?) -> Bool {
        withinLine = false
        guard !own, !undoing, let s, !text.hasMarkedText() else { return false }
        let end = NSMaxRange(r), a = para(r.location), b = para(end), start = textStart(r.location)
        if s.isEmpty, r.location == a.location, end == b.location {  // whole lines go, markers and all
            return end == storage.length && r.length > 0 && put(NSAttributedString(), in: r, select: NSRange(location: r.location, length: 0))
        }
        let inList = listItem(at: r.location) != nil
        let joins = a.location != b.location && (inList || listItem(at: end) != nil || font(storage, a.location)?.pointSize != font(storage, b.location)?.pointSize)
        let leaks = !inList && !s.isEmpty && (text.typingAttributes[.paragraphStyle] as? NSParagraphStyle)?.headIndent ?? 0 > 0  // a list's style, past its end
        guard r.location < start || joins || leaks || inList && s.rangeOfCharacter(from: .newlines) != nil || s.range(of: Editor.copiedItem, options: .regularExpression) != nil
        else {
            withinLine = a.location == b.location && s.rangeOfCharacter(from: .newlines) == nil
            return false
        }
        replace(r, with: lines(s, at: r.location))
        return true
    }

    private static let copiedItem = #"(?m)^\t([•◦▪–]|\d+\.)\t"#  // a list item copied as plain text

    // Plain text as lines to insert at `loc`: copied items stay items, and other new lines in a list become items of it.
    private func lines(_ s: String, at loc: Int) -> NSAttributedString {
        var attrs = typing(text.typingAttributes)
        let li = listItem(at: loc), base = li.flatMap { storage.attribute(.paragraphStyle, at: $0.para.location, effectiveRange: nil) as? NSParagraphStyle }
        let plain = base ?? attrs[.paragraphStyle] as? NSParagraphStyle ?? Notes.paragraph
        let out = NSMutableAttributedString()
        for (i, line) in s.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: CharacterSet(charactersIn: "\n\r\u{2029}")).enumerated() {
            if i > 0 { out.append(NSAttributedString(string: "\n", attributes: attrs)) }
            attrs[.paragraphStyle] = plain
            var line = line
            if line.range(of: Editor.copiedItem, options: .regularExpression) != nil {
                let mark = line.dropFirst().first!, depth = mark == "◦" ? 2 : mark == "▪" ? 3 : 1
                let ps = plain.mutableCopy() as! NSMutableParagraphStyle
                Editor.indent(ps, (1...depth).map { Editor.listLevel(mark == "–" ? Notes.dashed : mark.isNumber ? Notes.numbered : .disc, depth: $0) })
                attrs[.paragraphStyle] = ps
                if isHeading(attrs[.font] as? NSFont) { attrs[.font] = body }
            } else if i > 0, let li {
                line = "\t\(li.list.marker(forItemNumber: 1))\t" + line  // renumber() counts it
            }
            out.append(NSAttributedString(string: line, attributes: attrs))
        }
        return out
    }

    // Replaces `r` with `new`, keeping markers whole. The line `r` starts in stays what it is (list item, heading, body):
    // text joining it, from `new` or from the line `r` ends in, loses its own marker and block style.
    func replace(_ r: NSRange, with new: NSAttributedString) {
        let all = r.length > 0 && r.length == storage.length && text.selectedRange() == r  // ⌘A: the first marker goes too
        let p = para(r.location), start = all ? 0 : textStart(r.location)
        var from = max(r.location, start)
        let to = r.length == 0 ? from : max(from, NSMaxRange(r), textStart(NSMaxRange(r)))
        let tail = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: NSRange(location: to, length: NSMaxRange(para(to)) - to)))
        let out = NSMutableAttributedString(attributedString: new), ns = new.string as NSString
        let first = ns.paragraphRange(for: NSRange(location: 0, length: 0)), last = ns.paragraphRange(for: NSRange(location: ns.length, length: 0))
        let style = { (s: NSAttributedString, loc: Int) in loc < s.length ? s.attribute(.paragraphStyle, at: loc, effectiveRange: nil) as? NSParagraphStyle : nil }
        let inList = !all && listItem(at: r.location) != nil
        let line = (style(storage, p.location) ?? text.typingAttributes[.paragraphStyle] as? NSParagraphStyle ?? Notes.paragraph).mutableCopy() as! NSMutableParagraphStyle
        if !inList { Editor.indent(line, []) }
        let newItem = style(new, 0)?.textLists.isEmpty == false && Notes.markerLength(ns, first) > 0
        let lead = from > start ? font(storage, start) : inList ? body : nil  // the font that decides what the line is; nil: what comes first
        var end = (style: line as NSParagraphStyle, font: lead ?? font(new, 0))  // what the tail joins
        if newItem && from == start {  // pasted items replace an empty start of line, marker included
            from = all ? 0 : p.location
            end = (style(new, 0)!, body)
        } else {
            if newItem { out.deleteCharacters(in: NSRange(location: 0, length: Notes.markerLength(ns, first))) }
            join(out, NSRange(location: 0, length: first.length - (ns.length - out.length)), line, lead)
        }
        if NSMaxRange(first) < ns.length || ns.length > 0 && last.length == 0 {  // `new` has several lines: the tail joins its last one
            let plain = line.mutableCopy() as! NSMutableParagraphStyle
            Editor.indent(plain, [])
            end = last.length > 0 ? (style(new, last.location) ?? plain, font(new, last.location)) : (plain, font(new, ns.length - 1))
        }
        join(tail, NSRange(location: 0, length: tail.length), end.style, end.font)
        let caret = NSRange(location: from + out.length, length: 0)
        out.append(tail)
        put(out, in: NSRange(location: from, length: to + tail.length - from), select: caret)
    }

    // Makes `r` of `s` part of a line: its paragraph style, and heading-sized text only if the line is a heading.
    private func join(_ s: NSMutableAttributedString, _ r: NSRange, _ style: NSParagraphStyle, _ line: NSFont?) {
        s.addAttribute(.paragraphStyle, value: style, range: r)
        guard let line else { return }
        s.enumerateAttribute(.font, in: r) { v, sub, _ in
            guard let f = v as? NSFont, !f.isFixedPitch, isHeading(f) || isHeading(line), f.pointSize != line.pointSize else { return }
            let to = NSFont.systemFont(ofSize: isHeading(line) ? line.pointSize : body.pointSize, weight: isHeading(line) ? .bold : .regular)
            let italic = NSFontManager.shared.traits(of: f).contains(.italicFontMask)
            s.addAttribute(.font, value: italic ? NSFontManager.shared.convert(to, toHaveTrait: .italicFontMask) : to, range: sub)
        }
    }

    // The caret and the ends of a selection never rest inside a marker.
    func selection(_ old: NSRange, _ new: NSRange) -> NSRange {
        var a = new.location, z = NSMaxRange(new)
        guard z <= storage.length, new.length < storage.length || new.length == 0 else { return new }
        let p = para(a).location, start = textStart(a)
        if new.length == 0 || z < start { return NSRange(location: max(a, start), length: 0) }
        if a < start {
            if a == start - 1, old.location == start { a = p > 0 ? p - 1 : start }  // ⇧← goes on to the line above
            else if a > p || z == NSMaxRange(old) { a = start }  // but whole lines (triple-click) keep theirs
        }
        let q = para(z).location
        if z > q, z < textStart(z) { z = z > NSMaxRange(old) ? textStart(z) : q }
        return NSRange(location: a, length: max(0, z - a))
    }

    // Typing attributes for the caret: an empty last line has no marker, so it can't inherit the list above it.
    func typing(_ attrs: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        guard let old = attrs[.paragraphStyle] as? NSParagraphStyle, old.headIndent > 0 || !old.textLists.isEmpty,
              listItem(at: min(text.selectedRange().location, storage.length)) == nil else { return attrs }
        let ps = old.mutableCopy() as! NSMutableParagraphStyle
        Editor.indent(ps, [])
        return attrs.merging([.paragraphStyle: ps]) { $1 }
    }

    // MARK: lists

    // List paragraph at `loc`: its range, its marker length, and its innermost list.
    func listItem(at loc: Int) -> (para: NSRange, marker: Int, list: NSTextList)? {
        let ns = text.string as NSString
        let p = ns.paragraphRange(for: NSRange(location: loc, length: 0))
        guard p.location < storage.length,
              let l = (storage.attribute(.paragraphStyle, at: p.location, effectiveRange: nil) as? NSParagraphStyle)?.textLists.last
        else { return nil }
        return (p, Notes.markerLength(ns, p), l)
    }

    // Same geometry and bullets as AppKit's HTML import (36pt per level; • ◦ ▪), so typed and loaded lists match.
    static func indent(_ ps: NSMutableParagraphStyle, _ lists: [NSTextList]) {
        let d = CGFloat(lists.count)
        ps.textLists = lists
        ps.firstLineHeadIndent = 0
        ps.headIndent = 36 * d
        ps.tabStops = d == 0 ? NSParagraphStyle.default.tabStops
            : [NSTextTab(textAlignment: .left, location: 36 * d - 25), NSTextTab(textAlignment: .natural, location: 36 * d)]  // as AppKit's import: keeps the gap in RTL
    }

    static func listLevel(_ fmt: NSTextList.MarkerFormat, depth: Int) -> NSTextList {
        let bullets: [NSTextList.MarkerFormat] = [.disc, .circle, .square]
        return NSTextList(markerFormat: bullets.contains(fmt) ? bullets[(depth - 1) % 3] : fmt == .decimal ? Notes.numbered : fmt, options: 0)
    }

    // MARK: Markdown shortcuts

    enum Block { case list(NSTextList.MarkerFormat), heading(CGFloat) }

    // A Markdown line prefix typed at the start of a line, completed by the space being typed:
    // "- " "* " "1. " start lists; "# " "## " "### " make Title, Heading, Subheading.
    func blockTrigger(_ r: NSRange, _ s: String?) -> (prefix: NSRange, block: Block)? {
        guard s == " ", r.length == 0 else { return nil }
        let ns = text.string as NSString
        let p = ns.paragraphRange(for: r)
        let typed = ns.substring(with: NSRange(location: p.location, length: r.location - p.location))
        let blocks: [String: Block] = ["-": .list(.hyphen), "*": .list(.disc), "•": .list(.disc), "1.": .list(.decimal), "1)": .list(.decimal),
                                       "#": .heading(24), "##": .heading(20), "###": .heading(16)]
        guard let b = blocks[typed], listItem(at: r.location) == nil else { return nil }
        return (NSRange(location: p.location, length: (typed as NSString).length), b)
    }

    func startBlock(replacing prefix: NSRange, _ b: Block) {
        guard text.shouldChangeText(in: prefix, replacementString: "") else { return }
        storage.replaceCharacters(in: prefix, with: "")
        text.didChangeText()
        text.setSelectedRange(NSRange(location: prefix.location, length: 0))
        switch b {
        case .list(let f): list(f)
        case .heading(let size): block(size, bold: true)
        }
    }

    static let inlineTriggers: Set<String> = ["*", "_", "~", "`", ")"]
    private static let lead = #"(?:^|(?<=[\s(\[{"'“‘]))"#  // a marker opens only at a word boundary (keeps snake_case, 2*3*4)
    private static let inlineRules: [(kind: String, re: NSRegularExpression)] = [
        ("link", #"\[([^\]\n]+)\]\(((?:https?://|mailto:)[^\s)]+)\)$"#),
        ("bold", lead + #"\*\*(?=\S)([^*\n]+?)(?<=\S)\*\*$"#),
        ("bold", lead + #"__(?=\S)([^_\n]+?)(?<=\S)__$"#),
        ("strike", lead + #"~~(?=\S)([^~\n]+?)(?<=\S)~~$"#),
        ("code", #"`([^`\n]+)`$"#),
        ("italic", lead + #"\*(?=[^\s*])([^*\n]+?)(?<=[^\s*])\*$"#),
        ("italic", lead + #"_(?=[^\s_])([^_\n]+?)(?<=[^\s_])_$"#),
    ].map { ($0.0, try! NSRegularExpression(pattern: $0.1)) }

    // Right after a closing marker is typed: **bold**, _italic_, ~~strike~~, `code`, [text](url) become formatting
    // and the markers go. Its own undo step, so ⌘Z brings back the literal Markdown. Literal inside code.
    @discardableResult
    func inlineShortcut() -> Bool {
        let caret = text.selectedRange()
        guard caret.length == 0, caret.location > 0 else { return false }
        let ns = text.string as NSString
        let p = ns.paragraphRange(for: NSRange(location: caret.location - 1, length: 0))
        let start = p.location + Notes.markerLength(ns, p)
        guard caret.location > start, !((storage.attribute(.font, at: caret.location - 1, effectiveRange: nil) as? NSFont)?.isFixedPitch ?? false)
        else { return false }
        let before = ns.substring(with: NSRange(location: start, length: caret.location - start))
        for rule in Editor.inlineRules {
            guard let m = rule.re.firstMatch(in: before, range: NSRange(location: 0, length: (before as NSString).length)) else { continue }
            let opened = (before as NSString).substring(to: m.range.location).filter { $0 == "`" }.count
            if rule.kind != "code", opened % 2 == 1 { continue }  // inside an unclosed `code span`: stay literal
            let whole = NSRange(location: start + m.range.location, length: m.range.length)
            let content = (before as NSString).substring(with: m.range(at: 1))
            let plain = storage.attributes(at: start + m.range(at: 1).location, effectiveRange: nil)
            var attrs = plain
            let font = attrs[.font] as? NSFont ?? body
            switch rule.kind {
            case "bold": attrs[.font] = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
            case "italic": attrs[.font] = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            case "strike": attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            case "code": attrs[.font] = NSFont.monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular)
            default: attrs[.link] = URL(string: (before as NSString).substring(with: m.range(at: 2)))
            }
            guard text.shouldChangeText(in: whole, replacementString: content) else { return false }
            storage.replaceCharacters(in: whole, with: NSAttributedString(string: content, attributes: attrs))
            text.didChangeText()
            text.setSelectedRange(NSRange(location: whole.location + (content as NSString).length, length: 0))
            text.typingAttributes = plain  // keep typing unformatted after the span
            return true
        }
        return false
    }

    // ``` (optionally with a language, like ```swift) then ↩ turns the line into a Monostyled paragraph.
    func codeFence(_ sel: Selector, _ sr: NSRange) -> Bool {
        guard sel == #selector(NSResponder.insertNewline(_:)) else { return false }
        let ns = text.string as NSString
        let p = ns.paragraphRange(for: sr)
        let line = ns.substring(with: p).trimmingCharacters(in: .newlines)
        guard line.range(of: #"^```[A-Za-z0-9+#-]*$"#, options: .regularExpression) != nil else { return false }
        let lineRange = NSRange(location: p.location, length: (line as NSString).length)
        guard text.shouldChangeText(in: lineRange, replacementString: "") else { return false }
        storage.replaceCharacters(in: lineRange, with: "")
        text.didChangeText()
        text.setSelectedRange(NSRange(location: p.location, length: 0))
        block(13, bold: false, mono: true)
        return true
    }

    // Toggles a list on the selected paragraphs (off if the first one already has this kind).
    func list(_ kind: NSTextList.MarkerFormat) {
        let fmt = kind == .decimal ? Notes.numbered : kind == .hyphen ? Notes.dashed : kind  // "1." and "–" like Apple Notes
        let pr = (text.string as NSString).paragraphRange(for: text.selectedRange())
        let old = storage.attributedSubstring(from: pr)
        let firstStyle = (pr.location < storage.length ? storage.attribute(.paragraphStyle, at: pr.location, effectiveRange: nil)
                                                       : text.typingAttributes[.paragraphStyle]) as? NSParagraphStyle
        let off = firstStyle?.textLists.first?.markerFormat == fmt
        let newList = NSTextList(markerFormat: fmt, options: 0)
        var paras: [NSRange] = []
        (old.string as NSString).enumerateSubstrings(in: NSRange(location: 0, length: old.length),
                                                     options: [.byParagraphs, .substringNotRequired]) { _, _, e, _ in paras.append(e) }
        if paras.isEmpty { paras = [NSRange(location: 0, length: 0)] }
        let out = NSMutableAttributedString()
        for (i, e) in paras.enumerated() {
            let attrs = e.length > 0 ? old.attributes(at: e.location, effectiveRange: nil) : text.typingAttributes
            let ps = (attrs[.paragraphStyle] as? NSParagraphStyle ?? Notes.paragraph).mutableCopy() as! NSMutableParagraphStyle
            let c = old.attributedSubstring(from: e).mutableCopy() as! NSMutableAttributedString
            if !ps.textLists.isEmpty {
                c.deleteCharacters(in: NSRange(location: 0, length: Notes.markerLength(c.string as NSString, NSRange(location: 0, length: c.length))))
            }
            if off {
                Editor.indent(ps, [])
            } else {
                Editor.indent(ps, [newList])
                c.insert(NSAttributedString(string: "\t\(newList.marker(forItemNumber: i + 1))\t", attributes: attrs), at: 0)
            }
            join(c, NSRange(location: 0, length: c.length), ps, off ? nil : body)  // Apple Notes has no headings in lists
            out.append(c)
        }
        let sel = text.selectedRange(), toEnd = old.length - (sel.location - pr.location)
        let end = out.length - (out.string.hasSuffix("\n") ? 1 : 0)
        put(out, in: pr, select: NSRange(location: pr.location + (sel.length > 0 ? end : min(end, max(0, out.length - toEnd))), length: 0))
    }

    // Tab / ⇧Tab anywhere in a list item, or over several, changes their nesting, like Apple Notes. False if none is selected.
    func nest(deeper: Bool) -> Bool {
        let sel = text.selectedRange(), pr = (text.string as NSString).paragraphRange(for: sel), out = NSMutableAttributedString()
        var start = sel.location, end = NSMaxRange(sel), found = false
        (text.string as NSString).enumerateSubstrings(in: pr, options: [.byParagraphs, .substringNotRequired]) { [self] _, _, e, _ in
            let item = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: e))
            defer { out.append(item) }
            guard let li = listItem(at: e.location) else { return }
            found = true
            let ps = (storage.attribute(.paragraphStyle, at: e.location, effectiveRange: nil) as! NSParagraphStyle).mutableCopy() as! NSMutableParagraphStyle
            var lists = ps.textLists
            guard deeper ? lists.count < 6 : lists.count > 1 else { return }
            if deeper { lists.append(Editor.listLevel(li.list.markerFormat, depth: lists.count + 1)) } else { lists.removeLast() }
            Editor.indent(ps, lists)
            let marker = "\t\(lists.last!.marker(forItemNumber: 1))\t"
            item.replaceCharacters(in: NSRange(location: 0, length: li.marker), with: marker)
            item.addAttribute(.paragraphStyle, value: ps, range: NSRange(location: 0, length: item.length))
            let longer = (marker as NSString).length - li.marker
            if e.location < sel.location { start += longer }
            end += longer
        }
        if found { put(out, in: pr, select: NSRange(location: start, length: end - start)) }
        return found
    }

    // Direction follows each paragraph's first letter (see Notes.setDirections); re-check the changed ones (undo and
    // pasting change lines away from the caret).
    // Attribute-only and display-only, so it skips undo registration.
    func fixDirections() {
        guard let r = edited else { return }
        let from = min(r.location, storage.length), to = min(NSMaxRange(r) + 1, storage.length)  // + 1: a line may now start right after it
        Notes.setDirections(storage, in: NSRange(location: from, length: to - from))
        edited = nil  // after it, as it edits attributes itself
    }

    // Numbers are text, so recount every numbered list after an edit: moving, adding or deleting items keeps 1, 2, 3.
    func renumber() {
        guard recount, !renumbering, !undoing else { return }  // our own edits re-trigger textDidChange
        renumbering = true
        defer { renumbering = false; recount = false }
        let fixes = Notes.numberFixes(storage)
        guard !fixes.isEmpty else { return }
        var sel = text.selectedRange()
        for f in fixes.reversed() {
            let longer = (f.marker as NSString).length - f.range.length
            if f.range.location < sel.location { sel.location += longer } else if f.range.location < NSMaxRange(sel) { sel.length += longer }
            put(NSAttributedString(string: f.marker, attributes: storage.attributes(at: f.range.location, effectiveRange: nil)), in: f.range, select: sel)
        }
    }

    // ↩ continues a list; ↩ on an empty item or a backward delete right after the marker moves it out a level, and at the
    // first level ends it; Tab / ⇧Tab nest; ← right after the marker goes to the line above;
    // ↩ at the end of a heading starts a Body line. Returns whether the command was handled.
    func command(_ sel: Selector) -> Bool {
        let sr = text.selectedRange()
        switch sel {
        case #selector(NSResponder.insertTab(_:)): if nest(deeper: true) { return true }
        case #selector(NSResponder.insertBacktab(_:)): if nest(deeper: false) { return true }
        default: break
        }
        let newline = sel == #selector(NSResponder.insertNewline(_:)) || sel == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))
        guard sr.length == 0 else { return newline && intercept(sr, "\n") }
        guard let li = listItem(at: sr.location) else { return codeFence(sel, sr) || headingReturn(sel, sr) }
        let ns = text.string as NSString, start = li.para.location + li.marker
        let content = ns.substring(with: NSRange(location: start, length: li.para.length - li.marker))
            .trimmingCharacters(in: .newlines)
        if newline { return content.isEmpty ? outdent(li) : intercept(sr, "\n") }
        let decomposing = sel == #selector(NSResponder.deleteBackwardByDecomposingPreviousCharacter(_:))
        switch sel {
        case #selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.deleteBackwardByDecomposingPreviousCharacter(_:)):
            if sr.location == start { return outdent(li) }
            // Deleting an item's only character ourselves: on the note's last line, AppKit's own list handling drops the
            // marker and keeps the character.
            let last = ns.rangeOfComposedCharacterSequence(at: sr.location - 1), c = ns.substring(with: last)
            guard c == content, !decomposing || last.length == 1 else { return false }
            let left = decomposing ? String(String.UnicodeScalarView(c.decomposedStringWithCanonicalMapping.unicodeScalars.dropLast())) : ""  // ⌃⌫: é → e
            return put(NSAttributedString(string: left, attributes: storage.attributes(at: last.location, effectiveRange: nil)), in: last,
                       select: NSRange(location: last.location + (left as NSString).length, length: 0))
        case #selector(NSResponder.deleteWordBackward(_:)), #selector(NSResponder.deleteToBeginningOfLine(_:)), #selector(NSResponder.deleteToBeginningOfParagraph(_:)):
            return sr.location == start && outdent(li)
        case #selector(NSResponder.transpose(_:)):
            return sr.location == start || (content as NSString).length < 2  // would swap with the marker
        case #selector(NSResponder.moveLeft(_:)), #selector(NSResponder.moveWordLeft(_:)), #selector(NSResponder.moveRight(_:)), #selector(NSResponder.moveWordRight(_:)),
             #selector(NSResponder.moveBackward(_:)), #selector(NSResponder.moveWordBackward(_:)):
            let forward = [#selector(NSResponder.moveRight(_:)), #selector(NSResponder.moveWordRight(_:))].contains(sel)
            let back = sel == #selector(NSResponder.moveBackward(_:)) || sel == #selector(NSResponder.moveWordBackward(_:)) || forward == Notes.isRTL(content)
            guard back, sr.location == start else { return false }
            if li.para.location > 0 { text.setSelectedRange(NSRange(location: li.para.location - 1, length: 0)) }
            return true
        default:
            return false
        }
    }

    private func outdent(_ li: (para: NSRange, marker: Int, list: NSTextList)) -> Bool {
        let ps = storage.attribute(.paragraphStyle, at: li.para.location, effectiveRange: nil) as? NSParagraphStyle
        if ps?.textLists.count ?? 0 > 1 { return nest(deeper: false) }
        list(li.list.markerFormat)
        return true
    }

    func headingReturn(_ sel: Selector, _ sr: NSRange) -> Bool {
        guard sel == #selector(NSResponder.insertNewline(_:)) else { return false }
        let ns = text.string as NSString
        let p = ns.paragraphRange(for: sr)
        let end = NSMaxRange(p) - (ns.substring(with: p).hasSuffix("\n") ? 1 : 0)
        guard sr.location == end, p.length > 0, p.location < ns.length,
              let f = storage.attribute(.font, at: p.location, effectiveRange: nil) as? NSFont,
              f.pointSize >= 15.5, !f.isFixedPitch else { return false }
        let bodyAttrs: [NSAttributedString.Key: Any] = [.font: body, .foregroundColor: textColor(), .paragraphStyle: Notes.paragraph]
        text.insertText("\n", replacementRange: sr)  // terminates the heading paragraph
        let next = NSRange(location: sr.location + 1, length: 1)  // the old newline now ends the new empty line
        let now = text.string as NSString
        if NSMaxRange(next) <= now.length, now.character(at: next.location) == 10, text.shouldChangeText(in: next, replacementString: nil) {
            storage.setAttributes(bodyAttrs, range: next)
            text.didChangeText()
        }
        text.typingAttributes = bodyAttrs
        return true
    }

    func moveLine(up: Bool) {
        let ns = text.string as NSString
        let cur = ns.paragraphRange(for: text.selectedRange())
        if up ? cur.location == 0 : NSMaxRange(cur) >= ns.length { return }
        let other = ns.paragraphRange(for: NSRange(location: up ? cur.location - 1 : NSMaxRange(cur), length: 0))
        let (first, second) = up ? (other, cur) : (cur, other)
        let a = storage.attributedSubstring(from: first).mutableCopy() as! NSMutableAttributedString
        let b = storage.attributedSubstring(from: second).mutableCopy() as! NSMutableAttributedString
        if !b.string.hasSuffix("\n") {  // last line has no newline: move it over
            b.append(a.attributedSubstring(from: NSRange(location: a.length - 1, length: 1)))
            a.deleteCharacters(in: NSRange(location: a.length - 1, length: 1))
            if b.length == 1 { b.addAttribute(.paragraphStyle, value: Notes.paragraph, range: NSRange(location: 0, length: 1)) }  // an empty line, not one of a's list
        }
        let whole = NSUnionRange(first, second)
        let offset = text.selectedRange().location - cur.location
        let out = NSMutableAttributedString(attributedString: b)
        out.append(a)
        put(out, in: whole, select: NSRange(location: (up ? first.location : first.location + b.length) + offset, length: 0))
        renumber()
    }

    // MARK: inline and block formatting

    func trait(_ t: NSFontTraitMask) {
        let fm = NSFontManager.shared, r = text.selectedRange()
        let now = (r.length > 0 ? storage.attribute(.font, at: r.location, effectiveRange: nil) : text.typingAttributes[.font]) as? NSFont ?? body
        let add = !fm.traits(of: now).contains(t)
        let conv = { (f: NSFont) in add ? fm.convert(f, toHaveTrait: t) : fm.convert(f, toNotHaveTrait: t) }
        if r.length == 0 { text.typingAttributes[.font] = conv(now); return }
        guard text.shouldChangeText(in: r, replacementString: nil) else { return }
        storage.enumerateAttribute(.font, in: r) { v, sub, _ in self.storage.addAttribute(.font, value: conv(v as? NSFont ?? self.body), range: sub) }
        text.didChangeText()
    }

    func toggle(_ key: NSAttributedString.Key) {
        let r = text.selectedRange()
        let now = (r.length > 0 ? storage.attribute(key, at: r.location, effectiveRange: nil) : text.typingAttributes[key]) as? Int ?? 0
        let v = now == 0 ? NSUnderlineStyle.single.rawValue : 0
        if r.length == 0 { text.typingAttributes[key] = v; return }
        guard text.shouldChangeText(in: r, replacementString: nil) else { return }
        storage.addAttribute(key, value: v, range: r)
        text.didChangeText()
    }

    func block(_ size: CGFloat, bold: Bool, mono: Bool = false) {
        let font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular) : NSFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)
        text.typingAttributes[.font] = font
        let r = (text.string as NSString).paragraphRange(for: text.selectedRange())
        guard r.length > 0, text.shouldChangeText(in: r, replacementString: nil) else { return }
        storage.addAttribute(.font, value: font, range: r)
        text.didChangeText()
    }
}
