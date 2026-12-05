//! The `lumen` module extensions see (`local lumen = require("lumen")`).
//! EXTENSIONS.md documents it; keep the two in step.

const std = @import("std");
const lua = @import("luart").lua;
const Host = @import("Host.zig");
const Extension = @import("Extension.zig");
const registry_mod = @import("registry.zig");
const Load = @import("Load.zig");
const rows = @import("rows.zig");
const json = @import("luart").json;
const proc = @import("../sys/proc.zig");
const themes = @import("../ui/themes.zig");
const os = @import("os");
const child = os.child;
const glib = @import("glib");
const Settings = @import("../settings.zig").Settings;
const layout_mod = @import("../layout.zig");

const log = std.log.scoped(.ext);
const assert = std.debug.assert;

/// The most words a program's argv takes in `lumen.exec`.
pub const argv_max = 64;
/// `lumen.action.exec` runs through `proc.spawn`, which caps argv at `proc.argv_max`.
pub const action_argv_max = proc.argv_max;
/// Per-extension rate limit for `lumen.notify`.
const notify_per_second_max = 10;
/// Upper bounds on per-load declarations to prevent registry arena exhaustion.
const themes_max = 128;
const keymaps_max = 256;
const icons_max = 512;
const api_text_bytes_max = 256;
/// The longest `timeout` lumen.exec takes; a longer one is cut to it.
const exec_timeout_s_max = 3600;
/// A theme colour as written in Lua: "#" and six hex digits.
const color_hex_example = "#rrggbb";
/// A layout's prompt or placeholder: a few words in the search bar.
const layout_text_bytes_max = 64;
/// The longest key name GDK knows is shorter.
const key_name_bytes_max = 31;
/// One `print` or `lumen.log` line; longer output is cut, as a log line is
/// not a dump.
const log_line_bytes_max = 2048;

/// The extension whose state `L` is: its budget is the state's allocator
/// data, and a field of the extension.
fn extensionOf(L: *lua.State) *Extension {
    return @fieldParentPtr("budget", lua.budgetOf(L));
}

/// Who may change Lumen itself while a file loads: init.lua always, a
/// style (styles/<name>/init.lua) for its look, no other extension.
const Configurer = enum { init_lua, init_lua_or_style };

/// `loadOf`, for a function only `who` may call: an installed extension
/// set settings and keys that Settings then showed as "Set in init.lua".
fn loadOfConfig(L: *lua.State, function_name: []const u8, who: Configurer) lua.Error!*Load {
    const load = try loadOf(L, function_name);
    const id = extensionOf(L).id;
    if (std.mem.eql(u8, id, registry_mod.config_extension_id)) return load;
    const style = std.mem.eql(u8, id, registry_mod.style_extension_id);
    if (style and who == .init_lua_or_style) return load;
    return lua.fail(L, "{s} works only in init.lua{s}", .{
        function_name,
        if (who == .init_lua_or_style) " or a style" else "",
    });
}

/// The file being loaded, or an error for a function only a file being
/// loaded may call (`function_name` names it).
fn loadOf(L: *lua.State, function_name: []const u8) lua.Error!*Load {
    const format = "{s} works only while a file loads";
    return extensionOf(L).load orelse lua.fail(L, format, .{function_name});
}

/// Sets up `lumen` (also a global), `require` for the extension's own
/// modules, and `print` (to Lumen's log). Inside `protect`; leaves the
/// stack as it found it.
pub fn install(L: *lua.State, extension: *Extension) void {
    const mark: lua.StackMark = .init(L);
    defer mark.expectPushed(L, 0);
    setRequirePath(L, extension.folder);

    lua.createTable(L, 0, 16);
    const lumen = lua.absIndex(L, -1);
    lua.setFuncs(L, &.{
        .{ "exec", lumenExec },
        .{ "notify", notify },
        .{ "log", lumenLog },
        .{ "theme", theme },
        .{ "keymap", keymap },
        .{ "set", set },
        .{ "layout", layout },
        .{ "icons", icons },
    });
    setStringField(L, lumen, "data_dir", extension.data);
    setStringField(L, lumen, "dir", extension.folder);
    setStringField(L, lumen, "id", extension.id);

    lua.createTable(L, 0, 4);
    lua.setFuncs(L, &.{
        .{ "open", actionOpen },
        .{ "copy", actionCopy },
        .{ "paste", actionPaste },
        .{ "exec", actionExec },
    });
    lua.setField(L, lumen, "action");

    lua.createTable(L, 0, 2);
    lua.setFuncs(L, &.{ .{ "decode", jsonDecode }, .{ "encode", jsonEncode } });
    lua.setField(L, lumen, "json");

    // require("lumen") finds the same table as the global.
    _ = lua.getGlobal(L, "package");
    _ = lua.getField(L, -1, "loaded");
    lua.pushValue(L, lumen);
    lua.setField(L, -2, "lumen");
    lua.setTop(L, lumen);
    lua.setGlobal(L, "lumen");

    lua.pushFn(L, lumenLog);
    lua.setGlobal(L, "print");

    runPrelude(L);
}

/// require("x") finds x.lua and x/init.lua in the extension's folder.
fn setRequirePath(L: *lua.State, folder: [:0]const u8) void {
    const mark: lua.StackMark = .init(L);
    defer mark.restore(L);
    _ = lua.getGlobal(L, "package");
    // A folder path twice, and the pattern around it.
    var path_buffer: [2 * std.Io.Dir.max_path_bytes + 32]u8 = undefined;
    const path = std.mem.printSentinel(
        &path_buffer,
        "{s}/?.lua;{s}/?/init.lua",
        .{ folder, folder },
        0,
    ) catch lua.raise(L, "extension path too long", .{});
    lua.pushString(L, path);
    lua.setField(L, -2, "path");
}

fn setStringField(L: *lua.State, table: c_int, name: [:0]const u8, value: [:0]const u8) void {
    lua.pushString(L, value);
    lua.setField(L, table, name);
}

const pref_defaults_registry_key = "lumen_pref_defaults";

/// Runs `prelude` with the `lumen` table and the native `writeStorage` helper.
fn runPrelude(L: *lua.State) void {
    lua.loadText(L, prelude, "=lumen");
    _ = lua.getGlobal(L, "lumen");
    lua.pushFn(L, writeStorage);
    lua.call(L, 2, 2);
    lua.setField(L, lua.registry_index, pref_kinds_registry_key);
    lua.setField(L, lua.registry_index, pref_defaults_registry_key);
}

const pref_kinds_registry_key = "lumen_pref_kinds";

