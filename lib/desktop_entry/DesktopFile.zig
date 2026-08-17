//! Top-level representation of a parsed XDG desktop entry file.
//! According to the specification, desktop entry files contain groups (sections)
//! with key-value pairs. The most important group is [Desktop Entry].

const std = @import("std");
const builtin = @import("builtin");
const DesktopGroup = @import("DesktopGroup.zig");
const ValueType = @import("ValueType.zig");
const Io = std.Io;

const DesktopFile = @This();

/// All groups in the file, keyed by group name.
groups: std.StringHashMap(DesktopGroup),

/// Group names in source order. This is kept independently from the lookup
/// map because hash-map iteration is not a serialization order.
group_order: std.ArrayList([]const u8),

/// Original UTF-8 source. Keeping this losslessly allows a caller to rewrite a
/// parsed file without discarding comments, blank lines, unknown fields, or
/// source ordering that it does not otherwise need to interpret.
source: ?[]u8 = null,

/// Allocator used for all memory allocations
allocator: std.mem.Allocator,

/// Initialize an empty desktop file
pub fn init(allocator: std.mem.Allocator) DesktopFile {
    return .{
        .groups = std.StringHashMap(DesktopGroup).init(allocator),
        .group_order = .empty,
        .allocator = allocator,
    };
}

/// Free all memory associated with this desktop file
pub fn deinit(self: *DesktopFile) void {
    var it = self.groups.iterator();
    while (it.next()) |kv| {
        self.allocator.free(kv.key_ptr.*);
        kv.value_ptr.deinit(self.allocator);
    }
    self.groups.deinit();

    for (self.group_order.items) |name| self.allocator.free(name);
    self.group_order.deinit(self.allocator);

    if (self.source) |source| self.allocator.free(source);
}

/// Store an owned lossless source copy for later serialization.
pub fn setSource(self: *DesktopFile, source: []const u8) !void {
    std.debug.assert(self.source == null);
    self.source = try self.allocator.dupe(u8, source);
}

/// Return an owned, byte-for-byte copy of the parsed desktop entry file.
///
/// This is intentionally source-preserving rather than a normalizing writer:
/// the specification requires unsupported fields to survive rewrites.
pub fn toOwnedString(self: *const DesktopFile, allocator: std.mem.Allocator) ![]u8 {
    const source = self.source orelse return error.SourceUnavailable;
    return allocator.dupe(u8, source);
}

/// Get the main [Desktop Entry] group if it exists
pub fn getDesktopEntry(self: *const DesktopFile) ?*const DesktopGroup {
    return self.groups.getPtr("Desktop Entry");
}

/// Add a new group to the file.
/// Duplicates the group_name string internally.
pub fn putGroup(self: *DesktopFile, group_name: []const u8, group: DesktopGroup) !void {
    const owned_name = try self.allocator.dupe(u8, group_name);
    errdefer self.allocator.free(owned_name);
    const ordered_name = try self.allocator.dupe(u8, group_name);
    var order_added = false;
    errdefer if (!order_added) self.allocator.free(ordered_name);
    try self.group_order.append(self.allocator, ordered_name);
    order_added = true;
    errdefer self.allocator.free(self.group_order.pop().?);
    try self.groups.put(owned_name, group);
}

/// Get a group by name
pub fn getGroup(self: *const DesktopFile, name: []const u8) ?*const DesktopGroup {
    return self.groups.getPtr(name);
}

/// Return true if a group with the given name exists
pub fn hasGroup(self: *const DesktopFile, name: []const u8) bool {
    return self.groups.contains(name);
}

// ── Convenience accessors for [Desktop Entry] keys ───────────────────────────

/// Return the raw value of the `Type` key, or null if absent
pub fn getType(self: *const DesktopFile) ?[]const u8 {
    const de = self.getDesktopEntry() orelse return null;
    return de.getValue("Type");
}

/// Return the raw value of the `Name` key, or null if absent
pub fn getName(self: *const DesktopFile) ?[]const u8 {
    const de = self.getDesktopEntry() orelse return null;
    return de.getValue("Name");
}

/// Return the localized `Name` selected for `locale`, falling back to `Name`.
pub fn getLocalizedName(self: *const DesktopFile, locale: ?[]const u8) ?[]const u8 {
    const de = self.getDesktopEntry() orelse return null;
    return de.getLocalizedValue("Name", locale);
}

/// Return the localized value of a standard key from `[Desktop Entry]`.
pub fn getLocalizedValue(self: *const DesktopFile, key: []const u8, locale: ?[]const u8) ?[]const u8 {
    const de = self.getDesktopEntry() orelse return null;
    return de.getLocalizedValue(key, locale);
}

