vim.opt.runtimepath:prepend(vim.uv.cwd())
local Store = require('dcp.store')
local Story = require('dcp.story')
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')

local function git(...)
  local out, err = Store.git(root, {...})
  assert(out, err)
  return out
end

local function worker(action, input)
  local result = vim.system({vim.v.progpath, '-l', 'bin/dcp-story-worker.lua', action},
    {stdin = vim.json.encode(input), text = true}):wait()
  assert(result.code == 0, result.stderr)
  return vim.json.decode(result.stdout)
end

git('init', '-q', '-b', 'main')
git('config', 'user.name', 'Test')
git('config', 'user.email', 'test@example.com')
local obsolete = root .. '/a-old.txt'
local old = {}
for i = 1, 800 do old[i] = ('Obsolete row %d %s'):format(i, string.rep('x', 40)) end
vim.fn.writefile(old, obsolete)
vim.fn.writefile({'-- a/header-lookalike'}, root .. '/z-file.txt')
git('add', '.')
git('commit', '-qm', 'base')
local base = git('rev-parse', 'HEAD')

vim.fn.writefile({'++ b/header-lookalike'}, root .. '/z-file.txt')
assert(vim.uv.fs_unlink(obsolete))
local at = worker('snapshot', {path = root, comparison_base = base})
assert(at.tree and not at.checkout, 'a Story snapshot needs only the tree')
assert(at.store == Store.dir(root))
local patch = assert(Store.patch(root, base, at.target, 2))
local changes = Store.parse_changes(patch)
assert(vim.deep_equal(changes['z-file.txt'].added, {1}))
assert(vim.deep_equal(changes['z-file.txt'].removed, {1}))
assert(not changes['header-lookalike'], 'patch content cannot masquerade as a file header')

local prompt = worker('prompt', {repo = root, at = at})
assert(prompt.partial and not prompt.question:find('z-file.txt', 1, true))
assert(worker('save', {repo = root, at = at, form = {gist = 'Removes obsolete rows', chapters = {},
  lines = {{path = 'z-file.txt', line = 1, gist = 'Unseen line'}}}}).saved)
local stored = Store.read(root, at.ref)
assert(not stored['explain/z-file.txt.json'], 'an unseen line must not get an explanation')
local saved_story
for path, text in pairs(stored) do
  if path:match('^story/') then saved_story = vim.json.decode(text) end
end
assert(saved_story and saved_story.gist == 'Partial Story · Removes obsolete rows' and #saved_story.groups == 0)

local store_git = Store.store
local competing = true
local other_anchor = string.rep('c', 40)
Store.store = function(repo, args, opts)
  if competing and args[1] == 'update-ref' and opts and opts.stdin and opts.stdin:find(at.ref, 1, true) then
    competing = false
    Store.write(repo, at.ref, {
      ['anchors.json'] = Store.encode({[other_anchor] = {blob = other_anchor, range = {0, 0, 1, 0}}}),
      ['counts.json'] = '{}',
    }, at)
  end
  return store_git(repo, args, opts)
end
Story.store_snapshot(root, {gist = 'Changes the last file', chapters = {{title = 'Last file',
  calls = {{name = 'Change text', path = 'z-file.txt', line = 1}}}}}, at)
Store.store = store_git
stored = Store.read(root, at.ref)
local anchors = vim.json.decode(stored['anchors.json'])
assert(not competing and stored['counts.json'] and anchors[other_anchor] and vim.tbl_count(anchors) == 2,
  'retry against the new tip and merge both producers’ anchors')

vim.env.GIT_COMMITTER_DATE = '2026-01-01T00:00:00Z'
local simulated = {head = at.head, base = string.rep('a', #base)}
local recent
for i = 1, Store.KEEP + 1 do
  simulated.tree = string.rep(('%x'):format(i), #at.tree)
  recent = Store.refs(simulated.head, simulated.base, simulated.tree)
  Store.write(root, recent, {['counts.json'] = '{}'}, simulated)
end
Store.prune(root, simulated.base, simulated.tree)
assert(Store.read(root, recent)['counts.json'], 'pruning must keep the just-written tree across time ties')
Store.prune(root, simulated.base, string.rep('1', #at.tree))
assert(Store.read(root, recent)['counts.json'], 'another writer’s prune must preserve the same timestamp bucket')
print('OK DCP Story worker')