/// Syncs parsed preference defaults and kinds from Zig into `lumen.preferences`
/// so extensions returning plain tables (without calling `lumen.extension`)
/// also observe typed values in command callbacks (MYP-758).
pub fn setPreferenceDefaults(L: *lua.State, preferences: []const registry_mod.Preference) void {
    const mark: lua.StackMark = .init(L);
    defer mark.restore(L);
    if (lua.getField(L, lua.registry_index, pref_defaults_registry_key) != .table) {
        return;
    }
    const defaults_table = lua.absIndex(L, -1);
    const has_kinds = lua.getField(L, lua.registry_index, pref_kinds_registry_key) == .table;
    const kinds_table = lua.absIndex(L, -1);
    for (preferences) |pref| {
        if (pref.kind == .toggle) {
            lua.pushBool(L, std.mem.eql(u8, pref.default, "true"));
        } else {
            lua.pushString(L, pref.default);
        }
        lua.setField(L, defaults_table, pref.name);
        if (has_kinds) {
            lua.pushString(L, @tagName(pref.kind));
            lua.setField(L, kinds_table, pref.name);
        }
    }
}

/// Writes `storage.json` atomically (`0600`, `O_EXCL|O_NOFOLLOW`, `fsync` +
/// `rename`) into `extension.data`. Returns `(true)` or `(false, err)`.
fn writeStorage(L: *lua.State) lua.Error!c_int {
    const text = try lua.argString(L, 1, "lumen.storage");
    const extension = extensionOf(L);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.mem.printSentinel(&path_buffer, "{s}/storage.json", .{extension.data}, 0) catch {
        lua.pushBool(L, false);
        lua.pushString(L, "storage path too long");
        return 2;
    };
    os.writeFileAtomic(path, text) catch |err| {
        lua.pushBool(L, false);
        lua.pushFmt(L, "{t}", .{err});
        return 2;
    };
    lua.pushBool(L, true);
    return 1;
}

/// lumen.extension (it notes the preferences' defaults), lumen.preferences
/// and lumen.storage. Both files live in the extension's data folder
/// (lumen.data_dir): storage.json is the extension's, preferences.json is
/// written by Settings. A file that is there but does not read as a JSON
/// object is never written over: that would lose every value in it.
const prelude =
    \\local lumen, write_storage = ...
    \\-- The object in the file: {} when there is none yet; else nil, why, and
    \\-- whether that may pass: the file could not be read just now (no
    \\-- descriptor left, out of memory), which says nothing of what it holds.
    \\local function read_json(path)
    \\  local f, err, code = io.open(path, "r")
    \\  if not f then
    \\    if code == 2 then return {} end -- ENOENT
    \\    return nil, tostring(err), true
    \\  end
    \\  local read, text, read_err = pcall(f.read, f, "a")
    \\  f:close()
    \\  if not (read and text) then
    \\    return nil, path .. " cannot be read now: " .. tostring(read and read_err or text), true
    \\  end
    \\  if not text:find("%S") then return {} end
    \\  local ok, value = pcall(lumen.json.decode, text)
    \\  if ok then
    \\    if type(value) == "table" and #value == 0 then return value end
    \\    return nil, path .. " is not a JSON object"
    \\  end
    \\  value = tostring(value)
    \\  if value:find("out of memory", 1, true) or value:find("not enough memory", 1, true) then
    \\    return nil, path .. " cannot be read now: " .. value, true
    \\  end
    \\  return nil, path .. " is not a JSON object (" .. value .. ")"
    \\end
    \\-- Logs why a file is ignored, once per reason in a row: one that may
    \\-- pass comes back on every read until it does.
    \\local noted
    \\local function note(err)
    \\  if err ~= noted then noted = err lumen.log("ignoring " .. err) end
    \\end
    \\
    \\local defaults, kinds = {}, {}
    \\local function set_default(p)
    \\  if type(p) ~= "table" or type(p.name) ~= "string" then return end
    \\  local kind = type(p.type) == "string" and p.type or "text"
    \\  kinds[p.name] = kind
    \\  local d = p.default
    \\  if kind == "toggle" then
    \\    d = d == true
    \\  elseif d == nil then
    \\    if kind == "choice" and type(p.choices) == "table" then
    \\      local first = p.choices[1]
    \\      d = type(first) == "table" and first.value or first
    \\    end
    \\    d = d ~= nil and tostring(d) or ""
    \\  else
    \\    d = tostring(d)
    \\  end
    \\  defaults[p.name] = d
    \\end
    \\function lumen.extension(spec)
    \\  if type(spec) ~= "table" then error("lumen.extension: a table expected", 2) end
    \\  for _, p in ipairs(type(spec.preferences) == "table" and spec.preferences or {}) do
    \\    set_default(p)
    \\  end
    \\  return spec
    \\end
    \\
    \\local saved
    \\lumen.preferences = setmetatable({}, {
    \\  __index = function(_, name)
    \\    if not saved then
    \\      local values, err, passing = read_json(lumen.data_dir .. "/preferences.json")
    \\      if not values then note(err) end
    \\      -- What may pass is read again next time.
    \\      if values or not passing then saved = values or {} end
    \\    end
    \\    local v = saved and saved[name]
    \\    local kind = kinds[name]
    \\    if kind == "toggle" then
    \\      if type(v) == "boolean" then return v end
    \\      if type(v) == "string" then return v == "true" end
    \\      return defaults[name]
    \\    elseif kind ~= nil then
    \\      if type(v) == "string" then return v end
    \\      if type(v) == "boolean" then return v and "true" or "false" end
    \\      return defaults[name]
    \\    end
    \\    if v == nil then v = defaults[name] end
    \\    return v
    \\  end,
    \\  __newindex = function() error("lumen.preferences is read-only: change them in Settings", 2) end,
    \\})
    \\
    \\local storage, data, unreadable = {}, nil, nil
    \\-- The values in storage.json, and why it must not be written over when
    \\-- it could not be read: kept until a reload, unless that may pass.
    \\local function load()
    \\  if not data then
    \\    local values, err, passing = read_json(lumen.data_dir .. "/storage.json")
    \\    if not values then
    \\      note(err)
    \\      if passing then return {}, err end
    \\      unreadable = err
    \\    end
    \\    data = values or {}
    \\  end
    \\  return data, unreadable
    \\end
    \\-- Sets the key and writes the file; when either fails, nothing changes.
    \\local function save(key, value)
    \\  local d, why = load()
    \\  if why then error("lumen.storage: " .. why .. "; not overwritten", 3) end
    \\  local old = d[key]
    \\  -- Dropped meanwhile: a timeout raises through pcall, past the line that
    \\  -- puts the old value back, and the next call then reads the file.
    \\  data = nil
    \\  d[key] = value
    \\  local encoded, text = pcall(lumen.json.encode, d)
    \\  local done, err = false, text
    \\  if encoded then done, err = write_storage(text) end
    \\  if not done then d[key] = old end
    \\  data = d
    \\  if not done then error("lumen.storage: " .. tostring(err), 3) end
    \\end
    \\local function check(key)
    \\  if type(key) ~= "string" then error("lumen.storage: keys are strings, not " .. type(key), 3) end
    \\end
    \\local clone_depth_max = 32
    \\local clone_nodes_max = 10000
    \\local function clone(v, seen, depth, budget)
    \\  if type(v) ~= "table" then return v end
    \\  if seen[v] then error("lumen.storage: cyclic table", 0) end
    \\  if depth >= clone_depth_max then error("lumen.storage: table nested too deep", 0) end
    \\  budget.n = budget.n + 1
    \\  if budget.n > clone_nodes_max then error("lumen.storage: table too large", 0) end
    \\  seen[v] = true
    \\  local out = {}
    \\  for k, item in pairs(v) do out[k] = clone(item, seen, depth + 1, budget) end
    \\  seen[v] = nil
    \\  return out
    \\end
    \\function storage.get(key) check(key) return clone((load())[key], {}, 0, { n = 0 }) end
    \\function storage.set(key, value) check(key) save(key, clone(value, {}, 0, { n = 0 })) end
    \\function storage.remove(key) check(key) save(key, nil) end
    \\-- Each value within the limits `set` took it with.
    \\function storage.all()
    \\  local out = {}
    \\  for key, value in pairs((load())) do out[key] = clone(value, {}, 0, { n = 0 }) end
    \\  return out
    \\end
    \\lumen.storage = storage
    \\return defaults, kinds
