//! The parts of Lua 5.4's C API that Lumen uses, and the rules that keep
//! Lua's errors from breaking Zig code.
//!
//! Lua raises errors with longjmp, which skips Zig's `defer` and `errdefer`.
//! So:
//!   - Lumen enters a state only through `protect`: a protected call around
//!     a handler. Inside it any Lua call may raise; the handler's frames must
//!     own nothing that needs cleaning up (their memory comes from an arena
//!     owned by the caller of `protect`).
//!   - Functions Lua calls (`wrap`) check their arguments first, do their
//!     work, and report failure by returning `error.Raise` with the message
//!     pushed; `wrap` raises it once their frames are gone. Work that must
//!     clean up (a child process, a buffer) is finished, or moved under
//!     `tryCall`, before anything else touches the stack. A frame that owns
//!     nothing to clean up (no `defer`, no `errdefer`, its memory in an
//!     arena) may also raise directly, through the readers below that do
//!     (`fail`, `fieldStringMax`, `fieldBool`...): `lumen.theme`,
//!     `lumen.icons` do. Adding a `defer` to such a frame means moving its
//!     raising calls out first.
//!   - Every state has a memory cap and an instruction-count hook that stops
//!     code still running past its deadline. A timer signal arms that hook
//!     for the next instruction when the deadline passes (`watchdog`), so an
//!     instruction that alone takes milliseconds (`a == b`, `a < b`, `a .. b`
//!     on long strings) cannot run thousands of times past it.

const std = @import("std");
const linux = std.os.linux;
const c = @import("lua");
const os = @import("os");
const assert = std.debug.assert;

comptime {
    if (c.LUA_VERSION_NUM != 504) @compileError("Lumen needs Lua 5.4");
}

pub const State = c.lua_State;

pub const Type = enum(c_int) {
    none = c.LUA_TNONE,
    nil = c.LUA_TNIL,
    boolean = c.LUA_TBOOLEAN,
    lightuserdata = c.LUA_TLIGHTUSERDATA,
    number = c.LUA_TNUMBER,
    string = c.LUA_TSTRING,
    table = c.LUA_TTABLE,
    function = c.LUA_TFUNCTION,
    userdata = c.LUA_TUSERDATA,
    thread = c.LUA_TTHREAD,
};

pub const registry_index: c_int = c.LUA_REGISTRYINDEX;

/// A state's limits; it is the state's allocator data, so it outlives it.
pub const Budget = struct {
    used_bytes: usize = 0,
    bytes_max: usize,
    /// Monotonic ns; code still running then is stopped with an error.
    deadline_ns: u64 = std.math.maxInt(u64),
    /// Set once the deadline expires so `pcall`/`xpcall`/coroutines cannot
    /// swallow the timeout and keep spinning.
    timed_out: bool = false,
    /// Set by another thread (a shutdown): code running stops as if past
    /// its deadline, at the next check.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Files the state holds open (`io.open`, lfiles.c), up to
    /// `open_files_max`.
    open_files: u32 = 0,

    /// Past its deadline, timed out already, or cancelled.
    fn expired(budget: *const Budget) bool {
        if (budget.timed_out) return true;
        if (budget.cancel) |cancel| {
            if (cancel.load(.acquire)) return true;
        }
        return os.monotonicNs() > budget.deadline_ns;
    }
};

/// The most of an error message kept (`protect`): an extension raising a
/// 30 MB string sent it whole to the window and the log.
const error_message_bytes_max = 4096;

/// Files one state may hold open at once: each takes one of the daemon's
/// descriptors, which its socket, SQLite and GTK need too (the soft limit
/// is usually 1024).
pub const open_files_max = 64;

/// The budget a state was made with (its allocator's user data).
pub fn budgetOf(L: *State) *Budget {
    var user_data: ?*anyopaque = null;
    _ = c.lua_getallocf(L, &user_data);
    return @ptrCast(@alignCast(user_data.?));
}

/// Instructions between deadline checks under normal execution.
const hook_instruction_count = 10_000;

/// A new state with the standard libraries minus what could take the
/// daemon down, or null when out of memory. `budget` must outlive it.
/// Main use is through `protect`; close it with `close`.
pub fn newState(budget: *Budget) ?*State {
    const L = c.lua_newstate(&alloc, budget) orelse return null;
    _ = c.lua_atpanic(L, &panic);
    // Every 10k instructions: a few µs apart, cheap next to the work.
    c.lua_sethook(L, &hook, c.LUA_MASKCOUNT, hook_instruction_count);
    return L;
}

pub fn close(L: *State) void {
    c.lua_close(L);
}

/// Compiles `source` as a text Lua chunk ("t") on top of the stack, raising on
/// syntax error. Call inside `protect`.
pub fn loadText(L: *State, source: []const u8, chunk_name: [:0]const u8) void {
    if (c.luaL_loadbufferx(L, source.ptr, source.len, chunk_name.ptr, "t") != c.LUA_OK) {
        _ = c.lua_error(L);
    }
}

/// Compiles NUL-terminated Lua source `code` on top of the stack, raising on
/// syntax error. Call inside `protect`.
pub fn loadString(L: *State, code: [:0]const u8) void {
    if (c.luaL_loadstring(L, code.ptr) != c.LUA_OK) {
        _ = c.lua_error(L);
    }
}

pub fn call(L: *State, arguments_count: c_int, results_count: c_int) void {
    c.lua_callk(L, arguments_count, results_count, 0, null);
}

pub fn runString(L: *State, code: [:0]const u8) void {
    loadString(L, code);
    call(L, 0, 0);
}

/// Opens the libraries, then removes what an extension must not reach:
/// exiting the process, blocking shell calls without a timeout (`lumen.exec`
/// has one), native modules, binary bytecode chunks (Lua 5.4 does not verify
/// them), and `debug` (it could unset the time limit).
/// What the time limit cannot stop goes too: `__gc` metamethods (Lua runs
/// finalizers with hooks off, so a loop in one would never end; it marks an
/// object for finalization only when its metatable has `__gc` as
/// `setmetatable` runs, and the files' metatable is hidden so its `__gc`
/// cannot be replaced), catching timeouts with `pcall`/`xpcall`/coroutines,
/// loops in C the hook never interrupts (`table.move` over a huge range runs
/// in slices of 4096 elements; the pattern functions check the deadline
/// themselves, lstrmatch.c), the daemon's standard input, and opening a
/// FIFO, a socket or a device
/// that a read or write could wait on forever (including through `require`).
/// Extensions are still trusted code: they run as the user.
/// Call inside `protect`.
pub fn openLibs(L: *State) void {
    c.luaL_openlibs(L);
    // Before the sandbox below: it keeps no reference to the originals.
    _ = luart_open_patterns(L);
    _ = luart_open_files(L);
    const prelude = sandbox_prelude;
    if (c.luaL_loadbufferx(L, prelude.ptr, prelude.len, "=sandbox", "t") != c.LUA_OK) {
        _ = c.lua_error(L);
    }
    c.lua_pushcclosure(L, wrap(refuseOpen), 0);
    c.lua_pushcclosure(L, wrap(isTimedOut), 0);
    c.lua_pushcclosure(L, wrap(armThreadHook), 0);
    c.lua_pushcclosure(L, wrap(checkDeadline), 0);
    c.lua_pushcclosure(L, wrap(guardShortStringFn), 0);
    // Kept alive for `lua_resume` to find interned (`resumeCoroutine`).
    pushString(L, "C stack overflow");
    c.lua_pushcclosure(L, wrap(resumeCoroutine), 1);
    c.lua_pushcclosure(L, wrap(closeCoroutine), 0);
    c.lua_callk(L, 7, 0, 0, null);
    luart_cloexec_io_input(L);
}

