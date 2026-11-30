import AppKit
import SillCore
import SillInput
import SillNvim
import SillRender
import TrimDiagram

/// Shows nvim's grids where multigrid places them, and sends nvim keys and mouse clicks.
///
/// The view is backed by a `CAMetalLayer` that a render thread draws into (`RenderLoop`); the main thread only hands
/// it frames. Nothing here waits on nvim: screens are handed in, and input is queued.
@MainActor
package final class EditorView: NSView {
    package private(set) var screen = Screen()
    private let channel: NvimChannel
    /// The grid's font and cell size, as the settings (and ⌘+, ⌘-) have them now.
    package var metrics: CellMetrics { EditorFont.metrics }
    /// Called with the new size in cells when the view is resized.
    package var onResize: ((_ cols: Int, _ rows: Int) -> Void)?
    /// Called when the editor takes the keyboard back (a click on it).
    package var onFocus: (() -> Void)?
    /// Called for every key the editor gets, before nvim does.
    package var onKey: (() -> Void)?
    /// Sees keys before nvim, after `onKey`; true when it took the key (a tool view whose window is current).
    package var keyInterceptor: ((NSEvent) -> Bool)?
    /// Grids not to draw: those under a terminal pane.
    package var coveredGrids: Set<Int> = [] {
        didSet { if coveredGrids != oldValue { submit() } }
    }

    /// Windows cover what is under them (see `Frame.windowsCover`).
    package var windowsCover = false {
        didSet { if windowsCover != oldValue { submit() } }
    }

    private let metalLayer = CAMetalLayer()
    package private(set) var loop: RenderLoop?
    /// Tags the frames handed to the render loop, so a measurement can tell which screen reached the display.
    package private(set) var frameTag: UInt64 = 0

    package init(channel: NvimChannel) {
        self.channel = channel
        super.init(frame: NSRect(x: 0, y: 0, width: 1100, height: 700))
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        metalLayer.isOpaque = true
        startRenderer(scale: NSScreen.main?.backingScaleFactor ?? 2)
    }

    override package func makeBackingLayer() -> CALayer { metalLayer }

    @available(*, unavailable)
    package required init?(coder _: NSCoder) { fatalError("not used") }

    override package var isFlipped: Bool { true }
    override package var acceptsFirstResponder: Bool { true }

    package var gridSize: (cols: Int, rows: Int) {
        (max(Int(bounds.width / metrics.width), 1), max(Int(bounds.height / metrics.height), 1))
    }

    package func show(_ screen: Screen) {
        startScrolls(from: self.screen, to: screen)
        let before = (self.screen.cursorGrid, self.screen.cursorRow)
        var incoming = screen
        incoming.externalSlotWin = externalSlotWin
        self.screen = incoming
        if incoming.externalGrid != nil {
            clampExternal()
            followExternalCursor(moved: before != (incoming.cursorGrid, incoming.cursorRow))
        } else {
            externalTop = 0
        }
        submit()
    }

    /// The window (nvim's handle) a document shown whole stands in for, told by the runtime.
    private var externalSlotWin: Int?

    package func setExternalSlot(_ win: Int) {
        externalSlotWin = win > 0 ? win : nil
        screen.externalSlotWin = externalSlotWin
        submit()
    }

    // MARK: A document shown whole

    /// How many rows down the part of a tall window (a walkthrough, drawn whole in a window of its own) that is shown
    /// starts,
    /// not whole. It is Trim's: nvim never scrolls such a window, so the cursor is where it is whatever is shown.
    private var externalTop = 0.0
    /// When a key was last pressed and when what is shown was last moved on purpose: the cursor brings what is shown to
    /// it only
    /// for a key pressed after the last scroll (a screen update that is late with the cursor of an earlier key must not
    /// undo it).
    private var lastKeyAt = 0.0
    private var lastScrollAt = 0.0
    package var viewportTop: Double { externalTop }

    /// The rows an external window's grid has past what is shown.
    private var externalRange: ClosedRange<Double>? {
        guard let grid = screen.externalGrid, let buffer = screen.grids[grid], let placement = screen.placements[grid]
        else { return nil }
        return 0 ... max(Double(buffer.rows - placement.height), 0)
    }

    /// Moves what is shown by `rows`, held to the document.
    private func scrollExternal(by rows: Double) {
        guard let range = externalRange else { return }
        externalTop = min(max(externalTop + rows, range.lowerBound), range.upperBound)
        lastScrollAt = CACurrentMediaTime()
        submit()
    }

    private func clampExternal() {
        guard let range = externalRange else { return }
        externalTop = min(max(externalTop, range.lowerBound), range.upperBound)
    }

    /// The keys that scroll, or work from the top, middle or bottom of what is shown, for a window that is shown whole:
    /// `name`
    /// is the key as nvim writes it, `count` how many. The cursor goes to where the key says, or what is shown comes to
    /// it.
    package func viewKey(_ spec: String) {
        guard let grid = screen.externalGrid, let placement = screen.placements[grid],
              externalRange != nil else { return }
        let parts = spec.split(separator: ":")
        guard let name = parts.first.map(String.init) else { return }
        let count = max(Double(parts.last.flatMap { Int($0) } ?? 1), 1)
        let height = Double(placement.height)
        let row = Double(screen.cursorRow)
        let half = max((height / 2).rounded(.down), 1), page = max(height - 2, 1)
        func goto(_ target: Double, after: Bool = false) {
            let channel = channel
            Task {
                _ = try? await channel.lua(
                    "require('trim.walk').goto_row(...)", args: [.int(Int64(max(target, 0))), .bool(after)]
                )
            }
        }
        switch name {
        case "<C-D>": scrollExternal(by: half * count); goto(row + half * count, after: true)
        case "<C-U>": scrollExternal(by: -half * count); goto(row - half * count, after: true)
        case "<C-F>": scrollExternal(by: page * count); goto(row + page * count, after: true)
        case "<C-B>": scrollExternal(by: -page * count); goto(row - page * count, after: true)
        case "<C-E>": scrollExternal(by: count)
        case "<C-Y>": scrollExternal(by: -count)
        case "H": goto(externalTop.rounded(.up), after: true)
        case "M": goto(externalTop + (height / 2).rounded(.down))
        case "L": goto(externalTop + height - 1)
        case "zt", "z<CR>": externalTop = row; clampExternal(); lastScrollAt = CACurrentMediaTime()
        case "zz",
             "z.": externalTop = row - (height / 2).rounded(.down); clampExternal(); lastScrollAt = CACurrentMediaTime()
        case "zb", "z-": externalTop = row - height + 1; clampExternal(); lastScrollAt = CACurrentMediaTime()
        default: break
        }
        submit()
    }

    /// When the cursor has moved (a key) to a row that is not shown, what is shown goes to it, with a few rows of room.
    private func followExternalCursor(moved: Bool) {
        // Not for the cursor's own move that a scroll key asked for, nor a late update from before the scroll.
        let settled = CACurrentMediaTime() - lastScrollAt > 0.3 || lastKeyAt > lastScrollAt
        guard moved, settled, let grid = screen.externalGrid, screen.cursorGrid == grid,
              let placement = screen.placements[grid], let range = externalRange else { return }
        let row = Double(screen.cursorRow), height = Double(placement.height)
        let room = min(4.0, height / 4)
        if row < externalTop + room {
            externalTop = min(max(row - room, range.lowerBound), range.upperBound)
        } else if row > externalTop + height - room - 1 {
            externalTop = min(max(row - height + room + 1, range.lowerBound), range.upperBound)
        }
    }

    // MARK: Smooth scrolling

    /// How long a slide takes. nvim has already moved; this only shows the move.
    package static let scrollDuration: CFTimeInterval = ScrollSlide.duration
    private struct Slide {
        var previous: GridBuffer
        var motion: ScrollSlide
        /// A slide the finger holds (pixel scrolling): how far along it is comes from where the text is, not the clock.
        var heldByFinger = false
    }

    /// Scrolling by the pixel with a trackpad: the text follows the finger, nvim a line ahead. Off, a trackpad scrolls
    /// by
    /// lines that slide.
    package var pixelScrolling = false
    /// How many wheel steps one step of a mouse wheel is sent as (nvim's `mousescroll` is one line a step; its default
    /// is 3).
    package var wheelLinesPerStep = 1
    private var pixel = PixelScroll()
    /// The window a gesture scrolls, and how many lines nvim has reported scrolling it since the gesture began.
    private var pixelGrid: Int?
    private var pixelReported = 0
    /// The rows nvim's last scroll in this gesture moved: a line with a card under it is many.
    private var pixelLastStep = 1
    private var pixelSettle: DispatchWorkItem?
    /// How long after the last scroll event the text is let settle where nvim is.
    package static let pixelSettleDelay: TimeInterval = 0.09

    /// A scroll that comes while a window is still sliding goes on from where the window is drawn, to the new place,
    /// instead of starting over from the rows it had before (which jumps the window back, and steps line by line when
    /// scrolling is fast). Off, a slide always starts from the rows as they were.
    package var chainsScrolls = false

    private var slides: [Int: Slide] = [:]
    private var seenScrolls: [Int: Int] = [:]
    private var slideLink: CADisplayLink?
    /// Off with `smooth_scroll = false` (SILL_SMOOTH_SCROLL=0); read as it is now, so a change applies at once.
    private var smoothScrolling: Bool { Settings.shared.value("SILL_SMOOTH_SCROLL") != "0" }

    /// A window that scrolled less than its height slides there from where it was.
    private func startScrolls(from old: Screen, to new: Screen) {
        let now = CACurrentMediaTime()
        for (grid, scroll) in new.scrolls where scroll.serial > (seenScrolls[grid] ?? 0) {
            seenScrolls[grid] = scroll.serial
            guard smoothScrolling, let placement = new.placements[grid], placement.kind == .window else { continue }
            if pixelSettle != nil, pixelGrid == grid {
                // A gesture is scrolling this window: the slide is held by the finger, from the rows before this
                // scroll.
                pixelReported += scroll.lines
                pixel.acknowledge()
                pixelLastStep = max(1, abs(scroll.lines))
                if let previous = old.grids[grid], abs(scroll.lines) < placement.height,
                   previous.rows == placement.height
                {
                    slides[grid] = Slide(
                        previous: previous, motion: ScrollSlide(lines: scroll.lines, start: now), heldByFinger: true
                    )
                } else {
                    slides[grid] = nil
                }
                continue
            }
            if chainsScrolls, let active = slides[grid], active.previous.rows == placement.height {
                // Not a slide any more when the scrolls together are nothing or a screenful: the window is where it is.
                slides[grid] = ScrollSlide.chained(active.motion, then: scroll.lines, at: now, height: placement.height)
                    .map { Slide(previous: active.previous, motion: $0) }
                continue
            }
            guard let previous = old.grids[grid], abs(scroll.lines) < placement.height,
                  previous.rows == placement.height else { continue }
            slides[grid] = Slide(previous: previous, motion: ScrollSlide(lines: scroll.lines, start: now))
        }
        if !slides.isEmpty, slideLink == nil {
            let link = displayLink(target: self, selector: #selector(slideTick))
            link.add(to: .main, forMode: .common)
            slideLink = link
        }
    }

    @objc private func slideTick() {
        submit()
    }

    /// Where each slide is now; finished ones end, and the link stops with the last.
    private func currentScrolls() -> [Int: Frame.ScrollAnimation] {
        let now = CACurrentMediaTime()
        var result: [Int: Frame.ScrollAnimation] = [:]
        for (grid, slide) in slides {
            if slide.heldByFinger {
                guard screen.placements[grid] != nil else {
                    slides[grid] = nil
                    continue
                }
                let progress = PixelScroll.progress(lines: slide.motion.lines, lag: pixel.lag(reported: pixelReported))
                result[grid] = Frame.ScrollAnimation(
                    previous: slide.previous, lines: slide.motion.lines, progress: Float(progress)
                )
                continue
            }
            if slide.motion.isDone(at: now) || screen.placements[grid] == nil {
                slides[grid] = nil
                continue
            }
            result[grid] = Frame.ScrollAnimation(
                previous: slide.previous, lines: slide.motion.lines, progress: Float(slide.motion.progress(at: now))
            )
        }
        if slides.isEmpty {
            slideLink?.invalidate()
            slideLink = nil
        }
        return result
    }

    /// The rectangle of a run of cells on grid 1, in points.
    package func rect(row: Int, col: Int, width: Int, height: Int) -> NSRect {
        NSRect(
            x: CGFloat(col) * metrics.width, y: CGFloat(row) * metrics.height,
            width: CGFloat(width) * metrics.width, height: CGFloat(height) * metrics.height
        )
    }

    override package func setFrameSize(_ newSize: NSSize) {
        let before = gridSize
        super.setFrameSize(newSize)
        updateDrawableSize()
        let after = gridSize
        if before != after { onResize?(after.cols, after.rows) }
    }

    // MARK: Drawing

    /// The glyph atlas is rasterised for one backing scale; a window moving to a display with another starts over.
    private func startRenderer(scale: CGFloat) {
        loop?.stop()
        guard let device = MTLCreateSystemDefaultDevice(),
              let renderer = try? GridRenderer(
                  device: device, font: metrics.regular, cellSize: metrics.cellSize, scale: scale,
                  pixelFormat: .bgra8Unorm
              )
        else {
            NSLog("sill: no Metal renderer")
            return
        }
        metalLayer.contentsScale = scale
        loop = RenderLoop(layer: metalLayer, renderer: renderer) { target, selector in
            self.displayLink(target: target, selector: selector)
        }
        rendererScale = scale
        if let loop { diagramPlayer.attach(renderer: renderer, loop: loop) }
        updateDrawableSize()
        submit()
    }

    /// Plays the diagrams that move (Mermaider.Animate's) while they are on screen; its transport is what keys drive.
    package let diagramPlayer = DiagramPlayer()

    private var rendererScale: CGFloat = 0

    /// The font changed (`EditorFont`): the glyph atlas made again at the new size, and nvim told how many cells now
    /// fit.
    package func fontChanged() {
        startRenderer(scale: rendererScale > 0 ? rendererScale : (window?.backingScaleFactor ?? 2))
        scroll = ScrollAccumulator(lineHeight: metrics.height, columnWidth: metrics.width)
        let size = gridSize
        onResize?(size.cols, size.rows)
    }

    override package func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let scale = window?.backingScaleFactor else { return }
        if scale != rendererScale {
            startRenderer(scale: scale)
        } else {
            updateDrawableSize()
        }
    }

    private func updateDrawableSize() {
        let size = CGSize(
            width: bounds.width * metalLayer.contentsScale,
            height: bounds.height * metalLayer.contentsScale
        )
        guard size.width > 0, size.height > 0, metalLayer.drawableSize != size else { return }
        metalLayer.drawableSize = size
        loop?.redraw()
    }

    /// What the render thread is drawing now.
    package var currentFrame: Frame {
        var frame = Frame(screen: screen, covered: coveredGrids, cursor: cursor)
        frame.windowsCover = windowsCover
        frame.scrolls = currentScrolls()
        if let grid = screen.externalGrid, externalRange != nil {
            frame.viewports[grid] = Float(externalTop)
            // The window it stands in for (empty) is not drawn under it.
            if let host = screen.externalHostGrid { frame.covered.insert(host) }
        }
        return frame
    }

    /// Whether a window is sliding now.
    package var isSliding: Bool { !slides.isEmpty }

    /// How many lines each sliding window is moving, for the self-check.
    package var slidingLines: [Int: Int] { slides.mapValues(\.motion.lines) }

    /// Hands the current screen to the render thread.
    private func submit() {
        frameTag += 1
        loop?.submit(currentFrame, tag: frameTag)
    }

    /// The cursor, while the editor has the keyboard, as nvim describes it for the current mode.
    private var cursor: Frame.Cursor? {
        guard window?.firstResponder === self, let style = screen.cursorStyle else { return nil }
        let shape: Frame.Cursor.Shape = switch style.cursorShape {
        case .block: .block
        case .vertical: .vertical
        case .horizontal: .horizontal
        }
        return Frame.Cursor(shape: shape, percentage: style.cellPercentage, highlight: style.attrId)
    }

    // MARK: Keys and input methods

    /// Text an input method is composing, shown at the cursor until it is committed.
    private var markedText = ""
    private lazy var markedView = MarkedTextView()
    /// Set while `interpretKeyEvents` runs, so a key the input method did not take is sent as it is.
    private var handledByInputMethod = false

    override package func keyDown(with event: NSEvent) {
        onKey?()
        lastKeyAt = CACurrentMediaTime()
        if markedText.isEmpty, keyInterceptor?(event) == true { return }
        // While composing, every key is the input method's: Backspace shortens, Return commits, Escape cancels.
        if !markedText.isEmpty {
            inputContext?.handleEvent(event)
            return
        }
        // Control and Command chords, and named keys (Escape, Return, arrows...), go straight to nvim. Option goes
        // through the input method, which makes the layout's characters and dead keys of it.
        let modifiers = event.modifierFlags.intersection([.control, .command])
        let scalar = event.characters?.unicodeScalars.first?.value ?? 0
        let named = scalar < 0x20 || scalar == 0x7F || (0xF700 ... 0xF8FF).contains(scalar)
        if !modifiers.isEmpty || named {
            if let keys = KeyNotation.keys(for: event) { channel.send(keys: keys) }
            return
        }
        handledByInputMethod = false
        inputContext?.handleEvent(event)
        if !handledByInputMethod, markedText.isEmpty, let keys = KeyNotation.keys(for: event) {
            channel.send(keys: keys)
        }
    }

    /// Control chords come here before `keyDown`; they are nvim's, unless the menu took them first.
    override package func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown,
              event.modifierFlags.contains(.control), !event.modifierFlags.contains(.command)
        else { return super.performKeyEquivalent(with: event) }
        keyDown(with: event)
        return true
    }

    /// The cursor's cell, in this view's coordinates: where marked text is shown and input methods put candidates.
    package var cursorRect: NSRect {
        let origin = screen.cursorGrid == 1 ? (row: 0, col: 0) :
            screen.placements[screen.cursorGrid].map { (row: $0.row, col: $0.col) } ?? (row: 0, col: 0)
        return rect(row: origin.row + screen.cursorRow, col: origin.col + screen.cursorCol, width: 1, height: 1)
    }

    private func showMarkedText() {
        if markedText.isEmpty {
            markedView.removeFromSuperview()
            return
        }
        markedView.text = markedText
        markedView.frame = NSRect(origin: cursorRect.origin, size: markedView.fittingSize)
        if markedView.superview == nil { addSubview(markedView) }
    }

    // MARK: Edit menu

    /// ⌘V: the pasteboard's text through `nvim_paste`, which works in every mode.
    @objc package func paste(_: Any?) {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        channel.send(.paste(text))
    }

    /// ⌘C and ⌘X: in Visual mode, yank or delete into the `+` register, which nvim keeps in the system clipboard.
    @objc package func copy(_: Any?) {
        if isVisual { channel.send(keys: "\"+y") }
    }

    @objc package func cut(_: Any?) {
        if isVisual { channel.send(keys: "\"+d") }
    }

    private var isVisual: Bool { screen.mode.hasPrefix("visual") || screen.mode.hasPrefix("select") }

    // MARK: Mouse

    private lazy var scroll = ScrollAccumulator(lineHeight: metrics.height, columnWidth: metrics.width)
    /// The grid a button was pressed in: drags and the release go to it, in its coordinates, wherever the pointer is.
    private var pressed: (grid: Int, rowOffset: Int, colOffset: Int)?

    override package func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onFocus?()
        if scrubPress(at: convert(event.locationInWindow, from: nil)) { return }
        mouse(event, button: "left", action: "press")
    }

    override package func mouseDragged(with event: NSEvent) {
        if scrubbing != nil { return scrubDrag(to: convert(event.locationInWindow, from: nil)) }
        mouse(event, button: "left", action: "drag")
    }

    override package func mouseUp(with event: NSEvent) {
        if scrubbing != nil { return scrubRelease() }
        mouse(event, button: "left", action: "release")
    }

    // MARK: Scrubbing a diagram that moves

    /// A drag on the bar under a diagram: which diagram, and where its picture's left edge is on the screen.
    private var scrubbing: (id: Int, left: Double, width: Double)?

    /// The strip under a diagram that moves, when `point` is over it: the diagram, where its picture starts and how
    /// wide it is.
    private func scrubTarget(at point: CGPoint) -> (id: Int, left: Double, width: Double, x: Double)? {
        let hit = hitPoint(point)
        guard let buffer = screen.grids[hit.grid], hit.row >= 0, hit.row < buffer.rows else { return nil }
        let origin = Double(screen.placements[hit.grid]?.col ?? 0)
        for column in 0 ..< buffer.cols {
            guard let (id, slice) = DiagramStore.decode(buffer[hit.row, column].text),
                  let entry = DiagramStore.shared.entry(id), entry.playback != nil, entry.image.scrubHeight > 0
            else { continue }
            // The picture is drawn at its size in points from the cell that names it; a row is one slice of it.
            let y = (Double(slice) + hit.fraction) * Double(metrics.height)
            guard y >= Double(entry.image.size.height - entry.image.scrubHeight) else { return nil }
            let left = (origin + Double(column)) * Double(metrics.width)
            return (id, left, Double(entry.image.size.width), Double(point.x) - left)
        }
        return nil
    }

    /// A press at `point`: on the strip it toggles play (the mark) or begins a scrub (the track), and nvim does not see
    /// it.
    package func scrubPress(at point: CGPoint) -> Bool {
        guard let target = scrubTarget(at: point), let hit = ScrubStrip.hit(x: target.x, width: target.width) else {
            return false
        }
        switch hit {
        case .toggle:
            diagramPlayer.toggle()
        case let .seek(fraction):
            scrubbing = (target.id, target.left, target.width)
            diagramPlayer.beginScrub()
            diagramPlayer.scrub(id: target.id, to: fraction)
        }
        return true
    }

    package func scrubDrag(to point: CGPoint) {
        guard let scrubbing else { return }
        diagramPlayer.scrub(
            id: scrubbing.id, to: ScrubStrip.fraction(x: Double(point.x) - scrubbing.left, width: scrubbing.width)
        )
    }

    package func scrubRelease() {
        guard scrubbing != nil else { return }
        scrubbing = nil
        diagramPlayer.endScrub()
    }

    /// The right-click menu, made by the app (it knows the folder and runs commands in a terminal).
    package var contextMenu: (() -> NSMenu)?

    /// Right-click: the cursor goes where the click is (unless a selection is being made), then sill's menu.
    override package func rightMouseDown(with event: NSEvent) {
        guard let contextMenu else {
            mouse(event, button: "right", action: "press")
            return
        }
        if !(screen.mode.hasPrefix("visual") || screen.mode.hasPrefix("select")) {
            mouse(event, button: "left", action: "press")
            mouse(event, button: "left", action: "release")
        }
        NSMenu.popUpContextMenu(contextMenu(), with: event, for: self)
    }

    override package func otherMouseDown(with event: NSEvent) { mouse(event, button: "middle", action: "press") }
    override package func otherMouseDragged(with event: NSEvent) { mouse(event, button: "middle", action: "drag") }
    override package func otherMouseUp(with event: NSEvent) { mouse(event, button: "middle", action: "release") }

    // Separators: nvim resizes windows when their separators are dragged (grid 1 holds them); the pointer says so.

    override package func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self
        ))
    }

    /// Whether something drawn over the editor (a card) has the pointer: the editor then leaves the cursor, and what
    /// the pointer rests on, to it.
    package var isCovered: ((NSEvent) -> Bool)?

    override package func mouseMoved(with event: NSEvent) {
        if isCovered?(event) == true { return }
        separatorCursor(event)?.set() ?? NSCursor.iBeam.set()
        hover(event)
    }

    /// The pointer rested on an expression (the debugger shows its value while paused): the expression and the cells
    /// it is drawn in, in this view's coordinates.
    package var onHover: ((_ expression: String, _ rect: NSRect) -> Void)?
    /// The pointer left it.
    package var onHoverEnd: (() -> Void)?
    private var hovered: String?
    private var hoverWait: Task<Void, Never>?

    private func hover(_ event: NSEvent) {
        guard onHover != nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        let row = Int(point.y / metrics.height), col = Int(point.x / metrics.width)
        let hit = screen.hit(row: row, col: col)
        var expression: String?
        if let grid = screen.grids[hit.grid], hit.row >= 0, hit.row < grid.rows, hit.col >= 0, hit.col < grid.cols {
            let line = (0 ..< grid.cols).map { grid[hit.row, $0].text.first ?? " " }
            expression = HoverExpression.at(line, col: hit.col)
        }
        guard expression != hovered else { return }
        hovered = expression
        hoverWait?.cancel()
        onHoverEnd?()
        guard let expression else { return }
        let rect = NSRect(
            x: CGFloat(col) * metrics.width,
            y: CGFloat(row) * metrics.height,
            width: metrics.width,
            height: metrics.height
        )
        // Resting, not passing over: a moment before asking.
        hoverWait = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, self?.hovered == expression else { return }
            self?.onHover?(expression, rect)
        }
    }

    /// The resize cursor over a separator nvim draws: │ between side-by-side windows, ─ between stacked ones.
    package func separatorCursor(_ event: NSEvent) -> NSCursor? {
        let point = convert(event.locationInWindow, from: nil)
        let row = Int(point.y / metrics.height), col = Int(point.x / metrics.width)
        guard screen.hit(row: row, col: col).grid == 1, let grid = screen.grids[1], row < grid.rows, col < grid.cols
        else { return nil }
        switch grid[row, col].text {
        case "│", "┤", "├": return .resizeLeftRight
        case "─", "┬", "┴": return .resizeUpDown
        default: return nil
        }
    }

    /// A trackpad's move, by the pixel: the text is drawn where the finger has taken it, nvim is asked for the whole
    /// lines (a
    /// line ahead), and when the events stop the text settles. Sideways moves go as they always did.
    private func pixelScroll(_ event: NSEvent) {
        let (grid, row, col) = cell(event)
        pixelScroll(
            deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY, grid: grid, row: row, col: col,
            modifiers: Mouse.modifiers(event.modifierFlags)
        )
    }

    /// The move of a precise scroll of `deltaY` points (positive: towards earlier lines) over the cell given.
    package func pixelScroll(
        deltaX rawX: CGFloat,
        deltaY rawY: CGFloat,
        grid: Int,
        row: Int,
        col: Int,
        modifiers: String
    ) {
        let (deltaX, deltaY) = scroll.locked(deltaX: rawX, deltaY: rawY)
        if pixelSettle == nil || pixelGrid != grid {
            pixel.reset()
            pixelReported = 0
            pixelLastStep = 1
            pixelGrid = grid
        }
        let asked = pixel.move(by: -Double(deltaY / metrics.height), reported: pixelReported, lastStep: pixelLastStep)
        for _ in 0 ..< abs(asked) {
            channel.send(.mouse(
                button: "wheel", action: asked > 0 ? "down" : "up", modifiers: modifiers, grid: grid, row: row, col: col
            ))
        }
        for step in scroll.steps(deltaX: deltaX, deltaY: 0, precise: true) {
            channel.send(.mouse(button: "wheel", action: step, modifiers: modifiers, grid: grid, row: row, col: col))
        }
        pixelSettle?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.settlePixelScroll() }
        pixelSettle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pixelSettleDelay, execute: work)
        submit()
    }

    /// The events stopped: what is held by the finger now slides the rest of the way, and the gesture is forgotten.
    private func settlePixelScroll() {
        let now = CACurrentMediaTime()
        let lag = pixel.lag(reported: pixelReported)
        for (grid, slide) in slides where slide.heldByFinger {
            let from = PixelScroll.progress(lines: slide.motion.lines, lag: lag)
            slides[grid] = Slide(
                previous: slide.previous,
                motion: ScrollSlide(lines: slide.motion.lines, start: now, from: from)
            )
        }
        pixelSettle = nil
        pixelGrid = nil
        pixel.reset()
        pixelReported = 0
        pixelLastStep = 1
        submit()
    }

    override package func scrollWheel(with event: NSEvent) {
        if screen.externalGrid != nil, externalRange != nil {
            // Scrolling up and down is Trim's: the shown part moves by the finger, in pixels, and nvim is not asked. A
            // gesture
            // has one axis; going sideways is a wheel step to nvim, for a window that does not wrap.
            if event.phase == .began || event.phase == .mayBegin { scroll.reset() }
            var (deltaX, deltaY) = (event.scrollingDeltaX, event.scrollingDeltaY)
            if event.hasPreciseScrollingDeltas { (deltaX, deltaY) = scroll.locked(deltaX: deltaX, deltaY: deltaY) }
            if deltaY != 0 {
                scrollExternal(by: event.hasPreciseScrollingDeltas
                    ? -Double(deltaY / metrics.height) : -Double(deltaY) * Double(max(wheelLinesPerStep, 1)))
            }
            let steps = scroll.steps(deltaX: deltaX, deltaY: 0, precise: event.hasPreciseScrollingDeltas)
            if !steps.isEmpty {
                let (grid, row, col) = cell(event)
                for step in steps {
                    channel.send(.mouse(
                        button: "wheel", action: step, modifiers: Mouse.modifiers(event.modifierFlags), grid: grid,
                        row: row,
                        col: col
                    ))
                }
            }
            return
        }
        if event.phase == .began || event.phase == .mayBegin { scroll.reset() }
        if pixelScrolling, smoothScrolling, event.hasPreciseScrollingDeltas {
            pixelScroll(event)
            return
        }
        if event.phase == .began { scroll.reset() }
        var (deltaX, deltaY) = (event.scrollingDeltaX, event.scrollingDeltaY)
        if event.hasPreciseScrollingDeltas { (deltaX, deltaY) = scroll.locked(deltaX: deltaX, deltaY: deltaY) }
        let steps = scroll.steps(deltaX: deltaX, deltaY: deltaY, precise: event.hasPreciseScrollingDeltas)
        guard !steps.isEmpty else { return }
        let (grid, row, col) = cell(event)
        // A notch of a mouse wheel is `wheelLinesPerStep` lines (a trackpad's steps are the lines it moved).
        let repeats = event.hasPreciseScrollingDeltas ? 1 : max(wheelLinesPerStep, 1)
        for step in steps {
            for _ in 0 ..< repeats {
                channel.send(.mouse(
                    button: "wheel", action: step, modifiers: Mouse.modifiers(event.modifierFlags), grid: grid,
                    row: row,
                    col: col
                ))
            }
        }
    }

    override package func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        submit()
        return accepted
    }

    override package func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        DispatchQueue.main.async { [weak self] in self?.submit() }
        return resigned
    }

    /// The grid, row and column under a point, and how far down its row the point is (0 ..< 1). A window shown whole
    /// answers with
    /// the row of the document that is under the point, which is not the row of the screen.
    private func hitPoint(_ point: CGPoint) -> (grid: Int, row: Int, col: Int, fraction: Double) {
        let screenRow = Double(point.y / metrics.height)
        if let grid = screen.externalGrid, let placement = screen.placements[grid], !placement.hidden {
            let row = Int(floor(screenRow)), col = Int(floor(point.x / metrics.width))
            if row >= placement.row, row < placement.row + placement.height, col >= placement.col,
               col < placement.col + placement.width
            {
                let document = screenRow - Double(placement.row) + externalTop
                let target = max(Int(floor(document)), 0)
                return (
                    grid, target, screen.gridColumn(grid: grid, row: target, screenColumn: col - placement.col),
                    document - floor(document)
                )
            }
        }
        let hit = screen.hit(row: Int(floor(screenRow)), col: Int(floor(point.x / metrics.width)))
        return (hit.grid, hit.row, hit.col, screenRow - floor(screenRow))
    }

    /// The grid and cell under the pointer.
    private func cell(_ event: NSEvent) -> (grid: Int, row: Int, col: Int) {
        let hit = hitPoint(convert(event.locationInWindow, from: nil))
        return (hit.grid, hit.row, hit.col)
    }

    /// A press that began on a window shown whole: its drags and release follow it, held to the document, and past its
    /// edges
    /// they scroll it.
    private var pressedExternal = false

    private func externalTarget(_ point: CGPoint) -> (grid: Int, row: Int, col: Int)? {
        guard let grid = screen.externalGrid, let placement = screen.placements[grid], let buffer = screen.grids[grid]
        else { return nil }
        let document = Double(point.y / metrics.height) - Double(placement.row) + externalTop
        let row = min(max(Int(floor(document)), 0), buffer.rows - 1)
        let col = min(max(Int(floor(point.x / metrics.width)) - placement.col, 0), max(buffer.cols - 1, 0))
        return (grid, row, screen.gridColumn(grid: grid, row: row, screenColumn: col))
    }

    private func mouse(_ event: NSEvent, button: String, action: String) {
        let point = convert(event.locationInWindow, from: nil)
        if let grid = screen.externalGrid {
            if action == "press" { pressedExternal = hitPoint(point).grid == grid }
            if pressedExternal, let target = externalTarget(point), let placement = screen.placements[grid] {
                if action == "drag" {
                    // Past the top or bottom of what is shown, the drag scrolls it.
                    let top = Double(placement.row) * Double(metrics.height)
                    let bottom = top + Double(placement.height) * Double(metrics.height)
                    let over = point
                        .y < top ? Double(point.y) - top : (Double(point.y) > bottom ? Double(point.y) - bottom : 0)
                    if over != 0 { scrollExternal(by: min(max(over / Double(metrics.height), -3), 3) * 0.5) }
                }
                if action == "release" { pressedExternal = false }
                channel.send(.mouse(
                    button: button, action: action, modifiers: Mouse.modifiers(event.modifierFlags), grid: target.grid,
                    row: target.row, col: target.col
                ))
                return
            }
        }
        let row = Int(floor(point.y / metrics.height)), col = Int(floor(point.x / metrics.width))
        let target: (grid: Int, row: Int, col: Int)
        if action == "press" {
            target = screen.hit(row: row, col: col)
            pressed = (target.grid, row - target.row, col - target.col)
        } else if let pressed {
            target = (pressed.grid, row - pressed.rowOffset, col - pressed.colOffset)
        } else {
            target = screen.hit(row: row, col: col)
        }
        if action == "release" { pressed = nil }
        channel.send(.mouse(
            button: button, action: action, modifiers: Mouse.modifiers(event.modifierFlags), grid: target.grid,
            row: target.row, col: target.col
        ))
    }
}

