//! XDG library for working with XDG standards.

const std = @import("std");

pub const base_directory = @import("base_directory.zig");
pub const desktop_entry = @import("desktop_entry.zig");

comptime {
    std.testing.refAllDecls(@This());
}