/// Run by `openLibs` once the libraries are open, with `refuseOpen`,
/// `isTimedOut`, `armThreadHook`, `checkDeadline`, `guardShortStringFn`,
/// `resumeCoroutine` and `closeCoroutine` as its arguments: what it
/// replaces and why is said there.
const sandbox_prelude =
    \\local refuse, timed_out, arm_hook, check_deadline, guard_short_str, resume_co, close_co = ...
    \\debug = nil; package.loaded.debug = nil
    \\os.exit, os.execute, os.setlocale = nil, nil, nil
    \\io.popen = nil
    \\package.loadlib = nil; package.cpath = ""
    \\package.searchers[4] = nil; package.searchers[3] = nil
    \\local setmt, rawget, type, error, tostring, select =
    \\  setmetatable, rawget, type, error, tostring, select
    \\function setmetatable(t, mt)
    \\  if type(mt) == "table" and rawget(mt, "__gc") ~= nil then
    \\    error("setmetatable: __gc is not available (finalizers run past the time limit)", 2)
    \\  end
    \\  return setmt(t, mt)
    \\end
    \\getmetatable(io.stdout).__metatable = false
    \\pcall(io.input, "/dev/null")
    \\io.stdin = nil
    \\local function check_path(path)
    \\  if type(path) == "number" then path = tostring(path) end
    \\  return path, refuse(path)
    \\end
    \\local open = io.open
    \\local raw_input, raw_output, raw_lines = io.input, io.output, io.lines
    \\local function opened(path, mode)
    \\  local f, err = open(path, mode)
    \\  if not f then error(err, 3) end
    \\  return f
    \\end
    \\local function named(path) return type(path) == "string" or type(path) == "number" end
    \\function io.input(path)
    \\  if named(path) then return raw_input(opened(path, "r")) end
    \\  return raw_input(path)
    \\end
    \\function io.output(path)
    \\  if named(path) then return raw_output(opened(path, "w")) end
    \\  return raw_output(path)
    \\end
    \\function io.lines(path, ...)
    \\  if path == nil then return raw_lines(nil, ...) end
    \\  local f = opened(path, "r")
    \\  local next_line = f:lines(...)
    \\  local done = false
    \\  local function finish(...)
    \\    if (...) == nil then done = true; f:close() end
    \\    return ...
    \\  end
    \\  return function()
    \\    if done then return nil end
    \\    return finish(next_line())
    \\  end, nil, nil, f
    \\end
    \\local raw_move, tointeger, maxinteger = table.move, math.tointeger, math.maxinteger
    \\local move_chunk = 4096
    \\function table.move(a1, f, e, t, a2)
    \\  if a2 == nil then a2 = a1 end
    \\  local fi, ei, ti = tointeger(f), tointeger(e), tointeger(t)
    \\  if not (fi and ei and ti) or ei < fi then
    \\    return raw_move(a1, f, e, t, a2)
    \\  end
    \\  if not (fi > 0 or ei < maxinteger + fi) then
    \\    return raw_move(a1, f, e, t, a2)
    \\  end
    \\  local rem = ei - fi + 1
    \\  if rem <= move_chunk then
    \\    return raw_move(a1, f, e, t, a2)
    \\  end
    \\  if ti > maxinteger - rem + 1 then
    \\    return raw_move(a1, f, e, t, a2)
    \\  end
    \\  if ti > ei or ti <= fi or a1 ~= a2 then
    \\    local off = 0
    \\    while rem > 0 do
    \\      check_deadline()
    \\      local n = (rem < move_chunk) and rem or move_chunk
    \\      local from = fi + off
    \\      raw_move(a1, from, from + (n - 1), ti + off, a2)
    \\      off = off + n
    \\      rem = rem - n
    \\    end
    \\  else
    \\    while rem > 0 do
    \\      check_deadline()
    \\      local n = (rem < move_chunk) and rem or move_chunk
    \\      local off = rem - n
    \\      local from = fi + off
    \\      raw_move(a1, from, from + (n - 1), ti + off, a2)
    \\      rem = off
    \\    end
    \\  end
    \\  return a2
    \\end
    \\local raw_load, str_sub = load, string.sub
    \\local load_chunk = 1024
    \\function load(chunk, chunkname, mode, ...)
    \\  check_deadline()
    \\  if mode ~= nil and mode ~= "t" then
    \\    return nil, "load: binary chunks are not allowed"
    \\  end
    \\  local source = chunk
    \\  if type(chunk) == "string" or type(chunk) == "number" then
    \\    local text = tostring(chunk)
    \\    if chunkname == nil then chunkname = text end
    \\    local pos, len = 1, #text
    \\    source = function()
    \\      check_deadline()
    \\      if pos > len then return nil end
    \\      local part = str_sub(text, pos, pos + load_chunk - 1)
    \\      pos = pos + load_chunk
    \\      return part
    \\    end
    \\  elseif type(chunk) == "function" then
    \\    local buf, pos = nil, 1
    \\    source = function()
    \\      check_deadline()
    \\      if buf then
    \\        if pos <= #buf then
    \\          local part = str_sub(buf, pos, pos + load_chunk - 1)
    \\          pos = pos + load_chunk
    \\          return part
    \\        end
    \\        buf = nil
    \\      end
    \\      local next_chunk = chunk()
    \\      if type(next_chunk) == "string" and #next_chunk > load_chunk then
    \\        buf = next_chunk
    \\        pos = load_chunk + 1
    \\        return str_sub(buf, 1, load_chunk)
    \\      end
    \\      return next_chunk
    \\    end
    \\  end
    \\  local fn, err
    \\  if select("#", ...) > 0 then
    \\    fn, err = raw_load(source, chunkname, "t", ...)
    \\  else
    \\    fn, err = raw_load(source, chunkname, "t")
    \\  end
    \\  if timed_out() then error("timed out", 0) end
    \\  return fn, err
    \\end
    \\local raw_loadfile = loadfile
    \\function loadfile(path, mode, ...)
    \\  check_deadline()
    \\  if path == nil then error("loadfile: a file name expected", 2) end
    \\  if mode ~= nil and mode ~= "t" then
    \\    return nil, "loadfile: binary chunks are not allowed"
    \\  end
    \\  if select("#", ...) > 0 then
    \\    return raw_loadfile(path, "t", ...)
    \\  end
    \\  return raw_loadfile(path, "t")
    \\end
    \\function dofile(path)
    \\  if path == nil then error("dofile: a file name expected", 2) end
    \\  local chunk, err = loadfile(path, "t")
    \\  if not chunk then error(err, 2) end
    \\  return chunk()
    \\end
    \\local concat = table.concat
    \\function package.searchpath(name, path, sep, rep)
    \\  if type(name) ~= "string" then error("bad argument #1 to 'searchpath' (string expected)", 2) end
    \\  if type(path) ~= "string" then error("bad argument #2 to 'searchpath' (string expected)", 2) end
    \\  sep = sep or "."
    \\  rep = rep or "/"
    \\  if sep ~= "" then
    \\    local esc = sep:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")
    \\    local rep_esc = rep:gsub("%%", "%%%%")
    \\    name = name:gsub(esc, rep_esc)
    \\  end
    \\  local repl = name:gsub("%%", "%%%%")
    \\  local msg = {}
    \\  for template in (path .. ";"):gmatch("([^;]*);") do
    \\    if template ~= "" then
    \\      local filename = template:gsub("%?", repl)
    \\      local checked, why = check_path(filename)
    \\      if why then
    \\        msg[#msg + 1] = "\n\t" .. why
    \\      else
    \\        local f = open(checked, "r")
    \\        if f then
    \\          f:close()
    \\          return checked
    \\        end
    \\        msg[#msg + 1] = "\n\tno file '" .. checked .. "'"
    \\      end
    \\    end
    \\  end
    \\  return nil, concat(msg)
    \\end
    \\local searchpath = package.searchpath
    \\package.searchers[2] = function(name)
    \\  check_deadline()
    \\  local filename, err = searchpath(name, package.path)
    \\  if not filename then return err end
    \\  local chunk, lerr = raw_loadfile(filename, "t")
    \\  if not chunk then
    \\    error("error loading module '" .. tostring(name) .. "' from file '" .. tostring(filename) .. "':\n\t" .. tostring(lerr), 2)
    \\  end
    \\  return chunk, filename
    \\end
    \\local function rethrow_if_timed_out(ok, ...)
    \\  if not ok and timed_out() then error("timed out", 0) end
    \\  return ok, ...
    \\end
    \\local raw_pcall, raw_xpcall = pcall, xpcall
    \\function pcall(...)
    \\  if timed_out() then error("timed out", 0) end
    \\  return rethrow_if_timed_out(raw_pcall(...))
    \\end
    \\function xpcall(f, msgh, ...)
    \\  if timed_out() then error("timed out", 0) end
    \\  if type(msgh) ~= "function" then
    \\    error("bad argument #2 to 'xpcall' (function expected, got " .. type(msgh) .. ")", 2)
    \\  end
    \\  local function guarded_msgh(err)
    \\    if timed_out() then return err end
    \\    return msgh(err)
    \\  end
    \\  return rethrow_if_timed_out(raw_xpcall(f, guarded_msgh, ...))
    \\end
    \\if type(coroutine) == "table" then
    \\  local raw_create, raw_status = coroutine.create, coroutine.status
    \\  local timed_out_coroutines = setmt({}, { __mode = "k" })
    \\  function coroutine.create(f)
    \\    local co = raw_create(f)
    \\    arm_hook(co)
    \\    return co
    \\  end
    \\  function coroutine.wrap(f)
    \\    local co = raw_create(f)
    \\    arm_hook(co)
    \\    local function unwrap(was_suspended, ok, ...)
    \\      if not ok then
    \\        -- As Lua's own wrap: closed only when it died of an error, not
    \\        -- when it was dead or running already (the message says so).
    \\        if was_suspended and raw_status(co) == "dead" then
    \\          local closed, cerr = close_co(timed_out_coroutines, co)
    \\          if not closed then error(cerr, 2) end
    \\        end
    \\        error((...), 2)
    \\      end
    \\      return ...
    \\    end
    \\    return function(...)
    \\      if timed_out() then error("timed out", 0) end
    \\      local was_suspended = raw_status(co) == "suspended"
    \\      return unwrap(was_suspended, resume_co(timed_out_coroutines, co, ...))
    \\    end
    \\  end
    \\  function coroutine.resume(...)
    \\    if timed_out() then error("timed out", 0) end
    \\    return resume_co(timed_out_coroutines, ...)
    \\  end
    \\  function coroutine.close(co)
    \\    if timed_out() then error("timed out", 0) end
    \\    if co ~= nil and timed_out_coroutines[co] then
    \\      return false, "timed out"
    \\    end
    \\    return close_co(timed_out_coroutines, co)
    \\  end
    \\end
    \\local function guarded(fn)
    \\  if type(fn) ~= "function" then return fn end
    \\  return function(...)
    \\    check_deadline()
    \\    return fn(...)
    \\  end
    \\end
    \\local raw_rep = string.rep
    \\function string.rep(s, n, sep)
    \\  check_deadline()
    \\  local ni = tointeger(n)
    \\  if (type(s) == "string" or type(s) == "number") and ni ~= nil then
    \\    if ni <= 0 then return "" end
    \\    local ss = tostring(s)
    \\    if #ss == 0 and (sep == nil or
    \\        ((type(sep) == "string" or type(sep) == "number") and #tostring(sep) == 0)) then
    \\      return ""
    \\    end
    \\  end
    \\  return raw_rep(s, n, sep)
    \\end
    \\local raw_insert, raw_remove, raw_sort = table.insert, table.remove, table.sort
    \\function table.insert(list, ...)
    \\  check_deadline()
    \\  if select("#", ...) == 2 and (type(list) == "table" or type(list) == "userdata") then
    \\    local pos = tointeger((...))
    \\    local len = #list
    \\    if len < 0 or len >= maxinteger then
    \\      error("bad argument #2 to 'insert' (position out of bounds)", 2)
    \\    end
    \\    if pos and pos >= 1 and pos <= len and len - pos + 1 >= move_chunk then
    \\      table.move(list, pos, len, pos + 1)
    \\      list[pos] = select(2, ...)
    \\      return
    \\    end
    \\  end
    \\  return raw_insert(list, ...)
    \\end
    \\function table.remove(list, pos)
    \\  check_deadline()
    \\  if pos ~= nil and (type(list) == "table" or type(list) == "userdata") then
    \\    local p = tointeger(pos)
    \\    local len = #list
    \\    if p and len > 0 and p >= 1 and p <= len and len - p >= move_chunk then
    \\      local removed = list[p]
    \\      table.move(list, p + 1, len, p)
    \\      list[len] = nil
    \\      return removed
    \\    end
    \\  end
    \\  return raw_remove(list, pos)
    \\end
    \\local getmt = getmetatable
    \\-- Whether sorting `list` in C alone stays short: numbers and short
    \\-- strings only. One comparison of long strings runs over their whole
    \\-- length, where the hook never does (256 copies of a 10 MB string held
    \\-- the worker for 10 s).
    \\local function sorts_in_c(list, len)
    \\  for i = 1, len do
    \\    local v = list[i]
    \\    local t = type(v)
    \\    if t == "string" then
    \\      if #v >= 4096 then return false end
    \\    elseif t ~= "number" then
    \\      return false
    \\    end
    \\  end
    \\  return true
    \\end
    \\function table.sort(list, comp)
    \\  check_deadline()
    \\  if type(list) == "table" and getmt(list) == nil and comp == nil then
    \\    local len = #list
    \\    if len <= 256 and sorts_in_c(list, len) then return raw_sort(list) end
    \\  end
    \\  if comp == nil then
    \\    return raw_sort(list, function(a, b) return a < b end)
    \\  end
    \\  if type(comp) ~= "function" then
    \\    return raw_sort(list, comp)
    \\  end
    \\  return raw_sort(list, function(a, b) return comp(a, b) end)
    \\end
    \\local raw_concat = table.concat
    \\local concat_chunk = 4096
    \\function table.concat(list, sep, i, j)
    \\  check_deadline()
    \\  local list_type = type(list)
    \\  if list_type ~= "table" and list_type ~= "userdata" then
    \\    return raw_concat(list, sep, i, j)
    \\  end
    \\  if sep ~= nil and type(sep) ~= "string" and type(sep) ~= "number" then
    \\    return raw_concat(list, sep, i, j)
    \\  end
    \\  local ii = (i == nil) and 1 or tointeger(i)
    \\  local ji = (j == nil) and #list or tointeger(j)
    \\  if not (ii and ji) or ii > ji then
    \\    return raw_concat(list, sep, i, j)
    \\  end
    \\  local s = sep or ""
    \\  if ii > maxinteger - (concat_chunk - 1) or ii + (concat_chunk - 1) >= ji then
    \\    return raw_concat(list, s, ii, ji)
    \\  end
    \\  local parts, count = {}, 0
    \\  local pos = ii
    \\  while true do
    \\    check_deadline()
    \\    local last = (pos <= maxinteger - (concat_chunk - 1) and pos + (concat_chunk - 1) < ji)
    \\      and (pos + (concat_chunk - 1)) or ji
    \\    count = count + 1
    \\    parts[count] = raw_concat(list, s, pos, last)
    \\    if last == ji then break end
    \\    pos = last + 1
    \\  end
    \\  return raw_concat(parts, s)
    \\end
    \\table.unpack = guarded(table.unpack)
    \\string.dump = guarded(string.dump)
    \\string.format = guarded(string.format)
    \\string.lower = guard_short_str(string.lower)
    \\string.upper = guard_short_str(string.upper)
    \\string.reverse = guard_short_str(string.reverse)
    \\string.byte = guard_short_str(string.byte)
    \\string.char = guarded(string.char)
    \\string.pack = guarded(string.pack)
    \\string.unpack = guarded(string.unpack)
    \\string.packsize = guard_short_str(string.packsize)
    \\if type(utf8) == "table" then
    \\  utf8.len = guard_short_str(utf8.len)
    \\  utf8.codes = guard_short_str(utf8.codes)
    \\  utf8.codepoint = guard_short_str(utf8.codepoint)
    \\  utf8.char = guarded(utf8.char)
    \\  utf8.offset = guard_short_str(utf8.offset)
    \\end
    \\if type(os) == "table" then
    \\  os.date = guarded(os.date)
    \\end
    \\collectgarbage = guarded(collectgarbage)
;

/// Pushes the chunk in the text file at `path`, read as the sandbox's
/// `loadfile` reads it (lfiles.c): in blocks that check the deadline, since
/// the parser runs in C where the hook never does (a long comment over a
/// sparse gigabyte held the worker for seconds), and never a FIFO or a
/// device. Raises the error message when it cannot. Call inside `protect`.
pub fn loadFile(L: *State, path: [:0]const u8) void {
    c.lua_pushcclosure(L, &luart_loadfile, 0);
    _ = c.lua_pushlstring(L, path.ptr, path.len);
    c.lua_callk(L, 1, 2, 0, null);
    // The chunk and nil, or nil and the message.
    if (c.lua_type(L, -2) == c.LUA_TNIL) _ = c.lua_error(L);
    pop(L, 1);
}

fn isTimedOut(L: *State) Error!c_int {
    const budget = budgetOf(L);
    if (budget.expired()) budget.timed_out = true;
    c.lua_pushboolean(L, @intFromBool(budget.timed_out));
    return 1;
}

fn checkDeadline(L: *State) Error!c_int {
    const budget = budgetOf(L);
    if (budget.expired()) {
        budget.timed_out = true;
        c.lua_sethook(L, &hook, c.LUA_MASKCOUNT, 1);
        pushString(L, "timed out");
        return error.Raise;
    }
    return 0;
}

/// Fast C wrapper for single-string stdlib functions (`O(#arg1)`): skips the
/// clock read when `arg1` is already a short string (< 4096 bytes) so tight
/// callbacks like `gsub('%u', string.lower)` keep native speed, while large
/// strings always check the deadline.
fn guardedShortStringC(state: ?*State) callconv(.c) c_int {
    const L = state.?;
    const orig = c.lua_tocfunction(L, c.LUA_REGISTRYINDEX - 1).?;
    const is_short = c.lua_type(L, 1) == c.LUA_TSTRING and c.lua_rawlen(L, 1) < 4096;
    if (!is_short) {
        const budget = budgetOf(L);
        if (budget.expired()) {
            budget.timed_out = true;
            armTimeoutHook(L);
            _ = c.luaL_error(L, "timed out");
        }
    }
    return orig(L);
}

fn guardShortStringFn(L: *State) Error!c_int {
    if (c.lua_tocfunction(L, 1) == null) {
        c.lua_pushvalue(L, 1);
        return 1;
    }
    c.lua_pushvalue(L, 1);
    c.lua_pushcclosure(L, &guardedShortStringC, 1);
    return 1;
}

fn armCoroutineHook(co: *State, budget: *const Budget) void {
    const count: c_int = if (budget.timed_out) 1 else hook_instruction_count;
    if (c.lua_gethook(co) != &hook or
        c.lua_gethookmask(co) != c.LUA_MASKCOUNT or
        c.lua_gethookcount(co) != count)
    {
        c.lua_sethook(co, &hook, c.LUA_MASKCOUNT, count);
    }
}

/// `arm_hook(co)` arms a coroutine's hook when created.
fn armThreadHook(L: *State) Error!c_int {
    const budget = budgetOf(L);
    if (budget.expired()) budget.timed_out = true;
    if (c.lua_tothread(L, 1)) |co| armCoroutineHook(co, budget);
    return 0;
}

/// `resume_co(timed_out_coroutines, co, ...)`: Lua's `coroutine.resume`
/// (lcorolib.c's `auxresume`) with `watchdog.running` on `co` while it
/// runs. `lua_resume` is protected, so `running` comes back to the caller
/// even when `co` fails (stack overflow, out of memory) without a
/// `lua_pcall` around it: that would cost each nested coroutine a second C
/// level and halve how deep they nest (MYP-689). Raises "timed out" when
/// the state timed out meanwhile, marking `co` first when it failed.
fn resumeCoroutine(L: *State) Error!c_int {
    const budget = try notTimedOut(L);
    const co = c.lua_tothread(L, 2) orelse {
        return fail(L, "bad argument #1 to 'resume' (thread expected, got {s})", .{
            typeName(L, 2),
        });
    };
    // `lua_resume` pushes its own refusals on `co` before its protected
    // call: out of memory there, the raise went past restoring `running`,
    // left on a coroutine the caller could then collect. So they are told
    // here, in `L`, before `running` changes; "C stack overflow", which
    // cannot be told beforehand, is this function's upvalue: interned
    // already, Lua finds it without allocating.
    switch (coroutineStatus(L, co)) {
        .suspended => {},
        .dead => return resumeRefused(L, budget, "cannot resume dead coroutine"),
        .running, .normal => {
            return resumeRefused(L, budget, "cannot resume non-suspended coroutine");
        },
    }
    armCoroutineHook(co, budget);
    const arguments_count = c.lua_gettop(L) - 2;
    if (c.lua_checkstack(co, arguments_count) == 0) {
        return resumeRefused(L, budget, "too many arguments to resume");
    }
    // Nothing below raises in `L` or `co` until `running` is back.
    c.lua_xmove(L, co, arguments_count);
    const prev = watchdog.getRunning();
    if (prev != null) watchdog.setRunning(co);
    var results_count: c_int = 0;
    const status = c.lua_resume(co, L, arguments_count, &results_count);
    watchdog.setRunning(prev);

    const resumed = status == c.LUA_OK or status == c.LUA_YIELD;
    if (resumed and c.lua_checkstack(L, results_count + 1) != 0) {
        c.lua_xmove(co, L, results_count);
        c.lua_pushboolean(L, 1);
        c.lua_rotate(L, -results_count - 1, 1);
    } else if (resumed) {
        c.lua_settop(co, -results_count - 1);
        c.lua_pushboolean(L, 0);
        pushString(L, "too many results to resume");
    } else {
        // The message; a no-op when `co` is `L` (resuming itself).
        c.lua_xmove(co, L, 1);
        c.lua_pushboolean(L, 0);
        c.lua_rotate(L, -2, 1);
    }
    try raiseIfTimedOut(L, budget, c.lua_toboolean(L, 3) == 0);
    return c.lua_gettop(L) - 2;
}

/// `false, message` for a resume that never ran the coroutine.
fn resumeRefused(L: *State, budget: *Budget, message: []const u8) Error!c_int {
    c.lua_settop(L, 2);
    c.lua_pushboolean(L, 0);
    pushString(L, message);
    try raiseIfTimedOut(L, budget, true);
    return 2;
}

/// `close_co(timed_out_coroutines, co)`: Lua's `coroutine.close`
/// (lcorolib.c's `luaB_close`) with `watchdog.running` on `co` while its
/// `__close` metamethods run; see `resumeCoroutine`.
fn closeCoroutine(L: *State) Error!c_int {
    const budget = try notTimedOut(L);
    const co = c.lua_tothread(L, 2) orelse {
        return fail(L, "bad argument #1 to 'close' (thread expected, got {s})", .{
            typeName(L, 2),
        });
    };
    switch (coroutineStatus(L, co)) {
        .dead, .suspended => {},
        .running, .normal => |status| return fail(L, "cannot close a {t} coroutine", .{status}),
    }
    armCoroutineHook(co, budget);
    c.lua_settop(L, 2);
    const prev = watchdog.getRunning();
    if (prev != null) watchdog.setRunning(co);
    const status = closeThread(co, L);
    watchdog.setRunning(prev);

    c.lua_pushboolean(L, @intFromBool(status == c.LUA_OK));
    if (status != c.LUA_OK) c.lua_xmove(co, L, 1);
    try raiseIfTimedOut(L, budget, status != c.LUA_OK);
    return c.lua_gettop(L) - 2;
}

/// The state's budget, or "timed out" raised (and the hook armed) when it
/// is past its deadline.
fn notTimedOut(L: *State) Error!*Budget {
    const budget = budgetOf(L);
    if (budget.expired()) {
        budget.timed_out = true;
        armTimeoutHook(L);
        pushString(L, "timed out");
        return error.Raise;
    }
    return budget;
}

/// After a coroutine ran (argument 2), raises "timed out" when the state
/// timed out meanwhile, marking the coroutine in `timed_out_coroutines`
/// (argument 1) when it `failed`: `coroutine.close` must not run its
/// `__close` metamethods then, with the hook off.
fn raiseIfTimedOut(L: *State, budget: *Budget, failed: bool) Error!void {
    if (budget.expired()) budget.timed_out = true;
    if (!budget.timed_out) return;
    armTimeoutHook(L);
    c.lua_settop(L, 2);
    if (failed and c.lua_type(L, 1) == c.LUA_TTABLE) {
        c.lua_pushvalue(L, 2);
        c.lua_pushboolean(L, 1);
        c.lua_rawset(L, 1);
    }
    pushString(L, "timed out");
    return error.Raise;
}

const CoroutineStatus = enum { running, dead, suspended, normal };

/// What `coroutine.status` says of `co` as seen from `L` (lcorolib.c's
/// `auxstatus`).
fn coroutineStatus(L: *State, co: *State) CoroutineStatus {
    if (co == L) return .running;
    return switch (c.lua_status(co)) {
        c.LUA_YIELD => .suspended,
        c.LUA_OK => {
            var frame: c.lua_Debug = undefined;
            if (c.lua_getstack(co, 0, &frame) != 0) return .normal;
            // Not started yet while its function is still there.
            return if (c.lua_gettop(co) == 0) .dead else .suspended;
        },
        else => .dead,
    };
}

/// Closes `co`'s pending to-be-closed variables, protected; on error the
/// message is on `co`'s stack. `lua_closethread` came in Lua 5.4.6, and a
/// distribution may link an older 5.4 (`-Dsystem-libs`).
fn closeThread(co: *State, from: *State) c_int {
    if (@hasDecl(c, "lua_closethread")) return c.lua_closethread(co, from);
    return c.lua_resetthread(co);
}

/// For the sandbox's io.open and the others that open a file by name: a
/// message when `path` (argument 1) is something a read or write may wait
/// on forever (a FIFO, a socket, a terminal or another device), else
/// nothing. Regular files, folders, missing paths and the devices that
/// never wait pass. Arguments that are not strings pass too: the function
/// they go to reports them.
fn refuseOpen(L: *State) Error!c_int {
    const path = toSlice(L, 1) orelse return 0;
    if (opensSafely(path)) return 0;
    const reason = "Lumen does not open FIFOs, sockets, devices or a process's memory";
    pushFmt(L, "{s}: not a regular file ({s})", .{ path, reason });
    return 1;
}

/// Whether an already-opened descriptor `fd` is safe for an extension to
/// hold: a regular file or folder, or one of the non-blocking memory
/// devices (`MemoryDevice`), and never a procfs process memory file or a
/// writable procfs file (even through a symlink, since `/proc/self/fd/<fd>`
/// resolves the open target).
fn fdAllowed(fd: i32) bool {
    var status: linux.Statx = undefined;
    const result = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &status);
    if (linux.errno(result) != .SUCCESS) return false;
    var proc_status: linux.Statx = undefined;
    const proc_result = linux.statx(linux.AT.FDCWD, "/proc", 0, .{ .TYPE = true }, &proc_status);
    if (linux.errno(proc_result) != .SUCCESS) return false;
    if (status.dev_major == proc_status.dev_major and status.dev_minor == proc_status.dev_minor) {
        const flags = linux.fcntl(fd, linux.F.GETFL, 0);
        if (linux.errno(flags) != .SUCCESS) return false;
        const o_flags: linux.O = @bitCast(@as(u32, @truncate(flags)));
        if (o_flags.ACCMODE != .RDONLY) return false;
        var fd_path_buf: [32]u8 = undefined;
        const fd_path = std.mem.printSentinel(&fd_path_buf, "/proc/self/fd/{d}", .{fd}, 0) catch {
            return false;
        };
        var target_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = linux.readlink(fd_path.ptr, &target_buf, target_buf.len);
        if (linux.errno(len) != .SUCCESS or len == 0) return false;
        const base = std.fs.path.basename(target_buf[0..len]);
        if (std.mem.eql(u8, base, "mem") or std.mem.startsWith(u8, base, "mem ")) return false;
    }
    return switch (status.mode & linux.S.IFMT) {
        linux.S.IFREG, linux.S.IFDIR => true,
        // The memory devices: null, zero, full, random and urandom.
        linux.S.IFCHR => status.rdev_major == memory_device_major and
            std.enums.fromInt(MemoryDevice, status.rdev_minor) != null,
        else => false,
    };
}

/// For io.open (lfiles.c): nonzero when `fd` may be wrapped in a Lua stream.
export fn luart_fd_allowed(fd: c_int) c_int {
    return @intFromBool(fdAllowed(fd));
}

/// Linux's memory devices (major 1) that Lua's file functions may open,
/// by minor number (Documentation/admin-guide/devices.txt).
const memory_device_major = 1;
const MemoryDevice = enum(u32) { null = 3, zero = 5, full = 7, random = 8, urandom = 9 };

fn opensSafely(path: [*:0]const u8) bool {
    const result = linux.open(
        path,
        .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true },
        0,
    );
    switch (linux.errno(result)) {
        .SUCCESS => {
            const fd: i32 = @intCast(result);
            defer os.close(fd);
            return fdAllowed(fd);
        },
        .NXIO => return false,
        // Missing, out of reach, or ELOOP/ENAMETOOLONG: the caller reports it.
        else => return true,
    }
}

/// Lua's allocator (`lua_Alloc`; `osize` and `nsize` are its manual's
/// names): realloc, under the state's memory cap.
fn alloc(
    user_data: ?*anyopaque,
    ptr: ?*anyopaque,
    osize: usize,
    nsize: usize,
) callconv(.c) ?*anyopaque {
    const budget: *Budget = @ptrCast(@alignCast(user_data.?));
    // Without a block, osize is the kind of object being made, not a size.
    const old_bytes = if (ptr != null) osize else 0;
    assert(budget.used_bytes >= old_bytes);
    if (nsize == 0) {
        std.c.free(ptr);
        budget.used_bytes -= old_bytes;
        return null;
    }
    const base = budget.used_bytes - old_bytes;
    const used_bytes_after = std.math.add(usize, base, nsize) catch return null;
    if (nsize > old_bytes and used_bytes_after > budget.bytes_max) return null;
    const block = std.c.realloc(ptr, nsize) orelse return null;
    budget.used_bytes = used_bytes_after;
    return block;
}

extern fn luart_open_patterns(L: *State) c_int;
extern fn luart_open_files(L: *State) c_int;
extern fn luart_cloexec_io_input(L: *State) void;
extern fn luart_loadfile(L: ?*State) callconv(.c) c_int;

/// For io.open (lfiles.c): takes one of the state's `open_files_max`
/// slots; 0 when none is left.
export fn luart_file_opened(L: *State) c_int {
    const budget = budgetOf(L);
    if (budget.open_files >= open_files_max) return 0;
    budget.open_files += 1;
    return 1;
}

/// For io.open (lfiles.c): a file was closed or never opened.
export fn luart_file_closed(L: *State) void {
    const budget = budgetOf(L);
    assert(budget.open_files > 0);
    budget.open_files -= 1;
}

/// For the pattern matcher (lstrmatch.c), every few thousand steps: its
/// backtracking runs in C, where `hook` never does. Nonzero once the
/// deadline has passed; the matcher then raises "timed out", and every
/// instruction after it raises again, as after `hook`.
export fn luart_match_timed_out(L: *State) c_int {
    const budget = budgetOf(L);
    if (!budget.expired()) return 0;
    budget.timed_out = true;
    c.lua_sethook(L, &hook, c.LUA_MASKCOUNT, 1);
    return 1;
}

fn hook(L: ?*State, _: ?*c.lua_Debug) callconv(.c) void {
    const state = L.?;
    const budget = budgetOf(state);
    if (budget.expired()) {
        budget.timed_out = true;
        c.lua_sethook(state, &hook, c.LUA_MASKCOUNT, 1);
        _ = c.luaL_error(state, "timed out");
    }
    // Armed for the next instruction by a timer that fired a hair early:
    // back to the usual count.
    if (c.lua_gethookcount(state) == 1) {
        c.lua_sethook(state, &hook, c.LUA_MASKCOUNT, hook_instruction_count);
    }
}

/// Whether the code running in `L` is past its deadline: for long work in
/// Zig, where the instruction hook does not run.
pub fn pastDeadline(L: *State) bool {
    const budget = budgetOf(L);
    if (!budget.expired()) return false;
    budget.timed_out = true;
    armTimeoutHook(L);
    return true;
}

/// Arms the 1-instruction timeout hook on `L` so any catchable boundary stops
/// immediately after an expiration or cancellation.
pub fn armTimeoutHook(L: *State) void {
    c.lua_sethook(L, &hook, c.LUA_MASKCOUNT, 1);
}

/// An allocator over `child` that holds at most `bytes_max` bytes at once:
/// for Zig memory a state's work takes outside the state's own cap (JSON
/// text and trees, the rows a list returns).
pub const Capped = struct {
    child: std.mem.Allocator,
    bytes_max: usize,
    used_bytes: usize = 0,
    /// When set, allocations are also charged live against this Lua state budget
    /// so peak temporary Zig + Lua allocations cannot exceed `budget.bytes_max`.
    budget: ?*Budget = null,
    /// The state `budget` belongs to: collected in full once before an
    /// allocation is refused for the budget, as Lua's own allocator does at
    /// its cap. Its count holds garbage not collected yet, up to about as
    /// much again as what is live (MYP-719).
    state: ?*State = null,
    /// `state` was collected in full already.
    collected: bool = false,
    /// An allocation was refused for going over `bytes_max`.
    refused: bool = false,

    /// Charges allocations directly against `L`'s live `Budget` while alive.
    /// Only from a function `L` called (not inside Lua's own allocator): an
    /// allocation may collect `L`'s garbage.
    pub fn chargedTo(L: *State, child: std.mem.Allocator) Capped {
        const budget = budgetOf(L);
        return .{ .child = child, .bytes_max = budget.bytes_max, .budget = budget, .state = L };
    }

    pub fn allocator(self: *Capped) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = cappedAlloc,
            .resize = cappedResize,
            .remap = cappedRemap,
            .free = cappedFree,
        } };
    }

    /// Whether a block may go from `old_bytes` to `new_bytes`.
    fn fits(self: *Capped, old_bytes: usize, new_bytes: usize) bool {
        assert(self.used_bytes >= old_bytes);
        if (new_bytes <= old_bytes) return true;
        const delta = new_bytes - old_bytes;
        const base = self.used_bytes - old_bytes;
        const after = std.math.add(usize, base, new_bytes) catch {
            self.refused = true;
            return false;
        };
        if (after > self.bytes_max) {
            self.refused = true;
            return false;
        }
        if (self.budget) |budget| {
            if (!fitsBudget(budget, delta) and !self.fitsBudgetCollected(budget, delta)) {
                self.refused = true;
                return false;
            }
        }
        return true;
    }

    fn fitsBudget(budget: *const Budget, delta: usize) bool {
        const budget_after = std.math.add(usize, budget.used_bytes, delta) catch return false;
        return budget_after <= budget.bytes_max;
    }

    /// Whether `delta` more bytes fit once the state's garbage is gone,
    /// collecting it the first time only: later refusals are for live data.
    fn fitsBudgetCollected(self: *Capped, budget: *const Budget, delta: usize) bool {
        const L = self.state orelse return false;
        if (self.collected) return false;
        self.collected = true;
        _ = c.lua_gc(L, c.LUA_GCCOLLECT, @as(c_int, 0));
        return fitsBudget(budget, delta);
    }

    fn recordDelta(self: *Capped, old_bytes: usize, new_bytes: usize) void {
        self.used_bytes = self.used_bytes - old_bytes + new_bytes;
        if (self.budget) |budget| {
            if (new_bytes >= old_bytes) {
                budget.used_bytes += new_bytes - old_bytes;
            } else {
                const shrink = old_bytes - new_bytes;
                assert(budget.used_bytes >= shrink);
                budget.used_bytes -= shrink;
            }
        }
    }

    fn cappedAlloc(
        context: *anyopaque,
        bytes: usize,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) ?[*]u8 {
        const self: *Capped = @ptrCast(@alignCast(context));
        if (!self.fits(0, bytes)) return null;
        const block = self.child.rawAlloc(bytes, alignment, return_address) orelse return null;
        self.recordDelta(0, bytes);
        return block;
    }

    fn cappedResize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_bytes: usize,
        return_address: usize,
    ) bool {
        const self: *Capped = @ptrCast(@alignCast(context));
        if (!self.fits(memory.len, new_bytes)) return false;
        if (!self.child.rawResize(memory, alignment, new_bytes, return_address)) return false;
        self.recordDelta(memory.len, new_bytes);
        return true;
    }

    fn cappedRemap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_bytes: usize,
        return_address: usize,
    ) ?[*]u8 {
        const self: *Capped = @ptrCast(@alignCast(context));
        if (!self.fits(memory.len, new_bytes)) return null;
        const remapped = self.child.rawRemap(memory, alignment, new_bytes, return_address);
        const block = remapped orelse return null;
        self.recordDelta(memory.len, new_bytes);
        return block;
    }

    fn cappedFree(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) void {
        const self: *Capped = @ptrCast(@alignCast(context));
        assert(self.used_bytes >= memory.len);
        self.child.rawFree(memory, alignment, return_address);
        self.recordDelta(memory.len, 0);
    }
};

