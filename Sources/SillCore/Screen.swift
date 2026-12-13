import MessagePack
import SillNvim

/// Where a grid is drawn on the default grid (grid 1), in cells.
public struct Placement: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case window, float, message }

    public var kind: Kind
    /// The nvim window handle; 0 for the message grid.
    public var win: Int
    public var row: Int
    public var col: Int
    public var width: Int
    public var height: Int
    /// Drawing order among floats and the message grid; windows are drawn first.
    public var compindex = 0
    public var hidden = false

    public init(
        kind: Kind, win: Int, row: Int, col: Int, width: Int, height: Int, compindex: Int = 0, hidden: Bool = false
    ) {
        self.kind = kind
        self.win = win
        self.row = row
        self.col = col
        self.width = width
        self.height = height
        self.compindex = compindex
        self.hidden = hidden
    }
}

public struct Highlight: Sendable, Equatable {
    public var foreground: Int?
    public var background: Int?
    public var special: Int?
    public var reverse = false
    public var bold = false
    public var italic = false
    public var underline = false
    public var undercurl = false
    public var underdouble = false
    public var underdotted = false
    public var underdashed = false
    public var strikethrough = false
    /// nvim's "alternative font": here, a double-height row. A line whose text has it is drawn at twice the size, over
    /// its
    /// own row and the blank one below (a virtual line the document adds), two cells to each character.
    public var altfont = false
    /// How far a float's background lets what is under it show through, 0 (opaque) to 100.
    public var blend = 0

    /// How many times the size a run is drawn at: 1, or with `altfont` twice, or as `blend` says (50 is 1.5 times, 25
    /// is 1.25 times; `blend` is nothing else on text).
    public var scale: Float { altfont && !boxed && card == nil ? (blend > 0 ? 1 + Float(blend) / 100 : 2) : 1 }

    /// A box round the run's cells (inline code): `altfont` with a `blend` of 100.
    public var boxed: Bool { altfont && blend == 100 }

    /// A row of a card (a sunken, rounded block drawn over several rows): `altfont` with a `blend` of 98 for its top
    /// row,
    /// 97 for one in the middle and 96 for its bottom row. The cells' background is the block's fill, and the bottom
    /// row's
    /// special colour is a line along its bottom edge.
    public enum CardRow: Sendable { case top, middle, bottom }
    public var card: CardRow? {
        guard altfont else { return nil }
        switch blend {
        case 98: return .top
        case 97: return .middle
        case 96: return .bottom
        default: return nil
        }
    }

    public init() {}
}

/// The command line, as `ext_cmdline` describes it.
public struct Cmdline: Sendable, Equatable {
    public var content: [StyledChunk]
    /// The cursor, as a byte offset into `text`.
    public var pos: Int
    /// `:`, `/`, `?`, or empty for a prompt.
    public var firstc: String
    /// An `input()` prompt.
    public var prompt: String
    public var indent: Int
    public var level: Int
    /// A pending special character (after <C-v>, say), shown at the cursor.
    public var special: String?

    public var text: String { content.map(\.text).joined() }

    /// The cursor as a character index into `text`.
    public var cursorIndex: Int {
        let bytes = Array(text.utf8)
        return String(decoding: bytes.prefix(min(max(pos, 0), bytes.count)), as: UTF8.self).count
    }
}

/// A message on screen (`msg_show`).
public struct Message: Sendable, Equatable {
    public var kind: String
    public var content: [StyledChunk]
    public var id: String
    /// Grows with every message shown, so a view can tell a new message from one it already has.
    public var serial: Int

    public var text: String { content.map(\.text).joined() }

    /// Errors and warnings stay longer and are coloured.
    public var isError: Bool { ["emsg", "echoerr", "lua_error", "rpc_error", "shell_err"].contains(kind) }
    public var isWarning: Bool { kind == "wmsg" }
    /// Listings and command output read as a block, not a notification.
    public var isOutput: Bool {
        ["list_cmd", "shell_out", "shell_err", "shell_ret", "wildlist", "verbose"].contains(kind) ||
            text.split(separator: "\n", omittingEmptySubsequences: false).count > 3
    }
}

/// The completion popup (`ext_popupmenu`).
public struct PopupMenu: Sendable, Equatable {
    public var items: [PopupItem]
    public var selected: Int
    /// Where the completed word starts: a cell of `grid`, or with `grid` -1 a byte offset into the command line.
    public var row: Int
    public var col: Int
    public var grid: Int
}

