-- scm.story — a branch's change told in the order it runs. A Story is plain
-- Lua data, the same whichever producer wrote it (a DCP record, an
-- Explainer):
--   gist      one line: what the change does
--   pile      how many files were only renamed or formatted
--   chapters  {{id, title, steps = {{id, name, depth, kind, path, line, read, runs, untested}...}}...}
-- A Step is one call, in the order it runs; depth is how deep in the call
-- stack it is. Its kind is "changed" (the default), "context" (unchanged code
-- that joins changed calls), "process" (another program it starts) or
-- "output" (what the program printed there).
-- This module checks a Story and turns it into Panel Rows: the open Chapter
-- as an indented call tree, every other Chapter as one row.
local Ui = require('scm.ui')
local M = {}

-- The longest a name, a title and the gist may be, in characters.
M.NAME, M.TITLE, M.GIST = 48, 60, 200
local KINDS = {changed=true, context=true, process=true, output=true}
-- Unchanged calls and output are listed only in the full stack.
local QUIET = {context=true, output=true}

-- One line of text no longer than `limit`, or nil when there is none.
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

local function step(item, index, previous)
  if type(item) ~= 'table' then return nil end
  local name = text(item.name, M.NAME)
  if not name then return nil end
  -- A call is at most one level deeper than the call before it.
  local depth = math.min(count(item.depth) or 0, previous and previous.depth + 1 or 0)
  local kind = KINDS[item.kind] and item.kind or 'changed'
  return {
    id = type(item.id) == 'string' and item.id ~= '' and item.id or tostring(index),
    name = name, depth = depth, kind = kind,
    path = type(item.path) == 'string' and item.path ~= '' and item.path or nil,
    line = count(item.line),
    working = item.working == true,
    staged = item.staged == true,
    read = item.read == true,
    runs = count(item.runs),
    untested = count(item.untested),
  }
end

