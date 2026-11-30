-- dcp.store — writes DCP data as the DCP storage spec lays it out, in the
-- DCP store: a bare git repository of its own at <git-common-dir>/dcp, so
-- the repository's refs, history views and object database are left alone.
-- A commit per ref: refs/dcp/<head>/<base> for what is safe to push,
-- refs/dcp-trace/<head>/<base> for values and output, and
-- refs/dcp-wip/<tree>/<base> (and refs/dcp-wip-trace/…) for a working copy
-- that is not committed yet, named by its tree. Producers use it; it runs git
-- and waits, so it belongs in a command, not in an editor.
local sha256 = require('dcp.sha256')
local M = {}

M.STORAGE_VERSION, M.PROTOCOL_VERSION = 1, '2026-11-27'
-- DCP commits carry no one's name, so pushed data holds no personal details.
local IDENTITY = {GIT_AUTHOR_NAME = 'DCP', GIT_AUTHOR_EMAIL = 'dcp@invalid', GIT_COMMITTER_NAME = 'DCP',
  GIT_COMMITTER_EMAIL = 'dcp@invalid'}

local function run(command, opts)
  opts = opts or {}
  local result = vim.system(command, {text = true, stdin = opts.stdin, env = opts.env}):wait()
  if result.code ~= 0 then return nil, vim.trim(result.stderr or '') end
  return opts.raw and result.stdout or vim.trim(result.stdout)
end

-- Run git in `repo`; its output, or nil and git's message.
function M.git(repo, args, opts)
  return run(vim.list_extend({'git', '-C', repo}, args), opts)
end

local function must(value, err)
  if value == nil then error('dcp: ' .. tostring(err), 0) end
  return value
end

-- Where the DCP store of `repo` is. Every worktree of a repository shares one.
function M.dir(repo)
  return must(M.git(repo, {'rev-parse', '--path-format=absolute', '--git-common-dir'})) .. '/dcp'
end

-- Run git in the DCP store of `repo`, making the store the first time.
-- Nothing in the store points into the repository at the git level: anchors
-- name its blobs only as text, so the store needs none of its objects.
local made = {}
function M.store(repo, args, opts)
  local dir = made[repo] or M.dir(repo)
  if not made[repo] then
    if not vim.uv.fs_stat(dir .. '/HEAD') then must(run({'git', 'init', '--bare', '--quiet', dir})) end
    made[repo] = dir
  end
  return run(vim.list_extend({'git', '--git-dir', dir}, args), opts)
end

