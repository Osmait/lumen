//! Lumen — a native launcher for Linux.
//!
//!   lumen              toggle the window (starts the daemon if needed)
//!   lumen --daemon     start hidden (for `exec-once`)
//!   lumen --show | --hide | --quit
//!   lumen --stats      memory, index and latency numbers of the running daemon
//!   lumen --view clipboard --query foo   open a view, prefilled
//!   lumen --command github.prs           open an extension's command
//!   lumen --reload     load init.lua and the extensions again
//!   lumen --dmenu [--prompt TEXT]   pick a line of stdin, print it
//!   lumen --install URL [--as NAME] | --update [NAME] | --uninstall NAME
//!   lumen --clip-store  internal: `wl-paste --watch` hands a copy on stdin

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");
const c = @import("c");
const glib = @import("glib");
const Db = @import("sys/Db.zig");
const Ui = @import("ui/Ui.zig");
const ui_config = @import("ui/config.zig");
const index = @import("index");
const stats = @import("stats.zig");
const settings_mod = @import("settings.zig");
const Settings = settings_mod.Settings;
const ipc = @import("ipc.zig");
const cli = @import("cli.zig");
const ipc_server = @import("sys/ipc_server.zig");
const proc = @import("sys/proc.zig");
const hypr = @import("sys/hypr.zig");
const session_env = @import("sys/session_env.zig");
const os = @import("os");

const version_line = std.fmt.comptimePrint("{s}\n", .{@import("build_options").version});

pub const std_options: std.Options = .{
    .log_level = .info,
    // A 256 KB alternate signal stack in every thread's TLS (GTK's, the
    // driver's too: ~8 MB), only for stack traces on stack overflow.
    .signal_stack_size = null,
};

const log = std.log.scoped(.main);

/// The daemon's state, reached from GLib callbacks that carry no user
/// data; main thread only. The only global of this file.
const Daemon = struct {
    app: ?*c.GApplication = null,
    /// LUMEN_APP_ID lets end-to-end tests run a second, isolated instance
    /// (GApplication is single-instance per id; the socket is per id too).
    app_id: [:0]const u8 = ipc.app_id_default,
    /// The window, built in `startupCallback`; see `readyUi`.
    ui: ?Ui = null,
    shutting_down: std.atomic.Value(bool) = .init(false),
    clipboard_watcher: ClipboardWatcher = .{},
    content_index_idle_queued: std.atomic.Value(bool) = .init(false),
};

var daemon: Daemon = .{};

/// The window, or null when it was never built: before `startupCallback`,
/// or when the database could not be opened. Commands that need it fail
/// then.
fn readyUi() ?*Ui {
    os.assertMainThread();
    return if (daemon.ui) |*ui| ui else null;
}

/// `wl-paste --watch lumen --clip-store`, restarted with a backoff when it
/// dies on its own (wl-paste losing the compositor, a crash): without a
/// restart the history silently stopped growing.
const ClipboardWatcher = struct {
    /// Null when no watcher runs.
    pid: ?c.GPid = null,
    started_ns: u64 = 0,
    backoff_ms: c_uint = backoff_ms_min,

    /// 1, 2, 4... up to 60 s, so a permanent failure does not spin.
    const backoff_ms_min = 1000;
    const backoff_ms_max = 60_000;
    /// A watcher that lived this long was healthy: the backoff starts over.
    const healthy_after_ns = 60 * std.time.ns_per_s;

    fn running(watcher: *const ClipboardWatcher) bool {
        return watcher.pid != null;
    }
};

/// What `onStartup` needs from `main`, handed over as its user data (main's
/// stack outlives the GTK main loop).
const Start = struct { gpa: std.mem.Allocator, io: std.Io };

extern fn mallopt(parameter: c_int, value: c_int) c_int;
const M_MMAP_THRESHOLD: c_int = -3;
const M_ARENA_MAX: c_int = -8;
/// Blocks this large or larger come from mmap and go back on free (see
/// `main`).
const mmap_threshold_bytes = 256 << 10;
/// glibc makes one arena per thread by default; fewer fragment less.
const malloc_arenas_max = 4;
/// `--clip-store` reads the copy through this; the copy itself may be up to
/// Db.clip_bytes_max.
const stdin_buffer_bytes = 16 << 10;