/// Everything the UI draws, built by applying redraw events in order. A value: the session hands a copy to the UI at
/// every `flush`, and nothing the UI holds changes under it.
public struct Screen: Sendable {
    public private(set) var grids: [Int: GridBuffer] = [:]
    public private(set) var placements: [Int: Placement] = [:]
    public private(set) var highlights: [Int: Highlight] = [:]
    public private(set) var defaultForeground = 0xCFD3D8
    public private(set) var defaultBackground = 0x0C0D0F
    public private(set) var cursorGrid = 1
    public private(set) var cursorRow = 0
    public private(set) var cursorCol = 0
    public private(set) var mode = "normal"
    /// The cursor for each mode, from `mode_info_set`, and the index of the current one.
    public private(set) var modeInfo: [ModeInfo] = []
    public private(set) var modeIndex = 0
    /// nvim is busy (`busy_start`): the cursor is hidden.
    public private(set) var busy = false
    public private(set) var title = ""
    /// Command lines by nesting level; the deepest is the one being edited.
    public private(set) var commandLines: [Int: Cmdline] = [:]
    /// Context shown above the command line (a `:function` being typed, say).
    public private(set) var commandLineBlock: [[StyledChunk]] = []
    public private(set) var messages: [Message] = []
    /// The history `:messages` asked for, shown until dismissed.
    public private(set) var messageHistory: [Message]?
    public private(set) var showmode: [StyledChunk] = []
    public private(set) var showcmd: [StyledChunk] = []
    public private(set) var ruler: [StyledChunk] = []
    public private(set) var popupMenu: PopupMenu?
    public private(set) var tabs: [TabpageInfo] = []
    public private(set) var currentTab = 0
    private var messageSerial = 0
    public init() {}

    /// Applies one event. True when it was `flush`, the point where the screen is consistent and can be drawn.
    @discardableResult
    public mutating func apply(_ event: NvimEvent) -> Bool {
        switch event {
        case .flush:
            return true
        case let .gridResize(grid, width, height):
            grids[grid, default: GridBuffer()].resize(rows: height, cols: width)
        case let .gridLine(grid, row, colStart, cells):
            grids[grid]?.put(row: row, colStart: colStart, cells: cells)
        case let .gridClear(grid):
            grids[grid]?.clear()
        case let .gridScroll(grid, top, bottom, left, right, rows, _):
            grids[grid]?.scroll(top: top, bottom: bottom, left: left, right: right, count: rows)
        case let .gridCursorGoto(grid, row, col):
            (cursorGrid, cursorRow, cursorCol) = (grid, row, col)
        case let .gridDestroy(grid):
            grids[grid] = nil
            placements[grid] = nil
        case let .winPos(grid, win, row, col, width, height):
            placements[grid] = Placement(kind: .window, win: win, row: row, col: col, width: width, height: height)
            if externalGrid != nil { placeExternal() }
        case let .winFloatPos(grid, win, _, _, _, _, _, compindex, screenRow, screenCol):
            // nvim works out where the float lands (screen_row/col); its size is the grid's.
            let size = grids[grid]
            placements[grid] = Placement(
                kind: .float, win: win, row: screenRow, col: screenCol, width: size?.cols ?? 0,
                height: size?.rows ?? 0, compindex: compindex
            )
        case let .winExternalPos(grid, win):
            // A window of a size of its own (taller than the screen: a document drawn whole). It is shown where the
            // first
            // window is, through `viewport`, which is how far down it is, in rows.
            externalGrid = grid
            placements[grid] = Placement(kind: .window, win: win, row: 0, col: 0, width: 0, height: 0)
            placeExternal()
        case let .winHide(grid):
            placements[grid]?.hidden = true
        case let .winClose(grid):
            placements[grid] = nil
            if externalGrid == grid { externalGrid = nil }
        case let .msgSetPos(grid, row, _, _, compindex):
            let size = grids[grid]
            placements[grid] = Placement(
                kind: .message, win: 0, row: row, col: 0, width: size?.cols ?? 0, height: size?.rows ?? 0,
                compindex: compindex
            )
        case let .hlAttrDefine(id, rgbAttrs, _, _):
            highlights[id] = Self.highlight(rgbAttrs)
        case let .defaultColorsSet(rgbFg, rgbBg, _, _, _):
            if rgbFg >= 0 { defaultForeground = rgbFg }
            if rgbBg >= 0 { defaultBackground = rgbBg }
        case let .winViewport(grid, _, _, _, curline, curcol, _, scrollDelta):
            viewportCursors[grid] = (curline, curcol)
            if scrollDelta != 0 {
                scrollSerial += 1
                scrolls[grid] = Scroll(lines: scrollDelta, serial: scrollSerial)
            }
        case let .modeChange(mode, index):
            self.mode = mode
            modeIndex = index
        case let .modeInfoSet(_, list):
            modeInfo = list
        case .busyStart:
            busy = true
        case .busyStop:
            busy = false
        case let .setTitle(title):
            self.title = title
        case let .cmdlineShow(content, pos, firstc, prompt, indent, level):
            commandLines[level] = Cmdline(
                content: content, pos: pos, firstc: firstc, prompt: prompt, indent: indent, level: level
            )
        case let .cmdlinePos(pos, level):
            commandLines[level]?.pos = pos
        case let .cmdlineSpecialChar(char, _, level):
            commandLines[level]?.special = char
        case let .cmdlineHide(level, _):
            commandLines[level] = nil
            if commandLines.isEmpty { commandLineBlock = [] }
        case let .cmdlineBlockShow(lines):
            commandLineBlock = lines
        case let .cmdlineBlockAppend(line):
            commandLineBlock.append(line)
        case .cmdlineBlockHide:
            commandLineBlock = []
        case let .msgShow(kind, content, replaceLast, _, append, id):
            show(kind: kind, content: content, replaceLast: replaceLast, append: append, id: id)
        case .msgClear:
            messages = []
        case let .msgShowmode(content):
            showmode = content
        case let .msgShowcmd(content):
            showcmd = content
        case let .msgRuler(content):
            ruler = content
        case let .msgHistoryShow(entries):
            messageHistory = entries.map { entry in
                messageSerial += 1
                return Message(kind: entry.kind, content: entry.content, id: "", serial: messageSerial)
            }
        case .msgHistoryClear:
            messageHistory = nil
        case let .popupmenuShow(items, selected, row, col, grid):
            popupMenu = PopupMenu(items: items, selected: selected, row: row, col: col, grid: grid)
        case let .popupmenuSelect(selected):
            popupMenu?.selected = selected
        case .popupmenuHide:
            popupMenu = nil
        case let .tablineUpdate(current, tabs):
            currentTab = current
            self.tabs = tabs
        default:
            break
        }
        return false
    }