-- A Story as this module keeps it, or nil when it tells nothing.
function M.normalise(raw)
  if type(raw) ~= 'table' then return nil end
  local chapters = {}
  for index, item in ipairs(list(raw.chapters)) do
    if type(item) == 'table' then
      local steps = {}
      for i, value in ipairs(list(item.steps)) do
        steps[#steps + 1] = step(value, i, steps[#steps])
      end
      local title = text(item.title, M.TITLE)
      if title and #steps > 0 then
        chapters[#chapters + 1] = {
          id = type(item.id) == 'string' and item.id ~= '' and item.id or tostring(index),
          title = title, steps = steps,
        }
      end
    end
  end
  local gist = text(raw.gist, M.GIST)
  if #chapters == 0 and not gist then return nil end
  return {gist = gist, pile = count(raw.pile) or 0, chapters = chapters}
end

-- The Chapter and Step with this id, if the Story has it.
function M.find(story, id)
  for _, chapter in ipairs(story.chapters) do
    for _, s in ipairs(chapter.steps) do
      if s.id == id then return chapter, s end
    end
  end
end

-- The Steps a reader sees, each with the depth it is drawn at: a Step hidden
-- from the list takes no level, so what it called moves up under the caller
-- that is listed.
local function visible(steps, full)
  local shown, callers = {}, {}
  for _, s in ipairs(steps) do
    if full or not QUIET[s.kind] then
      while #callers > 0 and callers[#callers] >= s.depth do callers[#callers] = nil end
      shown[#shown + 1] = {step = s, depth = #callers}
      callers[#callers + 1] = s.depth
    end
  end
  return shown
end

-- Whether a later row is drawn at `level` before the tree climbs above it:
-- the caller at that level still has a call below this row.
local function more_below(shown, i, level)
  for j = i + 1, #shown do
    local depth = shown[j].depth
    if depth < level then return false end
    if depth == level then return true end
  end
  return false
end

-- The guides in front of each row, one per level: "tee" or "elbow" joins
-- the row to its caller, "pipe" is a caller's line passing by, "none" is
-- blank. The guides on the way down to the current step are lit.
local function guides(shown, current)
  for i, item in ipairs(shown) do
    local row = {}
    for level = 1, item.depth do
      local more = more_below(shown, i, level)
      local shape
      if level == item.depth then shape = more and 'tee' or 'elbow'
      else shape = more and 'pipe' or 'none' end
      row[level] = {shape = shape, lit = false}
    end
    item.guides = row
  end
  local at
  for i, item in ipairs(shown) do
    if item.step.id == current then at = i end
  end
  -- From the current step up to the outermost caller: each step's own joint
  -- is lit, and so is the line that runs down to it past its earlier siblings.
  while at and shown[at].depth > 0 do
    local level = shown[at].depth
    shown[at].guides[level].lit = true
    local caller
    for j = at - 1, 1, -1 do
      if shown[j].depth < level then caller = j; break end
      if shown[j].guides[level].shape == 'pipe' then shown[j].guides[level].lit = true end
    end
    at = caller
  end
  return shown
end

local function mark(s, current, read)
  if s.id == current then return 'now' end
  if s.kind ~= 'changed' then return s.kind end
  return (s.read or read[s.id]) and 'read' or 'unread'
end

-- The Steps a reader moves through with next and previous, in the order
-- they run: the changed ones that have a line to show.
function M.path(story)
  local steps = {}
  for _, chapter in ipairs(story.chapters) do
    for _, s in ipairs(chapter.steps) do
      if s.kind == 'changed' and s.path then steps[#steps + 1] = s end
    end
  end
  return steps
end

-- The Rows of a Story, under a Committed group at `at.depth` (its Steps one
-- level deeper, under their Chapter) in the
-- repository at `at.path`. `ui.current` is the Step being read, `ui.full`
-- lists the full stack, `ui.read` holds the ids of Steps the reader marked
-- read, and `ui.chapters` holds, by row id, whether the reader
-- opened (true) or closed (false) a Chapter. Otherwise only the Chapter being
-- read is open, or the first one before any Step is read.
function M.rows(story, ui, at)
  ui, at = ui or {}, at or {}
  local base, repo = at.depth or 0, at.path or ''
  local chosen, read = ui.chapters or {}, ui.read or {}
  local started = ui.current and M.find(story, ui.current) ~= nil
  local rows = {}
  if story.gist then
    rows[#rows + 1] = {id = 'gist:' .. repo, kind = 'gist', depth = base, label = story.gist}
  end
  for index, chapter in ipairs(story.chapters) do
    local reading, done, untested = not started and index == 1, true, 0
    for _, s in ipairs(chapter.steps) do
      if s.id == ui.current then reading = true end
      if s.kind == 'changed' and not (s.read or read[s.id]) then done = false end
      untested = untested + (s.untested or 0)
    end
    local id = 'chapter:' .. repo .. ':' .. chapter.id
    local expanded = reading
    if chosen[id] ~= nil then expanded = chosen[id] end
    rows[#rows + 1] = {
      id = id, kind = 'chapter', depth = base,
      chapter = chapter.id, label = chapter.title, expanded = expanded, done = done,
      untested = untested > 0 and untested or nil,
    }
    if expanded then
      for _, item in ipairs(guides(visible(chapter.steps, ui.full), ui.current)) do
        local s = item.step
        rows[#rows + 1] = {
          id = 'step:' .. repo .. ':' .. chapter.id .. ':' .. s.id, kind = 'step',
          depth = base + 1 + item.depth, guides = item.guides, step = s, chapter = chapter.id,
          label = s.name, mark = mark(s, ui.current, read),
          description = s.path and vim.fs.basename(s.path) or nil,
          loop = s.runs and s.runs > 1 and s.runs or nil, untested = s.untested,
        }
      end
    end
  end
  if story.pile > 0 then
    rows[#rows + 1] = {
      id = 'pile:' .. repo, kind = 'note', depth = base,
      label = ('%d files only renamed or formatted'):format(story.pile),
    }
  end
  return rows
end

-- How a Step row is drawn in text, as {text, highlight} pieces: its guides,
-- the dot that marks it, then its name. A Renderer that can draw lines and
-- boxes uses the row's fields instead.
local GUIDE = {none = '  ', pipe = '│ ', tee = '├ ', elbow = '╰ '}
local DOT = {now = '●', read = '●', unread = '○', process = '◌', context = '·', output = '›'}
M.HIGHLIGHT = {
  now = 'ScmStoryNow', read = 'ScmStoryRead', unread = 'ScmStoryUnread', process = 'ScmStoryProcess',
  context = 'ScmStoryContext', output = 'ScmStoryOutput',
}
function M.pieces(row)
  local pieces = {}
  for _, guide in ipairs(row.guides or {}) do
    pieces[#pieces + 1] = {GUIDE[guide.shape], guide.lit and 'ScmStoryPath' or 'ScmStoryGuide'}
  end
  local hl = M.HIGHLIGHT[row.mark] or 'ScmStoryUnread'
  pieces[#pieces + 1] = {DOT[row.mark] or '○', row.mark == 'now' and 'ScmStoryNowDot' or hl}
  pieces[#pieces + 1] = {' ' .. row.label, (row.mark == 'read' or row.mark == 'unread') and 'ScmStoryName' or hl}
  return pieces
end

return M
