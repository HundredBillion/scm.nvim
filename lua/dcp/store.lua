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
    if not vim.uv.fs_stat(dir .. '/HEAD') then
      local ok, err = run({'git', 'init', '--bare', '--quiet', dir})
      if not ok and not vim.uv.fs_stat(dir .. '/HEAD') then must(nil, err) end
    end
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

function M.patch(repo, base, head, context)
  return M.git(repo, {'-c', 'diff.suppressBlankEmpty=false', 'diff', '--no-color', '--no-ext-diff', '--no-textconv',
    '--src-prefix=a/', '--dst-prefix=b/', '--output-indicator-new=+', '--output-indicator-old=-',
    '--output-indicator-context= ', '-U' .. (context or 0), '-M', base, head, '--'}, {raw = true})
end

local ESCAPES = {a = '\a', b = '\b', f = '\f', n = '\n', r = '\r', t = '\t', v = '\v'}
local function patch_path(label, prefix)
  label = label:gsub('\t$', '')
  if label:sub(1, 1) == '"' then
    label = label:sub(2, -2):gsub('\\(.)([0-7]?[0-7]?)', function(char, digits)
      if char:match('[0-7]') then return string.char(tonumber(char .. digits, 8)) end
      return (ESCAPES[char] or char) .. digits
    end)
  end
  return label:sub(1, 2) == prefix and label:sub(3) or nil
end