;

/// lumen.exec's arguments, checked.
const ExecArguments = struct { words_count: usize, stdin: []const u8, timeout_ns: u64 };

/// lumen.exec's arguments: the argv list (into `argv`) and the options
/// table. The strings stay on the stack, so they live until lumen.exec
/// returns: reading the options can run Lua code (an `__index`), which may
/// empty the argv table and let the collector free strings still in use.
fn execArguments(L: *lua.State, argv: *[argv_max][]const u8) lua.Error!ExecArguments {
    const words_count = lua.rawLen(L, 1);
    if (words_count == 0 or words_count > argv.len) {
        return lua.fail(L, "lumen.exec: argv needs 1 to {d} strings", .{argv.len});
    }
    if (!lua.checkStack(L, @intCast(words_count + 4))) {
        return lua.fail(L, "Lua stack overflow", .{});
    }
    // The options at 2 (nil when not given), the strings from 3 on.
    lua.setTop(L, 2);
    for (argv[0..words_count], 1..) |*word, word_number| {
        _ = lua.rawGetI(L, 1, @intCast(word_number));
        word.* = lua.toSlice(L, -1) orelse {
            const type_name = lua.typeName(L, -1);
            return lua.fail(
                L,
                "lumen.exec: argv[{d}] is a {s}, not a string",
                .{ word_number, type_name },
            );
        };
    }
    var stdin: []const u8 = "";
    var timeout_ns: u64 = std.math.maxInt(u64);
    switch (lua.typeOf(L, 2)) {
        .none, .nil => {},
        .table => {
            // Left on the stack, like argv's strings.
            if (lua.getField(L, 2, "stdin") != .nil) {
                stdin = lua.toSlice(L, -1) orelse
                    return lua.fail(L, "lumen.exec: stdin must be a string", .{});
            }
            if (lua.getField(L, 2, "timeout") != .nil) {
                const timeout_s = lua.toNumber(L, -1);
                // Written so that NaN is refused too (lua.inRange).
                if (!(timeout_s > 0)) {
                    return lua.fail(
                        L,
                        "lumen.exec: timeout must be a positive number of seconds",
                        .{},
                    );
                }
                timeout_ns = @intFromFloat(@min(timeout_s, exec_timeout_s_max) * std.time.ns_per_s);
            }
            lua.pop(L, 1);
        },
        else => return lua.fail(
            L,
            "bad argument #2 to 'lumen.exec' (table expected, got {s})",
            .{lua.typeName(L, 2)},
        ),
    }
    return .{ .words_count = words_count, .stdin = stdin, .timeout_ns = timeout_ns };
}

/// `lumen.exec(argv [, { stdin = "", timeout = seconds }])` returns
/// stdout, exit code (nil when killed) and stderr; or nil and a message
/// when it cannot run or times out.
fn lumenExec(L: *lua.State) lua.Error!c_int {
    try lua.argTable(L, 1, "lumen.exec");
    var argv: [argv_max][]const u8 = undefined;
    const arguments = try execArguments(L, &argv);

    const extension = extensionOf(L);
    if (lua.pastDeadline(L)) return lua.fail(L, "timed out", .{});
    // Never past the deadline of the call that runs it.
    const timeout_end_ns = os.monotonicNs() +| arguments.timeout_ns;
    const deadline_ns = @min(extension.budget.deadline_ns, timeout_end_ns);
    var result = child.run(extension.gpa(), extension.io(), argv[0..arguments.words_count], .{
        .stdin = .{ .bytes = arguments.stdin },
        .deadline_ns = deadline_ns,
        .at_cap = .kill,
        .cancel = &extension.host.stop,
    }) catch |err| {
        const why = switch (err) {
            error.FileNotFound => "not found",
            error.AccessDenied => "permission denied",
            else => @errorName(err),
        };
        lua.pushNil(L);
        lua.pushFmt(L, "lumen.exec: {s}: {s}", .{ argv[0], why });
        return 2;
    };
    // Freed before anything is pushed outside tryCall: a push can raise (the
    // memory cap) and a raise skips defers (lua.zig), leaking the output.
    if (result.timed_out) {
        const cancelled = result.cancelled;
        result.deinit(extension.gpa());
        if (cancelled or lua.pastDeadline(L)) {
            const budget = lua.budgetOf(L);
            budget.timed_out = true;
            lua.armTimeoutHook(L);
            return lua.fail(L, "timed out", .{});
        }
        lua.pushNil(L);
        lua.pushFmt(L, "lumen.exec: {s} timed out", .{argv[0]});
        return 2;
    }
    if (result.capped) {
        result.deinit(extension.gpa());
        lua.pushNil(L);
        lua.pushFmt(L, "lumen.exec: {s}: output past 16 MB", .{argv[0]});
        return 2;
    }
    const status = lua.tryCall(L, child.Result, &result, pushExec, 0, 3);
    result.deinit(extension.gpa());
    return switch (status) {
        .ok => 3,
        .raised => error.Raise,
        .stack_overflow => lua.fail(L, "Lua stack overflow", .{}),
    };
}