/// Only reached by a Lua error outside every protected call: a bug here.
fn panic(L: ?*State) callconv(.c) c_int {
    const message = toSlice(L.?, -1) orelse "?";
    std.debug.panic("Lua error outside a protected call: {s}", .{message});
}

// ------------------------------------------------------------- watchdog

/// Arms the hook when the deadline passes, whatever the instruction count.
/// The hook runs every `hook_instruction_count` instructions, and some
/// instructions alone are O(length) (comparing, concatenating long
/// strings): ~10k of them ran for seconds to minutes past the deadline. A
/// POSIX timer sends `signal` to the thread in `protect` at the deadline;
/// the handler calls `lua_sethook` (Lua allows that in a signal handler,
/// lua.c does it on Ctrl+C), and the hook raises at the next instruction.
/// When the signal has another handler there is no timer: the count hook
/// alone still stops the code, later.
const watchdog = struct {
    /// Real-time and unused by GLib, GTK and Zig's std (SIGIO); the first
    /// real-time ones are glibc's own.
    const signal: linux.SIG = @fromBackingInt(@intCast(linux.sigrtmax() - 2));
    const sigev_thread_id = 4;
    const timer_abstime = 1;

    /// The kernel's `struct sigevent`, with `sigev_notify_thread_id`.
    const SigEvent = extern struct {
        value: usize = 0,
        signo: i32,
        notify: i32,
        tid: i32,
        pad: [64 - @sizeOf(usize) - 3 * @sizeOf(i32)]u8 = @splat(0),
    };

    /// The Lua thread running on this thread in `protect` (the state it
    /// entered, or a coroutine resumed in it): what the signal, delivered
    /// to this thread, arms. Not the ones waiting for it: the coroutine
    /// wrappers mark a timed-out coroutine as they get it back, before they
    /// raise (`coroutine.close` must not run its `__close` then). Null
    /// outside `protect`.
    threadlocal var running: std.atomic.Value(?*State) = .init(null);

    const Installed = enum(u8) { not_yet, installing, yes, no };
    var installed: std.atomic.Value(Installed) = .init(.not_yet);

    /// What `stop` undoes.
    const Watch = struct {
        running: ?*State,
        timer: ?i32,
    };

    fn getRunning() ?*State {
        return running.load(.acquire);
    }

    fn setRunning(L: ?*State) void {
        running.store(L, .release);
    }

    fn start(L: *State, deadline_ns: u64) Watch {
        const prev = running.load(.acquire);
        // Set `running` before arming the timer so an already-expired
        // one-shot signal cannot fire while `running` is still null or stale.
        running.store(L, .release);
        return .{
            .running = prev,
            .timer = if (deadline_ns == std.math.maxInt(u64)) null else timerAt(deadline_ns),
        };
    }

    fn stop(watch: Watch) void {
        // The timer goes first: a signal it sends meanwhile still finds
        // the state it was for.
        if (watch.timer) |timer| _ = linux.syscall1(.timer_delete, timerArgument(timer));
        running.store(watch.running, .release);
    }

    fn timerArgument(timer: i32) usize {
        return @as(u32, @bitCast(timer));
    }

    /// A timer that signals this thread at `deadline_ns` (CLOCK_MONOTONIC,
    /// as `os.monotonicNs`), or null when there can be none.
    fn timerAt(deadline_ns: u64) ?i32 {
        if (!install()) return null;
        var event: SigEvent = .{
            .signo = @intCast(@backingInt(signal)),
            .notify = sigev_thread_id,
            .tid = linux.gettid(),
        };
        var timer: i32 = undefined;
        const created = linux.syscall3(
            .timer_create,
            @backingInt(linux.clockid_t.MONOTONIC),
            @intFromPtr(&event),
            @intFromPtr(&timer),
        );
        if (linux.errno(created) != .SUCCESS) return null;
        const when: linux.itimerspec = .{
            .it_interval = .{ .sec = 0, .nsec = 0 },
            .it_value = .{
                .sec = @intCast(deadline_ns / std.time.ns_per_s),
                .nsec = @intCast(deadline_ns % std.time.ns_per_s),
            },
        };
        const set = linux.syscall4(.timer_settime, timerArgument(timer), timer_abstime, @intFromPtr(&when), 0);
        if (linux.errno(set) != .SUCCESS) {
            _ = linux.syscall1(.timer_delete, timerArgument(timer));
            return null;
        }
        return timer;
    }

    /// Installs `handle` for `signal`, once; false when the signal has
    /// another handler (then there are no timers).
    fn install() bool {
        while (true) {
            switch (installed.load(.acquire)) {
                .yes => return true,
                .no => return false,
                .installing => std.atomic.spinLoopHint(),
                .not_yet => if (installed.cmpxchgWeak(.not_yet, .installing, .acq_rel, .acquire) == null) {
                    var old: linux.Sigaction = undefined;
                    const free = linux.errno(linux.sigaction(signal, null, &old)) == .SUCCESS and
                        old.handler.handler == linux.SIG.DFL;
                    const action: linux.Sigaction = .{
                        .handler = .{ .handler = &handle },
                        .mask = linux.sigemptyset(),
                        .flags = linux.SA.RESTART,
                    };
                    const ok = free and linux.errno(linux.sigaction(signal, &action, null)) == .SUCCESS;
                    installed.store(if (ok) .yes else .no, .release);
                },
            }
        }
    }

    /// Async-signal-safe: reads this thread's own variables and calls
    /// `lua_sethook`, which Lua allows here.
    fn handle(_: linux.SIG) callconv(.c) void {
        if (running.load(.acquire)) |L| c.lua_sethook(L, &hook, c.LUA_MASKCOUNT, 1);
    }
};

