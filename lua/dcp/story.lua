-- dcp.story — a producer of authored claims: it stores the Story of a
-- change, and why its lines were written, as told by whoever wrote the change
-- (a person, or the coding agent that made it, which knows best). It takes a
-- short, hand-writable form and stores it as the DCP storage spec asks:
-- story/<claim-id>.json, explain/<path>.json and anchors.json under
-- refs/dcp/<head>/<base> in the DCP store (refs/dcp-wip/<tree>/<base> for a
-- working copy that is not committed yet).
--
-- The form, as JSON:
--   gist      one line: what the change does
--   chapters  {{title, gist, calls = {Call...}}...} in the order to read them
--   lines     {{path, line, gist, before, detail, predicted = {when, values =
--             {{name, value}...}}}...}: why a line was written
--   model     the model that wrote it, if one did
-- A Call is {name, path, line, last, context, process, children = {Call...}}:
-- one call in the order it runs, with what it calls under it. `line` is where
-- it is in the head commit and `last` the last line of it that the Story is
-- about (default: `line`). A call none of whose lines changed is context.
local Store = require('dcp.store')
local M = {}

M.PRODUCER = {name = 'dcp-story', version = '0.1.0'}

local function short(value, limit)
  if type(value) ~= 'string' then return nil end
  value = vim.trim(value:gsub('%s+', ' '))
  if value == '' then return nil end
  return vim.fn.strcharpart(value, 0, limit)
end

