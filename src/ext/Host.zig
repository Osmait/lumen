//! Lua extensions and init.lua, run on one worker thread.
//!
//! Files: $XDG_CONFIG_HOME/lumen/init.lua (extension id "config") and
//! $XDG_CONFIG_HOME/lumen/extensions/<id>/init.lua. Each file runs in its
//! own Lua state, so one extension cannot reach another's globals, and a
//! broken one does not stop the rest from loading.
//!
//! The UI never waits on Lua. It posts requests (reload everything, list a
//! command's items, run an action) and gets the results on the GTK main
//! loop through g_idle_add, like ContentSearch. A request made against an
//! older registry (the files were reloaded since) is answered with an
//! error, never run against the wrong command.
//!
//! This file is the host's public side and its thread: the types the
//! window receives, the requests it posts (main thread), the worker's loop
//! that takes them, and the delivery of answers to the main loop. What the
//! worker does with a request is in files of its own:
//!
//!   loading.zig    reload: each file in a new Lua state, a new registry
//!   spec.zig       what `lumen.extension { ... }` returns, read into a Load
//!   Load.zig       what a reload collects; undone for a file that fails
//!   Extension.zig  one file's Lua state, and running Lua in it
//!   requests.zig   list, root search, act and submit, run in that state
//!   api.zig        the `lumen` module the files call
//!   rows.zig       rows Lua returns, read into Items
//!   registry.zig   what the window gets from a reload
//!   stamp.zig      whether the files changed (the window asks, main thread)
//!
//! A request goes: `list` (main thread) → `post` → `run` (the worker's
//! loop) → `requests.listExecute` → `ListContext.run` (inside Lua) →
//! `deliver` → `deliverCallback` (main loop) → `Callbacks.list_callback`
//! (the UI). `act`, `submit` and `root` go the same way; `reload` runs
//! `loading.reloadExecute`.

const std = @import("std");
const glib = @import("glib");
const os = @import("os");
const core = @import("core");
const MainLoopQueue = @import("../sys/MainLoopQueue.zig").MainLoopQueue;
const rows_mod = @import("rows.zig");
const registry_mod = @import("registry.zig");
const generation_mod = @import("generation.zig");
const stamp_mod = @import("stamp.zig");
const requests = @import("requests.zig");
const loading = @import("loading.zig");
const Extension = @import("Extension.zig");
const item_mod = @import("../item.zig");
const settings_mod = @import("../settings.zig");
const Item = item_mod.Item;

const Host = @This();

const log = std.log.scoped(.ext);
const assert = std.debug.assert;

/// The most rows one list answer takes, and actions one row takes.
pub const items_max = rows_mod.items_max;
pub const actions_max = rows_mod.actions_max;
/// The most rows one command adds to the root search, so that a single
/// extension cannot push the others' rows out.
pub const root_search_items_max = 8;
/// Fields of one form.
pub const form_fields_max = 20;
/// An extension's folder name, a command's or a field's name.
pub const id_bytes_max = 40;
comptime {
    assert(root_search_items_max <= items_max);
}

gpa: std.mem.Allocator,
io: std.Io,
config_dir: [:0]const u8,
/// Where extensions keep data: <data_dir>/extensions/<id>.
data_dir: [:0]const u8,
callbacks: Callbacks,
thread: std.Thread = undefined,
/// Guards `pending` and `style`, which the main thread writes and the
/// worker reads.
lock: std.Io.Mutex = .init,
deliveries: MainLoopQueue(Answer) = undefined,
/// Bumped by every request; the worker sleeps on it (a futex).
wake_sequence: std.atomic.Value(u32) = .init(0),
stop: std.atomic.Value(bool) = .init(false),
/// Set once the worker completes at least one reloadExecute pass.
initial_registry_ready: std.atomic.Value(bool) = .init(false),
/// Set by the worker as it returns: `shutdown` joins it only then.
worker_done: std.atomic.Value(bool) = .init(false),
/// The last request number handed out. Main thread only.
request_generation_last: RequestGeneration = .none,
/// Under `lock`.
pending: requests.Pending = .{},
/// The style to load before init.lua; empty is none. Under `lock`.
style: Style = .{},

// Worker thread only.
extensions: std.ArrayList(*Extension) = .empty,
/// Where the worker finds each command of the current registry, in the
/// registry's order.
worker_commands: []requests.WorkerCommand = &.{},
registry_generation: RegistryGeneration = .none,
/// Extension ids and folders; reset on reload.
worker_arena: std.heap.ArenaAllocator,

// ------------------------------------------------------------- results

/// The registry's types live in registry.zig; they are re-exported here
/// because the window names them through Host.
pub const Mode = registry_mod.Mode;
pub const RegistryGeneration = generation_mod.RegistryGeneration;
pub const RequestGeneration = generation_mod.RequestGeneration;
pub const CommandIndex = registry_mod.CommandIndex;
pub const PreferenceIndex = registry_mod.PreferenceIndex;
pub const FieldIndex = registry_mod.FieldIndex;
pub const config_extension_id = registry_mod.config_extension_id;
pub const grid_columns_default = registry_mod.grid_columns_default;
pub const style_extension_id = registry_mod.style_extension_id;
pub const toggleText = registry_mod.toggleText;
pub const toggleIsOn = registry_mod.toggleIsOn;
pub const Command = registry_mod.Command;
pub const Keymap = registry_mod.Keymap;
pub const PreferenceKind = registry_mod.PreferenceKind;
pub const Preference = registry_mod.Preference;
pub const PreferenceChoice = registry_mod.PreferenceChoice;
pub const IconOverride = registry_mod.IconOverride;
pub const SettingOverride = registry_mod.SettingOverride;
pub const ExtensionInfo = registry_mod.ExtensionInfo;
pub const Problem = registry_mod.Problem;
pub const Registry = registry_mod.Registry;
pub const stamp = stamp_mod.stamp;

/// A command's rows. Owned by the receiver: `destroy`.
pub const ListResult = struct {
    generation: RequestGeneration,
    command: CommandIndex,
    query: []const u8,
    items: []Item = &.{},
    error_message: ?[:0]const u8 = null,
    arena: std.heap.ArenaAllocator,

    pub fn destroy(result: *ListResult, gpa: std.mem.Allocator) void {
        result.arena.deinit();
        gpa.destroy(result);
    }
};

/// What a run, an action or a submit asks the window to do afterwards.
pub const Outcome = enum { close, stay, refresh };

/// What a Lua action asked for. Owned by the receiver: `destroy`.
pub const ActResult = struct {
    generation: RequestGeneration,
    outcome: Outcome = .close,
    error_message: ?[:0]const u8 = null,
    arena: std.heap.ArenaAllocator,

    pub fn destroy(result: *ActResult, gpa: std.mem.Allocator) void {
        result.arena.deinit();
        gpa.destroy(result);
    }
};

/// Rows extensions give for a root search, a section per command.
/// Owned by the receiver: `destroy`.
pub const RootResult = struct {
    generation: RequestGeneration,
    query: []const u8,
    sections: []const RootSection = &.{},
    arena: std.heap.ArenaAllocator,

    pub fn destroy(result: *RootResult, gpa: std.mem.Allocator) void {
        result.arena.deinit();
        gpa.destroy(result);
    }
};

pub const RootSection = struct { command: CommandIndex, items: []Item };

/// Each request's answer is handed to its callback on the GTK main loop,
/// with `context`, and the callback owns it from then on: `reload`'s to
/// `registry_callback`, `list`'s to `list_callback`, `act`'s and `submit`'s
/// to `act_callback`, `root`'s to `root_callback`.
pub const Callbacks = struct {
    context: ?*anyopaque,
    registry_callback: *const fn (*Registry, ?*anyopaque) void,
    list_callback: *const fn (*ListResult, ?*anyopaque) void,
    act_callback: *const fn (*ActResult, ?*anyopaque) void,
    root_callback: *const fn (*RootResult, ?*anyopaque) void,
};

/// A form's values, as the UI hands them over.
pub const FormValue = struct { name: []const u8, value: []const u8, toggle: bool };

/// Whether `id` may name an extension's folder, a command or a field:
/// 1 to `id_bytes_max` of a-z, 0-9, - and _.
pub fn validId(id: []const u8) bool {
    if (id.len == 0) return false;
    if (id.len > id_bytes_max) return false;
    for (id) |character| {
        if (!isIdCharacter(character)) return false;
    }
    return true;
}

fn isIdCharacter(character: u8) bool {
    return std.ascii.isLower(character) or std.ascii.isDigit(character) or
        character == '-' or character == '_';
}

/// The ids init.lua and the style run as. An extension named so would share
/// their preferences and storage, and its themes and settings would pass
/// for theirs.
pub fn reservedId(id: []const u8) bool {
    return std.mem.eql(u8, id, config_extension_id) or std.mem.eql(u8, id, style_extension_id);
}

// ------------------------------------------------------- the main thread

pub const StartError = std.mem.Allocator.Error || std.Thread.SpawnError;

/// Starts the worker; call `reload` to load the files. `config_dir`
/// ($XDG_CONFIG_HOME/lumen) and `data_dir` ($XDG_DATA_HOME/lumen) are
/// copied.
pub fn start(
    gpa: std.mem.Allocator,
    io: std.Io,
    config_dir: []const u8,
    data_dir: []const u8,
    callbacks: Callbacks,
) StartError!*Host {
    const host = try gpa.create(Host);
    errdefer gpa.destroy(host);
    const config_dir_copy = try gpa.dupeSentinel(u8, config_dir, 0);
    errdefer gpa.free(config_dir_copy);
    const data_dir_copy = try gpa.dupeSentinel(u8, data_dir, 0);
    errdefer gpa.free(data_dir_copy);
    host.* = .{
        .gpa = gpa,
        .io = io,
        .config_dir = config_dir_copy,
        .data_dir = data_dir_copy,
        .callbacks = callbacks,
        .worker_arena = .init(gpa),
    };
    host.deliveries = .{
        .gpa = gpa,
        .io = io,
        .stop = &host.stop,
        .context = host,
        .deliver_fn = &deliverCallback,
        .destroy_fn = &destroyAnswer,
    };
    host.thread = try std.Thread.spawn(.{}, run, .{host});
    // Cosmetic: the name only shows in tools like top.
    host.thread.setName(io, "lm-ext") catch {};
    return host;
}