// ------------------------------------------------------------ collation

/// glibc's `locale_t`, and what of <locale.h> is used here.
const Locale = ?*anyopaque;
extern "c" fn newlocale(category_mask: c_int, locale: [*:0]const u8, base: Locale) Locale;
extern "c" fn duplocale(locale: Locale) Locale;
extern "c" fn uselocale(locale: Locale) Locale;
const lc_global_locale: Locale = @ptrFromInt(std.math.maxInt(usize));
const lc_numeric_mask = 1 << 1;
const lc_collate_mask = 1 << 3;

/// The process's locale with C collation and numbers, made once.
var c_collation: std.atomic.Value(Locale) = .init(null);

/// Lua compares strings (`<`, `table.sort`) with strcoll, and GTK set the
/// collation from the environment: ~9 ns a byte under en_US.UTF-8, 50 to
/// 100 times C's, in an order that changes with the user's language. In
/// `protect` this thread collates as C, byte by byte, as Lua does in a
/// program that never calls setlocale; numbers are C's too, as the daemon
/// sets them (main.zig). Returns the locale to restore.
fn useCCollation() Locale {
    var locale = c_collation.load(.acquire);
    if (locale == null) {
        const base = duplocale(lc_global_locale) orelse return null;
        const made = newlocale(lc_collate_mask | lc_numeric_mask, "C", base) orelse return null;
        // Another thread made one first: the same locale; this one leaks.
        locale = c_collation.cmpxchgStrong(null, made, .acq_rel, .acquire) orelse made;
    }
    return uselocale(locale);
}

fn restoreLocale(previous: Locale) void {
    if (previous != null) _ = uselocale(previous);
}

// ------------------------------------------------------------ protected

/// Runs `handler(L, context)` in protected mode. Returns null on success,
/// else the error message with a traceback, in `arena`. The stack is left
/// as found, also when the handler raised: that is what lets handlers pop
/// with `defer` and `StackMark` (a raise skips their defers; this restores
/// the stack in their place).
pub fn protect(
    L: *State,
    arena: std.mem.Allocator,
    comptime Context: type,
    context: *Context,
    comptime handler: fn (*State, *Context) void,
) ?[:0]const u8 {
    const budget = budgetOf(L);
    budget.timed_out = false;
    c.lua_sethook(L, &hook, c.LUA_MASKCOUNT, hook_instruction_count);
    // Runs last: a signal the watchdog's timer sent as it was deleted armed
    // the hook for nothing.
    defer {
        budget.timed_out = false;
        c.lua_sethook(L, &hook, c.LUA_MASKCOUNT, hook_instruction_count);
    }
    const previous_locale = useCCollation();
    defer restoreLocale(previous_locale);
    const watch = watchdog.start(L, budget.deadline_ns);
    defer watchdog.stop(watch);
    const top = c.lua_gettop(L);
    defer c.lua_settop(L, top);
    if (c.lua_checkstack(L, 3) == 0) return "Lua stack overflow";
    c.lua_pushcclosure(L, &traceback, 0);
    c.lua_pushcclosure(L, &Trampoline(Context, handler).call, 0);
    c.lua_pushlightuserdata(L, context);
    if (c.lua_pcallk(L, 1, 0, top + 1, 0, null) == c.LUA_OK) return null;
    var message: []const u8 = toSlice(L, -1) orelse "error (not a string)";
    // Raised by Lumen's own checks, with no Lua code on the way: the
    // traceback says nothing.
    const empty_trace = "\nstack traceback:\n\t[C]: in ?";
    if (std.mem.endsWith(u8, message, empty_trace)) {
        message = message[0 .. message.len - empty_trace.len];
    }
    return arena.dupeSentinel(u8, cut(message, error_message_bytes_max), 0) catch
        "error (out of memory)";
}

pub const TryCallResult = enum { ok, raised, stack_overflow };

/// Calls `handler(L, context)` in protected mode with the top
/// `arguments_count` values as its arguments (at stack index 2 on). Never
/// longjmps:
/// - `.ok`: leaves `results_count` values on the stack.
/// - `.raised`: leaves the error value on the stack (`return error.Raise`).
/// - `.stack_overflow`: pops the arguments and pushes nothing (pushing in
///   OOM could longjmp and skip caller defers); free Zig resources first,
///   then `return lua.fail(L, "Lua stack overflow", .{})`.
pub fn tryCall(
    L: *State,
    comptime Context: type,
    context: *Context,
    comptime handler: fn (*State, *Context) void,
    arguments_count: c_int,
    results_count: c_int,
) TryCallResult {
    assert(arguments_count >= 0);
    assert(arguments_count <= c.lua_gettop(L));
    assert(results_count >= 0);
    if (c.lua_checkstack(L, 2) == 0) {
        pop(L, arguments_count);
        return .stack_overflow;
    }
    c.lua_pushcclosure(L, &Trampoline(Context, handler).call, 0);
    c.lua_pushlightuserdata(L, context);
    // The function and its context go under the arguments.
    c.lua_rotate(L, -arguments_count - 2, 2);
    return if (c.lua_pcallk(L, arguments_count + 1, results_count, 0, 0, null) == c.LUA_OK)
        .ok
    else
        .raised;
}

/// The C function `protect` and `tryCall` call. Its context is its first
/// argument, so the caller's arguments start at `trampoline_first_argument`.
fn Trampoline(comptime Context: type, comptime handler: fn (*State, *Context) void) type {
    return struct {
        fn call(L: ?*State) callconv(.c) c_int {
            const context: *Context = @ptrCast(@alignCast(c.lua_touserdata(L, 1)));
            const top_before = c.lua_gettop(L);
            handler(L.?, context);
            // Results are whatever `handler` left above its arguments.
            assert(c.lua_gettop(L) >= top_before);
            return c.lua_gettop(L) - top_before;
        }
    };
}

/// The stack index of the first argument a `tryCall` handler gets: index 1
/// holds the trampoline's context.
pub const trampoline_first_argument = 2;

fn traceback(L: ?*State) callconv(.c) c_int {
    const message = c.lua_tolstring(L, 1, null);
    if (message == null) {
        _ = c.lua_pushstring(L, "error (not a string)");
        return 1;
    }
    c.luaL_traceback(L, L, message, 1);
    return 1;
}

// ------------------------------------------- functions called from Lua

/// The error value (a message) is on the stack: raise it.
pub const Error = error{Raise};

/// A C function for Lua from `function`, which returns how many results it
/// pushed or `error.Raise` with the error message on the stack.
pub fn wrap(comptime function: fn (*State) Error!c_int) c.lua_CFunction {
    return &struct {
        fn call(L: ?*State) callconv(.c) c_int {
            const results_count = function(L.?) catch {
                // `fail` pushed the message raised.
                assert(c.lua_gettop(L) >= 1);
                return c.lua_error(L);
            };
            // Lua takes the top `results_count` values as the results,
            // unchecked in distribution builds: they must be there.
            assert(results_count >= 0);
            assert(results_count <= c.lua_gettop(L));
            return results_count;
        }
    }.call;
}

/// Pushes a message for `error.Raise`. Call it before acquiring anything
/// that needs cleaning up: pushing can itself raise (out of memory).
pub fn fail(L: *State, comptime format: []const u8, args: anytype) Error {
    pushFmt(L, format, args);
    return error.Raise;
}

/// Pushes a formatted string (cut at 512 bytes, between UTF-8 characters).
pub fn pushFmt(L: *State, comptime format: []const u8, args: anytype) void {
    var message_buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&message_buffer);
    writer.print(format, args) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    const message = dropPartialTail(writer.buffered());
    _ = c.lua_pushlstring(L, message.ptr, message.len);
}

/// Drops an incomplete UTF-8 sequence at the very end of `text` (from a
/// fixed-buffer print that stopped mid-character).
fn dropPartialTail(text: []const u8) []const u8 {
    if (text.len == 0) return text;
    var start = text.len - 1;
    var steps: usize = 0;
    while (start > 0 and steps < 3 and text[start] & 0xC0 == 0x80) {
        start -= 1;
        steps += 1;
    }
    const expected = std.unicode.utf8ByteSequenceLength(text[start]) catch return text;
    if (start + expected > text.len) return text[0..start];
    return text;
}

/// Raises a formatted error now. Only inside `protect` handlers and from
/// frames that own nothing.
pub fn raise(L: *State, comptime format: []const u8, args: anytype) noreturn {
    pushFmt(L, format, args);
    _ = c.lua_error(L);
    unreachable;
}

/// A function for `setFuncs`, written `.{ "name", function }` like the C
/// API's luaL_Reg.
pub const NamedFunction = struct { [:0]const u8, (fn (*State) Error!c_int) };

/// Sets each function, wrapped (`wrap`), as a field of the table on top.
pub fn setFuncs(L: *State, comptime functions: []const NamedFunction) void {
    inline for (functions) |entry| {
        const name, const function = entry;
        c.lua_pushcclosure(L, wrap(function), 0);
        c.lua_setfield(L, -2, name.ptr);
    }
}

/// Pushes element `number` (1-based) of the list at `list` and returns its
/// absolute index; raises unless it is a table (`where` names it).
pub fn tableAt(L: *State, list: c_int, number: usize, where: []const u8) c_int {
    if (c.lua_rawgeti(L, list, @intCast(number)) != c.LUA_TTABLE) {
        raise(L, "{s}: table expected, got {s}", .{ where, typeName(L, -1) });
    }
    return c.lua_gettop(L);
}

/// Raises Lua's own "not enough memory", for a Zig allocation that failed
/// inside a protected call.
pub fn oom(L: *State) noreturn {
    raise(L, "not enough memory", .{});
}

/// `oom` for a function Lua calls: pushes the message, for `wrap` to raise.
pub fn failOom(L: *State) Error {
    return fail(L, "not enough memory", .{});
}

pub fn typeName(L: *State, index: c_int) []const u8 {
    return std.mem.span(c.lua_typename(L, c.lua_type(L, index)));
}

/// Whether nothing, or nil, is at `index` (Lua's `lua_isnoneornil`): an
/// optional argument left out.
pub fn isNoneOrNil(L: *State, index: c_int) bool {
    return c.lua_type(L, index) <= c.LUA_TNIL;
}

/// The string at `index` (not converted from a number), valid while the
/// value stays reachable.
pub fn toSlice(L: *State, index: c_int) ?[:0]const u8 {
    if (c.lua_type(L, index) != c.LUA_TSTRING) return null;
    var length: usize = 0;
    const bytes = c.lua_tolstring(L, index, &length) orelse return null;
    return bytes[0..length :0];
}

pub fn argString(L: *State, argument: c_int, function_name: []const u8) Error![:0]const u8 {
    return toSlice(L, argument) orelse fail(
        L,
        "bad argument #{d} to '{s}' (string expected, got {s})",
        .{ argument, function_name, typeName(L, argument) },
    );
}

