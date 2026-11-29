-- A Story tells a branch's change in the order it runs: Chapters of related
-- changes, each a call tree of Steps. The Panel lists it in place of the
-- Committed files, drawn as an indented stack.
vim.opt.runtimepath:prepend(vim.uv.cwd())
local Story = require('scm.story')

local function sample()
  return {
    gist = "Tests stop depending on the machine's shell.",
    pile = 94,
    chapters = {
      {id='helper', title='Tests run a helper', steps={
        {id='cargo', name='cargo test', depth=0, kind='context'},
        {id='test', name='absent_or_unusable', depth=1, runs=3, untested=1},
        {id='prog', name='test_event_program', depth=2, path='src/lib.rs', line=41, read=true},
        {id='child', name='child_command', depth=2, path='src/geometry.rs', line=217},
        {id='alloc', name='new_allocated', depth=2, path='src/view.rs', line=88},
        {id='spawn', name='spawn_child', depth=3, kind='context', path='src/view.rs'},
        {id='proc', name='sprite-test-child', depth=4, kind='process'},
        {id='ready', name='prints "ready"', depth=5, kind='output'},
        {id='exit', name='PaneExit', depth=2, kind='context'},
      }},
      {id='prints', title='Helper prints once, waits', steps={
        {id='main', name='main', depth=0, path='src/child.rs', line=12, read=true},
      }},
    },
  }
end

local story = assert(Story.normalise(sample()))
assert(story.chapters[1].steps[4].name == 'child_command', 'steps keep the order they run in')

-- Rows as the Panel lists them, with the reader on child_command.
local function rows(ui)
  return Story.rows(story, vim.tbl_extend('force', {current='child'}, ui or {}), {depth=1, path='/repo'})
end
local function by_id(list)
  local found = {}
  for _, row in ipairs(list) do found[row.step and row.step.id or row.id] = row end
  return found
end

-- At rest only changed code is listed: unchanged calls and output wait for
-- the full stack, and a process that unchanged code started moves up to the
-- caller that is listed.
local calm = by_id(rows())
assert(not calm.cargo and not calm.spawn and not calm.ready and not calm.exit, 'unchanged calls are folded away')
assert(calm.test and calm.child and calm.proc, 'changed steps and processes are listed')
assert(calm.child.mark == 'now' and calm.prog.mark == 'read' and calm.alloc.mark == 'unread'
  and calm.proc.mark == 'process', 'each step is marked by where the reader is')
assert(calm.test.depth == 2 and calm.child.depth == 3 and calm.proc.depth == 4,
  'the stack is indented under its chapter, one level per call')
assert(calm.test.loop == 3 and calm.test.untested == 1, 'a step says how often it ran and what no test reached')
assert(calm.prog.description == 'lib.rs', 'a step names its file')

-- The guides that join a step to its caller: a tee while the caller has more
-- calls below, an elbow on its last call, and a pipe where an outer caller's
-- line passes by. The guides on the way to the reader are lit.
local function guides(row)
  local shown = {}
  for i, guide in ipairs(row.guides) do shown[i] = guide.shape .. (guide.lit and '*' or '') end
  return table.concat(shown, ' ')
end
assert(#calm.test.guides == 0, 'the outermost step has no guide')
assert(guides(calm.prog) == 'tee', guides(calm.prog))
assert(guides(calm.child) == 'tee*', 'the guide into the step the reader is on is lit: ' .. guides(calm.child))
assert(guides(calm.alloc) == 'elbow', 'the last listed call ends in an elbow: ' .. guides(calm.alloc))
assert(guides(calm.proc) == 'none elbow', 'no line passes a finished caller: ' .. guides(calm.proc))

-- The full stack lists everything, and the lines stay joined through it.
local full = by_id(rows({full=true}))
assert(full.cargo and full.spawn and full.ready and full.exit, 'the full stack shows unchanged calls and output')
assert(full.cargo.mark == 'context' and full.ready.mark == 'output', 'unchanged calls and output are marked as such')
assert(guides(full.test) == 'elbow*', guides(full.test))
assert(guides(full.child) == 'none tee*', guides(full.child))
assert(guides(full.alloc) == 'none tee', 'PaneExit still follows, so the line goes on: ' .. guides(full.alloc))
assert(guides(full.proc) == 'none pipe none elbow', guides(full.proc))
assert(guides(full.exit) == 'none elbow', guides(full.exit))

-- Chapters: the open one lists its steps, the others are one row each, and a
-- chapter says when it is all read.
local list = rows()
assert(list[1].kind == 'gist' and list[1].label:find('shell'), 'the Story opens with what the change does')
local chapters = vim.tbl_filter(function(row) return row.kind == 'chapter' end, list)
assert(#chapters == 2 and chapters[1].expanded and not chapters[2].expanded, 'only the chapter being read is open')
assert(chapters[2].done and not chapters[1].done, 'a chapter whose steps are all read is ticked')
assert(list[#list].kind == 'note' and list[#list].label:find('94'), 'files only renamed or formatted are counted last')
local other = by_id(Story.rows(story, {current='child', chapters={['chapter:/repo:prints']=true}}, {depth=1, path='/repo'}))
assert(other.main, 'a chapter the reader opens lists its steps too')

-- What an explainer or a stored record sends is checked like any answer.
assert(not Story.normalise(nil) and not Story.normalise({chapters={}}), 'a story with no chapters is refused')
local odd = sample()
odd.chapters[1].steps[3].depth = 9
odd.chapters[1].steps[4].name = ('x'):rep(500)
odd.chapters[1].steps[5].kind = 'mystery'
local fixed = assert(Story.normalise(odd))
assert(fixed.chapters[1].steps[3].depth == 2, 'a step is at most one call deeper than the step before it')
assert(vim.fn.strchars(fixed.chapters[1].steps[4].name) <= Story.NAME, 'a long name is cut to size')
assert(fixed.chapters[1].steps[5].kind == 'changed', 'an unknown kind is a changed step')
local fresh = Story.rows(story, {}, {depth=1, path='/repo'})
assert(fresh[2].kind == 'chapter' and fresh[2].expanded and fresh[3].kind == 'step',
  'before any step is read, the first chapter is open')
-- In the story View Mode, a branch with no Story lists its files under a note.
local Model = require('scm.model')
local entry = {path='/repo', branch='feature', files={{path='src/a.rs', commit_status='M'}}}
local listed = Model.rows({entry}, {mode='story', stories={}})
local labels = vim.tbl_map(function(row) return row.label end, listed)
assert(vim.tbl_contains(labels, 'No Story for this branch yet') and vim.tbl_contains(labels, 'a.rs'),
  'with no Story the files are still listed: ' .. table.concat(labels, ', '))
local told = Model.rows({entry}, {mode='story', stories={['/repo']=story}})
assert(vim.tbl_contains(vim.tbl_map(function(row) return row.label end, told), 'Tests run a helper'),
  'with a Story the Committed group tells it')
print('story ok')
