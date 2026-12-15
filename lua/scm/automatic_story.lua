local Dcp = require('scm.dcp')
local Files = require('scm.files')
local Explainers = require('scm.review.explainers')
local M = {}

local worker = vim.api.nvim_get_runtime_file('bin/dcp-story-worker.lua', false)[1]

local function run(action, input, done)
  local ok, process = pcall(vim.system, {vim.v.progpath, '-l', worker, action},
    {stdin=vim.json.encode(input), text=true, timeout=60000}, vim.schedule_wrap(function(result)
      done(result.code == 0 and Files.decode(result.stdout) or nil)
    end))
  if not ok then
    vim.schedule(function() done(nil) end)
  else
    return function() pcall(process.kill, process, 15) end
  end
end

local function lock_story(path)
  local uv = vim.uv
  local function take()
    local fd, _, code = uv.fs_open(path, 'wx', 384)
    return fd, code
  end
  local fd, code = take()
  if not fd and code == 'EEXIST' then
    local stat = uv.fs_stat(path)
    if not stat then return nil, true end
    local reader = uv.fs_open(path, 'r', 384)
    local pid
    if reader then
      pid = tonumber(uv.fs_read(reader, 32, 0))
      uv.fs_close(reader)
    end
    local _, _, signal_error
    if pid then _, _, signal_error = uv.kill(pid, 0) end
    if signal_error == 'ESRCH' or (not pid and os.time() - stat.mtime.sec > 600) then
      local current = uv.fs_stat(path)
      if current and current.ino == stat.ino then uv.fs_unlink(path) end
      fd, code = take()
    end
  end
  if not fd then return nil, code == 'EEXIST' end
  local stat = uv.fs_fstat(fd)
  local written = uv.fs_write(fd, tostring(uv.os_getpid()), 0)
  uv.fs_close(fd)
  local released
  local function release()
    if released then return end
    released = true
    local current = uv.fs_stat(path)
    if current and stat and current.ino == stat.ino then uv.fs_unlink(path) end
  end
  if written then return release end
  release()
end

