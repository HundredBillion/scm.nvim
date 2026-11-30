-- A Story stored as DCP data: a commit under refs/dcp/<head>/<base> in the
-- DCP store (.git/dcp, a git repository of its own) whose tree holds
-- story/<id>.json, anchors.json and counts.json. scm.dcp reads it with plain
-- git and tells it as a Story.
vim.env.XDG_CACHE_HOME, vim.env.XDG_DATA_HOME = vim.fn.tempname(), vim.fn.tempname()
vim.opt.runtimepath:prepend(vim.uv.cwd())
local Dcp = require('scm.dcp')
local root = vim.fn.tempname()
vim.fn.mkdir(root .. '/src', 'p')
root = vim.uv.fs_realpath(root)
local function git(input, ...)
  local result = vim.system(vim.list_extend({'git', '-C', root}, {...}), {text=true, stdin=input}):wait()
  assert(result.code == 0, result.stderr)
  return vim.trim(result.stdout)
end
git(nil, 'init', '-b', 'main')
git(nil, 'config', 'user.email', 'test@example.com')
git(nil, 'config', 'user.name', 'Test')
vim.fn.writefile({'one'}, root .. '/src/geometry.rs')
git(nil, 'add', '.')
git(nil, 'commit', '-m', 'initial')
local base = git(nil, 'rev-parse', 'HEAD')
local body = {}
for i = 1, 30 do body[i] = 'line ' .. i end
vim.fn.writefile(body, root .. '/src/geometry.rs')
git(nil, 'commit', '-am', 'change')
local head = git(nil, 'rev-parse', 'HEAD')
local blob = git(nil, 'rev-parse', 'HEAD:src/geometry.rs')
local store = root .. '/.git/dcp'
assert(vim.system({'git', 'init', '-q', '--bare', store}):wait().code == 0)
local function stored(input, ...)
  -- The store has no config of its own: give its commits an identity, as producers do.
  local result = vim.system(vim.list_extend({'git', '--git-dir', store}, {...}), {text=true, stdin=input,
    env={GIT_AUTHOR_NAME='DCP', GIT_AUTHOR_EMAIL='dcp@invalid', GIT_COMMITTER_NAME='DCP',
      GIT_COMMITTER_EMAIL='dcp@invalid'}}):wait()
  assert(result.code == 0, result.stderr)
  return vim.trim(result.stdout)
end

-- What a producer stored. The predicted story is older; an authored one wins.
local function story(kind, title)
  return {
    id = kind, gist = 'Tests run a helper instead of a shell.',
    groups = {
      {id='g2', order=2, orderBasis='run', title='Second', gist='', dependsOn={}, hunks={}, steps={}},
      {id='g1', order=1, orderBasis='run', title=title, gist='', dependsOn={}, hunks={},
        steps={{id='st1', order=1, name='child_command', anchor='afn', lines={'a20'}}}},
    },
    ungrouped = {},
    callTrees = {
      g1 = {{id='n0', name='cargo test', kind='entry', changed=false, context=true, edge='call', children={
        {id='n1', name='absent_or_unusable', kind='test', changed=false, context=false, edge='call', count=3, children={
          {id='n2', name='child_command', kind='function', changed=true, context=false, edge='call', count=3,
            anchor='afn', step='st1', children={
              {id='n3', name='sprite-test-child', kind='process', changed=false, context=false, edge='process',
                children={}},
            }},
        }},
      }}},
      g2 = {{id='m1', name='main', kind='function', changed=true, context=false, edge='call', children={}}},
    },
    provenance = {kind=kind, producer={name='test'}, created=kind == 'authored' and '2026-11-27T01:00:00Z'
      or '2026-11-27T00:00:00Z'},
  }
end
local function write(text) return stored(text, 'hash-object', '-w', '--stdin') end
local stories = stored(('100644 blob %s\tpredicted.json\n100644 blob %s\tauthored.json\n'):format(
  write(vim.json.encode(story('predicted', 'Guessed'))), write(vim.json.encode(story('authored', 'Tests run a helper')))),
  'mktree')
local anchors = write(vim.json.encode({afn={blob=blob, range={19, 0, 20, 0}}, a20={blob=blob, range={19, 0, 20, 0}}}))
local counts = write(vim.json.encode({runs={}, lines={}, untested={'a20'}}))
local manifest = write(vim.json.encode({storageVersion=1, protocolVersion='2026-11-27', base=base, head=head}))
local tree = stored(('100644 blob %s\tanchors.json\n100644 blob %s\tcounts.json\n100644 blob %s\tmanifest.json\n040000 tree %s\tstory\n')
  :format(anchors, counts, manifest, stories), 'mktree')
local commit = stored(nil, 'commit-tree', tree, '-m', 'dcp: ' .. base .. '..' .. head)
stored(nil, 'update-ref', ('refs/dcp/%s/%s'):format(head, base), commit)

local function read(entry)
  local result, finished
  Dcp.story(entry, function(raw) result, finished = raw, true end)
  assert(vim.wait(5000, function() return finished end), 'the reader answers')
  return result
end

local raw = read({path=root, comparison_base=base})
local told = assert(require('scm.story').normalise(raw), 'the stored story is a Story')
assert(told.gist == 'Tests run a helper instead of a shell.', 'the gist is kept')
assert(#told.chapters == 2 and told.chapters[1].title == 'Tests run a helper',
  'the authored story is told, its groups in their order')
local steps = told.chapters[1].steps
local function step(name)
  for _, s in ipairs(steps) do if s.name == name then return s end end
end
assert(#steps == 4 and steps[1].name == 'cargo test', 'the call tree is told outermost first, in the order it runs')
assert(step('cargo test').kind == 'context' and step('cargo test').depth == 0, 'unchanged context stays context')
assert(step('absent_or_unusable').depth == 1 and step('absent_or_unusable').runs == 3, 'a call keeps its depth and count')
local child = step('child_command')
assert(child.kind == 'changed' and child.depth == 2, 'a changed call is a changed step')
assert(child.path == 'src/geometry.rs' and child.line == 20, 'an anchor becomes a path and a line: '
  .. tostring(child.path) .. ':' .. tostring(child.line))
assert(child.untested == 1, 'a changed line no run reached is counted')
assert(step('sprite-test-child').kind == 'process' and step('sprite-test-child').depth == 3, 'a process is a process')

-- No DCP data for this branch, or no repository at all: no Story, no error.
assert(read({path=root, comparison_base=head}) == nil, 'another base has no story')
assert(read({path=vim.fn.tempname()}) == nil, 'a folder that is not a repository has no story')
print('dcp ok')