/// Parse a boolean standard key, returning null only if it is absent.
pub fn getBoolean(self: *const DesktopFile, key: []const u8) !?bool {
    const de = self.getDesktopEntry() orelse return null;
    return try de.getBoolean(key);
}

/// Parse a list standard key, returning null only if it is absent.
/// The returned list is owned by the caller; release it with `ValueType.freeList`.
pub fn getList(self: *const DesktopFile, allocator: std.mem.Allocator, key: []const u8) !?[][]const u8 {
    const de = self.getDesktopEntry() orelse return null;
    return try de.getList(allocator, key);
}

/// Whether this entry should be displayed for the supplied desktop names.
///
/// `desktop_names` is the colon-separated value of `$XDG_CURRENT_DESKTOP`.
/// `Hidden=true` always hides an entry. A matching `OnlyShowIn` wins; a
/// matching `NotShowIn` hides it; and `OnlyShowIn` without a match hides it.
pub fn shouldShowIn(self: *const DesktopFile, allocator: std.mem.Allocator, desktop_names: []const u8) !bool {
    const de = self.getDesktopEntry() orelse return false;
    if (try de.getBoolean("Hidden") orelse false) return false;

    const only_show = try de.getList(allocator, "OnlyShowIn");
    defer if (only_show) |values| ValueType.freeList(allocator, values);
    const not_show = try de.getList(allocator, "NotShowIn");
    defer if (not_show) |values| ValueType.freeList(allocator, values);

    var desktops = std.mem.splitScalar(u8, desktop_names, ':');
    while (desktops.next()) |desktop| {
        if (desktop.len == 0) continue;
        if (only_show) |values| {
            if (contains(values, desktop)) return true;
        }
        if (not_show) |values| {
            if (contains(values, desktop)) return false;
        }
    }

    return only_show == null;
}

/// Retrieve a declared desktop action group by its identifier.
///
/// Groups not listed in `Actions` must be ignored by implementations and are
/// therefore not returned.
pub fn getAction(self: *const DesktopFile, allocator: std.mem.Allocator, identifier: []const u8) !?*const DesktopGroup {
    if (!@import("DesktopEntry.zig").isValidKeyName(identifier)) return null;

    const de = self.getDesktopEntry() orelse return null;
    const actions = try de.getList(allocator, "Actions") orelse return null;
    defer ValueType.freeList(allocator, actions);
    if (!contains(actions, identifier)) return null;

    const prefix = "Desktop Action ";
    for (self.group_order.items) |name| {
        if (std.mem.startsWith(u8, name, prefix) and std.mem.eql(u8, name[prefix.len..], identifier)) {
            return self.getGroup(name);
        }
    }
    return null;
}

/// Resolve the optional `TryExec` command against `path_env`.
///
/// A null result means the key is absent, the command could not be found, or
/// the candidate is not executable. The result is owned by the caller.
pub fn findTryExec(self: *const DesktopFile, allocator: std.mem.Allocator, io: Io, path_env: []const u8) !?[]u8 {
    const de = self.getDesktopEntry() orelse return null;
    const command = de.getValue("TryExec") orelse return null;
    if (command.len == 0) return null;

    if (std.fs.path.isAbsolute(command)) {
        return if (isExecutable(io, command)) try allocator.dupe(u8, command) else null;
    }

    var paths = std.mem.splitScalar(u8, path_env, std.fs.path.delimiter);
    while (paths.next()) |path| {
        if (path.len == 0) continue;
        const candidate = try std.mem.join(allocator, "/", &.{ path, command });
        if (isExecutable(io, candidate)) return candidate;
        allocator.free(candidate);
    }
    return null;
}

fn isExecutable(io: Io, path: []const u8) bool {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (stat.kind != .file) return false;
    if (comptime builtin.os.tag == .windows) return true;
    return stat.permissions.toMode() & 0o111 != 0;
}

fn contains(values: []const []const u8, needle: []const u8) bool {
    for (values) |value| if (std.mem.eql(u8, value, needle)) return true;
    return false;
}

/// Return the raw value of the `Exec` key, or null if absent
pub fn getExec(self: *const DesktopFile) ?[]const u8 {
    const de = self.getDesktopEntry() orelse return null;
    return de.getValue("Exec");
}

/// Return the raw value of the `URL` key, or null if absent
pub fn getURL(self: *const DesktopFile) ?[]const u8 {
    const de = self.getDesktopEntry() orelse return null;
    return de.getValue("URL");
}
