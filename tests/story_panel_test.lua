-- The Story in the Panel: `t` turns the Committed files into the branch's
-- Story, drawn as an indented call tree; Enter on a Step opens its diff at
-- its line and makes it the Step being read; `f` unfolds the full stack.
vim.env.XDG_CACHE_HOME, vim.env.XDG_DATA_HOME = vim.fn.tempname(), vim.fn.tempname()
vim.opt.runtimepath:prepend(vim.uv.cwd())
local root = vim.fn.tempname()
vim.fn.mkdir(root .. '/src', 'p')
root = vim.uv.fs_realpath(root)
local function git(...)
  local result = vim.system(vim.list_extend({'git', '-C', root}, {...}), {text=true}):wait()
  assert(result.code == 0, result.stderr)
end
git('init', '-b', 'main')
git('config', 'user.email', 'test@example.com')
git('config', 'user.name', 'Test')
local body = {}
for i = 1, 30 do body[i] = 'line ' .. i end
vim.fn.writefile(body, root .. '/src/geometry.rs')
vim.fn.writefile({'fn program() {}'}, root .. '/src/lib.rs')
git('add', '.')
git('commit', '-m', 'initial')
git('checkout', '-b', 'feature')
body[20] = 'changed line 20'
vim.fn.writefile(body, root .. '/src/geometry.rs')
vim.fn.writefile({'fn program() { helper() }'}, root .. '/src/lib.rs')
git('commit', '-am', 'use a helper')

-- The Story a producer would give for this branch.
local asked = {}
local function story(entry, done)
  asked[#asked + 1] = entry.path
  done({
    gist = 'Tests run a helper instead of a shell.',
    chapters = {{id='helper', title='Tests run a helper', steps={
      {id='cargo', name='cargo test', depth=0, kind='context'},
      {id='test', name='absent_or_unusable', depth=1, runs=3},
      {id='prog', name='test_event_program', depth=2, path='src/lib.rs', line=1, read=true},
      {id='child', name='child_command', depth=2, path='src/geometry.rs', line=20},
      {id='proc', name='sprite-test-child', depth=3, kind='process'},
    }}},
  })
end

vim.cmd.cd(root)
local scm = require('scm')
scm.setup({renderer='terminal', story=story})
scm.toggle()
local function panel()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.bo[vim.api.nvim_win_get_buf(win)].filetype == 'scm' then return win end
  end
end
local function lines()
  local win = panel()
  return win and vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false) or {}
end
local function shows(text)
  for i, line in ipairs(lines()) do
    if line:find(text, 1, true) then return i end
  end
end
assert(vim.wait(5000, function() return shows('geometry.rs') end), 'the Committed files are listed first')
local win = panel()
vim.api.nvim_set_current_win(win)
local function press(key)
  local mapping = vim.fn.maparg(key, 'n', false, true)
  assert(type(mapping.callback) == 'function', 'mapping exists: ' .. key)
  mapping.callback()
end

-- `t` goes from the list to the tree, then to the Story.
press('t')
press('t')
assert(vim.wait(3000, function() return shows('Tests run a helper') end), 'the Story replaces the Committed files')
assert(#asked == 1 and asked[1] == root, 'the Story is asked for once, for this repository')
assert(shows('Tests run a helper instead of a shell.'), 'the Story opens with what the change does')
assert(not shows('cargo test'), 'unchanged calls are folded away at rest')
local test_line = shows('absent_or_unusable')
assert(test_line and lines()[test_line]:find('○ absent_or_unusable', 1, true), lines()[test_line or 1])
-- What a row shows at its right edge, drawn beside its text.
local function right(line)
  local ns = vim.api.nvim_create_namespace('scm.sidebar')
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(vim.api.nvim_win_get_buf(panel()), ns, {line - 1, 0},
    {line - 1, -1}, {details=true})) do
    if mark[4].virt_text then return mark[4].virt_text[1][1] end
  end
end
assert((right(test_line) or ''):find('×3', 1, true), 'a step that ran three times says so')
-- Changed steps hang off the test with tees and an elbow; the read one is filled.
assert(lines()[shows('test_event_program')]:find('├ ● test_event_program', 1, true), lines()[shows('test_event_program')])
assert(lines()[shows('child_command')]:find('╰ ○ child_command', 1, true), lines()[shows('child_command')])
assert(lines()[shows('sprite-test-child')]:find('╰ ◌ sprite-test-child', 1, true),
  'a process the step starts is listed under it: ' .. lines()[shows('sprite-test-child')])

-- Enter on a Step opens its diff at its line, and the Step is the one being read.
vim.api.nvim_win_set_cursor(win, {shows('child_command'), 0})
press('<CR>')
local diff_win
assert(vim.wait(5000, function()
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)):find('geometry.rs', 1, true)
      and require('scm.diff').is_diff(vim.api.nvim_win_get_buf(w)) then diff_win = w; return true end
  end
end), 'the step opens the diff of its file')
assert(vim.wait(2000, function()
  return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(diff_win), vim.api.nvim_win_get_cursor(diff_win)[1] - 1,
    vim.api.nvim_win_get_cursor(diff_win)[1], false)[1] == 'changed line 20'
end), 'the cursor is on the step\'s line')
assert(vim.wait(2000, function()
  local at = shows('child_command')
  return at and lines()[at]:find('● child_command', 1, true)
end), 'the step being read is marked as such')

-- In the diff, N and n move through the Story's steps in run order, and x
-- marks the step being read.
vim.api.nvim_set_current_win(diff_win)
local function in_diff(name)
  return vim.wait(5000, function()
    local buf = vim.api.nvim_win_get_buf(diff_win)
    return vim.api.nvim_buf_get_name(buf):find(name, 1, true) and require('scm.diff').is_diff(buf)
  end)
end
press('N')
assert(in_diff('lib.rs'), 'N goes back to the step before, in its own file')
assert(vim.wait(2000, function() return lines()[shows('test_event_program')]:find('● test_event_program', 1, true)
  and lines()[shows('child_command')]:find('○ child_command', 1, true) end), 'and it is the one being read')
press('n')
assert(in_diff('geometry.rs'), 'n goes on to the next step')
press('n')
assert(in_diff('geometry.rs'), 'past the last step, n stays')
-- Moving past the last step marks nothing; x marks it read by hand.
press('x')
press('N')
assert(in_diff('lib.rs'))
assert(vim.wait(2000, function() return lines()[shows('child_command')]:find('● child_command', 1, true) end),
  'a step marked read stays filled: ' .. lines()[shows('child_command')])

-- `f` lists the full stack: unchanged calls come back.
vim.api.nvim_set_current_win(win)
press('f')
assert(vim.wait(2000, function() return shows('cargo test') end), 'the full stack shows unchanged calls')
press('f')
assert(vim.wait(2000, function() return not shows('cargo test') end), 'and folds them away again')

-- One more `t` goes back to the list.
press('t')
assert(vim.wait(2000, function() return not shows('Tests run a helper') and shows('geometry.rs') end),
  'the list comes back')
print('story panel ok')
vim.cmd('qa!')