    /// The grid the cursor is in, and the window that grid belongs to. nvim moves the cursor to the current window,
    /// so this is the current window except while the command line has it.
    public var cursorWindow: Int? {
        guard let placement = placements[cursorGrid], placement.kind == .window else { return nil }
        return placement.win
    }

    /// The command line being edited, if any: the deepest level shown.
    public var commandLine: Cmdline? {
        commandLines.max { $0.key < $1.key }?.value
    }

    /// The history `:messages` showed has been read; it goes until asked for again.
    public mutating func dismissMessageHistory() {
        messageHistory = nil
    }

    /// The highlight of a chunk: its own attributes (the command line), else its attribute id's.
    public func highlight(of chunk: StyledChunk) -> Highlight {
        if let attrs = chunk.attrs { return Self.highlight(attrs) }
        return highlights[chunk.attrId] ?? Highlight()
    }

    private mutating func show(kind: String, content: [StyledChunk], replaceLast: Bool, append: Bool, id: String) {
        if kind == "empty", content.allSatisfy(\.text.isEmpty) {
            messages = []
            return
        }
        messageSerial += 1
        let message = Message(kind: kind, content: content, id: id, serial: messageSerial)
        if !id.isEmpty, let index = messages.firstIndex(where: { $0.id == id }) {
            messages[index] = message
        } else if append, var last = messages.popLast() {
            last.content += content
            last.serial = messageSerial
            messages.append(last)
        } else if replaceLast, !messages.isEmpty {
            messages[messages.count - 1] = message
        } else {
            messages.append(message)
        }
    }

    /// How the cursor looks in the current mode; nil when nvim hides it (busy).
    public var cursorStyle: ModeInfo? {
        guard !busy else { return nil }
        if modeInfo.indices.contains(modeIndex) { return modeInfo[modeIndex] }
        return ModeInfo(name: mode, cursorShape: .block, cellPercentage: 100)
    }

    /// The grid on top at a cell of grid 1, and the cell in that grid's own coordinates: where a click goes.
    public func hit(row: Int, col: Int) -> (grid: Int, row: Int, col: Int) {
        let hit = drawOrder.last { _, placement in
            row >= placement.row && row < placement.row + placement.height &&
                col >= placement.col && col < placement.col + placement.width
        }
        guard let (grid, placement) = hit else { return (1, row, col) }
        let local = row - placement.row
        return (grid, local, gridColumn(grid: grid, row: local, screenColumn: col - placement.col))
    }