/// The part of `query` a list or root search request runs, and its answer
/// carries: whole UTF-8 characters, `requests.query_bytes_max` bytes at
/// most. The window compares queries cut the same way.
pub const query_bytes_max = requests.query_bytes_max;

pub fn clipQuery(query: []const u8) []const u8 {
    return query[0..core.utf8.floorBoundary(query, query_bytes_max)];
}

/// How long `shutdown` waits for the worker to return. Lua stops at its
/// deadline, but a call into C that never returns (a library of an
/// extension's own, a blocking read the sandbox missed) must not keep the
/// daemon from exiting.
const shutdown_wait_ms = 3000;
/// How often `shutdown` looks whether the worker has returned.
const shutdown_poll_ms = 10;

/// Stops and joins the worker, cancels any queued deliveries on the GTK
/// main loop, and closes every state. Main thread only. A worker still
/// running after `shutdown_wait_ms` is left behind with everything it may
/// use: the process is about to exit.
pub fn shutdown(host: *Host) void {
    host.stop.store(true, .release);
    host.wake();
    if (!host.waitWorkerDone()) {
        log.warn("the extension worker is still busy after {d} ms: not waiting", .{
            shutdown_wait_ms,
        });
        host.thread.detach();
        host.deliveries.drain();
        return;
    }
    host.thread.join();
    host.deliveries.drain();
    host.pending.destroyOperations(host.gpa);
    loading.closeAll(host);
    host.extensions.deinit(host.gpa);
    host.worker_arena.deinit();
    host.gpa.free(host.config_dir);
    host.gpa.free(host.data_dir);
    host.gpa.destroy(host);
}

/// Whether the worker returned within `shutdown_wait_ms`.
fn waitWorkerDone(host: *const Host) bool {
    var waited_ms: u64 = 0;
    while (!host.worker_done.load(.acquire)) : (waited_ms += shutdown_poll_ms) {
        if (waited_ms >= shutdown_wait_ms) return false;
        os.sleepUs(shutdown_poll_ms * std.time.us_per_ms);
    }
    return true;
}

/// Room for any name the `style` setting takes: a shorter one cut a long
/// name, whose folder then did not exist ("no such style") while the
/// window loaded its style.css by the whole name (MYP-704).
const Style = core.FixedStr(settings_mod.token_bytes_max);

/// The style loaded before init.lua from the next reload on: a folder in
/// <config>/styles, else a built-in one; empty for none. False when it was
/// that one already, or when `name` is longer than a setting can be (it
/// is not cut: that would name another folder).
pub fn setStyle(host: *Host, name: []const u8) bool {
    if (name.len > Style.capacity) {
        log.warn("style: a name of {d} bytes is longer than {d}", .{ name.len, Style.capacity });
        return false;
    }
    host.lock.lockUncancelable(host.io);
    defer host.lock.unlock(host.io);
    var next: Style = .{};
    next.set(name);
    if (host.style.eql(next.slice())) return false;
    host.style = next;
    return true;
}

/// Loads every file again; the new registry arrives through the callback.
pub fn reload(host: *Host) void {
    _ = host.post(.reload, true);
}

/// Asks for command `command`'s rows (`query` for search commands; longer
/// queries are cut). Returns the request's generation; a newer list request
/// replaces one not started yet.
pub fn list(
    host: *Host,
    registry_generation: RegistryGeneration,
    command: CommandIndex,
    query: []const u8,
) RequestGeneration {
    const request_generation = host.requestGenerationNext();
    var request: requests.ListRequest = .{
        .registry_generation = registry_generation,
        .command = command,
        .request_generation = request_generation,
        .query = .{},
    };
    request.query.set(query);
    _ = host.post(.list, request);
    return request_generation;
}

/// Calls form `command`'s submit with `values` (copied). Its answer comes
/// like an action's.
pub fn submit(
    host: *Host,
    registry_generation: RegistryGeneration,
    command: CommandIndex,
    values: []const FormValue,
) RequestGeneration {
    // The window sends one value per field of the form, and a form has at
    // most `form_fields_max`.
    assert(values.len >= 1);
    assert(values.len <= form_fields_max);
    const request_generation = host.requestGenerationNext();
    const request = requests.SubmitRequest.create(
        host.gpa,
        registry_generation,
        command,
        request_generation,
        values,
    ) catch {
        log.warn("submit: out of memory, not sent", .{});
        return .none;
    };
    if (!host.postOperation(.{ .submit = request })) {
        log.warn("submit: operation queue full, dropped", .{});
        request.destroy(host.gpa);
        return .none;
    }
    return request_generation;
}

/// Asks every command with `root` for rows for `query`; a newer root
/// request replaces one not started yet.
pub fn root(
    host: *Host,
    registry_generation: RegistryGeneration,
    query: []const u8,
) RequestGeneration {
    const request_generation = host.requestGenerationNext();
    var request: requests.RootSearchRequest = .{
        .registry_generation = registry_generation,
        .request_generation = request_generation,
        .query = .{},
    };
    request.query.set(query);
    _ = host.post(.root_search, request);
    return request_generation;
}

/// What `act` runs: a command's own `run`, or one action of a row the
/// command listed (in its list or in the root search).
pub const ActTarget = requests.ActRequest.Target;

/// Runs a Lua action of `command`; see `ActTarget`.
pub fn act(
    host: *Host,
    registry_generation: RegistryGeneration,
    command: CommandIndex,
    target: ActTarget,
) RequestGeneration {
    const request_generation = host.requestGenerationNext();
    if (!host.postOperation(.{ .act = .{
        .registry_generation = registry_generation,
        .command = command,
        .request_generation = request_generation,
        .target = target,
    } })) {
        log.warn("act: operation queue full, dropped", .{});
        return .none;
    }
    return request_generation;
}

/// The window keeps 0 for "no request pending" (`ext_act_generation`), so 0 is
/// never handed out, even after the counter wraps.
fn requestGenerationNext(host: *Host) RequestGeneration {
    host.request_generation_last = host.request_generation_last.next();
    return host.request_generation_last;
}

fn postOperation(host: *Host, op: requests.Operation) bool {
    const pushed = blk: {
        host.lock.lockUncancelable(host.io);
        defer host.lock.unlock(host.io);
        break :blk host.pending.pushOperation(op);
    };
    if (pushed) host.wake();
    return pushed;
}

/// Hands `request` to the worker as the pending request of its kind, and
/// wakes it. Returns the request it replaced (one the worker had not taken
/// yet), if any.
fn post(
    host: *Host,
    comptime kind: std.meta.FieldEnum(requests.Pending),
    request: @FieldType(requests.Pending, @tagName(kind)),
) @FieldType(requests.Pending, @tagName(kind)) {
    const replaced = blk: {
        host.lock.lockUncancelable(host.io);
        defer host.lock.unlock(host.io);
        const replaced = @field(host.pending, @tagName(kind));
        @field(host.pending, @tagName(kind)) = request;
        break :blk replaced;
    };
    host.wake();
    return replaced;
}

/// Waits up to `timeout_ms` for the initial registry load during startup and
/// takes the newest pending `.registry` delivery directly (removing its idle source).
pub fn takePendingRegistry(host: *Host, timeout_ms: u64) ?*Registry {
    const deadline_ns = os.monotonicNs() +| (timeout_ms *| std.time.ns_per_ms);
    while (!host.initial_registry_ready.load(.acquire)) {
        if (host.stop.load(.acquire)) return null;
        if (os.monotonicNs() >= deadline_ns) return null;
        os.sleepUs(5 * std.time.us_per_ms);
    }
    const isRegistry = struct {
        fn match(answer: Answer) bool {
            return answer == .registry;
        }
    }.match;
    const answer = host.deliveries.takeNewest(isRegistry) orelse return null;
    return answer.registry;
}

/// Wakes the worker: bumps the sequence it sleeps on.
fn wake(host: *Host) void {
    _ = host.wake_sequence.fetchAdd(1, .release);
    host.io.futexWake(u32, &host.wake_sequence.raw, 1);
}

// ------------------------------------------------------------ the worker

/// The worker's loop. It sleeps until a request comes, takes every pending
/// request under the lock, then runs them outside it, in this order: the
/// actions and submits, made against the registry the window shows, so
/// they run there (after a reload they were refused, and the window, given
/// the new registry first, dropped that answer unseen); then a reload, so
/// that the lists asked for against the old registry are refused; then the
/// lists, which show what the actions changed.
fn run(host: *Host) void {
    defer host.worker_done.store(true, .release);
    var wake_sequence_seen: u32 = 0;
    while (host.waitForWork(wake_sequence_seen)) |wake_sequence| {
        wake_sequence_seen = wake_sequence;
        var pending = host.pendingTake();
        if (host.stop.load(.acquire)) {
            pending.destroyOperations(host.gpa);
            break;
        }
        for (pending.operations[0..pending.operations_len], 0..) |op, index| {
            if (host.stop.load(.acquire)) {
                pending.destroyOperationsFrom(host.gpa, index);
                return;
            }
            switch (op) {
                .act => |request| requests.actExecute(host, request),
                .submit => |request| requests.submitExecute(host, request),
            }
        }
        if (host.stop.load(.acquire)) break;
        if (pending.reload) loading.reloadExecute(host);
        if (host.stop.load(.acquire)) break;
        if (pending.list) |request| requests.listExecute(host, &request);
        if (host.stop.load(.acquire)) break;
        if (pending.root_search) |request| requests.rootSearchExecute(host, &request);
    }
}

/// Sleeps until a request comes, and returns the wake sequence then; null
/// once `shutdown` asks the worker to stop.
fn waitForWork(host: *Host, wake_sequence_seen: u32) ?u32 {
    while (true) {
        if (host.stop.load(.acquire)) return null;
        const wake_sequence = host.wake_sequence.load(.acquire);
        if (host.stop.load(.acquire)) return null;
        if (wake_sequence != wake_sequence_seen) return wake_sequence;
        host.io.futexWaitUncancelable(u32, &host.wake_sequence.raw, wake_sequence_seen);
    }
}