pub fn argTable(L: *State, argument: c_int, function_name: []const u8) Error!void {
    if (c.lua_type(L, argument) == c.LUA_TTABLE) return;
    const type_name = typeName(L, argument);
    const format = "bad argument #{d} to '{s}' (table expected, got {s})";
    return fail(L, format, .{ argument, function_name, type_name });
}

pub fn pushString(L: *State, text: []const u8) void {
    _ = c.lua_pushlstring(L, text.ptr, text.len);
}

pub fn getTop(L: *State) c_int {
    return c.lua_gettop(L);
}

pub fn setTop(L: *State, index: c_int) void {
    c.lua_settop(L, index);
}

pub fn checkStack(L: *State, extra: c_int) bool {
    return c.lua_checkstack(L, extra) != 0;
}

pub fn pushValue(L: *State, index: c_int) void {
    c.lua_pushvalue(L, index);
}

pub fn rotate(L: *State, index: c_int, count: c_int) void {
    c.lua_rotate(L, index, count);
}

pub fn typeOf(L: *State, index: c_int) Type {
    return @fromBackingInt(@intCast(c.lua_type(L, index)));
}

pub fn pushNil(L: *State) void {
    c.lua_pushnil(L);
}

pub fn pushBool(L: *State, value: bool) void {
    c.lua_pushboolean(L, @intFromBool(value));
}

pub fn pushInteger(L: *State, value: i64) void {
    c.lua_pushinteger(L, @intCast(value));
}

pub fn pushFn(L: *State, comptime function: fn (*State) Error!c_int) void {
    c.lua_pushcclosure(L, wrap(function), 0);
}

pub fn createTable(L: *State, narr: c_int, nrec: c_int) void {
    c.lua_createtable(L, narr, nrec);
}

pub fn toBool(L: *State, index: c_int) bool {
    return c.lua_toboolean(L, index) != 0;
}

pub fn toNumber(L: *State, index: c_int) f64 {
    return c.lua_tonumberx(L, index, null);
}

pub fn toInteger(L: *State, index: c_int) ?i64 {
    var is_integer: c_int = 0;
    const integer = c.lua_tointegerx(L, index, &is_integer);
    return if (is_integer != 0) @intCast(integer) else null;
}

/// Converts the value at `index` (strings and numbers) without checking type
/// strictly; returns null if not convertible. Callers must keep the value
/// reachable on the stack.
pub fn toString(L: *State, index: c_int) ?[]const u8 {
    var length: usize = 0;
    const bytes = c.lua_tolstring(L, index, &length) orelse return null;
    return bytes[0..length];
}

/// Pushes the Lua string representation (`luaL_tolstring`) onto the stack and
/// returns its slice. Caller must pop the pushed string when done.
pub fn toDisplayString(L: *State, index: c_int) []const u8 {
    var length: usize = 0;
    const bytes = c.luaL_tolstring(L, index, &length);
    return bytes[0..length];
}

pub fn getGlobal(L: *State, name: [:0]const u8) Type {
    return @fromBackingInt(@intCast(c.lua_getglobal(L, name.ptr)));
}

pub fn setGlobal(L: *State, name: [:0]const u8) void {
    c.lua_setglobal(L, name.ptr);
}

// ------------------------------------------------- reading Lua tables
// For `protect` handlers: these raise on a value of the wrong type, with
// `where` ("items[3]") in the message. Each one's doc comment says what it
// leaves on the stack: `getField`, `fieldList`, `tableAt` and `pushRef`
// push one value (`fieldList` none for nil); the readers of plain values
// (`fieldString`, `fieldBool`, `fieldNumber`) leave the stack as they
// found it.

/// The stack's height when a function started. A function that reads Lua
/// tables takes a mark first, then gives the stack back as it found it
/// (`defer mark.restore(L)`) or checks that it leaves what its caller
/// expects (`mark.expectPushed(L, count)`), instead of popping values one
/// by one with counts that are right only if every helper pushed what it
/// seemed to.
///
/// A `raise` (longjmp) skips the defers, `restore` included. That is safe
/// inside `protect`: it sets the stack back to its own entry height, which
/// is below every mark taken in the handler.
pub const StackMark = struct {
    top: c_int,

    pub fn init(L: *State) StackMark {
        return .{ .top = c.lua_gettop(L) };
    }

    /// Pops what was pushed since the mark. Never pops below it.
    pub fn restore(mark: StackMark, L: *State) void {
        assert(c.lua_gettop(L) >= mark.top);
        c.lua_settop(L, mark.top);
    }

    /// For a function whose contract is to leave `count` values pushed.
    pub fn expectPushed(mark: StackMark, L: *State, count: c_int) void {
        assert(c.lua_gettop(L) == mark.top + count);
    }
};

/// Pops `count` values, like the C API's `lua_pop` macro (translate-c does
/// not carry it over). For values a loop takes off one by one, such as the
/// value `lua_next` leaves above its key; a function that only has to leave
/// the stack as it found it uses `StackMark`.
pub fn pop(L: *State, count: c_int) void {
    assert(count >= 0);
    assert(c.lua_gettop(L) >= count);
    c.lua_settop(L, -count - 1);
}

/// Pushes `table[name]` and returns its type.
pub fn getField(L: *State, table: c_int, name: [:0]const u8) Type {
    return @fromBackingInt(@intCast(c.lua_getfield(L, table, name.ptr)));
}

pub fn setField(L: *State, table: c_int, name: [:0]const u8) void {
    c.lua_setfield(L, table, name.ptr);
}

pub fn rawLen(L: *State, index: c_int) usize {
    return @intCast(c.lua_rawlen(L, index));
}

pub fn rawGetI(L: *State, table: c_int, n: i64) Type {
    return @fromBackingInt(@intCast(c.lua_rawgeti(L, table, @intCast(n))));
}

pub fn rawSet(L: *State, table: c_int) void {
    c.lua_rawset(L, table);
}

pub fn next(L: *State, table: c_int) bool {
    return c.lua_next(L, table) != 0;
}

/// Pushes `table[name]` when it is a table and returns its absolute index;
/// null, with nothing pushed, when it is nil. Raises on any other type.
pub fn fieldList(L: *State, table: c_int, name: [:0]const u8, where: []const u8) ?c_int {
    switch (getField(L, table, name)) {
        .table => return c.lua_gettop(L),
        .nil => {
            pop(L, 1);
            return null;
        },
        else => raise(L, "{s}.{s}: a list expected, got {s}", .{ where, name, typeName(L, -1) }),
    }
}

/// `table[name]` as a string copied into `arena`, or null when nil.
pub fn fieldString(
    L: *State,
    arena: std.mem.Allocator,
    table: c_int,
    name: [:0]const u8,
    where: []const u8,
) ?[:0]const u8 {
    return fieldStringMax(L, arena, table, name, where, std.math.maxInt(usize));
}

/// `fieldString` cut to at most `bytes_max` bytes, between UTF-8
/// characters.
pub fn fieldStringMax(
    L: *State,
    arena: std.mem.Allocator,
    table: c_int,
    name: [:0]const u8,
    where: []const u8,
    bytes_max: usize,
) ?[:0]const u8 {
    const mark: StackMark = .init(L);
    defer mark.restore(L);
    switch (getField(L, table, name)) {
        .nil => return null,
        // A number reads as text: `subtitle = 42` is fine.
        .string, .number => {},
        else => raise(L, "{s}.{s}: string expected, got {s}", .{ where, name, typeName(L, -1) }),
    }
    var length: usize = 0;
    const bytes = c.lua_tolstring(L, -1, &length);
    return arena.dupeSentinel(u8, cut(bytes[0..length], bytes_max), 0) catch oom(L);
}

/// `text` cut to at most `bytes_max` bytes, before the UTF-8 character
/// `bytes_max` falls in.
pub fn cut(text: []const u8, bytes_max: usize) []const u8 {
    if (text.len <= bytes_max) return text;
    var length = bytes_max;
    while (length > 0 and text[length] & 0xC0 == 0x80) length -= 1;
    return text[0..length];
}

/// `table[name]` as a boolean (nil is `default`).
pub fn fieldBool(
    L: *State,
    table: c_int,
    name: [:0]const u8,
    default: bool,
    where: []const u8,
) bool {
    const mark: StackMark = .init(L);
    defer mark.restore(L);
    return switch (getField(L, table, name)) {
        .nil => default,
        .boolean => c.lua_toboolean(L, -1) != 0,
        else => raise(L, "{s}.{s}: boolean expected, got {s}", .{ where, name, typeName(L, -1) }),
    };
}

/// `table[name]` as a number (nil is null).
pub fn fieldNumber(L: *State, table: c_int, name: [:0]const u8, where: []const u8) ?f64 {
    const mark: StackMark = .init(L);
    defer mark.restore(L);
    return switch (getField(L, table, name)) {
        .nil => null,
        .number => c.lua_tonumberx(L, -1, null),
        else => raise(L, "{s}.{s}: number expected, got {s}", .{ where, name, typeName(L, -1) }),
    };
}

/// `table[name]` as a number from `range.min` to `range.max` (inclusive),
/// or null when nil; raises otherwise.
pub fn fieldNumberIn(
    L: *State,
    table: c_int,
    name: [:0]const u8,
    where: []const u8,
    range: struct { min: f64, max: f64 },
) ?f64 {
    const number = fieldNumber(L, table, name, where) orelse return null;
    if (!inRange(number, range.min, range.max)) {
        raise(L, "{s}.{s}: {d} to {d}", .{ where, name, range.min, range.max });
    }
    return number;
}

/// Whether `number` is from `min` to `max`. False for NaN, which Lua
/// numbers may be (0/0): written the other way round, `number < min or
/// number > max` lets NaN through, and turning it into an integer is then
/// illegal behaviour.
pub fn inRange(number: f64, min: f64, max: f64) bool {
    return number >= min and number <= max;
}

pub fn absIndex(L: *State, index: c_int) c_int {
    return c.lua_absindex(L, index);
}

/// A reference to the value on top (popped), for `pushRef` later.
pub fn ref(L: *State) c_int {
    return c.luaL_ref(L, c.LUA_REGISTRYINDEX);
}

pub fn unref(L: *State, reference: c_int) void {
    c.luaL_unref(L, c.LUA_REGISTRYINDEX, reference);
}

/// Pushes the value `reference` names and returns its type.
pub fn pushRef(L: *State, reference: c_int) Type {
    return @fromBackingInt(@intCast(c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, reference)));
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn testState(budget: *Budget) !*State {
    const L = newState(budget) orelse return error.OutOfMemory;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Handler = struct {
        fn open(state: *State, _: *u8) void {
            openLibs(state);
        }
    };
    var unused: u8 = 0;
    if (protect(L, arena.allocator(), u8, &unused, Handler.open)) |message| {
        std.debug.print("{s}\n", .{message});
        return error.TestUnexpectedResult;
    }
    return L;
}

/// Runs `code` and returns its error message (null when it succeeded).
fn runCode(L: *State, arena: std.mem.Allocator, code: [:0]const u8) ?[:0]const u8 {
    const Context = struct {
        code: [:0]const u8,
        fn run(state: *State, context: *@This()) void {
            if (c.luaL_loadstring(state, context.code.ptr) != c.LUA_OK) _ = c.lua_error(state);
            c.lua_callk(state, 0, 0, 0, null);
        }
    };
    var context: Context = .{ .code = code };
    return protect(L, arena, Context, &context, Context.run);
}