fn pushExec(L: *lua.State, result: *child.Result) void {
    lua.pushString(L, result.stdout);
    if (result.code) |code| lua.pushInteger(L, code) else lua.pushNil(L);
    lua.pushString(L, result.stderr);
}

/// `lumen.notify(title [, body])`: a desktop notification.
fn notify(L: *lua.State) lua.Error!c_int {
    const title = try lua.argString(L, 1, "lumen.notify");
    const body: [:0]const u8 = if (lua.isNoneOrNil(L, 2))
        ""
    else
        try lua.argString(L, 2, "lumen.notify");
    const extension = extensionOf(L);
    const now_ns = os.monotonicNs();
    if (now_ns -| extension.notify_window_start_ns >= std.time.ns_per_s) {
        extension.notify_window_start_ns = now_ns;
        extension.notify_window_count = 0;
    }
    if (extension.notify_window_count >= notify_per_second_max) return 0;
    extension.notify_window_count += 1;
    _ = proc.spawn(&notifyArgv(title, body));
    return 0;
}

/// notify-send parses options after the summary too: "--" first, so a body
/// like "--help" or "-i x" is text.
fn notifyArgv(title: [:0]const u8, body: [:0]const u8) [6][:0]const u8 {
    return .{ "notify-send", "-a", "Lumen", "--", title, body };
}

/// `lumen.log(...)` and `print(...)`: to Lumen's log, tagged with the
/// extension. A line longer than `log_line_bytes_max` is cut.
fn lumenLog(L: *lua.State) lua.Error!c_int {
    var line_buffer: [log_line_bytes_max]u8 = undefined;
    var line: std.Io.Writer = .fixed(&line_buffer);
    const arguments_count = lua.getTop(L);
    var argument: c_int = 1;
    var truncated = false;
    while (argument <= arguments_count and !truncated) : (argument += 1) {
        if (argument > 1 and !writeCut(&line, "\t")) {
            truncated = true;
            break;
        }
        const text = lua.toDisplayString(L, argument);
        if (!writeCut(&line, text)) truncated = true;
        lua.pop(L, 1);
    }
    log.info("[{s}] {s}", .{ extensionOf(L).id, line.buffered() });
    return 0;
}

/// Writes as much of `bytes` as `line` has room for, stopping cleanly on a
/// UTF-8 character boundary. Returns false when `bytes` was truncated.
fn writeCut(line: *std.Io.Writer, bytes: []const u8) bool {
    const fitting = lua.cut(bytes, line.unusedCapacityLen());
    // A fixed writer with room for every byte cannot fail.
    line.writeAll(fitting) catch unreachable;
    return fitting.len == bytes.len;
}

/// `lumen.theme{ id, name, dark, bg, fg, accent [, surface, ink] }`: a
/// theme for Change Theme. Colours are "#rrggbb". init.lua and the style
/// only; init.lua's replaces the style's of the same id, as `lumen.set`
/// does its settings (the style runs first so that init.lua can adjust it).
fn theme(L: *lua.State) lua.Error!c_int {
    try lua.argTable(L, 1, "lumen.theme");
    const extension = extensionOf(L);
    const load = try loadOfConfig(L, "lumen.theme", .init_lua_or_style);
    const from_style = std.mem.eql(u8, extension.id, Host.style_extension_id);
    const arena = load.arena;
    const id = lua.fieldStringMax(L, arena, 1, "id", "theme", api_text_bytes_max) orelse
        return lua.fail(L, "theme.id is missing", .{});
    if (!Host.validId(id) or std.mem.eql(u8, id, themes.auto_id)) {
        return lua.fail(L, "theme.id: use a-z, 0-9, - and _ (got \"{s}\")", .{id});
    }
    for (themes.all) |built_in| {
        if (std.mem.eql(u8, built_in.id, id)) {
            return lua.fail(L, "theme.id \"{s}\" is a built-in theme", .{id});
        }
    }
    const name = lua.fieldStringMax(L, arena, 1, "name", "theme", api_text_bytes_max) orelse
        return lua.fail(L, "theme.name is missing", .{});
    const background = try color(L, "bg", null);
    const foreground = try color(L, "fg", null);
    const new_theme: themes.Theme = .{
        .id = id,
        .name = name,
        .dark = lua.fieldBool(L, 1, "dark", true, "theme"),
        .background = background,
        .surface = try color(L, "surface", background),
        .foreground = foreground,
        .ink = try color(L, "ink", foreground),
        .accent = try color(L, "accent", null),
        .from_style = from_style,
    };
    // Only now: reading the fields above can run Lua (an `__index`) that
    // declares themes too. Only the style's theme can be the one replaced:
    // themes come from no other file, and init.lua runs after the style.
    const replaced: ?usize = for (load.themes.items, 0..) |declared, index| {
        if (!std.mem.eql(u8, declared.id, id)) continue;
        if (from_style or !declared.from_style) {
            return lua.fail(L, "two themes named \"{s}\"", .{id});
        }
        break index;
    } else null;
    if (replaced == null and load.themes.items.len >= themes_max) {
        return lua.fail(L, "lumen.theme: at most {d} themes", .{themes_max});
    }
    if (replaced) |index| {
        load.replaceTheme(index, new_theme) catch return lua.failOom(L);
    } else {
        load.themes.append(arena, new_theme) catch return lua.failOom(L);
    }
    return 0;
}

/// The theme's colour `field` (argument 1), or `default` when it has none.
fn color(
    L: *lua.State,
    field: [:0]const u8,
    default: ?u24,
) lua.Error!u24 {
    // Restored on success only: a failure's message must stay on top for
    // `wrap` to raise (a `defer` popped it, and the theme table was raised).
    const mark: lua.StackMark = .init(L);
    switch (lua.getField(L, 1, field)) {
        .nil => {
            mark.restore(L);
            if (default) |default_color| return default_color;
            return lua.fail(L, "theme.{s} is missing", .{field});
        },
        .string => {},
        else => {
            const type_name = lua.typeName(L, -1);
            return lua.fail(L, "theme.{s}: string expected, got {s}", .{ field, type_name });
        },
    }
    const text = lua.toSlice(L, -1).?;
    const parsed = parseHex(text) orelse
        return lua.fail(L, "theme.{s}: \"#rrggbb\" expected (got \"{s}\")", .{ field, text });
    mark.restore(L);
    return parsed;
}