fn pendingTake(host: *Host) requests.Pending {
    host.lock.lockUncancelable(host.io);
    defer host.lock.unlock(host.io);
    const pending = host.pending;
    host.pending = .{};
    return pending;
}

// ------------------------------------------------------------- delivery

/// An answer for the window (a Registry, ListResult, ActResult or
/// RootResult), owned by it once delivered. Null when out of memory: the
/// request then gets no answer, as if a newer one had replaced it, and the
/// log says which kind was dropped.
pub fn answerCreate(host: *Host, comptime T: type, what: []const u8, answer: T) ?*T {
    comptime assert(@hasField(T, "generation"));
    comptime assert(@hasField(T, "arena"));
    const created = host.gpa.create(T) catch {
        log.warn("{s}: out of memory, no answer", .{what});
        return null;
    };
    created.* = answer;
    return created;
}

/// An answer the worker hands to the main loop, which owns it from then on.
pub const Answer = union(enum) {
    registry: *Registry,
    list: *ListResult,
    act: *ActResult,
    root: *RootResult,
};

fn destroyAnswer(gpa: std.mem.Allocator, answer: Answer) void {
    switch (answer) {
        inline else => |result| result.destroy(gpa),
    }
}

/// Hands `answer` to its callback on the GTK main loop. Worker thread only.
pub fn deliver(host: *Host, answer: Answer) void {
    _ = host.deliveries.post(answer);
}

/// On the GTK main loop: hands the answer to its callback.
fn deliverCallback(context: *anyopaque, answer: Answer) void {
    const host: *Host = @ptrCast(@alignCast(context));
    const callbacks = host.callbacks;
    switch (answer) {
        .registry => |registry| callbacks.registry_callback(registry, callbacks.context),
        .list => |result| callbacks.list_callback(result, callbacks.context),
        .act => |result| callbacks.act_callback(result, callbacks.context),
        .root => |result| callbacks.root_callback(result, callbacks.context),
    }
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// Collects what the host delivers; the test pumps GLib's main loop.
const Probe = struct {
    registry: ?*Registry = null,
    list: ?*ListResult = null,
    act: ?*ActResult = null,
    acts_seen: usize = 0,
    act_had_error: bool = false,
    root: ?*RootResult = null,

    fn registryCallback(answer: *Registry, context: ?*anyopaque) void {
        const probe: *Probe = @ptrCast(@alignCast(context.?));
        if (probe.registry) |old| old.destroy(testing.allocator);
        probe.registry = answer;
    }
    fn listCallback(answer: *ListResult, context: ?*anyopaque) void {
        const probe: *Probe = @ptrCast(@alignCast(context.?));
        if (probe.list) |old| old.destroy(testing.allocator);
        probe.list = answer;
    }
    fn actCallback(answer: *ActResult, context: ?*anyopaque) void {
        const probe: *Probe = @ptrCast(@alignCast(context.?));
        probe.acts_seen += 1;
        if (answer.error_message != null) probe.act_had_error = true;
        if (probe.act) |old| old.destroy(testing.allocator);
        probe.act = answer;
    }
    fn rootCallback(answer: *RootResult, context: ?*anyopaque) void {
        const probe: *Probe = @ptrCast(@alignCast(context.?));
        if (probe.root) |old| old.destroy(testing.allocator);
        probe.root = answer;
    }
    fn deinit(probe: *Probe) void {
        if (probe.root) |answer| answer.destroy(testing.allocator);
        if (probe.registry) |answer| answer.destroy(testing.allocator);
        if (probe.list) |answer| answer.destroy(testing.allocator);
        if (probe.act) |answer| answer.destroy(testing.allocator);
    }
    /// Pumps the main loop until `field` is set (up to 10 s).
    fn wait(probe: *Probe, comptime field: []const u8) !void {
        const until_ns = os.monotonicNs() + 10 * std.time.ns_per_s;
        while (@field(probe, field) == null) {
            if (os.monotonicNs() > until_ns) return error.Timeout;
            // Nothing is ready: nap for 1 ms (a poll with no descriptors).
            if (!glib.loop.iterate(false)) {
                _ = std.os.linux.poll(&[0]std.os.linux.pollfd{}, 0, 1);
            }
        }
    }
    fn take(probe: *Probe, comptime field: []const u8) !@TypeOf(@field(probe, field).?) {
        try probe.wait(field);
        const answer = @field(probe, field).?;
        @field(probe, field) = null;
        return answer;
    }
};

fn writeTestFile(folder: []const u8, name: []const u8, data: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    const path = try std.mem.printSentinel(&buffer, "{s}/{s}", .{ folder, name }, 0);
    if (std.mem.findScalarLast(u8, path, '/')) |slash| try os.mkdirP(path[0..slash]);
    try os.writeFile(path, data);
}

fn testHost(probe: *Probe, folder: []const u8) !*Host {
    var data_path_buffer: [4096]u8 = undefined;
    const data = try std.mem.print(&data_path_buffer, "{s}/data", .{folder});
    return start(testing.allocator, testing.io, folder, data, .{
        .context = probe,
        .registry_callback = &Probe.registryCallback,
        .list_callback = &Probe.listCallback,
        .act_callback = &Probe.actCallback,
        .root_callback = &Probe.rootCallback,
    });
}

test "request generations skip none, which the window keeps for nothing pending" {
    var host: Host = undefined;
    host.request_generation_last = @fromBackingInt(@intCast(std.math.maxInt(u32)));
    const first: RequestGeneration = @fromBackingInt(@intCast(1));
    const second: RequestGeneration = @fromBackingInt(@intCast(2));
    try testing.expectEqual(first, host.requestGenerationNext());
    try testing.expectEqual(second, host.requestGenerationNext());
}

test {
    _ = generation_mod;
    _ = loading;
    _ = requests;
    _ = stamp_mod;
}

test "extensions load, list, search and run actions" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);
    try writeTestFile(folder, "init.lua",
        \\lumen.theme { id = "mine", name = "Mine", bg = "#101010", fg = "#f0f0f0", accent = "#ff8800" }
        \\lumen.keymap("ctrl+g", "demo.fruits")
        \\lumen.set { width = "wide", suggestions = false, opacity = 90 }
        \\lumen.layout { width = 820, panels = "single", footer = true }
        \\lumen.layout { rows = "inline", show = { icons = false } }
        \\return lumen.extension { commands = { { name = "hello", title = "Say Hello", run = function() return "stay" end } } }
    );
    try writeTestFile(folder, "extensions/demo/init.lua",
        \\local lumen = require("lumen")
        \\local util = require("util")
        \\return lumen.extension {
        \\  title = "Demo", icon = "🍎",
        \\  commands = {
        \\    { name = "fruits", title = "Fruits", detail = true, items = {
        \\        "Apple",
        \\        { title = "Banana", subtitle = "yellow", section = "Long", detail = "a long fruit",
        \\          actions = { lumen.action.copy("banana"), { title = "Eat", run = function(row) util.eaten = row.title; row.actions = nil end } } },
        \\    } },
        \\    { name = "echo", title = "Echo", search = function(q)
        \\        local out = lumen.exec({ "sh", "-c", "printf %s \"$1\"", "sh", q })
        \\        return { { title = "you typed " .. out } }
        \\    end },
        \\    { name = "eaten", title = "Eaten", items = function() return { util.eaten or "nothing" } end },
        \\    { name = "double", title = "Doubler", root = function(q)
        \\        local n = tonumber(q)
        \\        if not n then return nil end
        \\        return { { title = tostring(n * 2), actions = { { title = "Note", run = function(row) util.eaten = row.title end } } } }
        \\    end },
        \\  },
        \\}
    );
    try writeTestFile(folder, "extensions/demo/util.lua", "return {}");
    try writeTestFile(
        folder,
        "extensions/broken/init.lua",
        "return lumen.extension { commands = { { name = 'x' } } }",
    );

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    host.reload();
    try probe.wait("registry");
    const registry = probe.registry.?;

    try testing.expectEqual(@as(usize, 5), registry.commands.len);
    try testing.expectEqual(Mode.provider, registry.commands[4].mode);
    try testing.expect(registry.commands[4].answers_root_search);
    try testing.expect(!registry.commands[1].answers_root_search);
    try testing.expectEqualStrings("config.hello", registry.commands[0].id);
    try testing.expectEqual(Mode.run, registry.commands[0].mode);
    try testing.expectEqualStrings("demo.fruits", registry.commands[1].id);
    try testing.expectEqualStrings("Demo", registry.commands[1].subtitle);
    try testing.expectEqualStrings("🍎", registry.commands[1].icon.emoji);
    try testing.expect(registry.commands[1].detail);
    try testing.expectEqual(Mode.search, registry.commands[2].mode);
    try testing.expectEqual(@as(usize, 1), registry.themes.len);
    try testing.expectEqual(@as(u24, 0xff8800), registry.themes[0].accent);
    try testing.expectEqual(@as(u24, 0x101010), registry.themes[0].surface);
    try testing.expectEqual(@as(usize, 1), registry.keymaps.len);
    try testing.expectEqualStrings("demo.fruits", registry.keymaps[0].target);
    try testing.expectEqual(@as(usize, 3), registry.settings.len);
    // Several lumen.layout calls add up.
    try testing.expect(registry.has_layout);
    try testing.expectEqual(@as(?u16, 820), registry.layout.width);
    try testing.expect(registry.layout.footer);
    try testing.expect(registry.layout.panels == .single);
    try testing.expect(registry.layout.rows == .@"inline");
    try testing.expect(!registry.layout.show.icons and registry.layout.show.subtitles);
    const settings_expected = std.StaticStringMap([]const u8).initComptime(.{
        .{ "width", "wide" },
        .{ "suggestions", "false" },
        .{ "opacity", "90" },
    });
    try testing.expectEqual(settings_expected.kvs.len, registry.settings.len);
    for (registry.settings) |setting| {
        try testing.expectEqualStrings(settings_expected.get(setting.key).?, setting.value);
    }
    // The broken one is reported, the others load.
    try testing.expectEqual(@as(usize, 1), registry.problems.len);
    try testing.expectEqualStrings("broken", registry.problems[0].extension);
    try testing.expect(std.mem.find(u8, registry.problems[0].message, "title is missing") != null);

    // A list command's rows.
    const fruits_generation = host.list(registry.generation, .from(1), "");
    const fruits = try probe.take("list");
    defer fruits.destroy(testing.allocator);
    try testing.expectEqual(fruits_generation, fruits.generation);
    try testing.expect(fruits.error_message == null);
    try testing.expectEqual(@as(usize, 2), fruits.items.len);
    try testing.expectEqualStrings("Apple", fruits.items[0].title);
    try testing.expectEqualStrings(
        "Copy to Clipboard",
        fruits.items[0].action.ext_item.entries[0].label,
    );
    const banana = fruits.items[1];
    try testing.expectEqualStrings("yellow", banana.subtitle);
    try testing.expectEqualStrings("Long", banana.section);
    try testing.expectEqualStrings("a long fruit", banana.detail);
    try testing.expectEqualStrings("banana", banana.action.ext_item.actions[0].copy);
    try testing.expectEqual(item_mod.ExtAction.lua, banana.action.ext_item.actions[1]);
    try testing.expectEqualStrings("Ctrl ↵", banana.action.ext_item.entries[1].keys);

    // Its Lua action runs against that list, and changes state other
    // commands of the extension see.
    const action_generation = host.act(registry.generation, .from(1), .{ .row_action = .{
        .from_root_search = false,
        .list_generation = fruits.generation,
        .row_index = 1,
        .action_index = 1,
    } });
    const done = try probe.take("act");
    defer done.destroy(testing.allocator);
    try testing.expectEqual(action_generation, done.generation);
    try testing.expect(done.error_message == null);
    try testing.expectEqual(Outcome.close, done.outcome);
    // The action took its row's actions away: pressing it again is an
    // error, not a read of whatever `row.actions` is now.
    _ = host.act(registry.generation, .from(1), .{ .row_action = .{
        .from_root_search = false,
        .list_generation = fruits.generation,
        .row_index = 1,
        .action_index = 1,
    } });
    const again = try probe.take("act");
    defer again.destroy(testing.allocator);
    try testing.expect(std.mem.find(u8, again.error_message.?, "no actions") != null);
    _ = host.list(registry.generation, .from(3), "");
    const eaten = try probe.take("list");
    defer eaten.destroy(testing.allocator);
    try testing.expectEqualStrings("Banana", eaten.items[0].title);

    // A search command gets the query, and lumen.exec runs programs.
    _ = host.list(registry.generation, .from(2), "it's \"quoted\"");
    const echo = try probe.take("list");
    defer echo.destroy(testing.allocator);
    try testing.expect(echo.error_message == null);
    try testing.expectEqualStrings("you typed it's \"quoted\"", echo.items[0].title);

    // A query past the cap: the answer carries it cut as `clipQuery` cuts
    // it (the window compares the two), never inside a character.
    var long_query: [query_bytes_max + 100]u8 = undefined;
    @memset(&long_query, 'a');
    @memcpy(long_query[query_bytes_max - 1 ..][0..2], "é");
    _ = host.list(registry.generation, .from(2), &long_query);
    const long_echo = try probe.take("list");
    defer long_echo.destroy(testing.allocator);
    try testing.expectEqualStrings(clipQuery(&long_query), long_echo.query);
    try testing.expectEqual(@as(usize, query_bytes_max - 1), long_echo.query.len);

    // A run command's return value.
    _ = host.act(registry.generation, .from(0), .command_run);
    const hello = try probe.take("act");
    defer hello.destroy(testing.allocator);
    try testing.expectEqual(Outcome.stay, hello.outcome);

    // Root search: rows from providers, their Lua actions run there.
    const root_generation = host.root(registry.generation, "21");
    const root_answer = try probe.take("root");
    defer root_answer.destroy(testing.allocator);
    try testing.expectEqual(root_generation, root_answer.generation);
    try testing.expectEqual(@as(usize, 1), root_answer.sections.len);
    try testing.expectEqual(CommandIndex.from(4), root_answer.sections[0].command);
    const doubled = root_answer.sections[0].items[0];
    try testing.expectEqualStrings("42", doubled.title);
    try testing.expect(doubled.action.ext_item.from_root_search);
    _ = host.act(registry.generation, .from(4), .{ .row_action = .{
        .from_root_search = true,
        .list_generation = doubled.action.ext_item.list_generation,
        .row_index = 0,
        .action_index = 0,
    } });
    (try probe.take("act")).destroy(testing.allocator);
    _ = host.list(registry.generation, .from(3), "");
    const noted = try probe.take("list");
    defer noted.destroy(testing.allocator);
    try testing.expectEqualStrings("42", noted.items[0].title);
    _ = host.root(registry.generation, "not a number");
    const none = try probe.take("root");
    defer none.destroy(testing.allocator);
    try testing.expectEqual(@as(usize, 0), none.sections.len);

    // An action against a list evicted from the kept ring is refused.
    for (0..requests.kept_ring_len) |_| {
        _ = host.list(registry.generation, .from(1), "");
        (try probe.take("list")).destroy(testing.allocator);
    }
    _ = host.act(registry.generation, .from(1), .{ .row_action = .{
        .from_root_search = false,
        .list_generation = fruits.generation,
        .row_index = 1,
        .action_index = 1,
    } });
    const stale = try probe.take("act");
    defer stale.destroy(testing.allocator);
    try testing.expect(std.mem.find(u8, stale.error_message.?, "changed") != null);

    // After a reload, requests against the old registry are refused.
    host.reload();
    try probe.wait("registry");
    _ = host.list(registry.generation, .from(1), "");
    const old = try probe.take("list");
    defer old.destroy(testing.allocator);
    try testing.expectEqualStrings("Extensions were reloaded; try again", old.error_message.?);
}