test "errors come back as messages, and the sandbox holds" {
    var budget: Budget = .{ .bytes_max = 8 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(runCode(L, arena, "x = 1 + 1") == null);
    const message = runCode(L, arena, "error('boom')").?;
    try testing.expect(std.mem.find(u8, message, "boom") != null);
    try testing.expect(std.mem.find(u8, message, "traceback") != null);
    // Nothing that ends the daemon or runs native code is reachable.
    try testing.expect(
        runCode(
            L,
            arena,
            "assert(os.exit == nil and os.execute == nil and io.popen == nil)",
        ) == null,
    );
    try testing.expect(
        runCode(
            L,
            arena,
            "assert(debug == nil and package.loadlib == nil and package.cpath == '')",
        ) == null,
    );
    try testing.expect(
        runCode(L, arena, "assert(string.format('%d', 3) == '3' and os.time() > 0)") == null,
    );
    try testing.expectEqual(@as(c_int, 0), c.lua_gettop(L));
}

test "loops in C stop at the deadline too: table.move and patterns" {
    var budget: Budget = .{ .bytes_max = 8 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Each of these ran in C for seconds to forever, never reaching the
    // instruction hook.
    const runaways = [_][:0]const u8{
        "table.move({}, 1, math.maxinteger - 1, 2)",
        "string.find(('a'):rep(40), ('a-'):rep(20) .. 'b')",
        "string.match(('a'):rep(40), ('a-'):rep(20) .. 'b')",
        "for _ in string.gmatch(('a'):rep(40), ('a-'):rep(20) .. 'b') do end",
        "string.gsub(('a'):rep(40), ('a-'):rep(20) .. 'b', '')",
        "local s = ('a'):rep(40) s:find(('a-'):rep(20) .. 'b')",
        "('a'):rep(1e6):find(('a'):rep(1e5) .. 'b', 1, true)",
        "('a'):rep(1e6):find(('a'):rep(1e5) .. 'b')",
        "('('):rep(1e6):find('%b()')",
        "('a'):rep(1e6):find('a*b')",
        "string.match(('a'):rep(50000), ('a'):rep(49999) .. 'b')",
        // An empty match per byte, each writing a 2 MB replacement walked
        // escape by escape: nothing added, so the memory cap never stops it.
        "local r = ('%0'):rep(2e6) local s = ('b'):rep(600) s:gsub('x*', r)",
        "while true do coroutine.resume(coroutine.running()) end",
        "local a, b; a = coroutine.create(function() while true do coroutine.resume(b) end end); b = coroutine.create(function() while true do coroutine.resume(a) end end); coroutine.resume(a)",
        "xpcall(function() while true do end end, function(e) while true do end end)",
        "local t = setmetatable({}, { __len = function() return math.maxinteger - 1 end }) table.insert(t, 1, 1)",
        "local t = setmetatable({}, { __len = function() return math.maxinteger - 1 end }) table.remove(t, 1)",
        "local t = setmetatable({}, { __len = function() return 2147483646 end, __index = type, __newindex = type }) table.sort(t)",
        "local t = setmetatable({}, { __len = function() return 2147483646 end, __index = type, __newindex = type }) table.sort(t, rawequal)",
    };
    for (runaways) |code| {
        budget.deadline_ns = os.monotonicNs() + 50 * std.time.ns_per_ms;
        const start_ns = os.monotonicNs();
        const message = runCode(L, arena, code) orelse return error.TestUnexpectedResult;
        try testing.expect(std.mem.find(u8, message, "timed out") != null);
        try testing.expect(os.monotonicNs() - start_ns < 2 * std.time.ns_per_s);
    }
    // With time left they work as before, overlapping moves included.
    budget.deadline_ns = std.math.maxInt(u64);
    const checks =
        \\local t = {} for i = 1, 10000 do t[i] = i end
        \\table.move(t, 1, 9000, 2)
        \\assert(t[1] == 1 and t[2] == 1 and t[9001] == 9000 and t[10000] == 10000)
        \\table.move(t, 2, 9001, 1)
        \\assert(t[1] == 1 and t[9000] == 9000)
        \\local u = table.move(t, 1, 5000, 1, {})
        \\assert(#u == 5000 and u[5000] == 5000)
        \\assert(("hello world"):find("o w") == 5)
        \\assert(("key=value"):match("(%w+)=(%w+)") == "key")
        \\assert(select(2, ("a,b,c"):gsub(",", ";")) == 2)
        \\local n = 0 for w in ("one two three"):gmatch("%a+") do n = n + 1 end
        \\assert(n == 3)
        \\assert(("x"):rep(3):find("x", 1, true) == 1)
    ;
    try testing.expect(runCode(L, arena, checks) == null);
}

/// Descriptors of this process without close-on-exec.
fn inheritableFds() usize {
    var count: usize = 0;
    var fd: i32 = 0;
    while (fd < 4096) : (fd += 1) {
        const flags = linux.fcntl(fd, linux.F.GETFD, 0);
        if (linux.errno(flags) != .SUCCESS) continue;
        if (flags & linux.FD_CLOEXEC == 0) count += 1;
    }
    return count;
}

test "a process's memory under /proc is not opened, even through a symlink" {
    var budget: Budget = .{ .bytes_max = 8 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [512]u8 = undefined;
    const dir_path = try os.tmpDirPath(&test_dir, &path_buffer);
    const link = try std.fmt.allocPrintSentinel(arena, "{s}/x", .{dir_path}, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink("/proc/self/mem", link)));

    const code = try std.fmt.allocPrintSentinel(arena,
        \\local link = "{s}"
        \\for _, path in ipairs({{ "/proc/self/mem", link }}) do
        \\  for _, mode in ipairs({{ "r+", "r", "w" }}) do
        \\    local f, why = io.open(path, mode)
        \\    assert(f == nil and why:find("not a regular file"), tostring(why))
        \\  end
        \\  local lok, lwhy = pcall(loadfile, path)
        \\  assert(not lok and tostring(lwhy):find("not a regular file"), tostring(lwhy))
        \\  local ok, derr = pcall(dofile, path)
        \\  assert(not ok and tostring(derr):find("not a regular file"), tostring(derr))
        \\end
        \\assert(io.open("/proc/self/status", "r")):close()
    , .{link}, 0);
    if (runCode(L, arena, code)) |message| {
        std.debug.print("{s}\n", .{message});
        return error.TestUnexpectedResult;
    }
}

test "extensions open files close-on-exec, and only so many at once" {
    const inheritable_before = inheritableFds();
    var budget: Budget = .{ .bytes_max = 8 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);
    try testing.expectEqual(inheritable_before, inheritableFds());
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fill =
        \\files = {}
        \\for i = 1, 64 do files[i] = assert(io.open("/dev/null")) end
        \\local extra, why = io.open("/dev/null")
        \\assert(extra == nil and why:find("too many files"))
        \\assert(io.tmpfile() == nil)
    ;
    try testing.expect(runCode(L, arena, fill) == null);
    try testing.expectEqual(@as(u32, open_files_max), budget.open_files);
    // None of them reaches a program lumen.exec starts.
    try testing.expectEqual(inheritable_before, inheritableFds());
    const release =
        \\files[1]:close(); io.close(files[2]); files[3] = nil
        \\collectgarbage()
        \\local again = assert(io.open("/dev/null")); again:close()
        \\for i = 4, 64 do files[i]:close() end
        \\files = nil
        \\local n = 0 for _ in io.lines("/proc/self/status") do n = n + 1 end
        \\assert(n > 0)
        \\for line in io.lines("/proc/self/status") do break end
    ;
    try testing.expect(runCode(L, arena, release) == null);
    _ = c.lua_gc(L, c.LUA_GCCOLLECT, @as(c_int, 0));
    // Closed, collected, or read to their end: every slot came back.
    try testing.expectEqual(@as(u32, 0), budget.open_files);

    // io.tmpfile opens atomically close-on-exec, is usable for R/W, and is counted.
    const tmp_check =
        \\local f = assert(io.tmpfile())
        \\assert(f:write("tmp-ok"))
        \\assert(f:seek("set", 0))
        \\assert(f:read("*a") == "tmp-ok")
        \\tmp_held = f
    ;
    try testing.expect(runCode(L, arena, tmp_check) == null);
    try testing.expectEqual(@as(u32, 1), budget.open_files);
    try testing.expectEqual(inheritable_before, inheritableFds());
    try testing.expect(runCode(L, arena, "tmp_held:close(); tmp_held = nil") == null);
    try testing.expectEqual(@as(u32, 0), budget.open_files);
}

test "a cancelled state stops at once, and long errors are cut" {
    var budget: Budget = .{ .bytes_max = 8 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel: std.atomic.Value(bool) = .init(true);
    budget.cancel = &cancel;
    const start_ns = os.monotonicNs();
    const stopped = runCode(L, arena, "while true do end") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, stopped, "timed out") != null);
    try testing.expect(os.monotonicNs() - start_ns < std.time.ns_per_s);
    cancel.store(false, .release);
    const long = runCode(
        L,
        arena,
        "error(('x'):rep(1000000))",
    ) orelse return error.TestUnexpectedResult;
    try testing.expect(long.len <= error_message_bytes_max);
}

test "a runaway loop stops at its deadline" {
    var budget: Budget = .{ .bytes_max = 8 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    budget.deadline_ns = os.monotonicNs() + 50 * std.time.ns_per_ms;
    const start_ns = os.monotonicNs();
    const message = runCode(L, arena_state.allocator(), "while true do end").?;
    try testing.expect(std.mem.find(u8, message, "timed out") != null);
    try testing.expect(os.monotonicNs() - start_ns < 2 * std.time.ns_per_s);

    // `pcall`, `xpcall`, and coroutines cannot swallow a timeout.
    budget.deadline_ns = os.monotonicNs() + 50 * std.time.ns_per_ms;
    const pcall_msg = runCode(
        L,
        arena_state.allocator(),
        "repeat local ok = pcall(function() while true do end end) until ok",
    ).?;
    try testing.expect(std.mem.find(u8, pcall_msg, "timed out") != null);

    budget.deadline_ns = os.monotonicNs() + 50 * std.time.ns_per_ms;
    const co_msg = runCode(
        L,
        arena_state.allocator(),
        "local co = coroutine.create(function() while true do end end) repeat local ok = coroutine.resume(co) until ok",
    ).?;
    try testing.expect(std.mem.find(u8, co_msg, "timed out") != null);

    // State remains usable once deadline is restored.
    budget.deadline_ns = std.math.maxInt(u64);
    try testing.expect(runCode(
        L,
        arena_state.allocator(),
        "assert(pcall(function() return 1 end))",
    ) == null);
}

test "one costly operator per instruction stops at the deadline too" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Each instruction here compares, concatenates or scans megabytes: the
    // ~10k instructions between two hook checks took seconds to minutes.
    const runaways = [_][:0]const u8{
        "local a = ('a'):rep(8e6) local b = a:sub(1, -2) .. 'b' while true do local _ = a == b end",
        "local a = ('a'):rep(8e6) local b = a:sub(1, -2) .. 'b' while true do local _ = a < b end",
        "local a = ('a'):rep(4e6) while true do local _ = a .. a end",
        "local s = ('a'):rep(2e7) while true do s:find('b', 1, true) end",
        "local a = ('a'):rep(8e6) local b = a:sub(1, -2) .. 'b' " ++
            "coroutine.wrap(function() while true do local _ = a == b end end)()",
        "local a = ('a'):rep(8e6) local b = a:sub(1, -2) .. 'b' " ++
            "local co = coroutine.create(function() coroutine.yield() while true do local _ = a == b end end) " ++
            "coroutine.resume(co) local x = 0 for i = 1, 100 do x = x + i end coroutine.resume(co)",
        // Back in the caller after a coroutine yielded.
        "local a = ('a'):rep(8e6) local b = a:sub(1, -2) .. 'b' " ++
            "local f = coroutine.wrap(function() coroutine.yield() end) f() " ++
            "while true do local _ = a == b end",
        // A 10 MB `[...]` class walked twice per position, in C: the
        // matcher's step count alone ran for seconds between checks.
        "local p = '[' .. ('b'):rep(1e7) .. ']' ('a'):rep(1024):find(p)",
        "local p = '[^' .. ('b'):rep(1e7) .. ']*$' ('a'):rep(4096):find(p)",
        "local p = '%f[' .. ('b'):rep(1e7) .. ']' ('a'):rep(1024):find(p)",
    };
    for (runaways) |code| {
        var budget: Budget = .{ .bytes_max = 64 << 20 };
        const L = try testState(&budget);
        defer c.lua_close(L);
        budget.deadline_ns = os.monotonicNs() + 50 * std.time.ns_per_ms;
        const start_ns = os.monotonicNs();
        const message = runCode(L, arena, code) orelse return error.TestUnexpectedResult;
        const took_ns = os.monotonicNs() - start_ns;
        try testing.expect(std.mem.find(u8, message, "timed out") != null);
        try testing.expect(took_ns < 500 * std.time.ns_per_ms);
        // With time left, the same state runs again.
        budget.deadline_ns = std.math.maxInt(u64);
        try testing.expect(runCode(L, arena, "local s = ('a'):rep(10) assert(s .. s == ('a'):rep(20))") == null);
    }
}

extern "c" fn setlocale(category: c_int, locale: ?[*:0]const u8) ?[*:0]const u8;
const lc_collate = 3;

test "strings compare byte by byte whatever the user's collation" {
    var budget: Budget = .{ .bytes_max = 8 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // As GTK does at startup: the collation from the environment.
    const locales = [_][*:0]const u8{ "en_US.UTF-8", "en_US.utf8", "C.UTF-8" };
    defer _ = setlocale(lc_collate, "C");
    const found = for (locales) |locale| {
        if (setlocale(lc_collate, locale) != null) break true;
    } else false;
    if (!found) return error.SkipZigTest;
    const before = try arena.dupeSentinel(u8, std.mem.span(setlocale(lc_collate, null).?), 0);
    // en_US sorts "a" before "B"; bytes put "B" (66) first.
    try testing.expect(runCode(L, arena,
        \\assert("B" < "a" and not ("a" < "B"))
        \\local t = { "b", "A", "a", "B" }
        \\table.sort(t)
        \\assert(table.concat(t) == "ABab")
    ) == null);
    // The process's own collation is left as it was.
    try testing.expectEqualStrings(before, std.mem.span(setlocale(lc_collate, null).?));
}

test "memory is capped per state" {
    var budget: Budget = .{ .bytes_max = 4 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const message = runCode(
        L,
        arena_state.allocator(),
        "local t = {} for i = 1, 1e8 do t[i] = ('x'):rep(100) .. i end",
    ).?;
    try testing.expect(std.mem.find(u8, message, "memory") != null);
    try testing.expect(budget.used_bytes <= budget.bytes_max);
    // Still usable afterwards.
    try testing.expect(runCode(L, arena_state.allocator(), "x = 1") == null);
}

test "what the time limit cannot stop is out of reach" {
    var budget: Budget = .{ .bytes_max = 8 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A finalizer runs with the instruction hook off: none can be set.
    const finalizer = "setmetatable({}, { __gc = function() while true do end end })";
    const gc_error = runCode(L, arena, finalizer).?;
    try testing.expect(std.mem.find(u8, gc_error, "__gc is not available") != null);
    try testing.expect(runCode(L, arena, "setmetatable({}, { __gc = false })") != null);
    try testing.expect(runCode(
        L,
        arena,
        "local t = setmetatable({}, { __index = string }) assert(t.rep == string.rep)",
    ) == null);
    // Nor through the files' metatable, which every open file is marked by.
    try testing.expect(runCode(L, arena, "assert(getmetatable(io.stdout) == false)") == null);
    try testing.expect(runCode(L, arena, "io.stdout:write('')") == null);
    // The daemon's standard input reads as empty.
    try testing.expect(runCode(
        L,
        arena,
        "assert(io.stdin == nil and io.read() == nil and io.lines()() == nil)",
    ) == null);
    const dofile_error = runCode(L, arena, "dofile()").?;
    try testing.expect(std.mem.find(u8, dofile_error, "file name expected") != null);

    // A FIFO would wait for a writer forever; regular and missing files
    // behave as usual.
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [512]u8 = undefined;
    const dir_path = try os.tmpDirPath(&test_dir, &path_buffer);
    const fifo = try std.fmt.allocPrintSentinel(arena, "{s}/fifo", .{dir_path}, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(
        linux.mknodat(linux.AT.FDCWD, fifo, linux.S.IFIFO | 0o600, 0),
    ));
    const code = try std.fmt.allocPrintSentinel(arena,
        \\local fifo = "{s}"
        \\local f, err = io.open(fifo)
        \\assert(f == nil and err:find("not a regular file"), err)
        \\local fw, werr = io.open(fifo, "w")
        \\assert(fw == nil and werr:find("not a regular file"), werr)
        \\assert(not pcall(io.lines, fifo) and not pcall(io.output, fifo) and not pcall(dofile, fifo))
        \\local mf, merr, mcode = io.open(fifo .. ".missing")
        \\assert(mf == nil and mcode == 2)
        \\local w = assert(io.open(fifo .. ".txt", "w")) w:write("hi") w:close()
        \\assert(io.open(fifo .. ".txt"):read("a") == "hi")
        \\assert(io.open("/dev/null"):read("a") == "")
        \\-- Binary bytecode is refused by load, loadfile, dofile and require.
        \\local bin = string.dump(function() return 1 end)
        \\assert(load(bin) == nil)
        \\assert(load(bin, "x", "b") == nil)
        \\assert(load(bin, "x", "bt") == nil)
        \\local bf = assert(io.open(fifo .. ".luac", "wb")) bf:write(bin) bf:close()
        \\assert(loadfile(fifo .. ".luac") == nil)
        \\assert(loadfile(fifo .. ".luac", "bt") == nil)
        \\assert(not pcall(dofile, fifo .. ".luac"))
        \\package.path = fifo .. ".?"
        \\assert(not pcall(require, "luac"))
        \\-- require also refuses FIFOs.
        \\package.path = fifo
        \\local rok, rerr = pcall(require, "anything")
        \\assert(not rok and tostring(rerr):find("not a regular file"), tostring(rerr))
    , .{fifo}, 0);
    if (runCode(L, arena, code)) |message| {
        std.debug.print("{s}\n", .{message});
        return error.TestUnexpectedResult;
    }
}

test "a capped allocator holds no more than its cap" {
    var capped: Capped = .{ .child = testing.allocator, .bytes_max = 1000 };
    const allocator = capped.allocator();
    const first = try allocator.alloc(u8, 600);
    try testing.expectError(error.OutOfMemory, allocator.alloc(u8, 600));
    try testing.expect(capped.refused);
    allocator.free(first);
    try testing.expectEqual(@as(usize, 0), capped.used_bytes);
    // Growing counts too.
    var second = try allocator.alloc(u8, 900);
    try testing.expectError(error.OutOfMemory, allocator.realloc(second, 1200));
    second = try allocator.realloc(second, 1000);
    try testing.expectEqual(@as(usize, 1000), capped.used_bytes);
    allocator.free(second);
    try testing.expectEqual(@as(usize, 0), capped.used_bytes);
}

test "NaN is in no range" {
    try testing.expect(inRange(2, 2, 10));
    try testing.expect(!inRange(11, 2, 10));
    try testing.expect(!inRange(std.math.nan(f64), 2, 10));
}

test "strings are cut between characters" {
    try testing.expectEqualStrings("abc", cut("abc", 5));
    try testing.expectEqualStrings("ab", cut("abc", 2));
    // "é" is two bytes: cutting inside it drops it whole.
    try testing.expectEqualStrings("a", cut("aé", 2));
    try testing.expectEqualStrings("aé", cut("aéz", 3));
}

test "pushFmt never reads uninitialized tail bytes and keeps UTF-8 valid" {
    var budget: Budget = .{ .bytes_max = 8 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);

    // 510 'a' bytes + 3-byte '€' overflows the 512-byte buffer mid-character.
    var prefix: [510]u8 = @splat('a');
    pushFmt(L, "{s}€", .{&prefix});
    const pushed = toSlice(L, -1).?;
    try testing.expectEqual(@as(usize, 510), pushed.len);
    try testing.expect(std.unicode.utf8ValidateSlice(pushed));
    pop(L, 1);

    // A number that fails to fit near the end leaves only the written prefix.
    var prefix2: [508]u8 = @splat('b');
    pushFmt(L, "{s}{d}", .{ &prefix2, @as(u64, 1234567890) });
    const pushed2 = toSlice(L, -1).?;
    try testing.expect(pushed2.len >= 508 and pushed2.len <= 512);
    try testing.expectEqualStrings(&prefix2, pushed2[0..508]);
    for (pushed2[508..]) |ch| try testing.expect(std.ascii.isDigit(ch));
    pop(L, 1);
}

test "deadline stops loops of expensive C functions (table.sort, string.rep)" {
    var budget: Budget = .{
        .bytes_max = 16 << 20,
        .deadline_ns = os.monotonicNs() + 100 * std.time.ns_per_ms,
    };
    const L = try testState(&budget);
    defer c.lua_close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const start_ns = os.monotonicNs();
    const sort_err = runCode(
        L,
        arena_state.allocator(),
        "local t = {} for i = 1, 50000 do t[i] = 50000 - i end while true do table.sort(t) end",
    ).?;
    try testing.expect(std.mem.find(u8, sort_err, "timed out") != null);
    try testing.expect(os.monotonicNs() - start_ns < std.time.ns_per_s);

    // A short list of long strings: each comparison runs over the whole
    // string, so it cannot be sorted in one C call (MYP-722).
    var long_sort_budget: Budget = .{ .bytes_max = 32 << 20 };
    const long_sort_state = try testState(&long_sort_budget);
    defer c.lua_close(long_sort_state);
    try testing.expect(runCode(
        long_sort_state,
        arena_state.allocator(),
        "long_strings = {} local s = ('a'):rep(1 << 23) for i = 1, 256 do long_strings[i] = s end",
    ) == null);
    long_sort_budget.deadline_ns = os.monotonicNs() + 50 * std.time.ns_per_ms;
    const long_start_ns = os.monotonicNs();
    const long_sort_err = runCode(
        long_sort_state,
        arena_state.allocator(),
        "table.sort(long_strings)",
    ) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, long_sort_err, "timed out") != null);
    try testing.expect(os.monotonicNs() - long_start_ns < 500 * std.time.ns_per_ms);

    var rep_budget: Budget = .{
        .bytes_max = 16 << 20,
        .deadline_ns = os.monotonicNs() + 100 * std.time.ns_per_ms,
    };
    const L2 = try testState(&rep_budget);
    defer c.lua_close(L2);
    const rep_start_ns = os.monotonicNs();
    const rep_err = runCode(
        L2,
        arena_state.allocator(),
        "while true do local _ = string.rep('x', 1 << 20) end",
    ).?;
    try testing.expect(std.mem.find(u8, rep_err, "timed out") != null);
    try testing.expect(os.monotonicNs() - rep_start_ns < std.time.ns_per_s);

    // Empty string.rep with huge count returns "" immediately without timing out.
    var empty_rep_budget: Budget = .{
        .bytes_max = 16 << 20,
        .deadline_ns = os.monotonicNs() + 100 * std.time.ns_per_ms,
    };
    const L3 = try testState(&empty_rep_budget);
    defer c.lua_close(L3);
    try testing.expect(runCode(
        L3,
        arena_state.allocator(),
        "assert(string.rep('', math.maxinteger) == '' and (''):rep(math.maxinteger, '') == '')",
    ) == null);
    // Normal table.insert / table.remove / table.sort behavior still works.
    try testing.expect(runCode(
        L3,
        arena_state.allocator(),
        \\local t = { 3, 1, 2 }
        \\table.sort(t)
        \\assert(t[1] == 1 and t[2] == 2 and t[3] == 3)
        \\table.insert(t, 2, 9)
        \\assert(t[2] == 9 and #t == 4)
        \\assert(table.remove(t, 2) == 9 and #t == 3)
        ,
    ) == null);

    // Dead timed-out coroutine must not run __close without hook on subsequent coroutine.close().
    var close_budget: Budget = .{
        .bytes_max = 16 << 20,
        .deadline_ns = os.monotonicNs() + 50 * std.time.ns_per_ms,
    };
    const L4 = try testState(&close_budget);
    defer c.lua_close(L4);
    const co_err = runCode(
        L4,
        arena_state.allocator(),
        \\co_timed = coroutine.create(function()
        \\  local g <close> = setmetatable({}, { __close = function() while true do end end })
        \\  while true do end
        \\end)
        \\coroutine.resume(co_timed)
        ,
    ).?;
    try testing.expect(std.mem.find(u8, co_err, "timed out") != null);

    close_budget.deadline_ns = os.monotonicNs() + 100 * std.time.ns_per_ms;
    const close_start_ns = os.monotonicNs();
    try testing.expect(runCode(
        L4,
        arena_state.allocator(),
        "local ok, why = coroutine.close(co_timed) assert(not ok and why == 'timed out')",
    ) == null);
    try testing.expect(os.monotonicNs() - close_start_ns < 50 * std.time.ns_per_ms);
}

test "table.move near maxinteger and mininteger handles chunks without wraparound" {
    var budget: Budget = .{ .bytes_max = 8 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    budget.deadline_ns = os.monotonicNs() + 500 * std.time.ns_per_ms;
    const checks =
        \\-- Sparse large table near maxinteger (forward move across chunk boundaries).
        \\local src = {}
        \\local max = math.maxinteger
        \\local f = max - 9000
        \\src[f] = "first"
        \\src[max - 4500] = "mid"
        \\src[max - 1] = "last"
        \\local dst = {}
        \\table.move(src, f, max - 1, 1, dst)
        \\assert(dst[1] == "first" and dst[4501] == "mid" and dst[9000] == "last")
        \\-- Overlapping forward-in-index move near maxinteger (runs chunks high-to-low).
        \\local ov = {}
        \\ov[max - 9000] = "a"
        \\ov[max - 4096] = "b"
        \\ov[max - 1] = "c"
        \\table.move(ov, max - 9000, max - 1, max - 8999)
        \\assert(ov[max - 8999] == "a" and ov[max - 4095] == "b" and ov[max] == "c")
        \\-- Forward move near mininteger.
        \\local min = math.mininteger
        \\local msrc = {}
        \\msrc[min] = "m0"
        \\msrc[min + 5000] = "m1"
        \\msrc[min + 9000] = "m2"
        \\local mdst = {}
        \\table.move(msrc, min, min + 9000, 1, mdst)
        \\assert(mdst[1] == "m0" and mdst[5001] == "m1" and mdst[9001] == "m2")
        \\-- Overlapping high-to-low move near mininteger.
        \\local mov = {}
        \\mov[min] = "x0"
        \\mov[min + 4096] = "x1"
        \\mov[min + 9000] = "x2"
        \\table.move(mov, min, min + 9000, min + 1)
        \\assert(mov[min + 1] == "x0" and mov[min + 4097] == "x1" and mov[min + 9001] == "x2")
    ;
    if (runCode(L, arena, checks)) |msg| {
        std.debug.print("{s}\n", .{msg});
        return error.TestUnexpectedResult;
    }
}

test "deadline stops loops of remaining guarded O(N) stdlib functions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [512]u8 = undefined;
    const dir_path = try os.tmpDirPath(&test_dir, &path_buffer);
    const lua_file = try std.fmt.allocPrintSentinel(arena, "{s}/loop.lua", .{dir_path}, 0);
    try os.writeFile(lua_file, "return 1");

    const loadfile_loop = try std.fmt.allocPrintSentinel(
        arena,
        "while true do loadfile('{s}') end",
        .{lua_file},
        0,
    );

    const runaways = [_][:0]const u8{
        "local s = ('A'):rep(1e5) while true do string.lower(s) end",
        "local f = (' '):rep(1e5) while true do string.packsize(f) end",
        "local s = ('a'):rep(1e5) while true do string.format('%s', s) end",
        "local s = ('a'):rep(1e5) while true do utf8.len(s) end",
        "while true do os.date('%Y-%m-%d') end",
        "while true do load('return 1') end",
        loadfile_loop,
    };

    for (runaways) |code| {
        var budget: Budget = .{
            .bytes_max = 16 << 20,
            .deadline_ns = os.monotonicNs() + 40 * std.time.ns_per_ms,
        };
        const L = try testState(&budget);
        defer c.lua_close(L);
        const start_ns = os.monotonicNs();
        const message = runCode(L, arena, code) orelse return error.TestUnexpectedResult;
        try testing.expect(std.mem.find(u8, message, "timed out") != null);
        try testing.expect(os.monotonicNs() - start_ns < std.time.ns_per_s);
    }
}

test "loadfile supports shebang, env, atomic O_CLOEXEC, and stops infinite reads at deadline" {
    const inheritable_before = inheritableFds();
    var budget: Budget = .{ .bytes_max = 8 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [512]u8 = undefined;
    const dir_path = try os.tmpDirPath(&test_dir, &path_buffer);
    const shebang_file = try std.fmt.allocPrintSentinel(arena, "{s}/shebang.lua", .{dir_path}, 0);
    try os.writeFile(shebang_file, "#!/usr/bin/env lua\nreturn greeting .. '!'\n");

    const code = try std.fmt.allocPrintSentinel(arena,
        \\local f, err = loadfile('{s}', 't', {{ greeting = 'hello' }})
        \\assert(f and f() == 'hello!', tostring(err))
        \\local mf, merr = loadfile('{s}/missing.lua')
        \\assert(mf == nil and type(merr) == 'string')
        \\local bf, berr = loadfile('{s}', 'b')
        \\assert(bf == nil and berr:find('binary'))
    , .{ shebang_file, dir_path, shebang_file }, 0);
    if (runCode(L, arena, code)) |msg| {
        std.debug.print("{s}\n", .{msg});
        return error.TestUnexpectedResult;
    }
    try testing.expectEqual(inheritable_before, inheritableFds());

    // /dev/zero fails syntax check safely without blocking or leaking fds,
    // and repeated loadfile('/dev/zero') calls stop promptly at the deadline.
    budget.deadline_ns = os.monotonicNs() + 40 * std.time.ns_per_ms;
    const start_ns = os.monotonicNs();
    const zero_err = runCode(L, arena, "while true do loadfile('/dev/zero') end") orelse
        return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, zero_err, "timed out") != null);
    try testing.expect(os.monotonicNs() - start_ns < std.time.ns_per_s);
    try testing.expectEqual(inheritable_before, inheritableFds());
}

test "coroutine.wrap closes <close> variables immediately on error and skips on timeout" {
    var budget: Budget = .{ .bytes_max = 8 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const close_check =
        \\local closed = false
        \\local wrapped = coroutine.wrap(function()
        \\  local f <close> = assert(io.open('/dev/null'))
        \\  local g <close> = setmetatable({}, { __close = function() closed = true end })
        \\  error('inner failure')
        \\end)
        \\local ok, err = pcall(wrapped)
        \\assert(not ok and tostring(err):find('inner failure'))
        \\assert(closed == true)
    ;
    if (runCode(L, arena, close_check)) |msg| {
        std.debug.print("{s}\n", .{msg});
        return error.TestUnexpectedResult;
    }
    try testing.expectEqual(@as(u32, 0), budget.open_files);

    // If the wrapped coroutine times out, unwrap must NOT run __close with allowhook == 0.
    budget.deadline_ns = os.monotonicNs() + 40 * std.time.ns_per_ms;
    const start_ns = os.monotonicNs();
    const timeout_check =
        \\local wrapped = coroutine.wrap(function()
        \\  local g <close> = setmetatable({}, { __close = function() while true do end end })
        \\  while true do end
        \\end)
        \\wrapped()
    ;
    const msg = runCode(L, arena, timeout_check) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, msg, "timed out") != null);
    try testing.expect(os.monotonicNs() - start_ns < std.time.ns_per_s);
}

test "coroutine.wrap reports resuming a dead or running coroutine as Lua does" {
    var budget: Budget = .{ .bytes_max = 8 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const checks =
        \\local gen = coroutine.wrap(function() coroutine.yield(1) end)
        \\assert(gen() == 1)
        \\gen()
        \\local ok, err = pcall(gen)
        \\assert(not ok and type(err) == 'string', tostring(err))
        \\assert(err:find('cannot resume dead coroutine', 1, true), err)
        \\local self
        \\self = coroutine.wrap(function() return self() end)
        \\ok, err = pcall(self)
        \\assert(not ok and err:find('cannot resume non%-suspended coroutine'), tostring(err))
        \\local failing = coroutine.wrap(function() error('inner failure') end)
        \\ok, err = pcall(failing)
        \\assert(not ok and err:find('inner failure'), tostring(err))
        \\ok, err = pcall(failing)
        \\assert(not ok and err:find('cannot resume dead coroutine', 1, true), tostring(err))
        \\local tagged = coroutine.wrap(function() error({ tag = 1 }) end)
        \\ok, err = pcall(tagged)
        \\assert(not ok and type(err) == 'table' and err.tag == 1)
    ;
    if (runCode(L, arena, checks)) |msg| {
        std.debug.print("{s}\n", .{msg});
        return error.TestUnexpectedResult;
    }
    const uncaught = runCode(
        L,
        arena,
        "local g = coroutine.wrap(function() end) g() g()",
    ) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, uncaught, "cannot resume dead coroutine") != null);
}

test "nested coroutines cost one C level each, as in Lua (MYP-689)" {
    var budget: Budget = .{ .bytes_max = 8 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A recursive generator (one coroutine per level, as a tree walk) went
    // only ~98 levels deep when each resume also took a protected call.
    const checks =
        \\local function wrapped(n)
        \\  if n == 0 then return 0 end
        \\  return coroutine.wrap(function() return wrapped(n - 1) + 1 end)()
        \\end
        \\assert(wrapped(180) == 180)
        \\local function resumed(n)
        \\  if n == 0 then return 0 end
        \\  local ok, depth = coroutine.resume(coroutine.create(function()
        \\    return resumed(n - 1) + 1
        \\  end))
        \\  assert(ok, depth)
        \\  return depth
        \\end
        \\assert(resumed(180) == 180)
        \\local ok, err = pcall(wrapped, 400)
        \\assert(not ok and err:find('C stack overflow', 1, true), tostring(err))
    ;
    if (runCode(L, arena, checks)) |message| {
        std.debug.print("{s}\n", .{message});
        return error.TestUnexpectedResult;
    }
}

test "a resume refused out of memory leaves the watchdog on the caller" {
    var budget: Budget = .{ .bytes_max = 16 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Helpers = struct {
        const bytes_max = 16 << 20;
        /// No memory left, even once the garbage is collected.
        fn squeeze(state: *State) Error!c_int {
            const squeezed = budgetOf(state);
            squeezed.bytes_max = squeezed.used_bytes -| (64 << 10);
            return 0;
        }
        fn unsqueeze(state: *State) Error!c_int {
            budgetOf(state).bytes_max = bytes_max;
            return 0;
        }
        fn watchdogOnCaller(state: *State) Error!c_int {
            c.lua_pushboolean(state, @intFromBool(watchdog.getRunning() == state));
            return 1;
        }
        fn register(state: *State, _: *u8) void {
            c.lua_pushcclosure(state, wrap(squeeze), 0);
            c.lua_setglobal(state, "squeeze");
            c.lua_pushcclosure(state, wrap(unsqueeze), 0);
            c.lua_setglobal(state, "unsqueeze");
            c.lua_pushcclosure(state, wrap(watchdogOnCaller), 0);
            c.lua_setglobal(state, "watchdog_on_caller");
        }
    };
    var unused: u8 = 0;
    try testing.expect(protect(L, arena, u8, &unused, Helpers.register) == null);

    // `lua_resume` made its "dead coroutine" message outside its protected
    // call: out of memory, the raise skipped giving `running` back.
    const checks =
        \\local dead = coroutine.create(function() end)
        \\assert(coroutine.resume(dead))
        \\local other = coroutine.create(function() coroutine.yield() end)
        \\collectgarbage("collect")
        \\collectgarbage("stop")
        \\pcall(coroutine.resume, other)
        \\squeeze()
        \\local refused = pcall(coroutine.resume, dead)
        \\unsqueeze()
        \\assert(not refused, "resumed with no memory left")
        \\assert(watchdog_on_caller(), "the watchdog was left on the coroutine")
        \\local ok, err = coroutine.resume(dead)
        \\-- Not the whole message as a constant: that would intern it.
        \\assert(not ok and err == "cannot resume " .. "dead coroutine", err)
        \\collectgarbage("restart")
    ;
    if (runCode(L, arena, checks)) |message| {
        std.debug.print("{s}\n", .{message});
        return error.TestUnexpectedResult;
    }
}

test "coroutine.resume and coroutine.close answer as Lua's own" {
    var budget: Budget = .{ .bytes_max = 8 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const checks =
        \\local co = coroutine.create(function(a, b)
        \\  local c, d = coroutine.yield(a + b, 'x')
        \\  return c .. d
        \\end)
        \\local ok, sum, x = coroutine.resume(co, 1, 2)
        \\assert(ok and sum == 3 and x == 'x')
        \\local ok2, joined = coroutine.resume(co, 'p', 'q')
        \\assert(ok2 and joined == 'pq' and coroutine.status(co) == 'dead')
        \\local ok3, err = coroutine.resume(co)
        \\assert(not ok3 and err == 'cannot resume dead coroutine', err)
        \\assert(coroutine.close(co) == true)
        \\local main_ok, main_err = coroutine.resume(coroutine.running())
        \\assert(not main_ok and main_err:find('non%-suspended'), tostring(main_err))
        \\local bad_ok, bad_err = pcall(coroutine.resume, 42)
        \\assert(not bad_ok and bad_err:find("bad argument #1 to 'resume'", 1, true), bad_err)
        \\bad_ok, bad_err = pcall(coroutine.close, nil)
        \\assert(not bad_ok and bad_err:find("bad argument #1 to 'close'", 1, true), bad_err)
        \\local closed = false
        \\local held = coroutine.create(function()
        \\  local guard <close> = setmetatable({}, { __close = function() closed = true end })
        \\  coroutine.yield()
        \\end)
        \\assert(coroutine.resume(held))
        \\assert(coroutine.close(held) == true and closed and coroutine.status(held) == 'dead')
        \\local failing = coroutine.create(function()
        \\  local guard <close> = setmetatable({}, { __close = function() error('in close') end })
        \\  coroutine.yield()
        \\end)
        \\assert(coroutine.resume(failing))
        \\local closed_ok, close_err = coroutine.close(failing)
        \\assert(not closed_ok and close_err:find('in close'), tostring(close_err))
        \\local outer
        \\outer = coroutine.create(function()
        \\  local running_ok, running_err = pcall(coroutine.close, outer)
        \\  assert(not running_ok and running_err:find('cannot close a running coroutine'))
        \\  local inner = coroutine.create(function()
        \\    local normal_ok, normal_err = pcall(coroutine.close, outer)
        \\    assert(not normal_ok and normal_err:find('cannot close a normal coroutine'))
        \\  end)
        \\  assert(coroutine.resume(inner))
        \\end)
        \\assert(coroutine.resume(outer))
    ;
    if (runCode(L, arena, checks)) |message| {
        std.debug.print("{s}\n", .{message});
        return error.TestUnexpectedResult;
    }
}

test "loading a huge file stops at the deadline: loadfile and loadFile" {
    var budget: Budget = .{ .bytes_max = 8 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [512]u8 = undefined;
    const dir_path = try os.tmpDirPath(&test_dir, &path_buffer);
    const path = try std.fmt.allocPrintSentinel(arena, "{s}/huge.lua", .{dir_path}, 0);
    // A long comment over a sparse gigabyte: made at once, no memory used
    // to parse it, so only the deadline stops it.
    const make = try std.fmt.allocPrintSentinel(arena,
        \\local f = assert(io.open('{s}', 'w'))
        \\f:write('--[[') f:seek('set', 1 << 30) f:write(']] return 1') f:close()
    , .{path}, 0);
    try testing.expect(runCode(L, arena, make) == null);

    const script = try std.fmt.allocPrintSentinel(arena, "pcall(loadfile, '{s}')", .{path}, 0);
    budget.deadline_ns = os.monotonicNs() + 50 * std.time.ns_per_ms;
    var start_ns = os.monotonicNs();
    const message = runCode(L, arena, script) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, message, "timed out") != null);
    try testing.expect(os.monotonicNs() - start_ns < 500 * std.time.ns_per_ms);

    const Context = struct {
        path: [:0]const u8,
        fn run(state: *State, context: *@This()) void {
            loadFile(state, context.path);
        }
    };
    var context: Context = .{ .path = path };
    budget.deadline_ns = os.monotonicNs() + 50 * std.time.ns_per_ms;
    start_ns = os.monotonicNs();
    const load_message = protect(L, arena, Context, &context, Context.run) orelse
        return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, load_message, "timed out") != null);
    try testing.expect(os.monotonicNs() - start_ns < 500 * std.time.ns_per_ms);
    budget.deadline_ns = std.math.maxInt(u64);
    try testing.expectEqual(@as(u32, 0), budget.open_files);
}

test "coroutine resume error restores watchdog.running and coroutine.close obeys watchdog" {
    var budget: Budget = .{ .bytes_max = 16 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Force an error during coroutine.resume under a tight memory cap, collect the
    // coroutine, and confirm the watchdog still targets the caller state `L`.
    const setup_code =
        \\co_err_test = coroutine.create(function()
        \\  local t = {}
        \\  for i = 1, 50000 do t[i] = i end
        \\  return table.unpack(t)
        \\end)
    ;
    try testing.expect(runCode(L, arena, setup_code) == null);
    budget.bytes_max = budget.used_bytes + 4096;
    try testing.expect(runCode(
        L,
        arena,
        "pcall(coroutine.resume, co_err_test) co_err_test = nil collectgarbage()",
    ) == null);
    budget.bytes_max = 16 << 20;
    try testing.expectEqual(@as(?*State, null), watchdog.getRunning());

    budget.deadline_ns = os.monotonicNs() + 40 * std.time.ns_per_ms;
    var start_ns = os.monotonicNs();
    const loop_msg = runCode(
        L,
        arena,
        "local a = ('a'):rep(1 << 20) local b = ('a'):rep(1 << 20) while true do local _ = (a == b) end",
    ) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, loop_msg, "timed out") != null);
    try testing.expect(os.monotonicNs() - start_ns < 500 * std.time.ns_per_ms);

    // coroutine.close() running an expensive __close metamethod must be interrupted
    // by the watchdog on the coroutine thread and marked timed out.
    var close_budget: Budget = .{ .bytes_max = 16 << 20 };
    const L2 = try testState(&close_budget);
    defer c.lua_close(L2);
    const prep_close =
        \\co_close_test = coroutine.create(function()
        \\  local a = ('x'):rep(1 << 20)
        \\  local b = ('x'):rep(1 << 20)
        \\  local g <close> = setmetatable({}, { __close = function()
        \\    while true do local _ = (a == b) end
        \\  end })
        \\  coroutine.yield()
        \\end)
        \\assert(coroutine.resume(co_close_test))
    ;
    try testing.expect(runCode(L2, arena, prep_close) == null);

    close_budget.deadline_ns = os.monotonicNs() + 40 * std.time.ns_per_ms;
    start_ns = os.monotonicNs();
    const close_msg = runCode(L2, arena, "coroutine.close(co_close_test)") orelse
        return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, close_msg, "timed out") != null);
    try testing.expect(os.monotonicNs() - start_ns < 500 * std.time.ns_per_ms);

    close_budget.deadline_ns = os.monotonicNs() + 100 * std.time.ns_per_ms;
    try testing.expect(runCode(
        L2,
        arena,
        "local ok, why = coroutine.close(co_close_test) assert(not ok and why == 'timed out')",
    ) == null);
}