pub fn parseHex(text: []const u8) ?u24 {
    if (text.len != color_hex_example.len or text[0] != '#') return null;
    for (text[1..]) |ch| if (!std.ascii.isHex(ch)) return null;
    return std.fmt.parseInt(u24, text[1..], 16) catch null;
}

/// `lumen.keymap("ctrl+g", "github.prs")`: a key that opens a command (or
/// a built-in view: "clipboard", "files"...) while the window shows.
fn keymap(L: *lua.State) lua.Error!c_int {
    const keys = try lua.argString(L, 1, "lumen.keymap");
    const target = try lua.argString(L, 2, "lumen.keymap");
    const extension = extensionOf(L);
    const load = try loadOfConfig(L, "lumen.keymap", .init_lua);
    if (load.keymaps.items.len >= keymaps_max) {
        return lua.fail(L, "lumen.keymap: at most {d} keymaps", .{keymaps_max});
    }
    if (keys.len > api_text_bytes_max) {
        return lua.fail(L, "lumen.keymap: keys is too long", .{});
    }
    if (target.len > api_text_bytes_max) {
        return lua.fail(L, "lumen.keymap: target is too long", .{});
    }
    const parsed = parseKeys(keys) orelse return lua.fail(
        L,
        "lumen.keymap: \"{s}\" is not a key (write it like \"ctrl+g\" or \"alt+shift+F5\")",
        .{keys},
    );
    if (!parsed.hasShortcutModifier()) {
        return lua.fail(
            L,
            "lumen.keymap: \"{s}\" needs ctrl, alt or super (plain keys type into the search)",
            .{keys},
        );
    }
    const arena = load.arena;
    load.keymaps.append(arena, .{
        .keyval = parsed.keyval,
        .modifiers = parsed.modifiers,
        .keys = arena.dupeSentinel(u8, keys, 0) catch return lua.failOom(L),
        .target = arena.dupeSentinel(u8, target, 0) catch return lua.failOom(L),
        .extension = arena.dupeSentinel(u8, extension.id, 0) catch return lua.failOom(L),
    }) catch return lua.failOom(L);
    return 0;
}

pub const Keys = glib.keys.Keys;
pub const parseKeys = glib.keys.parse;

/// `lumen.set { width = "wide", density = "compact", suggestions = false }`:
/// settings init.lua fixes (Settings shows them as set here). Keys and
/// values are those of settings.conf.
fn set(L: *lua.State) lua.Error!c_int {
    try lua.argTable(L, 1, "lumen.set");
    const extension = extensionOf(L);
    const load = try loadOfConfig(L, "lumen.set", .init_lua_or_style);
    const arena = load.arena;
    // A style's settings are defaults for when it is chosen; init.lua's fix them.
    const settings = if (std.mem.eql(u8, extension.id, Host.style_extension_id))
        &load.style_settings
    else
        &load.settings;
    // All checked before any is applied: a call that fails changes nothing.
    var checked: std.ArrayList(registry_mod.SettingOverride) = .empty;
    lua.pushNil(L);
    while (lua.next(L, 1)) {
        const key = lua.toSlice(L, -2) orelse {
            const type_name = lua.typeName(L, -2);
            return lua.fail(L, "lumen.set: keys are setting names, not {s}", .{type_name});
        };
        var number_buffer: [64]u8 = undefined;
        const value: []const u8 = switch (lua.typeOf(L, -1)) {
            .boolean => Host.toggleText(lua.toBool(L, -1)),
            .string => lua.toSlice(L, -1).?,
            .number => blk: {
                // 97.5 read as 0, and "0 is not a value" misled.
                const integer = lua.toInteger(L, -1) orelse {
                    const number = lua.toNumber(L, -1);
                    return lua.fail(
                        L,
                        "lumen.set: {s} takes a whole number, not {d}",
                        .{ key, number },
                    );
                };
                // 64 bytes hold any integer.
                break :blk std.mem.print(&number_buffer, "{d}", .{integer}) catch unreachable;
            },
            else => {
                const type_name = lua.typeName(L, -1);
                return lua.fail(L, "lumen.set: {s} cannot be a {s}", .{ key, type_name });
            },
        };
        switch (Settings.check(key, value)) {
            .ok => {},
            .unknown_key => return lua.fail(L, "lumen.set: no setting named \"{s}\"", .{key}),
            .bad_value => {
                return lua.fail(L, "lumen.set: \"{s}\" is not a value for {s}", .{ value, key });
            },
        }
        checked.append(arena, .{
            .key = arena.dupeSentinel(u8, key, 0) catch return lua.failOom(L),
            .value = arena.dupeSentinel(u8, value, 0) catch return lua.failOom(L),
        }) catch return lua.failOom(L);
        // Pops the value; `lua_next` takes the key off next.
        lua.pop(L, 1);
    }
    settings.ensureUnusedCapacity(arena, checked.items.len) catch return lua.failOom(L);
    for (checked.items) |override| {
        for (settings.items) |*entry| {
            if (std.mem.eql(u8, entry.key, override.key)) {
                entry.value = override.value;
                break;
            }
        } else settings.appendAssumeCapacity(override);
    }
    return 0;
}

/// The keys of `lumen.layout` that this file reads itself; layout.set
/// takes the others.
const LayoutKey = enum { searchbar, row, prompt, placeholder, show };

/// `lumen.layout { width = 820, panels = "single", footer = true, show = {
/// hints = false } }`: the window's structure. Several calls add up.
fn layout(L: *lua.State) lua.Error!c_int {
    try lua.argTable(L, 1, "lumen.layout");
    const load = try loadOfConfig(L, "lumen.layout", .init_lua_or_style);
    var layout_new = load.layout;
    lua.pushNil(L);
    while (lua.next(L, 1)) {
        const key = lua.toSlice(L, -2) orelse
            return lua.fail(L, "lumen.layout: keys are names ({s})", .{layout_mod.keys});
        if (std.meta.stringToEnum(LayoutKey, key)) |layout_key| switch (layout_key) {
            .searchbar => try layoutParts(L, layout_mod.BarPart, &layout_new.searchbar, key),
            .row => try layoutParts(L, layout_mod.RowPart, &layout_new.row, key),
            .prompt => layout_new.prompt = try layoutText(L, load.arena, key),
            .placeholder => layout_new.placeholder = try layoutText(L, load.arena, key),
            .show => try layoutShow(L, &layout_new.show),
        } else {
            try layoutValue(L, &layout_new, key);
        }
        // Pops the value; `lua_next` takes the key off next.
        lua.pop(L, 1);
    }
    load.layout = layout_new;
    if (std.mem.eql(u8, extensionOf(L).id, Host.config_extension_id)) {
        if (layout_new.width != null) load.user_layout.width = layout_new.width;
        if (layout_new.height != null) load.user_layout.height = layout_new.height;
        if (layout_new.position != null) load.user_layout.position = layout_new.position;
    }
    load.has_layout = true;
    return 0;
}

