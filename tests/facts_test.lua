-- What a changed line did when the tests ran: checked like any answer, paired
-- with the line it replaced, and said in as few words as the reader asks for.
vim.opt.runtimepath:prepend(vim.uv.cwd())
local Facts = require('scm.facts')

local function execution(test, iteration, values)
  return {test = test, iteration = iteration, values = values}
end
local now = assert(Facts.normalise({
  runs = 3, differs = true, divergence = 'total() returns 0, was -30, at iteration 3',
  executions = {
    execution('test_total', 1, {{name = 'subtotal', repr = '20'}, {name = 'capped', repr = '0', write = true}}),
    execution('test_total', 2, {{name = 'capped', repr = '5', write = true}}),
  },
  output = {{text = 'discount capped at 0\n'}, {text = 'oops', stream = 2}},
  why = {gist = 'Caps the discount at the subtotal.', before = 'The discount could pass the subtotal.'},
}))
local was = assert(Facts.normalise({
  executions = {execution('test_total', 1, {{name = 'capped', repr = '-30', write = true}})},
}))

-- Facts are checked: nothing to say is no Facts, and text is cut to size.
assert(Facts.normalise(nil) == nil and Facts.normalise({}) == nil, 'a line with nothing recorded has no Facts')
local long = Facts.normalise({executions = {execution('t', 1, {{name = 'x', repr = ('y'):rep(500)}})}})
assert(vim.fn.strchars(long.executions[1].values[1].repr) <= Facts.VALUE, 'a long value is cut to size')
assert(now.output[1].text == 'discount capped at 0', 'output is one line of text')

-- An added row is paired with the removed row in the same place of its change.
local meta = {{kind = ' ', new = 1, old = 1}, {kind = '-', old = 2}, {kind = '+', new = 2}, {kind = '+', new = 3},
  {kind = ' ', new = 4, old = 3}}
local old = Facts.pair(meta, {{row = 2, removed = 1, added = 2}})
assert(old[1] == 1 and old[2] == 2 and old[3] == 2 and old[4] == nil and old[5] == 3,
  'rows pair with the old lines: ' .. vim.inspect(old))

-- The value a line is shown by is the one it wrote.
assert(Facts.primary(now.executions[1]).name == 'capped', 'the written value comes first')
assert(Facts.primary(execution('t', 1, {{name = 'a', repr = '1'}, {name = 'return', repr = '2'}})).name == 'return',
  'else what it returned')

local function joined(pieces)
  return table.concat(vim.tbl_map(function(piece) return piece[1] end, pieces or {}))
end

-- At rest: one value.
assert(joined(Facts.whisper(now, was)) == 'capped = 0', joined(Facts.whisper(now, was)))
local guessed = Facts.normalise({why = {predicted = {values = {{name = 'n', repr = '4'}}}}})
assert(joined(Facts.whisper(guessed)):find('predicted', 1, true), 'a guess always says it is one')
assert(joined(Facts.whisper(Facts.normalise({untested = true}))):find('no test', 1, true), 'an untested line says so')

-- A peek: before, then after.
local peek = joined(Facts.peek(now, was))
assert(peek:find('before capped = -30', 1, true) and peek:find('after capped = 0', 1, true) and peek:find('×3', 1, true),
  peek)
assert(joined(Facts.peek(now)):find('^capped = 0'), 'with nothing recorded before, only the value now')
assert(joined(Facts.peek(guessed)):find('^predicted n = 4'), 'a predicted value is labelled')

-- Open: every run, the output, and why.
local rows = vim.tbl_map(joined, Facts.rollout(now, was))
local all = table.concat(rows, '\n')
assert(rows[1] == peek, 'the open Rollout starts with the peek')
assert(all:find('runs', 1, true) and all:find('test_total  #1   subtotal = 20  capped = 0', 1, true)
  and all:find('#2   capped = 5', 1, true), all)
assert(all:find('› discount capped at 0', 1, true) and all:find('› oops', 1, true), 'what the line printed is listed')
assert(all:find('◆ total() returns 0', 1, true) and all:find('Caps the discount', 1, true)
  and all:find('before: The discount', 1, true), 'and why')

-- The Ribbon: the last output at or above the cursor.
local by_row = {[2] = now}
assert(Facts.ribbon(by_row, 1) == nil, 'nothing printed above the first row')
local ribbon = Facts.ribbon(by_row, 4)
assert(ribbon.text == 'oops' and ribbon.row == 2 and ribbon.stream == 2, vim.inspect(ribbon))
print('facts ok')
