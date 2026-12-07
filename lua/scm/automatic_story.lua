local Dcp = require('scm.dcp')
local Files = require('scm.files')
local Explainers = require('scm.review.explainers')
local M = {}

local worker = vim.api.nvim_get_runtime_file('bin/dcp-story-worker.lua', false)[1]

local function run(action, input, done)
  local ok = pcall(vim.system, {vim.v.progpath, '-l', worker, action},
    {stdin=vim.json.encode(input), text=true, timeout=60000}, vim.schedule_wrap(function(result)
      done(result.code == 0 and Files.decode(result.stdout) or nil)
    end))
  if not ok then vim.schedule(function() done(nil) end) end
end

function M.new(opts)
  local states, now = {}, (opts or {}).now or os.time
  local controller, lookups = {}, {}
  local refresh_delay = 3600

  local function run_request(entry, at, manual, done)
    local repo = entry.path
    local tree = at.snapshot_tree
    local key = at.base .. '/' .. tree
    local id = repo .. '\0' .. (entry.branch or '') .. '\0' .. at.base
    local timestamp = vim.fs.joinpath(vim.fn.stdpath('state'), 'scm', 'story', vim.fn.sha256(id) .. '.json')
    local state = states[id]
    if not state then
      local previous = Files.read(timestamp)
      state = type(previous) == 'table' and previous or {}
      states[id] = state
    end
    if state.key ~= key or type(state.changed) ~= 'number' then
      state.key, state.changed, state.failed, state.manual = key, now(), nil, nil
      pcall(Files.write, timestamp, {key=key, changed=state.changed})
    end
    state.done = done
    state.manual = state.manual or manual
    if state.job == key then
      state.manual = nil
      done(state.story, state.story and 'Updating Story…' or 'Preparing Story…')
      return
    end
    local request = {}
    state.resume = nil
    state.request = request
    local selected = vim.tbl_extend('force', entry, {snapshot=at})
    local function read(callback)
      Dcp.story(selected, function(story)
        if state.request == request then callback(story) end
      end)
    end
    local function generate()
      if state.job then done(state.story, 'Updating Story…'); return end
      local service = Explainers.active()
      state.job, state.manual = key, nil
      done(state.story, state.story and 'Updating Story…' or 'Preparing Story…')
      local function moved()
        state.job = nil
        local resume = state.resume
        state.resume = nil
        if resume then resume() end
      end
      local function finish_saved(saved)
        if state.key ~= key then moved(); return end
        if not saved then
          state.job = nil
          state.failed = key
          state.done(state.story, 'Could not update Story · use Source Control menu to retry')
          return
        end
        Dcp.story(selected, function(story)
          if state.key ~= key then moved(); return end
          state.job = nil
          state.story = story
          state.done(story, not story and 'Could not read saved Story' or nil, nil, story ~= nil)
        end)
      end
      run('prompt', {repo=repo, at=at, style=service and service.style}, function(input)
        if state.key ~= key or not input then finish_saved(false); return end
        if not input.question then
          state.job = nil
          state.done(nil)
          return
        end
        state.started = key
        Explainers.ask(service, input.question, {cwd=repo, max_tokens=4096}, function(problem, answer)
          local form = not problem and type(answer) == 'string' and #answer <= 65536
            and require('scm.review.schema').decode(answer)
          if type(form) ~= 'table' then finish_saved(false); return end
          run('save', {repo=repo, at=at, form=form, partial=input.partial}, finish_saved)
        end)
      end)
    end
    local function missing()
      local remaining = refresh_delay - math.max(0, now() - state.changed)
      if state.job and state.job ~= key then
        state.resume = function()
          if state.request == request then
            run_request(entry, at, state.manual, state.done)
          end
        end
        done(state.story, 'Out of date')
      elseif not state.manual and state.failed == key then
        done(state.story, 'Could not update Story · use Source Control menu to retry')
      elseif not state.manual and (state.story or (state.started and state.started ~= key)) and remaining > 0 then
        done(state.story, 'Out of date', remaining)
      else
        generate()
      end
    end
    read(function(story)
      if story then
        state.manual = nil
        state.story = story
        done(story)
      elseif state.story or state.manual then
        missing()
      else
        Dcp.story(entry, function(previous)
          if state.request ~= request then return end
          state.story = previous
          missing()
        end)
      end
    end)
  end

  function controller:update(entry, manual, done)
    if not entry.comparison_base or not entry.files or #entry.files == 0 then
      done(nil)
      return
    end
    local repo = entry.path
    local id = repo .. '\0' .. (entry.branch or '') .. '\0' .. entry.comparison_base
    local lookup = {manual=manual or (lookups[id] and lookups[id].manual)}
    lookups[id] = lookup
    run('snapshot', entry, function(at)
      if lookups[id] ~= lookup then return end
      lookups[id] = nil
      if not at then done(nil, 'Could not inspect changes'); return end
      run_request(entry, at, lookup.manual, done)
    end)
  end
  return controller
end

return M