/// `prompt` or `placeholder` (on top of the stack), cut to
/// `layout_text_bytes_max`.
fn layoutText(L: *lua.State, arena: std.mem.Allocator, key: []const u8) lua.Error![:0]const u8 {
    const text = lua.toSlice(L, -1) orelse
        return lua.fail(L, "lumen.layout: {s} is a string", .{key});
    return arena.dupeSentinel(u8, lua.cut(text, layout_text_bytes_max), 0) catch
        lua.failOom(L);
}

/// `searchbar` or `row` (on top of the stack): the parts in order, each at
/// most once.
fn layoutParts(
    L: *lua.State,
    comptime Part: type,
    parts: *layout_mod.Parts(Part),
    key: []const u8,
) lua.Error!void {
    if (lua.typeOf(L, -1) != .table) {
        return lua.fail(L, "lumen.layout: {s} is a list of part names", .{key});
    }
    const part_names = @typeInfo(Part).@"enum".field_names;
    var names: [part_names.len][]const u8 = undefined;
    const names_count = lua.rawLen(L, -1);
    if (names_count == 0 or names_count > names.len) {
        return lua.fail(L, "lumen.layout: {s} lists 1 to {d} parts", .{ key, names.len });
    }
    for (names[0..names_count], 1..) |*name, name_number| {
        _ = lua.rawGetI(L, -1, @intCast(name_number));
        name.* = lua.toSlice(L, -1) orelse
            return lua.fail(L, "lumen.layout: {s}[{d}] is a part name", .{ key, name_number });
        lua.pop(L, 1);
    }
    const required: Part = if (Part == layout_mod.BarPart) .entry else .text;
    layout_mod.setParts(Part, parts, names[0..names_count], required) catch {
        const all = comptime partNames(Part);
        return lua.fail(
            L,
            "lumen.layout: {s} takes each of {s} at most once, {s} included",
            .{ key, all, @tagName(required) },
        );
    };
}

/// "back, icon, prompt": the names of a kind of part, for messages.
fn partNames(comptime Part: type) []const u8 {
    var all: []const u8 = "";
    for (@typeInfo(Part).@"enum".field_names, 0..) |name, index| {
        all = all ++ (if (index > 0) ", " else "") ++ name;
    }
    return all;
}

/// `show` (on top of the stack): which parts of the window show.
fn layoutShow(L: *lua.State, show: *layout_mod.Show) lua.Error!void {
    if (lua.typeOf(L, -1) != .table) {
        return lua.fail(L, "lumen.layout: show is a table of true/false", .{});
    }
    const show_table = lua.absIndex(L, -1);
    lua.pushNil(L);
    while (lua.next(L, show_table)) {
        const show_key = lua.toSlice(L, -2) orelse
            return lua.fail(L, "lumen.layout: show's keys are {s}", .{layout_mod.show_keys});
        if (lua.typeOf(L, -1) != .boolean) {
            return lua.fail(L, "lumen.layout: show.{s} is true or false", .{show_key});
        }
        const shown = lua.toBool(L, -1);
        layout_mod.setShow(show, show_key, shown) catch return lua.fail(
            L,
            "lumen.layout: show has no \"{s}\" (it has {s})",
            .{ show_key, layout_mod.show_keys },
        );
        // Pops the value; `lua_next` takes the key off next.
        lua.pop(L, 1);
    }
}

/// Any other key: a number, string or boolean setting.
fn layoutValue(L: *lua.State, layout_new: *layout_mod.Layout, key: []const u8) lua.Error!void {
    const value: layout_mod.Value = switch (lua.typeOf(L, -1)) {
        .number => .{ .number = lua.toNumber(L, -1) },
        .string => .{ .string = lua.toSlice(L, -1).? },
        .boolean => .{ .boolean = lua.toBool(L, -1) },
        else => .{},
    };
    layout_mod.set(layout_new, key, value) catch |err| return switch (err) {
        error.UnknownKey => lua.fail(
            L,
            "lumen.layout: no \"{s}\" (it has {s})",
            .{ key, layout_mod.keys },
        ),
        error.BadValue => lua.fail(
            L,
            "lumen.layout: bad value for {s} (see EXTENSIONS.md)",
            .{key},
        ),
    };
}

/// `lumen.icons { ["app:firefox"] = "~/icons/fox.svg", ["cmd:clipboard"] =
/// "📋", ["file:pdf"] = { name = "x-office-document-symbolic", color = "red" } }`:
/// icons of apps, commands and file kinds replaced. Several calls add up.
fn icons(L: *lua.State) lua.Error!c_int {
    try lua.argTable(L, 1, "lumen.icons");
    const load = try loadOfConfig(L, "lumen.icons", .init_lua);
    const arena = load.arena;
    // All checked before any is added: a call that fails changes nothing.
    var checked: std.ArrayList(registry_mod.IconOverride) = .empty;
    lua.pushNil(L);
    while (lua.next(L, 1)) {
        if (load.icons.items.len + checked.items.len >= icons_max) {
            return lua.fail(L, "lumen.icons: at most {d} overrides", .{icons_max});
        }
        const key = lua.toSlice(L, -2) orelse return lua.fail(
            L,
            "lumen.icons: keys are item keys like \"app:firefox\" or \"cmd:clipboard\"",
            .{},
        );
        if (key.len > api_text_bytes_max or std.mem.findScalar(u8, key, ':') == null) {
            return lua.fail(
                L,
                "lumen.icons: \"{s}\" is not a key (app:, cmd:, sys:, win:, script:, ext:, file:)",
                .{key},
            );
        }
        const icon = rows.parseIcon(L, arena, -1, "lumen.icons") orelse
            return lua.fail(L, "lumen.icons: no icon for {s}", .{key});
        const full_key = iconKey(arena, key) catch return lua.failOom(L);
        checked.append(arena, .{ .key = full_key, .icon = icon }) catch
            return lua.failOom(L);
        // Pops the value; `lua_next` takes the key off next.
        lua.pop(L, 1);
    }
    load.icons.appendSlice(arena, checked.items) catch return lua.failOom(L);
    return 0;
}

