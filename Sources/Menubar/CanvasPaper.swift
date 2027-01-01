import AppKit

/// The paper, and what the mouse and the keys do on it. A thing changes only in here until the button is let go, so
/// SwiftUI has nothing to do meanwhile.
final class CanvasPaper: NSView, NSTextViewDelegate, NSUserInterfaceValidations {
    private enum Grip { case all, corner(CanvasSheet.Corner), from, to }
    private struct Hold {
        /// The thing before, where the mouse took it, and how far from its grip that was.
        let was: CanvasThing
        let grip: Grip
        let start: CGPoint
        var off = CGSize.zero
        var hasMoved = false
        /// New words, to be typed where the hand lets go.
        var isTyped = false
    }
    private struct Typing {
        let editor: NSTextView
        /// Where the words go, new ones too.
        let thing: CanvasThing
        /// In the paper's units: the middle of the words, or else their top left.
        let place: CGPoint
        let size: CGFloat
        let width: CGFloat
        let isCentered: Bool
        let steps = UndoManager()
    }

    private let canvas: OpenCanvas
    /// The thing in the hand: a line that is drawn, or what is moved or resized.
    private var live: CanvasThing?
    private var hold: Hold?
    /// Where the eraser was last, and what it touched in this stroke.
    private var eraser: CGPoint?
    private var gone: Set<String> = []
    private var writes = false
    private var typing: Typing?
    /// The finished things: painting some hundred of them again with every move would lag.
    private var done: (paper: CGContext, things: [CanvasThing])?

