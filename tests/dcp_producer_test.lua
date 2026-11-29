-- The first DCP producers: `dcp trace` runs a branch's Lua tests on both
-- sides of its change and stores what the changed lines did; `dcp story`
-- stores the Story its author tells. scm.dcp reads both back.
vim.env.XDG_CACHE_HOME, vim.env.XDG_DATA_HOME = vim.fn.tempname(), vim.fn.tempname()
vim.opt.runtimepath:prepend(vim.uv.cwd())
local Store = require('dcp.store')
local root = vim.fn.tempname()
vim.fn.mkdir(root .. '/lua', 'p')
vim.fn.mkdir(root .. '/tests', 'p')
root = vim.uv.fs_realpath(root)
local function git(...)
  local result = vim.system(vim.list_extend({'git', '-C', root}, {...}), {text = true}):wait()
  assert(result.code == 0, result.stderr)
  return vim.trim(result.stdout)
end
git('init', '-q', '-b', 'main')
git('config', 'user.email', 'test@example.com')
git('config', 'user.name', 'Test')
vim.fn.writefile({
  'local M = {}',
  'function M.total(subtotal, discount)',
  '  local capped = discount',
  '  return subtotal - capped',
  'end',
  'return M',
}, root .. '/lua/calc.lua')
vim.fn.writefile({
  'vim.opt.runtimepath:prepend(vim.uv.cwd())',
  "local calc = require('calc')",
  "for _, d in ipairs({0, 5, 50}) do calc.total(20, d) end",
  "print('calc ok')",
}, root .. '/tests/calc_test.lua')
git('add', '.')
git('commit', '-q', '-m', 'base')
local base = git('rev-parse', 'HEAD')
git('checkout', '-q', '-b', 'feature')
vim.fn.writefile({
  'local M = {}',
  'function M.total(subtotal, discount)',
  -- A call to Lua code on a changed line: LuaJIT reports the line again
  -- when the call returns, and that is still one execution.
  '  local capped = math.min(discount, M.limit(subtotal))',
  "  if capped == subtotal then print('discount capped at ' .. capped) end",
  '  return subtotal - capped',
  'end',
  'function M.unused(x)',
  '  return x * 2',
  'end',
  'function M.limit(x) return x end',
  'return M',
}, root .. '/lua/calc.lua')
git('commit', '-q', '-am', 'cap the discount')
local head = git('rev-parse', 'HEAD')

-- Ids are the same on every machine.
assert(Store.anchor_id('e69de29bb2d1d6434b8b29ae775ad8c2e48c5391', {2, 0, 3, 0})
  == Store.anchor_id('e69de29bb2d1d6434b8b29ae775ad8c2e48c5391', {2, 0, 3, 0}), 'an anchor id is stable')
assert(Store.canonical({b = 1, a = {true, 'x'}, c = Store.list()}) == '{"a":[true,"x"],"b":1,"c":[]}',
  'canonical JSON sorts keys: ' .. Store.canonical({b = 1, a = {true, 'x'}, c = Store.list()}))

-- Trace the tests on both sides.
local ref, trace_ref = require('dcp.lua_tracer').trace(root, {base = base})
assert(ref == ('refs/dcp/%s/%s'):format(head, base) and trace_ref == ('refs/dcp-trace/%s/%s'):format(head, base),
  'the data is stored for this change')
assert(git('log', '-1', '--format=%an <%ae>', ref) == 'DCP <dcp@invalid>', 'DCP commits carry no one\'s name')
assert(git('rev-list', '--count', 'feature') == '2', 'the branch\'s history has no DCP commits in it')

-- And tell the Story.
require('dcp.story').store(root, {
  gist = 'The discount can no longer pass the subtotal.',
  model = 'test-model',
  chapters = {{title = 'Cap the discount', calls = {
    {name = 'calc_test', context = true, children = {
      {name = 'total', path = 'lua/calc.lua', line = 2, last = 5},
    }},
  }}, {title = 'A helper', calls = {{name = 'unused', path = 'lua/calc.lua', line = 7, last = 8}}}},
  lines = {{path = 'lua/calc.lua', line = 3, gist = 'Caps the discount at the subtotal.',
    before = 'The discount was used as given.'},
    {path = 'lua/calc.lua', line = 8, gist = 'Doubles x.', predicted = {when = 'x = 2', values = {{name = 'x', value = '2'}}}}},
}, {base = base})

local function wait(read)
  local result, finished
  read({path = root, comparison_base = base}, function(value) result, finished = value, true end)
  assert(vim.wait(10000, function() return finished end), 'the reader answers')
  return result
end

-- The Story reads back, with how often each step ran from the trace.
local story = assert(require('scm.story').normalise(wait(require('scm.dcp').story)))
assert(story.gist == 'The discount can no longer pass the subtotal.', 'the gist is kept')
local steps = story.chapters[1].steps
assert(steps[1].name == 'calc_test' and steps[1].kind == 'context', 'the test is context')
assert(steps[2].name == 'total' and steps[2].kind == 'changed' and steps[2].line == 2 and steps[2].runs == 3,
  'a changed call ran three times: ' .. vim.inspect(steps[2]))
local helper = story.chapters[2].steps[1]
assert(helper.untested == 1, 'a changed line no test reached is counted: ' .. vim.inspect(helper))

-- Every line's Facts read back.
local facts = assert(wait(require('scm.dcp').facts), 'the trace reads back')
local Facts = require('scm.facts')
local now = assert(Facts.normalise(facts.head['lua/calc.lua'][3]), 'line 3 has facts')
local was = assert(Facts.normalise(facts.base['lua/calc.lua'][3]), 'the line it replaced has facts')
assert(now.runs == 3 and #now.executions == 3, 'line 3 ran three times')
assert(Facts.primary(now.executions[3]).name == 'capped' and Facts.primary(now.executions[3]).repr == '20',
  'the value it wrote is recorded: ' .. vim.inspect(now.executions[3]))
assert(Facts.primary(was.executions[3]).repr == '50', 'and the value before the change')
assert(now.differs and now.divergence == 'capped is 20, was 50, at iteration 3', tostring(now.divergence))
assert(now.why and now.why.gist == 'Caps the discount at the subtotal.', 'why it was written is read with it')
local printed = Facts.normalise(facts.head['lua/calc.lua'][4])
assert(printed.output[1].text == 'discount capped at 20' and printed.output[1].exact,
  'output is linked to the line that printed it: ' .. vim.inspect(printed.output))
local unreached = Facts.normalise(facts.head['lua/calc.lua'][8])
assert(unreached.untested and unreached.why.predicted.values[1].repr == '2', 'an untested line keeps its guess')

-- Tracing again replaces this tracer's runs instead of piling them up.
require('dcp.lua_tracer').trace(root, {base = base})
local runs = git('ls-tree', '--name-only', ref .. ':runs')
assert(#vim.split(runs, '\n') == 2, 'one run per side per test: ' .. runs)
print('dcp producer ok')
