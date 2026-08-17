//! Parser for XDG desktop entry files.
//! Implements the specification at:
//! https://specifications.freedesktop.org/desktop-entry/latest/

const std = @import("std");
const Io = std.Io;

const DesktopComment = @import("DesktopComment.zig");
const DesktopEntry = @import("DesktopEntry.zig");
const DesktopFile = @import("DesktopFile.zig");
const DesktopGroup = @import("DesktopGroup.zig");
const ValueType = @import("ValueType.zig");
const errors = @import("errors.zig");

const Parser = @This();

allocator: std.mem.Allocator,

pub fn init(allocator: std.mem.Allocator) Parser {
    return .{ .allocator = allocator };
}

/// Parse the syntax of a desktop entry file from a UTF-8 string.
///
/// This deliberately does not reject an otherwise readable file for semantic
/// problems. Use `validate` or `parseAndValidate` when a conforming launcher
/// needs to decide whether it can use an entry.
pub fn parse(self: *Parser, content: []const u8) !DesktopFile {
    if (!std.unicode.utf8ValidateSlice(content)) {
        return errors.ParseError.InvalidUtf8;
    }

    var file = DesktopFile.init(self.allocator);
    errdefer file.deinit();
    try file.setSource(content);

    var current_group: ?*DesktopGroup = null;
    var saw_first_group = false;
    var line_number: usize = 0;

    var lines = std.mem.splitScalar(u8, content, '\n');

    while (lines.next()) |line| {
        line_number += 1;

        const trimmed = std.mem.trim(u8, line, " \t\r");

        // Skip empty lines
        if (trimmed.len == 0) continue;

        // Handle comments — only store them if we're inside a group;
        // pre-file-header comments are spec-legal but we don't track them.
        if (trimmed[0] == '#') {
            if (current_group) |group| {
                const comment_text = try self.allocator.dupe(u8, trimmed[1..]);
                const comment = DesktopComment.init(line_number, comment_text);
                try group.addComment(self.allocator, comment);
            }
            continue;
        }

        // Handle group headers [GroupName]
        if (trimmed[0] == '[') {
            if (trimmed.len < 3 or trimmed[trimmed.len - 1] != ']') {
                return errors.ParseError.InvalidGroupHeader;
            }

            const group_name = trimmed[1 .. trimmed.len - 1];

            if (!saw_first_group) {
                if (!std.mem.eql(u8, group_name, "Desktop Entry")) {
                    return errors.ParseError.DesktopEntryNotFirst;
                }
                saw_first_group = true;
            }

            // Validate group name
            if (!isValidGroupName(group_name)) {
                return errors.ParseError.InvalidGroupName;
            }

            // Check for duplicate groups
            if (file.getGroup(group_name)) |_| {
                return errors.ParseError.DuplicateGroup;
            }

            const new_group = DesktopGroup.init(self.allocator);
            try file.putGroup(group_name, new_group);
            current_group = file.groups.getPtr(group_name);

            continue;
        }

        // Handle key-value pairs
        if (std.mem.indexOfScalar(u8, trimmed, '=')) |equals_pos| {
            if (current_group == null) {
                return errors.ParseError.EntryBeforeGroup;
            }

            const key_part = std.mem.trim(u8, trimmed[0..equals_pos], " \t");
            const value_part = std.mem.trim(u8, trimmed[equals_pos + 1 ..], " \t");

            if (key_part.len == 0) {
                return errors.ParseError.EmptyKey;
            }

            // Parse key with possible locale
            const parsed = try DesktopEntry.parseKeyWithLocale(self.allocator, key_part);
            errdefer {
                self.allocator.free(parsed.key);
                if (parsed.locale) |loc| self.allocator.free(loc);
            }

            // Validate key name — errdefer already owns parsed.key / locale,
            // so just return the error and let it clean up.
            if (!DesktopEntry.isValidKeyName(parsed.key)) {
                return errors.ParseError.InvalidKeyName;
            }

            const value_copy = try self.allocator.dupe(u8, value_part);

            const entry = DesktopEntry.init(parsed.key, value_copy, parsed.locale);
            try current_group.?.putEntry(self.allocator, entry);

            continue;
        }

        // Invalid line
        return errors.ParseError.InvalidLine;
    }

    // Verify that the required [Desktop Entry] group exists
    if (file.getDesktopEntry() == null) {
        return errors.ParseError.MissingDesktopEntryGroup;
    }

    return file;
}

/// Parse a desktop entry and validate its required semantic constraints.
pub fn parseAndValidate(self: *Parser, content: []const u8) !DesktopFile {
    var file = try self.parse(content);
    errdefer file.deinit();
    try validate(&file);
    return file;
}

