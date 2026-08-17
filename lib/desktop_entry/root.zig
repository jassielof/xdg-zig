//! XDG Desktop Entry Parser Library
//!
//! A compliant parser for XDG Desktop Entry files according to the specification: https://specifications.freedesktop.org/desktop-entry/latest/

const std = @import("std");

pub const DesktopComment = @import("DesktopComment.zig");
pub const DesktopEntry = @import("DesktopEntry.zig");
pub const DesktopFile = @import("DesktopFile.zig");
pub const DesktopGroup = @import("DesktopGroup.zig");
pub const errors = @import("errors.zig");
pub const ParseError = errors.ParseError;
pub const Parser = @import("Parser.zig");
pub const ValueType = @import("ValueType.zig");

// Core types
// Re-export common error types
/// Parse a desktop entry file from a file path.
/// Convenience function that creates a parser and parses the file.
pub fn parseFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !DesktopFile {
    var parser = Parser.init(allocator);
    return try parser.parseFile(io, path);
}

/// Parse and validate a desktop entry file from a file path.
pub fn parseValidFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !DesktopFile {
    var parser = Parser.init(allocator);
    var file = try parser.parseFile(io, path);
    errdefer file.deinit();
    try validate(&file);
    return file;
}

/// Parse a desktop entry file from a string
/// Convenience function that creates a parser and parses the content
pub fn parseString(allocator: std.mem.Allocator, content: []const u8) !DesktopFile {
    var parser = Parser.init(allocator);
    return try parser.parse(content);
}

/// Parse and validate a desktop entry file from a string.
pub fn parseValidString(allocator: std.mem.Allocator, content: []const u8) !DesktopFile {
    var parser = Parser.init(allocator);
    return try parser.parseAndValidate(content);
}

/// Validate a parsed desktop entry's semantic constraints.
pub fn validate(file: *const DesktopFile) !void {
    return Parser.validate(file);
}

test parseString {
    const allocator = std.testing.allocator;

    const content =
        \\# Sample desktop entry
        \\[Desktop Entry]
        \\Name=Sample App
        \\Exec=sample-app
        \\Type=Application
        \\
    ;

    var desktop_file = try parseString(allocator, content);
    defer desktop_file.deinit();

    try std.testing.expectEqual(@as(usize, 1), desktop_file.groups.count());
    const group = desktop_file.getDesktopEntry().?;
    try std.testing.expectEqual(@as(usize, 3), group.entries.items.len);
    try std.testing.expect(std.mem.eql(u8, group.entries.items[0].key, "Name"));
    try std.testing.expect(std.mem.eql(u8, group.entries.items[0].value, "Sample App"));
    try std.testing.expect(std.mem.eql(u8, group.entries.items[1].key, "Exec"));
    try std.testing.expect(std.mem.eql(u8, group.entries.items[1].value, "sample-app"));
}

comptime {
    std.testing.refAllDecls(@This());
}