test "errors in extensions come back as messages" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);
    try writeTestFile(folder, "extensions/bad/init.lua",
        \\return lumen.extension { commands = {
        \\  { name = "boom", title = "Boom", items = function() error("kaboom") end },
        \\  { name = "loop", title = "Loop", search = function() while true do end end },
        \\  { name = "badrow", title = "Bad Row", items = { { subtitle = "no title" } } },
        \\  { name = "badret", title = "Bad Return", run = function() return 42 end },
        \\} }
    );
    try writeTestFile(folder, "extensions/syntax/init.lua", "return lumen.extension {");
    try writeTestFile(folder, "extensions/Bad Name/init.lua", "return nil");
    try writeTestFile(folder, "extensions/keys/init.lua", "lumen.keymap('g', 'x.y')");
    try writeTestFile(folder, "extensions/sets/init.lua", "lumen.set { widht = 'wide' }");
    try writeTestFile(folder, "extensions/lay/init.lua", "lumen.layout { panels = 'triple' }");
    // init.lua may call them: their own errors, checked here (a failed
    // assert would be a sixth problem).
    try writeTestFile(folder, "init.lua",
        \\local function fails(f, needle, ...)
        \\  local ok, why = pcall(f, ...)
        \\  assert(not ok and why:find(needle, 1, true), why)
        \\end
        \\fails(lumen.keymap, "needs ctrl", "g", "x.y")
        \\fails(lumen.set, 'no setting named "widht"', { widht = "wide" })
        \\fails(lumen.layout, "bad value for panels", { panels = "triple" })
        \\fails(lumen.set, "opacity takes a whole number, not 97.5", { opacity = 97.5 })
    );

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    host.reload();
    try probe.wait("registry");
    const registry = probe.registry.?;
    try testing.expectEqual(@as(usize, 4), registry.commands.len);
    try testing.expectEqual(@as(usize, 5), registry.problems.len);
    try testing.expect(!registry.has_layout);
    // What each broken extension's report says; the one not listed is the
    // file with a syntax error.
    const messages_expected = std.StaticStringMap([]const u8).initComptime(.{
        .{ "Bad Name", "folder names" },
        // Lumen's settings, keys and look are init.lua's (and a style's).
        .{ "keys", "lumen.keymap works only in init.lua" },
        .{ "sets", "lumen.set works only in init.lua or a style" },
        .{ "lay", "lumen.layout works only in init.lua or a style" },
    });
    for (registry.problems) |problem_reported| {
        const message_expected = messages_expected.get(problem_reported.extension) orelse
            "unexpected symbol near <eof>";
        if (std.mem.find(u8, problem_reported.message, message_expected) == null) {
            const extension_id = problem_reported.extension;
            std.debug.print("{s}: {s}\n", .{ extension_id, problem_reported.message });
            return error.TestUnexpectedResult;
        }
    }

    _ = host.list(registry.generation, .from(0), "");
    const boom = try probe.take("list");
    defer boom.destroy(testing.allocator);
    try testing.expect(std.mem.find(u8, boom.error_message.?, "kaboom") != null);

    _ = host.list(registry.generation, .from(2), "");
    const bad_row = try probe.take("list");
    defer bad_row.destroy(testing.allocator);
    const bad_row_message = bad_row.error_message.?;
    try testing.expect(std.mem.find(u8, bad_row_message, "items[1].title is missing") != null);

    _ = host.act(registry.generation, .from(3), .command_run);
    const bad_return = try probe.take("act");
    defer bad_return.destroy(testing.allocator);
    try testing.expect(std.mem.find(u8, bad_return.error_message.?, "must return") != null);
}

