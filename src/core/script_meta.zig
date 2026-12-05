//! Script commands: executable files whose header comments describe them,
//! like:
//!
//!   #!/bin/bash
//!   # @lumen.schemaVersion 1
//!   # @lumen.title Restart Waybar
//!   # @lumen.mode silent
//!   # @lumen.icon 🔄
//!   # @lumen.packageName System
//!
//! `@raycast.*` keys are accepted too, the same format, so script commands
//! written for other launchers work unchanged, except those that take
//! arguments (`argument1`...): there is no prompt for them, so they are not
//! listed. Only the header (the first lines) is read; it ends at the first
//! line of code after a key. One that does not end where reading stops may
//! hide an argument past it, and says so (`Meta.header_cut`).

const std = @import("std");

pub const Mode = enum { silent, compact, full_output, @"inline", unknown };

pub const Meta = struct {
    title: []const u8 = "",
    mode: Mode = .silent,
    icon: []const u8 = "",
    package_name: []const u8 = "",
    description: []const u8 = "",
    needs_confirmation: bool = false,
    /// The folder to run in, as written (`~/Projects/app`); empty for the
    /// script's own folder.
    current_directory_path: []const u8 = "",
    /// An `argumentN` that is not `"optional": true`: the script must not
    /// run without it.
    needs_arguments: bool = false,
    /// The header had not ended where reading stopped (`header_lines_max`,
    /// or the end of a `.head`): an `argumentN` may follow, so the script
    /// cannot be told safe to run without arguments.
    header_cut: bool = false,
};

/// What `parse` is given of the script.
pub const Extent = enum {
    /// All of it: its header ends with it at the latest.
    whole_file,
    /// Its first bytes only, the last line maybe cut.
    head,
};

/// Only the header is metadata: lines past this many are not read.
const header_lines_max = 100;

/// The keys Lumen reads, spelled as in the header. Others
/// (`schemaVersion`, `author`...) are ignored.
const Key = enum {
    title,
    mode,
    icon,
    packageName,
    description,
    needsConfirmation,
    currentDirectoryPath,
    argument1,
    argument2,
    argument3,
};

/// Parses the header of `source`, all of the script or its head (`extent`).
/// Slices point into `source`. Returns null if there is no title (not a
/// script command).
pub fn parse(source: []const u8, extent: Extent) ?Meta {
    var meta: Meta = .{};
    // A head's last line may be cut anywhere, a `//` to its first `/`,
    // which would read as code: only whole lines are taken.
    const whole_lines = switch (extent) {
        .whole_file => source,
        .head => source[0 .. std.mem.findScalarLast(u8, source, '\n') orelse 0],
    };
    var lines = std.mem.splitScalar(u8, whole_lines, '\n');
    var line_index: usize = 0;
    var key_seen = false;
    // A key may sit below the shebang, a `set -e` or a blank line; only
    // code after one ends the header. Past it only an argument is still
    // taken (a script that needs one is left out, wherever it says so): a
    // title there would name a script whose header may run on past what
    // is read.
    var header_ended = false;
    var window_ended = extent == .head;
    while (lines.next()) |line_raw| : (line_index += 1) {
        if (line_index > header_lines_max) {
            window_ended = true;
            break;
        }
        const line = std.mem.trim(u8, line_raw, " \t\r");
        const comment = stripComment(line) orelse {
            const code = line.len > 0 and !std.mem.startsWith(u8, line, "#!");
            if (code and key_seen) header_ended = true;
            continue;
        };
        const entry = stripPrefix(comment) orelse continue;
        key_seen = true;
        const key, const value = keyValue(entry) orelse continue;
        if (header_ended and !isArgument(key)) continue;
        switch (key) {
            .title => meta.title = value,
            .mode => meta.mode = parseMode(value),
            .icon => meta.icon = value,
            .packageName => meta.package_name = value,
            .description => meta.description = value,
            .needsConfirmation => meta.needs_confirmation = parseFlag(value),
            .currentDirectoryPath => meta.current_directory_path = value,
            .argument1, .argument2, .argument3 => if (!argumentOptional(value)) {
                meta.needs_arguments = true;
            },
        }
    }
    meta.header_cut = window_ended and !header_ended;
    // The cut last line of a head is not parsed: its key, its value or its
    // `"optional": true` may be cut anywhere. Any mention of an argument
    // there counts as a required one; a script hidden by mistake is the
    // safe way to be wrong.
    if (extent == .head and mentionsArgument(source[whole_lines.len..])) {
        meta.needs_arguments = true;
    }
    if (meta.title.len == 0) return null;
    return meta;
}