pub fn main(init: std.process.Init) !void {
    os.setMainThread();
    os.unix.ignoreSigpipe();
    stats.started_ns = stats.now();
    // glibc raises its mmap threshold every time a large mmap'd block is
    // freed, so after one index build every later big buffer comes from the
    // heap and is never returned (measured: 133 MB free but kept). A fixed
    // threshold keeps big buffers in mmap, released on free. Fewer arenas
    // (one per thread by default, 24 threads here) fragment less.
    _ = mallopt(M_MMAP_THRESHOLD, mmap_threshold_bytes);
    _ = mallopt(M_ARENA_MAX, malloc_arenas_max);
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    defer argv.deinit(init.gpa);
    var arguments_iterator = init.minimal.args.iterate();
    while (arguments_iterator.next()) |argument| try argv.append(init.gpa, argument.ptr);

    // A process can be started with no argv at all (execve with argc 0).
    const arguments = if (argv.items.len > 1) argv.items[1..] else argv.items[0..0];
    const arg_slices = try init.gpa.alloc([:0]const u8, arguments.len);
    defer init.gpa.free(arg_slices);
    for (arguments, arg_slices) |argument, *slice| slice.* = std.mem.span(argument.?);
    const first_flag: ?cli.Flag = if (arg_slices.len > 0) cli.parse(arg_slices[0]) else null;
    if (first_flag == .clip_store) return clipStore(init);
    // --help never needs a daemon: print the usage here, before
    // GApplication can start one (ignoring literal values like --query --help).
    if (requestsHelp(arg_slices)) return printToStdout(init.io, cli.usage);
    if (arg_slices.len == 1 and first_flag == .version) return printToStdout(init.io, version_line);

    if (c.g_getenv(ipc.env.app_id)) |app_id| daemon.app_id = std.mem.span(app_id);
    // GLib's rules, not ipc.validAppId's (which only keeps the socket's
    // path sound): GTK returned null for "lumen-test", and the null went
    // on as an application.
    if (c.g_application_id_is_valid(daemon.app_id.ptr) == 0) {
        std.process.fatal("{s}={s} is not a valid application id (like org.example.Name)", .{
            ipc.env.app_id,
            daemon.app_id,
        });
    }
    // A command line that is not one is refused here, with or without a
    // daemon: as the primary instance GApplication would hold on after the
    // usage was printed, a daemon nobody asked for.
    const request = parseRequest(arg_slices) orelse {
        printToStderr(init.io, cli.usage);
        std.process.exit(@intCast(status_usage));
    };
    if (request == .now) switch (request.now) {
        .version => return printToStdout(init.io, version_line),
        .clip_store => {
            printToStderr(init.io, cli.usage);
            std.process.exit(@intCast(status_usage));
        },
        else => {},
    };
    // The daemon sends the choice encoded: a remote command line's output
    // must be UTF-8, a line of stdin need not be.
    if (request == .window and request.window.dmenu) Ui.dmenu.installCallerOutput();
    // Commands that only talk to a running daemon must not become one: with
    // none running GApplication makes the caller the primary instance, so
    // `lumen --stats` would start a whole new daemon and never return. Any
    // flag counts, not only the first (`--prompt X --dmenu`). As a launcher
    // it never takes the bus name either (taking it even briefly made a
    // daemon starting at the same moment fail to register).
    const client_only = cli.needsDaemon(arg_slices);
    // A daemon started from a terminal took its TERM, TMUX, virtualenv and,
    // from a tmux server older than the login, a dead Hyprland instance:
    // and gave them to every app it launched (MYP-564). Fixed by running
    // again in the session's environment, before GTK starts any thread.
    if (!client_only) session_env.reexecInSession(init.gpa, init.minimal.environ, argv.items);
    const launcher = if (client_only) c.G_APPLICATION_IS_LAUNCHER else 0;
    const flags = c.G_APPLICATION_HANDLES_COMMAND_LINE | launcher;
    const gtk_app = c.gtk_application_new(daemon.app_id.ptr, flags) orelse {
        std.process.fatal("cannot create the application {s}", .{daemon.app_id});
    };
    defer c.g_object_unref(gtk_app);
    const app: *c.GApplication = @ptrCast(gtk_app);
    daemon.app = app;
    // Zig's default in ReleaseSafe is a checking allocator over mmap (every
    // allocation of 6 KB or more a fresh mapping); glibc's, tuned above, is
    // what the measurements were made with. Debug builds and -Dchecked-alloc keep checks.
    const gpa = if (builtin.mode == .debug or @import("build_options").checked_alloc)
        init.gpa
    else
        std.heap.c_allocator;
    var start: Start = .{ .gpa = gpa, .io = init.io };
    Ui.connect(gtk_app, "startup", &startupCallback, &start);
    Ui.connect(gtk_app, "command-line", &commandLineCallback, null);
    Ui.connect(gtk_app, "shutdown", &shutdownCallback, null);

    if (client_only and !daemonIsRunning()) std.process.fatal("lumen is not running", .{});
    const argc = std.math.cast(c_int, argv.items.len) orelse {
        std.process.fatal("too many arguments", .{});
    };
    const status = c.g_application_run(app, argc, @ptrCast(argv.items.ptr));
    std.process.exit(std.math.cast(u8, status) orelse 1);
}

/// Registers with the bus as a launcher: true when another instance (the
/// daemon) is the primary one.
fn daemonIsRunning() bool {
    const app = daemon.app orelse return false;
    if (c.g_application_register(app, null, null) == 0) return false;
    return c.g_application_get_is_remote(app) != 0;
}

/// True when `arguments` asks for `--help` / `-h` in flag position (not as
/// the value consumed by an option such as `--query --help`).
fn requestsHelp(arguments: []const [:0]const u8) bool {
    var argument_index: usize = 0;
    while (argument_index < arguments.len) : (argument_index += 1) {
        const flag = cli.parse(arguments[argument_index]) orelse continue;
        if (flag == .help) return true;
        switch (cli.specs.get(flag).value) {
            .none => {},
            .required => {
                if (argument_index + 1 == arguments.len) return false;
                argument_index += 1;
            },
            .optional => {
                if (argument_index + 1 < arguments.len and
                    !std.mem.startsWith(u8, arguments[argument_index + 1], "-"))
                {
                    argument_index += 1;
                }
            },
        }
    }
    return false;
}

/// Nobody is told when stdout is closed (`lumen --help | head -0`): there
/// is no one left to read it. Any other failure (a full disk) is logged.
fn printToStdout(io: std.Io, text: []const u8) void {
    std.Io.File.stdout().writeStreamingAll(io, text) catch |err| switch (err) {
        error.BrokenPipe => {},
        else => log.warn("cannot write to stdout: {t}", .{err}),
    };
}

fn printToStderr(io: std.Io, text: []const u8) void {
    std.Io.File.stderr().writeStreamingAll(io, text) catch {};
}

/// A test instance takes no keyboard, so nobody can close it by hand: if
/// its script dies, it must not stay on screen. Far beyond any test run.
const test_instance_lifetime_s = 300;

