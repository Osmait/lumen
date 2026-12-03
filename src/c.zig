//! Hand-written bindings for the GLib/GIO/GTK4/gtk4-layer-shell calls Lumen
//! makes. Zig 0.16's translate-c could not digest GLib's headers (`_Pragma`
//! inside macros; 0.17's can), so only what is used is declared here; enum
//! values were checked against the installed headers. SQLite still goes through
//! translate-c (see src/sqlite.h).

// ---------------------------------------------------------------- types

pub const gboolean = c_int;
pub const GPid = c_int;
pub const GdkModifierType = c_uint;
pub const GdkFrameClock = opaque {};

pub const GError = extern struct {
    domain: u32,
    code: c_int,
    message: [*:0]u8,
};

pub const GList = extern struct {
    data: ?*anyopaque,
    next: ?*GList,
    prev: ?*GList,
};

pub const GdkRectangle = extern struct { x: c_int, y: c_int, width: c_int, height: c_int };

pub const graphene_rect_t = extern struct {
    origin: extern struct { x: f32, y: f32 },
    size: extern struct { width: f32, height: f32 },
};

// The structs above are copied by hand from the headers: their sizes, as
// the C compiler lays them out on x86_64 and aarch64, catch a field
// copied wrong.
comptime {
    const std = @import("std");
    std.debug.assert(@sizeOf(GError) == 8 + @sizeOf(usize));
    std.debug.assert(@sizeOf(GList) == 3 * @sizeOf(usize));
    std.debug.assert(@sizeOf(GdkRectangle) == 16);
    std.debug.assert(@sizeOf(graphene_rect_t) == 16);
}

pub const GObject = opaque {};
pub const GDir = opaque {};
pub const GDateTime = opaque {};
pub const GTimeZone = opaque {};
pub const GIcon = opaque {};
pub const GAppInfo = opaque {};
pub const GDesktopAppInfo = opaque {};
pub const GType = usize;
pub const GAppInfoMonitor = opaque {};
pub const GAppLaunchContext = opaque {};
pub const GApplication = opaque {};
pub const GApplicationCommandLine = opaque {};
pub const GListModel = opaque {};
pub const GSubprocess = opaque {};
pub const GOutputStream = opaque {};
pub const GInputStream = opaque {};
pub const GCancellable = opaque {};
pub const GAsyncResult = opaque {};
pub const GdkDisplay = opaque {};
pub const GdkMonitor = opaque {};
pub const GdkSurface = opaque {};
pub const GtkNative = opaque {};
pub const GdkAppLaunchContext = opaque {};
pub const GtkApplication = opaque {};
pub const GtkWidget = opaque {};
pub const GtkWindow = opaque {};
pub const GtkBox = opaque {};
pub const GtkLabel = opaque {};
pub const GtkImage = opaque {};
pub const GtkText = opaque {};
pub const GtkEditable = opaque {};
pub const GtkListBox = opaque {};
pub const GtkListBoxRow = opaque {};
pub const GtkOverlay = opaque {};
pub const GtkScrolledWindow = opaque {};
pub const GtkAdjustment = opaque {};
pub const GtkCssProvider = opaque {};
pub const GSettings = opaque {};
pub const GSettingsSchema = opaque {};
pub const GSettingsSchemaSource = opaque {};
pub const GtkStyleProvider = opaque {};
pub const GtkEventController = opaque {};
pub const GtkEventControllerKey = opaque {};
pub const GtkPicture = opaque {};
pub const GFile = opaque {};
pub const GBytes = opaque {};
pub const GdkTexture = opaque {};

pub const GCallback = *const fn () callconv(.c) void;
pub const GAsyncReadyCallback = *const fn (
    source: ?*GObject,
    result: *GAsyncResult,
    data: ?*anyopaque,
) callconv(.c) void;
pub const GDestroyNotify = *const fn (?*anyopaque) callconv(.c) void;
pub const GSpawnChildSetupFunc = *const fn (?*anyopaque) callconv(.c) void;
pub const GSourceFunc = *const fn (?*anyopaque) callconv(.c) gboolean;
pub const GPrintFunc = ?*const fn ([*:0]const u8) callconv(.c) void;
pub extern fn g_set_print_handler(func: GPrintFunc) GPrintFunc;

// ------------------------------------------------------------ constants

pub const G_APPLICATION_IS_LAUNCHER: c_int = 1 << 1;
pub const G_APPLICATION_HANDLES_COMMAND_LINE: c_int = 1 << 3;
pub const G_SPAWN_DO_NOT_REAP_CHILD: c_int = 1 << 1;
pub const G_SPAWN_SEARCH_PATH: c_int = 1 << 2;
pub const G_SPAWN_STDERR_TO_DEV_NULL: c_int = 1 << 4;
pub const G_PRIORITY_DEFAULT: c_int = 0;
pub const G_SUBPROCESS_FLAGS_NONE: c_int = 0;
pub const G_SUBPROCESS_FLAGS_STDIN_PIPE: c_int = 1 << 0;
pub const G_SUBPROCESS_FLAGS_STDOUT_PIPE: c_int = 1 << 2;
pub const G_SUBPROCESS_FLAGS_STDERR_MERGE: c_int = 1 << 6;

pub const GDK_SHIFT_MASK: GdkModifierType = 1 << 0;
pub const GDK_CONTROL_MASK: GdkModifierType = 1 << 2;
pub const GDK_ALT_MASK: GdkModifierType = 1 << 3;
pub const GDK_SUPER_MASK: GdkModifierType = 1 << 26;
pub const GDK_KEY_VoidSymbol: c_uint = 0xffffff;
pub extern fn gdk_keyval_from_name(name: [*:0]const u8) c_uint;
pub extern fn gdk_keyval_to_lower(keyval: c_uint) c_uint;

