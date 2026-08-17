//! Represents a group (section) in a desktop entry file.
//! Groups are denoted by [GroupName] headers and contain key-value entries.
//! According to the spec, group names may contain all ASCII characters
//! except '[', ']', and control characters.

const std = @import("std");
const Entry = @import("DesktopEntry.zig");
const Comment = @import("DesktopComment.zig");
const ValueType = @import("ValueType.zig");

const Group = @This();

/// All entries in this group, preserving insertion order
entries: std.ArrayList(Entry),

/// Index mapping full keys (including [locale] suffix) to their position in
/// the entries list for O(1) lookup.
/// Key format: "Name" or "Name[de]"
entry_index: std.StringHashMap(usize),

/// Comments that appear in this group (preserved for spec compliance)
comments: std.ArrayList(Comment),

/// Initialize an empty group
pub fn init(allocator: std.mem.Allocator) Group {
    return .{
        .entries = .empty,
        .entry_index = std.StringHashMap(usize).init(allocator),
        .comments = .empty,
    };
}

/// Free all memory associated with this group
pub fn deinit(self: *Group, allocator: std.mem.Allocator) void {
    for (self.entries.items) |*entry| {
        entry.deinit(allocator);
    }
    self.entries.deinit(allocator);

    var it = self.entry_index.iterator();
    while (it.next()) |kv| {
        allocator.free(kv.key_ptr.*);
    }
    self.entry_index.deinit();

    for (self.comments.items) |*comment| {
        comment.deinit(allocator);
    }
    self.comments.deinit(allocator);
}

/// Add an entry to this group.
/// Takes ownership of the entry.
/// The index key is "key" when there is no locale, or "key[locale]" when
/// a locale is present — so Name=... and Name[de]=... are stored separately.
pub fn putEntry(self: *Group, allocator: std.mem.Allocator, entry: Entry) !void {
    // Build the full index key: "Name" or "Name[de]"
    const index_key = if (entry.locale) |loc|
        try std.fmt.allocPrint(allocator, "{s}[{s}]", .{ entry.key, loc })
    else
        try allocator.dupe(u8, entry.key);
    errdefer allocator.free(index_key);

    if (self.entry_index.get(index_key)) |existing_index| {
        // Duplicate key — replace the old entry, keep the index key we already own
        self.entries.items[existing_index].deinit(allocator);
        self.entries.items[existing_index] = entry;
        allocator.free(index_key); // we won't put this into the map
    } else {
        const idx = self.entries.items.len;
        try self.entries.append(allocator, entry);
        try self.entry_index.put(index_key, idx);
    }
}

/// Get an entry by its base key name (no locale variant).
pub fn getEntry(self: *const Group, key: []const u8) ?*const Entry {
    const index = self.entry_index.get(key) orelse return null;
    return &self.entries.items[index];
}

/// Get the raw value of a key (base key, no locale).
pub fn getValue(self: *const Group, key: []const u8) ?[]const u8 {
    const entry = self.getEntry(key) orelse return null;
    return entry.value;
}

/// Get a localized value using the Desktop Entry locale fallback sequence.
///
/// The exact locale wins, then progressively less-specific locale variants,
/// then the unlocalized key. `locale == null` selects the unlocalized value.
pub fn getLocalizedValue(self: *const Group, key: []const u8, locale: ?[]const u8) ?[]const u8 {
    const requested = locale orelse return self.getValue(key);

    var best: ?*const Entry = null;
    var best_rank: u8 = std.math.maxInt(u8);
    for (self.entries.items) |*entry| {
        if (!std.mem.eql(u8, entry.key, key)) continue;
        const entry_locale = entry.locale orelse continue;
        const rank = localeMatchRank(requested, entry_locale) orelse continue;
        if (rank < best_rank) {
            best = entry;
            best_rank = rank;
        }
    }

    if (best) |entry| return entry.value;
    return self.getValue(key);
}

