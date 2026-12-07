-- scm.dcp — reads a branch's Story and its lines' Facts from DCP (Diff
-- Context Protocol) data, kept in the repository's DCP store: a git
-- repository of its own at <git-common-dir>/dcp (see the DCP storage spec).
--   refs/dcp/<head>/<base>           story/<claim-id>.json, anchors.json,
--                                    counts.json, runs/<run-id>.json and
--                                    explain/<path>.json
--   refs/dcp-trace/<head>/<base>     trace/<test>/<run-id>.jsonl (values),
--                                    output/<test>/<run-id>.jsonl and
--                                    divergence.json
--   refs/dcp-wip/<tree>/<base>,      the same, for a working copy that was
--   refs/dcp-wip-trace/<tree>/<base> not committed when it was stored
-- It reads with plain git and needs no DCP server. An anchor names a blob,
-- not a path, so what a line's Facts are found by is its file's content: a
-- file edited since its data was stored has none, rather than wrong ones.
--
-- DCP calls a Story's parts groups and their call trees nodes; scm.story
-- calls them Chapters and Steps. This module translates one to the other.
local M = {}

local function run(command, stdin, cb)
  local ok, err = pcall(vim.system, command, {text=true, stdin=stdin},
    function(out) cb(out.code == 0 and out.stdout or nil) end)
  if not ok then cb(nil, err) end
end

local function git(repo, args, stdin, cb)
  run(vim.list_extend({'git', '-C', repo}, args), stdin, cb)
end

local function store_git(store, args, stdin, cb)
  run(vim.list_extend({'git', '--git-dir', store}, args), stdin, cb)
end

-- The DCP store of a repository, or nil while no producer has made one.
local stores = {}
local function store_of(repo, cb)
  if stores[repo] then cb(stores[repo]); return end
  git(repo, {'rev-parse', '--path-format=absolute', '--git-common-dir'}, nil, function(out)
    local dir = out and vim.trim(out) .. '/dcp'
    if dir and vim.uv.fs_stat(dir .. '/HEAD') then stores[repo] = dir; cb(dir) else cb(nil) end
  end)
end

-- The objects `names` name in the store, read with one `git cat-file
-- --batch`: name -> its text, missing names left out.
local function objects(store, names, cb)
  store_git(store, {'cat-file', '--batch'}, table.concat(names, '\n') .. '\n', function(out)
    local found, at = {}, 1
    for _, name in ipairs(names) do
      if not out then break end
      local header_end = out:find('\n', at, true)
      if not header_end then break end
      local header = out:sub(at, header_end - 1)
      local size = tonumber(header:match('^%x+ %a+ (%d+)$'))
      if size then
        found[name] = out:sub(header_end + 1, header_end + size)
        at = header_end + size + 2
      else
        at = header_end + 1
      end
    end
    cb(found)
  end)
end

local function decode(text)
  if not text then return nil end
  local ok, value = pcall(vim.json.decode, text, {luanil={object=true, array=true}})
  return ok and type(value) == 'table' and value or nil
end

-- The story a reader tells when a changeset has several: an authored one
-- first, then the newest.
local RANK = {authored = 3, predicted = 2, derived = 1}
local function pick(stories)
  table.sort(stories, function(a, b)
    local pa, pb = a.provenance or {}, b.provenance or {}
    local ra, rb = RANK[pa.kind] or 0, RANK[pb.kind] or 0
    if ra ~= rb then return ra > rb end
    return tostring(pa.created or '') > tostring(pb.created or '')
  end)
  return stories[1]
end