    init(_ canvas: OpenCanvas) {
        self.canvas = canvas
        super.init(frame: .zero)
        canvas.paperView = self
        clipsToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Drawing")
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        canvas.room = size
        fitEditor()
        needsDisplay = true
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: canvas.tool == .select ? .arrow : canvas.tool == .text ? .iBeam : .crosshair)
    }

    /// How many of the paper's units a point is.
    private var unit: CGFloat { 1000 / max(canvas.paper.width, 1) }

    func place(_ event: NSEvent) -> CGPoint {
        let at = convert(event.locationInWindow, from: nil)
        return CGPoint(x: (at.x - canvas.paper.minX) * unit, y: at.y * unit)
    }

    /// The nearest place on the paper, so far from its ends that nothing is cut.
    private func inside(_ place: CGPoint, _ edge: CGFloat = 0) -> CGPoint {
        CGPoint(x: min(max(place.x, edge), 1000 - edge), y: min(max(place.y, edge), canvas.sheet.height - edge))
    }

    func isOver(_ event: NSEvent) -> Bool { canvas.paper.contains(convert(event.locationInWindow, from: nil)) }

    // MARK: - The mouse

    override func mouseDown(with event: NSEvent) {
        let endsText = typing != nil && canvas.tool == .text
        window?.makeFirstResponder(self)
        finish()
        canvas.panel = nil
        guard !endsText, !canvas.isWaiting else { return }
        switch canvas.tool {
        case .pen:
            live = canvas.new(.line)
            live?.points = []
            mouseDragged(with: event)
        case .eraser:
            eraser = place(event)
            mouseDragged(with: event)
        case .text: writes = true
        case .select: take(place(event), clicks: event.clickCount)
        }
    }

    private func take(_ place: CGPoint, clicks: Int) {
        let sheet = canvas.sheet, hit = sheet.thing(at: place, max(16, 14 * unit), where: canvas.mayChange)
        if clicks == 2, let hit, hit.id == canvas.selected { type(into: hit); return }
        if let thing = canvas.selection {
            func far(_ grip: (grip: Grip, place: CGPoint)) -> CGFloat { hypot(grip.place.x - place.x, grip.place.y - place.y) }
            if let near = grips(thing, on: sheet).min(by: { far($0) < far($1) }), far(near) < 12 * unit {
                hold = Hold(was: thing, grip: near.grip, start: place, off: CGSize(width: near.place.x - place.x, height: near.place.y - place.y))
                return
            }
        }
        canvas.select(hit?.id)
        hold = hit.map { Hold(was: $0, grip: .all, start: place) }
    }

    /// A new thing comes from the row of tools, in the hand already.
    func hold(_ thing: CanvasThing, isTyped: Bool, _ event: NSEvent) {
        finish()
        canvas.select(nil)
        canvas.setBusy(true)
        hold = Hold(was: thing, grip: .all, start: inside(place(event)), hasMoved: true, isTyped: isTyped)
        live = canvas.sheet.onPaper(thing)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let place = place(event)
        if hold != nil { move(to: inside(place)) }
        else if let last = eraser {
            // A quick stroke has few events.
            let steps = max(1, Int(hypot(place.x - last.x, place.y - last.y) / 8))
            for step in 1...steps {
                let part = CGFloat(step) / CGFloat(steps)
                rub(CGPoint(x: last.x + (place.x - last.x) * part, y: last.y + (place.y - last.y) * part))
            }
            eraser = place
        } else if live != nil {
            let point = inside(place, canvas.sheet.stroke(live?.wide) / 2)
            guard live?.points?.last != point else { return }
            live?.points?.append(point)
            needsDisplay = true
        }
    }

    private func move(to place: CGPoint) {
        guard let hold else { return }
        let dx = place.x - hold.start.x, dy = place.y - hold.start.y
        guard hold.hasMoved || hypot(dx, dy) >= 4 * unit else { return }
        self.hold?.hasMoved = true
        canvas.setBusy(true)
        let sheet = canvas.sheet, was = hold.was, edge = was.kind == .words ? 0 : sheet.stroke(was.wide) / 2
        let to = inside(CGPoint(x: place.x + hold.off.width, y: place.y + hold.off.height), edge)
        switch hold.grip {
        case .all: live = sheet.onPaper(sheet.moved(was, by: dx, dy))
        case .corner(let corner): live = sheet.onPaper(sheet.sized(was, corner, to: to))
        case .from, .to:
            var arrow = was
            let isFrom = if case .from = hold.grip { true } else { false }, other = isFrom ? was.to : was.from
            let thing = sheet.thing(at: place, 16) { [.box, .circle, .words].contains($0.kind) && .on($0.id) != other }
            let end = thing.map { CanvasThing.End.on($0.id) } ?? .at(CanvasSheet.tenth(to))
            if isFrom { arrow.from = end } else { arrow.to = end }
            live = arrow
        }
        needsDisplay = true
    }

    private func rub(_ place: CGPoint) {
        let sheet = shown
        guard let thing = sheet.thing(at: place, 16, where: { canvas.mayChange($0) && sheet.touches($0, place, 16) }) else { return }
        gone.insert(thing.id)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        let (thing, gone, isNew, isWriting, isTyped) = (live, gone, live?.id == OpenCanvas.new, writes, hold?.isTyped == true)
        letGo()
        if !gone.isEmpty { canvas.remove(gone) }
        if isWriting {
            let place = place(event)
            type(at: CGPoint(x: place.x, y: max(4, place.y - 16 * canvas.k)))
        }
        guard var thing else { return }
        if isNew, thing.kind == .line {
            thing.points = CanvasSheet.thin(thing.points ?? [])
            thing.took = thing.at.map { max(0, canvas.now - $0) }
            canvas.add(thing)
        } else if !isNew { canvas.put(thing) }
        else if isOver(event) { if isTyped { type(at: CGPoint(x: thing.x ?? 0, y: thing.y ?? 0)) } else { canvas.addSelected(thing) } }
    }

    /// Forgets what is in the hand: it belongs to a chat that closes.
    func letGo() {
        (live, hold, eraser, gone, writes) = (nil, nil, nil, [], false)
        canvas.setBusy(false)
        needsDisplay = true
    }

    // MARK: - The keys

    override func keyDown(with event: NSEvent) {
        guard let thing = canvas.selection, !canvas.isWaiting else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 51, 117: canvas.remove([thing.id])
        case 36, 76: type(into: thing)
        case 53: canvas.select(nil)
        default: super.keyDown(with: event)
        }
    }

    /// While something is typed these are the typing's own.
    @objc func undo(_ sender: Any?) { if let typing { typing.steps.undo() } else { canvas.stepBack() } }
    @objc func redo(_ sender: Any?) { if let typing { typing.steps.redo() } else { canvas.stepForward() } }

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)): typing?.steps.canUndo ?? (canvas.canStepBack && !canvas.isWaiting)
        case #selector(redo(_:)): typing?.steps.canRedo ?? (canvas.canStepForward && !canvas.isWaiting)
        default: true
        }
    }

    // MARK: - Typing

    /// Types into a box, a circle, an arrow or words.
    func type(into thing: CanvasThing) {
        guard thing.kind != .line else { return }
        let sheet = canvas.sheet, rect = sheet.rect(thing), isWords = thing.kind == .words
        let middle = thing.kind == .arrow ? sheet.route(thing).mid : CGPoint(x: rect.midX, y: rect.midY)
        type(into: thing, at: isWords ? rect.origin : middle, size: thing.size ?? sheet.text, width: rect.width, isCentered: !isWords)
    }

    /// New words.
    func type(at place: CGPoint) {
        var thing = canvas.new(.words)
        let size = 26 * canvas.k
        (thing.x, thing.y, thing.size) = (CanvasSheet.tenth(place.x), CanvasSheet.tenth(place.y), size)
        type(into: thing, at: place, size: size, width: 0, isCentered: false)
    }

    private func type(into thing: CanvasThing, at place: CGPoint, size: CGFloat, width: CGFloat, isCentered: Bool) {
        finish()
        let editor = CanvasEditor(usingTextLayoutManager: false)
        editor.delegate = self
        editor.isRichText = false
        editor.allowsUndo = true
        editor.inlinePredictionType = .no
        editor.textContainerInset = NSSize(width: 8, height: 4)
        editor.textContainer?.lineFragmentPadding = 0
        // The paper is white in both looks.
        editor.appearance = NSAppearance(named: .aqua)
        editor.backgroundColor = .white
        editor.textColor = thing.color
        editor.insertionPointColor = thing.color
        editor.wantsLayer = true
        editor.layer?.cornerRadius = 9
        editor.layer?.borderWidth = 1
        editor.layer?.borderColor = CanvasThing.Ink.blue.color.cgColor
        editor.setAccessibilityLabel("Words")
        editor.string = thing.words ?? ""
        typing = Typing(editor: editor, thing: thing, place: place, size: size, width: width, isCentered: isCentered)
        canvas.setBusy(true)
        addSubview(editor)
        fitEditor()
        window?.makeFirstResponder(editor)
        editor.selectAll(nil)
        needsDisplay = true
    }

    /// The editor stands where the words will stand, and grows with them.
    private func fitEditor() {
        guard let typing, let layout = typing.editor.layoutManager, let container = typing.editor.textContainer else { return }
        let editor = typing.editor, size = max(typing.size / unit, 9), paper = canvas.paper, style = NSMutableParagraphStyle()
        (style.minimumLineHeight, style.maximumLineHeight) = (size * 28 / 22, size * 28 / 22)
        style.alignment = typing.isCentered ? .center : .natural
        editor.font = .systemFont(ofSize: size)
        editor.defaultParagraphStyle = style
        editor.typingAttributes[.paragraphStyle] = style
        editor.textStorage?.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: (editor.string as NSString).length))

        let widest = editor.string.components(separatedBy: "\n").map { CanvasText.width($0, size) }.max() ?? 0
        let width = min(paper.width - 8, typing.isCentered ? max(150, typing.width / unit + 24) : max(230, widest + 24))
        editor.setFrameSize(NSSize(width: width, height: 0))
        layout.ensureLayout(for: container)
        let height = max(layout.usedRect(for: container).height, style.minimumLineHeight).rounded(.up) + 8
        let x = paper.minX + typing.place.x / unit, y = typing.place.y / unit
        let left = typing.isCentered ? x - width / 2 : x - 8, top = typing.isCentered ? y - height / 2 : y - 4
        editor.frame = NSRect(x: max(paper.minX + 4, min(paper.maxX - width - 4, left)), y: max(4, min(paper.maxY - height - 4, top)), width: width, height: height)
    }

    func textDidChange(_ notification: Notification) { fitEditor() }

    /// The owner pressed something else.
    func textDidEndEditing(_ notification: Notification) { finish() }

    func undoManager(for editor: NSTextView) -> UndoManager? { typing?.steps }

    /// No more than the agent may write.
    func textView(_ editor: NSTextView, shouldChangeTextIn range: NSRange, replacementString text: String?) -> Bool {
        (editor.string as NSString).length - range.length + ((text ?? "") as NSString).length <= CanvasSheet.mostWords
    }

    func textView(_ editor: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)) where NSApp.currentEvent?.modifierFlags.contains(.shift) != true: finish()
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)): editor.insertNewlineIgnoringFieldEditor(nil)
        case #selector(NSResponder.cancelOperation(_:)): finish(keeping: false)
        default: return false
        }
        return true
    }

    /// Puts the typed words on the canvas. Without any there is nothing.
    func finish(keeping: Bool = true) {
        guard let typing else { return }
        self.typing = nil
        let words = typing.editor.string.trimmingCharacters(in: .whitespacesAndNewlines)
        typing.editor.delegate = nil
        if window?.firstResponder === typing.editor { window?.makeFirstResponder(self) }
        typing.editor.removeFromSuperview()
        canvas.setBusy(false)
        needsDisplay = true
        // The agent may have changed the thing meanwhile.
        guard keeping, var thing = typing.thing.id == OpenCanvas.new ? typing.thing : canvas.sheet[typing.thing.id], words != thing.words ?? "" else { return }
        thing.words = words.isEmpty ? nil : words
        if thing.kind == .words { thing = canvas.sheet.onPaper(thing) }
        if typing.thing.id == OpenCanvas.new { canvas.addSelected(thing) }
        else if words.isEmpty, thing.kind == .words { canvas.remove([thing.id]) }
        else { canvas.put(thing) }
    }

    // MARK: - Painting

    /// The canvas with what the mouse does to it now.
    private var shown: CanvasSheet {
        var sheet = canvas.sheet
        if !gone.isEmpty { sheet.remove(gone) }
        guard let live else { return sheet }
        if let index = sheet.things.firstIndex(where: { $0.id == live.id }) { sheet.things[index] = live } else { sheet.things.append(live) }
        return sheet
    }

    override func draw(_ dirty: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let paper = canvas.paper, sheet = shown, moves = Set([live?.id, typing?.thing.id].compactMap { $0 })
        func isMoving(_ thing: CanvasThing) -> Bool {
            moves.contains(thing.id) || [thing.from, thing.to].contains { if case .on(let id) = $0 { moves.contains(id) } else { false } }
        }
        WindowLook.line.setFill()
        bounds.fill()
        func isStill(_ thing: CanvasThing) -> Bool { !isMoving(thing) && !canvas.coming.contains(thing.id) }
        if let still = finished(moves.isEmpty && canvas.coming.isEmpty ? sheet.things : sheet.things.filter(isStill), of: sheet, on: paper) {
            context.saveGState()
            context.translateBy(x: paper.minX, y: paper.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(still, in: CGRect(origin: .zero, size: paper.size))
            context.restoreGState()
        }
        context.saveGState()
        context.clip(to: paper)
        context.translateBy(x: paper.minX, y: 0)
        if !moves.isEmpty {
            var moving = sheet.things.filter(isMoving)
            // Its words are in the editor.
            if let index = moving.firstIndex(where: { $0.id == typing?.thing.id }) { moving[index].words = nil }
            sheet.paint(moving, in: context, width: paper.width)
        }
        if typing == nil, let thing = sheet.things.first(where: { $0.id == canvas.selected }) { mark(thing, on: sheet, in: context) }
        context.restoreGState()
        if sheet.things.isEmpty, typing == nil, !canvas.isWaiting {
            let hint = NSAttributedString(string: "Draw here", attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: WindowLook.rgb(0x9A9AA2)])
            let size = hint.size()
            hint.draw(at: NSPoint(x: paper.midX - size.width / 2, y: paper.midY - size.height / 2))
        }
    }

    private func finished(_ things: [CanvasThing], of sheet: CanvasSheet, on paper: NSRect) -> CGImage? {
        let pixels = convertToBacking(paper).size
        let isSame = done.map { $0.paper.width == Int(pixels.width.rounded()) && $0.paper.height == Int(pixels.height.rounded()) && things.starts(with: $0.things) }
        if isSame != true { done = CanvasSheet.paper(pixels).map { ($0, []) } }
        guard let done else { return nil }
        sheet.paint(Array(things.dropFirst(done.things.count)), in: done.paper, width: pixels.width)
        self.done?.things = things
        return done.paper.makeImage()
    }

    // MARK: - What is selected

    private func grips(_ thing: CanvasThing, on sheet: CanvasSheet) -> [(grip: Grip, place: CGPoint)] {
        guard thing.kind != .arrow else {
            var (from, to) = sheet.ends(thing)
            if thing.form == .elbow, let line = sheet.route(thing).lines.first { (from, to) = (line[0], line[3]) }
            return [(.from, from), (.to, to)]
        }
        let rect = sheet.rect(thing)
        return [(false, false), (true, false), (false, true), (true, true)].map { right, low in
            (.corner((right, low)), CGPoint(x: right ? rect.maxX : rect.minX, y: low ? rect.maxY : rect.minY))
        }
    }

    private func mark(_ thing: CanvasThing, on sheet: CanvasSheet, in context: CGContext) {
        context.setStrokeColor(CanvasThing.Ink.blue.color.cgColor)
        context.setLineWidth(1.5)
        if thing.kind != .arrow {
            let rect = sheet.rect(thing).applying(CGAffineTransform(scaleX: 1 / unit, y: 1 / unit)).insetBy(dx: -5, dy: -5)
            context.setLineDash(phase: 0, lengths: [4, 4])
            context.stroke(rect)
            context.setLineDash(phase: 0, lengths: [])
        }
        context.setFillColor(.white)
        for (_, place) in grips(thing, on: sheet) {
            context.addEllipse(in: CGRect(x: place.x / unit - 6, y: place.y / unit - 6, width: 12, height: 12))
            context.drawPath(using: .fillStroke)
        }
    }
}

/// The words that are typed on the paper.
private final class CanvasEditor: NSTextView {
    /// Escape would open a list of words.
    override func complete(_ sender: Any?) {}
}
