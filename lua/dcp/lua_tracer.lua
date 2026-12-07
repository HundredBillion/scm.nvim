-- dcp.lua_tracer — a DCP tracer for Lua code tested with `nvim -l <test>`.
-- It runs each test on both sides of a change, the head and the base, each in
-- a checkout of its own, watching the Lua lines the change touched (added
-- lines on the head side, removed ones on the base side). What it observes is
-- stored in the DCP store (dcp.store) as the DCP storage spec asks:
--   refs/dcp/<head>/<base>        runs/<run-id>.json (counts, no values),
--                                 counts.json, anchors.json
--   refs/dcp-trace/<head>/<base>  trace/<test>/<run-id>.jsonl (values),
--                                 output/<test>/<run-id>.jsonl, divergence.json
-- The second ref holds what the programs printed and the values they held,
-- so it is kept apart: push it only when that is safe to share. A working
-- copy's changes are traced as they are on disk, under refs/dcp-wip/<tree>/….
local Store = require('dcp.store')
local sha256 = require('dcp.sha256')
local M = {}

M.PRODUCER = {name = 'dcp-lua', version = '0.1.0'}
M.TIMEOUT = 120000

local function hook_path()
  return vim.api.nvim_get_runtime_file('lua/dcp/lua_hook.lua', false)[1]
    or (debug.getinfo(1, 'S').source:sub(2):gsub('lua_tracer%.lua$', 'lua_hook.lua'))
end

local function toolchain()
  local v = vim.version()
  return ('nvim-%d.%d.%d-%s'):format(v.major, v.minor, v.patch, jit and jit.version or _VERSION):gsub(' ', '-')
end

local function random_hex(n)
  local digits = {}
  for i = 1, n do digits[i] = ('%x'):format(math.random(0, 15)) end
  return table.concat(digits)
end

-- The lines one side of a change watches: {[path] = {[line] = anchor}}.
local function watched(repo, commit, changes, side, anchors)
  local watch, count = {}, 0
  for path, file in pairs(changes) do
    local here = side == 'base' and (file.orig or path) or path
    local lines = side == 'base' and file.removed or file.added
    if here:match('%.lua$') and #lines > 0 then
      local blob = Store.blob(repo, commit, here)
      if blob then
        watch[here] = {}
        for _, n in ipairs(lines) do
          watch[here][tostring(n)] = anchors:line(blob, n)
          count = count + 1
        end
      end
    end
  end
  return watch, count
end

-- Run one test in the checkout `dir` and give what the hook recorded.
local function run_one(dir, test, watch)
  local config, out = vim.fn.tempname(), vim.fn.tempname()
  vim.fn.writefile({vim.json.encode({watch = watch, out = out})}, config)
  local started, clock = Store.now(), vim.uv.hrtime()
  local result = vim.system({vim.v.progpath, '--headless', '-l', hook_path(), config, test},
    {cwd = dir, text = true, timeout = M.TIMEOUT}):wait()
  local recorded = {}
  if vim.fn.filereadable(out) == 1 then
    local ok, value = pcall(vim.json.decode, table.concat(vim.fn.readfile(out), '\n'))
    if ok and type(value) == 'table' then recorded = value end
  end
  os.remove(config); os.remove(out)
  local status = recorded.status or 'error'
  if result.code ~= 0 and status == 'passed' then status = 'failed' end
  if result.signal == 15 or result.code == 124 then status = 'timeout' end
  return {status = status, counts = recorded.counts or {}, events = recorded.events or {}, started = started,
    duration = math.floor((vim.uv.hrtime() - clock) / 1e6), stderr = result.stderr}
end