    /// The grid column a screen column (in unscaled cells) is over. On a row with scaled cells each takes its scale's
    /// width, so
    /// the screen column is found by walking the cells.
    public func gridColumn(grid: Int, row: Int, screenColumn: Int) -> Int {
        guard rowScale(grid: grid, row: row) != 1, let buffer = grids[grid] else { return screenColumn }
        var start: Float = 0
        for column in 0 ..< buffer.cols {
            let width = highlights[buffer[row, column].hl]?.scale ?? 1
            if Float(screenColumn) < start + width { return column }
            start += width
        }
        return buffer.cols - 1
    }

    /// How many times the size a row of a grid is drawn at (the largest of its text's `scale`), 1 for an ordinary row.
    public func rowScale(grid: Int, row: Int) -> Float {
        guard let buffer = grids[grid], row >= 0, row < buffer.rows else { return 1 }
        var scale: Float = 1
        for col in 0 ..< buffer.cols where buffer[row, col].hl != 0 {
            scale = max(scale, highlights[buffer[row, col].hl]?.scale ?? 1)
        }
        return scale
    }

    /// Grids in drawing order: grid 1, the windows, then floats and the message grid by their compindex.
    public var drawOrder: [(grid: Int, placement: Placement)] {
        let visible = placements.filter { !$0.value.hidden }.map { (grid: $0.key, placement: $0.value) }
        let windows = visible.filter { $0.placement.kind == .window }.sorted { $0.grid < $1.grid }
        let above = visible.filter { $0.placement.kind != .window }.sorted {
            ($0.placement.compindex, $0.grid) < ($1.placement.compindex, $1.grid)
        }
        let root = Placement(
            kind: .window, win: 0, row: 0, col: 0, width: grids[1]?.cols ?? 0, height: grids[1]?.rows ?? 0
        )
        return [(grid: 1, placement: root)] + windows + above
    }

    /// A window's last scroll: how many lines its top moved (down positive), and a serial that grows with every
    /// scroll, so a view can tell a new one from one it has already animated.
    public struct Scroll: Sendable, Equatable {
        public var lines: Int
        public var serial: Int
    }

    public private(set) var scrolls: [Int: Scroll] = [:]
    private var scrollSerial = 0
    /// The grid of a window shown through a viewport of Trim's own (a document taller than the screen), if there is
    /// one.
    public var externalGrid: Int?
    /// The window (nvim's handle) the external one stands in for: where it is shown, and what is not drawn under it.
    /// Told by the
    /// runtime; until then the first window.
    public var externalSlotWin: Int? {
        didSet { if externalSlotWin != oldValue, externalGrid != nil { placeExternal() } }
    }

    /// The grid of the window the external window stands in for.
    public var externalHostGrid: Int? {
        guard let external = externalGrid else { return nil }
        let windows = placements.filter { $0.key != external && $0.value.kind == .window }
        if let slot = externalSlotWin, let match = windows.first(where: { $0.value.win == slot }) { return match.key }
        return windows.keys.min()
    }

    /// The external window's place: that of the window it stands in for, which it is shown through.
    public mutating func placeExternal() {
        guard let external = externalGrid, var placement = placements[external] else { return }
        if let host = externalHostGrid.flatMap({ placements[$0] }) {
            placement.row = host.row
            placement.col = host.col
            placement.height = host.height
            placement.width = min(grids[external]?.cols ?? host.width, host.width)
        }
        placements[external] = placement
    }

    /// Each window grid's cursor, from `win_viewport`: line and column, zero-based.
    public private(set) var viewportCursors: [Int: (line: Int, column: Int)] = [:]

    /// The cursor in the current window, one-based, as a status bar shows it.
    public var cursorPosition: (line: Int, column: Int)? {
        viewportCursors[cursorGrid].map { ($0.line + 1, $0.column + 1) }
    }

    static func highlight(_ attrs: [String: MessagePackValue]) -> Highlight {
        var highlight = Highlight()
        for (key, value) in attrs {
            switch key {
            case "foreground": highlight.foreground = value.intValue
            case "background": highlight.background = value.intValue
            case "special": highlight.special = value.intValue
            case "reverse": highlight.reverse = value.boolValue ?? false
            case "bold": highlight.bold = value.boolValue ?? false
            case "italic": highlight.italic = value.boolValue ?? false
            case "underline": highlight.underline = value.boolValue ?? false
            case "undercurl": highlight.undercurl = value.boolValue ?? false
            case "strikethrough": highlight.strikethrough = value.boolValue ?? false
            case "altfont": highlight.altfont = value.boolValue ?? false
            case "underdouble": highlight.underdouble = value.boolValue ?? false
            case "underdotted": highlight.underdotted = value.boolValue ?? false
            case "underdashed": highlight.underdashed = value.boolValue ?? false
            case "blend": highlight.blend = min(max(value.intValue, 0), 100)
            default: break
            }
        }
        return highlight
    }
}