/// Parse a boolean entry, returning null only when the key is absent.
pub fn getBoolean(self: *const Group, key: []const u8) !?bool {
    const value = self.getValue(key) orelse return null;
    return try ValueType.parseBoolean(value);
}

/// Parse a semicolon-separated entry, returning null only when the key is absent.
/// The returned list is owned by the caller; release it with `ValueType.freeList`.
pub fn getList(self: *const Group, allocator: std.mem.Allocator, key: []const u8) !?[][]const u8 {
    const value = self.getValue(key) orelse return null;
    return try ValueType.parseList(allocator, value);
}

fn localeMatchRank(requested: []const u8, candidate: []const u8) ?u8 {
    if (std.mem.eql(u8, requested, candidate)) return 0;

    const requested_parts = splitLocale(requested);
    const candidate_parts = splitLocale(candidate);
    if (!std.ascii.eqlIgnoreCase(requested_parts.language, candidate_parts.language)) return null;

    if (requested_parts.country) |country| {
        if (candidate_parts.country) |candidate_country| {
            if (std.ascii.eqlIgnoreCase(country, candidate_country)) {
                if (requested_parts.modifier) |modifier| {
                    if (candidate_parts.modifier) |candidate_modifier| {
                        if (std.ascii.eqlIgnoreCase(modifier, candidate_modifier)) return 1;
                    }
                }
                return 2;
            }
        }
    }

    if (requested_parts.modifier) |modifier| {
        if (candidate_parts.modifier) |candidate_modifier| {
            if (std.ascii.eqlIgnoreCase(modifier, candidate_modifier)) return 3;
        }
    }

    if (candidate_parts.country == null and candidate_parts.modifier == null) return 4;
    return null;
}

const LocaleParts = struct {
    language: []const u8,
    country: ?[]const u8,
    modifier: ?[]const u8,
};

fn splitLocale(locale: []const u8) LocaleParts {
    const language_end = std.mem.indexOfAny(u8, locale, "_.@") orelse locale.len;
    var result: LocaleParts = .{
        .language = locale[0..language_end],
        .country = null,
        .modifier = null,
    };

    var index = language_end;
    if (index < locale.len and locale[index] == '_') {
        index += 1;
        const end = std.mem.indexOfAnyPos(u8, locale, index, ".@") orelse locale.len;
        result.country = locale[index..end];
        index = end;
    }
    if (index < locale.len and locale[index] == '.') {
        index += 1;
        index = (std.mem.indexOfScalarPos(u8, locale, index, '@') orelse locale.len);
    }
    if (index < locale.len and locale[index] == '@') {
        result.modifier = locale[index + 1 ..];
    }
    return result;
}

/// Add a comment to this group
pub fn addComment(self: *Group, allocator: std.mem.Allocator, comment: Comment) !void {
    try self.comments.append(allocator, comment);
}

test "localized value follows locale fallback" {
    const allocator = std.testing.allocator;
    var group = Group.init(allocator);
    defer group.deinit(allocator);

    try group.putEntry(allocator, .init(
        try allocator.dupe(u8, "Name"),
        try allocator.dupe(u8, "Default"),
        null,
    ));
    try group.putEntry(allocator, .init(
        try allocator.dupe(u8, "Name"),
        try allocator.dupe(u8, "French"),
        try allocator.dupe(u8, "fr"),
    ));
    try group.putEntry(allocator, .init(
        try allocator.dupe(u8, "Name"),
        try allocator.dupe(u8, "Canadian French"),
        try allocator.dupe(u8, "fr_CA"),
    ));

    try std.testing.expectEqualStrings("Canadian French", group.getLocalizedValue("Name", "fr_CA.UTF-8").?);
    try std.testing.expectEqualStrings("French", group.getLocalizedValue("Name", "fr_BE").?);
    try std.testing.expectEqualStrings("Default", group.getLocalizedValue("Name", "de_DE").?);
}