test "preferences read Settings' file over their defaults; storage persists" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);
    try writeTestFile(folder, "extensions/kv/init.lua",
        \\return lumen.extension {
        \\  preferences = {
        \\    { name = "who", title = "Who", type = "text", default = "nobody" },
        \\    { name = "loud", title = "Loud", type = "toggle" },
        \\    { name = "size", title = "Size", type = "choice", choices = { "s", { value = "m", title = "Medium" } } },
        \\  },
        \\  commands = {
        \\    { name = "show", title = "Show", items = function()
        \\        local ok = pcall(function() lumen.preferences.who = "x" end)
        \\        return { lumen.preferences.who, tostring(lumen.preferences.loud), lumen.preferences.size,
        \\                 tostring(lumen.storage.get("count")), tostring(ok) }
        \\    end },
        \\    { name = "bump", title = "Bump", run = function()
        \\        lumen.storage.set("count", (lumen.storage.get("count") or 0) + 1)
        \\    end },
        \\  },
        \\}
    );
    // What Settings writes.
    try writeTestFile(folder, "data/extensions/kv/preferences.json", "{\"loud\": true}");

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    host.reload();
    try probe.wait("registry");
    const registry = probe.registry.?;
    try testing.expectEqual(@as(usize, 3), registry.preferences.len);
    try testing.expectEqual(PreferenceKind.toggle, registry.preferences[1].kind);
    try testing.expectEqualStrings("false", registry.preferences[1].default);
    try testing.expectEqualStrings("s", registry.preferences[2].default);
    try testing.expectEqualStrings("Medium", registry.preferences[2].choices[1].label);
    try testing.expect(std.mem.endsWith(
        u8,
        registry.preferences[0].file,
        "data/extensions/kv/preferences.json",
    ));

    _ = host.list(registry.generation, .from(0), "");
    const before = try probe.take("list");
    defer before.destroy(testing.allocator);
    const want = [_][]const u8{ "nobody", "true", "s", "nil", "false" };
    try testing.expect(before.error_message == null);
    for (want, before.items) |wanted, row| try testing.expectEqualStrings(wanted, row.title);

    _ = host.act(registry.generation, .from(1), .command_run);
    (try probe.take("act")).destroy(testing.allocator);
    _ = host.act(registry.generation, .from(1), .command_run);
    (try probe.take("act")).destroy(testing.allocator);
    // Storage outlives a reload (a new Lua state reads the file).
    probe.registry = null;
    defer registry.destroy(testing.allocator);
    host.reload();
    try probe.wait("registry");
    const registry_reloaded = probe.registry.?;
    _ = host.list(registry_reloaded.generation, .from(0), "");
    const after = try probe.take("list");
    defer after.destroy(testing.allocator);
    try testing.expectEqualStrings("2", after.items[3].title);
}

test "storage clone stops cycles, deep nesting and exponential DAGs; invalid theme/choice defaults fail" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);

    try writeTestFile(folder, "extensions/cycles/init.lua",
        \\local cyc = {}
        \\cyc.self = cyc
        \\local ok_cyc, err_cyc = pcall(lumen.storage.set, "c", cyc)
        \\local deep = {}
        \\local cur = deep
        \\for _ = 1, 40 do cur.next = {} cur = cur.next end
        \\local ok_deep, err_deep = pcall(lumen.storage.set, "d", deep)
        \\local dag = { x = 1 }
        \\for _ = 1, 16 do dag = { a = dag, b = dag } end
        \\local ok_dag, err_dag = pcall(lumen.storage.set, "dag", dag)
        \\return lumen.extension { commands = { { name = "res", title = "R", items = {
        \\  tostring(ok_cyc) .. ":" .. tostring(err_cyc),
        \\  tostring(ok_deep) .. ":" .. tostring(err_deep),
        \\  tostring(ok_dag) .. ":" .. tostring(err_dag),
        \\} } } }
    );
    try writeTestFile(folder, "extensions/bad_choice/init.lua",
        \\return lumen.extension {
        \\  preferences = {
        \\    { name = "pick", title = "Pick", type = "choice", choices = { "a", "b" }, default = "missing" }
        \\  },
        \\  commands = { { name = "c", title = "C", items = {} } },
        \\}
    );
    try writeTestFile(folder, "init.lua",
        \\local ok, err = pcall(lumen.theme, { id = "bad", name = "Bad", bg = string.rep("x", 10000), fg = "#ffffff", accent = "#000000" })
        \\assert(not ok and type(err) == "string" and err:find('theme.bg: "#rrggbb" expected', 1, true), tostring(err))
        \\ok, err = pcall(lumen.theme, { id = "bad", name = "Bad", bg = "#000000", fg = 7, accent = "#000000" })
        \\assert(not ok and type(err) == "string" and err:find("theme.fg: string expected, got number", 1, true), tostring(err))
        \\ok, err = pcall(lumen.theme, { id = "bad", name = "Bad", bg = "#000000", fg = "#ffffff" })
        \\assert(not ok and type(err) == "string" and err:find("theme.accent is missing", 1, true), tostring(err))
    );

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    host.reload();
    try probe.wait("registry");
    const registry = probe.registry.?;

    // bad_choice should fail to load, while cycles & config should load cleanly.
    var saw_bad_choice = false;
    for (registry.problems) |p| {
        if (std.mem.eql(u8, p.extension, "bad_choice")) saw_bad_choice = true;
        try testing.expect(!std.mem.eql(u8, p.extension, config_extension_id));
    }
    try testing.expect(saw_bad_choice);

    _ = host.list(registry.generation, .from(0), "");
    const listed = try probe.take("list");
    defer listed.destroy(testing.allocator);
    try testing.expect(std.mem.startsWith(u8, listed.items[0].title, "false:"));
    try testing.expect(std.mem.startsWith(u8, listed.items[1].title, "false:"));
    try testing.expect(std.mem.startsWith(u8, listed.items[2].title, "false:"));
}

test "storage never writes over what it cannot read, and reads back what it wrote" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);
    const read_back =
        \\local function file() local f = io.open(lumen.data_dir .. "/storage.json") local t = f:read("a") f:close() return t end
        \\local ok, err = pcall(lumen.storage.set, "k", "v")
        \\local back = ok and lumen.json.decode(file()).k
        \\return lumen.extension { commands = { { name = "show", title = "Show", items = {
        \\  tostring(ok), (tostring(err):find("not overwritten") and "not overwritten" or tostring(err)),
        \\  file(), tostring(lumen.storage.get("k")), tostring(back),
        \\} } } }
    ;
    try writeTestFile(folder, "extensions/broken/init.lua", read_back);
    try writeTestFile(folder, "data/extensions/broken/storage.json", "{\"a\": 1, oops");
    // Bytes that are not UTF-8 are stored as U+FFFD, so the file still reads.
    try writeTestFile(
        folder,
        "extensions/bytes/init.lua",
        "lumen.storage.set('x', 'a\\xffb')\n" ++ read_back,
    );
    // Folders named like init.lua and the style would share their files.
    try writeTestFile(folder, "extensions/config/init.lua", "return nil");
    try writeTestFile(folder, "extensions/style/init.lua", "return nil");

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    host.reload();
    try probe.wait("registry");
    const registry = probe.registry.?;
    try testing.expectEqual(@as(usize, 2), registry.problems.len);
    for (registry.problems) |registry_problem| {
        try testing.expect(std.mem.find(u8, registry_problem.message, "are taken") != null);
    }

    _ = host.list(registry.generation, .from(0), "");
    const broken = try probe.take("list");
    defer broken.destroy(testing.allocator);
    try testing.expect(broken.error_message == null);
    const want = [_][]const u8{ "false", "not overwritten", "{\"a\": 1, oops", "nil" };
    for (want, broken.items[0..want.len]) |wanted, row| {
        try testing.expectEqualStrings(wanted, row.title);
    }

    _ = host.list(registry.generation, .from(1), "");
    const bytes = try probe.take("list");
    defer bytes.destroy(testing.allocator);
    try testing.expect(bytes.error_message == null);
    try testing.expectEqualStrings("true", bytes.items[0].title);
    try testing.expectEqualStrings("v", bytes.items[4].title);
    try testing.expect(std.mem.find(u8, bytes.items[2].title, "\"a\u{FFFD}b\"") != null);
}

test "rows are kept to a size, and lumen.exec's strings outlive its options" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);
    try writeTestFile(folder, "extensions/odd/init.lua",
        \\return lumen.extension { commands = {
        \\  { name = "big", title = "Big", items = function()
        \\      local s = string.rep("x", 5 << 20)
        \\      local rows = {}
        \\      for i = 1, 1000 do rows[i] = { title = "r" .. i, actions = { lumen.action.copy(s) } } end
        \\      return rows
        \\  end },
        \\  { name = "long", title = "Long", items = function()
        \\      return { { title = string.rep("é", 1000), detail = string.rep("d", 1 << 20),
        \\                 metadata = { { "k", string.rep("v", 5000) } } } }
        \\  end },
        \\  { name = "exec", title = "Exec", items = function()
        \\      -- Long strings are not interned: `want` is another string, and
        \\      -- once argv lets go, argv[3] can be collected.
        \\      local argv = { "printf", "%s", string.rep("x", 200) .. "z" }
        \\      local want = string.rep("x", 200) .. "z"
        \\      local opts = setmetatable({}, { __index = function()
        \\          argv[1], argv[2], argv[3] = nil, nil, nil
        \\          collectgarbage() collectgarbage()
        \\          for i = 1, 2000 do local _ = string.rep("y", 201) .. i end
        \\      end })
        \\      return { tostring(lumen.exec(argv, opts) == want) }
        \\  end },
        \\} }
    );

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    host.reload();
    try probe.wait("registry");
    const registry = probe.registry.?;

    // One string 1000 rows copy: 5 GB outside the state's memory cap.
    _ = host.list(registry.generation, .from(0), "");
    const big = try probe.take("list");
    defer big.destroy(testing.allocator);
    try testing.expectEqualStrings(requests.rows_too_big, big.error_message.?);

    _ = host.list(registry.generation, .from(1), "");
    const long = try probe.take("list");
    defer long.destroy(testing.allocator);
    try testing.expect(long.error_message == null);
    const row = long.items[0];
    // Cut between characters: 512 "é" of two bytes each.
    try testing.expectEqual(@as(usize, rows_mod.line_bytes_max), row.title.len);
    try testing.expectEqual(@as(usize, rows_mod.detail_bytes_max), row.detail.len);
    try testing.expectEqual(@as(usize, rows_mod.line_bytes_max), row.meta[0].value.len);

    _ = host.list(registry.generation, .from(2), "");
    const ran = try probe.take("list");
    defer ran.destroy(testing.allocator);
    try testing.expect(ran.error_message == null);
    try testing.expectEqualStrings("true", ran.items[0].title);
}