-- Turn the form into the stored story and explanations. `at` gives what the
-- change is: {repo, base, head, changes = Store.changes(...)}.
function M.build(form, at)
  assert(type(form) == 'table' and type(form.chapters) == 'table', 'dcp story: the form needs chapters')
  local anchors = Store.anchors()
  local blobs = {}
  local function blob(path)
    if blobs[path] == nil then blobs[path] = Store.blob(at.repo, at.head, path) or false end
    return blobs[path] or nil
  end
  local changed = {}
  for path, file in pairs(at.changes) do
    changed[path] = {}
    for _, n in ipairs(file.added) do changed[path][n] = true end
  end
  local provenance = {kind = 'authored', producer = M.PRODUCER, created = Store.now(), model = short(form.model, 80)}
  local groups, trees = {}, {}
  for index, chapter in ipairs(form.chapters) do
    local title = assert(short(chapter.title, 60), 'dcp story: every chapter needs a title')
    -- Ids come from what they name, so a Story told again keeps them.
    local group = {id = 'g' .. Store.hash(title):sub(1, 8), order = index, orderBasis = 'run', title = title,
      gist = short(chapter.gist, 200) or '', dependsOn = Store.list(), hunks = Store.list(), steps = Store.list()}
    local count = 0
    local function node(call, parent)
      count = count + 1
      local name = assert(short(call.name, 48), 'dcp story: every call needs a name')
      local item = {id = group.id .. '.n' .. count, name = name, kind = call.process and 'process' or 'function',
        edge = call.process and 'process' or 'call', changed = false, context = false, children = Store.list()}
      local path, line = call.path, tonumber(call.line)
      local file = path and blob(path)
      if file and line then
        item.anchor = anchors:line(file, line)
        local lines = Store.list()
        for n = line, math.max(line, tonumber(call.last) or line) do
          if changed[path] and changed[path][n] then lines[#lines + 1] = anchors:line(file, n) end
        end
        if #lines > 0 then
          item.changed = true
          local step = {id = 's' .. Store.hash(path .. '\0' .. name):sub(1, 8), order = #group.steps + 1, name = name,
            anchor = item.anchor, lines = lines, path = path}
          group.steps[#group.steps + 1] = step
          item.step = step.id
        end
      end
      if not item.changed and not call.process then item.context = true end
      if call.context then item.changed, item.context, item.step = false, true, nil end
      for _, child in ipairs(type(call.children) == 'table' and call.children or {}) do
        item.children[#item.children + 1] = node(child, item)
      end
      return item
    end
    local roots = Store.list()
    for _, call in ipairs(type(chapter.calls) == 'table' and chapter.calls or {}) do roots[#roots + 1] = node(call) end
    groups[#groups + 1] = group
    trees[group.id] = roots
  end
  local story = {gist = short(form.gist, 200) or '', groups = groups, ungrouped = Store.list(), callTrees = trees,
    provenance = provenance}
  story.id = Store.claim_id(story)
  -- Why each line was written, by file.
  local explained = {}
  for _, item in ipairs(type(form.lines) == 'table' and form.lines or {}) do
    local file = type(item) == 'table' and item.path and blob(item.path)
    local line = file and tonumber(item.line)
    if line then
      local claim = {target = 'line', anchor = anchors:line(file, line), side = 'head', path = item.path,
        gist = short(item.gist, 200) or '', before = short(item.before, 200),
        detail = short(item.detail, 2000) and {kind = 'plaintext', value = short(item.detail, 2000)} or nil,
        provenance = provenance}
      if type(item.predicted) == 'table' and type(item.predicted.values) == 'table' then
        -- A guess is stored only for a line no test reaches, and says it is one.
        local values = Store.list()
        for _, v in ipairs(item.predicted.values) do
          if type(v) == 'table' and v.name and v.value then values[#values + 1] = {tostring(v.name), tostring(v.value)} end
        end
        if #values > 0 then
          claim.predicted = {when = short(item.predicted.when, 80), values = values}
        end
      end
      claim.id = Store.claim_id(claim)
      explained[item.path] = explained[item.path] or {}
      table.insert(explained[item.path], claim)
    end
  end
  return story, explained, anchors.spelled
end

-- Store a Story told in the form above for the change base..head in `repo`
-- (opts: base, head, working: true for the working copy as it is on disk).
-- Returns the ref and the story's id.
function M.store(repo, form, opts)
  return M.store_snapshot(repo, form, Store.change(repo, opts or {}))
end

function M.store_snapshot(repo, form, at, changes)
  local head, base = at.target, at.base
  changes = changes or Store.changes(repo, base, head)
  local story, explained, spelled = M.build(form, {repo = repo, base = base, head = head, changes = changes})
  local ref = at.ref
  local snapshot = vim.tbl_extend('force', at, {files = Store.files(repo, at, changes)})
  Store.write(repo, ref, function(parent)
    local stored = Store.read(repo, parent, function(path)
      return path == 'anchors.json' or path == 'manifest.json' or path:match('^explain/')
    end)
    local files = {
      ['story/' .. story.id .. '.json'] = Store.encode(story),
      ['anchors.json'] = Store.merge_anchors(stored['anchors.json'], spelled),
      ['manifest.json'] = Store.manifest(snapshot, M.PRODUCER, stored['manifest.json']),
    }
    for path, claims in pairs(explained) do
      local name = 'explain/' .. path .. '.json'
      -- Replace this producer's explanations on every line it explains again.
      local ok, old = pcall(vim.json.decode, stored[name] or '{}')
      local by_id, told = {}, {}
      for _, claim in ipairs(claims) do told[claim.anchor] = true end
      for _, claim in ipairs(ok and type(old) == 'table' and old.claims or {}) do
        local mine = type(claim.provenance) == 'table' and type(claim.provenance.producer) == 'table'
          and claim.provenance.producer.name == M.PRODUCER.name
        if not (mine and told[claim.anchor]) then by_id[claim.id] = claim end
      end
      for _, claim in ipairs(claims) do by_id[claim.id] = claim end
      local ids = vim.tbl_keys(by_id)
      table.sort(ids)
      files[name] = Store.encode({path = path, claims = vim.tbl_map(function(id) return by_id[id] end, ids)})
    end
    return files
  end, at)
  if at.tree then Store.prune(repo, base, at.tree) end
  return ref, story.id
end

return M