pub const GDK_KEY_BackSpace: c_uint = 0xff08;
pub const GDK_KEY_Return: c_uint = 0xff0d;
pub const GDK_KEY_Escape: c_uint = 0xff1b;
pub const GDK_KEY_Up: c_uint = 0xff52;
pub const GDK_KEY_Down: c_uint = 0xff54;
pub const GDK_KEY_Page_Up: c_uint = 0xff55;
pub const GDK_KEY_Page_Down: c_uint = 0xff56;
pub const GDK_KEY_KP_Enter: c_uint = 0xff8d;
pub const GDK_KEY_KP_Left: c_uint = 0xff96;
pub const GDK_KEY_KP_Up: c_uint = 0xff97;
pub const GDK_KEY_KP_Right: c_uint = 0xff98;
pub const GDK_KEY_KP_Down: c_uint = 0xff99;
pub const GDK_KEY_KP_Page_Up: c_uint = 0xff9a;
pub const GDK_KEY_KP_Page_Down: c_uint = 0xff9b;
pub const GDK_KEY_ISO_Lock: c_uint = 0xfe01;
pub const GDK_KEY_ISO_Level2_Latch: c_uint = 0xfe02;
pub const GDK_KEY_ISO_Level3_Shift: c_uint = 0xfe03;
pub const GDK_KEY_ISO_Level3_Latch: c_uint = 0xfe04;
pub const GDK_KEY_ISO_Level3_Lock: c_uint = 0xfe05;
pub const GDK_KEY_ISO_Group_Latch: c_uint = 0xfe06;
pub const GDK_KEY_ISO_Group_Lock: c_uint = 0xfe07;
pub const GDK_KEY_ISO_Level5_Shift: c_uint = 0xfe11;
pub const GDK_KEY_ISO_Level5_Latch: c_uint = 0xfe12;
pub const GDK_KEY_ISO_Level5_Lock: c_uint = 0xfe13;
pub const GDK_KEY_Mode_switch: c_uint = 0xff7e;
pub const GDK_KEY_Num_Lock: c_uint = 0xff7f;
pub const GDK_KEY_Shift_L: c_uint = 0xffe1;
pub const GDK_KEY_Control_L: c_uint = 0xffe3;
pub const GDK_KEY_Alt_L: c_uint = 0xffe9;
pub const GDK_KEY_Alt_R: c_uint = 0xffea;
pub const GDK_KEY_Super_L: c_uint = 0xffeb;
pub const GDK_KEY_Hyper_R: c_uint = 0xffee;
pub const GDK_KEY_C: c_uint = 0x43;
pub const GDK_KEY_X: c_uint = 0x58;
pub const GDK_KEY_c: c_uint = 0x63;
pub const GDK_KEY_F: c_uint = 0x46;
pub const GDK_KEY_f: c_uint = 0x66;
pub const GDK_KEY_O: c_uint = 0x4f;
pub const GDK_KEY_o: c_uint = 0x6f;
pub const GDK_KEY_j: c_uint = 0x6a;
pub const GDK_KEY_k: c_uint = 0x6b;
pub const GDK_KEY_n: c_uint = 0x6e;
pub const GDK_KEY_p: c_uint = 0x70;
pub const GDK_KEY_x: c_uint = 0x78;
pub const GDK_KEY_a: c_uint = 0x61;
pub const GDK_KEY_v: c_uint = 0x76;
pub const GDK_KEY_z: c_uint = 0x7a;
pub extern fn gdk_display_translate_key(
    display: *GdkDisplay,
    keycode: c_uint,
    state: GdkModifierType,
    group: c_int,
    keyval: ?*c_uint,
    effective_group: ?*c_int,
    level: ?*c_int,
    consumed: ?*GdkModifierType,
) gboolean;

pub const GTK_ALIGN_FILL: c_int = 0;
pub const GTK_ALIGN_START: c_int = 1;
pub const GTK_ALIGN_END: c_int = 2;
pub const GTK_ALIGN_CENTER: c_int = 3;
pub const GTK_ALIGN_BASELINE_FILL: c_int = 4;
pub const GTK_ALIGN_BASELINE_CENTER: c_int = 5;
pub const GTK_ORIENTATION_HORIZONTAL: c_int = 0;
pub const GTK_ORIENTATION_VERTICAL: c_int = 1;
pub const GTK_PHASE_CAPTURE: c_int = 1;
pub const GTK_POLICY_AUTOMATIC: c_int = 1;
pub const GTK_POLICY_NEVER: c_int = 2;
pub const GTK_SELECTION_SINGLE: c_int = 1;
pub const GTK_STYLE_PROVIDER_PRIORITY_USER: c_uint = 800;

pub const GTK_LAYER_SHELL_LAYER_OVERLAY: c_int = 3;
pub const GTK_LAYER_SHELL_EDGE_LEFT: c_int = 0;
pub const GTK_LAYER_SHELL_EDGE_RIGHT: c_int = 1;
pub const GTK_LAYER_SHELL_EDGE_TOP: c_int = 2;
pub const GTK_LAYER_SHELL_EDGE_BOTTOM: c_int = 3;
pub const GTK_LAYER_SHELL_KEYBOARD_MODE_NONE: c_int = 0;
pub const GTK_LAYER_SHELL_KEYBOARD_MODE_EXCLUSIVE: c_int = 1;

pub const GTK_CONTENT_FIT_SCALE_DOWN: c_int = 3;

pub const PANGO_ELLIPSIZE_NONE: c_int = 0;
pub const PANGO_ELLIPSIZE_START: c_int = 1;
pub const PANGO_ELLIPSIZE_END: c_int = 3;
pub const PANGO_WRAP_WORD_CHAR: c_int = 2;

pub const SIGHUP: c_int = 1;
pub const SIGINT: c_int = 2;
pub const SIGTERM: c_int = 15;

// ------------------------------------------------------------------ glib