/// Validate the required semantic constraints of a parsed desktop entry.
pub fn validate(file: *const DesktopFile) !void {
    const de = file.getDesktopEntry().?;

    // Name is always required
    if (de.getValue("Name") == null) {
        return errors.ParseError.MissingRequiredKey;
    }

    // Type is always required
    const type_value = de.getValue("Type") orelse {
        return errors.ParseError.MissingRequiredKey;
    };

    // Type must be one of the three spec-defined values
    const valid_types = [_][]const u8{ "Application", "Link", "Directory" };
    const type_is_valid = for (valid_types) |vt| {
        if (std.mem.eql(u8, type_value, vt)) break true;
    } else false;

    if (!type_is_valid) {
        return errors.ParseError.InvalidTypeValue;
    }

    try validateDesktopEntryValues(file, de, type_value);

    // Application requires Exec unless D-Bus activation is explicitly enabled.
    if (std.mem.eql(u8, type_value, "Application")) {
        const has_exec = de.getValue("Exec") != null;
        const dbus_val = de.getValue("DBusActivatable");
        const has_dbus = dbus_val != null and std.mem.eql(u8, dbus_val.?, "true");
        if (!has_exec and !has_dbus) {
            return errors.ParseError.MissingExecForApplication;
        }
    }

    // Link requires URL
    if (std.mem.eql(u8, type_value, "Link")) {
        if (de.getValue("URL") == null) {
            return errors.ParseError.MissingUrlForLink;
        }
    } else if (de.getValue("URL") != null) {
        return errors.ParseError.InvalidKeyForType;
    }

    try validateActions(file, de, type_value);
}

fn validateDesktopEntryValues(file: *const DesktopFile, group: *const DesktopGroup, entry_type: []const u8) !void {
    for (group.entries.items) |entry| {
        if (entry.locale != null) {
            if (!isLocalizableKey(entry.key)) return errors.ParseError.InvalidKeyForType;
            if (group.getValue(entry.key) == null) return errors.ParseError.MissingUnlocalizedKey;
        }

        if (!isKnownDesktopEntryKey(entry.key)) continue;
        if (!isKeyAllowedForType(entry.key, entry_type)) return errors.ParseError.InvalidKeyForType;

        if (isBooleanKey(entry.key)) {
            _ = ValueType.parseBoolean(entry.value) catch return errors.ParseError.InvalidValue;
        }
        if (isListKey(entry.key)) {
            const values = ValueType.parseList(file.allocator, entry.value) catch return errors.ParseError.InvalidValue;
            defer ValueType.freeList(file.allocator, values);
        }
        if (isAsciiStringKey(entry.key) and !isAsciiString(entry.value)) {
            return errors.ParseError.InvalidValue;
        }
        if (std.mem.eql(u8, entry.key, "Exec") and !isValidExec(entry.value)) {
            return errors.ParseError.InvalidExec;
        }
    }

    try validateDesktopVisibility(file.allocator, group);
}

fn validateDesktopVisibility(allocator: std.mem.Allocator, group: *const DesktopGroup) !void {
    const only_show = group.getValue("OnlyShowIn") orelse return;
    const not_show = group.getValue("NotShowIn") orelse return;

    const only_values = try ValueType.parseList(allocator, only_show);
    defer ValueType.freeList(allocator, only_values);
    const not_values = try ValueType.parseList(allocator, not_show);
    defer ValueType.freeList(allocator, not_values);

    for (only_values) |only| {
        for (not_values) |not| {
            if (std.mem.eql(u8, only, not)) return errors.ParseError.InvalidValue;
        }
    }
}

fn validateActions(file: *const DesktopFile, group: *const DesktopGroup, entry_type: []const u8) !void {
    const actions = group.getValue("Actions") orelse return;
    if (!std.mem.eql(u8, entry_type, "Application")) return errors.ParseError.InvalidKeyForType;

    const action_names = try ValueType.parseList(file.allocator, actions);
    defer ValueType.freeList(file.allocator, action_names);

    const dbus_activatable = std.mem.eql(u8, group.getValue("DBusActivatable") orelse "false", "true");
    for (action_names) |name| {
        if (!DesktopEntry.isValidKeyName(name)) return errors.ParseError.InvalidValue;

        const group_name = try std.fmt.allocPrint(file.allocator, "Desktop Action {s}", .{name});
        defer file.allocator.free(group_name);
        const action = file.getGroup(group_name) orelse return errors.ParseError.MissingActionGroup;

        if (action.getValue("Name") == null) return errors.ParseError.MissingActionKey;
        if (!dbus_activatable and action.getValue("Exec") == null) return errors.ParseError.MissingActionKey;

        for (action.entries.items) |entry| {
            if (entry.locale != null and !std.mem.eql(u8, entry.key, "Name") and !std.mem.eql(u8, entry.key, "Icon")) {
                return errors.ParseError.InvalidKeyForType;
            }
            if (std.mem.eql(u8, entry.key, "Exec")) {
                if (!isAsciiString(entry.value) or !isValidExec(entry.value)) return errors.ParseError.InvalidExec;
            }
        }
    }
}