test "pure-C loops in table.concat and load(reader) stop at deadline" {
    var budget: Budget = .{ .bytes_max = 16 << 20 };
    const L = try testState(&budget);
    defer c.lua_close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [512]u8 = undefined;
    const dir_path = try os.tmpDirPath(&test_dir, &path_buffer);
    const sparse_path = try std.fmt.allocPrintSentinel(arena, "{s}/sparse.lua", .{dir_path}, 0);
    const make = try std.fmt.allocPrintSentinel(arena,
        \\local f = assert(io.open('{s}', 'w'))
        \\f:write('--[[') f:seek('set', 1 << 30) f:write(']] return 1') f:close()
    , .{sparse_path}, 0);
    try testing.expect(runCode(L, arena, make) == null);

    // 1. table.concat over a huge range fed by f:lines(0) stops at the deadline.
    budget.deadline_ns = os.monotonicNs() + 40 * std.time.ns_per_ms;
    var start_ns = os.monotonicNs();
    const concat_msg = runCode(
        L,
        arena,
        \\local f = assert(io.open('/dev/zero', 'r'))
        \\local t = setmetatable({}, { __index = f:lines(0) })
        \\pcall(table.concat, t, '', 1, 1 << 30)
        ,
    ) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, concat_msg, "timed out") != null);
    try testing.expect(os.monotonicNs() - start_ns < 500 * std.time.ns_per_ms);

    // 2. load(f:lines(4096)) over a sparse 1 GiB file stops at the deadline even under pcall.
    var budget2: Budget = .{
        .bytes_max = 16 << 20,
        .deadline_ns = os.monotonicNs() + 40 * std.time.ns_per_ms,
    };
    const L2 = try testState(&budget2);
    defer c.lua_close(L2);
    const load_call = try std.fmt.allocPrintSentinel(
        arena,
        \\local f = assert(io.open('{s}', 'r'))
        \\pcall(load, f:lines(4096))
    ,
        .{sparse_path},
        0,
    );
    start_ns = os.monotonicNs();
    const load_msg = runCode(L2, arena, load_call) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, load_msg, "timed out") != null);
    try testing.expect(os.monotonicNs() - start_ns < 500 * std.time.ns_per_ms);
}

