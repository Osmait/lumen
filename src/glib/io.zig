//! GIO async input stream and cancellable wrappers.

const c = @import("c");
const errors = @import("error.zig");

pub const Cancellable = struct {
    ptr: *c.GCancellable,

    pub fn new() Cancellable {
        return .{ .ptr = c.g_cancellable_new() };
    }

    pub fn cancel(self: Cancellable) void {
        c.g_cancellable_cancel(self.ptr);
    }

    pub fn unref(self: Cancellable) void {
        c.g_object_unref(self.ptr);
    }
};

pub const InputStream = struct {
    ptr: *c.GInputStream,

    pub const ReadResult = struct {
        bytes_read: isize,
        err: ?errors.Error,
    };

    pub fn raw(self: InputStream) *c.GInputStream {
        return self.ptr;
    }

    pub fn memoryInputStreamFromData(data: []const u8) InputStream {
        return .{
            .ptr = c.g_memory_input_stream_new_from_data(data.ptr, @intCast(data.len), null),
        };
    }

    pub fn close(self: InputStream) void {
        _ = c.g_input_stream_close(self.ptr, null, null);
    }

    pub fn unref(self: InputStream) void {
        c.g_object_unref(self.ptr);
    }

    /// Reads up to `count` bytes asynchronously and calls `on_done(context, chunk)`
    /// on the main context. The chunk slice is only valid for the duration of
    /// `on_done`. Errors are treated as empty EOF.
    pub fn readBytesAsync(
        self: InputStream,
        count: usize,
        cancellable: ?Cancellable,
        comptime T: type,
        context: *T,
        comptime on_done: fn (*T, []const u8) void,
    ) void {
        const Trampoline = struct {
            fn call(
                source: ?*c.GObject,
                async_result: *c.GAsyncResult,
                data: ?*anyopaque,
            ) callconv(.c) void {
                const stream: *c.GInputStream = @ptrCast(source.?);
                var err: ?*c.GError = null;
                const bytes = c.g_input_stream_read_bytes_finish(stream, async_result, &err);
                defer if (bytes) |received| c.g_bytes_unref(received);
                if (err) |gerror| c.g_error_free(gerror);

                var length: usize = 0;
                const received_data = if (bytes) |received|
                    c.g_bytes_get_data(received, &length)
                else
                    null;
                const chunk: []const u8 = if (received_data) |start| start[0..length] else "";
                const ctx: *T = @ptrCast(@alignCast(data.?));
                on_done(ctx, chunk);
            }
        };
        c.g_input_stream_read_bytes_async(
            self.ptr,
            count,
            0,
            if (cancellable) |cn| cn.ptr else null,
            &Trampoline.call,
            context,
        );
    }

    /// Reads asynchronously into `buffer` and hands `ReadResult` (including any
    /// owned `Error`) to `on_done`.
    pub fn readAsync(
        self: InputStream,
        buffer: []u8,
        cancellable: ?Cancellable,
        comptime T: type,
        context: *T,
        comptime on_done: fn (*T, ReadResult) void,
    ) void {
        const Trampoline = struct {
            fn call(
                source: ?*c.GObject,
                async_result: *c.GAsyncResult,
                data: ?*anyopaque,
            ) callconv(.c) void {
                const stream: *c.GInputStream = @ptrCast(source.?);
                var err: ?*c.GError = null;
                const n = c.g_input_stream_read_finish(stream, async_result, &err);
                const ctx: *T = @ptrCast(@alignCast(data.?));
                on_done(ctx, .{
                    .bytes_read = n,
                    .err = if (err) |gerror| .{ .ptr = gerror } else null,
                });
            }
        };
        c.g_input_stream_read_async(
            self.ptr,
            buffer.ptr,
            buffer.len,
            c.G_PRIORITY_DEFAULT,
            if (cancellable) |cn| cn.ptr else null,
            &Trampoline.call,
            context,
        );
    }
};
