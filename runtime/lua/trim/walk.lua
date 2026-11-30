-- Walkthroughs in the editor. A `*.walk.md` is an ordinary buffer: a tab like any file, monospaced, in the colour
-- scheme, edited and moved around with nvim's own keys. This module dresses it (steps, the code each anchor points at as
-- highlighted cards below its line, checkboxes, a header) from a model the app computes (anchors found, freshness), and
-- keeps a companion window on the code of the step the cursor is in.
local M = {}
local api = vim.api
local ns = api.nvim_create_namespace('trim_walk')
local marks = api.nvim_create_namespace('trim_walk_code')
--- How often the things done as the cursor moves ran (for a test of scrolling, which moves it).
M.stats = { front = 0, follow = 0, show = 0, refresh = 0 }
M.state = {}
M.models = {}
M.fold = {}
local walkcard = require('trim.walkcard')
M.shown = nil

for name, link in pairs({
  TrimWalkStep = 'Title', TrimWalkBorder = 'Comment', TrimWalkOk = 'DiagnosticOk', TrimWalkWarn = 'DiagnosticWarn',
  TrimWalkErr = 'DiagnosticError', TrimWalkHint = 'DiagnosticHint', TrimWalkRange = 'Visual', TrimWalkAdd = 'DiffAdd',
  TrimWalkDel = 'DiffDelete', TrimWalkMeta = 'Comment', TrimWalkAsk = 'DiagnosticInfo',
}) do
  api.nvim_set_hl(0, name, { link = link, default = true })
end
--- The line the front matter ends on (0 when there is none).
function M.front_range(lines)
  if lines[1] ~= '---' then return 0 end
  for number = 2, #lines do
    if lines[number] == '---' then return number end
  end
  return 0
end

local front_ns = api.nvim_create_namespace('trim_walk_front')
M.front_inside = {}
M.front_last = {}
--- The front matter is hidden, and all of it shows while the cursor is in it.
function M.front(buf)
  M.stats.front = M.stats.front + 1
  if not api.nvim_buf_is_loaded(buf) then return end
  api.nvim_buf_clear_namespace(buf, front_ns, 0, -1)
  local last = M.front_range(api.nvim_buf_get_lines(buf, 0, -1, false))
  M.front_last[buf] = last
  M.front_inside[buf] = false
  if last == 0 then return end
  local current = api.nvim_get_current_buf() == buf and api.nvim_win_get_cursor(0)[1] or 0
  if current >= 1 and current <= last then
    M.front_inside[buf] = true
    return
  end
  for number = 1, last do
    pcall(api.nvim_buf_set_extmark, buf, front_ns, number - 1, 0, { conceal_lines = '' })
  end
end

--- As the cursor moves: the front matter changes only when the cursor goes into it or out of it.
function M.front_cursor(buf)
  local last = M.front_last[buf]
  if not last or last == 0 then return end
  local line = api.nvim_win_get_cursor(0)[1]
  if (line <= last) ~= M.front_inside[buf] then M.front(buf) end
end

--- The cursor's line in the window that shows `buf` (0 when none does).
function M.cursor_line(buf)
  local win = vim.fn.bufwinid(buf)
  if win < 0 then return 0 end
  return api.nvim_win_get_cursor(win)[1]
end


--- The colours a diagram is drawn in: the scheme's own (page, text, the heading colour as accent, comments as muted).
function M.theme()
  local function colour(name, key, fallback)
    local value = api.nvim_get_hl(0, { name = name, link = false })[key]
    return ('#%06x'):format(value or fallback)
  end
  return {
    bg = colour('Normal', 'bg', 0x1a1b26), fg = colour('Normal', 'fg', 0xc0caf5), accent = colour('Title', 'fg', 0x7aa2f7),
    muted = colour('Comment', 'fg', 0x565f89),
  }
end

--- How wide the cards are: the window's text area, to a readable limit.
function M.card_width(buf)
  local win = vim.fn.bufwinid(buf)
  if win < 0 then return 80 end
  local info = vim.fn.getwininfo(win)[1]
  return math.max(30, math.min(info.width - info.textoff - 2, 110))
