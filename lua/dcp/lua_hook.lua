-- dcp.lua_hook — runs one Lua test (`nvim -l <this> <config> <test>`) and
-- records what its watched lines did: each time one ran, the values of the
-- names it mentions just before and just after it, and what the test
-- printed while it ran. dcp.lua_tracer starts it and stores what it wrote.
-- The config, as JSON: {watch = {[path] = {[line] = anchor}}, out = file}.
-- Paths are relative to the current folder, the checkout being tested.
local config_path, test = arg[1], arg[2]
local config = vim.json.decode(table.concat(vim.fn.readfile(config_path), '\n'))
local root = vim.uv.fs_realpath(vim.uv.cwd()) .. '/'
local watch = {}
for path, lines in pairs(config.watch) do
  watch[path] = {}
  for line, anchor in pairs(lines) do watch[path][tonumber(line)] = anchor end
end

local events, seq, counts = {}, 0, {}
for _, lines in pairs(watch) do
  for _, anchor in pairs(lines) do counts[anchor] = 0 end
end
local pending, last = {}, nil -- stack depth -> the watched line running there
local busy = false

-- The watched file a chunk's source names, or false.
local sources = {}
local function rel_of(source)
  local known = sources[source]
  if known ~= nil then return known end
  local rel = false
  if source:sub(1, 1) == '@' then
    local real = vim.uv.fs_realpath(source:sub(2))
    if real and real:sub(1, #root) == root and watch[real:sub(#root + 1)] then rel = real:sub(#root + 1) end
  end
  sources[source] = rel
  return rel
end

-- The names a line mentions, in the order it mentions them.
local KEYWORDS = {}
for word in ('and break do else elseif end false for function goto if in local nil not or repeat return then true '
  .. 'until while'):gmatch('%a+') do KEYWORDS[word] = true end
local texts, mentions = {}, {}
local function names_of(rel, line)
  local key = rel .. ':' .. line
  if mentions[key] then return mentions[key] end
  texts[rel] = texts[rel] or vim.fn.readfile(root .. rel)
  local text = (texts[rel][line] or ''):gsub('%-%-.*$', ''):gsub('"[^"]*"', ''):gsub("'[^']*'", '')
  local names, seen = {}, {}
  for name in text:gmatch('[%a_][%w_]*') do
    -- A field after a dot is not a name of its own.
    if not KEYWORDS[name] and not seen[name] then seen[name] = true; names[#names + 1] = name end
  end
  mentions[key] = names
  return names
end

local function repr(value)
  local kind = type(value)
  if kind == 'function' then return nil end
  local text
  if kind == 'string' then text = ('%q'):format(value):gsub('\\\n', '\\n')
  elseif kind == 'table' then
    local ok, shown = pcall(vim.inspect, value, {depth = 1, newline = ' ', indent = ''})
    text = ok and shown or tostring(value)
  else text = tostring(value) end
  if #text > 80 then text = text:sub(1, 77) .. '...' end
  return text, kind
end

-- The values of `names` in the function `level` frames above the caller.
local function snapshot(level, names)
  local wanted = {}
  for _, name in ipairs(names) do wanted[name] = true end
  local values, i = {}, 1
  while true do
    local name, value = debug.getlocal(level + 1, i)
    if not name then break end
    if wanted[name] then values[name] = {repr(value)} end
    i = i + 1
  end
  local info = debug.getinfo(level + 1, 'f')
  local u = 1
  while info and info.func do
    local name, value = debug.getupvalue(info.func, u)
    if not name then break end
    if wanted[name] and not values[name] then values[name] = {repr(value)} end
    u = u + 1
  end
  return values
end

-- A watched line has finished running: record it, with what it wrote.
local function finish(item, after)
  local values = {}
  for _, name in ipairs(item.names) do
    local was, now = item.before[name], after and after[name]
    if now and now[1] and (not was or was[1] ~= now[1]) then
      values[#values + 1] = {name, now[1], now[2], 1}
    elseif was and was[1] then
      values[#values + 1] = {name, was[1], was[2], 0}
    end
  end
  events[#events + 1] = {t = 'x', s = item.seq, a = item.anchor, i = item.iteration, v = values}
end

local function depth()
  local d = 3
  while debug.getinfo(d + 1, 'l') do d = d + 1 end
  return d
end

local function hook(event, line)
  if busy then return end
  local info = debug.getinfo(2, 'Sf')
  local rel = info and rel_of(info.source)
  if not rel then return end
  busy = true
  local d = depth()
  -- LuaJIT reports a line again when a call made on it returns: the line is
  -- still running.
  local same = pending[d]
  local continues = event == 'line' and same and same.line == line and same.func == info.func
  -- What ran at this depth has finished; what ran deeper has returned.
  for at, item in pairs(pending) do
    if at > d then finish(item); pending[at] = nil
    elseif at == d and not continues then finish(item, snapshot(2, item.names)); pending[at] = nil end
  end
  if continues then busy = false; return end
  local anchor = event == 'line' and watch[rel][line]
  if anchor then
    seq = seq + 1
    counts[anchor] = counts[anchor] + 1
    local names = names_of(rel, line)
    pending[d] = {anchor = anchor, seq = seq, iteration = counts[anchor], names = names, before = snapshot(2, names),
      line = line, func = info.func}
    last = pending[d]
  end
  busy = false
end

-- What the test prints, and the watched line that printed it: the one
-- running on the stack when it did (exact), or else the last one that ran.
local function said(text, stream)
  if busy then return end
  busy = true
  seq = seq + 1
  local by, exact
  for level = 3, 60 do
    local info = debug.getinfo(level, 'Sl')
    if not info then break end
    local rel = rel_of(info.source)
    local anchor = rel and watch[rel][info.currentline]
    if anchor then
      for _, item in pairs(pending) do
        if item.anchor == anchor and (not by or item.seq > by[2]) then by = {anchor, item.seq} end
      end
      if by then exact = true; break end
    end
  end
  if not by and last then by = {last.anchor, last.seq} end
  events[#events + 1] = {t = 'o', s = seq, st = stream, x = text, by = by, at = by and (exact and 'e' or 'n') or nil}
  busy = false
end

local print_ = print
_G.print = function(...)
  local parts = {}
  for i = 1, select('#', ...) do parts[i] = tostring((select(i, ...))) end
  said(table.concat(parts, '\t') .. '\n', 1)
  return print_(...)
end
local write = io.write
io.write = function(...)
  said(table.concat(vim.tbl_map(tostring, {...})), 1)
  return write(...)
end

-- Coroutines have hooks of their own.
local create = coroutine.create
coroutine.create = function(f)
  local co = create(f)
  debug.sethook(co, hook, 'lr')
  return co
end
coroutine.wrap = function(f)
  local co = coroutine.create(f)
  return function(...)
    local result = {coroutine.resume(co, ...)}
    if not result[1] then error(result[2], 0) end
    return unpack(result, 2)
  end
end

local flushed = false
local function flush(status)
  if flushed then return end
  flushed = true
  debug.sethook()
  for _, item in pairs(pending) do finish(item) end
  pending = {}
  table.sort(events, function(a, b) return a.s < b.s end)
  vim.fn.writefile({vim.json.encode({status = status, counts = counts, events = events})}, config.out)
end
vim.api.nvim_create_autocmd('VimLeavePre', {callback = function() flush(vim.v.dying > 0 and 'error' or 'passed') end})
local exit = os.exit
os.exit = function(code, ...)
  flush((code == nil or code == 0 or code == true) and 'passed' or 'failed')
  return exit(code, ...)
end

_G.arg = {[0] = test}
debug.sethook(hook, 'lr')
local ok, err = pcall(dofile, test)
flush(ok and 'passed' or 'failed')
if not ok then error(err, 0) end