/// An item key as rows have it: "app:firefox" means firefox.desktop.
fn iconKey(arena: std.mem.Allocator, key: []const u8) error{OutOfMemory}![:0]const u8 {
    const is_app = std.mem.startsWith(u8, key, "app:");
    if (is_app and !std.mem.endsWith(u8, key, ".desktop")) {
        return arena.printSentinel("{s}.desktop", .{key}, 0);
    }
    return arena.dupeSentinel(u8, key, 0);
}

// lumen.action.*: tables a row's `actions` list takes.

/// `{ kind = kind, [field] = argument 1, title = argument 2 }`: what
/// `lumen.action.<kind>` returns. `field` is a list for exec, else a string.
fn actionOf(
    L: *lua.State,
    kind: [:0]const u8,
    field: [:0]const u8,
    function_name: []const u8,
) lua.Error!c_int {
    if (std.mem.eql(u8, field, "argv")) {
        try lua.argTable(L, 1, function_name);
    } else {
        _ = try lua.argString(L, 1, function_name);
    }
    const has_title = !lua.isNoneOrNil(L, 2);
    if (has_title) _ = try lua.argString(L, 2, function_name);
    lua.createTable(L, 0, 3);
    lua.pushString(L, kind);
    lua.setField(L, -2, "kind");
    lua.pushValue(L, 1);
    lua.setField(L, -2, field);
    if (has_title) {
        lua.pushValue(L, 2);
        lua.setField(L, -2, "title");
    }
    return 1;
}

fn actionOpen(L: *lua.State) lua.Error!c_int {
    return actionOf(L, "open", "target", "lumen.action.open");
}
fn actionCopy(L: *lua.State) lua.Error!c_int {
    return actionOf(L, "copy", "text", "lumen.action.copy");
}
fn actionPaste(L: *lua.State) lua.Error!c_int {
    return actionOf(L, "paste", "text", "lumen.action.paste");
}
fn actionExec(L: *lua.State) lua.Error!c_int {
    return actionOf(L, "exec", "argv", "lumen.action.exec");
}

fn jsonDecode(L: *lua.State) lua.Error!c_int {
    const text = try lua.argString(L, 1, "lumen.json.decode");
    try json.decode(L, extensionOf(L).gpa(), text);
    return 1;
}

fn jsonEncode(L: *lua.State) lua.Error!c_int {
    if (lua.typeOf(L, 1) == .none) {
        return lua.fail(L, "bad argument #1 to 'lumen.json.encode' (value expected)", .{});
    }
    try json.encode(L, extensionOf(L).gpa(), 1);
    return 1;
}

test "keys parse like ctrl+g" {
    const ctrl_g = parseKeys("ctrl+g").?;
    try std.testing.expectEqual(glib.keys.ctrl_mask, ctrl_g.modifiers);
    try std.testing.expectEqual(@as(c_uint, 'g'), ctrl_g.keyval);
    try std.testing.expectEqual(parseKeys("Ctrl+Shift+G").?.keyval, ctrl_g.keyval);
    try std.testing.expectEqual(
        glib.keys.ctrl_mask | glib.keys.shift_mask,
        parseKeys("ctrl+shift+g").?.modifiers,
    );
    try std.testing.expectEqual(glib.keys.return_key, parseKeys("alt+Return").?.keyval);
    try std.testing.expect(parseKeys("hyper+g") == null);
    try std.testing.expect(parseKeys("ctrl+nosuchkey") == null);
    try std.testing.expect(parseKeys("ctrl+") == null);
}

test "a notification's text is never read as options" {
    const argv = notifyArgv("-u critical", "--help");
    try std.testing.expectEqualStrings("--", argv[3]);
    try std.testing.expectEqualStrings("-u critical", argv[4]);
    try std.testing.expectEqualStrings("--help", argv[5]);
}

test "theme colours parse as #rrggbb" {
    try std.testing.expectEqual(@as(?u24, 0x1e1e2e), parseHex("#1e1e2e"));
    try std.testing.expectEqual(@as(?u24, 0xFFAA00), parseHex("#FFAA00"));
    try std.testing.expectEqual(@as(?u24, null), parseHex("1e1e2e"));
    try std.testing.expectEqual(@as(?u24, null), parseHex("#12345"));
    try std.testing.expectEqual(@as(?u24, null), parseHex("#zzzzzz"));
    try std.testing.expectEqual(@as(?u24, null), parseHex("#+12345"));
    try std.testing.expectEqual(@as(?u24, null), parseHex("#-00000"));
    try std.testing.expectEqual(@as(?u24, null), parseHex("#ff_ff0"));
}

/// An extension's state with `lumen` installed, its data folder `data`,
/// and no host running: only `host.gpa` is set, which `lumen.json` takes.
const TestExtension = struct {
    host: Host,
    extension: Extension,
    arena_state: std.heap.ArenaAllocator,

    fn init(test_extension: *TestExtension, data: [:0]const u8) !void {
        test_extension.host = undefined;
        test_extension.host.gpa = std.testing.allocator;
        test_extension.extension = .{
            .host = &test_extension.host,
            .id = "probe",
            .folder = data,
            .data = data,
        };
        test_extension.extension.L = lua.newState(&test_extension.extension.budget) orelse
            return error.OutOfMemory;
        test_extension.arena_state = .init(std.testing.allocator);
        const Install = struct {
            fn run(L: *lua.State, extension: *Extension) void {
                lua.openLibs(L);
                install(L, extension);
            }
        };
        const extension = &test_extension.extension;
        const arena = test_extension.arena_state.allocator();
        const failure = extension.run(arena, std.time.ns_per_s, Extension, extension, Install.run);
        if (failure) |message| {
            std.debug.print("{s}\n", .{message});
            return error.TestUnexpectedResult;
        }
    }

    fn deinit(test_extension: *TestExtension) void {
        lua.close(test_extension.extension.L);
        test_extension.arena_state.deinit();
    }

    /// Runs `code` with `budget_ns` to finish: its error, or null.
    fn run(test_extension: *TestExtension, code: [:0]const u8, budget_ns: u64) ?[:0]const u8 {
        const Code = struct {
            text: [:0]const u8,
            fn run(L: *lua.State, context: *@This()) void {
                lua.runString(L, context.text);
            }
        };
        var context: Code = .{ .text = code };
        const arena = test_extension.arena_state.allocator();
        return test_extension.extension.run(arena, budget_ns, Code, &context, Code.run);
    }

    fn expectOk(test_extension: *TestExtension, code: [:0]const u8) !void {
        if (test_extension.run(code, 10 * std.time.ns_per_s)) |message| {
            std.debug.print("{s}\n", .{message});
            return error.TestUnexpectedResult;
        }
    }
};