end

--- Draws the buffer's last model again (the cards' width or open state changed).
function M.refresh(buf)
  M.stats.refresh = M.stats.refresh + 1
  local model = M.models[buf]
  if model then M.render(model.path, model.json) end
end

--- Opens or closes the card the cursor is at (`mode` 'toggle', 'open', 'close'), or all of them ('open_all', 'close_all').
function M.fold_cards(mode)
  local buf = api.nvim_get_current_buf()
  local state = M.state[buf]
  if not state then return end
  M.fold[buf] = M.fold[buf] or {}
  if mode == 'open_all' or mode == 'close_all' then
    for _, card in ipairs(state.cards) do M.fold[buf][card.key] = mode == 'open_all' end
  else
    local line, found, start = api.nvim_win_get_cursor(0)[1], nil, 0
    for _, s in ipairs(state.steps) do if s <= line then start = s end end
    for _, card in ipairs(state.cards) do if card.line <= line and card.line > start then found = card end end
    if not found then return end
    M.fold[buf][found.key] = mode == 'open' or (mode == 'toggle' and not found.open)
  end
  M.refresh(buf)
end

--- Draws the model the app computed for the buffer of `path`: the header, a card of code under each `@code`, the change under
--- each `@diff`, the steps, checkboxes and what asks or runs.
function M.render(path, json)
  local buf = vim.fn.bufnr(path)
  if buf < 0 or not api.nvim_buf_is_loaded(buf) then return end
  local ok, model = pcall(vim.json.decode, json)
  if not ok then return end
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local steps, jumps, cards, seen, at = {}, {}, {}, {}, {}
  local diagrams = {}
  for _, item in ipairs(model.items or {}) do
    at[item.line] = item
    if item.kind == 'diagram' then diagrams[item.line] = item end
  end
  require('trim.mdstyle').diagrams[buf] = diagrams
  local function set(line, col, opts) pcall(api.nvim_buf_set_extmark, buf, ns, line - 1, col, opts) end
  -- The front matter collapses to nothing (open while the cursor is in it) and leaves one quiet line above the title.
  local front_end, title_line = M.front_range(lines), nil
  for number = front_end + 1, #lines do
    if lines[number]:match('^# ') then title_line = number break end
    if lines[number]:match('^## ') then break end
  end
  local meta = { { model.meta or '', 'TrimWalkMeta' } }
  if (model.stale or 0) > 0 then meta[#meta + 1] = { ('  ·  %d need a look'):format(model.stale), 'TrimWalkWarn' } end
  set(title_line or (front_end + 1), 0, { virt_lines = { meta }, virt_lines_above = true })
  -- Headings in bigger type and inline code in a box, as in any markdown buffer.
  require('trim.mdstyle').apply(buf, lines, front_end, { steps = true, diagrams = diagrams })
  M.front(buf)
  for number, text in ipairs(lines) do
    local item = at[number]
    if text:match('^## ') and number > front_end then
      steps[#steps + 1] = number
    elseif text:match('^@ask') then
      set(number, 0, { end_col = #text, hl_group = 'TrimWalkAsk', priority = 10 })
    elseif text:match('^>') then
      set(number, 0, { end_col = #text, hl_group = 'TrimWalkMeta', priority = 5 })
    end
    if item and (item.kind == 'code' or item.kind == 'diff') then
      local key = (item.heading or '') .. '#' .. (seen[item.heading or ''] or 0)
      seen[item.heading or ''] = (seen[item.heading or ''] or 0) + 1
      local width = M.card_width(buf)
      M.last_width = M.last_width or {}
      M.last_width[buf] = width
      local card, total = walkcard.lines(item, width, true)
      local open = (M.fold[buf] or {})[key]
      if open == nil then open = total <= walkcard.OPEN_LIMIT end
      if not open then card = walkcard.lines(item, width, false) end
      -- (A priority below the markdown blocks', so a card comes before what follows it on the same line.)
      set(number, 0, { virt_lines = card, priority = 100 })
      -- The directive is the card's source: its text is hidden (the line stays, as the card's top margin) and shows, to
      -- edit, while the cursor is on the line.
      if #text > 0 then set(number, 0, { end_col = #text, conceal = '', priority = 300 }) end
      cards[#cards + 1] = { line = number, key = key, open = open, total = total }
      if item.kind == 'code' and item.path then
        jumps[#jumps + 1] = { line = number, path = item.path, from = item.from, to = item.to }
      end
    end
  end
  M.state[buf] = { steps = steps, jumps = jumps, cards = cards, stale = model.stale or 0, title = model.title }
  M.models[buf] = { path = path, json = json }
  vim.schedule(function() M.fit_external(buf) end)
end

-- A walkthrough is shown whole: in a window of its own (an external window, nvim's name for one a UI places) as tall as its
-- text, which Trim draws through a viewport it scrolls by the pixel itself. nvim never scrolls it, so a scroll neither
-- carries the cursor along nor reveals what is under it, and what is drawn does not move by whole lines. The window it stood
-- in (`slot`) keeps its place in the layout, with an empty buffer, and Trim shows the walkthrough there.
M.ext = nil
M.slot = nil
M.shown = nil
M.placeholder = nil
M.suppressed = nil
local opening = false
local fitted = -1

local function placeholder_buffer()
  if M.placeholder and api.nvim_buf_is_valid(M.placeholder) then return M.placeholder end
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden, vim.bo[buf].buftype, vim.bo[buf].swapfile = 'hide', 'nofile', false
  M.placeholder = buf
  return buf
end

local function valid(win) return win ~= nil and api.nvim_win_is_valid(win) end

--- Shows `buf` (a walkthrough, in the current window) in a window of its own.
function M.open_external(buf)
  if opening or not api.nvim_buf_is_loaded(buf) or M.suppressed == buf then return end
  if valid(M.ext) then
    if api.nvim_win_get_buf(M.ext) == buf then return end
    M.close_external()
  end
  local slot = api.nvim_get_current_win()
  local config = api.nvim_win_get_config(slot)
  if config.relative ~= '' or config.external or api.nvim_win_get_buf(slot) ~= buf then return end
  opening = true
  local ok, win = pcall(api.nvim_open_win, buf, true, {
    external = true, width = api.nvim_win_get_width(slot), height = api.nvim_win_get_height(slot),
  })
  if ok then
    for _, name in ipairs({ 'wrap', 'conceallevel', 'concealcursor', 'number', 'relativenumber', 'signcolumn', 'foldcolumn', 'linebreak', 'breakindent' }) do
      pcall(function() vim.wo[win][name] = vim.wo[slot][name] end)
    end
    -- Always wrapped: nothing in a walkthrough scrolls sideways.
    vim.wo[win].wrap, vim.wo[win].linebreak, vim.wo[win].breakindent = true, true, true
    pcall(api.nvim_win_set_cursor, win, api.nvim_win_get_cursor(slot))
    M.ext, M.slot, M.shown, fitted = win, slot, buf, -1
    api.nvim_win_set_buf(slot, placeholder_buffer())
    if M.tell then M.tell('trim_external_slot', tostring(slot)) end
  end
  opening = false
  if ok then M.fit_external(buf) end
end

--- The walkthrough goes back to the window it stood in (another file was opened, or the window was quit).
function M.close_external(newbuf)
  local ext, slot, buf = M.ext, M.slot, M.shown
  M.ext, M.slot, M.shown = nil, nil, nil
  opening = true
  if valid(slot) then
    pcall(api.nvim_win_set_buf, slot, newbuf or buf)
    pcall(api.nvim_win_set_cursor, slot, valid(ext) and api.nvim_win_get_cursor(ext) or { 1, 0 })
    pcall(api.nvim_set_current_win, slot)
  end
  if valid(ext) then pcall(api.nvim_win_close, ext, true) end
  opening = false
  if M.tell then M.tell('trim_external_slot', '0') end
end

--- Another buffer came into the window of a walkthrough (a file opened): the walkthrough steps aside.
function M.check_external()
  if opening or not valid(M.ext) then return end
  local buf = api.nvim_win_get_buf(M.ext)
  if buf ~= M.shown then M.close_external(buf) end
  if M.suppressed and api.nvim_get_current_buf() ~= M.suppressed then M.suppressed = nil end
end

--- The window as tall as the text and as wide as the place it stands in.
function M.fit_external(buf)
  if not valid(M.ext) or not valid(M.slot) or not api.nvim_buf_is_loaded(buf) or api.nvim_win_get_buf(M.ext) ~= buf then return end
  local height = math.max(api.nvim_win_text_height(M.ext, {}).all + 2, api.nvim_win_get_height(M.slot))
  local width = api.nvim_win_get_width(M.slot)
  local key = height * 10000 + width
  if key == fitted then return end
  fitted = key
  api.nvim_win_set_config(M.ext, { width = width, height = height })
end

--- Puts the cursor on the line that starts at row `row` (0-based, in the whole window) or the last one that starts before it;
--- with `after`, the first line that starts at or after it (the top of what is shown: a line that began above it is not shown).
function M.goto_row(row, after)
  local win = M.ext
  if not valid(win) then return end
  local buf = api.nvim_win_get_buf(win)
  local count = api.nvim_buf_line_count(buf)
  local md = require('trim.mdstyle')
  -- The row a line is drawn on (its text: the rows of a card or a picture around it are not it), as the cursor sits there.
  local target
  for line = 1, count do
    local index = md.block_at(buf, line)
    if not (index and md.inside[buf] ~= index) then
      local at = vim.fn.screenpos(win, line, 1).row - 1
      if at >= 0 then
        if after then
          if at >= row then target = line break end
        else
          if at > row then break end
          target = line
        end
      end
    end
  end
  api.nvim_win_set_cursor(win, { target or count, 0 })
end

--- The code a cursor line belongs to: the last anchor above it in its step, else the step's first.
local function jump_for(state, line)
  local start, stop = 0, math.huge
  for _, s in ipairs(state.steps) do
    if s <= line then start = s elseif s < stop then stop = s end
  end
  local first, best
  for _, j in ipairs(state.jumps) do
    if j.line > start and j.line < stop then
      first = first or j
      if j.line <= line then best = j end
    end
  end
  return best or first
end

--- Shows lines of a file in the companion window beside the walkthrough (made when there is none), marked and in view.
local function show(jump, enter)
  M.stats.show = M.stats.show + 1
  local here = api.nvim_get_current_win()
  if not (M.win and api.nvim_win_is_valid(M.win)) or M.win == here then
    -- A window of its own is not in the layout: the split is made from the place it stands in.
    if valid(M.slot) and here == M.ext then api.nvim_set_current_win(M.slot) end
    vim.cmd('rightbelow vsplit')
    M.win = api.nvim_get_current_win()
    api.nvim_set_current_win(here)
  end
  if M.marked and api.nvim_buf_is_valid(M.marked) then api.nvim_buf_clear_namespace(M.marked, marks, 0, -1) end
  api.nvim_win_call(M.win, function()
    local full = vim.fn.fnamemodify(jump.path, ':p')
    if vim.fn.fnamemodify(api.nvim_buf_get_name(0), ':p') ~= full then pcall(vim.cmd.edit, vim.fn.fnameescape(full)) end
    local buf = api.nvim_get_current_buf()
    local last = api.nvim_buf_line_count(buf)
    local from, to = math.max(1, math.min(jump.from, last)), math.max(1, math.min(jump.to, last))
    for line = from, to do
      api.nvim_buf_set_extmark(buf, marks, line - 1, 0, { line_hl_group = 'TrimWalkRange', priority = 5 })
    end
    api.nvim_win_set_cursor(0, { from, 0 })
    vim.cmd('normal! zz')
    M.marked = buf
  end)
  M.shown = jump
  if enter then api.nvim_set_current_win(M.win) end
end

--- Moves the companion to the code of the step the cursor is in, when one is open.
function M.follow()
  M.stats.follow = M.stats.follow + 1
  local state = M.state[api.nvim_get_current_buf()]
  if not state or not (M.win and api.nvim_win_is_valid(M.win)) then return end
  local jump = jump_for(state, api.nvim_win_get_cursor(0)[1])
  if jump and (not M.shown or M.shown.path ~= jump.path or M.shown.from ~= jump.from or M.shown.to ~= jump.to) then show(jump, false) end
end

local function step(direction)
  local state = M.state[api.nvim_get_current_buf()]
  local line = api.nvim_win_get_cursor(0)[1]
  local target
  if state then
    for _, s in ipairs(state.steps) do
      if direction > 0 and s > line then target = s break end
      if direction < 0 and s < line then target = s end
    end
  end
  if not target then return end
  api.nvim_win_set_cursor(0, { target, 0 })
  local jump = jump_for(state, target)
  if jump then show(jump, false) end
end

--- Enter: on a `@code` the code in the companion, with the keyboard there; on a `@run` its command in the Run pane, only
--- on this key press; elsewhere what Enter does.
local function enter(tell)
  local buf = api.nvim_get_current_buf()
  local state, line = M.state[buf], api.nvim_win_get_cursor(0)[1]
  local text = api.nvim_get_current_line()
  local name, command = text:match('^@run%s+(.-):%s*(.+)$')
  if command then return tell('trim_walk_run', name .. '\t' .. command) end
  if text:match('^@code') or text:match('^## ') then
    local jump = state and jump_for(state, line)
    if jump then return show(jump, true) end
  end
  api.nvim_feedkeys(api.nvim_replace_termcodes('<CR>', true, false, true), 'n', false)
end

--- Ticks or unticks the checklist item on the line.
local function toggle()
  local buf, line = api.nvim_get_current_buf(), api.nvim_win_get_cursor(0)[1]
  local text = api.nvim_get_current_line()
  local prefix, box = text:match('^(%s*[-*]%s)%[([ xX])%]')
  if not prefix then return api.nvim_feedkeys('x', 'n', false) end
  api.nvim_buf_set_text(buf, line - 1, #prefix + 1, line - 1, #prefix + 2, { box == ' ' and 'x' or ' ' })
end

local timers = {}
local function request(tell, buf)
  if not api.nvim_buf_is_loaded(buf) then return end
  local timer = timers[buf] or vim.uv.new_timer()
  timers[buf] = timer
  timer:stop()
  timer:start(150, 0, vim.schedule_wrap(function()
    if not api.nvim_buf_is_loaded(buf) then return end
    tell('trim_walk_model', vim.json.encode({
      path = api.nvim_buf_get_name(buf), text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), '\n'),
      cols = M.card_width(buf), theme = M.theme(),
    }))
  end))
end

--- The line `dir` (1 down, -1 up) from `line`, a drawn block (table, callout, diagram) being one step: the line past it. Inside a
--- block that is open (its source shows, the cursor in it) lines are lines. Nil at the ends.
local function hop(buf, line, dir)
  local md = require('trim.mdstyle')
  local count = api.nvim_buf_line_count(buf)
  local here = md.block_at(buf, line)
  local target = line + dir
  while target >= 1 and target <= count do
    local index = md.block_at(buf, target)
    if not index or index == here or md.inside[buf] == index then return target end
    local block = md.blocks[buf][index]
    target = dir > 0 and block.last + 1 or block.first - 1
  end
end

--- `j` and `k` over what is drawn: the count is in steps as the eye sees them (a table, a picture, a callout is one).
local function vertical(dir)
  return function()
    local buf = api.nvim_get_current_buf()
    local line = api.nvim_win_get_cursor(0)[1]
    local target = line
    for _ = 1, vim.v.count1 do
      local next = hop(buf, target, dir)
      if not next then break end
      target = next
    end
    if target == line then return '' end
    return math.abs(target - line) .. (dir > 0 and 'j' or 'k')
  end
end

--- `{` and `}`: to the next blank line that is not in a drawn block (a block is text, its own blank lines are not breaks).
local function paragraph(dir)
  return function()
    local buf = api.nvim_get_current_buf()
    local md = require('trim.mdstyle')
    local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    local count = #lines
    local function blank(l) return lines[l] ~= nil and lines[l]:match('^%s*$') ~= nil and not md.block_at(buf, l) end
    local line = api.nvim_win_get_cursor(0)[1]
    for _ = 1, vim.v.count1 do
      local target = line + dir
      while target >= 1 and target <= count and blank(target) do target = target + dir end
      while target >= 1 and target <= count and not blank(target) do target = target + dir end
      line = math.min(math.max(target, 1), count)
    end
    api.nvim_win_set_cursor(0, { line, 0 })
  end
end

--- `ge` and `gE`: into the next or previous drawn block, to edit its source.
local function enter_block(dir)
  return function()
    local buf = api.nvim_get_current_buf()
    local md = require('trim.mdstyle')
    local line = api.nvim_win_get_cursor(0)[1]
    local best
    for _, block in ipairs(md.blocks[buf] or {}) do
      if dir > 0 and block.first > line and (not best or block.first < best.first) then best = block end
      if dir < 0 and block.last < line and (not best or block.first > best.first) then best = block end
    end
    if best then api.nvim_win_set_cursor(0, { best.first, 0 }) end
  end
end

--- A click on a drawn block (table, callout, picture): its rows are virtual rows under the line before it, and a click on one goes
--- into the block, whose source shows to edit. Returns whether it did.
local function click_block()
  local pos = vim.fn.getmousepos()
  if not valid(M.ext) or pos.winid ~= M.ext or pos.line < 2 then return false end
  local buf = api.nvim_win_get_buf(M.ext)
  local md = require('trim.mdstyle')
  -- The rows of a block are drawn under the line before it, and nvim reports a click on them as on the line after the block:
  -- the block that ends just above that line, clicked below the text of the line before it and above the text of this one.
  local index = md.block_at(buf, pos.line - 1)
  local block = index and md.blocks[buf][index]
  if not block or block.last ~= pos.line - 1 or block.first < 2 then return false end
  local text = vim.fn.screenpos(M.ext, block.first - 1, 1).row
  local after = vim.fn.screenpos(M.ext, pos.line, 1).row
  if text == 0 or after == 0 or pos.winrow <= text or pos.winrow >= after then return false end
  api.nvim_win_set_cursor(M.ext, { block.first, 0 })
  return true
end

local into_block = false

--- Keys and window options of a walkthrough buffer, bound where it is shown.
local function bind(tell, buf)
  if vim.b[buf].trim_walk_bound then return end
  vim.b[buf].trim_walk_bound = true
  -- Opened past the front matter, on the title.
  if api.nvim_get_current_buf() == buf and api.nvim_win_get_cursor(0)[1] == 1 then
    local last = M.front_range(api.nvim_buf_get_lines(buf, 0, -1, false))
    if last > 0 then pcall(api.nvim_win_set_cursor, 0, { math.min(last + 1, api.nvim_buf_line_count(buf)), 0 }) end
  end
  local function map(lhs, fn, desc) vim.keymap.set('n', lhs, fn, { buffer = buf, silent = true, desc = desc }) end
  map(']]', function() step(1) end, 'Walkthrough: next step')
  -- Drawn blocks are one step for j and k, and not paragraph breaks for { and }; ge and gE go into one to edit it.
  for _, mode in ipairs({ 'n', 'x', 'o' }) do
    for _, key in ipairs({ 'j', '<Down>' }) do
      vim.keymap.set(mode, key, vertical(1), { buffer = buf, expr = true, silent = true, desc = 'Walkthrough: down' })
    end
    for _, key in ipairs({ 'k', '<Up>' }) do
      vim.keymap.set(mode, key, vertical(-1), { buffer = buf, expr = true, silent = true, desc = 'Walkthrough: up' })
    end
  end
  for _, mode in ipairs({ 'n', 'x' }) do
    vim.keymap.set(mode, '}', paragraph(1), { buffer = buf, silent = true, desc = 'Walkthrough: next paragraph' })
    vim.keymap.set(mode, '{', paragraph(-1), { buffer = buf, silent = true, desc = 'Walkthrough: previous paragraph' })
  end
  map('ge', enter_block(1), 'Walkthrough: into the next block')
  map('gE', enter_block(-1), 'Walkthrough: into the previous block')
  -- The window is as tall as the text, so the keys that scroll or work from the top, middle or bottom of it are Trim's: they
  -- ask for the part it shows (the cursor goes there, or the part comes to the cursor).
  for _, key in ipairs({ '<C-d>', '<C-u>', '<C-f>', '<C-b>', '<C-e>', '<C-y>', 'H', 'M', 'L' }) do
    for _, mode in ipairs({ 'n', 'x' }) do
      vim.keymap.set(mode, key, function() tell('trim_view', vim.fn.keytrans(vim.keycode(key)) .. ':' .. vim.v.count1) end,
        { buffer = buf, silent = true, desc = 'Walkthrough: ' .. key })
    end
  end
  for _, key in ipairs({ 'zt', 'zz', 'zb', 'z<CR>', 'z.', 'z-' }) do
    map(key, function() tell('trim_view', key .. ':1') end, 'Walkthrough: ' .. key)
  end
  -- A diagram that moves: pause and play, a second back or forward, from the start.
  map('g<Space>', function() tell('trim_diagram', 'toggle') end, 'Walkthrough: pause or play the diagrams')
  map('g<Left>', function() tell('trim_diagram', 'back') end, 'Walkthrough: diagrams back a second')
  map('g<Right>', function() tell('trim_diagram', 'forward') end, 'Walkthrough: diagrams forward a second')
  map('g<Home>', function() tell('trim_diagram', 'restart') end, 'Walkthrough: diagrams from the start')
  map('[[', function() step(-1) end, 'Walkthrough: previous step')
  map('<CR>', function() enter(tell) end, 'Walkthrough: the code, or run')
  map('x', toggle, 'Walkthrough: tick the item')
  map('za', function() M.fold_cards('toggle') end, 'Walkthrough: open or close the card')
  map('zo', function() M.fold_cards('open') end, 'Walkthrough: open the card')
  map('zc', function() M.fold_cards('close') end, 'Walkthrough: close the card')
  map('zR', function() M.fold_cards('open_all') end, 'Walkthrough: open all cards')
  map('zM', function() M.fold_cards('close_all') end, 'Walkthrough: close all cards')
end

--- Starts watching for walkthroughs: dressing them as they open and change, and the companion following the cursor.
function M.setup(tell)
  local g = api.nvim_create_augroup('TrimWalk', { clear = true })
  M.tell = tell
  -- A click on a drawn block goes into it (nvim has put the cursor on the line before it, the click being on rows that belong to
  -- that line), and the drag and release that follow it are not a selection. Clicks are otherwise nvim's own.
  local pending = false
  local function after_click()
    if not pending then return end
    pending = false
    into_block = click_block()
  end
  vim.on_key(function(key, typed)
    local name = vim.fn.keytrans(typed ~= '' and typed or key)
    if name == '<LeftMouse>' then
      -- nvim has not moved the cursor yet: it is looked at when it has (or, if the click was where it was, a moment later).
      pending = true
      vim.defer_fn(after_click, 25)
    elseif name == '<LeftDrag>' or name == '<LeftRelease>' then
      -- Once the click they follow is settled (it may not be, when they come at once), a click that went into a block is not a
      -- selection.
      vim.defer_fn(function()
        after_click()
        if into_block and vim.fn.mode():sub(1, 1) == 'v' then
          api.nvim_feedkeys(api.nvim_replace_termcodes('<Esc>', true, false, true), 'n', false)
        end
        if name == '<LeftRelease>' then into_block = false end
      end, 40)
    end
  end, api.nvim_create_namespace('trim_walk_mouse'))
  api.nvim_create_autocmd('CursorMoved', { group = g, callback = function() if pending then vim.schedule(after_click) end end })
  -- A walkthrough is shown whole in a window of its own (see above), and steps aside when another file comes into it.
  api.nvim_create_autocmd('BufWinEnter', {
    group = g, pattern = '*.walk.md', callback = function(event) vim.schedule(function() M.open_external(event.buf) end) end,
  })
  api.nvim_create_autocmd('BufEnter', { group = g, callback = function() vim.schedule(M.check_external) end })
  api.nvim_create_autocmd('WinClosed', {
    group = g,
    callback = function(event)
      if tonumber(event.match) == M.ext then
        -- Quit: the walkthrough is where it was, scrolled by nvim as any text, until another file comes and goes.
        M.suppressed = M.shown
        vim.schedule(M.close_external)
      end
    end,
  })
  api.nvim_create_autocmd({ 'WinResized', 'VimResized', 'TextChanged', 'TextChangedI' }, {
    group = g, callback = function() if M.shown then vim.schedule(function() M.fit_external(M.shown) end) end end,
  })
  api.nvim_create_autocmd({ 'BufReadPost', 'BufEnter', 'BufWritePost', 'FileChangedShellPost', 'TextChanged', 'InsertLeave' }, {
    group = g, pattern = '*.walk.md',
    callback = function(event)
      bind(tell, event.buf)
      if event.event == 'BufEnter' then
        vim.wo.wrap, vim.wo.linebreak, vim.wo.breakindent = true, true, true
        vim.wo.conceallevel = 2
      end
      request(tell, event.buf)
    end,
  })
  -- The code a walkthrough points at changed: its marks (changed since written) are drawn again.
  api.nvim_create_autocmd('BufWritePost', {
    group = g,
    callback = function(event)
      if event.file:match('%.walk%.md$') then return end
      for buf in pairs(M.state) do request(tell, buf) end
    end,
  })
  api.nvim_create_autocmd({ 'CursorMoved', 'CursorMovedI' }, {
    group = g, pattern = '*.walk.md', callback = function(event) M.front_cursor(event.buf) end,
  })
  -- The code beside follows the cursor, but not while the window scrolls (the cursor is being carried along): opening files
  -- and moving marks in a second window each step is what a scroll would stutter on. It catches up when the scroll stops.
  api.nvim_create_autocmd('CursorMoved', {
    group = g, pattern = '*.walk.md',
    callback = function(event)
      if require('trim.mdstyle').scrolled(event.buf, 'follow') then
        M.follow_timer = M.follow_timer or vim.uv.new_timer()
        M.follow_timer:stop()
        M.follow_timer:start(require('trim.mdstyle').SCROLL_PAUSE, 0, vim.schedule_wrap(M.follow))
      else
        M.follow()
      end
    end,
  })
  -- The cards are as wide as the window: drawn again when it changes (or a split opens beside it).
  api.nvim_create_autocmd({ 'WinResized', 'WinNew', 'WinClosed' }, {
    group = g,
    callback = function()
      vim.schedule(function()
        for buf in pairs(M.models) do
          if api.nvim_buf_is_loaded(buf) and M.last_width and M.last_width[buf] ~= M.card_width(buf) then M.refresh(buf) end
        end
      end)
    end,
  })
  api.nvim_create_autocmd('BufWipeout', {
    group = g, pattern = '*.walk.md', callback = function(event) M.state[event.buf] = nil end,
  })
  api.nvim_create_user_command('TrimWalk', function(opts) tell('trim_walk', opts.args) end, {
    nargs = '?', complete = 'file', desc = 'Walkthroughs: choose one, or open a file',
  })
  vim.keymap.set('n', '<Plug>(trim-walk)', function() tell('trim_walk', '') end, { desc = 'Walkthroughs' })
  -- Walkthroughs already open (restored before this ran) are dressed too.
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) and api.nvim_buf_get_name(buf):match('%.walk%.md$') then
      bind(tell, buf)
      request(tell, buf)
      if api.nvim_get_current_buf() == buf then M.open_external(buf) end
    end
  end
end

--- `text` as the highlighted blocks the hover documentation draws (JSON), by the file type of `path`.
function M.code(path, text)
  local filetype = vim.filetype.match({ filename = path }) or ''
  return require('trim.docs').encode('```' .. filetype .. '\n' .. text .. '\n```', filetype)
end

return M
