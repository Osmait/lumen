//! The Linux calls Lumen makes itself, straight through `std.os.linux`. No
//! libc, so the static `lumen` client uses it too.
//!
//! Callers see one namespace (`os.openDir`, `os.monotonicNs`); the code is
//! grouped by topic, one file each:
//!
//! - `syscall.zig`: a raw result checked into `Error`; closing a descriptor,
//!   or every one above the standard streams at the next exec.
//! - `stat.zig`: what a path is (kind, size, mtime) and whether it changed.
//! - `folder.zig`: folders read straight from getdents64, made, owner-only.
//! - `file.zig`: regular files read and written whole, replaced atomically,
//!   grown in place, mapped.
//! - `mapguard.zig`: those mappings kept alive when another process
//!   truncates the file (SIGBUS).
//! - `mounts.zig`: mount points, and whose file system can hang a `stat`.
//! - `time.zig`: clocks and sleeping.
//! - `wait.zig`: waiting on a descriptor or for a child to exit.
//! - `unix.zig`: Unix sockets, reads and writes with a deadline.
//! - `child.zig`: programs run to a deadline, fed stdin, output collected.
//! - `sandbox.zig`: those run on untrusted input, confined.
//! - `test_dir.zig`: temporary folders for tests.

const std = @import("std");
const syscall = @import("syscall.zig");
const stat = @import("stat.zig");
const folder = @import("folder.zig");
const file = @import("file.zig");
const mounts = @import("mounts.zig");
const time = @import("time.zig");
const wait = @import("wait.zig");
const test_dir = @import("test_dir.zig");
const mapguard = @import("mapguard.zig");

pub const unix = @import("unix.zig");
pub const child = @import("child.zig");
pub const sandbox = @import("sandbox.zig");

pub const Error = syscall.Error;
pub const close = syscall.close;
pub const closeOnExecFrom3 = syscall.closeOnExecFrom3;

pub const Stamp = stat.Stamp;
pub const Kind = stat.Kind;
pub const kindOf = stat.kindOf;
pub const kindAt = stat.kindAt;
pub const existsAtNoFollow = stat.existsAtNoFollow;
pub const isRegular = stat.isRegular;
pub const exists = stat.exists;
pub const mtime = stat.mtime;
pub const Info = stat.Info;
pub const info = stat.info;

pub const openDir = folder.openDir;
pub const openDirNoFollow = folder.openDirNoFollow;
pub const openDirBeneath = folder.openDirBeneath;
pub const DirIter = folder.DirIter;
pub const subdirs = folder.subdirs;
pub const mkdirP = folder.mkdirP;
pub const makePrivate = folder.makePrivate;
pub const ensurePrivateDir = folder.ensurePrivateDir;
pub const openPrivateDir = folder.openPrivateDir;

pub const openRegular = file.openRegular;
pub const ensurePrivateFile = file.ensurePrivateFile;
pub const readHead = file.readHead;
pub const ReadUpToError = file.ReadUpToError;
pub const readUpTo = file.readUpTo;
pub const writeFile = file.writeFile;
pub const writeAll = file.writeAll;
pub const writeAllAt = file.writeAllAt;
pub const rename = file.rename;
pub const writeFileAtomic = file.writeFileAtomic;
pub const writeFileAtomicMapped = file.writeFileAtomicMapped;
pub const AtomicFile = file.AtomicFile;
pub const AppendFile = file.AppendFile;
pub const FileId = file.FileId;
pub const fdIdentity = file.fdIdentity;
pub const LockFile = file.LockFile;
pub const removeAbandonedTemporaries = file.removeAbandonedTemporaries;
pub const mapping_alignment_bytes = file.mapping_alignment_bytes;
pub const MappedBytes = file.MappedBytes;
pub const mapPrivate = file.mapPrivate;
pub const mapPrivateWithId = file.mapPrivateWithId;
pub const unmap = file.unmap;
pub const mappingDamaged = file.mappingDamaged;
pub const mappingPagesReplaced = mapguard.replacedPages;

pub const Mount = mounts.Mount;
pub const slowMounts = mounts.slowMounts;
pub const slowMountsIn = mounts.slowMountsIn;
pub const readMountinfo = mounts.readMountinfo;
pub const mountsIn = mounts.mountsIn;
pub const effectiveMounts = mounts.effectiveMounts;
pub const slowPaths = mounts.slowPaths;
pub const slowPathsUnder = mounts.slowPathsUnder;
pub const freeMounts = mounts.freeMounts;
pub const isAtOrBelow = mounts.isAtOrBelow;
pub const reachesMount = mounts.reachesMount;
pub const resolvePath = mounts.resolvePath;
pub const freeList = mounts.freeList;

pub const nowSeconds = time.nowSeconds;
pub const monotonicNs = time.monotonicNs;
pub const sleepUs = time.sleepUs;

pub const waitExit = wait.waitExit;
pub const waitExitCancelable = wait.waitExitCancelable;
pub const waitExitPolling = wait.waitExitPolling;
pub const openPidfd = wait.openPidfd;
pub const ChildState = wait.ChildState;
pub const childState = wait.childState;
pub const EventWait = wait.EventWait;
pub const waitEvents = wait.waitEvents;
pub const waitEventsTimeout = wait.waitEventsTimeout;
pub const waitServiceEvents = wait.waitServiceEvents;
pub const waitReadable = wait.waitReadable;
pub const pollUntil = wait.pollUntil;
pub const deadline_ns_none = wait.deadline_ns_none;
pub const Readiness = wait.Readiness;

pub const TestDir = test_dir.TestDir;
pub const tmpDirAbs = test_dir.tmpDirAbs;
pub const tmpDirPath = test_dir.tmpDirPath;

var main_thread_set: std.atomic.Value(bool) = .init(false);
var main_thread_id: std.Thread.Id = undefined;

/// Records the calling thread as the process main thread for `assertMainThread`.
pub fn setMainThread() void {
    main_thread_id = std.Thread.getCurrentId();
    main_thread_set.store(true, .release);
}

/// Resets the recorded main thread (for unit tests).
pub fn clearMainThreadForTest() void {
    main_thread_set.store(false, .release);
}

/// True when on the main thread (or before `setMainThread` has been called).
pub fn isMainThread() bool {
    if (!main_thread_set.load(.acquire)) return true;
    return main_thread_id == std.Thread.getCurrentId();
}

/// Asserts that main-thread-only singletons are not touched from worker threads.
pub fn assertMainThread() void {
    std.debug.assert(isMainThread());
}

test "main-thread guard rejects calls from worker threads" {
    setMainThread();
    defer clearMainThreadForTest();
    try std.testing.expect(isMainThread());

    var worker_is_main = std.atomic.Value(bool).init(true);
    const Worker = struct {
        fn run(flag: *std.atomic.Value(bool)) void {
            flag.store(isMainThread(), .release);
        }
    };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker_is_main});
    thread.join();
    try std.testing.expect(!worker_is_main.load(.acquire));
}

test {
    std.testing.refAllDecls(@This());
    // Each topic file, so that its tests run too.
    std.testing.refAllDecls(syscall);
    std.testing.refAllDecls(stat);
    std.testing.refAllDecls(folder);
    std.testing.refAllDecls(file);
    std.testing.refAllDecls(mounts);
    std.testing.refAllDecls(time);
    std.testing.refAllDecls(wait);
    std.testing.refAllDecls(test_dir);
    std.testing.refAllDecls(mapguard);
}
