-- scm.dcp — reads a branch's Story and its lines' Facts from DCP (Diff
-- Context Protocol) data stored in the repository (see the DCP storage spec):
--   refs/dcp/<head>/<base>        story/<claim-id>.json, anchors.json,
--                                 counts.json, runs/<run-id>.json and
--                                 explain/<path>.json
--   refs/dcp-trace/<head>/<base>  trace/<test>/<run-id>.jsonl (values),
--                                 output/<test>/<run-id>.jsonl and
--                                 divergence.json
-- It reads with plain git and needs no DCP server.
--
-- DCP calls a Story's parts groups and their call trees nodes; scm.story
-- calls them Chapters and Steps. This module translates one to the other.
local M = {}

local function git(repo, args, stdin, cb)
  local ok, err = pcall(vim.system, vim.list_extend({'git', '-C', repo}, args), {text=true, stdin=stdin},
    function(out) cb(out.code == 0 and out.stdout or nil) end)
  if not ok then cb(nil, err) end
end

-- The objects `names` name, read with one `git cat-file --batch`: name ->
-- its text, missing names left out.
local function objects(repo, names, cb)
  git(repo, {'cat-file', '--batch'}, table.concat(names, '\n') .. '\n', function(out)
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

-- Read the Story of a Repo Entry's branch, and give it to `done`, or nil
-- when there is no DCP data for its HEAD and Comparison Base.
function M.story(entry, done)
  local finish = vim.schedule_wrap(done)
  local repo, base = entry.path, entry.comparison_base
  if not repo or not base then finish(nil); return end
  git(repo, {'rev-parse', 'HEAD'}, nil, function(out)
    local head = out and vim.trim(out)
    if not head or head == '' then finish(nil); return end
    local ref = ('refs/dcp/%s/%s'):format(head, base)
    git(repo, {'ls-tree', '--name-only', ref .. ':story'}, nil, function(listing)
      if not listing then finish(nil); return end
      local names = {ref .. ':anchors.json', ref .. ':counts.json'}
      for name in listing:gmatch('[^\n]+') do names[#names + 1] = ref .. ':story/' .. name end
      objects(repo, names, function(found)
        local stories = {}
        for i = 3, #names do stories[#stories + 1] = decode(found[names[i]]) end
        local stored = pick(stories)
        if not stored then finish(nil); return end
        local anchors = decode(found[names[1]]) or {}
        local counts = decode(found[names[2]]) or {}
        local untested, ran = {}, {}
        for _, anchor in ipairs(type(counts.untested) == 'table' and counts.untested or {}) do untested[anchor] = true end
        for anchor, total in pairs(type(counts.lines) == 'table' and counts.lines or {}) do
          ran[anchor] = tonumber(type(total) == 'table' and total.total or total)
        end
        -- An anchor names a blob, not a path: HEAD's tree says where each blob is.
        git(repo, {'ls-tree', '-r', '-z', 'HEAD'}, nil, function(tree)
          local paths = {}
          for item in (tree or ''):gmatch('[^%z]+') do
            local sha, path = item:match('^%d+ blob (%x+)\t(.+)$')
            if sha and not paths[sha] then paths[sha] = path end
          end
          local function place(id)
            local anchor = anchors[id or '']
            if type(anchor) ~= 'table' then return nil end
            local range = type(anchor.range) == 'table' and anchor.range or {}
            return paths[anchor.blob or ''], tonumber(range[1]) and range[1] + 1 or nil
          end
          finish(tell(stored, place, untested, ran))
        end)
      end)
    end)
  end)
end

-- Where each blob of a tree is: blob -> path.
local function blobs(repo, tree, cb)
  git(repo, {'ls-tree', '-r', '-z', tree}, nil, function(listing)
    local paths = {}
    for item in (listing or ''):gmatch('[^%z]+') do
      local sha, path = item:match('^%d+ blob (%x+)\t(.+)$')
      if sha and not paths[sha] then paths[sha] = path end
    end
    cb(paths)
  end)
end

local function jsonl(text)
  local records = {}
  for line in (text or ''):gmatch('[^\n]+') do records[#records + 1] = decode(line) end
  return records
end

-- The Facts of every line, from the files of the two refs.
local function gather(files, place)
  local facts = {head = {}, base = {}}
  local function fact(anchor, side)
    local path, line = place(anchor, side)
    if not path or not line then return nil end
    local file = facts[side][path] or {}
    facts[side][path] = file
    file[line] = file[line] or {anchor = anchor, executions = {}, output = {}}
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
    local item = fact(anchor, 'head')
    if item and type(runs_here) == 'number' then item.runs = runs_here end
  end
  for _, anchor in ipairs(type(counts.untested) == 'table' and counts.untested or {}) do
    local item = fact(anchor, 'head')
    if item then item.untested = true end
  end
  -- The values each line held, run by run, and what it printed.
  for name, text in pairs(files) do
    local kind = name:match('^(%a+)/[^/]+/[^/]+%.jsonl$')
    if kind == 'trace' or kind == 'output' then
      local records = jsonl(text)
      local header = records[1] or {}
      local run = runs[header.run or ''] or {}
      local side = (run.side or header.side) == 'base' and 'base' or 'head'
      local test = run.test or header.test
      local attempt = run.attempt or header.attempt
      for i = 2, #records do
        local record = records[i]
        if kind == 'trace' and record and record.t == 'x' then
          local item = fact(record.a, side)
          if item then
            local values = {}
            for _, v in ipairs(type(record.v) == 'table' and record.v or {}) do
              if type(v) == 'table' then values[#values + 1] = {name = v[1], repr = v[2], type = v[3], write = v[4] == 1} end
            end
            item.executions[#item.executions + 1] = {test = test, attempt = attempt, iteration = record.i,
              values = values, seq = record.s}
          end
        elseif kind == 'output' and record and record.t == 'o' and type(record.by) == 'table' then
          local item = fact(record.by[1], side)
          if item then
            item.output[#item.output + 1] = {text = record.x, stream = record.st, test = test, exact = record.at ~= 'n',
              seq = record.s}
          end
        end
      end
    end
  end
  -- Executions in the order the tests ran them.
  for _, side in pairs(facts) do
    for _, file in pairs(side) do
      for _, item in pairs(file) do
        table.sort(item.executions, function(a, b)
          if a.test ~= b.test then return tostring(a.test) < tostring(b.test) end
          return (tonumber(a.seq) or 0) < (tonumber(b.seq) or 0)
        end)
        table.sort(item.output, function(a, b) return (tonumber(a.seq) or 0) < (tonumber(b.seq) or 0) end)
      end
    end
  end
  -- Which lines behave differently than before, and how they first did.
  for _, divergence in ipairs(decode(files['divergence.json']) or {}) do
    if type(divergence) == 'table' then
      for _, anchor in ipairs(type(divergence.differs) == 'table' and divergence.differs or {}) do
        local item = fact(anchor, 'head')
        if item then item.differs = true end
      end
      local first = type(divergence.first) == 'table' and divergence.first or {}
      local head = type(first.head) == 'table' and first.head or {}
      local anchor = head.anchor or (type(head.location) == 'table' and head.location.anchor)
      local item = anchor and fact(anchor, 'head')
      if item and type(first.summary) == 'string' then item.divergence = first.summary end
    end
  end
  -- Why each line was written.
  for name, text in pairs(files) do
    if name:match('^explain/.+%.json$') then
      for _, claim in ipairs((decode(text) or {}).claims or {}) do
        if type(claim) == 'table' and claim.target == 'line' then
          local item = fact(claim.anchor, claim.side == 'base' and 'base' or 'head')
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

-- The Facts already read, by the commits of the two refs.
local read_facts = {}

-- Read the Facts of every line of a Repo Entry's branch and give them to
-- `done`, as {head = {[path] = {[line] = fact}}, base = {...}} (see
-- scm.facts), or nil when there is no DCP data for its HEAD and Comparison
-- Base. Values and output are read only from refs/dcp-trace, which is kept
-- apart because it may hold what a program printed.
function M.facts(entry, done)
  local finish = vim.schedule_wrap(done)
  local repo, base = entry.path, entry.comparison_base
  if not repo or not base then finish(nil); return end
  git(repo, {'rev-parse', 'HEAD'}, nil, function(out)
    local head = out and vim.trim(out)
    if not head or head == '' then finish(nil); return end
    local refs = {('refs/dcp/%s/%s'):format(head, base), ('refs/dcp-trace/%s/%s'):format(head, base)}
    git(repo, {'for-each-ref', '--format=%(refname) %(objectname)', refs[1], refs[2]}, nil, function(listing)
      local commits = {}
      for ref, sha in (listing or ''):gmatch('(%S+) (%x+)') do commits[ref] = sha end
      if not commits[refs[1]] and not commits[refs[2]] then finish(nil); return end
      local key = table.concat({repo, head, base, commits[refs[1]] or '', commits[refs[2]] or ''}, ' ')
      if read_facts[key] then finish(read_facts[key]); return end
      local names, waiting = {}, 0
      local function listed()
        waiting = waiting - 1
        if waiting > 0 then return end
        objects(repo, vim.tbl_keys(names), function(found)
          local files = {}
          for object, file in pairs(names) do files[file] = found[object] end
          blobs(repo, head, function(head_paths)
            blobs(repo, base, function(base_paths)
              local anchors = decode(files['anchors.json']) or {}
              local function place(id, side)
                local anchor = anchors[id or '']
                if type(anchor) ~= 'table' or type(anchor.range) ~= 'table' or not tonumber(anchor.range[1]) then
                  return nil
                end
                local paths = side == 'base' and base_paths or head_paths
                return paths[anchor.blob or ''], anchor.range[1] + 1
              end
              local facts = gather(files, place)
              read_facts[key] = facts
              finish(facts)
            end)
          end)
        end)
      end
      for _, ref in ipairs(refs) do
        if commits[ref] then
          waiting = waiting + 1
          git(repo, {'ls-tree', '-r', '--name-only', commits[ref]}, nil, function(tree)
            for file in (tree or ''):gmatch('[^\n]+') do
              local wanted = file == 'anchors.json' or file == 'counts.json' or file == 'divergence.json'
                or file:match('^runs/') or file:match('^explain/') or file:match('^trace/') or file:match('^output/')
              if wanted then names[commits[ref] .. ':' .. file] = file end
            end
            listed()
          end)
        end
      end
    end)
  end)
end

return M