-- JSON with keys sorted and no spaces, as the JSON Canonicalization Scheme
-- writes it for the values DCP hashes (strings, integers, booleans, lists,
-- objects).
function M.canonical(value)
  local kind = type(value)
  if kind == 'table' then
    local items = {}
    if getmetatable(value) == M.LIST or (#value > 0 and vim.islist(value)) then
      for i, item in ipairs(value) do items[i] = M.canonical(item) end
      return '[' .. table.concat(items, ',') .. ']'
    end
    local keys = vim.tbl_keys(value)
    table.sort(keys)
    for _, key in ipairs(keys) do items[#items + 1] = vim.json.encode(tostring(key)) .. ':' .. M.canonical(value[key]) end
    return '{' .. table.concat(items, ',') .. '}'
  elseif kind == 'number' and value == math.floor(value) then
    return ('%d'):format(value)
  end
  return vim.json.encode(value)
end
-- Mark a table as a list, so it is written [] even when it is empty.
M.LIST = {}
function M.list(items)
  return setmetatable(items or {}, M.LIST)
end

-- Merge new anchors into the ref's anchor table and give its text.
function M.merge_anchors(stored, spelled)
  local ok, anchors = pcall(vim.json.decode, stored or '{}')
  anchors = ok and type(anchors) == 'table' and anchors or {}
  for id, anchor in pairs(spelled) do anchors[id] = anchor end
  return M.encode(anchors)
end

-- Readable JSON for a stored file; the hashes are of the canonical form.
function M.encode(value)
  return M.canonical(value) .. '\n'
end

-- The id of the place `range` in `blob`: the same place has the same id on
-- every machine.
function M.anchor_id(blob, range)
  return 'a' .. sha256('dcp-anchor\0' .. blob .. '\0' .. table.concat(range, ',')):sub(1, 16)
end

-- The id of a claim, from all of it but its id.
function M.claim_id(claim)
  local copy = vim.deepcopy(claim)
  copy.id = nil
  return 'c' .. sha256(M.canonical(copy)):sub(1, 16)
end

function M.hash(value)
  return sha256(type(value) == 'string' and value or M.canonical(value))
end

-- A table of anchors that grows as places are named: anchors:line(blob, n)
-- gives the id of whole line n (1-based) of the blob.
function M.anchors()
  local table_ = {spelled = {}}
  function table_:line(blob, line)
    local range = {line - 1, 0, line, 0}
    local id = M.anchor_id(blob, range)
    self.spelled[id] = {blob = blob, range = range}
    return id
  end
  return table_
end

-- The full SHA of a revision.
function M.resolve(repo, rev)
  return must(M.git(repo, {'rev-parse', '--verify', rev .. '^{commit}'}))
end

-- The blob of `path` at `commit`, or nil when it has none.
function M.blob(repo, commit, path)
  return M.git(repo, {'rev-parse', '--verify', '--quiet', commit .. ':' .. path})
end

-- The changed lines between two commits, by file: {[path] = {added = {n...},
-- removed = {n...}, orig = path before a rename, hunks = {{removed = {...},
-- added = {...}}...}}}. Line numbers are 1-based.
function M.changes(repo, base, head)
  local out = must(M.git(repo, {'diff', '--no-color', '--no-ext-diff', '-U0', '-M', base, head}, {raw = true}))
  local files, file, old_path = {}, nil, nil
  for line in out:gmatch('[^\n]*') do
    local from = line:match('^%-%-%- a/(.+)$')
    local to = line:match('^%+%+%+ b/(.+)$')
    if line:match('^diff %-%-git ') then file, old_path = nil, nil
    elseif from then old_path = from
    elseif to then
      file = {added = {}, removed = {}, hunks = {}, orig = old_path ~= to and old_path or nil}
      files[to] = file
    elseif file then
      local a, b, c, d = line:match('^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@')
      if a then
        local hunk = {removed = {}, added = {}}
        local removed = b == '' and 1 or tonumber(b)
        local added = d == '' and 1 or tonumber(d)
        for n = tonumber(a), tonumber(a) + removed - 1 do
          hunk.removed[#hunk.removed + 1] = n
          file.removed[#file.removed + 1] = n
        end
        for n = tonumber(c), tonumber(c) + added - 1 do
          hunk.added[#hunk.added + 1] = n
          file.added[#file.added + 1] = n
        end
        file.hunks[#file.hunks + 1] = hunk
      end
    end
  end
  return files
end

-- The files of a ref, by path: {[path] = text}. `want(path)` chooses which
-- are read; nil reads every one.
function M.read(repo, ref, want)
  local listing = M.store(repo, {'ls-tree', '-r', '-z', '--full-tree', ref})
  if not listing then return {} end
  local paths, names = {}, {}
  for item in listing:gmatch('[^%z]+') do
    local sha, path = item:match('^%d+ blob (%x+)\t(.+)$')
    if sha and (not want or want(path)) then paths[#paths + 1], names[#names + 1] = path, sha end
  end
  if #names == 0 then return {} end
  local out = must(M.store(repo, {'cat-file', '--batch'}, {stdin = table.concat(names, '\n') .. '\n', raw = true}))
  local files, at = {}, 1
  for i = 1, #names do
    local header_end = out:find('\n', at, true)
    local size = tonumber(out:sub(at, header_end - 1):match(' (%d+)$'))
    files[paths[i]] = out:sub(header_end + 1, header_end + size)
    at = header_end + size + 2
  end
  return files
end

-- Write `files` ({[path] = text, or false to remove it}) over what the ref
-- holds, as a new commit whose parent is the ref's last one. `at` says what
-- the data is for: {base, head, tree (a working copy's), from (a commit to
-- start from when the ref has none)}. Returns the new commit.
function M.write(repo, ref, files, at)
  local index, empty = vim.fn.tempname(), vim.fn.tempname()
  -- The store is bare; some index commands want a work tree, so they get an empty one.
  vim.fn.mkdir(empty, 'p')
  local env = vim.tbl_extend('force', IDENTITY, {GIT_INDEX_FILE = index, GIT_WORK_TREE = empty})
  local parent = M.store(repo, {'rev-parse', '--verify', '--quiet', ref}) or at.from
  if parent then must(M.store(repo, {'read-tree', parent}, {env = env}))
  else must(M.store(repo, {'read-tree', '--empty'}, {env = env})) end
  local removed, info = {}, {}
  for path, text in pairs(files) do
    if text == false then removed[#removed + 1] = path
    else
      local blob = must(M.store(repo, {'hash-object', '-w', '--stdin'}, {stdin = text}))
      info[#info + 1] = ('100644 %s\t%s'):format(blob, path)
    end
  end
  if #removed > 0 then
    must(M.store(repo, {'update-index', '--force-remove', '-z', '--stdin'}, {env = env,
      stdin = table.concat(removed, '\0') .. '\0'}))
  end
  if #info > 0 then
    must(M.store(repo, {'update-index', '--add', '--index-info'}, {env = env, stdin = table.concat(info, '\n') .. '\n'}))
  end
  local tree = must(M.store(repo, {'write-tree'}, {env = env}))
  os.remove(index)
  vim.fn.delete(empty, 'd')
  local message = ('dcp: %s..%s%s\n\nDcp-Storage-Version: %d\nDcp-Base: %s\nDcp-Head: %s\n%s'):format(
    at.base:sub(1, 8), (at.tree or at.head):sub(1, 8), at.tree and ' (working copy)' or '', M.STORAGE_VERSION, at.base,
    at.head, at.tree and ('Dcp-Tree: %s\n'):format(at.tree) or '')
  local args = {'commit-tree', tree}
  if parent then vim.list_extend(args, {'-p', parent}) end
  local commit = must(M.store(repo, args, {stdin = message, env = env}))
  must(M.store(repo, {'update-ref', ref, commit}))
  return commit
end

-- The tree of the working copy as it is on disk, untracked files included
-- (ignored ones left out), and a commit of it to check out. Both are made the
-- way `git stash create` makes its commit: no ref points at them, the index
-- is a copy, and git's garbage collection removes them in time.
function M.working(repo)
  local index = vim.fn.tempname()
  local real = must(M.git(repo, {'rev-parse', '--path-format=absolute', '--git-path', 'index'}))
  if vim.uv.fs_stat(real) then must(vim.uv.fs_copyfile(real, index)) end
  local env = vim.tbl_extend('force', IDENTITY, {GIT_INDEX_FILE = index})
  must(M.git(repo, {'add', '--all', '--', ':/'}, {env = env}))
  local tree = must(M.git(repo, {'write-tree'}, {env = env}))
  os.remove(index)
  local head = M.resolve(repo, 'HEAD')
  local commit = must(M.git(repo, {'commit-tree', tree, '-p', head}, {stdin = 'dcp: working copy\n', env = IDENTITY}))
  return tree, commit, head
end

-- The commit a branch is reviewed against, as scm.nvim finds it: where HEAD
-- left the default branch.
function M.default_base(repo)
  for _, ref in ipairs({'refs/remotes/origin/HEAD', 'refs/heads/main', 'refs/heads/master'}) do
    local base = M.git(repo, {'merge-base', ref, 'HEAD'})
    if base and base ~= '' then return base end
  end
  error('dcp: no base to compare with: pass --base', 0)
end

-- The two refs of a changeset: of the commit `head`, or of a working copy
-- whose tree is `tree`.
function M.refs(head, base, tree)
  if tree then return ('refs/dcp-wip/%s/%s'):format(tree, base), ('refs/dcp-wip-trace/%s/%s'):format(tree, base) end
  return ('refs/dcp/%s/%s'):format(head, base), ('refs/dcp-trace/%s/%s'):format(head, base)
end

-- `at` as for M.write; for a working copy, `at.files` gives the blob of each
-- changed file, so a reader can tell which files were edited since.
function M.manifest(at, producer)
  local manifest = {storageVersion = M.STORAGE_VERSION, protocolVersion = M.PROTOCOL_VERSION, base = at.base,
    head = at.head, producers = {producer}}
  if at.tree then manifest.workingCopy = {tree = at.tree, files = at.files or vim.empty_dict()} end
  return M.encode(manifest)
end

-- What a change is: the base, the head commit and, for a working copy, its
-- tree and a commit of it to check out. `opts`: base, head (revisions), and
-- working (true for what is on disk).
function M.change(repo, opts)
  local at = {}
  if opts.working then
    at.tree, at.checkout, at.head = M.working(repo)
  else
    at.head = M.resolve(repo, opts.head or 'HEAD')
  end
  at.base = opts.base and M.resolve(repo, opts.base) or M.default_base(repo)
  -- The side being reviewed: a commit, or a working copy's tree.
  at.target = at.tree or at.head
  at.ref, at.trace_ref = M.refs(at.head, at.base, at.tree)
  return at
end

-- The blob of each file a working copy changes, for its manifest.
function M.files(repo, at, changes)
  if not at.tree then return nil end
  local files = {}
  for path in pairs(changes) do files[path] = M.blob(repo, at.tree, path) or '' end
  return files
end

-- Working-copy data kept per base: the newest few.
M.KEEP = 5

-- Copy what a working copy's data says to the commit made of it, once HEAD
-- has the same tree, and forget working-copy data no longer needed: what was
-- copied, and all but the newest M.KEEP for the base. Returns the refs
-- written.
function M.promote(repo, base, head)
  head = M.resolve(repo, head or 'HEAD')
  base = base and M.resolve(repo, base) or M.default_base(repo)
  local tree = must(M.git(repo, {'rev-parse', head .. '^{tree}'}))
  local written = {}
  for kind, wip in pairs({data = 'refs/dcp-wip/', trace = 'refs/dcp-wip-trace/'}) do
    local from = M.store(repo, {'rev-parse', '--verify', '--quiet', wip .. tree .. '/' .. base})
    local ref = select(kind == 'data' and 1 or 2, M.refs(head, base))
    if from and not M.store(repo, {'rev-parse', '--verify', '--quiet', ref}) then
      local manifest = vim.json.decode(M.read(repo, from, function(path) return path == 'manifest.json' end)
        ['manifest.json'] or '{}')
      manifest.head, manifest.workingCopy = head, nil
      manifest.promotedFrom = {tree = tree, base = base}
      M.write(repo, ref, {['manifest.json'] = M.encode(manifest)}, {base = base, head = head, from = from})
      written[#written + 1] = ref
      M.store(repo, {'update-ref', '-d', wip .. tree .. '/' .. base})
    end
  end
  M.prune(repo, base)
  return written
end

-- Forget all but the newest M.KEEP working copies' data for a base.
function M.prune(repo, base)
  local listing = M.store(repo, {'for-each-ref', '--sort=-committerdate', '--format=%(refname)', 'refs/dcp-wip/'}) or ''
  local kept = 0
  for ref in listing:gmatch('[^\n]+') do
    local tree, of = ref:match('^refs/dcp%-wip/(%x+)/(%x+)$')
    if of == base then
      kept = kept + 1
      if kept > M.KEEP then
        M.store(repo, {'update-ref', '-d', ref})
        M.store(repo, {'update-ref', '-d', ('refs/dcp-wip-trace/%s/%s'):format(tree, base)})
      end
    end
  end
end

function M.now()
  return os.date('!%Y-%m-%dT%H:%M:%SZ')
end

return M