fn isKnownDesktopEntryKey(key: []const u8) bool {
    const keys = [_][]const u8{
        "Type",             "Version",    "Name",            "GenericName", "NoDisplay",     "Comment",        "Icon",     "Hidden",
        "OnlyShowIn",       "NotShowIn",  "DBusActivatable", "TryExec",     "Exec",          "Path",           "Terminal", "Actions",
        "MimeType",         "Categories", "Implements",      "Keywords",    "StartupNotify", "StartupWMClass", "URL",      "PrefersNonDefaultGPU",
        "SingleMainWindow",
    };
    for (keys) |known| if (std.mem.eql(u8, key, known)) return true;
    return false;
}

fn isLocalizableKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "Name") or
        std.mem.eql(u8, key, "GenericName") or
        std.mem.eql(u8, key, "Comment") or
        std.mem.eql(u8, key, "Icon") or
        std.mem.eql(u8, key, "Keywords");
}

fn isBooleanKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "NoDisplay") or
        std.mem.eql(u8, key, "Hidden") or
        std.mem.eql(u8, key, "DBusActivatable") or
        std.mem.eql(u8, key, "Terminal") or
        std.mem.eql(u8, key, "StartupNotify") or
        std.mem.eql(u8, key, "PrefersNonDefaultGPU") or
        std.mem.eql(u8, key, "SingleMainWindow");
}

fn isListKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "OnlyShowIn") or
        std.mem.eql(u8, key, "NotShowIn") or
        std.mem.eql(u8, key, "Actions") or
        std.mem.eql(u8, key, "MimeType") or
        std.mem.eql(u8, key, "Categories") or
        std.mem.eql(u8, key, "Implements") or
        std.mem.eql(u8, key, "Keywords");
}

fn isAsciiStringKey(key: []const u8) bool {
    return !isLocalizableKey(key) and !isBooleanKey(key) and !isListKey(key);
}

fn isKeyAllowedForType(key: []const u8, entry_type: []const u8) bool {
    if (std.mem.eql(u8, key, "URL")) return std.mem.eql(u8, entry_type, "Link");
    if (std.mem.eql(u8, key, "TryExec") or
        std.mem.eql(u8, key, "Exec") or
        std.mem.eql(u8, key, "Path") or
        std.mem.eql(u8, key, "Terminal") or
        std.mem.eql(u8, key, "Actions") or
        std.mem.eql(u8, key, "MimeType") or
        std.mem.eql(u8, key, "Categories") or
        std.mem.eql(u8, key, "Implements") or
        std.mem.eql(u8, key, "Keywords") or
        std.mem.eql(u8, key, "StartupNotify") or
        std.mem.eql(u8, key, "StartupWMClass") or
        std.mem.eql(u8, key, "PrefersNonDefaultGPU") or
        std.mem.eql(u8, key, "SingleMainWindow") or
        std.mem.eql(u8, key, "DBusActivatable"))
    {
        return std.mem.eql(u8, entry_type, "Application");
    }
    return true;
}

fn isAsciiString(value: []const u8) bool {
    for (value) |byte| {
        if (byte < 0x20 or byte >= 0x7f) return false;
    }
    return true;
}

fn isValidExec(value: []const u8) bool {
    if (value.len == 0 or value[0] == ' ' or !isAsciiString(value)) return false;

    var quoted = false;
    var escaped = false;
    var executable = true;
    var executable_content = false;
    var file_code_count: u8 = 0;
    var index: usize = 0;
    while (index < value.len) : (index += 1) {
        const byte = value[index];
        if (escaped) {
            escaped = false;
            continue;
        }
        if (byte == '\\') {
            escaped = true;
            continue;
        }
        if (byte == '"') {
            if (!quoted and index > 0 and value[index - 1] != ' ') return false;
            if (quoted and index + 1 < value.len and value[index + 1] != ' ') return false;
            quoted = !quoted;
            continue;
        }
        if (byte == ' ' and !quoted) {
            executable = false;
            continue;
        }
        if (byte == '=' and executable) return false;
        if (byte == '%') {
            if (quoted or executable or index + 1 == value.len) return false;
            const code = value[index + 1];
            if (std.mem.indexOfScalar(u8, "%fFuUickdDnNvm", code) == null) return false;
            if (std.mem.indexOfScalar(u8, "fFuU", code) != null) {
                file_code_count += 1;
                if (file_code_count > 1) return false;
            }
            if (std.mem.indexOfScalar(u8, "FUi", code) != null and !isStandaloneFieldCode(value, index)) {
                return false;
            }
            index += 1;
            continue;
        }
        if (executable) executable_content = true;
        if (!quoted and std.mem.indexOfScalar(u8, "'<>~|&;$*?#()`", byte) != null) return false;
    }
    if (quoted or escaped or !executable_content) return false;
    return true;
}