/// Runs once, in the primary instance.
fn startupCallback(gtk_app: *c.GtkApplication, data: ?*anyopaque) callconv(.c) void {
    os.assertMainThread();
    const start: *const Start = @ptrCast(@alignCast(data.?));
    assert(daemon.ui == null);
    // Registering on the session bus opened GDBus, which set SIGPIPE to
    // SIG_IGN: the programs started next (GLib's spawns too) would inherit
    // it, and `cmd | head` would run on. The empty handler again.
    os.unix.ignoreSigpipe();
    // Started by hand or by install.sh, the daemon stayed in that shell's
    // folder: every app and terminal it launches started there too, and a
    // drive mounted there could not be unmounted (MYP-564).
    _ = std.os.linux.chdir(c.g_get_home_dir());
    useCNumbers();
    quitOnSignals();
    const path = dbPath() orelse {
        log.err("cannot create the data directory", .{});
        return;
    };
    defer c.g_free(path);
    var db = Db.openWith(std.mem.span(path), .{ .busy_timeout_ms = 50 }) catch |err| {
        log.err("cannot open {s}: {t}", .{ path, err });
        return;
    };
    db.pruneFrecency(start.gpa, os.nowSeconds()) catch |err| {
        // Only the table grows until the next start; Db logged SQLite's word.
        log.warn("frecency prune: {t}", .{err});
    };
    // Built in place: the window's callbacks keep pointers to it.
    daemon.ui = Ui.init(start.gpa, start.io, gtk_app, db);
    const ui = &daemon.ui.?;
    ui.build();
    ui.on_settings_changed = &settingsChangedCallback;
    Ui.ext_view.start(ui);
    c.g_application_hold(daemon.app.?);
    if (c.g_getenv(ipc.env.test_mode) == null) {
        // lumen.set in init.lua may turn the history off or change how much
        // it keeps; its values come with the first registry, which starts
        // the watcher (`settingsChangedCallback`). wl-paste hands over the
        // current selection as it starts: started here, it was stored with
        // the file's values alone (MYP-568).
        if (ui.ext_host == null and ui.settings.clipboard) startClipboardWatcher();
    } else {
        // Tests feed the clipboard store directly (`--clip-store`).
        _ = c.g_timeout_add_seconds(test_instance_lifetime_s, &testWatchdogCallback, null);
    }
    startFileIndex(ui);
    // The socket lets `lumen` (src/client.zig) reach the daemon without
    // loading GTK (~40 ms per keypress).
    ipc_server.start(start.gpa, daemon.app_id, &socketCallback);
    // Prewarm once the main loop is idle, so it does not delay startup.
    _ = c.g_idle_add(&prewarmCallback, null);
    stats.startup_ns = stats.now() - stats.started_ns;
}

/// SIGTERM (systemd, a session ending, pkill), SIGINT (Ctrl+C) and SIGHUP
/// (its terminal closed) shut the daemon down as `--quit` does: the socket
/// is removed, the name index saved, the extension host stopped. GLib
/// delivers them on the main loop.
fn quitOnSignals() void {
    for ([_]c_int{ c.SIGTERM, c.SIGINT, c.SIGHUP }) |signal| {
        _ = c.g_unix_signal_add(signal, &quitSignalCallback, null);
    }
}

fn quitSignalCallback(_: ?*anyopaque) callconv(.c) c.gboolean {
    os.assertMainThread();
    log.info("signal received: shutting down", .{});
    if (daemon.app) |app| c.g_application_quit(app);
    // Kept: a second signal while shutting down finds the same answer.
    return 1;
}

/// GTK set the whole locale from the environment when it started (before
/// `startupCallback`). Numbers go back to C's: the extensions' Lua formats
/// and reads them through the C library, and `tostring(1.5)` must be "1.5"
/// for every user, as in standard Lua and `lumen.json`, not "1,5" under
/// de_DE. GTK formats its own numbers with g_ascii_*.
fn useCNumbers() void {
    _ = c.setlocale(c.LC_NUMERIC, "C");
}

/// Where a command's answer goes: the GApplication command line that ran
/// it, or the socket `lumen` asked through.
const Reply = union(enum) {
    command_line: *c.GApplicationCommandLine,
    socket: struct {
        stdout: *std.Io.Writer,
        stderr: *std.Io.Writer,
        /// What followed the arguments on the socket (a copy, --clip-store).
        payload: []const u8,
    },

    /// False when the text could not be written (the socket's writer ran
    /// out of memory): the command then fails rather than answer nothing
    /// with success.
    fn print(reply: *const Reply, text: [:0]const u8) bool {
        switch (reply.*) {
            .command_line => |command_line| {
                c.g_application_command_line_print(command_line, "%s", text.ptr);
                return true;
            },
            .socket => |socket| {
                socket.stdout.writeAll(text) catch return false;
                return true;
            },
        }
    }

    fn printErr(reply: *const Reply, text: [:0]const u8) void {
        switch (reply.*) {
            .command_line => |command_line| {
                c.g_application_command_line_printerr(command_line, "%s", text.ptr);
            },
            .socket => |socket| {
                socket.stderr.writeAll(text) catch
                    log.warn("an error message for the client was lost", .{});
            },
        }
    }

    fn commandLine(reply: *const Reply) ?*c.GApplicationCommandLine {
        return switch (reply.*) {
            .command_line => |command_line| command_line,
            .socket => null,
        };
    }

    fn payloadBytes(reply: *const Reply) ?[]const u8 {
        return switch (reply.*) {
            .command_line => null,
            .socket => |socket| socket.payload,
        };
    }
};