// MARK: - NSTextInputClient

/// Input methods (Japanese, Chinese, Korean; dead keys). Every answer comes from what the view already has, the
/// marked text and the cached screen's cursor: input methods ask on the main thread and wait, so nothing here asks
/// nvim.
extension EditorView: @preconcurrency NSTextInputClient {
    package func insertText(_ string: Any, replacementRange _: NSRange) {
        handledByInputMethod = true
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        markedText = ""
        showMarkedText()
        guard !text.isEmpty else { return }
        channel.send(keys: text.replacingOccurrences(of: "<", with: "<lt>"))
    }

    package func setMarkedText(_ string: Any, selectedRange _: NSRange, replacementRange _: NSRange) {
        handledByInputMethod = true
        markedText = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        showMarkedText()
    }

    package func unmarkText() {
        markedText = ""
        showMarkedText()
    }

    package func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }

    package func markedRange() -> NSRange {
        markedText.isEmpty ? NSRange(location: NSNotFound, length: 0) :
            NSRange(location: 0, length: (markedText as NSString).length)
    }

    package func hasMarkedText() -> Bool { !markedText.isEmpty }

    package func attributedSubstring(
        forProposedRange _: NSRange,
        actualRange _: NSRangePointer?
    ) -> NSAttributedString? {
        nil
    }

    package func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    /// Where the input method puts its candidate window: under the cursor's cell, on screen.
    package func firstRect(forCharacterRange _: NSRange, actualRange _: NSRangePointer?) -> NSRect {
        guard let window else { return .zero }
        return window.convertToScreen(convert(cursorRect, to: nil))
    }

    package func characterIndex(for _: NSPoint) -> Int { NSNotFound }

    override package func doCommand(by _: Selector) {
        // Keys AppKit turns into editing commands (Return, arrows) were already sent by keyDown; leaving this empty
        // also keeps the system beep away.
        handledByInputMethod = true
    }
}

/// Marked text at the cursor while an input method composes, underlined as macOS shows composition.
package final class MarkedTextView: NSView {
    private var metrics: CellMetrics { EditorFont.metrics }
    package var text = "" {
        didSet { needsDisplay = true }
    }

    package init() {
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    package required init?(coder _: NSCoder) { fatalError("not used") }

    override package var isFlipped: Bool { true }

    private var attributed: NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: metrics.regular, .foregroundColor: NSColor.white,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ])
    }

    override package var fittingSize: NSSize {
        NSSize(width: ceil(attributed.size().width) + 2, height: metrics.height)
    }

    override package func draw(_: NSRect) {
        NSColor(white: 0.15, alpha: 1).setFill()
        bounds.fill()
        attributed.draw(at: NSPoint(x: 1, y: metrics.textOffset))
    }
}
