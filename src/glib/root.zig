//! Idiomatic Zig wrappers over GLib, GIO, D-Bus, subprocesses and GDK keys.

pub const loop = @import("loop.zig");
pub const env = @import("env.zig");
pub const gio = @import("gio.zig");
pub const spawn = @import("spawn.zig");
pub const dbus = @import("dbus.zig");
pub const keys = @import("keys.zig");
pub const io = @import("io.zig");
pub const app = @import("app.zig");
pub const datetime = @import("datetime.zig");
pub const text = @import("text.zig");
const errors = @import("error.zig");

pub const warnError = errors.warnError;
pub const Error = errors.Error;
pub const OwnedString = errors.OwnedString;

pub const AppInfo = gio.AppInfo;
pub const DesktopAppInfo = gio.DesktopAppInfo;
pub const AppList = gio.AppList;
pub const Icon = gio.Icon;
pub const LaunchContext = gio.LaunchContext;
pub const File = gio.File;
pub const Subprocess = spawn.Subprocess;
pub const SubprocessFlags = spawn.SubprocessFlags;
pub const SubprocessHandle = spawn.SubprocessHandle;
pub const SubprocessLauncher = spawn.SubprocessLauncher;
pub const Cancellable = io.Cancellable;
pub const InputStream = io.InputStream;
pub const CommandLine = app.CommandLine;
pub const TimeZone = datetime.TimeZone;
pub const DateTime = datetime.DateTime;

test {
    const std = @import("std");
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(errors);
    std.testing.refAllDecls(loop);
    std.testing.refAllDecls(env);
    std.testing.refAllDecls(gio);
    std.testing.refAllDecls(spawn);
    std.testing.refAllDecls(dbus);
    std.testing.refAllDecls(keys);
    std.testing.refAllDecls(io);
    std.testing.refAllDecls(app);
    std.testing.refAllDecls(datetime);
    std.testing.refAllDecls(text);
}
