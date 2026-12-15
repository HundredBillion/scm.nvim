-- A diff of committed changes shows what the tests saw, calm by default: a
-- Signal only where a line needs a look, one faint value on the cursor's
-- line, a Rollout under it on Space, and the last output in the Ribbon.
vim.env.XDG_CACHE_HOME, vim.env.XDG_DATA_HOME = vim.fn.tempname(), vim.fn.tempname()
vim.opt.runtimepath:prepend(vim.uv.cwd())
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
root = vim.uv.fs_realpath(root)
local function git(...)
  local result = vim.system(vim.list_extend({'git', '-C', root}, {...}), {text = true}):wait()
  assert(result.code == 0, result.stderr)
  return vim.trim(result.stdout)
end
git('init', '-q', '-b', 'main')
git('config', 'user.email', 'test@example.com')
git('config', 'user.name', 'Test')
local body = {}
for i = 1, 30 do body[i] = 'line ' .. i end
vim.fn.writefile(body, root .. '/cart.lua')
git('add', '.')
git('commit', '-q', '-m', 'base')
local base = git('rev-parse', 'HEAD')
body[10] = 'local capped = math.min(discount, subtotal)'
body[11] = "if capped == subtotal then print('capped') end"
table.insert(body, 20, 'return nothing_runs_this')
vim.fn.writefile(body, root .. '/cart.lua')
git('commit', '-q', '-am', 'cap')

local asked = 0
local function facts(entry, done)
  asked = asked + 1
  assert(entry.path == root and entry.comparison_base == base, 'the Facts are asked for this change')
  done({
    head = {['cart.lua'] = {
      [10] = {runs = 3, differs = true, divergence = 'capped is 20, was 50, at iteration 3', executions = {
        {test = 'test_total', iteration = 1, values = {{name = 'capped', repr = '0', write = true}}},
        {test = 'test_total', iteration = 3, values = {{name = 'capped', repr = '20', write = true}}},
      }, why = {gist = 'Caps the discount.'}},
      [11] = {runs = 3, output = {{text = 'capped', test = 'test_total'}}},
      [20] = {untested = true},
    }},
    base = {['cart.lua'] = {[10] = {executions = {
      {test = 'test_total', iteration = 1, values = {{name = 'capped', repr = '0', write = true}}},
    }}}},
  })
end
local diff = require('scm.diff')
diff.setup({facts = facts})
vim.o.columns, vim.o.lines = 120, 40
local win = vim.api.nvim_get_current_win()
local opened
diff.open({repo = root, path = 'cart.lua', file = root .. '/cart.lua', group = 'committed', base = base},
  function(buf) opened = buf end)
assert(vim.wait(5000, function() return opened end), 'the diff opens')
local buf = opened
local ns = vim.api.nvim_create_namespace('scm.lens')
local function row_of(new)
  for row, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if line == body[new] and row >= new then return row end
  end
end
local function gutter(row)
  return vim.api.nvim_eval_statusline(vim.wo[win].statuscolumn, {winid = win, use_statuscol_lnum = row}).str
end
assert(vim.wait(3000, function() return gutter(row_of(10)):find('◆', 1, true) end),
  'a line that behaves differently is marked: ' .. gutter(row_of(10)))
assert(gutter(row_of(20)):find('⚠', 1, true), 'a changed line no test runs is marked')
assert(not gutter(row_of(11)):find('[◆⚠]'), 'other lines have no mark: ' .. gutter(row_of(11)))
assert(asked == 1, 'the Facts are asked for once')

local function marks()
  local found = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {details = true})) do
    found[#found + 1] = {row = mark[2] + 1, text = mark[4].virt_text, lines = mark[4].virt_lines}
  end
  return found
end
local function text_of(chunks)
  return table.concat(vim.tbl_map(function(chunk) return chunk[1] end, chunks or {}))
end
-- At rest: only the cursor's line, with one faint value.
vim.api.nvim_win_set_cursor(win, {row_of(10), 0})
diff.ruler(win)
require('scm.lens').update(win)
local rest = marks()
assert(#rest == 1 and rest[1].row == row_of(10) and text_of(rest[1].text):find('capped = 0', 1, true),
  'the cursor line whispers its value: ' .. vim.inspect(rest))

local function press(key)
  local mapping = vim.fn.maparg(key, 'n', false, true)
  assert(type(mapping.callback) == 'function', 'mapping exists: ' .. key)
  mapping.callback()
end
assert(vim.fn.maparg('<Space>', 'n', false, true).nowait == 0,
  'Space waits for longer mappings when it is also the leader key')
-- Space peeks: before and after.
press('<Space>')
local peek = marks()
assert(#peek == 1 and #peek[1].lines == 1, 'a peek is one row')
assert(text_of(peek[1].lines[1]):find('before capped = 0  →  after capped = 0', 1, true), text_of(peek[1].lines[1]))
-- Space again opens it: every run and why.
press('<Space>')
local open = marks()[1]
local all = table.concat(vim.tbl_map(text_of, open.lines), '\n')
assert(all:find('test_total  #3   capped = 20', 1, true) and all:find('◆ capped is 20, was 50', 1, true)
  and all:find('Caps the discount', 1, true), all)
assert(require('scm.lens').level(buf) == 2, 'the Rollout is open')
press('<Esc>')
assert(require('scm.lens').level(buf) == 0 and #marks() == 1 and not marks()[1].lines, 'Esc folds it')

-- The Ribbon: the last output at or above the cursor, and where it came from.
vim.api.nvim_win_set_cursor(win, {row_of(15), 0})
require('scm.lens').update(win)
local ribbon
for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
  local line = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, 1, false)[1] or ''
  if vim.api.nvim_win_get_config(w).relative ~= '' and line:find('›', 1, true) then ribbon = line end
end
assert(ribbon and ribbon:find('› capped', 1, true) and ribbon:find('cart.lua:11', 1, true), tostring(ribbon))

-- ]d and ]u go to the next line with each Signal.
vim.api.nvim_win_set_cursor(win, {1, 0})
press(']d')
assert(vim.api.nvim_win_get_cursor(win)[1] == row_of(10), 'the next line that behaves differently')
press(']u')
assert(vim.api.nvim_win_get_cursor(win)[1] == row_of(20), 'the next untested line')

-- A diff of changes not committed yet shows Facts too; for a file edited
-- since it was traced, the Ribbon says so.
local wanted
diff.setup({facts = function(entry, done)
  wanted = entry
  done({head = {}, base = {}, stale = {['cart.lua'] = true}})
end})
vim.fn.writefile(vim.list_extend(vim.deepcopy(body), {'-- edited'}), root .. '/cart.lua')
local working
diff.open({repo = root, path = 'cart.lua', file = root .. '/cart.lua', group = 'changes', base = base},
  function(b) working = b end)
assert(vim.wait(5000, function() return working end), 'the diff of changes opens')
assert(vim.wait(3000, function() return wanted end) and wanted.view == 'changes' and wanted.comparison_base == base,
  'the Facts are asked for the working copy: ' .. vim.inspect(wanted))
local note
assert(vim.wait(3000, function()
  require('scm.lens').update(win)
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local line = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, 1, false)[1] or ''
    if vim.api.nvim_win_get_config(w).relative ~= '' and line:find('edited since', 1, true) then note = line end
  end
  return note
end), 'the Ribbon says the file was edited since')
assert(note:find('cart.lua', 1, true) and not gutter(1):find('[◆⚠]'), note)
print('lens ok')
vim.cmd('qa!')