/// Every invocation through GApplication (the first one, and those `lumen`
/// hands to lumen-gtk) lands here.
fn commandLineCallback(
    _: *c.GApplication,
    command_line: *c.GApplicationCommandLine,
    _: ?*anyopaque,
) callconv(.c) c_int {
    os.assertMainThread();
    var argc: c_int = 0;
    const argv = c.g_application_command_line_get_arguments(command_line, &argc);
    defer c.g_strfreev(argv);
    var arguments: [ipc.arguments_max][:0]const u8 = undefined;
    // More than the socket takes is refused as it refuses them: cut, a
    // different command ran.
    const given_count: usize = @intCast(@max(argc - 1, 0));
    if (given_count > arguments.len) return usage(&.{ .command_line = command_line });
    var arguments_count: usize = 0;
    // From 1: without the program's name.
    var argv_index: usize = 1;
    while (argv_index < argc and arguments_count < arguments.len) : (argv_index += 1) {
        arguments[arguments_count] = std.mem.span(argv[argv_index] orelse continue);
        arguments_count += 1;
    }
    return run(arguments[0..arguments_count], &.{ .command_line = command_line });
}

/// Every invocation through the socket.
fn socketCallback(
    arguments: []const [:0]const u8,
    payload: []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) u8 {
    os.assertMainThread();
    const status = run(
        arguments,
        &.{ .socket = .{ .stdout = stdout, .stderr = stderr, .payload = payload } },
    );
    return std.math.cast(u8, status) orelse 1;
}

const status_ok: c_int = 0;
const status_failed: c_int = 1;
const status_usage: c_int = 2;
/// --dmenu and extension jobs answer when they finish, through the
/// GApplicationCommandLine that lumen-gtk holds open; its exit status is
/// set then.
const status_answered_later: c_int = 1;

/// What one invocation asks for, parsed and checked before anything runs.
const Request = union(enum) {
    /// Answered at once; flags after it are not read (`--dump --view x`
    /// dumps).
    now: Now,
    /// Everything else, once all flags are read: what the window does.
    window: Window,

    const Now = union(enum) {
        dump,
        key: [:0]const u8,
        stats,
        /// Types into the search bar of the view shown (tests).
        text: [:0]const u8,
        reload,
        help,
        version,
        quit,
        clip_store,
    };

    const Window = struct {
        mode: enum { toggle, show, hide, daemon } = .toggle,
        view: ?Ui.View = null,
        command: ?[]const u8 = null,
        query: ?[*:0]const u8 = null,
        dmenu: bool = false,
        prompt: ?[]const u8 = null,
        extension_job: ?enum { install, update, uninstall } = null,
        /// The repository to install, or the extension to update or remove.
        extension_name: ?[]const u8 = null,
        install_as: ?[]const u8 = null,
    };
};

comptime {
    for (std.enums.values(Ui.View)) |view| {
        std.debug.assert(cli.validView(@tagName(view)) == (view != .ext));
    }
}

/// `arguments` (without the program's name) as a Request; null when they are
/// not a valid command line. Pure: it neither reads nor changes the UI.
fn parseRequest(arguments: []const [:0]const u8) ?Request {
    if (arguments.len > ipc.arguments_max) return null;
    var window: Request.Window = .{};
    var argument_index: usize = 0;
    while (argument_index < arguments.len) : (argument_index += 1) {
        const flag = cli.parse(arguments[argument_index]) orelse return null;
        const value: [:0]const u8 = switch (cli.specs.get(flag).value) {
            .none => "",
            .required => value: {
                if (argument_index + 1 == arguments.len) return null;
                argument_index += 1;
                break :value arguments[argument_index];
            },
            // An optional value is taken only when the next argument is
            // not itself a flag ("--update --quit" updates every extension).
            .optional => value: {
                if (argument_index + 1 == arguments.len) break :value "";
                if (std.mem.startsWith(u8, arguments[argument_index + 1], "-")) break :value "";
                argument_index += 1;
                break :value arguments[argument_index];
            },
        };
        switch (flag) {
            .dump => return .{ .now = .dump },
            .key => return .{ .now = .{ .key = value } },
            .stats => return .{ .now = .stats },
            .text => return .{ .now = .{ .text = value } },
            .reload => return .{ .now = .reload },
            .help => return .{ .now = .help },
            // What `lumen --version` compares with its own.
            .version => return .{ .now = .version },
            .quit => return .{ .now = .quit },
            .clip_store => return .{ .now = .clip_store },
            .install => {
                window.extension_job = .install;
                window.extension_name = value;
            },
            .uninstall => {
                window.extension_job = .uninstall;
                window.extension_name = value;
            },
            .update => {
                window.extension_job = .update;
                // The name is optional: without it, every git extension.
                window.extension_name = if (value.len > 0) value else null;
            },
            .as => window.install_as = value,
            .dmenu => window.dmenu = true,
            .prompt => window.prompt = value,
            .command => window.command = value,
            .daemon => window.mode = .daemon,
            .show => window.mode = .show,
            .hide => window.mode = .hide,
            .toggle => window.mode = .toggle,
            .query => window.query = value.ptr,
            .view => {
                const view = std.meta.stringToEnum(Ui.View, value) orelse return null;
                // An extension's view opens with --command.
                if (view == .ext) return null;
                window.view = view;
            },
        }
    }
    return .{ .window = window };
}

fn run(arguments: []const [:0]const u8, reply: *const Reply) c_int {
    const request = parseRequest(arguments) orelse return usage(reply);
    return switch (request) {
        .now => |now| runNow(now, reply),
        .window => |window| runWindow(window, reply),
    };
}