pub extern fn g_free(memory: ?*anyopaque) void;
pub extern fn g_bytes_new_static(data: [*]const u8, size: usize) *GBytes;
pub extern fn g_bytes_unref(bytes: *GBytes) void;
pub extern fn g_strfreev(strings: ?[*]?[*:0]u8) void;
pub extern fn g_error_free(err: *GError) void;
pub extern fn g_get_real_time() i64;
pub extern fn g_get_user_config_dir() [*:0]const u8;
pub extern fn g_get_user_data_dir() [*:0]const u8;
pub extern fn g_get_user_cache_dir() [*:0]const u8;
pub extern fn g_get_home_dir() [*:0]const u8;
pub extern fn g_getenv(name: [*:0]const u8) ?[*:0]const u8;
pub extern fn g_markup_escape_text(text: [*]const u8, length: isize) [*:0]u8;
pub extern fn g_filename_to_uri(
    path: [*:0]const u8,
    hostname: ?[*:0]const u8,
    err: ?*?*GError,
) ?[*:0]u8;
pub extern fn g_build_filename(first: [*:0]const u8, ...) [*:0]u8;
pub extern fn g_mkdir_with_parents(path: [*:0]const u8, mode: c_int) c_int;
pub extern fn g_file_get_contents(
    path: [*:0]const u8,
    contents: *?[*:0]u8,
    length: ?*usize,
    err: ?*?*GError,
) gboolean;
pub extern fn g_file_read_link(path: [*:0]const u8, err: ?*?*GError) ?[*:0]u8;
pub extern fn g_find_program_in_path(program: [*:0]const u8) ?[*:0]u8;
pub extern fn g_dir_open(path: [*:0]const u8, flags: c_uint, err: ?*?*GError) ?*GDir;
pub extern fn g_dir_read_name(dir: *GDir) ?[*:0]const u8;
pub extern fn g_dir_close(dir: *GDir) void;
pub extern fn g_list_free_full(list: *GList, free_func: GDestroyNotify) void;
pub extern fn g_list_append(list: ?*GList, data: ?*anyopaque) *GList;
pub extern fn g_list_free(list: *GList) void;
pub extern fn g_bytes_new(data: ?*const anyopaque, size: usize) *GBytes;
pub const GChildWatchFunc = *const fn (GPid, c_int, ?*anyopaque) callconv(.c) void;
pub extern fn g_child_watch_add(pid: GPid, function: GChildWatchFunc, data: ?*anyopaque) c_uint;
pub extern fn g_spawn_close_pid(pid: GPid) void;
pub extern fn g_main_context_iteration(context: ?*anyopaque, may_block: gboolean) gboolean;
pub extern fn g_idle_add(function: GSourceFunc, data: ?*anyopaque) c_uint;
pub extern fn g_timeout_add_seconds(
    interval_s: c_uint,
    function: GSourceFunc,
    data: ?*anyopaque,
) c_uint;
pub extern fn g_timeout_add(interval_ms: c_uint, function: GSourceFunc, data: ?*anyopaque) c_uint;

pub extern fn g_spawn_async(
    working_directory: ?[*:0]const u8,
    argv: [*]const ?[*:0]const u8,
    envp: ?[*]const ?[*:0]const u8,
    flags: c_int,
    child_setup: ?GSpawnChildSetupFunc,
    user_data: ?*anyopaque,
    child_pid: ?*GPid,
    err: ?*?*GError,
) gboolean;
pub extern fn g_spawn_sync(
    working_directory: ?[*:0]const u8,
    argv: [*]const ?[*:0]const u8,
    envp: ?[*]const ?[*:0]const u8,
    flags: c_int,
    child_setup: ?GSpawnChildSetupFunc,
    user_data: ?*anyopaque,
    standard_output: ?*?[*:0]u8,
    standard_error: ?*?[*:0]u8,
    wait_status: ?*c_int,
    err: ?*?*GError,
) gboolean;

pub extern fn g_time_zone_new_local() *GTimeZone;
pub extern fn g_time_zone_new_identifier(identifier: ?[*:0]const u8) ?*GTimeZone;
pub extern fn g_time_zone_unref(tz: *GTimeZone) void;
pub extern fn g_date_time_new(
    tz: *GTimeZone,
    year: c_int,
    month: c_int,
    day: c_int,
    hour: c_int,
    minute: c_int,
    seconds: f64,
) ?*GDateTime;
pub extern fn g_date_time_new_now_local() ?*GDateTime;
pub extern fn g_date_time_new_local(
    year: c_int,
    month: c_int,
    day: c_int,
    hour: c_int,
    minute: c_int,
    seconds: f64,
) ?*GDateTime;
pub extern fn g_date_time_new_from_unix_utc(unix_time_s: i64) ?*GDateTime;
pub extern fn g_date_time_new_from_unix_local(unix_time_s: i64) ?*GDateTime;
pub extern fn g_date_time_to_timezone(date_time: *GDateTime, tz: *GTimeZone) ?*GDateTime;
pub extern fn g_date_time_add_days(date_time: *GDateTime, days: c_int) ?*GDateTime;
pub extern fn g_date_time_add_years(date_time: *GDateTime, years: c_int) ?*GDateTime;
pub extern fn g_date_time_unref(date_time: *GDateTime) void;
pub extern fn g_date_time_get_year(date_time: *GDateTime) c_int;
pub extern fn g_date_time_get_month(date_time: *GDateTime) c_int;
pub extern fn g_date_time_get_day_of_month(date_time: *GDateTime) c_int;
pub extern fn g_date_time_to_unix(date_time: *GDateTime) i64;
pub extern fn g_date_time_format(date_time: *GDateTime, format: [*:0]const u8) ?[*:0]u8;

// --------------------------------------------------------------- gobject

pub extern fn g_object_unref(object: ?*anyopaque) void;
pub extern fn g_object_set_data(object: *anyopaque, key: [*:0]const u8, data: ?*anyopaque) void;
pub extern fn g_object_get_data(object: *anyopaque, key: [*:0]const u8) ?*anyopaque;
pub const GClosureNotify = *const fn (data: ?*anyopaque, closure: ?*anyopaque) callconv(.c) void;
pub extern fn g_signal_connect_data(
    instance: *anyopaque,
    signal: [*:0]const u8,
    handler: GCallback,
    data: ?*anyopaque,
    destroy: ?GClosureNotify,
    flags: c_int,
) c_ulong;
pub extern fn g_signal_handler_disconnect(instance: *anyopaque, handler_id: c_ulong) void;

// ------------------------------------------------------------------- gio