-- A patch may have context and a visibility cutoff. Only complete lines shown
-- to the Explainer are eligible as positions in a Story.
function M.parse_changes(patch, cutoff)
  local files, file, old_path, hunk, old_line, new_line, old_left, new_left = {}
  for line, next_byte in patch:gmatch('([^\n]*)\n()') do
    if hunk and (old_left > 0 or new_left > 0) then
      local mark = line:sub(1, 1)
      if mark == '-' then
        hunk.removed[#hunk.removed + 1] = old_line
        file.removed[#file.removed + 1] = old_line
      elseif mark == '+' then
        hunk.added[#hunk.added + 1] = new_line
        file.added[#file.added + 1] = new_line
      end
      if mark == ' ' or mark == '+' then
        if cutoff and next_byte <= cutoff + 1 then file.visible[new_line] = true end
        new_line, new_left = new_line + 1, new_left - 1
      end
      if mark == ' ' or mark == '-' then old_line, old_left = old_line + 1, old_left - 1 end
    elseif line:match('^diff %-%-git ') then
      file, old_path, hunk = nil, nil, nil
    elseif line:sub(1, 4) == '--- ' then
      old_path = patch_path(line:sub(5), 'a/')
    elseif line:sub(1, 4) == '+++ ' then
      local new_path = patch_path(line:sub(5), 'b/')
      local path = new_path or old_path
      if path then
        file = {added = {}, removed = {}, hunks = {}, orig = new_path and old_path ~= new_path and old_path or nil}
        if cutoff then file.visible = {} end
        files[path] = file
      end
    elseif file then
      local a, b, c, d = line:match('^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@')
      if a then
        hunk = {removed = {}, added = {}}
        file.hunks[#file.hunks + 1] = hunk
        old_line, new_line = tonumber(a), tonumber(c)
        old_left, new_left = b == '' and 1 or tonumber(b), d == '' and 1 or tonumber(d)
      end
    end
  end
  return files
end

function M.changes(repo, base, head)
  return M.parse_changes(must(M.patch(repo, base, head)))
end

-- The files of a ref, by path: {[path] = text}. `want(path)` chooses which
-- are read; nil reads every one.
function M.read(repo, ref, want)
  if not ref then return {} end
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

local function build_commit(repo, parent, files, at)
  local index, empty = vim.fn.tempname(), vim.fn.tempname()
  -- Some index commands require a working directory even in the bare DCP store.
  vim.fn.mkdir(empty, 'p')
  local env = vim.tbl_extend('force', IDENTITY, {GIT_INDEX_FILE = index, GIT_WORK_TREE = empty})
  local ok, tree = pcall(function()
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
      must(M.store(repo, {'update-index', '--add', '-z', '--index-info'}, {env = env,
        stdin = table.concat(info, '\0') .. '\0'}))
    end
    return must(M.store(repo, {'write-tree'}, {env = env}))
  end)
  os.remove(index)
  vim.fn.delete(empty, 'd')
  if not ok then error(tree, 0) end
  local message = ('dcp: %s..%s%s\n\nDcp-Storage-Version: %d\nDcp-Base: %s\nDcp-Head: %s\n%s'):format(
    at.base:sub(1, 8), (at.tree or at.head):sub(1, 8), at.tree and ' (working copy)' or '', M.STORAGE_VERSION, at.base,
    at.head, at.tree and ('Dcp-Tree: %s\n'):format(at.tree) or '')
  if at.snapshot_tree then message = message .. 'Dcp-Target-Tree: ' .. at.snapshot_tree .. '\n' end
  local args = {'commit-tree', tree}
  if parent then vim.list_extend(args, {'-p', parent}) end
  return must(M.store(repo, args, {stdin = message, env = env}))
end

-- Prepare file overlays from the same ref tips Git will verify when publishing.
-- A competing producer advances a tip, so rebuild overlays using its changes.
function M.write_refs(repo, refs, prepare, at)
  local function tip(ref)
    return M.store(repo, {'rev-parse', '--verify', '--quiet', ref})
  end
  local err
  for _ = 1, 8 do
    local parents = {}
    for _, ref in ipairs(refs) do parents[ref] = tip(ref) end
    local updates = prepare(parents)
    if not updates then return nil end
    local commands, commits = {}, {}
    for _, ref in ipairs(refs) do
      local parent = parents[ref]
      local commit = build_commit(repo, parent or at.from, updates[ref], at)
      commits[ref] = commit
      commands[#commands + 1] = ('update %s %s %s\n'):format(ref, commit, parent or string.rep('0', #commit))
    end
    local result
    result, err = M.store(repo, {'-c', 'core.filesRefLockTimeout=1000', 'update-ref', '--stdin'}, {stdin = table.concat(commands)})
    if result then return commits end
    local changed = false
    for _, ref in ipairs(refs) do
      if tip(ref) ~= parents[ref] then changed = true end
    end
    if not changed then break end
  end
  return must(nil, err)
end

-- An overlay maps each path to text, or false to remove it. A producer merging
-- existing files supplies a function of the current tip.
function M.write(repo, ref, files, at)
  local prepare = type(files) == 'function' and files or function() return files end
  local commits = M.write_refs(repo, {ref}, function(parents)
    local overlay = prepare(parents[ref])
    if overlay then return {[ref] = overlay} end
  end, at)
  return commits and commits[ref]
end

-- The tree of the working copy as it is on disk, untracked files included
-- (ignored ones left out), and a commit of it to check out. Both are made the
-- way `git stash create` makes its commit: no ref points at them, the index
-- is a copy, and git's garbage collection removes them in time.
function M.working(repo, tree_only)
  local head = M.resolve(repo, 'HEAD')
  local index = vim.fn.tempname()
  local real = must(M.git(repo, {'rev-parse', '--path-format=absolute', '--git-path', 'index'}))
  if vim.uv.fs_stat(real) then must(vim.uv.fs_copyfile(real, index)) end
  local env = vim.tbl_extend('force', IDENTITY, {GIT_INDEX_FILE = index})
  local ok, tree, staged = pcall(function()
    must(M.git(repo, {'add', '--all', '--', ':/'}, {env = env}))
    local disk = must(M.git(repo, {'write-tree'}, {env = env}))
    -- If unstaged edits cancel the entire staged diff, tell the Story from the index.
    if tree_only and disk == M.git(repo, {'rev-parse', head .. '^{tree}'}) then
      if vim.uv.fs_stat(real) then
        must(vim.uv.fs_copyfile(real, index))
        local index_tree = must(M.git(repo, {'write-tree'}, {env = env}))
        if index_tree ~= disk then return index_tree, true end
      end
      return nil
    end
    return disk
  end)
  os.remove(index)
  if not ok then error(tree, 0) end
  if tree_only then return tree, nil, head, staged end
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
function M.manifest(at, producer, stored)
  local ok, previous = pcall(vim.json.decode, stored or '{}')
  local producers = {producer}
  if ok and type(previous) == 'table' and type(previous.producers) == 'table' then
    for _, item in ipairs(previous.producers) do
      if type(item) == 'table' and item.name ~= producer.name then producers[#producers + 1] = item end
    end
  end
  local manifest = {storageVersion = M.STORAGE_VERSION, protocolVersion = M.PROTOCOL_VERSION, base = at.base,
    head = at.head, producers = producers}
  if at.tree then
    local old_copy = ok and type(previous) == 'table' and previous.workingCopy
    local index = at.index
    if index == nil and type(old_copy) == 'table' then index = old_copy.index end
    manifest.workingCopy = {tree = at.tree, files = at.files or vim.empty_dict(), index = index}
  end
  return M.encode(manifest)
end

-- What a change is: the base, the head commit and, for a working copy, its
-- tree and a commit of it to check out. `opts`: base, head (revisions), and
-- working (true for what is on disk), tree_only (skip the checkout commit
-- when the consumer only needs a tree for a diff).
function M.change(repo, opts)
  local at = {}
  if opts.working then
    at.tree, at.checkout, at.head, at.index = M.working(repo, opts.tree_only)
  else
    at.head = M.resolve(repo, opts.head or 'HEAD')
  end
  at.base = opts.base and M.resolve(repo, opts.base) or M.default_base(repo)
  -- The side being reviewed: a commit, or a working copy's tree.
  at.target = at.tree or at.head
  at.snapshot_tree = at.tree or must(M.git(repo, {'rev-parse', at.head .. '^{tree}'}))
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
      local promoted = M.write(repo, ref, function(parent)
        if not parent then return {['manifest.json'] = M.encode(manifest)} end
      end, {base = base, head = head, from = from, snapshot_tree = tree})
      if promoted then
        written[#written + 1] = ref
        M.store(repo, {'update-ref', '-d', wip .. tree .. '/' .. base, from})
      end
    end
  end
  M.prune(repo, base)
  return written
end

-- Keep the just-written tree and preserve timestamp ties at the retention cutoff.
function M.prune(repo, base, current_tree)
  local listing = M.store(repo, {'for-each-ref', '--sort=refname', '--sort=-committerdate',
    '--format=%(refname) %(objectname) %(committerdate:unix)', 'refs/dcp-wip/', 'refs/dcp-wip-trace/'}) or ''
  local kept, traces, data = current_tree and 1 or 0, {}, {}
  local cutoff
  for line in listing:gmatch('[^\n]+') do
    local ref, sha, date = line:match('^(%S+) (%x+) (%d+)$')
    local tree, of = ref:match('^refs/dcp%-wip/(%x+)/(%x+)$')
    if of == base then data[#data + 1] = {ref = ref, sha = sha, tree = tree, date = date} end
    tree, of = ref:match('^refs/dcp%-wip%-trace/(%x+)/(%x+)$')
    if of == base then traces[tree] = {ref = ref, sha = sha} end
  end
  for _, item in ipairs(data) do
    if item.tree ~= current_tree then
      kept = kept + 1
      if kept == M.KEEP then cutoff = item.date end
      if kept > M.KEEP and item.date ~= cutoff then
        local commands = ('delete %s %s\n'):format(item.ref, item.sha)
        local trace = traces[item.tree]
        if trace then commands = commands .. ('delete %s %s\n'):format(trace.ref, trace.sha) end
        M.store(repo, {'update-ref', '--stdin'}, {stdin = commands})
      end
    end
  end
end

function M.now()
  return os.date('!%Y-%m-%dT%H:%M:%SZ')
end

return M