test "shutdown cancels queued deliveries without leaking or calling back" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);
    try writeTestFile(folder, "extensions/hi/init.lua",
        \\return lumen.extension { commands = { { name = "hi", title = "Hi", items = { "a" } } } }
    );
    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    host.reload();
    // Wait until the worker has enqueued the delivery onto the main loop
    // without pumping GLib, so shutdown must cancel and free it.
    const until_ns = os.monotonicNs() + 5 * std.time.ns_per_s;
    while (os.monotonicNs() < until_ns) {
        host.deliveries.lock.lockUncancelable(host.io);
        const queued = host.deliveries.head != null;
        host.deliveries.lock.unlock(host.io);
        if (queued) break;
        os.sleepUs(1000);
    }
    host.shutdown();
    glib.loop.drainPending();
    try testing.expect(probe.registry == null);
}

test "lumen.storage writes 0600 atomically without clobbering .tmp symlinks and makes data dir 0700" {
    const linux = std.os.linux;
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);

    try writeTestFile(folder, "extensions/secret/init.lua",
        \\return lumen.extension { commands = { { name = "save", title = "Save", run = function()
        \\  lumen.storage.set("token", "hunter2")
        \\end } } }
    );
    // Simulate a pre-existing 0755 extension data folder and a victim + planted .tmp symlink.
    const data_dir = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/data/extensions/secret", .{folder}, 0);
    defer testing.allocator.free(data_dir);
    try os.mkdirP(data_dir);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(data_dir, 0o755)));

    const victim = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/victim", .{folder}, 0);
    defer testing.allocator.free(victim);
    try os.writeFile(victim, "untouched");
    const tmp_link = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/storage.json.tmp", .{data_dir}, 0);
    defer testing.allocator.free(tmp_link);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink(victim, tmp_link)));

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    host.reload();
    try probe.wait("registry");
    const registry = probe.registry.?;

    _ = host.act(registry.generation, .from(0), .command_run);
    const acted = try probe.take("act");
    defer acted.destroy(testing.allocator);
    try testing.expect(acted.error_message == null);

    var stx: linux.Statx = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(
        linux.statx(linux.AT.FDCWD, data_dir, 0, .{ .MODE = true }, &stx),
    ));
    try testing.expectEqual(@as(u16, 0o700), stx.mode & 0o777);

    const storage_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/storage.json", .{data_dir}, 0);
    defer testing.allocator.free(storage_path);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(
        linux.statx(linux.AT.FDCWD, storage_path, 0, .{ .MODE = true }, &stx),
    ));
    try testing.expectEqual(@as(u16, 0o600), stx.mode & 0o777);

    var head_buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("untouched", os.readHead(victim, &head_buffer));
}

test "root search keeps earlier kept rows if a later parseItems fails" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);

    try writeTestFile(folder, "extensions/rootkeep/init.lua",
        \\local ran = false
        \\return lumen.extension { commands = { {
        \\  name = "p", title = "Provider",
        \\  root = function(q)
        \\    if q == "bad" then return { 123 } end
        \\    return { {
        \\      title = "Row",
        \\      actions = { { title = "Act", run = function() ran = true end } },
        \\    } }
        \\  end,
        \\  items = function() return { tostring(ran) } end,
        \\} } }
    );

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    host.reload();
    try probe.wait("registry");
    const registry = probe.registry.?;

    const gen1 = host.root(registry.generation, "good");
    const r1 = try probe.take("root");
    defer r1.destroy(testing.allocator);
    try testing.expectEqual(@as(usize, 1), r1.sections.len);

    // Query 2 fails in parseItems (row 1 is a number, not a table/string).
    _ = host.root(registry.generation, "bad");
    const r2 = try probe.take("root");
    defer r2.destroy(testing.allocator);
    try testing.expectEqual(@as(usize, 0), r2.sections.len);

    // Row from query 1 must still keep its Lua action alive!
    _ = host.act(registry.generation, .from(0), .{ .row_action = .{
        .from_root_search = true,
        .list_generation = gen1,
        .row_index = 0,
        .action_index = 0,
    } });
    const acted = try probe.take("act");
    defer acted.destroy(testing.allocator);
    try testing.expect(acted.error_message == null);

    _ = host.list(registry.generation, .from(0), "");
    const listed = try probe.take("list");
    defer listed.destroy(testing.allocator);
    try testing.expectEqualStrings("true", listed.items[0].title);
}

test "lumen.set deduplicates repeated keys instead of overflowing kept_keys_max" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);

    try writeTestFile(folder, "init.lua",
        \\for i = 1, 40 do
        \\  lumen.set { width = i % 2 == 0 and "wide" or "narrow" }
        \\end
        \\lumen.set { density = "compact" }
        \\-- A call that fails applies none of its keys, whatever their order.
        \\assert(not pcall(lumen.set, {
        \\  width = "narrow", density = "comfortable", suggestions = false,
        \\  clipboard = false, files_in_root = false, bogus = "x",
        \\}))
        \\assert(not pcall(lumen.icons, {
        \\  ["app:firefox"] = "a", ["cmd:clipboard"] = "b", ["sys:lock"] = "c", nocolon = "d",
        \\}))
    );

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    host.reload();
    try probe.wait("registry");
    const registry = probe.registry.?;

    try testing.expectEqual(@as(usize, 2), registry.settings.len);
    try testing.expectEqualStrings("width", registry.settings[0].key);
    try testing.expectEqualStrings("wide", registry.settings[0].value);
    try testing.expectEqualStrings("density", registry.settings[1].key);
    try testing.expectEqualStrings("compact", registry.settings[1].value);
    try testing.expectEqual(@as(usize, 0), registry.icons.len);
    try testing.expectEqual(@as(usize, 0), registry.problems.len);
}

test "multiple act and submit operations queue FIFO without dropping earlier ones" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);

    try writeTestFile(folder, "extensions/q/init.lua",
        \\local log = {}
        \\return lumen.extension { commands = {
        \\  { name = "run1", title = "R1", run = function()
        \\      local until_t = os.clock() + 0.05
        \\      while os.clock() < until_t do end
        \\      log[#log + 1] = "r1"
        \\      return "stay"
        \\  end },
        \\  { name = "run2", title = "R2", run = function()
        \\      log[#log + 1] = "r2"
        \\      return "stay"
        \\  end },
        \\  { name = "form", title = "F", fields = { { name = "v", title = "V", default = "" } },
        \\    submit = function(vals)
        \\      log[#log + 1] = "f:" .. vals.v
        \\      return "stay"
        \\  end },
        \\  { name = "items", title = "Items", items = function()
        \\      return { table.concat(log, ",") }
        \\  end },
        \\} }
    );

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    host.reload();
    try probe.wait("registry");
    const registry = probe.registry.?;

    // Fire an action that keeps worker busy briefly, then queue act + two submits.
    const g1 = host.act(registry.generation, .from(0), .command_run);
    os.sleepUs(5_000);
    const g2 = host.act(registry.generation, .from(1), .command_run);
    const g3 = host.submit(registry.generation, .from(2), &.{.{ .name = "v", .value = "a", .toggle = false }});
    const g4 = host.submit(registry.generation, .from(2), &.{.{ .name = "v", .value = "b", .toggle = false }});
    try testing.expect(g1 != .none and g2 != .none and g3 != .none and g4 != .none);

    const until_ns = os.monotonicNs() + 10 * std.time.ns_per_s;
    while (probe.acts_seen < 4) {
        if (os.monotonicNs() > until_ns) return error.Timeout;
        if (!glib.loop.iterate(false)) {
            _ = std.os.linux.poll(&[0]std.os.linux.pollfd{}, 0, 1);
        }
    }
    try testing.expect(!probe.act_had_error);
    _ = host.list(registry.generation, .from(3), "");
    const listed = try probe.take("list");
    defer listed.destroy(testing.allocator);
    try testing.expectEqualStrings("r1,r2,f:a,f:b", listed.items[0].title);
}

/// Pumps the main loop until `probe` saw `count` action answers (up to 10 s).
fn waitActs(probe: *Probe, count: usize) !void {
    const until_ns = os.monotonicNs() + 10 * std.time.ns_per_s;
    while (probe.acts_seen < count) {
        if (os.monotonicNs() > until_ns) return error.Timeout;
        if (!glib.loop.iterate(false)) {
            _ = std.os.linux.poll(&[0]std.os.linux.pollfd{}, 0, 1);
        }
    }
}

test "an action asked for as the files reload runs on the files it was asked of" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);
    try writeTestFile(folder, "extensions/ops/init.lua",
        \\return lumen.extension { commands = {
        \\  { name = "slow", title = "Slow", run = function()
        \\      local until_t = os.clock() + 0.3
        \\      while os.clock() < until_t do end
        \\      return "stay"
        \\  end },
        \\  { name = "fast", title = "Fast", run = function() return "stay" end },
        \\} }
    );

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    host.reload();
    const first = try probe.take("registry");
    defer first.destroy(testing.allocator);

    // The worker is busy: the reload and the action are taken together.
    _ = host.act(first.generation, .from(0), .command_run);
    os.sleepUs(50 * std.time.us_per_ms);
    host.reload();
    const fast = host.act(first.generation, .from(1), .command_run);
    try waitActs(&probe, 2);
    try testing.expect(!probe.act_had_error);
    try testing.expectEqual(fast, probe.act.?.generation);
    const second = try probe.take("registry");
    defer second.destroy(testing.allocator);
    try testing.expect(second.generation != first.generation);

    // Asked of the old files once the new ones loaded: refused, and says so.
    _ = host.act(first.generation, .from(1), .command_run);
    try waitActs(&probe, 3);
    try testing.expectEqualStrings("Extensions were reloaded; try again", probe.act.?.error_message.?);
}