test "high-level stack and table helpers encapsulate C API operations" {
    var budget: Budget = .{ .bytes_max = 8 << 20 };
    const L = try testState(&budget);
    defer close(L);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    const Check = struct {
        fn run(state: *State, _: *@This()) void {
            createTable(state, 2, 2);
            const tbl = absIndex(state, -1);

            pushBool(state, true);
            setField(state, tbl, "flag");
            pushInteger(state, 42);
            setField(state, tbl, "count");
            pushString(state, "hello");
            pushInteger(state, 1);
            rotate(state, -2, 1);
            rawSet(state, tbl);

            std.debug.assert(getField(state, tbl, "flag") == .boolean);
            std.debug.assert(toBool(state, -1));
            pop(state, 1);

            std.debug.assert(getField(state, tbl, "count") == .number);
            std.debug.assert(toInteger(state, -1).? == 42);
            std.debug.assert(toNumber(state, -1) == 42.0);
            std.debug.assert(std.mem.eql(u8, toString(state, -1).?, "42"));
            pop(state, 1);

            std.debug.assert(rawLen(state, tbl) == 1);
            std.debug.assert(rawGetI(state, tbl, 1) == .string);
            std.debug.assert(std.mem.eql(u8, toSlice(state, -1).?, "hello"));
            pop(state, 1);

            var entries: usize = 0;
            pushNil(state);
            while (next(state, tbl)) {
                entries += 1;
                pop(state, 1);
            }
            std.debug.assert(entries == 3);
            std.debug.assert(typeOf(state, tbl) == .table);
        }
    };
    var check: Check = .{};
    try testing.expect(protect(L, arena_state.allocator(), Check, &check, Check.run) == null);
}

test "load respects deadline on quadratic or/and chains from string and reader (MYP-731)" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // String chunk with quadratic parser input must stop promptly at deadline.
    var budget1: Budget = .{
        .bytes_max = 16 << 20,
        .deadline_ns = os.monotonicNs() + 50 * std.time.ns_per_ms,
    };
    const L1 = try testState(&budget1);
    defer close(L1);
    const start_str = os.monotonicNs();
    const err_str = runCode(
        L1,
        arena,
        "local s = 'return a' .. string.rep(' or a', 120000); load(s)",
    );
    try testing.expect(err_str != null);
    try testing.expect(os.monotonicNs() - start_str < 2 * std.time.ns_per_s);

    // Reader returning one huge chunk must also be sliced and stop promptly.
    var budget2: Budget = .{
        .bytes_max = 16 << 20,
        .deadline_ns = os.monotonicNs() + 50 * std.time.ns_per_ms,
    };
    const L2 = try testState(&budget2);
    defer close(L2);
    const start_fn = os.monotonicNs();
    const err_fn = runCode(
        L2,
        arena,
        "local done = false; local s = 'return a' .. string.rep(' or a', 120000); " ++
            "load(function() if done then return nil end done = true return s end)",
    );
    try testing.expect(err_fn != null);
    try testing.expect(os.monotonicNs() - start_fn < 2 * std.time.ns_per_s);
}

test "ephemeron (__mode = 'k') chain finishes GC in bounded time and collects normal weak keys (MYP-763)" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var budget: Budget = .{
        .bytes_max = 32 << 20,
        .deadline_ns = os.monotonicNs() + 4 * std.time.ns_per_s,
    };
    const L = try testState(&budget);
    defer close(L);

    // Normal weak-key table still collects unreachable entries.
    const normal_err = runCode(L, arena,
        \\local w = setmetatable({}, { __mode = "k" })
        \\do local k = {}; w[k] = { 1, 2, 3 } end
        \\collectgarbage("collect")
        \\assert(next(w) == nil, "weak key was not collected")
    );
    try testing.expect(normal_err == null);

    // Pathological 32k weak-key chain must finish GC quickly instead of quadratic stall.
    const start_ns = os.monotonicNs();
    const chain_err = runCode(L, arena,
        \\local n = 32000
        \\local w = setmetatable({}, { __mode = "k" })
        \\local first = {}
        \\local prev = first
        \\for i = 1, n do
        \\  local cur = {}
        \\  w[prev] = cur
        \\  prev = cur
        \\end
        \\collectgarbage("collect")
        \\assert(w[first] ~= nil)
    );
    try testing.expect(chain_err == null);
    try testing.expect(os.monotonicNs() - start_ns < 2 * std.time.ns_per_s);
}