/// Whether `text` names an argument key anywhere, however it goes on.
fn mentionsArgument(text: []const u8) bool {
    for ([_][]const u8{ "@lumen.argument", "@raycast.argument" }) |needle| {
        if (std.mem.find(u8, text, needle) != null) return true;
    }
    return false;
}

/// The key and the value of a header entry (`title Restart Waybar`), or
/// null when the key is not one Lumen reads. Argument keys (`argument1..3`)
/// are recognized even with no value or without whitespace before their JSON
/// so malformed or bare argument declarations are never silently ignored
/// (MYP-774).
fn keyValue(entry: []const u8) ?struct { Key, []const u8 } {
    var key_end: usize = 0;
    while (key_end < entry.len and std.ascii.isAlphanumeric(entry[key_end])) : (key_end += 1) {}
    const key = std.meta.stringToEnum(Key, entry[0..key_end]) orelse return null;
    if (!isArgument(key) and (key_end == entry.len or (entry[key_end] != ' ' and entry[key_end] != '\t'))) {
        return null;
    }
    return .{ key, std.mem.trim(u8, entry[key_end..], " \t") };
}

fn isArgument(key: Key) bool {
    return key == .argument1 or key == .argument2 or key == .argument3;
}

/// The entry after `@lumen.` or `@raycast.`, or null on any other comment.
fn stripPrefix(comment: []const u8) ?[]const u8 {
    for ([_][]const u8{ "@lumen.", "@raycast." }) |prefix| {
        if (std.mem.startsWith(u8, comment, prefix)) return comment[prefix.len..];
    }
    return null;
}

/// Modes as headers spell them: Raycast's camelCase, not the enum's names.
const modes_by_name: std.StaticStringMap(Mode) = .initComptime(.{
    .{ "silent", .silent },
    .{ "compact", .compact },
    .{ "fullOutput", .full_output },
    .{ "inline", .@"inline" },
});

fn parseMode(value: []const u8) Mode {
    return modes_by_name.get(value) orelse .unknown;
}

/// A header flag is on only when written `true`, as Raycast reads it.
fn parseFlag(value: []const u8) bool {
    return std.mem.eql(u8, value, "true");
}

/// Whether an argument's JSON (`{ "type": "text", "optional": true }`) says
/// it is optional. Anything else, malformed JSON included, is required:
/// running without a required argument is what must not happen.
fn argumentOptional(value: []const u8) bool {
    const key = "\"optional\"";
    const key_start = std.mem.find(u8, value, key) orelse return false;
    var rest = std.mem.trimStart(u8, value[key_start + key.len ..], " \t");
    if (!std.mem.startsWith(u8, rest, ":")) return false;
    rest = std.mem.trimStart(u8, rest[1..], " \t");
    if (!std.mem.startsWith(u8, rest, "true")) return false;
    rest = rest["true".len..];
    return rest.len == 0 or !std.ascii.isAlphanumeric(rest[0]);
}

/// The text after a `#`, `//` or `--` comment marker; null for the shebang
/// and for lines that are not comments.
fn stripComment(line: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, line, "#!")) return null;
    for ([_][]const u8{ "#", "//", "--" }) |marker| {
        if (std.mem.startsWith(u8, line, marker)) {
            return std.mem.trim(u8, line[marker.len..], " \t");
        }
    }
    return null;
}