-- What an execution wrote, as one comparable string, and its values by name.
local function written(event)
  local parts, by_name = {}, {}
  for _, v in ipairs(event.v or {}) do
    by_name[v[1]] = v[2]
    if v[4] == 1 then parts[#parts + 1] = v[1] .. '=' .. v[2] end
  end
  if #parts == 0 then
    for _, v in ipairs(event.v or {}) do parts[#parts + 1] = v[1] .. '=' .. v[2] end
  end
  return table.concat(parts, ' '), by_name
end

-- Where a test first behaves differently on the head side than on the base
-- side, comparing each removed line with the added line in its place.
local function diverge(test, base_run, head_run, pairs_)
  local function by_anchor(run)
    local found = {}
    for _, event in ipairs(run.events) do
      if event.t == 'x' then
        found[event.a] = found[event.a] or {}
        table.insert(found[event.a], event)
      end
    end
    return found
  end
  local was, now = by_anchor(base_run), by_anchor(head_run)
  local differs, first = {}, nil
  for _, pair in ipairs(pairs_) do
    local before, after = was[pair.base] or {}, now[pair.head] or {}
    local found
    for i = 1, math.max(#before, #after) do
      local b, a = before[i], after[i]
      if not b or not a then
        found = {kind = 'path', seq = (a or b).s, base = b, head = a,
          summary = ('%s runs %d times, ran %d times before'):format(pair.name, #after, #before)}
        break
      end
      local b_text, b_values = written(b)
      local a_text, a_values = written(a)
      if b_text ~= a_text then
        local name, old, new
        for _, v in ipairs(a.v or {}) do
          if b_values[v[1]] ~= v[2] then name, old, new = v[1], b_values[v[1]] or 'nothing', v[2]; break end
        end
        found = {kind = 'value', seq = a.s, base = b, head = a,
          value = name and {name = name, base = old, head = new} or nil,
          summary = name and ('%s is %s, was %s, at iteration %d'):format(name, new, old, i)
            or ('%s writes %s, wrote %s before'):format(pair.name, a_text, b_text)}
        break
      end
    end
    if found then
      differs[#differs + 1] = pair.head
      if not first or found.seq < first.seq then first = found; first.pair = pair end
    end
  end
  local entry = {test = test, diverges = #differs > 0, differs = Store.list(differs),
    provenance = {kind = 'observed', producer = M.PRODUCER, created = Store.now(), runs = {base_run.id, head_run.id}}}
  if first then
    entry.first = {kind = first.kind, summary = first.summary, value = first.value,
      head = first.head and {execution = {run = head_run.id, seq = first.head.s},
        location = {anchor = first.pair.head, side = 'head'}} or {location = {anchor = first.pair.head, side = 'head'}},
      base = first.base and {execution = {run = base_run.id, seq = first.base.s},
        location = {anchor = first.pair.base, side = 'base'}} or nil}
  end
  return entry
end

-- The tests to run: those named, or every tests/*_test.lua at the head.
local function tests_of(repo, head, named)
  if named and #named > 0 then return named end
  local listing = Store.git(repo, {'ls-tree', '--name-only', head, 'tests/'}) or ''
  local tests = {}
  for path in listing:gmatch('[^\n]+') do
    if path:match('_test%.lua$') then tests[#tests + 1] = path end
  end
  return tests
end

-- Trace the change base..head in `repo`. `opts`: base, head, working (true
-- to trace the working copy as it is on disk instead of a commit), tests
-- (paths of test files), log (function(text) for progress). Returns the two
-- refs.
function M.trace(repo, opts)
  opts = opts or {}
  local log = opts.log or function() end
  math.randomseed(vim.uv.hrtime() % 2 ^ 31)
  local at = Store.change(repo, opts)
  -- `head` is what is traced on the head side: a commit, or a working copy's tree.
  local head, base = at.target, at.base
  local changes = Store.changes(repo, base, head)
  local anchors = Store.anchors()
  local tests = tests_of(repo, head, opts.tests)
  local sides = {}
  for _, side in ipairs({'head', 'base'}) do
    local commit = side == 'head' and head or base
    local watch, count = watched(repo, commit, changes, side, anchors)
    sides[side] = {commit = commit, checkout = side == 'head' and at.checkout or commit, watch = watch, count = count}
  end
  if sides.head.count == 0 then error('dcp: the change touches no Lua lines to watch', 0) end
  -- Each removed line paired with the added line in its place.
  local pairs_ = {}
  for path, file in pairs(changes) do
    local base_blob = Store.blob(repo, base, file.orig or path)
    local head_blob = Store.blob(repo, head, path)
    if path:match('%.lua$') and base_blob and head_blob then
      for _, hunk in ipairs(file.hunks) do
        for i = 1, math.min(#hunk.removed, #hunk.added) do
          pairs_[#pairs_ + 1] = {base = anchors:line(base_blob, hunk.removed[i]),
            head = anchors:line(head_blob, hunk.added[i]), name = path .. ':' .. hunk.added[i]}
        end
      end
    end
  end
  local tree = at.snapshot_tree
  local ref, trace_ref = at.ref, at.trace_ref
  local files, trace_files, runs, results = {}, {}, {}, {}
  for _, side in ipairs({'head', 'base'}) do
    local info = sides[side]
    if info.count > 0 then
      local dir = vim.fn.tempname()
      assert(Store.git(repo, {'worktree', 'add', '--detach', '--quiet', dir, info.checkout}))
      local ok, err = pcall(function()
        for _, test in ipairs(tests) do
          if vim.fn.filereadable(dir .. '/' .. test) == 1 then
            log(('%s %s'):format(side, test))
            local result = run_one(dir, test, info.watch)
            local watch_ids = {}
            for _, lines in pairs(info.watch) do
              for _, anchor in pairs(lines) do watch_ids[#watch_ids + 1] = anchor end
            end
            table.sort(watch_ids)
            local inputs = {tracer = M.PRODUCER, toolchain = toolchain(), test = test,
              command = {'nvim', '-l', '{test}'}, env = vim.empty_dict(), watch = Store.list(watch_ids),
              deps = {{'', side == 'head' and tree or Store.git(repo, {'rev-parse', base .. '^{tree}'})}}}
            local input_hash = 'i' .. Store.hash(inputs):sub(1, 16)
            local id = ('r%s-%s1-%s'):format(input_hash:sub(2, 9), side:sub(1, 1), random_hex(4))
            result.id = id
            local counts = {}
            for anchor in pairs(result.counts) do counts[anchor] = result.counts[anchor] end
            for _, anchor in ipairs(watch_ids) do counts[anchor] = counts[anchor] or 0 end
            runs[id] = {id = id, test = test, side = side, attempt = 1, status = result.status, inputHash = input_hash,
              inputs = inputs, durationMs = result.duration, started = result.started, counts = counts}
            files['runs/' .. id .. '.json'] = Store.encode(runs[id])
            local key = sha256(test):sub(1, 16)
            local trace = {vim.json.encode({t = 'run', run = id, test = test, side = side, attempt = 1})}
            local output = {vim.json.encode({t = 'run', run = id})}
            local last = 0
            for _, event in ipairs(result.events) do
              last = math.max(last, event.s)
              if event.t == 'x' then trace[#trace + 1] = vim.json.encode(event)
              else output[#output + 1] = vim.json.encode(event) end
            end
            trace[#trace + 1] = vim.json.encode({t = 'end', s = last + 1, status = result.status})
            trace_files[('trace/%s/%s.jsonl'):format(key, id)] = table.concat(trace, '\n') .. '\n'
            trace_files[('output/%s/%s.jsonl'):format(key, id)] = table.concat(output, '\n') .. '\n'
            results[test] = results[test] or {}
            results[test][side] = result
            if result.status ~= 'passed' then log(('  %s: %s'):format(result.status, vim.trim(result.stderr or ''):sub(1, 300))) end
          end
        end
      end)
      Store.git(repo, {'worktree', 'remove', '--force', dir})
      if not ok then error(err, 0) end
    end
  end
  at.files = Store.files(repo, at, changes)
  Store.write_refs(repo, {ref, trace_ref}, function(parents)
    local files, trace_files, runs = vim.deepcopy(files), vim.deepcopy(trace_files), vim.deepcopy(runs)
    -- Earlier runs of this tracer for the same tests are replaced.
    local stored = Store.read(repo, parents[ref], function(path)
      return path == 'anchors.json' or path == 'manifest.json' or path:match('^runs/')
    end)
    local stored_trace = Store.read(repo, parents[trace_ref], function(path)
      return path == 'divergence.json' or path == 'manifest.json'
    end)
    for path, text in pairs(stored) do
      local id = path:match('^runs/(.+)%.json$')
      local ok, run = pcall(vim.json.decode, text or '')
      if id and ok and type(run) == 'table' and run.inputs and run.inputs.tracer
        and run.inputs.tracer.name == M.PRODUCER.name and results[run.test] then
        files[path] = false
        local key = sha256(run.test):sub(1, 16)
        trace_files[('trace/%s/%s.jsonl'):format(key, id)] = false
        trace_files[('output/%s/%s.jsonl'):format(key, id)] = false
      elseif id and ok and type(run) == 'table' then
        runs[id] = runs[id] or run
      end
    end
    -- How often each line ran, over one run of each test, and the changed lines
    -- no test reached.
    local lines, reached, watched_head = {}, {}, {}
    for _, run in pairs(runs) do
      for anchor, n in pairs(run.counts or {}) do
        if run.side == 'head' then watched_head[anchor] = true end
        local item = lines[anchor] or {total = 0, byTest = {}}
        lines[anchor] = item
        item.total = item.total + n
        item.byTest[run.test] = (item.byTest[run.test] or 0) + n
        if n > 0 then reached[anchor] = true end
      end
    end
    local untested = {}
    for anchor in pairs(watched_head) do if not reached[anchor] then untested[#untested + 1] = anchor end end
    table.sort(untested)
    local run_ids = vim.tbl_keys(runs)
    table.sort(run_ids)
    files['counts.json'] = Store.encode({runs = run_ids, lines = lines, untested = Store.list(untested)})
    -- Where each test first behaves differently than before.
    local divergence = {}
    local ok, old = pcall(vim.json.decode, stored_trace['divergence.json'] or '[]')
    for _, item in ipairs(ok and type(old) == 'table' and old or {}) do
      if type(item) == 'table' and not results[item.test] then divergence[#divergence + 1] = item end
    end
    for test, sides_run in pairs(results) do
      if sides_run.head and sides_run.base then
        divergence[#divergence + 1] = diverge(test, sides_run.base, sides_run.head, pairs_)
      end
    end
    table.sort(divergence, function(a, b) return a.test < b.test end)
    trace_files['divergence.json'] = Store.encode(Store.list(divergence))
    files['anchors.json'] = Store.merge_anchors(stored['anchors.json'], anchors.spelled)
    files['manifest.json'] = Store.manifest(at, M.PRODUCER, stored['manifest.json'])
    trace_files['manifest.json'] = Store.manifest(at, M.PRODUCER, stored_trace['manifest.json'])
    return {[ref] = files, [trace_ref] = trace_files}
  end, at)
  if at.tree then Store.prune(repo, base, at.tree) end
  return ref, trace_ref
end

return M