fn isStandaloneFieldCode(value: []const u8, percent_index: usize) bool {
    const before_is_separator = percent_index == 0 or value[percent_index - 1] == ' ';
    const after_index = percent_index + 2;
    const after_is_separator = after_index == value.len or value[after_index] == ' ';
    return before_is_separator and after_is_separator;
}

/// Parse a desktop entry file from a file path.
pub fn parseFile(self: *Parser, io: Io, path: []const u8) !DesktopFile {
    return self.parseFileWithLimit(io, path, std.math.maxInt(usize));
}

/// Parse a desktop entry file while enforcing a caller-provided byte limit.
///
/// The Desktop Entry Specification imposes no one-megabyte limit; callers with
/// untrusted input can opt into a smaller resource limit through this API.
pub fn parseFileWithLimit(self: *Parser, io: Io, path: []const u8, max_bytes: usize) !DesktopFile {
    const content = try Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(max_bytes));
    defer self.allocator.free(content);

    // Validate UTF-8

    if (!std.unicode.utf8ValidateSlice(content)) {
        return errors.ParseError.InvalidUtf8;
    }

    return try self.parse(content);
}

/// Validate a group name according to the specification.
/// Names may contain any characters except '[', ']', and control characters.
fn isValidGroupName(name: []const u8) bool {
    if (name.len == 0) return false;

    for (name) |c| {
        if (c == '[' or c == ']' or c < 0x20 or c == 0x7F or c > 0x7F) {
            return false;
        }
    }

    return true;
}

// ── Unit tests ────────────────────────────────────────────────────────────────

test "parse: valid minimal application" {
    const allocator = std.testing.allocator;
    var p = Parser.init(allocator);
    var f = try p.parse("[Desktop Entry]\nType=Application\nName=Test\nExec=test\n");
    defer f.deinit();
    const de = f.getDesktopEntry().?;
    try std.testing.expectEqualStrings("Application", de.getValue("Type").?);
    try std.testing.expectEqualStrings("Test", de.getValue("Name").?);
}

test "parse: Directory type (no Exec required)" {
    const allocator = std.testing.allocator;
    var p = Parser.init(allocator);
    var f = try p.parse("[Desktop Entry]\nType=Directory\nName=My Dir\n");
    defer f.deinit();
    const de = f.getDesktopEntry().?;
    try std.testing.expectEqualStrings("Directory", de.getValue("Type").?);
}

test "parse: Link type with URL" {
    const allocator = std.testing.allocator;
    var p = Parser.init(allocator);
    var f = try p.parse("[Desktop Entry]\nType=Link\nName=My Link\nURL=https://example.com\n");
    defer f.deinit();
    const de = f.getDesktopEntry().?;
    try std.testing.expectEqualStrings("Link", de.getValue("Type").?);
    try std.testing.expectEqualStrings("https://example.com", de.getValue("URL").?);
}

test "parse: extra groups are allowed" {
    const allocator = std.testing.allocator;
    var p = Parser.init(allocator);
    var f = try p.parse("[Desktop Entry]\nType=Application\nName=App\nExec=app\n\n[Desktop Action edit]\nName=Edit\nExec=app --edit\n");
    defer f.deinit();
    try std.testing.expect(f.hasGroup("Desktop Action edit"));
}

test "parse: localized keys are accepted" {
    const allocator = std.testing.allocator;
    var p = Parser.init(allocator);
    var f = try p.parse("[Desktop Entry]\nType=Application\nName=App\nName[de]=Anwendung\nExec=app\n");
    defer f.deinit();
    const de = f.getDesktopEntry().?;
    try std.testing.expectEqualStrings("App", de.getValue("Name").?);
}

