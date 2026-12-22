-- scm.lens — what the tests saw, shown in a diff, calm by default:
--   Signal   a mark in the gutter, only where it matters: ◆ the line behaves
--            differently than before, ⚠ no test runs this changed line
--   Whisper  one faint value at the end of the cursor's line
--   Rollout  a drawer under the cursor's line: Space peeks at the value
--            before and after, Space again opens every run, what the line
--            printed and why; Esc folds it
--   Ribbon   one row at the bottom of the diff: the last output at or above
--            the cursor, and the line that printed it; or, for a file
--            edited since it was traced, that it was
-- The Facts come from a source (by default the DCP data in the repository's
-- DCP store, read by scm.dcp), for a diff of any Change Group: committed
-- changes, and staged and unstaged ones when a producer stored data for the
-- working copy.
local Facts = require('scm.facts')
local M = {}
local ns = vim.api.nvim_create_namespace('scm.lens')

local auto_explanation
local source -- function(entry, done): the Facts of a repository's branch
-- What `n` and `N` do in a diff opened from a Story: go to the next or
-- previous Step. Set by the workspace; false when there is no Story.
M.navigate = nil

function M.highlights()
  for name, spec in pairs({
    ScmWhisper = {fg = '#7f8590', italic = true},
    ScmWhisperGuess = {fg = '#9b8a6a', italic = true},
    ScmSignDiffers = {fg = '#73ade9'},
    ScmSignUntested = {fg = '#d9a35c'},
    ScmRolloutLabel = {fg = '#7f8590'},
    ScmRolloutHeading = {fg = '#8c96a5', bold = true},
    ScmRolloutBefore = {fg = '#a08c8c'},
    ScmRolloutValue = {fg = '#9fc4e8'},
    ScmRolloutTest = {fg = '#a0a6b0'},
    ScmRolloutOutput = {fg = '#7fc9c0'},
    ScmFlowBefore = {fg='#ffabb7'}, ScmFlowAfter = {fg='#83efca'},
    ScmRolloutText = {fg = '#b4b9c2'},
    ScmRolloutGuess = {fg = '#9b8a6a', italic = true},
    ScmRolloutWarn = {fg = '#d9a35c'},
    ScmRibbon = {fg = '#7fc9c0', bg = '#1d2430'},
    ScmRibbonWhere = {fg = '#7f8590', bg = '#1d2430'},
  }) do
    spec.default = true
    vim.api.nvim_set_hl(0, name, spec)
  end
end

local function lens_of(view)
  return view and view.lens
end

-- Give a view its rows' Facts: `now` after the change, `was` before it.
local function place(view, facts)
  local spec = view.spec
  local head = (facts.head or {})[spec.path] or {}
  local base = (facts.base or {})[spec.orig or spec.path] or {}
  local old = Facts.pair(view.meta, view.hunks)
  -- A file edited since its data was stored: say so, rather than show nothing.
  local stale = (facts.stale or {})[spec.path] and spec.path or nil
  local lens = {now = {}, was = {}, level = 0, revision = view.revision, stale = stale}
  local any = stale ~= nil
  for row, line in ipairs(view.meta) do
    lens.now[row] = line.new and Facts.normalise(head[line.new]) or nil
    lens.was[row] = old[row] and Facts.normalise(base[old[row]]) or nil
    lens.marked = lens.marked or lens.now[row] ~= nil or lens.was[row] ~= nil
  end
  any = any or lens.marked
  view.lens = any and lens or nil
end

-- The Signal in the gutter of a row: '' when the diff has no Facts, so the
-- gutter stays as narrow as before.
function M.sign(view, row)
  local lens = lens_of(view)
  if not (lens and lens.marked) then return '' end
  local fact = lens.now[row]
  if fact and fact.differs then return '%#ScmSignDiffers#◆' end
  if fact and fact.untested then return '%#ScmSignUntested#⚠' end
  return ' '
end

local function close_ribbon(lens)
  if lens.ribbon and vim.api.nvim_win_is_valid(lens.ribbon) then pcall(vim.api.nvim_win_close, lens.ribbon, true) end
  lens.ribbon = nil
end