test "an action waits for the root provider running, not for the rest" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);
    try writeTestFile(folder, "extensions/slowroot/init.lua",
        \\local function provider(name)
        \\  return { name = name, title = name, root = function(q)
        \\    local until_t = os.clock() + 0.4
        \\    while os.clock() < until_t do end
        \\    return { name .. " " .. q }
        \\  end }
        \\end
        \\return lumen.extension { commands = {
        \\  { name = "run", title = "Run", run = function() return "stay" end },
        \\  provider("p1"), provider("p2"), provider("p3"),
        \\} }
    );

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    host.reload();
    try probe.wait("registry");
    const generation = probe.registry.?.generation;

    const searched = host.root(generation, "ab");
    os.sleepUs(50 * std.time.us_per_ms);
    const start_ns = os.monotonicNs();
    _ = host.act(generation, .from(0), .command_run);
    const acted = try probe.take("act");
    defer acted.destroy(testing.allocator);
    try testing.expect(acted.error_message == null);
    // One provider's 0.4 s at most, not the three's.
    try testing.expect(os.monotonicNs() - start_ns < 750 * std.time.ns_per_ms);

    // The search started over after it, and answers whole.
    const found = try probe.take("root");
    defer found.destroy(testing.allocator);
    try testing.expectEqual(searched, found.generation);
    try testing.expectEqual(@as(usize, 3), found.sections.len);
    try testing.expectEqualStrings("p3 ab", found.sections[2].items[0].title);
}

test "takePendingRegistry waits for initial load even with load problems" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);

    try writeTestFile(folder, "extensions/hello/init.lua",
        \\return lumen.extension { commands = { { name = "greetings", title = "Hi", items = { "ok" } } } }
    );
    try writeTestFile(folder, "extensions/broken/init.lua", "syntax error @@@");

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    host.reload();
    const start_ns = os.monotonicNs();
    const registry = host.takePendingRegistry(5000) orelse return error.TestUnexpectedResult;
    defer registry.destroy(testing.allocator);
    try testing.expect(os.monotonicNs() - start_ns < std.time.ns_per_s);
    try testing.expectEqual(@as(usize, 1), registry.commands.len);
    try testing.expectEqual(@as(usize, 1), registry.problems.len);
}

test "plain-table extensions keep numeric preference defaults coerced to string" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);
    try writeTestFile(folder, "extensions/plain/init.lua",
        \\return {
        \\  id = "plain",
        \\  preferences = {
        \\    { name = "count", title = "Count", type = "text", default = 5 },
        \\  },
        \\  commands = {
        \\    { name = "show", title = "Show", items = function()
        \\        return { lumen.preferences.count, type(lumen.preferences.count) }
        \\    end },
        \\  },
        \\}
    );

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    host.reload();
    try probe.wait("registry");
    const registry = probe.registry.?;
    try testing.expectEqual(@as(usize, 1), registry.preferences.len);
    try testing.expectEqualStrings("5", registry.preferences[0].default);

    _ = host.list(registry.generation, .from(0), "");
    const listed = try probe.take("list");
    defer listed.destroy(testing.allocator);
    try testing.expect(listed.error_message == null);
    try testing.expectEqualStrings("5", listed.items[0].title);
    try testing.expectEqualStrings("string", listed.items[1].title);
}

test "lumen.storage.set rejects mixed tables and preserves previous value on disk and in memory" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);
    try writeTestFile(folder, "extensions/store/init.lua",
        \\local lumen = require("lumen")
        \\return lumen.extension {
        \\  commands = {
        \\    { name = "save_valid", title = "Save valid", run = function()
        \\        lumen.storage.set("items", { "item" })
        \\    end },
        \\    { name = "save_mixed", title = "Save mixed", run = function()
        \\        lumen.storage.set("items", { "item", label = "user label" })
        \\    end },
        \\    { name = "read", title = "Read", items = function()
        \\        local v = lumen.storage.get("items")
        \\        return { v and v[1] or "none", v and v.label or "no-label" }
        \\    end },
        \\  },
        \\}
    );

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    host.reload();
    try probe.wait("registry");
    const registry = probe.registry.?;

    _ = host.act(registry.generation, .from(0), .command_run);
    const valid_act = try probe.take("act");
    defer valid_act.destroy(testing.allocator);
    try testing.expect(valid_act.error_message == null);

    _ = host.act(registry.generation, .from(1), .command_run);
    const mixed_act = try probe.take("act");
    defer mixed_act.destroy(testing.allocator);
    try testing.expect(mixed_act.error_message != null);
    try testing.expect(std.mem.find(u8, mixed_act.error_message.?, "mixed table") != null);

    _ = host.list(registry.generation, .from(2), "");
    const listed = try probe.take("list");
    defer listed.destroy(testing.allocator);
    try testing.expect(listed.error_message == null);
    try testing.expectEqualStrings("item", listed.items[0].title);
    try testing.expectEqualStrings("no-label", listed.items[1].title);
}

test "kept lists give way before new ones run out of the extension's memory" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);
    // ~14 MB a list, new strings each time: four kept ones and the one being
    // built went past the 64 MB cap, and failing lists never freed them.
    try writeTestFile(folder, "extensions/big/init.lua",
        \\local n = 0
        \\local function rows(q)
        \\  n = n + 1
        \\  local list = {}
        \\  for i = 1, 1000 do
        \\    list[i] = { title = q .. i, body = (n .. ":" .. i .. " "):rep(2400),
        \\      actions = { { title = "Pick", run = function() end } } }
        \\  end
        \\  return list
        \\end
        \\return lumen.extension { commands = {
        \\  { name = "big", title = "Big", items = function() return rows("r") end },
        \\  { name = "rootbig", title = "Root Big", root = function(q) return rows(q) end },
        \\} }
    );

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    host.reload();
    try probe.wait("registry");
    const registry = probe.registry.?;

    var last: RequestGeneration = undefined;
    for (0..7) |_| {
        last = host.list(registry.generation, .from(0), "");
        const listed = try probe.take("list");
        defer listed.destroy(testing.allocator);
        try testing.expect(listed.error_message == null);
        try testing.expectEqual(@as(usize, 1000), listed.items.len);
    }
    for (0..4) |_| {
        _ = host.root(registry.generation, "q");
        const found = try probe.take("root");
        defer found.destroy(testing.allocator);
        try testing.expectEqual(@as(usize, 1), found.sections.len);
    }
    // The newest list keeps its rows' actions.
    _ = host.act(registry.generation, .from(0), .{ .row_action = .{
        .from_root_search = false,
        .list_generation = last,
        .row_index = 0,
        .action_index = 0,
    } });
    const acted = try probe.take("act");
    defer acted.destroy(testing.allocator);
    try testing.expect(acted.error_message == null);
}

test "row actions still work after switching back to an earlier cached list or root search" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);
    try writeTestFile(folder, "extensions/cached/init.lua",
        \\local lumen = require("lumen")
        \\local picked = "none"
        \\return lumen.extension {
        \\  commands = {
        \\    { name = "find", title = "Find", search = function(q)
        \\        return { { title = q, actions = { { title = "Pick", run = function(row) picked = row.title end } } } }
        \\    end },
        \\    { name = "check", title = "Check", items = function() return { picked } end },
        \\    { name = "rootfind", title = "Root", root = function(q)
        \\        return { { title = "r:" .. q, actions = { { title = "Pick", run = function(row) picked = row.title end } } } }
        \\    end },
        \\  },
        \\}
    );

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    host.reload();
    try probe.wait("registry");
    const registry = probe.registry.?;

    // Search G1 ("ab"), then overwrite latest in worker with G2 ("abc") as if UI dropped G2.
    const g1 = host.list(registry.generation, .from(0), "ab");
    const l1 = try probe.take("list");
    defer l1.destroy(testing.allocator);
    try testing.expectEqual(g1, l1.generation);

    const g2 = host.list(registry.generation, .from(0), "abc");
    const l2 = try probe.take("list");
    defer l2.destroy(testing.allocator);
    try testing.expectEqual(g2, l2.generation);

    // Row action against G1 still finds G1 in WorkerCommand's kept ring.
    _ = host.act(registry.generation, .from(0), .{ .row_action = .{
        .from_root_search = false,
        .list_generation = g1,
        .row_index = 0,
        .action_index = 0,
    } });
    const a1 = try probe.take("act");
    defer a1.destroy(testing.allocator);
    try testing.expect(a1.error_message == null);

    // Root search RG1 ("2"), then overwrite with RG2 ("3"), then act on RG1.
    const rg1 = host.root(registry.generation, "2");
    const r1 = try probe.take("root");
    defer r1.destroy(testing.allocator);
    try testing.expectEqual(rg1, r1.generation);

    const rg2 = host.root(registry.generation, "3");
    const r2 = try probe.take("root");
    defer r2.destroy(testing.allocator);
    try testing.expectEqual(rg2, r2.generation);

    _ = host.act(registry.generation, .from(2), .{ .row_action = .{
        .from_root_search = true,
        .list_generation = rg1,
        .row_index = 0,
        .action_index = 0,
    } });
    const a2 = try probe.take("act");
    defer a2.destroy(testing.allocator);
    try testing.expect(a2.error_message == null);

    _ = host.list(registry.generation, .from(1), "");
    const checked = try probe.take("list");
    defer checked.destroy(testing.allocator);
    try testing.expectEqualStrings("r:2", checked.items[0].title);
}

test "lumen.exec enforces 16 MB output cap with kill and stops at extension deadline or stop" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);
    try writeTestFile(folder, "extensions/execs/init.lua",
        \\local lumen = require("lumen")
        \\return lumen.extension {
        \\  commands = {
        \\    { name = "big", title = "Big", items = function()
        \\        local out, err_or_code = lumen.exec({ "sh", "-c", "head -c 17000000 /dev/zero | tr '\\0' x" })
        \\        return { tostring(out), tostring(err_or_code) }
        \\    end },
        \\    { name = "opt_timeout", title = "OptTimeout", items = function()
        \\        local out, why = lumen.exec({ "sleep", "1" }, { timeout = 0.02 })
        \\        return { tostring(out), tostring(why) }
        \\    end },
        \\    { name = "loop_timeout", title = "LoopTimeout", run = function()
        \\        for _ = 1, 2000 do
        \\          lumen.exec({ "sleep", "1" }, { timeout = 0.05 })
        \\        end
        \\    end },
        \\  },
        \\}
    );

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    host.reload();
    try probe.wait("registry");
    const registry = probe.registry.?;

    _ = host.list(registry.generation, .from(0), "");
    const big = try probe.take("list");
    defer big.destroy(testing.allocator);
    try testing.expect(big.error_message == null);
    try testing.expectEqualStrings("nil", big.items[0].title);
    try testing.expect(std.mem.find(u8, big.items[1].title, "output past 16 MB") != null);

    _ = host.list(registry.generation, .from(1), "");
    const opt_to = try probe.take("list");
    defer opt_to.destroy(testing.allocator);
    try testing.expect(opt_to.error_message == null);
    try testing.expectEqualStrings("nil", opt_to.items[0].title);
    try testing.expect(std.mem.find(u8, opt_to.items[1].title, "timed out") != null);

    // Stopping host cancels in-flight loop_timeout quickly instead of running 2000 spawns.
    const start_ns = os.monotonicNs();
    _ = host.act(registry.generation, .from(2), .command_run);
    os.sleepUs(80 * std.time.us_per_ms);
    host.stop.store(true, .release);
    host.wake();
    try testing.expect(host.waitWorkerDone());
    try testing.expect(os.monotonicNs() - start_ns < 2 * std.time.ns_per_s);
}