fn runNow(now: Request.Now, reply: *const Reply) c_int {
    switch (now) {
        .help => return printed(reply.print(cli.usage)),
        .version => return printed(reply.print(version_line)),
        .quit => {
            if (daemon.app) |app| c.g_application_quit(app);
            return status_ok;
        },
        .clip_store => {
            const payload = reply.payloadBytes() orelse return usage(reply);
            return if (storeClip(payload)) status_ok else status_failed;
        },
        else => {},
    }
    const ui = readyUi() orelse return status_failed;
    switch (now) {
        .dump => {
            const text = ui.dump(ui.gpa) catch return status_failed;
            defer ui.gpa.free(text);
            return printed(reply.print(text));
        },
        .stats => {
            const text = stats.report(ui.gpa, ui.files, ui.contents) catch return status_failed;
            defer ui.gpa.free(text);
            return printed(reply.print(text));
        },
        .key => |key| {
            if (!ui.injectKey(key)) return usage(reply);
            return status_ok;
        },
        .text => |text| {
            ui.setEntryText(text);
            return status_ok;
        },
        .reload => {
            Ui.ext_view.reload(ui);
            return status_ok;
        },
        .help, .version, .quit, .clip_store => unreachable,
    }
}

fn printed(ok: bool) c_int {
    return if (ok) status_ok else status_failed;
}

fn runWindow(window: Request.Window, reply: *const Reply) c_int {
    const ui = readyUi() orelse return status_failed;
    if (window.extension_job != null or window.dmenu) {
        const command_line = reply.commandLine() orelse {
            reply.printErr("lumen: --dmenu and installs go through lumen-gtk\n");
            return status_failed;
        };
        // The job or the dmenu session holds `command_line` until it ends.
        if (window.extension_job) |job| {
            const caller = glib.CommandLine.fromRaw(command_line);
            switch (job) {
                .install => {
                    const url = window.extension_name.?;
                    Ui.installer.install(ui, caller, url, window.install_as);
                },
                .update => Ui.installer.update(ui, caller, window.extension_name),
                .uninstall => Ui.installer.uninstall(ui, caller, window.extension_name.?),
            }
        } else {
            Ui.dmenu.start(ui, glib.CommandLine.fromRaw(command_line), window.prompt, window.query);
        }
        return status_answered_later;
    }
    if (window.command) |command_id| {
        if (Ui.ext_view.openTarget(ui, command_id, window.query)) return status_ok;
        if (ui.ext_registry == null and ui.ext_host != null) {
            if (reply.commandLine()) |command_line| {
                if (Ui.ext_view.deferCommand(ui, glib.CommandLine.fromRaw(command_line), command_id, window.query)) {
                    return status_answered_later;
                }
            } else {
                Ui.ext_view.ensureInitialRegistry(ui);
                if (Ui.ext_view.openTarget(ui, command_id, window.query)) return status_ok;
            }
        }
        var message_buffer: [256]u8 = undefined;
        const message = Ui.ext_view.commandFailureMessage(
            ui.ext_registry,
            command_id,
            &message_buffer,
        );
        reply.printErr(message);
        return status_failed;
    }
    // A view or a query always means "show me this".
    const show = window.view != null or window.query != null;
    switch (if (show) .show else window.mode) {
        .daemon => {},
        .hide => ui.hide(),
        .show => ui.showWith(window.view orelse .root, window.query),
        .toggle => ui.toggle(),
    }
    return status_ok;
}

fn usage(reply: *const Reply) c_int {
    reply.printErr(cli.usage);
    return status_usage;
}

fn shutdownCallback(_: *c.GtkApplication, _: ?*anyopaque) callconv(.c) void {
    os.assertMainThread();
    daemon.shutting_down.store(true, .release);
    // The socket, and the clients still connected to it.
    ipc_server.shutdown();
    if (daemon.clipboard_watcher.pid) |pid| _ = c.kill(pid, c.SIGTERM);
    hypr.shutdown();
    const ui = readyUi() orelse return;
    ui.removeSources();
    Ui.ext_view.shutdown(ui);
    // Saves what the index learned this session, so it is there tomorrow.
    if (ui.content_search) |content_search| {
        ui.content_search = null;
        content_search.shutdown();
    }
    if (ui.contents) |content_service| {
        ui.contents = null;
        content_service.shutdown();
    }
    if (ui.files) |file_service| {
        ui.files = null;
        file_service.shutdown();
    }
    // Last: nothing above reads the history or the ranking any more.
    ui.db.close();
    daemon.ui = null;
}

/// Content results a query shows at most.
const content_results_max = 50;

/// $HOME, indexed in the background; searchable at once from the mapped
/// snapshot in $XDG_CACHE_HOME/lumen/files.idx.
fn startFileIndex(ui: *Ui) void {
    const home = std.mem.span(c.g_get_home_dir());
    const cache_home = std.mem.span(c.g_get_user_cache_dir());
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const index_format = "{s}/lumen/files.idx";
    const index_path = std.mem.print(&path_buffer, index_format, .{cache_home}) catch return;
    const file_service = index.Service.start(ui.gpa, ui.io, home, index_path) catch |err| {
        log.warn("file index: {t}", .{err});
        return;
    };
    ui.files = file_service;
    const cache_dir = std.mem.print(&path_buffer, "{s}/lumen", .{cache_home}) catch return;
    // The content index borrows thread pools the file index keeps for it:
    // sharing the file index's own froze the UI behind content work. It
    // asks the file index (`names`) whether a full listing is needed again.
    const content_service = index.ContentService.startWith(
        ui.gpa,
        ui.io,
        home,
        cache_dir,
        file_service.contentPools(),
        .{
            .names = file_service,
            .on_published = .{ .callback = &onContentIndexPublished },
        },
    ) catch |err| {
        log.warn("content index: {t}", .{err});
        return;
    };
    ui.contents = content_service;
    // Without it, content queries run on the UI thread (still correct).
    ui.content_search = Ui.ContentSearch.start(
        ui.gpa,
        ui.io,
        content_service,
        content_results_max,
        &Ui.onContentResult,
        ui,
    ) catch |err| blk: {
        log.warn("content search worker: {t}", .{err});
        break :blk null;
    };
}

