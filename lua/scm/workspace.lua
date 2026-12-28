local M = {}
local core, model, scope = require('scm.core'), require('scm.model'), require('scm.scope')
local active, options
local ask_stories, update_stories, refresh
local function ui_snapshot(state)
  local ui = state.ui
  return {mode=ui.mode, folded=ui.folded, cursor=ui.cursor,
    editing=ui.editing_repo and model.input_id(ui.editing_repo) or nil}
end
local function render(state, keep_index)
  if active ~= state or not state.view then return end
  local old = state.rows and state.rows[state.view.selection and state.view:selection() or state.selected]
  local anchor = state.select_id or (not keep_index and old and old.id)
  state.select_id = nil
  local rows = model.rows(state.entries, state.ui)
  if state.error then rows = {{id='error', kind='note', depth=0, label=tostring(state.error), error=true}} end
  -- Typing ends when the commit box it was going into is no longer listed.
  local editing = state.ui.editing_repo and model.input_id(state.ui.editing_repo)
  for i, row in ipairs(rows) do
    if row.id == anchor then state.selected = i end
    if row.id == editing then editing = nil end
  end
  if editing then state.ui.editing_repo, state.ui.cursor = nil, nil end
  state.rows = rows
  state.selected = math.max(1, math.min(state.selected, #rows))
  state.view:render(rows, state.selected, ui_snapshot(state))
end
local policy = require('scm.refresh')
function refresh(state, request)
  if active ~= state then return end
  policy.request(state, request, {
    start = function(pending, done, progress) core.refresh(state.root, options, done, pending, progress, progress) end,
    deliver = function(entries, err)
      if not err then state.entries = entries end
      state.error = err
      if not err then
        if options.story_auto then update_stories(state)
        elseif state.ui.mode == 'story' then ask_stories(state) end
      end
      render(state)
      -- What a diff on screen compares may be what just changed.
      require('scm.diff').reload()
    end,
    progress = function(entries)
      state.entries = entries
      render(state)
    end,
    alive = function() return active == state end,
  })
end
function M.focus(side)
  if side and side ~= 'left' then return false end
  if not active or active.tab ~= vim.api.nvim_get_current_tabpage() then return false end
  return active.view and active.view.focus and active.view:focus() or false
end
local function clear_story_requests(state)
  for path in pairs(state.story_requests) do
    options.story_controller:cancel(path)
  end
  state.story_requests, state.story_deadlines, state.story_entries = {}, {}, {}
  if state.story_timer then
    state.story_timer:stop()
    state.story_timer:close()
    state.story_timer = nil
  end
end

function M.close()
  local old = active
  active = nil
  if not old then return end
  clear_story_requests(old)
  if old.view then old.view:close() end
end
local function editor(state)
  local function valid(win)
    return win and vim.api.nvim_win_is_valid(win)
      and vim.api.nvim_win_get_tabpage(win) == state.tab
      and vim.api.nvim_win_get_config(win).relative == ''
      and (vim.bo[vim.api.nvim_win_get_buf(win)].buftype == ''
        -- A diff is shown where the editor is, and the next file replaces it.
        or vim.b[vim.api.nvim_win_get_buf(win)].scm_diff == true)
  end
  -- A window showing a throwaway page, such as a start screen: nothing is lost
  -- by opening a file over it. A fixed-width window is a sidebar, the Panel's
  -- own split included, and is never taken.
  local function replaceable(candidate)
    if vim.api.nvim_win_get_config(candidate).relative ~= '' or vim.wo[candidate].winfixwidth then return false end
    local buf = vim.api.nvim_win_get_buf(candidate)
    return vim.bo[buf].buftype == 'nofile' and vim.bo[buf].bufhidden == 'wipe' and not vim.bo[buf].buflisted
  end
  local function pick()
    for _, known in ipairs({vim.api.nvim_get_current_win(), state.editor or false}) do
      if valid(known) then return known end
    end
    local windows = vim.api.nvim_tabpage_list_wins(state.tab)
    for _, usable in ipairs({valid, replaceable}) do
      for _, candidate in ipairs(windows) do
        if usable(candidate) then return candidate end
      end
    end
  end
  local win = pick()
  if not win then
    vim.cmd('botright vsplit')
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, vim.api.nvim_create_buf(true, false))
  end
  vim.api.nvim_set_current_win(win)
  state.editor = win
  if state.view.focus_editor then state.view:focus_editor() end
end
-- The commit box holds one line of at most this many bytes: the limit of a
-- row's text in the native Panel.
local MESSAGE_BYTES = 4000
local function report(err)
  if err then vim.notify('SCM: ' .. err, vim.log.levels.ERROR) end
end
-- Run `ask(done)`, which shows a Neovim prompt and calls done() when it is
-- answered. The native Panel holds the keyboard in its dock, where a Neovim
-- prompt cannot be answered, so the editor takes the keyboard for the prompt.
local function with_prompt(state, ask)
  local view = state.view
  if not (view and view.inline_edit and view.focus_editor) then ask(function() end); return end
  view:focus_editor(function()
    if active ~= state then return end
    ask(function()
      if active == state and state.view == view then view:focus() end
    end)
  end)
end
-- Ask a yes/no question; answer(true) only on the first choice. `default` is
-- the choice a bare Enter picks.
local function confirm(state, message, choices, default, answer)
  with_prompt(state, function(done)
    local yes
    if options.confirm then yes = options.confirm(message, choices)
    else yes = vim.fn.confirm(message, choices, default) == 1 end
    done()
    answer(yes)
  end)
end
-- Re-scan one repository after SCM changed it.
local function changed(state, entry)
  if active == state then refresh(state, {cached=true, paths={[entry.path]=true}}) end
end
-- The callback of a git action: report a failure, and re-scan either way,
-- because a command that failed may still have changed the repository.
local function after_git(state, entry)
  return function(err)
    report(err)
    changed(state, entry)
  end
end
local function has(entry, group)
  return #model.group_paths(entry, group) > 0
end
local function entry_at(state, path)
  for _, entry in ipairs(state.entries) do
    if entry.path == path then return entry end
  end
end
-- The repository an action without a file applies to: the one being typed
-- into, else the selected row's, else the only one.
local function repository(state, row)
  local editing = state.ui.editing_repo and entry_at(state, state.ui.editing_repo)
  if editing then return editing end
  if row and row.entry then return row.entry end
  if #state.entries == 1 then return state.entries[1] end
  vim.notify('SCM: select a repository first', vim.log.levels.INFO)
end
local function end_edit(state)
  state.ui.editing_repo, state.ui.cursor = nil, nil
end
local function begin_edit(state, entry)
  local message = state.ui.messages[entry.path] or ''
  state.select_id = model.input_id(entry.path)
  if state.view.inline_edit then
    state.ui.editing_repo, state.ui.cursor = entry.path, vim.fn.strchars(message)
    render(state)
    -- A click on a button in the dock does not give the dock the keyboard.
    state.view:focus()
    return
  end
  render(state)
  vim.ui.input({prompt='Commit message: ', default=message}, function(text)
    if text == nil or active ~= state then return end
    text = text:gsub('%c', ' '):sub(1, MESSAGE_BYTES)
    state.ui.messages[entry.path] = text ~= '' and text or nil
    render(state)
  end)
end
local function commit(state, entry)
  local message = vim.trim(state.ui.messages[entry.path] or '')
  if message == '' then
    vim.notify('SCM: enter a commit message first', vim.log.levels.INFO)
    begin_edit(state, entry)
    return
  end
  local function run(all)
    end_edit(state)
    render(state, true)
    require('scm.actions').commit(entry.path, message, {all=all}, function(err)
      -- The message is kept when the commit fails, so it can be retried.
      if not err and active == state then
        state.ui.messages[entry.path] = nil
        render(state)
      end
      after_git(state, entry)(err)
    end)
  end
  if has(entry, 'staged') then run(false); return end
  if has(entry, 'merge') then
    vim.notify('SCM: resolve and stage the merge changes before committing', vim.log.levels.WARN)
    return
  end
  if not has(entry, 'changes') then
    vim.notify('SCM: there are no changes to commit', vim.log.levels.INFO)
    return
  end
  confirm(state, 'There are no staged changes to commit.\nStage all changes and commit them?', '&Yes\n&Cancel', 1,
    function(yes) if yes and active == state then run(true) end end)
end
-- Stage or unstage what `row` stands for: a file, a directory, a whole Change
-- Group, or (a repository row) everything. A row that cannot do `name` is
-- ignored, so a key never acts on more than the row shows.
local function stage(state, row, name)
  if not row then return end
  local paths
  if row.kind == 'repo' then paths = nil
  elseif not vim.tbl_contains(row.actions or {}, name) then return
  elseif row.kind == 'group' then paths = model.group_paths(row.entry, row.group)
  else paths = row.paths end
  require('scm.actions')[name](row.entry.path, paths, after_git(state, row.entry))
end
local function stage_all(state, row, name)
  local entry = repository(state, row)
  if entry then require('scm.actions')[name](entry.path, nil, after_git(state, entry)) end
end
local function discard(state, row)
  if not row or not vim.tbl_contains(row.actions or {}, 'discard') then
    vim.notify('SCM: select a file under Changes to discard it', vim.log.levels.INFO)
    return
  end
  local question = (row.untracked and 'Delete %s?' or 'Discard changes in %s?'):format(row.path)
    .. ' This cannot be undone.'
  confirm(state, question, '&Discard\n&Cancel', 2, function(yes)
    if not yes then return end
    require('scm.actions').discard(row.entry.path, row.path, {untracked=row.untracked}, after_git(state, row.entry))
  end)
end
-- Apply one editing key to the commit message being typed. The cursor counts
-- characters, not bytes.
local function edit(state, change)
  local repo = state.ui.editing_repo
  if not repo or type(change) ~= 'table' then return end
  local text = state.ui.messages[repo] or ''
  local length = vim.fn.strchars(text)
  local cursor = math.max(0, math.min(state.ui.cursor or length, length))
  local before, after = vim.fn.strcharpart(text, 0, cursor), vim.fn.strcharpart(text, cursor)
  local op = change.op
  if op == 'insert' and type(change.text) == 'string' then
    local typed = change.text:gsub('%c', '')
    if #text + #typed > MESSAGE_BYTES then
      vim.notify(('SCM: a commit message here holds at most %d bytes'):format(MESSAGE_BYTES), vim.log.levels.WARN)
      return
    end
    before = before .. typed
  elseif op == 'backspace' then before = vim.fn.strcharpart(before, 0, math.max(0, cursor - 1))
  elseif op == 'delete' then after = vim.fn.strcharpart(after, 1)
  elseif op == 'word' then before = before:gsub('%S*%s*$', '')
  elseif op == 'clear' then before = ''
  elseif op == 'left' then
    after = vim.fn.strcharpart(before, math.max(0, cursor - 1)) .. after
    before = vim.fn.strcharpart(before, 0, math.max(0, cursor - 1))
  elseif op == 'right' then
    before, after = before .. vim.fn.strcharpart(after, 0, 1), vim.fn.strcharpart(after, 1)
  elseif op == 'home' then before, after = '', before .. after
  elseif op == 'end' then before, after = before .. after, ''
  end
  text = before .. after
  state.ui.messages[repo] = text ~= '' and text or nil
  state.ui.cursor = vim.fn.strchars(before)
  render(state, true)
end
-- Move the selection to the row that contains row `index`.
local function select_parent(state, index)
  local depth = state.rows[index].depth or 0
  for i = index - 1, 1, -1 do
    if (state.rows[i].depth or 0) < depth and state.rows[i].expanded ~= nil then
      state.selected = i
      render(state, true)
      return
    end
  end
end
local function menu(state)
  local items = {
    {({list='View as Flow', flow='View as Tree', tree=options.story and 'View as Story' or 'View as List', story='View as List'})[state.ui.mode]
      or 'View as Tree', 'view'},
    {'Refresh', 'refresh'}, {'Commit', 'commit'},
    {'Stage All Changes', 'stage_all'}, {'Unstage All Changes', 'unstage_all'},
    {'Explainers…', 'explainers'},
  }
  if options.story_controller then
    table.insert(items, 3, {'Update Story & Explanations', 'update_story'})
  end
  with_prompt(state, function(done)
    vim.ui.select(items, {prompt='Source Control', format_item=function(item) return item[1] end}, function(choice)
      done()
      if choice and active == state then M.act(choice[2]) end
    end)
  end)
end
-- Open the file a row names, rather than its diff.
local function open_file(state, row)
  if vim.fn.filereadable(row.file) ~= 1 then
    vim.notify('SCM: this file is deleted, so there is no file to open; select it to see what was removed',
      vim.log.levels.INFO)
    return
  end
  editor(state)
  vim.cmd.edit(vim.fn.fnameescape(row.file))
end
-- Where the reader is in a repository's Story.
local function reading_of(state, path)
  state.ui.reading[path] = state.ui.reading[path] or {chapters={}}
  return state.ui.reading[path]
end
-- Ask the Story source for each repository's Story, once per repository and
-- commit. Each one is listed as it arrives.
function ask_stories(state)
  if not options.story or state.ui.automatic_story then return end
  for _, entry in ipairs(state.entries) do
    local key = entry.path .. '@' .. tostring(entry.head or '')
    if not state.asked[key] then
      state.asked[key] = true
      options.story(entry, vim.schedule_wrap(function(raw)
        if active ~= state or state.ui.automatic_story then return end
        state.ui.stories[entry.path] = require('scm.story').normalise(raw)
        render(state, true)
      end))
    end
  end
end
local function arm_story_timer(state)
  if state.story_timer then state.story_timer:stop() end
  local deadline
  for _, time in pairs(state.story_deadlines) do deadline = math.min(deadline or time, time) end
  if not deadline then return end
  state.story_timer = state.story_timer or vim.uv.new_timer()
  state.story_timer:start(math.max(1, deadline - vim.uv.now()), 0, vim.schedule_wrap(function()
    if active ~= state then return end
    local paths, now = {}, vim.uv.now()
    for path, time in pairs(state.story_deadlines) do
      if time <= now then
        state.story_deadlines[path], state.story_entries[path] = nil, nil
        paths[path] = true
      end
    end
    arm_story_timer(state)
    if next(paths) then refresh(state, {cached=true, paths=paths}) end
  end))
end

function update_stories(state, manual, selected)
  if not options.story_controller then return end
  local current = {}
  for _, entry in ipairs(state.entries) do current[entry.path] = true end
  for path in pairs(state.story_requests) do
    if not current[path] then
      options.story_controller:cancel(path)
      state.story_requests[path], state.story_deadlines[path], state.story_entries[path] = nil, nil, nil
      state.ui.stories[path], state.ui.story_status[path] = nil, nil
    end
  end
  arm_story_timer(state)
  for _, entry in ipairs(state.entries) do
    local path = entry.path
    if (not selected or selected.path == path) and (manual or state.story_entries[path] ~= entry) then
      local request = {}
      state.story_entries[path], state.story_requests[path] = entry, request
      options.story_controller:update(entry, manual, function(raw, message, remaining, saved)
        if active ~= state or state.story_requests[path] ~= request then return end
        state.ui.stories[path] = require('scm.story').normalise(raw)
        state.ui.story_status[path] = message
        state.story_deadlines[path] = remaining and options.story_auto and (vim.uv.now() + remaining * 1000) or nil
        arm_story_timer(state)
        render(state, true)
        if saved then require('scm.diff').reload() end
      end)
    end
  end
end

-- Make a Step the one being read, and show its line in its diff.
local function read_step(state, row)
  local entry, step = row.entry, row.step
  reading_of(state, entry.path).current = step.id
  render(state, true)
  if not step.path then return end
  editor(state)
  local win = vim.api.nvim_get_current_win()
  require('scm.diff').open({repo=entry.path, path=step.path, file=entry.path .. '/' .. step.path, group=step.staged and 'story_index' or (step.working and 'story' or 'committed'),
    base=entry.comparison_base}, function() require('scm.diff').show_line(win, step.line) end)
end
-- From a diff opened from a Story: move to the next (1) or previous (-1)
-- Step in run order, marking the one left behind read when moving on; or
-- (0) mark the Step being read read, or unread again. False when no Story
-- is being read, so the key does its usual work.
local function navigate(state, direction)
  if not state then return false end
  for _, entry in ipairs(state.entries) do
    local story, reading = state.ui.stories[entry.path], state.ui.reading[entry.path]
    if story and reading and reading.current then
      local Story = require('scm.story')
      reading.read = reading.read or {}
      local current = reading.current
      if direction == 0 then
        reading.read[current] = not reading.read[current] or nil
        render(state, true)
        return true
      end
      local steps, at = Story.path(story), nil
      for i, s in ipairs(steps) do if s.id == current then at = i end end
      local target = steps[(at or 0) + direction]
      if not target then
        vim.notify(direction > 0 and 'SCM: this is the last step of the Story' or 'SCM: this is the first step of the Story',
          vim.log.levels.INFO)
        return true
      end
      if direction > 0 then reading.read[current] = true end
      read_step(state, {entry=entry, step=target})
      return true
    end
  end
  return false
end
-- Actions that belong to typing in the commit box. Anything else ends it.
local EDITING = {edit=true, edit_end=true, edit_next=true, commit=true}
-- `index` is the row the action is for; nil keeps the current selection, and
-- an index with no row (the terminal Panel's header lines) means no row.
-- Whether Neovim is already asking the user something, such as a save prompt.
-- A click in the native Panel reaches Neovim even then, and acting on it would
-- open files or prompts underneath a screen that is not drawn again until the
-- question is answered.
local function asking()
  local mode = vim.api.nvim_get_mode().mode:sub(1, 1)
  return mode == 'c' or mode == 'r'
end
local function action(state, name, index, arg)
  if active ~= state or vim.api.nvim_get_current_tabpage() ~= state.tab then return end
  if asking() then return end
  state.selected = index or state.selected
  local row = state.rows and state.rows[state.selected]
  if state.ui.editing_repo and not EDITING[name] then
    end_edit(state)
    render(state, true)
  end
  if name == 'close' then M.close()
  elseif name == 'editor' then editor(state)
  elseif name == 'refresh' then refresh(state)
  elseif name == 'update_story' then
    local entry = repository(state, row)
    if entry then
      state.ui.mode, state.ui.automatic_story = 'story', true
      update_stories(state, true, entry)
    end
  elseif name == 'explorer' then
    if options.on_explorer then options.on_explorer(state.root); return end
    vim.notify('SCM: No file explorer is connected, so there\'s nothing to open. See "Connecting a file explorer" in the README.',
      vim.log.levels.INFO)
  elseif name == 'view' then
    -- Keep Tree and Story one and two presses from Flow.
    local next_mode = {list='flow', flow='tree', tree=options.story and 'story' or 'list', story='list'}
    state.ui.mode = next_mode[state.ui.mode] or 'list'
    if state.ui.mode == 'story' and not options.story_auto then ask_stories(state) end
    render(state)
  elseif name == 'stack' then
    local entry = repository(state, row)
    if entry and state.ui.mode == 'story' then
      local reading = reading_of(state, entry.path)
      reading.full = not reading.full or nil
      render(state, true)
    end
  elseif name == 'fold' then
    state.ui.folded = not state.ui.folded
    render(state)
  elseif name == 'menu' then menu(state)
  elseif name == 'explainers' then
    -- The page is a Neovim window: the keyboard goes to the editor while it
    -- is open and comes back to the Panel when it closes.
    with_prompt(state, function(done) require('scm.review.admin').open(done) end)
  elseif name == 'edit' then edit(state, arg)
  elseif name == 'edit_end' or name == 'edit_next' then
    local repo = state.ui.editing_repo
    end_edit(state)
    if name == 'edit_next' and repo then state.select_id = model.button_id(repo) end
    render(state, true)
  elseif name == 'compose' then
    local entry = repository(state, row)
    if entry then begin_edit(state, entry) end
  elseif name == 'commit' then
    local entry = repository(state, row)
    if entry then commit(state, entry) end
  elseif name == 'stage' or name == 'unstage' then stage(state, row, name)
  elseif name == 'stage_all' then stage_all(state, row, 'stage')
  elseif name == 'unstage_all' then stage_all(state, row, 'unstage')
  elseif name == 'discard' then discard(state, row)
  elseif row and (name == 'open' or name == 'expand' or name == 'collapse') then
    if row.kind == 'input' then
      if name == 'open' then begin_edit(state, row.entry) end
    elseif row.kind == 'button' then
      if name == 'open' then commit(state, row.entry) end
    elseif row.kind == 'chapter' then
      if name == 'collapse' and not row.expanded then select_parent(state, state.selected); return end
      reading_of(state, row.entry.path).chapters[row.id] = name == 'expand' or (name == 'open' and not row.expanded)
      render(state, true)
    elseif row.kind == 'step' and name == 'open' then read_step(state, row)
    elseif row.expanded ~= nil then
      if name == 'collapse' and not row.expanded then select_parent(state, state.selected); return end
      -- "open" toggles; "expand" and "collapse" say which way.
      state.ui.collapsed[row.id] = (name == 'collapse' or (name == 'open' and row.expanded)) or nil
      render(state)
    elseif name == 'collapse' then select_parent(state, state.selected)
    -- A conflicted file is opened itself: its markers are what to work on.
    elseif row.kind == 'file' and name == 'open' and row.group ~= 'merge' then
      editor(state)
      require('scm.diff').open({repo=row.entry.path, path=row.path, file=row.file, group=row.group,
        orig=row.fentry.orig, base=row.entry.comparison_base, untracked=row.untracked})
    elseif row.kind == 'file' and name == 'open' then open_file(state, row)
    end
  elseif row and row.kind == 'file' and name == 'file' then open_file(state, row)
  end
end
-- Run a Panel action by name on the selected row, for user keymaps: "open",
-- "file", "expand", "collapse", "stage", "unstage", "stage_all", "unstage_all",
-- "discard", "compose", "commit", "view", "fold", "menu", "refresh", "close".
-- False when the Panel is closed.
function M.act(name)
  if not active or not active.view then return false end
  action(active, name, active.view.selection and active.view:selection() or active.selected)
  return true
end
function M.toggle()
  if active then M.close(); return end
  local root = scope.current()
  -- Start from what Core last saw for this root so the rows show before git answers.
  local state = {root=root, tab=vim.api.nvim_get_current_tabpage(), editor=vim.api.nvim_get_current_win(),
    entries=core.cached(root) or {}, selected=1,
    asked={}, story_deadlines={}, story_requests={}, story_entries={},
    ui={mode=options.view or 'flow',
      automatic_story=options.story_auto, story_status={}, collapsed={}, messages={}, folded=false,
      limit=options.group_limit, layers=options.layers, stories={}, reading={}}}
  active = state
  local function on_action(name, index, arg) action(state, name, index, arg) end
  local docked = false
  local function ready(view)
    if active ~= state then view:close(); return end
    state.view=view
    docked = true
    render(state)
    -- What Core already holds is drawn first. Asking git again starts a
    -- dozen processes, and the first frame must not wait behind them.
    local function rescan()
      if active == state and state.view == view then refresh(state, {cached=true, reuse_history=true}) end
    end
    if view.after_frame then view:after_frame(rescan) else rescan() end
  end
  local function terminal(err)
    if active ~= state then return end
    -- A dock that opened and then failed is worth a word; a terminal that has
    -- no docks at all is not.
    if err and (options.renderer == 'sprite' or docked) then
      vim.notify('SCM Sprite unavailable: ' .. tostring(err.message or err.kind or err), vim.log.levels.WARN)
    end
    ready(require('scm.views.terminal').open(options, on_action,
      function()
        if active == state then
          active = nil
          clear_story_requests(state)
        end
      end))
  end
  if options.renderer == 'terminal' then terminal()
  else
    local pending = require('scm.views.sprite').open(options, on_action, ready, terminal)
    if not state.view then state.view=pending end
  end
end
function M.handoff(fn)
  M.close()
  require('scm.transition').request(fn)
end
function M.setup(opts)
  M.close()
  options = vim.tbl_deep_extend('force', core.defaults, {renderer='auto', width=36}, opts or {})
  -- A branch's Story comes from its DCP data unless setup gives another
  -- source, or false for none.
  if options.story == nil then
    options.story = require('scm.dcp').story
    options.story_controller = require('scm.automatic_story').new()
  elseif options.story == false then options.story = nil end
  options.story_auto = options.story_controller ~= nil and options.story_auto == true
  assert(options.layers == nil or type(options.layers) == 'table' or type(options.layers) == 'function',
    'SCM option layers must be a list of Layers or a function')
  local function highlights()
  for i, color in ipairs(require('scm.sidebar_flow').colors) do
    vim.api.nvim_set_hl(0, 'ScmFlow' .. i, {default=true, fg=color, bold=true})
  end
  for name, value in pairs({ScmBackground={bg='#181818',fg='#cccccc'}, ScmSelection={bg='#04395e'},
    ScmModified={fg='#e2c08d'}, ScmAdded={fg='#81b88b'}, ScmDeleted={fg='#c74e39'},
    ScmRenamed={fg='#73c991'}, ScmUntracked={fg='#73c991'},
    ScmCommitted={fg='#75beff'}, ScmConflict={fg='#e4676b'},
    ScmDescription={fg='#8c8c8c'}, ScmPlaceholder={fg='#8c8c8c', italic=true}, ScmInput={fg='#cccccc'},
    ScmButton={bg='#007ca4', fg='#ffffff'}, ScmCount={fg='#ffffff', bg='#0080a2'},
    ScmStrike={strikethrough=true},
    -- The Story: quiet guide lines, the path to the step being read in blue,
    -- and that step in a light blue box.
    ScmStoryGuide={fg='#4b4f57'}, ScmStoryPath={fg='#73ade9'}, ScmStoryName={fg='#c0c4cc'},
    ScmStoryRead={fg='#8fbf7a'}, ScmStoryUnread={fg='#8c8c8c'}, ScmStoryProcess={fg='#7fc9c0'},
    ScmStoryContext={fg='#6b6f77'}, ScmStoryOutput={fg='#7fc9c0', italic=true},
    ScmStoryNow={fg='#8cbcf0', bg='#22344d', bold=true}, ScmStoryNowDot={fg='#73ade9', bg='#22344d'},
    ScmStoryGist={fg='#a0a6b0', italic=true}, ScmStoryDone={fg='#8fbf7a'}, ScmStoryWarn={fg='#d9a35c'},
    ScmStoryLoop={fg='#8c8c8c'}}) do
    value.default=true
    vim.api.nvim_set_hl(0, name, value)
  end
  end
  highlights()
  require('scm.diff').setup(options)
  require('scm.lens').navigate = function(direction) return navigate(active, direction) end
  local group = vim.api.nvim_create_augroup('ScmWorkspace', {clear=true})
  vim.api.nvim_create_autocmd('ColorScheme', {group=group, callback=highlights})
  vim.api.nvim_create_autocmd({'BufWritePost','FocusGained'}, {group=group, callback=function(ev)
    local state = active
    if not state then return end
    local request = {cached=true}
    if ev.event == 'BufWritePost' then request.paths = {[vim.api.nvim_buf_get_name(ev.buf)]=true} end
    policy.event(state, options, request, function(pending) refresh(state, pending) end)
  end})
  vim.api.nvim_create_autocmd('DirChanged', {group=group, callback=function()
    local state = active
    if not state then return end
    local root = scope.current(state.editor)
    if not root or root == state.root then return end
    policy.reset(state)
    clear_story_requests(state)
    state.ui.stories, state.ui.story_status = {}, {}
    state.asked = {}
    state.root, state.entries, state.error, state.selected = root, core.cached(root) or {}, nil, 1
    render(state)
    refresh(state, {cached=true, reuse_history=true})
  end})
  vim.api.nvim_create_autocmd('TabLeave', {group=group, callback=M.close})
  vim.api.nvim_create_user_command('ScmToggle', M.toggle, {force=true})
  local warmed_for = options
  policy.warm(options, function(root)
    -- The native Panel also finds its icons ahead of the first open.
    if options ~= warmed_for or options.renderer == 'terminal' or not pcall(require, 'sprite') then return end
    local mode = options.view or 'flow'
    local rows = model.rows(core.cached(root) or {}, {mode=mode, limit=options.group_limit, layers=options.layers})
    pcall(require('scm.views.sprite').prewarm, options, rows, {mode=mode})
  end)
end
return M