test "header" {
    const source =
        \\#!/bin/bash
        \\
        \\# Required parameters:
        \\# @lumen.schemaVersion 1
        \\# @lumen.title Restart Waybar
        \\# @lumen.mode compact
        \\
        \\# Optional parameters:
        \\# @lumen.icon 🔄
        \\# @lumen.packageName System
        \\
        \\pkill waybar; waybar &
    ;
    const meta = parse(source, .whole_file).?;
    try std.testing.expectEqualStrings("Restart Waybar", meta.title);
    try std.testing.expectEqual(Mode.compact, meta.mode);
    try std.testing.expectEqualStrings("🔄", meta.icon);
    try std.testing.expectEqualStrings("System", meta.package_name);
}

test "@raycast keys and other comment styles" {
    const source =
        \\#!/usr/bin/env node
        \\// @raycast.title Say Hi
        \\// @raycast.needsConfirmation true
    ;
    const meta = parse(source, .whole_file).?;
    try std.testing.expectEqualStrings("Say Hi", meta.title);
    try std.testing.expect(meta.needs_confirmation);
}

test "arguments and the folder to run in" {
    const source =
        \\#!/bin/bash
        \\# @raycast.title Clean Folder
        \\# @raycast.currentDirectoryPath ~/Projects/app
        \\# @raycast.argument1 { "type": "text", "placeholder": "folder", "optional": true }
    ;
    const meta = parse(source, .whole_file).?;
    try std.testing.expectEqualStrings("~/Projects/app", meta.current_directory_path);
    try std.testing.expect(!meta.needs_arguments);

    const required =
        \\# @raycast.title Remove
        \\# @raycast.argument1 {"type":"text","placeholder":"folder"}
    ;
    try std.testing.expect(parse(required, .whole_file).?.needs_arguments);
    try std.testing.expect(!parse("# @raycast.title T\n", .whole_file).?.needs_arguments);

    try std.testing.expect(argumentOptional("{\"optional\":true}"));
    try std.testing.expect(!argumentOptional("{\"optional\": false}"));
    try std.testing.expect(!argumentOptional("{\"optional\": trueish}"));
    try std.testing.expect(!argumentOptional("{\"type\": \"text\"}"));
    try std.testing.expect(!argumentOptional("not json"));
}

test "no title, no command" {
    try std.testing.expect(parse("#!/bin/sh\necho hi\n", .whole_file) == null);
}