pub extern fn g_app_info_get_all() ?*GList;
pub extern fn g_app_info_get_all_for_type(content_type: [*:0]const u8) ?*GList;
pub extern fn g_app_info_get_default_for_type(
    content_type: [*:0]const u8,
    must_support_uris: gboolean,
) ?*GAppInfo;
pub extern fn g_app_info_launch_uris(
    info: *GAppInfo,
    uris: ?*GList,
    context: ?*GAppLaunchContext,
    err: ?*?*GError,
) gboolean;
pub extern fn g_desktop_app_info_new(desktop_id: [*:0]const u8) ?*GDesktopAppInfo;
pub extern fn g_desktop_app_info_get_type() GType;
pub extern fn g_type_check_instance_is_a(instance: *anyopaque, iface_type: GType) gboolean;
pub extern fn g_type_class_ref(class_type: GType) *anyopaque;
pub extern fn g_type_class_unref(class: *anyopaque) void;
pub extern fn g_object_class_find_property(class: *anyopaque, name: [*:0]const u8) ?*anyopaque;
pub extern fn g_settings_schema_source_get_default() ?*GSettingsSchemaSource;
pub extern fn g_settings_schema_source_lookup(
    source: *GSettingsSchemaSource,
    schema_id: [*:0]const u8,
    recursive: gboolean,
) ?*GSettingsSchema;
pub extern fn g_settings_schema_has_key(schema: *GSettingsSchema, name: [*:0]const u8) gboolean;
pub extern fn g_settings_schema_unref(schema: *GSettingsSchema) void;
pub extern fn g_settings_new(schema_id: [*:0]const u8) *GSettings;
pub extern fn g_settings_get_string(settings: *GSettings, key: [*:0]const u8) [*:0]u8;
pub extern fn g_app_info_should_show(info: *GAppInfo) gboolean;
pub extern fn g_app_info_get_id(info: *GAppInfo) ?[*:0]const u8;
pub extern fn g_app_info_get_display_name(info: *GAppInfo) ?[*:0]const u8;
pub extern fn g_app_info_get_executable(info: *GAppInfo) ?[*:0]const u8;
pub extern fn g_app_info_get_icon(info: *GAppInfo) ?*GIcon;
pub extern fn g_app_info_launch(
    info: *GAppInfo,
    files: ?*GList,
    context: ?*GAppLaunchContext,
    err: ?*?*GError,
) gboolean;
pub extern fn g_app_info_monitor_get() *GAppInfoMonitor;
pub extern fn g_app_info_launch_default_for_uri(
    uri: [*:0]const u8,
    context: ?*GAppLaunchContext,
    err: ?*?*GError,
) gboolean;
pub extern fn g_content_type_guess(
    filename: ?[*:0]const u8,
    data: ?[*]const u8,
    size: usize,
    uncertain: ?*gboolean,
) ?[*:0]u8;
pub extern fn g_content_type_get_icon(content_type: [*:0]const u8) *GIcon;
pub extern fn g_content_type_get_description(content_type: [*:0]const u8) ?[*:0]u8;
pub extern fn g_content_type_is_a(content_type: [*:0]const u8, supertype: [*:0]const u8) gboolean;
pub extern fn g_file_new_for_path(path: [*:0]const u8) *GFile;
pub extern fn g_file_trash(file: *GFile, cancellable: ?*anyopaque, err: ?*?*GError) gboolean;
pub extern fn g_desktop_app_info_get_generic_name(info: *GDesktopAppInfo) ?[*:0]const u8;
pub extern fn g_desktop_app_info_get_keywords(info: *GDesktopAppInfo) ?[*]const ?[*:0]const u8;
pub extern fn g_desktop_app_info_get_startup_wm_class(info: *GDesktopAppInfo) ?[*:0]const u8;
pub extern fn g_desktop_app_info_get_filename(info: *GDesktopAppInfo) ?[*:0]const u8;

pub extern fn g_application_run(application: *GApplication, argc: c_int, argv: ?[*]?[*:0]u8) c_int;
pub extern fn g_application_hold(application: *GApplication) void;
pub extern fn g_application_register(
    application: *GApplication,
    cancellable: ?*anyopaque,
    err: ?*?*GError,
) gboolean;
pub extern fn g_application_get_is_remote(application: *GApplication) gboolean;
pub extern fn g_application_quit(application: *GApplication) void;
pub extern fn g_application_command_line_get_arguments(
    command_line: *GApplicationCommandLine,
    argc: *c_int,
) [*]?[*:0]u8;
pub extern fn g_application_command_line_print(
    command_line: *GApplicationCommandLine,
    format: [*:0]const u8,
    ...,
) void;
pub extern fn g_application_command_line_get_stdin(
    command_line: *GApplicationCommandLine,
) ?*GInputStream;
pub extern fn g_application_command_line_set_exit_status(
    command_line: *GApplicationCommandLine,
    status: c_int,
) void;
pub extern fn g_application_command_line_get_cwd(
    command_line: *GApplicationCommandLine,
) ?[*:0]const u8;
pub extern fn g_object_ref(object: *anyopaque) *anyopaque;
pub extern fn g_object_ref_sink(object: *anyopaque) *anyopaque;
pub extern fn g_cancellable_new() *GCancellable;
pub extern fn g_cancellable_cancel(cancellable: *GCancellable) void;
pub extern fn g_input_stream_read_bytes_async(
    stream: *GInputStream,
    count: usize,
    priority: c_int,
    cancellable: ?*GCancellable,
    callback: GAsyncReadyCallback,
    data: ?*anyopaque,
) void;
pub extern fn g_input_stream_read_bytes_finish(
    stream: *GInputStream,
    result: *GAsyncResult,
    err: ?*?*GError,
) ?*GBytes;
pub extern fn g_bytes_get_data(bytes: *GBytes, size: ?*usize) ?[*]const u8;
pub extern fn g_application_command_line_printerr(
    command_line: *GApplicationCommandLine,
    format: [*:0]const u8,
    ...,
) void;

pub extern fn g_list_model_get_n_items(list: *GListModel) c_uint;
pub extern fn g_list_model_get_item(list: *GListModel, position: c_uint) ?*anyopaque;