local function draw_ribbon(view, lens, win, row)
  local shown = lens.level < 2 and Facts.ribbon(lens.now, row)
  if not shown and lens.stale then
    shown = {text = 'edited since the tests last ran it', row = row, stale = true}
  end
  if not shown or vim.api.nvim_win_get_height(win) < 4 then close_ribbon(lens); return end
  local line = view.meta[shown.row]
  local where = shown.stale and (' %s '):format(vim.fs.basename(view.spec.path))
    or (' %s:%d '):format(vim.fs.basename(view.spec.path), line and line.new or 0)
  local width = math.max(10, vim.api.nvim_win_get_width(win) - 2)
  local said = (shown.stale and ' ' or ' › ') .. shown.text
  local room = width - vim.fn.strdisplaywidth(where)
  said = require('scm.ui').truncate(said, math.max(4, room))
  local text = said .. (' '):rep(math.max(0, room - vim.fn.strdisplaywidth(said))) .. where
  if not (lens.ribbon_buf and vim.api.nvim_buf_is_valid(lens.ribbon_buf)) then
    lens.ribbon_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[lens.ribbon_buf].bufhidden = 'wipe'
  end
  local buf = lens.ribbon_buf
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {text})
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, {end_col = #said, hl_group = shown.stale and 'ScmRibbonWhere'
    or shown.stream == 2 and 'ScmRolloutWarn' or 'ScmRibbon'})
  vim.api.nvim_buf_set_extmark(buf, ns, 0, #said, {end_col = #text, hl_group = 'ScmRibbonWhere'})
  local config = {relative = 'win', win = win, row = vim.api.nvim_win_get_height(win) - 1, col = 0, width = width,
    height = 1, focusable = false, style = 'minimal', zindex = 40, noautocmd = true}
  if lens.ribbon and vim.api.nvim_win_is_valid(lens.ribbon) then
    config.noautocmd = nil
    vim.api.nvim_win_set_config(lens.ribbon, config)
  else
    lens.ribbon = vim.api.nvim_open_win(buf, false, config)
    vim.wo[lens.ribbon].winhighlight = 'Normal:ScmRibbon'
  end
end

local function virt(pieces)
  return vim.tbl_map(function(piece) return {piece[1], piece[2]} end, pieces)
end

-- Draw what the cursor's row shows: the Whisper, or the Rollout, and the Ribbon.
function M.update(win)
  win = win or vim.api.nvim_get_current_win()
  if not vim.api.nvim_win_is_valid(win) then return end
  local buf = vim.api.nvim_win_get_buf(win)
  local view = M.find and M.find(buf)
  local lens = lens_of(view)
  if not lens then return end
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  local row = vim.api.nvim_win_get_cursor(win)[1]
  if lens.row ~= row then lens.row, lens.level = row, 0 end
  local now, was = lens.now[row], lens.was[row]
  if lens.level == 0 then
    local fact = now or was
    local gist = auto_explanation and fact and fact.why and fact.why.gist
    if gist then
      local width = math.min(96, vim.api.nvim_win_get_width(win) - 12)
      local lines = {{{'  ' .. gist, 'ScmRolloutText'}}}
      if width >= 60 and fact.why.before then
        lines = require('scm.review.pane').compare(fact.why.before, gist, width)
      end
      if width >= 40 and fact.why.detail then
        local parts = require('scm.ui').wrap(fact.why.detail, width)
        for i=1,math.min(3,#parts) do
          lines[#lines+1] = {{parts[i] .. (i==3 and #parts>3 and '…' or ''), 'ScmRolloutText'}}
        end
      end
      vim.api.nvim_buf_set_extmark(buf, ns, row - 1, 0, {virt_lines=lines})
    end
    local whisper = Facts.whisper(now, was)
    if whisper then
      table.insert(whisper, 1, {'   ', 'ScmWhisper'})
      vim.api.nvim_buf_set_extmark(buf, ns, row - 1, 0, {virt_text = virt(whisper), virt_text_pos = 'eol',
        hl_mode = 'combine'})
    end
  else
    local rows = lens.level == 1 and {Facts.peek(now, was)} or Facts.rollout(now, was) or {}
    local lines = {}
    for _, pieces in ipairs(rows) do
      local line = virt(pieces)
      table.insert(line, 1, {'      ', 'ScmRolloutLabel'})
      lines[#lines + 1] = line
    end
    if #lines > 0 then
      vim.api.nvim_buf_set_extmark(buf, ns, row - 1, 0, {virt_lines = lines})
    end
  end
  draw_ribbon(view, lens, win, row)
end

-- Space: peek, then open the Rollout under the cursor's row.
function M.unfold(win)
  win = win or vim.api.nvim_get_current_win()
  local view = M.find and M.find(vim.api.nvim_win_get_buf(win))
  local lens = lens_of(view)
  if not lens then return false end
  local row = vim.api.nvim_win_get_cursor(win)[1]
  if not (lens.now[row] or lens.was[row]) then return false end
  lens.row = row
  lens.level = math.min(lens.level + 1, Facts.rollout(lens.now[row], lens.was[row]) and 2 or 1)
  M.update(win)
  return true
end

-- Esc: fold the Rollout.
function M.fold(win)
  win = win or vim.api.nvim_get_current_win()
  local view = M.find and M.find(vim.api.nvim_win_get_buf(win))
  local lens = lens_of(view)
  if not lens or lens.level == 0 then return false end
  lens.level = 0
  M.update(win)
  return true
end

-- Whether the Rollout under the cursor is folded (0), peeking (1) or open (2).
function M.level(buf)
  local lens = lens_of(M.find and M.find(buf))
  return lens and lens.level or 0
end

-- The next (1) or previous (-1) row whose Signal is `kind` ("differs" or
-- "untested"), wrapping around.
function M.jump(kind, direction, win)
  win = win or vim.api.nvim_get_current_win()
  local view = M.find and M.find(vim.api.nvim_win_get_buf(win))
  local lens = lens_of(view)
  if not lens then return false end
  local rows = {}
  for row = 1, #view.meta do
    if lens.now[row] and lens.now[row][kind] then rows[#rows + 1] = row end
  end
  if #rows == 0 then
    vim.notify(kind == 'differs' and 'SCM: no line here behaves differently than before'
      or 'SCM: every changed line here is run by a test', vim.log.levels.INFO)
    return false
  end
  local at = vim.api.nvim_win_get_cursor(win)[1]
  local target = direction > 0 and rows[1] or rows[#rows]
  if direction > 0 then
    for _, row in ipairs(rows) do if row > at then target = row; break end end
  else
    for i = #rows, 1, -1 do if rows[i] < at then target = rows[i]; break end end
  end
  vim.api.nvim_win_set_cursor(win, {target, 0})
  vim.api.nvim_win_call(win, function() vim.cmd('normal! zz') end)
  return true
end

local function redraw(view)
  for _, win in ipairs(vim.fn.win_findbuf(view.buf)) do
    pcall(vim.api.nvim__redraw, {win = win, statuscolumn = true, valid = false})
    M.update(win)
  end
end

local GROUPS = {committed = true, staged = true, changes = true, story = true, story_index = true}
local function entry_of(view)
  local spec = view.spec
  if not GROUPS[spec.group] or not spec.base or not spec.repo then return nil end
  return {path = spec.repo, comparison_base = spec.base, view = spec.group}
end

-- Ask for the Facts of a diff's branch, and show them once they arrive.
-- Only the newest answer for a view is used.
function M.attach(view)
  if not source then return end
  local entry = entry_of(view)
  if not entry then M.detach(view); return end
  local request = {}
  view.lens_request = request
  source(entry, vim.schedule_wrap(function(facts)
    if view.lens_request ~= request or not vim.api.nvim_buf_is_valid(view.buf) then return end
    local before = view.lens
    if before then close_ribbon(before) end
    if facts then place(view, facts) else view.lens = nil end
    -- A drawer open on a row stays open when the diff is read again.
    if before and view.lens then view.lens.row, view.lens.level = before.row, before.level end
    redraw(view)
  end))
end

function M.detach(view)
  local lens = lens_of(view)
  if lens then close_ribbon(lens) end
  view.lens = nil
end

-- Bind the keys of the Lens in a diff's buffer. A key does its usual work
-- where the Lens has nothing to do.
function M.keys(buf)
  if not source then return end
  local function key(lhs, run, fallback)
    vim.keymap.set('n', lhs, function()
      if run() or not fallback then return end
      if lhs == '<Space>' then
        vim.api.nvim_feedkeys(fallback, 'ni', false)
        return
      end
      -- `n` with no search to repeat says so, as it does anywhere else.
      local ok, err = pcall(vim.cmd.normal, {fallback, bang = true})
      if not ok then vim.notify((tostring(err):gsub('^.-(E%d+:)', '%1')), vim.log.levels.ERROR) end
    end, {buffer = buf, nowait = lhs ~= '<Space>'})
  end
  key('<Space>', function() return M.unfold() end, ' ')
  key('<Esc>', function() return M.fold() end)
  key(']d', function() return M.jump('differs', 1) end)
  key('[d', function() return M.jump('differs', -1) end)
  key(']u', function() return M.jump('untested', 1) end)
  key('[u', function() return M.jump('untested', -1) end)
  key('n', function() return M.navigate and M.navigate(1) end, 'n')
  key('N', function() return M.navigate and M.navigate(-1) end, 'N')
  key('x', function() return M.navigate and M.navigate(0) end)
  vim.api.nvim_create_autocmd({'CursorMoved', 'WinResized', 'BufWinEnter'}, {buffer = buf, callback = function()
    M.update(vim.api.nvim_get_current_win())
  end})
  vim.api.nvim_create_autocmd('BufWinLeave', {buffer = buf, callback = function()
    local lens = lens_of(M.find and M.find(buf))
    if lens then close_ribbon(lens) end
  end})
end

-- `opts` is the `facts` option: a function(entry, done) giving a branch's
-- Facts, false for none, or nil for the DCP data in the repository. `find`
-- gives a buffer's diff view.
function M.setup(opts, find, automatic)
  M.find, auto_explanation = find, automatic
  if opts == false then source = nil
  elseif type(opts) == 'function' then source = opts
  else source = function(entry, done) require('scm.dcp').facts(entry, done) end end
  M.highlights()
end

return M