-- A stored story as a scm.story Story. `place(anchor)` gives an anchor's
-- path and line; `untested` is the set of anchors no run reached, and
-- `ran` how often the tests ran each anchor.
local function tell(stored, place, untested, ran)
  local groups = vim.deepcopy(type(stored.groups) == 'table' and stored.groups or {})
  table.sort(groups, function(a, b) return (tonumber(a.order) or 0) < (tonumber(b.order) or 0) end)
  local chapters = {}
  for _, group in ipairs(groups) do
    local lines = {}
    for _, s in ipairs(type(group.steps) == 'table' and group.steps or {}) do lines[s.id or ''] = s.lines end
    local steps = {}
    -- Depth first: a call, then what it calls, in the order they run.
    local function walk(nodes, depth)
      for _, node in ipairs(type(nodes) == 'table' and nodes or {}) do
        if type(node) == 'table' then
          local kind = 'changed'
          if node.kind == 'process' or node.edge == 'process' then kind = 'process'
          elseif node.context and not node.changed then kind = 'context' end
          local path, line = place(node.anchor)
          -- A call that does not say how often it ran ran as often as its
          -- busiest line.
          local own = type(lines[node.step or '']) == 'table' and lines[node.step] or {}
          local missed, runs = 0, tonumber(node.count)
          for _, anchor in ipairs(own) do
            if untested[anchor] then missed = missed + 1 end
            if not node.count and ran[anchor] then runs = math.max(runs or 0, ran[anchor]) end
          end
          -- A Step is untested when no test reaches any of its changed lines;
          -- a line some branch of it skips is marked in the diff instead.
          steps[#steps + 1] = {id = node.step or node.id, name = node.name, depth = depth, kind = kind, path = path,
            line = line, runs = runs, untested = missed > 0 and missed == #own and missed or nil}
          walk(node.children, depth + 1)
        end
      end
    end
    walk((type(stored.callTrees) == 'table' and stored.callTrees or {})[group.id], 0)
    chapters[#chapters + 1] = {id = group.id, title = group.title, steps = steps}
  end
  return {gist = stored.gist, chapters = chapters}
end


-- The files of a tree, by path: path -> blob.
local function tree_files(repo, rev, cb)
  git(repo, {'ls-tree', '-r', '-z', rev}, nil, function(listing)
    local files = {}
    for item in (listing or ''):gmatch('[^%z]+') do
      local sha, path = item:match('^%d+ blob (%x+)\t(.+)$')
      if sha then files[path] = sha end
    end
    cb(files)
  end)
end

-- The staged files: path -> blob.
local function index_files(repo, cb)
  git(repo, {'ls-files', '-s', '-z'}, nil, function(listing)
    local files = {}
    for item in (listing or ''):gmatch('[^%z]+') do
      local sha, stage, path = item:match('^%d+ (%x+) (%d)\t(.+)$')
      if sha and stage == '0' then files[path] = sha end
    end
    cb(files)
  end)
end

-- The files as they are on disk: HEAD's `files`, with the blob of what is on
-- disk where that differs. Hashing writes nothing.
local function working_files(repo, files, cb)
  files = vim.deepcopy(files)
  git(repo, {'diff', '--name-status', '--no-renames', '-z', 'HEAD'}, nil, function(changed)
    git(repo, {'ls-files', '--others', '--exclude-standard', '-z'}, nil, function(untracked)
      local paths, fields = {}, vim.split(changed or '', '\0', {plain = true})
      for i = 1, #fields - 1, 2 do
        if fields[i] == 'D' then files[fields[i + 1]] = nil
        elseif fields[i] ~= '' then paths[#paths + 1] = fields[i + 1] end
      end
      for path in (untracked or ''):gmatch('[^%z]+') do paths[#paths + 1] = path end
      if #paths == 0 then cb(files); return end
      git(repo, {'hash-object', '--stdin-paths'}, table.concat(paths, '\n') .. '\n', function(out)
        local i = 0
        for sha in (out or ''):gmatch('%x+') do i = i + 1; files[paths[i]] = sha end
        cb(files)
      end)
    end)
  end)
end

-- The files on the two sides of a view of a branch: `right` after the
-- change and `left` before it, as path -> blob. `at.view` is the Change
-- Group shown: "committed" (base..HEAD), "staged" (HEAD..index) or
-- "changes" (index..what is on disk).
local function sides(repo, at, cb)
  tree_files(repo, 'HEAD', function(head)
    if at.view == 'staged' then
      index_files(repo, function(index) cb(index, head) end)
    elseif at.view == 'story_index' then
      index_files(repo, function(index)
        tree_files(repo, at.base, function(base) cb(index, base) end)
      end)
    elseif at.view == 'story' then
      working_files(repo, head, function(disk)
        tree_files(repo, at.base, function(base) cb(disk, base) end)
      end)
    elseif at.view == 'changes' then
      working_files(repo, head, function(disk)
        index_files(repo, function(index) cb(disk, index) end)
      end)
    else
      tree_files(repo, at.base, function(base) cb(head, base) end)
    end
  end)
end

-- What the repository is at now: {head, tree (HEAD's), base, view}.
local function locate(repo, base, view, cb)
  store_of(repo, function(store)
    if not store then cb(nil); return end
    git(repo, {'rev-parse', 'HEAD', 'HEAD^{tree}'}, nil, function(out)
      local head, tree = (out or ''):match('^(%x+)\n(%x+)')
      if not head then cb(nil); return end
      cb(store, {head = head, tree = tree, base = base, view = view})
    end)
  end)
end

local snapshots = {}
function M.set_snapshot(entry, snapshot)
  local previous = snapshots[entry.path]
  snapshots[entry.path] = snapshot
  if not previous or not snapshot then return previous ~= snapshot end
  return previous.head ~= snapshot.head or previous.base ~= snapshot.base
    or previous.snapshot_tree ~= snapshot.snapshot_tree or previous.index ~= snapshot.index
end

local FORMAT = '%(refname) %(objectname) %(trailers:key=Dcp-Head,valueonly,separator=)'
  .. ' %(trailers:key=Dcp-Target-Tree,valueonly,separator=)'
local function choose(repo, store, at, cb)
  store_git(store, {'for-each-ref', '--sort=-committerdate', '--format=' .. FORMAT,
    'refs/dcp/', 'refs/dcp-trace/', 'refs/dcp-wip/', 'refs/dcp-wip-trace/'}, nil, function(listing)
    local committed, by_tree, newest, history = {}, {}, nil, {}
    for line in (listing or ''):gmatch('[^\n]+') do
      local ref, sha, origin, target_tree = line:match('^(%S+) (%x+) (%x*) ?(%x*)')
      local kind, target, base
      if ref then kind, target, base = ref:match('^refs/(dcp[%a%-]*)/(%x+)/(%x+)$') end
      if base == at.base then
        if kind == 'dcp-wip' or kind == 'dcp-wip-trace' then
          local item = by_tree[target] or {working=true, tree=target}
          by_tree[target] = item
          item[kind == 'dcp-wip' and 'data' or 'trace'] = sha
          if origin == at.head and not newest then newest = item end
        elseif kind == 'dcp' or kind == 'dcp-trace' then
          local item = committed[target]
          if not item then
            item = {head=target}
            committed[target] = item
            if target ~= at.head then history[#history + 1] = item end
          end
          item[kind == 'dcp' and 'data' or 'trace'] = sha
          if target_tree ~= '' then item.tree = target_tree end
        end
      end
    end

    local found, seen = {}, {}
    local function add(item)
      if item and not seen[item] then
        seen[item] = true
        found[#found + 1] = item
      end
    end
    local working = at.tree and by_tree[at.tree]
    local current = committed[at.head]
    if at.working or (not at.exact and at.view ~= 'committed') then add(working) end
    if not at.exact and at.view ~= 'committed' and not working then add(newest) end
    if not at.exact or not at.working then add(current) end
    if not at.working and (at.exact or at.view == 'committed') then add(working) end

    local function finish()
      if not at.exact and (#found == 0 or (at.view ~= 'committed' and not working)) then add(newest) end
      cb(found)
    end
    if not at.tree or #history == 0 then finish(); return end
    local revisions, unresolved = {}, {}
    for _, item in ipairs(history) do
      if not item.tree then
        unresolved[#unresolved + 1] = item
        revisions[#revisions + 1] = item.head .. '^{tree}'
      end
    end
    local function add_history()
      for _, item in ipairs(history) do
        if item.tree == at.tree then add(item) end
      end
      finish()
    end
    if #revisions == 0 then add_history(); return end
    git(repo, {'cat-file', '--batch-check=%(objectname)'}, table.concat(revisions, '\n') .. '\n', function(out)
      local index = 0
      for tree in (out or ''):gmatch('[^\n]+') do
        index = index + 1
        unresolved[index].tree = tree
      end
      add_history()
    end)
  end)
end

local function jsonl(text)
  local records = {}
  for line in (text or ''):gmatch('[^\n]+') do records[#records + 1] = decode(line) end
  return records
end

-- The Facts of every line the files of a ref and its trace ref speak of, by
-- the blob the line is in: {[blob] = {[line] = fact}}. Which side of the
-- change a blob is on is for the view to say.
local function gather(files)
  local facts = {}
  local anchors = decode(files['anchors.json']) or {}
  local function fact(id)
    local anchor = anchors[id or '']
    if type(anchor) ~= 'table' or type(anchor.blob) ~= 'string' or type(anchor.range) ~= 'table'
      or not tonumber(anchor.range[1]) then
      return nil
    end
    local file = facts[anchor.blob] or {}
    facts[anchor.blob] = file
    local line = anchor.range[1] + 1
    file[line] = file[line] or {anchor = id, executions = {}, output = {}}
    return file[line]
  end
  local runs = {}
  for name, text in pairs(files) do
    local id = name:match('^runs/(.+)%.json$')
    if id then runs[id] = decode(text) end
  end
  -- How often each line ran, and the changed lines no test reached.
  local counts = decode(files['counts.json']) or {}
  for anchor, total in pairs(type(counts.lines) == 'table' and counts.lines or {}) do
    local runs_here = type(total) == 'table' and total.total or total
    local item = fact(anchor)
    if item and type(runs_here) == 'number' then item.runs = runs_here end
  end
  for _, anchor in ipairs(type(counts.untested) == 'table' and counts.untested or {}) do
    local item = fact(anchor)
    if item then item.untested = true end
  end
  -- The values each line held, run by run, and what it printed.
  for name, text in pairs(files) do
    local kind = name:match('^(%a+)/[^/]+/[^/]+%.jsonl$')
    if kind == 'trace' or kind == 'output' then
      local records = jsonl(text)
      local header = records[1] or {}
      local run = runs[header.run or ''] or {}
      local test = run.test or header.test
      local attempt = run.attempt or header.attempt
      for i = 2, #records do
        local record = records[i]
        if kind == 'trace' and record and record.t == 'x' then
          local item = fact(record.a)
          if item then
            local values = {}
            for _, v in ipairs(type(record.v) == 'table' and record.v or {}) do
              if type(v) == 'table' then values[#values + 1] = {name = v[1], repr = v[2], type = v[3], write = v[4] == 1} end
            end
            item.executions[#item.executions + 1] = {test = test, attempt = attempt, iteration = record.i,
              values = values, seq = record.s}
          end
        elseif kind == 'output' and record and record.t == 'o' and type(record.by) == 'table' then
          local item = fact(record.by[1])
          if item then
            item.output[#item.output + 1] = {text = record.x, stream = record.st, test = test, exact = record.at ~= 'n',
              seq = record.s}
          end
        end
      end
    end
  end
  -- Executions in the order the tests ran them.
  for _, file in pairs(facts) do
    for _, item in pairs(file) do
      table.sort(item.executions, function(a, b)
        if a.test ~= b.test then return tostring(a.test) < tostring(b.test) end
        return (tonumber(a.seq) or 0) < (tonumber(b.seq) or 0)
      end)
      table.sort(item.output, function(a, b) return (tonumber(a.seq) or 0) < (tonumber(b.seq) or 0) end)
    end
  end
  -- Which lines behave differently than before, and how they first did.
  for _, divergence in ipairs(decode(files['divergence.json']) or {}) do
    if type(divergence) == 'table' then
      for _, anchor in ipairs(type(divergence.differs) == 'table' and divergence.differs or {}) do
        local item = fact(anchor)
        if item then item.differs = true end
      end
      local first = type(divergence.first) == 'table' and divergence.first or {}
      local head = type(first.head) == 'table' and first.head or {}
      local anchor = head.anchor or (type(head.location) == 'table' and head.location.anchor)
      local item = anchor and fact(anchor)
      if item and type(first.summary) == 'string' then item.divergence = first.summary end
    end
  end
  -- Why each line was written.
  for name, text in pairs(files) do
    if name:match('^explain/.+%.json$') then
      for _, claim in ipairs((decode(text) or {}).claims or {}) do
        if type(claim) == 'table' and claim.target == 'line' then
          local item = fact(claim.anchor)
          if item and not item.why then
            local predicted
            if type(claim.predicted) == 'table' then
              predicted = {when = claim.predicted.when, values = {}}
              for _, v in ipairs(type(claim.predicted.values) == 'table' and claim.predicted.values or {}) do
                if type(v) == 'table' then predicted.values[#predicted.values + 1] = {name = v[1], repr = v[2]} end
              end
            end
            local detail = type(claim.detail) == 'table' and claim.detail.value or nil
            item.why = {gist = claim.gist, before = claim.before, detail = detail, predicted = predicted}
          end
        end
      end
    end
  end
  return facts
end

-- The files of one choice of data that a reader wants, and what they say,
-- kept by the commits they were read from: {facts = gather(files), files}.
local read = {}
local WANTED = {['anchors.json'] = true, ['counts.json'] = true, ['divergence.json'] = true, ['manifest.json'] = true}
local function read_source(store, source, cb)
  local key = store .. ' ' .. (source.data or '') .. ' ' .. (source.trace or '')
  if read[key] then cb(read[key]); return end
  local commits = {}
  if source.data then commits[#commits + 1] = source.data end
  if source.trace then commits[#commits + 1] = source.trace end
  local names, waiting = {}, #commits
  local function listed()
    waiting = waiting - 1
    if waiting > 0 then return end
    local objects_to_read = {}
    for _, object in pairs(names) do objects_to_read[object] = true end
    objects(store, vim.tbl_keys(objects_to_read), function(found)
      local files = {}
      for file, object in pairs(names) do files[file] = found[object] end
      read[key] = {facts = gather(files), files = files}
      cb(read[key])
    end)
  end
  for _, commit in ipairs(commits) do
    store_git(store, {'ls-tree', '-rz', commit}, nil, function(tree)
      for item in (tree or ''):gmatch('[^%z]+') do
        local object, file = item:match('^%d+ blob (%x+)\t(.+)$')
        if file and (WANTED[file] or file:match('^runs/') or file:match('^explain/') or file:match('^trace/')
          or file:match('^output/') or file:match('^story/')) then
          if commit == source.data or not names[file] then names[file] = object end
        end
      end
      listed()
    end)
  end
end

-- Read the Story of a Repo Entry's branch, and give it to `done`, or nil
-- when there is no DCP data for its HEAD and Comparison Base.
function M.story(entry, done)
  local finish = vim.schedule_wrap(done)
  local repo, base = entry.path, entry.comparison_base
  if not repo or not base then finish(nil); return end
  locate(repo, base, 'committed', function(store, at)
    if not store then finish(nil); return end
    if entry.snapshot then
      local snap = entry.snapshot
      at.head, at.tree, at.working = snap.head, snap.snapshot_tree or at.tree, snap.tree ~= nil
      at.exact, at.index = true, snap.index
    end
    choose(repo, store, at, function(found)
      local function read_story(index)
        local source = found[index]
        if not source then finish(nil); return end
        if not source.data then read_story(index + 1); return end
        read_source(store, source, function(data)
          local stories = {}
          for file, text in pairs(data.files) do
            if file:match('^story/') then stories[#stories + 1] = decode(text) end
          end
          local stored = pick(stories)
          if not stored then read_story(index + 1); return end
          local anchors = decode(data.files['anchors.json']) or {}
          local counts = decode(data.files['counts.json']) or {}
          local untested, ran = {}, {}
          for _, anchor in ipairs(type(counts.untested) == 'table' and counts.untested or {}) do untested[anchor] = true end
          for anchor, total in pairs(type(counts.lines) == 'table' and counts.lines or {}) do
            ran[anchor] = tonumber(type(total) == 'table' and total.total or total)
          end
          -- An anchor names a blob, not a path: HEAD's tree, and the files on
          -- disk, say where each blob is.
          local manifest = decode(data.files['manifest.json']) or {}
          local copy = type(manifest.workingCopy) == 'table' and manifest.workingCopy or {}
          local staged = at.index == true or (not at.exact and copy.index == true)
          tree_files(repo, 'HEAD', function(head)
            local function place_story(disk)
              local paths = {}
              for _, files in ipairs({disk, head}) do
                for path, sha in pairs(files) do paths[sha] = paths[sha] or path end
              end
              local function place(id)
                local anchor = anchors[id or '']
                if type(anchor) ~= 'table' then return nil end
                local range = type(anchor.range) == 'table' and anchor.range or {}
                return paths[anchor.blob or ''], tonumber(range[1]) and range[1] + 1 or nil
              end
              local story = tell(stored, place, untested, ran)
              if at.working or (source.working and source.tree ~= at.tree) then
                for _, chapter in ipairs(story.chapters) do
                  for _, step in ipairs(chapter.steps) do
                    step.working, step.staged = true, staged
                  end
                end
              end
              finish(story)
            end
            if staged then index_files(repo, place_story)
            else working_files(repo, head, place_story) end
          end)
        end)
      end
      read_story(1)
    end)
  end)
end

local function observed(fact)
  return fact.runs ~= nil or fact.untested or fact.differs or fact.divergence
    or #fact.executions > 0 or #fact.output > 0
end

-- Read the Facts of every line of a Repo Entry's branch and give them to
-- `done`, as {head = {[path] = {[line] = fact}}, base = {...}, stale =
-- {[path] = true}} (see scm.facts), or nil when there is no DCP data for its
-- HEAD and Comparison Base. `entry.view` is the Change Group the Facts are
-- shown in ("committed" when not given; see sides): `head` holds the lines
-- after its change, `base` those before it. `stale` names the files edited
-- since a working copy's data was stored. Values and output are read only
-- from the trace refs, which are kept apart because they may hold what a
-- program printed.
function M.facts(entry, done)
  local finish = vim.schedule_wrap(done)
  local repo, base = entry.path, entry.comparison_base
  if not repo or not base then finish(nil); return end
  locate(repo, base, entry.view or 'committed', function(store, at)
    if not store then finish(nil); return end
    local snap = entry.snapshot or snapshots[repo]
    if at.view ~= 'committed' then
      -- A cached panel snapshot applies only to the same HEAD and comparison.
      at.tree = nil
      if snap and snap.head == at.head and snap.base == base and (not snap.index
        or at.view == 'staged' or at.view == 'story_index') then
        at.tree = snap.snapshot_tree
      end
    end
    choose(repo, store, at, function(found)
      if #found == 0 then finish(nil); return end
      local data, waiting = {}, #found
      for i, source in ipairs(found) do
        read_source(store, source, function(result)
          data[i] = result
          waiting = waiting - 1
          if waiting > 0 then return end
          sides(repo, at, function(right, left)
            local function lines(blob)
              local merged
              for _, item in ipairs(data) do
                for line, fact in pairs(item.facts[blob] or {}) do
                  merged = merged or {}
                  local primary = merged[line]
                  if not primary then
                    merged[line] = fact
                  elseif not observed(primary) and observed(fact) then
                    merged[line] = vim.tbl_extend('force', fact, {why=primary.why or fact.why})
                  elseif not primary.why and fact.why then
                    merged[line] = vim.tbl_extend('keep', primary, {why=fact.why})
                  end
                end
              end
              return merged
            end
            local facts = {head = {}, base = {}, stale = {}}
            for path, blob in pairs(right) do facts.head[path] = lines(blob) end
            for path, blob in pairs(left) do facts.base[path] = lines(blob) end
            local manifest = found[1].working and decode(data[1].files['manifest.json']) or {}
            local copy = type(manifest.workingCopy) == 'table' and manifest.workingCopy or {}
            for path, blob in pairs(type(copy.files) == 'table' and copy.files or {}) do
              if (right[path] or '') ~= blob then facts.stale[path] = true end
            end
            finish(facts)
          end)
        end)
      end
    end)
  end)
end

return M