fn onContentIndexPublished(_: ?*anyopaque) void {
    if (daemon.shutting_down.load(.acquire)) return;
    if (daemon.content_index_idle_queued.swap(true, .acq_rel)) return;
    if (c.g_idle_add(&contentIndexPublishedIdle, null) == 0) {
        daemon.content_index_idle_queued.store(false, .release);
    }
}

fn contentIndexPublishedIdle(_: ?*anyopaque) callconv(.c) c.gboolean {
    os.assertMainThread();
    daemon.content_index_idle_queued.store(false, .release);
    if (daemon.shutting_down.load(.acquire)) return 0;
    const ui = readyUi() orelse return 0;
    if (ui.view == .contents and c.gtk_widget_get_visible(@ptrCast(ui.window)) != 0) {
        ui.refresh();
    }
    return 0;
}

fn dbPath() ?[*:0]u8 {
    const end: ?*const anyopaque = null;
    const data_dir = c.g_build_filename(c.g_get_user_data_dir(), "lumen", end);
    defer c.g_free(data_dir);
    if (c.g_mkdir_with_parents(data_dir, 0o700) != 0) return null;
    // Owner-only even if it already existed (made by hand or by another
    // tool), without following symlinks.
    os.makePrivate(std.mem.span(data_dir));
    return c.g_build_filename(data_dir, "lumen.db", end);
}

/// `wl-paste --watch lumen --clip-store`: one short-lived process per copy.
/// The watcher dies with us (PR_SET_PDEATHSIG) so restarts never pile up.
/// DO_NOT_REAP_CHILD matters: without it GLib double-forks, the watcher's
/// parent is a helper that exits at once, and the death signal fires.
fn startClipboardWatcher() void {
    os.assertMainThread();
    const watcher = &daemon.clipboard_watcher;
    assert(!watcher.running());
    const self_exe = c.g_file_read_link("/proc/self/exe", null) orelse return;
    defer c.g_free(self_exe);
    var client_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var argv = [_:null]?[*:0]const u8{
        "wl-paste",
        "--type",
        "text",
        "--watch",
        clipboardClientPath(&client_buffer, self_exe),
        "--clip-store",
    };
    var pid: c.GPid = undefined;
    var err: ?*c.GError = null;
    // The child checks it is still ours once the death signal is armed.
    const parent_pid: usize = @intCast(std.os.linux.getpid());
    const spawned = c.g_spawn_async(
        null,
        @ptrCast(&argv),
        null,
        c.G_SPAWN_SEARCH_PATH | c.G_SPAWN_DO_NOT_REAP_CHILD,
        &dieWithParent,
        @ptrFromInt(parent_pid),
        &pid,
        &err,
    ) != 0;
    if (!spawned) {
        proc.warnError(.main, err, "clipboard watcher", .{});
        return;
    }
    watcher.pid = pid;
    watcher.started_ns = stats.now();
    _ = c.g_child_watch_add(pid, &clipboardWatcherExitCallback, null);
}

/// Prefer the small `lumen` client beside this binary: wl-paste runs it
/// once per copy, and lumen-gtk would load GTK each time.
fn clipboardClientPath(path_buffer: []u8, self_exe: [*:0]const u8) [*:0]const u8 {
    const self_dir = std.Io.Dir.path.dirname(std.mem.span(self_exe)) orelse "/";
    const client = std.mem.printSentinel(path_buffer, "{s}/lumen", .{self_dir}, 0) catch
        return self_exe;
    if (std.os.linux.access(client.ptr, std.os.linux.X_OK) != 0) return self_exe;
    return client.ptr;
}

fn clipboardWatcherExitCallback(pid: c.GPid, status: c_int, _: ?*anyopaque) callconv(.c) void {
    c.g_spawn_close_pid(pid);
    const watcher = &daemon.clipboard_watcher;
    if (watcher.pid == pid) watcher.pid = null;
    // Stopped on purpose: shutting down, or history turned off.
    if (daemon.shutting_down.load(.acquire)) return;
    const ui = readyUi() orelse return;
    if (!ui.settings.clipboard) return;
    if (stats.now() - watcher.started_ns > ClipboardWatcher.healthy_after_ns) {
        watcher.backoff_ms = ClipboardWatcher.backoff_ms_min;
    }
    log.warn(
        "clipboard watcher exited ({d}); restarting in {d} ms",
        .{ status, watcher.backoff_ms },
    );
    _ = c.g_timeout_add(watcher.backoff_ms, &clipboardWatcherRestartCallback, null);
    watcher.backoff_ms = @min(watcher.backoff_ms * 2, ClipboardWatcher.backoff_ms_max);
}

fn clipboardWatcherRestartCallback(_: ?*anyopaque) callconv(.c) c.gboolean {
    // Meanwhile Settings may have turned the history off, or on again
    // (which started a watcher of its own).
    if (daemon.shutting_down.load(.acquire)) return 0;
    if (daemon.clipboard_watcher.running()) return 0;
    const ui = readyUi() orelse return 0;
    if (ui.settings.clipboard) startClipboardWatcher();
    return 0;
}

/// Clipboard History on/off in Settings starts or stops the watcher.
fn settingsChangedCallback() void {
    if (c.g_getenv(ipc.env.test_mode) != null) return;
    if (daemon.shutting_down.load(.acquire)) return;
    const ui = readyUi() orelse return;
    // Until init.lua's settings arrive, the file's are not the ones in
    // effect: the first registry calls here again (MYP-568).
    if (effectiveSettingsPending(ui)) return;
    const watcher = &daemon.clipboard_watcher;
    if (ui.settings.clipboard) {
        if (!watcher.running()) {
            watcher.backoff_ms = ClipboardWatcher.backoff_ms_min;
            startClipboardWatcher();
        }
    } else {
        if (watcher.pid) |pid| _ = c.kill(pid, c.SIGTERM);
    }
}

