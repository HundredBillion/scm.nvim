-- scm.facts — what a changed line did when the tests ran, as plain data: the
-- runs that reached it, the values it held, what it printed, and why it was
-- written. A Fact is the same whichever producer recorded it (a DCP tracer,
-- or an Explainer's prediction):
--   runs        how many times the tests ran the line
--   untested    true for a changed line that no test reached
--   differs     true when the line behaves differently than before
--   divergence  one line: how it first behaved differently
--   executions  {{test, attempt, iteration, values = {{name, repr, type, write}...}}...}
--   output      {{text, stream, test, exact}...}: what the line printed
--   why         {gist, before, detail, predicted = {when, values = {{name, repr}...}}}
-- This module checks Facts, pairs each row of a diff with the line before
-- the change, and says what each part of the diff shows: the Signal in the
-- gutter, the Whisper at the end of the cursor's line, the Rollout under it
-- and the Ribbon at the bottom.
local Ui = require('scm.ui')
local M = {}

-- The longest a value, an output line and an explanation may be, in characters.
M.VALUE, M.OUTPUT, M.TEXT = 60, 120, 400
-- The most executions and output lines a Rollout lists.
M.EXECUTIONS, M.OUTPUTS = 6, 4
-- The most values one execution keeps.
local VALUES = 8

local function text(value, limit)
  if type(value) ~= 'string' then return nil end
  value = vim.trim((value:gsub('%c', ' '):gsub('%s+', ' ')))
  if value == '' then return nil end
  return Ui.truncate(value, limit)
end

local function count(value)
  if type(value) ~= 'number' or value ~= value or value < 0 then return nil end
  return math.floor(value)
end

local function list(value)
  return type(value) == 'table' and vim.islist(value) and value or {}
end

local function values(raw)
  local kept = {}
  for _, item in ipairs(list(raw)) do
    if #kept >= VALUES then break end
    if type(item) == 'table' then
      local name, repr = text(item.name, M.VALUE), text(item.repr, M.VALUE)
      if name and repr then
        kept[#kept + 1] = {name = name, repr = repr, type = text(item.type, 24), write = item.write == true}
      end
    end
  end
  return kept
end

-- A line's Facts as this module keeps them, or nil when there are none.
function M.normalise(raw)
  if type(raw) ~= 'table' then return nil end
  local fact = {runs = count(raw.runs), untested = raw.untested == true, differs = raw.differs == true,
    divergence = text(raw.divergence, M.TEXT), executions = {}, output = {}}
  for _, item in ipairs(list(raw.executions)) do
    if type(item) == 'table' then
      fact.executions[#fact.executions + 1] = {test = text(item.test, M.VALUE) or '?', attempt = count(item.attempt),
        iteration = count(item.iteration) or 1, values = values(item.values)}
    end
  end
  for _, item in ipairs(list(raw.output)) do
    local said = type(item) == 'table' and text(item.text, M.OUTPUT)
    if said then
      fact.output[#fact.output + 1] = {text = said, stream = item.stream == 2 and 2 or 1,
        test = text(item.test, M.VALUE), exact = item.exact ~= false}
    end
  end
  if type(raw.why) == 'table' then
    local why = raw.why
    local predicted
    if type(why.predicted) == 'table' then
      local guessed = values(why.predicted.values)
      if #guessed > 0 then predicted = {when = text(why.predicted.when, M.VALUE), values = guessed} end
    end
    fact.why = {gist = text(why.gist, M.TEXT), before = text(why.before, M.TEXT), detail = text(why.detail, M.TEXT),
      predicted = predicted}
    if not (fact.why.gist or fact.why.before or fact.why.detail or predicted) then fact.why = nil end
  end
  if not (fact.runs or fact.untested or fact.differs or fact.why or #fact.executions > 0 or #fact.output > 0) then
    return nil
  end
  return fact
end

-- The line of the old file each row of a diff stands beside: its own for an
-- unchanged or removed row, and for an added row the removed row in the same
-- place of its change (the first added line with the first removed one).
function M.pair(meta, hunks)
  local old = {}
  for row, line in ipairs(meta) do old[row] = line.old end
  for _, hunk in ipairs(hunks or {}) do
    for i = 0, math.min(hunk.removed, hunk.added) - 1 do
      local removed = meta[hunk.row + i]
      old[hunk.row + hunk.removed + i] = removed and removed.old
    end
  end
  return old
end

-- The value an execution is shown by: the first one it wrote, else what it
-- returned, else the first one it read.
function M.primary(execution)
  if not execution or #execution.values == 0 then return nil end
  for _, value in ipairs(execution.values) do
    if value.write then return value end
  end
  for _, value in ipairs(execution.values) do
    if value.name == 'return' then return value end
  end
  return execution.values[1]
end

-- The execution before the change that matches one after it: the same test
-- and iteration, else the first.
local function counterpart(before, execution)
  if not before then return nil end
  for _, other in ipairs(before.executions) do
    if execution and other.test == execution.test and other.iteration == execution.iteration then return other end
  end
  return before.executions[1]
end

local function said(value)
  return value.name .. ' = ' .. value.repr
end

-- What a row shows, from its Facts after the change (`now`) and before it
-- (`was`). A removed row has only `was`.
-- The Whisper: one faint value at the end of the line, or nil.
function M.whisper(now, was)
  local fact = now or was
  if not fact then return nil end
  local value = M.primary(fact.executions[1])
  if value then return {{said(value), 'ScmWhisper'}} end
  if fact.why and fact.why.predicted then
    return {{said(fact.why.predicted.values[1]), 'ScmWhisper'}, {'  predicted', 'ScmWhisperGuess'}}
  end
  if fact.untested then return {{'no test runs this line', 'ScmWhisperGuess'}} end
end

-- The first row of the Rollout: the value before the change, then after it.
function M.peek(now, was)
  local fact = now or was
  if not fact then return nil end
  local first = fact.executions[1]
  local after = M.primary(first)
  local pieces = {}
  if now and after then
    local before = M.primary(counterpart(was, first))
    if before then
      pieces[#pieces + 1] = {'before ', 'ScmRolloutLabel'}
      pieces[#pieces + 1] = {said(before), 'ScmRolloutBefore'}
      pieces[#pieces + 1] = {'  →  ', 'ScmRolloutLabel'}
    end
    pieces[#pieces + 1] = {(before and 'after ' or ''), 'ScmRolloutLabel'}
    pieces[#pieces + 1] = {said(after), 'ScmRolloutValue'}
  elseif after then
    pieces[#pieces + 1] = {'before ', 'ScmRolloutLabel'}
    pieces[#pieces + 1] = {said(after), 'ScmRolloutBefore'}
  elseif fact.why and fact.why.predicted then
    local guessed = {}
    for _, value in ipairs(fact.why.predicted.values) do guessed[#guessed + 1] = said(value) end
    pieces[#pieces + 1] = {'predicted ', 'ScmRolloutGuess'}
    pieces[#pieces + 1] = {table.concat(guessed, ', '), 'ScmRolloutValue'}
    if fact.why.predicted.when then pieces[#pieces + 1] = {'  when ' .. fact.why.predicted.when, 'ScmRolloutLabel'} end
  elseif fact.untested then
    pieces[#pieces + 1] = {'no test runs this line', 'ScmRolloutWarn'}
  else
    return nil
  end
  if fact.runs and fact.runs > 1 then pieces[#pieces + 1] = {'  ×' .. fact.runs, 'ScmRolloutLabel'} end
  return pieces
end

-- Every row of the open Rollout: the peek, a row per run, what the line
-- printed, and why it was written.
function M.rollout(now, was)
  local fact = now or was
  local peek = M.peek(now, was)
  if not peek and not (fact and fact.why) then return nil end
  local rows = {peek or {{'no recorded values', 'ScmRolloutLabel'}}}
  local function heading(label) rows[#rows + 1] = {{label, 'ScmRolloutHeading'}} end
  local runs = fact.executions
  if #runs > 0 then
    heading('runs')
    local width = 0
    for i = 1, math.min(#runs, M.EXECUTIONS) do width = math.max(width, vim.fn.strdisplaywidth(runs[i].test)) end
    for i = 1, math.min(#runs, M.EXECUTIONS) do
      local run = runs[i]
      local shown = {}
      for _, value in ipairs(run.values) do shown[#shown + 1] = said(value) end
      local name = run.test .. (' '):rep(width - vim.fn.strdisplaywidth(run.test))
      rows[#rows + 1] = {{'  ' .. name, 'ScmRolloutTest'}, {('  #%-3d '):format(run.iteration), 'ScmRolloutLabel'},
        {table.concat(shown, '  '), 'ScmRolloutValue'}}
    end
    if #runs > M.EXECUTIONS then
      rows[#rows + 1] = {{('  and %d more'):format(#runs - M.EXECUTIONS), 'ScmRolloutLabel'}}
    end
  end
  if #fact.output > 0 then
    heading('output')
    for i = 1, math.min(#fact.output, M.OUTPUTS) do
      local chunk = fact.output[i]
      rows[#rows + 1] = {{'  › ', 'ScmRolloutLabel'},
        {chunk.text, chunk.stream == 2 and 'ScmRolloutWarn' or 'ScmRolloutOutput'}}
    end
    if #fact.output > M.OUTPUTS then
      rows[#rows + 1] = {{('  and %d more lines'):format(#fact.output - M.OUTPUTS), 'ScmRolloutLabel'}}
    end
  end
  local why = fact.why or {}
  if why.gist or why.before or why.detail or fact.divergence then
    heading('why')
    if fact.divergence then rows[#rows + 1] = {{'  ◆ ', 'ScmSignDiffers'}, {fact.divergence, 'ScmRolloutText'}} end
    if why.gist then rows[#rows + 1] = {{'  ' .. why.gist, 'ScmRolloutText'}} end
    if why.before then rows[#rows + 1] = {{'  before: ', 'ScmRolloutLabel'}, {why.before, 'ScmRolloutText'}} end
    if why.detail then rows[#rows + 1] = {{'  ' .. why.detail, 'ScmRolloutLabel'}} end
  end
  return rows
end

-- The Ribbon at a row: the last output printed at or above it, and the row
-- that printed it. `rows` holds each row's Facts after the change.
function M.ribbon(rows, row)
  for at = row, 1, -1 do
    local fact = rows[at]
    if fact and #fact.output > 0 then
      return {text = fact.output[#fact.output].text, row = at, stream = fact.output[#fact.output].stream}
    end
  end
end

return M
