-- scm.dcp — reads a branch's Story from DCP (Diff Context Protocol) data
-- stored in the repository: the commit at refs/dcp/<head>/<base>, whose tree
-- holds story/<claim-id>.json, anchors.json and counts.json (see the DCP
-- storage spec). It reads with plain git and needs no DCP server.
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
-- path and line; `untested` is the set of anchors no run reached.
local function tell(stored, place, untested)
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
          local missed = 0
          for _, anchor in ipairs(type(lines[node.step or '']) == 'table' and lines[node.step] or {}) do
            if untested[anchor] then missed = missed + 1 end
          end
          steps[#steps + 1] = {id = node.id, name = node.name, depth = depth, kind = kind, path = path,
            line = line, runs = tonumber(node.count), untested = missed > 0 and missed or nil}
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
        local untested = {}
        for _, anchor in ipairs((decode(found[names[2]]) or {}).untested or {}) do untested[anchor] = true end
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
          finish(tell(stored, place, untested))
        end)
      end)
    end)
  end)
end

return M