/// In the child, between fork and exec. The signal only comes for a death
/// after prctl: a daemon that died before it left the watcher an orphan,
/// next to the one the following daemon starts (MYP-464). Its parent is
/// then another process, and the child goes instead.
fn dieWithParent(parent_pid: ?*anyopaque) callconv(.c) void {
    _ = c.prctl(c.PR_SET_PDEATHSIG, @as(c_ulong, c.SIGTERM));
    const expected: std.os.linux.pid_t = @intCast(@intFromPtr(parent_pid));
    if (std.os.linux.getppid() != expected) std.os.linux.exit_group(1);
}

fn prewarmCallback(_: ?*anyopaque) callconv(.c) c.gboolean {
    if (readyUi()) |ui| ui.prewarm();
    return 0;
}

fn testWatchdogCallback(_: ?*anyopaque) callconv(.c) c.gboolean {
    log.warn("test instance alive for {d} s: quitting", .{test_instance_lifetime_s});
    if (daemon.app) |app| c.g_application_quit(app);
    return 0;
}

fn storeClipInto(
    db: *Db,
    enabled: bool,
    keep: u32,
    now_s: i64,
    content: []const u8,
) bool {
    if (!enabled) return true;
    if (!std.unicode.utf8ValidateSlice(content)) return true;
    db.addClip(content, now_s, keep) catch |err| {
        log.warn("clipboard: {t}", .{err});
        return false;
    };
    return true;
}

/// Whether init.lua's settings (lumen.set) are still on their way: the
/// extension host is loading it and has not delivered its first registry.
fn effectiveSettingsPending(ui: *const Ui) bool {
    return ui.ext_host != null and ui.ext_registry == null;
}

/// Stores a copy handed over the socket by `lumen --clip-store`.
fn storeClip(content: []const u8) bool {
    const ui = readyUi() orelse return false;
    // With the history off or shorter in init.lua, the file's values would
    // store the copy or trim the history to them (MYP-568): the first
    // registry is waited for, as a `--command` at startup does.
    if (effectiveSettingsPending(ui)) Ui.ext_view.ensureInitialRegistry(ui);
    // settings.conf is read again when the window opens; a hand edit that
    // turns the history off applies to the next copy already (MYP-448).
    const stamp = settings_mod.Stamp.of(ui.settings_path.ptr);
    if (!stamp.eql(ui.settings_stamp)) ui_config.reloadSettings(ui);
    return storeClipInto(
        &ui.db,
        ui.settings.clipboard,
        ui.settings.clipboard_keep,
        os.nowSeconds(),
        content,
    );
}

/// `lumen-gtk --clip-store`, when no daemon took the copy: straight into the
/// database.
fn clipStore(init: std.process.Init) !void {
    // wl-clipboard tells us about password managers and cleared selections.
    if (init.environ_map.get(ipc.env.clipboard_state)) |state| {
        if (!ipc.keepsCopy(state)) return;
    }
    var stdin_buffer: [stdin_buffer_bytes]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(init.io, &stdin_buffer);
    // Larger copies are not kept (images, huge selections).
    const content = stdin.interface.allocRemaining(
        init.gpa,
        .limited(Db.clip_bytes_max),
    ) catch |err| switch (err) {
        error.StreamTooLong => return,
        error.ReadFailed => return stdin.err.?,
        else => |read_error| return read_error,
    };
    defer init.gpa.free(content);
    if (!std.unicode.utf8ValidateSlice(content)) return;

    // History off in Settings (a copy can race the watcher being stopped).
    var settings_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const settings_path = try std.mem.printSentinel(
        &settings_path_buffer,
        "{s}/lumen/settings.conf",
        .{std.mem.span(c.g_get_user_config_dir())},
        0,
    );
    var settings = Settings.load(init.gpa, settings_path);
    defer settings.deinit();
    if (!settings.clipboard) return;

    const path = dbPath() orelse return error.DataDir;
    defer c.g_free(path);
    var db = try Db.open(std.mem.span(path));
    defer db.close();
    // This process does not run init.lua, whose lumen.set may keep more
    // than the file says: trimming to the file's value deleted those
    // entries for good (MYP-568). The daemon trims at its next copy.
    try db.addClip(content, os.nowSeconds(), Db.clip_entries_max);
}

test "requests: flags in order, values, and what is refused" {
    const expectEqual = std.testing.expectEqual;
    const window = parseRequest(&.{ "--view", "clipboard", "--query", "foo" }).?.window;
    try expectEqual(Ui.View.clipboard, window.view.?);
    try std.testing.expectEqualStrings("foo", std.mem.span(window.query.?));

    // A flag answered at once ends the parse: what follows is not read.
    try std.testing.expect(parseRequest(&.{ "--dump", "--view", "nope" }).?.now == .dump);
    // An optional value is not the next flag: --update alone, then --quit.
    try std.testing.expect(parseRequest(&.{ "--update", "--quit" }).?.now == .quit);
    const update = parseRequest(&.{ "--update", "notes" }).?.window;
    try std.testing.expectEqualStrings("notes", update.extension_name.?);

    try std.testing.expect(parseRequest(&.{"--bogus"}) == null);
    try std.testing.expect(parseRequest(&.{"--key"}) == null);
    try std.testing.expect(parseRequest(&.{ "--view", "ext" }) == null);
    try std.testing.expect(parseRequest(&.{ "--view", "nope", "--dump" }) == null);
    try std.testing.expect(parseRequest(&.{}).?.window.mode == .toggle);
}