pub extern fn g_subprocess_newv(
    argv: [*]const ?[*:0]const u8,
    flags: c_int,
    err: ?*?*GError,
) ?*GSubprocess;
pub extern fn g_subprocess_get_stdin_pipe(subprocess: *GSubprocess) ?*GOutputStream;
pub extern fn g_subprocess_communicate_utf8_async(
    subprocess: *GSubprocess,
    stdin: ?[*:0]const u8,
    cancellable: ?*GCancellable,
    callback: GAsyncReadyCallback,
    data: ?*anyopaque,
) void;
pub extern fn g_subprocess_communicate_utf8_finish(
    subprocess: *GSubprocess,
    result: *GAsyncResult,
    stdout: ?*?[*:0]u8,
    stderr: ?*?[*:0]u8,
    err: ?*?*GError,
) gboolean;
pub extern fn g_subprocess_get_successful(subprocess: *GSubprocess) gboolean;
pub extern fn g_subprocess_get_identifier(subprocess: *GSubprocess) ?[*:0]const u8;
pub extern fn g_subprocess_get_stdout_pipe(subprocess: *GSubprocess) ?*GInputStream;
pub extern fn g_subprocess_force_exit(subprocess: *GSubprocess) void;
pub const GSubprocessLauncher = opaque {};
pub extern fn g_subprocess_launcher_new(flags: c_int) *GSubprocessLauncher;
pub extern fn g_subprocess_launcher_set_child_setup(
    launcher: *GSubprocessLauncher,
    child_setup: GSpawnChildSetupFunc,
    user_data: ?*anyopaque,
    destroy_notify: ?GDestroyNotify,
) void;
pub extern fn g_subprocess_launcher_setenv(
    launcher: *GSubprocessLauncher,
    variable: [*:0]const u8,
    value: [*:0]const u8,
    overwrite: gboolean,
) void;
pub extern fn g_subprocess_launcher_unsetenv(
    launcher: *GSubprocessLauncher,
    variable: [*:0]const u8,
) void;
pub extern fn g_subprocess_launcher_spawnv(
    launcher: *GSubprocessLauncher,
    argv: [*]const ?[*:0]const u8,
    err: ?*?*GError,
) ?*GSubprocess;
pub extern fn g_subprocess_wait_async(
    subprocess: *GSubprocess,
    cancellable: ?*GCancellable,
    callback: GAsyncReadyCallback,
    data: ?*anyopaque,
) void;
pub extern fn g_subprocess_wait_finish(
    subprocess: *GSubprocess,
    result: *GAsyncResult,
    err: ?*?*GError,
) gboolean;
pub extern fn g_subprocess_wait_check_async(
    subprocess: *GSubprocess,
    cancellable: ?*GCancellable,
    callback: GAsyncReadyCallback,
    data: ?*anyopaque,
) void;
pub extern fn g_subprocess_wait_check_finish(
    subprocess: *GSubprocess,
    result: *GAsyncResult,
    err: ?*?*GError,
) gboolean;
pub extern fn g_input_stream_read_async(
    stream: *GInputStream,
    buffer: *anyopaque,
    count: usize,
    priority: c_int,
    cancellable: ?*GCancellable,
    callback: GAsyncReadyCallback,
    data: ?*anyopaque,
) void;
pub extern fn g_input_stream_close(
    stream: *GInputStream,
    cancellable: ?*GCancellable,
    err: ?*?*GError,
) gboolean;
pub extern fn g_input_stream_read_finish(
    stream: *GInputStream,
    result: *GAsyncResult,
    err: ?*?*GError,
) isize;
pub extern fn g_output_stream_write_all(
    stream: *GOutputStream,
    buffer: *const anyopaque,
    count: usize,
    written: ?*usize,
    cancellable: ?*anyopaque,
    err: ?*?*GError,
) gboolean;
pub extern fn g_output_stream_close(
    stream: *GOutputStream,
    cancellable: ?*anyopaque,
    err: ?*?*GError,
) gboolean;