function M.new(opts)
  local states, now = {}, (opts or {}).now or os.time
  local controller, lookups, repos = {}, {}, {}
  local refresh_delay = 3600

  local function branch_id(entry, base)
    return entry.path .. '\0' .. (entry.branch or '') .. '\0' .. base
  end

  local function stop(state)
    local job = state.job
    state.job, state.request, state.resume, state.done, state.manual = nil, nil, nil, nil, nil
    if job and not job.saving then
      if job.cancel then job.cancel() end
      job.release()
    end
  end

  local function run_request(entry, at, manual, done)
    local repo = entry.path
    local tree = at.snapshot_tree
    local key = at.base .. '/' .. tree
    local id = branch_id(entry, at.base)
    local directory = vim.fs.joinpath(vim.fn.stdpath('state'), 'scm', 'story')
    local timestamp = vim.fs.joinpath(directory, vim.fn.sha256(id) .. '.json')
    local state = states[id]
    if not state then
      local previous = Files.read(timestamp)
      state = type(previous) == 'table' and previous or {}
      states[id] = state
    end
    repos[repo] = id
    local function persist()
      pcall(Files.write, timestamp, {
        key=state.key, changed=state.changed, started=state.started, previous=state.previous,
      })
    end
    if state.key ~= key or type(state.changed) ~= 'number' then
      state.key, state.changed, state.failed, state.manual = key, now(), nil, nil
      persist()
    end
    state.done = done
    state.manual = state.manual or manual
    local request = {}
    state.resume, state.request = nil, request
    local selected = vim.tbl_extend('force', entry, {snapshot=at})
    if state.empty == key then
      state.manual = nil
      done(nil)
      return
    end
    if state.job and state.job.key == key then
      state.job.selected = selected
      state.manual = nil
      done(state.story, state.story and 'Updating Story…' or 'Preparing Story…')
      return
    end
    local function read(callback)
      Dcp.story(selected, function(story)
        if state.request == request then callback(story) end
      end)
    end
    local function remember(story, snapshot)
      state.story = story
      local previous = {base=snapshot.base, head=snapshot.head, snapshot_tree=tree, tree=snapshot.tree, index=snapshot.index}
      if state.started ~= key or not vim.deep_equal(state.previous, previous) then
        state.started, state.previous = key, previous
        persist()
      end
    end
    local function generate(waiting)
      local lock_path = vim.fs.joinpath(directory, vim.fn.sha256((at.store or repo) .. '\0' .. at.base .. '\0' .. tree) .. '.lock')
      local release, busy = lock_story(lock_path)
      if not release then
        if busy then
          if not waiting then done(state.story, 'Updating Story…') end
          vim.defer_fn(function()
            if state.request == request then generate(true) end
          end, 500)
        else
          done(state.story, 'Could not update Story · use Source Control menu to retry')
        end
        return
      end
      local job = {key=key, release=release, selected=selected}
      state.job, state.manual = job, nil
      local function close_job()
        release()
        if state.job ~= job then return end
        state.job = nil
        if state.key == key then return true end
        local resume = state.resume
        state.resume = nil
        if resume then resume() end
      end
      local function fail()
        if not close_job() then return end
        state.failed = key
        state.done(state.story, 'Could not update Story · use Source Control menu to retry')
      end
      local function read_latest(callback)
        local expected = job.selected
        Dcp.story(expected, function(story)
          if state.job ~= job or state.key ~= key then close_job(); return end
          if job.selected ~= expected then read_latest(callback); return end
          callback(story, expected.snapshot)
        end)
      end
      done(state.story, state.story and 'Updating Story…' or 'Preparing Story…')
      if state.job ~= job then return end
      read_latest(function(story, snapshot)
        if story then
          if not close_job() then return end
          remember(story, snapshot)
          state.done(story, nil, nil, true)
          return
        end
        local service = Explainers.active()
        job.cancel = run('prompt', {repo=repo, at=at, style=service and service.style}, function(input)
          if state.job ~= job or state.key ~= key then close_job(); return end
          if not input then fail(); return end
          if not input.question then
            if not close_job() then return end
            state.story, state.empty = nil, key
            state.done(nil)
            return
          end
          state.started = key
          persist()
          job.cancel = Explainers.ask(service, input.question, {cwd=repo, max_tokens=4096}, function(problem, answer)
            if state.job ~= job or state.key ~= key then close_job(); return end
            local form = not problem and type(answer) == 'string' and #answer <= 65536
              and require('scm.review.schema').decode(answer)
            if type(form) ~= 'table' then fail(); return end
            job.saving, job.cancel = true, nil
            run('save', {repo=repo, at=at, form=form, partial=input.partial}, function(saved)
              job.saving = nil
              if state.job ~= job or not saved or state.key ~= key then fail(); return end
              read_latest(function(result, saved_snapshot)
                if not close_job() then return end
                if result then remember(result, saved_snapshot) end
                state.done(result, not result and 'Could not read saved Story' or nil, nil, result ~= nil)
              end)
            end)
          end)
        end)
      end)
    end
    local function missing()
      local remaining = refresh_delay - math.max(0, now() - state.changed)
      if state.job and state.job.key ~= key then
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
        remember(story, at)
        done(story)
      elseif state.story or state.manual then
        missing()
      else
        if not state.previous then missing(); return end
        local fallback = vim.tbl_extend('force', entry, {snapshot=state.previous})
        Dcp.story(fallback, function(previous)
          if state.request ~= request then return end
          state.story = previous
          missing()
        end)
      end
    end)
  end

  function controller:cancel(repo)
    local lookup = lookups[repo]
    lookups[repo], repos[repo] = nil, nil
    if lookup and lookup.cancel then lookup.cancel() end
    local prefix = repo .. '\0'
    for id, state in pairs(states) do
      if id:sub(1, #prefix) == prefix then stop(state) end
    end
    return Dcp.set_snapshot({path=repo}, nil)
  end

  function controller:update(entry, manual, done)
    local repo = entry.path
    if not entry.comparison_base or not entry.files or #entry.files == 0 then
      local changed = self:cancel(repo)
      done(nil, nil, nil, changed)
      return
    end
    local previous = lookups[repo]
    if previous and previous.entry == entry then
      previous.done, previous.manual = done, manual or previous.manual
      return
    end
    if previous and previous.cancel then previous.cancel() end
    local lookup = {entry=entry, done=done, manual=manual or (previous and previous.manual
      and previous.entry.branch == entry.branch and previous.entry.comparison_base == entry.comparison_base)}
    lookups[repo] = lookup
    lookup.cancel = run('snapshot', {path=repo, comparison_base=entry.comparison_base}, function(at)
      if lookups[repo] ~= lookup then return end
      lookups[repo] = nil
      if not at then lookup.done(nil, 'Could not inspect changes'); return end
      local previous_id = repos[repo]
      if previous_id and previous_id ~= branch_id(entry, at.base) then
        local previous_state = states[previous_id]
        local key = at.base .. '/' .. at.snapshot_tree
        if previous_state.job and previous_state.job.key == key then
          previous_state.done = function() end
        else
          stop(previous_state)
        end
      end
      local changed = Dcp.set_snapshot(entry, at)
      run_request(entry, at, lookup.manual, function(story, message, remaining, saved)
        lookup.done(story, message, remaining, saved or changed)
        changed = nil
      end)
    end)
  end
  return controller
end

return M