test "a header that has not ended where reading stops is cut (MYP-705)" {
    const ended =
        \\#!/bin/sh
        \\set -e
        \\# @raycast.title Clean
        \\
        \\# Removes the folder given.
        \\rm -rf "$1"
        \\# a comment in the code
    ;
    // Ended by its code: a head is as good as the whole file.
    try std.testing.expect(!parse(ended, .head).?.header_cut);
    try std.testing.expect(!parse(ended, .whole_file).?.header_cut);

    // Still in the header where the head stops: argument1 may come next.
    const open =
        \\#!/bin/sh
        \\# @raycast.title Clean
        \\# @raycast.description A long one
    ;
    try std.testing.expect(parse(open, .head).?.header_cut);
    try std.testing.expect(!parse(open, .whole_file).?.header_cut);

    // Past header_lines_max lines of header: cut, the whole file read or not.
    var long_buffer: [8192]u8 = undefined;
    var long: std.ArrayList(u8) = .initBuffer(&long_buffer);
    long.appendSliceAssumeCapacity("# @raycast.title Long\n");
    for (0..header_lines_max) |_| long.appendSliceAssumeCapacity("# license text\n");
    long.appendSliceAssumeCapacity("# @raycast.argument1 {\"type\": \"text\"}\nrm -rf \"$1\"\n");
    const long_meta = parse(long.items, .whole_file).?;
    try std.testing.expect(long_meta.header_cut);
    try std.testing.expect(!long_meta.needs_arguments);

    // A head cut after the first `/` of a `//` comment: that is no code.
    const cut_marker = "#!/usr/bin/env node\n// @raycast.title Clean\n/";
    try std.testing.expect(parse(cut_marker, .head).?.header_cut);
    try std.testing.expect(!parse(cut_marker ++ "\n", .head).?.header_cut);

    // An argument on the cut last line, below code: required, however the
    // line is cut, before its key's delimiter or after an optional value.
    const head = "# @raycast.title Clean\nset -e\n";
    for ([_][]const u8{
        "# @raycast.argument1 {\"type\":\"te",
        "# @raycast.argument1",
        "# @raycast.argument",
        "// @lumen.argument2 {\"optional\": true}",
    }) |cut_line| {
        var buffer: [128]u8 = undefined;
        const cut_source = try std.fmt.bufPrint(&buffer, "{s}{s}", .{ head, cut_line });
        const cut_meta = parse(cut_source, .head).?;
        try std.testing.expect(!cut_meta.header_cut);
        try std.testing.expect(cut_meta.needs_arguments);
    }
    try std.testing.expect(!parse(head ++ "# @raycast.icon 🧹", .head).?.needs_arguments);
}

test "keys past the header are not taken, a required argument is" {
    // Its title below code: not in the header, so no command.
    const late_title =
        \\# @raycast.schemaVersion 1
        \\set -e
        \\# @raycast.title Late
    ;
    try std.testing.expect(parse(late_title, .whole_file) == null);
    // A required argument below code still keeps the script from running
    // without it.
    const late_argument =
        \\# @raycast.title Clean
        \\# @raycast.mode compact
        \\set -e
        \\# @raycast.icon 🧹
        \\# @raycast.argument1 {"type":"text"}
    ;
    const meta = parse(late_argument, .whole_file).?;
    try std.testing.expectEqualStrings("Clean", meta.title);
    try std.testing.expectEqual(Mode.compact, meta.mode);
    try std.testing.expectEqualStrings("", meta.icon);
    try std.testing.expect(meta.needs_arguments);
}

test "every mode, and modes and keys that are not known" {
    const cases = [_]struct { text: []const u8, mode: Mode }{
        .{ .text = "silent", .mode = .silent },
        .{ .text = "compact", .mode = .compact },
        .{ .text = "fullOutput", .mode = .full_output },
        .{ .text = "inline", .mode = .@"inline" },
        .{ .text = "full_output", .mode = .unknown },
        .{ .text = "loud", .mode = .unknown },
    };
    for (cases) |case| try std.testing.expectEqual(case.mode, parseMode(case.text));

    const source =
        \\# @lumen.title T
        \\# @lumen.schemaVersion 1
        \\-- @lumen.description What it does
        \\# @other.icon x
    ;
    const meta = parse(source, .whole_file).?;
    try std.testing.expectEqualStrings("What it does", meta.description);
    try std.testing.expectEqualStrings("", meta.icon);
}

test "bare or unspaced argument headers still mark needs_arguments (MYP-774)" {
    const cases = [_][]const u8{
        "# @raycast.title A\n# @raycast.argument1\n",
        "# @raycast.title B\n# @raycast.argument1   \n",
        "# @raycast.title C\n# @raycast.argument1{\"type\":\"text\"}\n",
        "# @lumen.title D\n# @lumen.argument2\n",
    };
    for (cases) |src| {
        const meta = parse(src, .whole_file).?;
        try std.testing.expect(meta.needs_arguments);
    }
    const optional_no_space = "# @raycast.title E\n# @raycast.argument1{\"type\":\"text\",\"optional\":true}\n";
    try std.testing.expect(!parse(optional_no_space, .whole_file).?.needs_arguments);
}