test "numbers use a decimal point under a comma-decimal locale" {
    const comma_locales = [_][*:0]const u8{
        "de_DE.UTF-8", "de_DE.utf8", "es_ES.UTF-8", "es_ES.utf8", "fr_FR.UTF-8", "fr_FR.utf8",
    };
    defer _ = c.setlocale(c.LC_ALL, "C");
    // As GTK does at startup, with a locale that writes 1,5.
    const found = for (comma_locales) |locale| {
        if (c.setlocale(c.LC_ALL, locale) == null) continue;
        if (c.localeconv().decimal_point[0] == ',') break true;
    } else false;
    if (!found) return error.SkipZigTest;
    useCNumbers();
    // What Lua's tostring and tonumber go by (lua_getlocaledecpoint).
    try std.testing.expectEqual('.', c.localeconv().decimal_point[0]);
}

test "requestsHelp distinguishes help flag from option values" {
    try std.testing.expect(requestsHelp(&.{"--help"}));
    try std.testing.expect(requestsHelp(&.{ "--show", "--help" }));
    try std.testing.expect(requestsHelp(&.{ "--update", "--help" }));
    try std.testing.expect(requestsHelp(&.{ "--query", "--help", "--help" }));
    try std.testing.expect(!requestsHelp(&.{ "--show", "--query", "--help" }));
    try std.testing.expect(!requestsHelp(&.{ "--dmenu", "--prompt", "--help" }));
}

test {
    _ = @import("ipc.zig");
    _ = @import("sys/Db.zig");
    _ = @import("sys/proc.zig");
    _ = @import("sys/ipc_server.zig");
    _ = @import("sys/hypr.zig");
    _ = @import("sys/session_env.zig");
    _ = @import("ui/Ui.zig");
    _ = @import("ui/ContentSearch.zig");
    _ = @import("ui/labels.zig");
    _ = @import("ui/widgets.zig");
    _ = @import("ui/settings_view.zig");
    _ = @import("ui/file_results.zig");
    _ = @import("ui/detail_pane.zig");
    _ = @import("ui/backdrop.zig");
    _ = @import("ui/keyboard.zig");
    _ = @import("actions.zig");
    _ = @import("settings.zig");
    _ = @import("ui/themes.zig");
}

test {
    _ = @import("ui/logos.zig");
    _ = @import("ui/image_size.zig");
    _ = @import("providers/Apps.zig");
    _ = @import("cli.zig");
    _ = @import("ext/api.zig");
    _ = @import("ext/Host.zig");
    _ = @import("ui/ext_view.zig");
    _ = @import("ui/installer.zig");
    _ = @import("layout.zig");
    _ = @import("providers/scripts.zig");
    _ = @import("stats.zig");
}

test "the views the usage lists open" {
    var views = std.mem.tokenizeAny(u8, cli.views, ", \n");
    while (views.next()) |view| {
        try std.testing.expect(std.meta.stringToEnum(Ui.View, view) != null);
    }
}

/// The wait status of `/bin/sh -c "exit 0"` run with `dieWithParent`
/// expecting `parent_pid`.
fn spawnStatusExpecting(parent_pid: usize) !c_int {
    var argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", "exit 0" };
    var wait_status: c_int = -1;
    var err: ?*c.GError = null;
    const spawned = c.g_spawn_sync(
        null,
        @ptrCast(&argv),
        null,
        0,
        &dieWithParent,
        @ptrFromInt(parent_pid),
        null,
        null,
        &wait_status,
        &err,
    ) != 0;
    if (!spawned) {
        if (err) |spawn_error| c.g_error_free(spawn_error);
        return error.SpawnFailed;
    }
    return wait_status;
}

test "a watcher whose parent is not the daemon that started it goes (MYP-464)" {
    const ours: usize = @intCast(std.os.linux.getpid());
    try std.testing.expectEqual(@as(c_int, 0), try spawnStatusExpecting(ours));
    // As if the daemon had died before prctl: the child exits before exec.
    try std.testing.expect(try spawnStatusExpecting(ours + 1) != 0);
}

test "storeClipInto fails on SQLite write lock and succeeds on intentional skips" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try os.tmpDirPath(&tmp, &dir_buf);
    var db_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&db_path_buf, "{s}/lumen.db", .{dir}, 0);

    var locker = try Db.open(db_path);
    defer locker.close();
    var writer = try Db.openWith(db_path, .{ .busy_timeout_ms = 50 });
    defer writer.close();

    // Disabled clipboard or invalid UTF-8 or blank skips succeed without touching SQLite.
    try std.testing.expect(storeClipInto(&writer, false, 100, 10, "ignored"));
    try std.testing.expect(storeClipInto(&writer, true, 100, 10, "\xff"));
    try std.testing.expect(storeClipInto(&writer, true, 100, 10, ""));

    // Holding an exclusive lock makes real writes fail and return false.
    try locker.exec("BEGIN EXCLUSIVE;");
    try std.testing.expect(!storeClipInto(&writer, true, 100, 10, "hello clip"));
    try locker.exec("COMMIT;");

    // Once unlocked, writing succeeds.
    try std.testing.expect(storeClipInto(&writer, true, 100, 10, "hello clip"));
}

test "parseRequest enforces arguments_max, handles --show --version/--clip-store, and clears update name" {
    var too_many: [ipc.arguments_max + 1][:0]const u8 = @splat("--show");
    try std.testing.expect(parseRequest(&too_many) == null);

    const ver = parseRequest(&.{ "--show", "--version" }).?;
    try std.testing.expectEqual(Request{ .now = .version }, ver);

    const clip = parseRequest(&.{ "--show", "--clip-store" }).?;
    try std.testing.expectEqual(Request{ .now = .clip_store }, clip);

    const upd = parseRequest(&.{ "--install", "https://example.com/ext.git", "--update" }).?;
    try std.testing.expectEqual(@as(?[]const u8, null), upd.window.extension_name);
}