test "lumen.exec stops at extension deadline without continuing child spawns" {
    const lua = @import("luart").lua;
    const api = @import("api.zig");

    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);
    var config_buffer: [4096]u8 = undefined;
    const config_dir = try std.mem.printSentinel(&config_buffer, "{s}", .{folder}, 0);
    var data_buffer: [4096]u8 = undefined;
    const data_dir = try std.mem.printSentinel(&data_buffer, "{s}/data", .{folder}, 0);

    var local_host: Host = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .config_dir = config_dir,
        .data_dir = data_dir,
        .callbacks = undefined,
        .worker_arena = .init(testing.allocator),
    };
    defer local_host.worker_arena.deinit();

    const extension = Extension.create(&local_host, "deadline", folder) orelse
        return error.OutOfMemory;
    defer extension.destroy();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Handler = struct {
        extension: *Extension,
        fn setup(L: *lua.State, self: *@This()) void {
            lua.openLibs(L);
            api.install(L, self.extension);
        }
        fn runLoop(L: *lua.State, _: *@This()) void {
            const code: [:0]const u8 =
                \\local lumen = require("lumen")
                \\for _ = 1, 2000 do
                \\  lumen.exec({ "sleep", "1" }, { timeout = 0.02 })
                \\end
            ;
            lua.runString(L, code);
        }
    };
    var handler: Handler = .{ .extension = extension };
    if (extension.run(arena, 5 * std.time.ns_per_s, Handler, &handler, Handler.setup)) |err| {
        std.debug.print("{s}\n", .{err});
        return error.TestUnexpectedResult;
    }

    const start_ns = os.monotonicNs();
    const message = extension.run(
        arena,
        80 * std.time.ns_per_ms,
        Handler,
        &handler,
        Handler.runLoop,
    ) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, message, "timed out") != null);
    try testing.expect(os.monotonicNs() - start_ns < std.time.ns_per_s);
}

test "worker drops queued submit and list operations cleanly once host.stop is set" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);
    const marker = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/ran.txt", .{folder}, 0);
    defer testing.allocator.free(marker);
    const lua_code = try std.fmt.allocPrintSentinel(testing.allocator,
        \\local lumen = require("lumen")
        \\return lumen.extension {{
        \\  commands = {{
        \\    {{ name = "slow", title = "Slow", run = function()
        \\        lumen.exec({{ "sleep", "0.2" }})
        \\    end }},
        \\    {{ name = "f", title = "F", fields = {{ {{ name = "x", title = "X" }} }}, submit = function()
        \\        local fh = assert(io.open("{s}", "w"))
        \\        fh:write("ran")
        \\        fh:close()
        \\    end }},
        \\  }},
        \\}}
    , .{marker}, 0);
    defer testing.allocator.free(lua_code);
    try writeTestFile(folder, "extensions/stopcheck/init.lua", lua_code);

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    host.reload();
    try probe.wait("registry");
    const registry = probe.registry.?;

    // Busy-wait on first action, queue a submit and reload, then signal stop before submit starts.
    _ = host.act(registry.generation, .from(0), .command_run);
    os.sleepUs(20 * std.time.us_per_ms);
    _ = host.submit(registry.generation, .from(1), &.{.{ .name = "x", .value = "1", .toggle = false }});
    host.stop.store(true, .release);
    host.wake();
    try testing.expect(host.waitWorkerDone());

    try testing.expect(!os.isRegular(marker));
}

test "init.lua replaces the style's theme of the same id, and long style names load" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);
    // Longer than the 64 bytes `style` once held, which cut it (MYP-704).
    const too_long: [Style.capacity + 1]u8 = @splat('s');
    const style_name = too_long[0..150];
    comptime assert(style_name.len > 64);
    var style_path_buffer: [512]u8 = undefined;
    const style_path_format = "styles/{s}/init.lua";
    const style_path = try std.fmt.bufPrint(&style_path_buffer, style_path_format, .{style_name});
    try writeTestFile(folder, style_path,
        \\lumen.theme { id = "paper", name = "Paper", dark = false,
        \\  bg = "#f7f3ea", fg = "#2b2b2b", accent = "#c2410c" }
        \\lumen.theme { id = "ink", name = "Ink", bg = "#000000", fg = "#ffffff", accent = "#ff0000" }
    );
    // The style runs first so that init.lua can adjust it (MYP-691).
    try writeTestFile(folder, "init.lua",
        \\lumen.theme { id = "paper", name = "My Paper", dark = false,
        \\  bg = "#ffffff", fg = "#000000", accent = "#c2410c" }
        \\local ok, why = pcall(lumen.theme,
        \\  { id = "paper", name = "Again", bg = "#ffffff", fg = "#000000", accent = "#000000" })
        \\assert(not ok and why:find('two themes named "paper"', 1, true), why)
        \\-- A field read that declares the same theme first: still two.
        \\local inner_ok
        \\local sneaky = setmetatable({ id = "ink", name = "Outer", bg = "#000000", fg = "#ffffff" }, {
        \\  __index = function(_, key)
        \\    if key ~= "accent" then return nil end
        \\    if inner_ok == nil then
        \\      inner_ok = pcall(lumen.theme,
        \\        { id = "ink", name = "Inner", bg = "#ffffff", fg = "#000000", accent = "#000000" })
        \\    end
        \\    return "#123456"
        \\  end,
        \\})
        \\ok, why = pcall(lumen.theme, sneaky)
        \\assert(inner_ok and not ok and why:find('two themes named "ink"', 1, true), why)
    );

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    try testing.expect(host.setStyle(style_name));
    try testing.expect(!host.setStyle(&too_long));
    host.reload();
    const adjusted = try probe.take("registry");
    defer adjusted.destroy(testing.allocator);
    for (adjusted.problems) |problem_reported| {
        std.debug.print("{s}: {s}\n", .{ problem_reported.extension, problem_reported.message });
    }
    try testing.expectEqual(@as(usize, 0), adjusted.problems.len);
    try testing.expectEqual(@as(usize, 2), adjusted.themes.len);
    try testing.expectEqualStrings("paper", adjusted.themes[0].id);
    try testing.expectEqualStrings("My Paper", adjusted.themes[0].name);
    try testing.expect(!adjusted.themes[0].from_style);
    try testing.expectEqualStrings("ink", adjusted.themes[1].id);
    try testing.expectEqualStrings("Inner", adjusted.themes[1].name);
    try testing.expect(!adjusted.themes[1].from_style);

    // An init.lua that fails after replacing it leaves the style's theme.
    try writeTestFile(folder, "init.lua",
        \\lumen.theme { id = "paper", name = "My Paper", dark = false,
        \\  bg = "#ffffff", fg = "#000000", accent = "#c2410c" }
        \\error("broken after the theme")
    );
    host.reload();
    const rolled_back = try probe.take("registry");
    defer rolled_back.destroy(testing.allocator);
    try testing.expectEqual(@as(usize, 1), rolled_back.problems.len);
    try testing.expectEqualStrings(config_extension_id, rolled_back.problems[0].extension);
    try testing.expectEqual(@as(usize, 2), rolled_back.themes.len);
    try testing.expectEqualStrings("Paper", rolled_back.themes[0].name);
    try testing.expect(rolled_back.themes[0].from_style);
}

test "built-in omarchy style detects light mode and handles unset HOME" {
    var test_dir = testing.tmpDir(.{});
    defer test_dir.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const folder = try os.tmpDirPath(&test_dir, &path_buffer);

    try writeTestFile(folder, "home/.local/state/omarchy/current/theme/colors.toml",
        \\mode = "light"
        \\background = "#eff1f5"
        \\foreground = "#4c4f69"
        \\accent = "#1e66f5"
        \\lighter_background = "#e6e9ef"
        \\
    );
    const omarchy_lua = @import("styles").find("omarchy").?.lua;
    const light_lua = try std.fmt.allocPrint(
        testing.allocator,
        "local _getenv = os.getenv\nos.getenv = function(k) if k == 'HOME' then return '{s}/home' end return _getenv(k) end\n{s}",
        .{ folder, omarchy_lua },
    );
    defer testing.allocator.free(light_lua);
    try writeTestFile(folder, "styles/omarchy/init.lua", light_lua);

    var probe: Probe = .{};
    defer probe.deinit();
    const host = try testHost(&probe, folder);
    defer host.shutdown();
    _ = host.setStyle("omarchy");
    host.reload();
    try probe.wait("registry");
    const light_reg = probe.registry.?;
    try testing.expectEqual(@as(usize, 0), light_reg.problems.len);
    var found_light = false;
    for (light_reg.themes) |theme| {
        if (std.mem.eql(u8, theme.id, "omarchy")) {
            try testing.expect(!theme.dark);
            found_light = true;
        }
    }
    try testing.expect(found_light);

    const no_home_lua = try std.fmt.allocPrint(
        testing.allocator,
        "local _getenv = os.getenv\nos.getenv = function(k) if k == 'HOME' then return nil end return _getenv(k) end\n{s}",
        .{omarchy_lua},
    );
    defer testing.allocator.free(no_home_lua);
    try writeTestFile(folder, "styles/omarchy/init.lua", no_home_lua);
    host.reload();
    try probe.wait("registry");
    const no_home_reg = probe.registry.?;
    try testing.expectEqual(@as(usize, 0), no_home_reg.problems.len);
}