test "parse: retains source and separates syntax from semantic validation" {
    const allocator = std.testing.allocator;
    const source = "# retained\n[Desktop Entry]\nName=App\nType=Application\n";
    var p = Parser.init(allocator);
    var f = try p.parse(source);
    defer f.deinit();

    const copied = try f.toOwnedString(allocator);
    defer allocator.free(copied);
    try std.testing.expectEqualStrings(source, copied);
    try std.testing.expectError(errors.ParseError.MissingExecForApplication, validate(&f));
}

test "parse error: desktop entry must be the first group" {
    const allocator = std.testing.allocator;
    var p = Parser.init(allocator);
    try std.testing.expectError(
        errors.ParseError.DesktopEntryNotFirst,
        p.parse("[Other]\nKey=Value\n[Desktop Entry]\nName=App\nType=Application\nExec=app\n"),
    );
}

test "parse error: group names are ASCII" {
    const allocator = std.testing.allocator;
    var p = Parser.init(allocator);
    try std.testing.expectError(
        errors.ParseError.InvalidGroupName,
        p.parse("[Desktop Entry]\nName=App\nType=Application\nExec=app\n[Grüppe]\nKey=Value\n"),
    );
}

test "parse error: invalid UTF-8 is rejected from memory" {
    const allocator = std.testing.allocator;
    var p = Parser.init(allocator);
    try std.testing.expectError(
        errors.ParseError.InvalidUtf8,
        p.parse("[Desktop Entry]\nName=\xff\nType=Application\nExec=app\n"),
    );
}

test "parse error: missing [Desktop Entry] group" {
    const allocator = std.testing.allocator;
    var p = Parser.init(allocator);
    const result = p.parse("[SomeOtherGroup]\nKey=Value\n");
    try std.testing.expectError(errors.ParseError.DesktopEntryNotFirst, result);
}

test "parse error: missing Name key" {
    const allocator = std.testing.allocator;
    var p = Parser.init(allocator);
    const result = p.parseAndValidate("[Desktop Entry]\nType=Application\nExec=app\n");
    try std.testing.expectError(errors.ParseError.MissingRequiredKey, result);
}

test "parse error: missing Type key" {
    const allocator = std.testing.allocator;
    var p = Parser.init(allocator);
    const result = p.parseAndValidate("[Desktop Entry]\nName=App\nExec=app\n");
    try std.testing.expectError(errors.ParseError.MissingRequiredKey, result);
}

test "parse error: invalid Type value" {
    const allocator = std.testing.allocator;
    var p = Parser.init(allocator);
    const result = p.parseAndValidate("[Desktop Entry]\nName=App\nType=UnknownType\nExec=app\n");
    try std.testing.expectError(errors.ParseError.InvalidTypeValue, result);
}

test "parse error: Application without Exec" {
    const allocator = std.testing.allocator;
    var p = Parser.init(allocator);
    const result = p.parseAndValidate("[Desktop Entry]\nName=App\nType=Application\n");
    try std.testing.expectError(errors.ParseError.MissingExecForApplication, result);
}

test "parse error: Link without URL" {
    const allocator = std.testing.allocator;
    var p = Parser.init(allocator);
    const result = p.parseAndValidate("[Desktop Entry]\nName=MyLink\nType=Link\n");
    try std.testing.expectError(errors.ParseError.MissingUrlForLink, result);
}

test "parse error: duplicate group" {
    const allocator = std.testing.allocator;
    var p = Parser.init(allocator);
    const result = p.parse("[Desktop Entry]\nType=Application\nName=App\nExec=app\n\n[Desktop Entry]\nKey=Value\n");
    try std.testing.expectError(errors.ParseError.DuplicateGroup, result);
}

test "parse error: invalid group header (no closing bracket)" {
    const allocator = std.testing.allocator;
    var p = Parser.init(allocator);
    const result = p.parse("[Desktop Entry]\nType=Application\nName=App\nExec=app\n\n[No Closing Bracket\nKey=Value\n");
    try std.testing.expectError(errors.ParseError.InvalidGroupHeader, result);
}

test "parse error: invalid key name (spaces not allowed)" {
    const allocator = std.testing.allocator;
    var p = Parser.init(allocator);
    const result = p.parse("[Desktop Entry]\nType=Application\nName=App\nExec=app\nInvalid Key=value\n");
    try std.testing.expectError(errors.ParseError.InvalidKeyName, result);
}

test "parse error: invalid line (no equals sign)" {
    const allocator = std.testing.allocator;
    var p = Parser.init(allocator);
    const result = p.parse("[Desktop Entry]\nType=Application\nName=App\nExec=app\nThis line has no equals sign\n");
    try std.testing.expectError(errors.ParseError.InvalidLine, result);
}