fn testDataDir(test_dir: *std.testing.TmpDir, buffer: []u8) ![:0]const u8 {
    const path = try os.tmpDirPath(test_dir, buffer[0 .. buffer.len - 1]);
    buffer[path.len] = 0;
    return buffer[0..path.len :0];
}

test "a file that cannot be read just now is read again, not taken as empty" {
    var test_dir = std.testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const data = try testDataDir(&test_dir, &path_buffer);
    var file_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const preferences = try std.mem.printSentinel(&file_buffer, "{s}/preferences.json", .{data}, 0);
    try os.writeFile(preferences, "{\"token\": \"secret\"}");
    const storage = try std.mem.printSentinel(&file_buffer, "{s}/storage.json", .{data}, 0);
    try os.writeFile(storage, "{\"k\": \"v\"}");

    var probe: TestExtension = undefined;
    try probe.init(data);
    defer probe.deinit();
    // Every descriptor the extension may hold is taken: neither file opens.
    try probe.expectOk(
        \\lumen.extension { preferences = { { name = "token", default = "dflt" } } }
        \\held = {}
        \\for i = 1, 64 do held[i] = assert(io.open("/dev/null")) end
        \\assert(not io.open("/dev/null"))
        \\assert(lumen.preferences.token == "dflt")
        \\assert(lumen.storage.get("k") == nil)
        \\local ok, err = pcall(lumen.storage.set, "x", 1)
        \\assert(not ok and err:find("not overwritten"), tostring(err))
        \\for _, f in ipairs(held) do f:close() end
        \\held = nil
    );
    try probe.expectOk(
        \\assert(lumen.preferences.token == "secret", tostring(lumen.preferences.token))
        \\assert(lumen.storage.get("k") == "v")
        \\lumen.storage.set("x", 1)
        \\assert(lumen.storage.all().k == "v" and lumen.storage.get("x") == 1)
    );
}

test "lumen.storage: a set cut short by the deadline leaves nothing changed" {
    var test_dir = std.testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const data = try testDataDir(&test_dir, &path_buffer);

    var probe: TestExtension = undefined;
    try probe.init(data);
    defer probe.deinit();
    try probe.expectOk(
        \\lumen.storage.set("k", "old")
        \\encode = lumen.json.encode
    );
    const message = probe.run(
        \\lumen.json.encode = function() while true do end end
        \\lumen.storage.set("k", "new")
    , 50 * std.time.ns_per_ms) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, message, "timed out") != null);
    try probe.expectOk(
        \\lumen.json.encode = encode
        \\assert(lumen.storage.get("k") == "old", tostring(lumen.storage.get("k")))
        \\assert(lumen.storage.all().k == "old")
    );
}

test "lumen.storage.all returns whatever set took" {
    var test_dir = std.testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const data = try testDataDir(&test_dir, &path_buffer);

    var probe: TestExtension = undefined;
    try probe.init(data);
    defer probe.deinit();
    try probe.expectOk(
        \\local function many(n) local t = {} for i = 1, n do t[i] = {} end return t end
        \\lumen.storage.set("a", many(4000))
        \\lumen.storage.set("b", many(4000))
        \\lumen.storage.set("c", many(4000))
        \\local deep = {}
        \\local tail = deep
        \\for _ = 1, 31 do tail.next = {} tail = tail.next end
        \\lumen.storage.set("deep", deep)
        \\local all = lumen.storage.all()
        \\assert(#all.a == 4000 and #all.b == 4000 and #all.c == 4000)
        \\local depth, t = 1, all.deep
        \\while t.next do depth = depth + 1 t = t.next end
        \\assert(depth == 32, depth)
    );
}

test "writeCut preserves UTF-8 character boundaries and keymap bounds keys length" {
    var buf: [4]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    // "ab" (2 bytes) + "€" (3 bytes) cannot fit in 4 bytes: cut leaves "ab" and signals truncation.
    try std.testing.expect(!writeCut(&w, "ab\xe2\x82\xac"));
    try std.testing.expectEqualStrings("ab", w.buffered());
    try std.testing.expect(std.unicode.utf8ValidateSlice(w.buffered()));

    var tiny_buf: [2]u8 = undefined;
    var tiny: std.Io.Writer = .fixed(&tiny_buf);
    try std.testing.expect(writeCut(&tiny, "ok"));
    try std.testing.expect(!writeCut(&tiny, "\t"));

    // lumen.keymap rejects keys exceeding api_text_bytes_max.
    const big_key: [api_text_bytes_max + 8]u8 = @splat('a');
    var script_buf: [big_key.len + 64]u8 = undefined;
    const script = try std.mem.printSentinel(
        &script_buf,
        "lumen.keymap(\"{s}\", \"files\")",
        .{big_key},
        0,
    );
    var test_dir = std.testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const data = try testDataDir(&test_dir, &path_buffer);

    var probe: TestExtension = undefined;
    try probe.init(data);
    defer probe.deinit();
    var load_state: Load = .{ .arena = probe.arena_state.allocator() };
    probe.extension.id = Host.config_extension_id;
    probe.extension.load = &load_state;
    const err_msg = probe.run(script, std.time.ns_per_s) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, err_msg, "keys is too long") != null);
}

test "lumen.preferences coerces saved JSON values to declared preference types (MYP-758)" {
    var test_dir = std.testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const data = try testDataDir(&test_dir, &path_buffer);
    try test_dir.dir.writeFile(std.testing.io, .{
        .sub_path = "preferences.json",
        .data = "{\"flag_str\":\"false\",\"flag_true\":\"true\",\"flag_num\":123,\"txt_bool\":true,\"txt_num\":99,\"choice_tbl\":{}}",
    });

    var probe: TestExtension = undefined;
    try probe.init(data);
    defer probe.deinit();
    const err = probe.run(
        \\lumen.extension {
        \\  preferences = {
        \\    { name = "flag_str", type = "toggle", default = true },
        \\    { name = "flag_true", type = "toggle", default = false },
        \\    { name = "flag_num", type = "toggle", default = true },
        \\    { name = "txt_bool", type = "text", default = "d" },
        \\    { name = "txt_num", type = "text", default = "fallback" },
        \\    { name = "choice_tbl", type = "choice", default = "a", choices = { "a", "b" } },
        \\  }
        \\}
        \\assert(lumen.preferences.flag_str == false)
        \\assert(lumen.preferences.flag_true == true)
        \\assert(lumen.preferences.flag_num == true)
        \\assert(lumen.preferences.txt_bool == "true")
        \\assert(lumen.preferences.txt_num == "fallback")
        \\assert(lumen.preferences.choice_tbl == "a")
    , std.time.ns_per_s);
    try std.testing.expect(err == null);
}