// D-Bus calls, a subprocess fed without blocking, shell words, programs
// read to a deadline (actions.zig, sys/proc.zig).
pub const GDBusConnection = opaque {};
pub const GVariant = opaque {};
pub const G_BUS_TYPE_SESSION: c_int = 2;
pub const G_DBUS_CALL_FLAGS_NONE: c_int = 0;
pub extern fn g_bus_get(
    bus_type: c_int,
    cancellable: ?*GCancellable,
    callback: GAsyncReadyCallback,
    data: ?*anyopaque,
) void;
pub extern fn g_bus_get_finish(result: *GAsyncResult, err: ?*?*GError) ?*GDBusConnection;
pub extern fn g_dbus_connection_call(
    connection: *GDBusConnection,
    bus_name: ?[*:0]const u8,
    object_path: [*:0]const u8,
    interface_name: ?[*:0]const u8,
    method_name: [*:0]const u8,
    parameters: ?*GVariant,
    reply_type: ?*const anyopaque,
    flags: c_int,
    timeout_msec: c_int,
    cancellable: ?*GCancellable,
    callback: ?GAsyncReadyCallback,
    data: ?*anyopaque,
) void;
pub extern fn g_dbus_connection_call_finish(
    connection: *GDBusConnection,
    result: *GAsyncResult,
    err: ?*?*GError,
) ?*GVariant;
pub extern fn g_variant_new_strv(strv: [*]const [*:0]const u8, length: isize) *GVariant;
pub extern fn g_variant_new_string(string: [*:0]const u8) *GVariant;
pub extern fn g_variant_new_tuple(children: [*]const *GVariant, n_children: usize) *GVariant;
pub extern fn g_variant_ref_sink(variant: *GVariant) *GVariant;
pub extern fn g_variant_unref(variant: *GVariant) void;
pub extern fn g_subprocess_communicate_async(
    subprocess: *GSubprocess,
    stdin_bytes: ?*GBytes,
    cancellable: ?*GCancellable,
    callback: GAsyncReadyCallback,
    data: ?*anyopaque,
) void;
pub extern fn g_subprocess_communicate_finish(
    subprocess: *GSubprocess,
    result: *GAsyncResult,
    stdout_bytes: ?*?*GBytes,
    stderr_bytes: ?*?*GBytes,
    err: ?*?*GError,
) gboolean;
pub extern fn g_utf8_make_valid(text: [*]const u8, length: isize) [*:0]u8;
pub extern fn g_shell_parse_argv(
    command_line: [*:0]const u8,
    argcp: ?*c_int,
    argvp: *?[*]?[*:0]u8,
    err: ?*?*GError,
) gboolean;
pub extern fn g_spawn_async_with_pipes(
    working_directory: ?[*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: ?[*:null]const ?[*:0]const u8,
    flags: c_int,
    child_setup: ?GSpawnChildSetupFunc,
    user_data: ?*anyopaque,
    child_pid: ?*GPid,
    standard_input: ?*c_int,
    standard_output: ?*c_int,
    standard_error: ?*c_int,
    err: ?*?*GError,
) gboolean;

// ------------------------------------------------------------------- gdk

/// Null before GTK opens a display (never once the app has started).
pub extern fn gdk_display_get_default() ?*GdkDisplay;
pub const GDK_MEMORY_R8G8B8A8: c_int = 5;
pub extern fn gdk_memory_texture_new(
    width: c_int,
    height: c_int,
    format: c_int,
    bytes: *GBytes,
    stride: usize,
) *GdkTexture;
pub extern fn gdk_texture_new_from_bytes(bytes: *GBytes, err: ?*?*GError) ?*GdkTexture;
pub extern fn gdk_display_get_monitors(display: *GdkDisplay) *GListModel;
pub extern fn gdk_display_get_monitor_at_surface(
    display: *GdkDisplay,
    surface: *GdkSurface,
) ?*GdkMonitor;
pub extern fn gdk_display_get_app_launch_context(display: *GdkDisplay) *GdkAppLaunchContext;
pub extern fn gdk_monitor_get_connector(monitor: *GdkMonitor) ?[*:0]const u8;
pub extern fn gdk_monitor_get_geometry(monitor: *GdkMonitor, geometry: *GdkRectangle) void;

// ------------------------------------------------------------------- gtk

/// Null when `id` is not a valid application id (`g_application_id_is_valid`).
pub extern fn gtk_application_new(id: [*:0]const u8, flags: c_int) ?*GtkApplication;
pub extern fn g_application_id_is_valid(id: [*:0]const u8) gboolean;
pub extern fn gtk_application_window_new(application: *GtkApplication) *GtkWidget;

pub extern fn gtk_window_set_title(window: *GtkWindow, title: [*:0]const u8) void;
pub extern fn gtk_window_set_resizable(window: *GtkWindow, resizable: gboolean) void;
pub extern fn gtk_window_set_decorated(window: *GtkWindow, decorated: gboolean) void;
pub extern fn gtk_window_set_default_size(window: *GtkWindow, width: c_int, height: c_int) void;
pub extern fn gtk_window_set_child(window: *GtkWindow, child: *GtkWidget) void;
pub extern fn gtk_window_new() *GtkWidget;
pub extern fn gtk_window_present(window: *GtkWindow) void;

pub extern fn gtk_widget_set_visible(widget: *GtkWidget, visible: gboolean) void;
pub extern fn gtk_widget_get_visible(widget: *GtkWidget) gboolean;
pub extern fn gtk_widget_grab_focus(widget: *GtkWidget) gboolean;
pub extern fn gtk_widget_add_css_class(widget: *GtkWidget, class_name: [*:0]const u8) void;
pub extern fn gtk_widget_remove_css_class(widget: *GtkWidget, class_name: [*:0]const u8) void;
pub extern fn gtk_widget_set_hexpand(widget: *GtkWidget, hexpand: gboolean) void;
pub extern fn gtk_widget_set_vexpand(widget: *GtkWidget, vexpand: gboolean) void;
pub extern fn gtk_widget_set_halign(widget: *GtkWidget, alignment: c_int) void;
pub extern fn gtk_widget_set_valign(widget: *GtkWidget, alignment: c_int) void;
pub extern fn gtk_widget_get_valign(widget: *GtkWidget) c_int;
pub extern fn gtk_widget_get_last_child(widget: *GtkWidget) ?*GtkWidget;
pub extern fn gtk_widget_get_prev_sibling(widget: *GtkWidget) ?*GtkWidget;
pub extern fn gtk_widget_get_size_request(widget: *GtkWidget, width: ?*c_int, height: ?*c_int) void;
pub extern fn gtk_widget_get_scale_factor(widget: *GtkWidget) c_int;
pub extern fn gtk_widget_set_size_request(widget: *GtkWidget, width: c_int, height: c_int) void;
pub extern fn gtk_widget_set_margin_top(widget: *GtkWidget, margin: c_int) void;
pub extern fn gtk_widget_set_margin_bottom(widget: *GtkWidget, margin: c_int) void;
pub extern fn gtk_widget_set_margin_start(widget: *GtkWidget, margin: c_int) void;
pub extern fn gtk_widget_set_margin_end(widget: *GtkWidget, margin: c_int) void;
pub extern fn gtk_widget_set_focusable(widget: *GtkWidget, focusable: gboolean) void;
pub extern fn gtk_widget_set_focus_on_click(widget: *GtkWidget, focus_on_click: gboolean) void;
pub extern fn gtk_widget_get_frame_clock(widget: *GtkWidget) ?*anyopaque;
pub extern fn gtk_widget_add_controller(widget: *GtkWidget, controller: *GtkEventController) void;
pub extern fn gtk_widget_compute_bounds(
    widget: *GtkWidget,
    target: *GtkWidget,
    bounds: *graphene_rect_t,
) gboolean;
pub const GtkTickCallback = *const fn (
    ?*GtkWidget,
    ?*GdkFrameClock,
    ?*anyopaque,
) callconv(.c) gboolean;
pub extern fn gtk_widget_add_tick_callback(
    widget: *GtkWidget,
    callback: GtkTickCallback,
    data: ?*anyopaque,
    notify: ?GDestroyNotify,
) c_uint;
pub extern fn gtk_widget_remove_tick_callback(widget: *GtkWidget, id: c_uint) void;

pub extern fn gtk_box_new(orientation: c_int, spacing: c_int) *GtkWidget;
pub extern fn gtk_box_append(box: *GtkBox, child: *GtkWidget) void;
pub extern fn gtk_box_set_homogeneous(box: *GtkBox, homogeneous: gboolean) void;
pub extern fn gtk_separator_new(orientation: c_int) *GtkWidget;
pub extern fn gtk_overlay_new() *GtkWidget;
pub extern fn gtk_overlay_set_child(overlay: *GtkOverlay, child: *GtkWidget) void;
pub extern fn gtk_overlay_add_overlay(overlay: *GtkOverlay, widget: *GtkWidget) void;

pub extern fn gtk_label_new(text: ?[*:0]const u8) *GtkWidget;
pub extern fn gtk_label_set_text(label: *GtkLabel, text: [*:0]const u8) void;
pub extern fn gtk_label_get_text(label: *GtkLabel) [*:0]const u8;
pub extern fn gtk_label_set_markup(label: *GtkLabel, markup: [*:0]const u8) void;
pub extern fn gtk_label_set_xalign(label: *GtkLabel, x: f32) void;
pub extern fn gtk_label_set_yalign(label: *GtkLabel, y: f32) void;
pub extern fn gtk_label_set_ellipsize(label: *GtkLabel, mode: c_int) void;
pub extern fn gtk_label_set_max_width_chars(label: *GtkLabel, chars: c_int) void;
pub extern fn gtk_label_set_wrap(label: *GtkLabel, wrap: gboolean) void;
pub extern fn gtk_label_set_wrap_mode(label: *GtkLabel, mode: c_int) void;

pub extern fn gtk_image_new_from_icon_name(name: ?[*:0]const u8) *GtkWidget;
pub extern fn gtk_image_new_from_gicon(icon: *GIcon) *GtkWidget;
pub extern fn gtk_image_new_from_paintable(paintable: ?*anyopaque) *GtkWidget;
pub extern fn gtk_image_set_from_icon_name(image: *GtkImage, name: ?[*:0]const u8) void;
pub extern fn gtk_image_set_pixel_size(image: *GtkImage, size: c_int) void;

pub extern fn gtk_picture_new() *GtkWidget;
pub extern fn gtk_picture_new_for_paintable(paintable: ?*anyopaque) *GtkWidget;

pub const GtkFlowBox = opaque {};
pub const GtkFlowBoxChild = opaque {};
pub const GdkPixbuf = opaque {};
pub extern fn gtk_flow_box_new() *GtkWidget;
pub extern fn gtk_flow_box_append(box: *GtkFlowBox, child: *GtkWidget) void;
pub extern fn gtk_flow_box_remove_all(box: *GtkFlowBox) void;
pub extern fn gtk_flow_box_remove(box: *GtkFlowBox, widget: *GtkWidget) void;
pub extern fn gtk_flow_box_get_child_at_index(box: *GtkFlowBox, index: c_int) ?*GtkFlowBoxChild;
pub extern fn gtk_flow_box_select_child(box: *GtkFlowBox, child: *GtkFlowBoxChild) void;
pub extern fn gtk_flow_box_unselect_all(box: *GtkFlowBox) void;
pub extern fn gtk_flow_box_set_selection_mode(box: *GtkFlowBox, mode: c_int) void;
pub extern fn gtk_flow_box_set_min_children_per_line(box: *GtkFlowBox, children: c_uint) void;
pub extern fn gtk_flow_box_set_max_children_per_line(box: *GtkFlowBox, children: c_uint) void;
pub extern fn gtk_flow_box_set_homogeneous(box: *GtkFlowBox, homogeneous: gboolean) void;
pub extern fn gtk_flow_box_set_activate_on_single_click(box: *GtkFlowBox, single: gboolean) void;
pub extern fn gtk_flow_box_set_row_spacing(box: *GtkFlowBox, spacing: c_uint) void;
pub extern fn gtk_flow_box_set_column_spacing(box: *GtkFlowBox, spacing: c_uint) void;
pub extern fn gtk_flow_box_child_get_index(child: *GtkFlowBoxChild) c_int;
pub extern fn gdk_pixbuf_new_from_file_at_scale(
    path: [*:0]const u8,
    width: c_int,
    height: c_int,
    keep_aspect: gboolean,
    err: ?*?*GError,
) ?*GdkPixbuf;
pub extern fn gdk_texture_new_for_pixbuf(pixbuf: *GdkPixbuf) *GdkTexture;
pub const GDK_KEY_Left: c_uint = 0xff51;
pub const GDK_KEY_Right: c_uint = 0xff53;
pub extern fn gtk_picture_set_filename(picture: *GtkPicture, filename: ?[*:0]const u8) void;
pub extern fn gtk_picture_set_content_fit(picture: *GtkPicture, fit: c_int) void;
pub const GTK_CONTENT_FIT_COVER: c_int = 2;
pub const GTK_OVERFLOW_HIDDEN: c_int = 1;
pub extern fn gtk_widget_set_overflow(widget: *GtkWidget, overflow: c_int) void;

pub extern fn gtk_text_new() *GtkWidget;
pub extern fn gtk_text_set_placeholder_text(text_entry: *GtkText, text: ?[*:0]const u8) void;
pub extern fn gtk_text_set_visibility(text_entry: *GtkText, visible: gboolean) void;
pub extern fn gtk_text_grab_focus_without_selecting(text_entry: *GtkText) gboolean;
pub extern fn gtk_editable_get_text(editable: *GtkEditable) [*:0]const u8;
pub extern fn gtk_editable_set_position(editable: *GtkEditable, position: c_int) void;
pub extern fn gtk_editable_get_position(editable: *GtkEditable) c_int;
pub extern fn gtk_editable_insert_text(
    editable: *GtkEditable,
    text: [*]const u8,
    length: c_int,
    position: *c_int,
) void;
pub extern fn gdk_keyval_to_unicode(keyval: c_uint) u32;
pub extern fn gtk_widget_has_focus(widget: *GtkWidget) gboolean;
pub extern fn gtk_editable_set_text(editable: *GtkEditable, text: [*:0]const u8) void;
pub extern fn gtk_editable_get_selection_bounds(
    editable: *GtkEditable,
    start_pos: ?*c_int,
    end_pos: ?*c_int,
) gboolean;

pub extern fn gtk_list_box_new() *GtkWidget;
pub extern fn gtk_list_box_append(box: *GtkListBox, child: *GtkWidget) void;
pub extern fn gtk_list_box_remove_all(box: *GtkListBox) void;
pub extern fn gtk_list_box_select_row(box: *GtkListBox, row: ?*GtkListBoxRow) void;
pub extern fn gtk_list_box_unselect_all(box: *GtkListBox) void;
pub extern fn gtk_list_box_set_selection_mode(box: *GtkListBox, mode: c_int) void;
pub extern fn gtk_list_box_get_row_at_index(box: *GtkListBox, index: c_int) ?*GtkListBoxRow;
pub extern fn gtk_list_box_row_new() *GtkWidget;
pub extern fn gtk_list_box_row_set_child(row: *GtkListBoxRow, child: *GtkWidget) void;
pub extern fn gtk_list_box_row_set_selectable(row: *GtkListBoxRow, selectable: gboolean) void;
pub extern fn gtk_list_box_row_set_activatable(row: *GtkListBoxRow, activatable: gboolean) void;
pub extern fn gtk_list_box_row_get_index(row: *GtkListBoxRow) c_int;

pub extern fn gtk_scrolled_window_new() *GtkWidget;
pub extern fn gtk_scrolled_window_set_child(
    scrolled_window: *GtkScrolledWindow,
    child: *GtkWidget,
) void;
pub extern fn gtk_scrolled_window_set_policy(
    scrolled_window: *GtkScrolledWindow,
    horizontal: c_int,
    vertical: c_int,
) void;
pub extern fn gtk_scrolled_window_set_propagate_natural_height(
    scrolled_window: *GtkScrolledWindow,
    propagate: gboolean,
) void;
pub extern fn gtk_scrolled_window_set_max_content_height(
    scrolled_window: *GtkScrolledWindow,
    height: c_int,
) void;
pub extern fn gtk_scrolled_window_get_vadjustment(
    scrolled_window: *GtkScrolledWindow,
) *GtkAdjustment;
pub extern fn gtk_adjustment_get_value(adjustment: *GtkAdjustment) f64;
pub extern fn gtk_adjustment_set_value(adjustment: *GtkAdjustment, value: f64) void;
pub extern fn gtk_adjustment_get_page_size(adjustment: *GtkAdjustment) f64;

pub extern fn gtk_css_provider_new() *GtkCssProvider;
pub extern fn gtk_css_provider_load_from_string(provider: *GtkCssProvider, css: [*:0]const u8) void;
pub extern fn gtk_style_context_add_provider_for_display(
    display: *GdkDisplay,
    provider: *GtkStyleProvider,
    priority: c_uint,
) void;
pub extern fn gtk_style_context_remove_provider_for_display(
    display: *GdkDisplay,
    provider: *GtkStyleProvider,
) void;

pub extern fn gtk_event_controller_key_new() *GtkEventController;
pub extern fn gtk_gesture_click_new() *GtkEventController;
pub const GTK_EVENT_SEQUENCE_CLAIMED: c_int = 1;
pub extern fn gtk_gesture_set_state(gesture: *GtkEventController, state: c_int) gboolean;
pub extern fn gtk_native_get_surface(self: *GtkNative) ?*GdkSurface;
pub extern fn gtk_widget_set_cursor_from_name(widget: *GtkWidget, name: ?[*:0]const u8) void;
pub extern fn gtk_widget_set_tooltip_text(widget: *GtkWidget, text: ?[*:0]const u8) void;
pub extern fn gtk_event_controller_set_propagation_phase(
    controller: *GtkEventController,
    phase: c_int,
) void;

// ------------------------------------------------------- gtk4-layer-shell

pub extern fn gtk_layer_init_for_window(window: *GtkWindow) void;
pub extern fn gtk_layer_set_layer(window: *GtkWindow, layer: c_int) void;
pub extern fn gtk_layer_set_keyboard_mode(window: *GtkWindow, mode: c_int) void;
pub extern fn gtk_layer_set_namespace(window: *GtkWindow, name_space: [*:0]const u8) void;
pub extern fn gtk_layer_set_anchor(window: *GtkWindow, edge: c_int, anchor: gboolean) void;
pub extern fn gtk_box_reorder_child_after(
    box: *GtkBox,
    child: *GtkWidget,
    sibling: ?*GtkWidget,
) void;
pub extern fn gtk_box_set_spacing(box: *GtkBox, spacing: c_int) void;
pub const GtkSettings = opaque {};
pub extern fn gtk_settings_get_default() ?*GtkSettings;
pub extern fn gtk_settings_get_type() GType;
pub extern fn gtk_get_minor_version() c_uint;
pub extern fn g_get_system_data_dirs() [*:null]const ?[*:0]const u8;
pub extern fn gtk_settings_reset_property(settings: *GtkSettings, name: [*:0]const u8) void;
pub extern fn g_object_set(object: *anyopaque, first: [*:0]const u8, ...) void;
pub extern fn gtk_orientable_set_orientation(orientable: *anyopaque, orientation: c_int) void;
pub extern fn gtk_layer_set_margin(window: *GtkWindow, edge: c_int, margin: c_int) void;
pub extern fn gtk_layer_set_monitor(window: *GtkWindow, monitor: ?*GdkMonitor) void;
pub extern fn gtk_layer_set_exclusive_zone(window: *GtkWindow, zone: c_int) void;

// ---------------------------------------------------------------- glib-unix

pub const G_IO_IN: c_uint = 1;
pub const G_IO_OUT: c_uint = 4;
pub const G_IO_ERR: c_uint = 8;
pub const G_IO_HUP: c_uint = 16;
pub const GUnixFDSourceFunc = *const fn (
    fd: c_int,
    condition: c_uint,
    data: ?*anyopaque,
) callconv(.c) gboolean;
pub extern fn g_unix_fd_add(
    fd: c_int,
    condition: c_uint,
    function: GUnixFDSourceFunc,
    data: ?*anyopaque,
) c_uint;
pub extern fn g_unix_signal_add(signum: c_int, handler: GSourceFunc, data: ?*anyopaque) c_uint;
pub extern fn gtk_widget_realize(widget: *GtkWidget) void;
pub extern fn gtk_widget_measure(
    widget: *GtkWidget,
    orientation: c_int,
    for_size: c_int,
    minimum: ?*c_int,
    natural: ?*c_int,
    minimum_baseline: ?*c_int,
    natural_baseline: ?*c_int,
) void;
pub extern fn g_source_remove(id: c_uint) gboolean;
pub extern fn gdk_display_flush(display: *GdkDisplay) void;
pub const G_PRIORITY_LOW: c_int = 300;
pub extern fn g_idle_add_full(
    priority: c_int,
    function: GSourceFunc,
    data: ?*anyopaque,
    notify: ?GDestroyNotify,
) c_uint;
pub const GTask = opaque {};
pub const GTaskThreadFunc = *const fn (
    task: *GTask,
    source: ?*GObject,
    data: ?*anyopaque,
    cancellable: ?*GCancellable,
) callconv(.c) void;
pub extern fn g_task_new(
    source: ?*GObject,
    cancellable: ?*GCancellable,
    callback: GAsyncReadyCallback,
    data: ?*anyopaque,
) *GTask;
pub extern fn g_task_set_task_data(
    task: *GTask,
    data: ?*anyopaque,
    destroy: ?GDestroyNotify,
) void;
pub extern fn g_task_run_in_thread(task: *GTask, function: GTaskThreadFunc) void;
pub extern fn g_task_return_pointer(
    task: *GTask,
    result: ?*anyopaque,
    destroy: ?GDestroyNotify,
) void;
pub extern fn g_task_propagate_pointer(task: *GTask, err: ?*?*GError) ?*anyopaque;
pub extern fn gtk_picture_set_paintable(picture: *GtkPicture, paintable: ?*anyopaque) void;

// ------------------------------------- pictures decoded from bytes (widgets.zig)

pub extern fn g_memory_input_stream_new_from_data(
    data: ?*const anyopaque,
    length: isize,
    destroy: ?GDestroyNotify,
) *GInputStream;
pub extern fn gdk_pixbuf_new_from_stream_at_scale(
    stream: *GInputStream,
    width: c_int,
    height: c_int,
    keep_aspect: gboolean,
    cancellable: ?*GCancellable,
    err: ?*?*GError,
) ?*GdkPixbuf;
pub extern fn gdk_pixbuf_apply_embedded_orientation(src: *GdkPixbuf) ?*GdkPixbuf;
pub extern fn gdk_pixbuf_get_option(pixbuf: *GdkPixbuf, key: [*:0]const u8) ?[*:0]const u8;
pub extern fn gdk_pixbuf_get_width(pixbuf: *const GdkPixbuf) c_int;
pub extern fn gdk_pixbuf_get_height(pixbuf: *const GdkPixbuf) c_int;
pub extern fn gtk_box_remove(box: *GtkBox, child: *GtkWidget) void;
pub extern fn gtk_box_prepend(box: *GtkBox, child: *GtkWidget) void;
pub extern fn gtk_widget_get_parent(widget: *GtkWidget) ?*GtkWidget;
