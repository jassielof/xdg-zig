//! XDG Base Directory Specification implementation.
//!
//! Implements version 0.8 of the spec: https://specifications.freedesktop.org/basedir-spec/latest/
//!
//! Most public functions accept an optional `?*const std.process.Environ.Map`. When non-null the map is used instead of the real process environment, which allows deterministic unit testing without mutating global state. `xdgRuntimeDir` uses the real environment via its public API.
//!
//! Functions returning a single path return a `[]u8` owned by the caller. Directory list functions return a `[][]u8`; use `freeDirs` to release them.
//!
//! Spec rule: paths in env vars MUST be absolute; relative paths are silently ignored when building directory lists.

const std = @import("std");
const Allocator = std.mem.Allocator;
const EnvironMap = std.process.Environ.Map;
const fsp = std.fs.path;
const Io = std.Io;
const builtin = @import("builtin");

/// Look up a key in an environment map (which must be provided by the caller).
///
/// Returns an allocated copy owned by the caller, or null if absent/empty.
fn envGet(
    allocator: Allocator,
    env_map: ?*const EnvironMap,
    key: []const u8,
) !?[]u8 {
    const val = if (env_map) |map|
        map.get(key) orelse return null
    else
        return std.process.Environ.getAlloc(processEnviron(), allocator, key) catch |err| switch (err) {
            error.EnvironmentVariableMissing => return null,
            else => return err,
        };
    return try allocator.dupe(u8, val);
}

/// Read an env var and return it only when non-empty and absolute.
///
/// Returns null when absent, empty, or relative. Caller owns the result.
fn getAbsEnvVar(
    allocator: Allocator,
    env_map: ?*const EnvironMap,
    key: []const u8,
) !?[]u8 {
    const val = try envGet(allocator, env_map, key) orelse return null;
    errdefer allocator.free(val);

    if (val.len == 0 or !fsp.isAbsolute(val)) {
        allocator.free(val);
        return null;
    }

    return val;
}

/// Return an absolute user home directory. Checks HOME then USERPROFILE. Caller owns.
fn getHomeDir(allocator: Allocator, env: ?*const EnvironMap) ![]u8 {
    if (try getAbsEnvVar(allocator, env, "HOME")) |h| return h;
    if (try getAbsEnvVar(allocator, env, "USERPROFILE")) |h| return h;
    return error.EnvironmentVariableMissing;
}

/// Split a platform-path-separated list and append only absolute entries.
///
/// Uses the unmanaged ArrayList API: pass allocator to `append`.
fn collectAbsolutePaths(
    allocator: Allocator,
    list_str: []const u8,
    out: *std.ArrayList([]u8),
) !void {
    var iter = std.mem.splitScalar(u8, list_str, fsp.delimiter);
    while (iter.next()) |entry| {
        // Whitespace is part of a path. Trimming it could turn an invalid
        // relative path such as " /tmp" into a different, valid path.
        if (entry.len == 0 or !fsp.isAbsolute(entry)) continue;
        try out.append(allocator, try allocator.dupe(u8, entry));
    }
}

/// Free all items in the list then the list storage itself (errdefer helper).
fn freeDirsList(allocator: Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |item| allocator.free(item);
    list.deinit(allocator);
}

/// `$XDG_DATA_HOME` or `$HOME/.local/share`. Caller must free.
pub fn xdgDataHome(allocator: Allocator, env: ?*const EnvironMap) ![]u8 {
    if (try getAbsEnvVar(allocator, env, "XDG_DATA_HOME")) |v| return v;
    const home = try getHomeDir(allocator, env);
    defer allocator.free(home);
    return std.mem.join(allocator, "/", &.{ home, ".local", "share" });
}

/// `$XDG_CONFIG_HOME` or `$HOME/.config`. Caller must free.
pub fn xdgConfigHome(allocator: Allocator, env: ?*const EnvironMap) ![]u8 {
    if (try getAbsEnvVar(allocator, env, "XDG_CONFIG_HOME")) |v| return v;
    const home = try getHomeDir(allocator, env);
    defer allocator.free(home);
    return std.mem.join(allocator, "/", &.{ home, ".config" });
}

/// `$XDG_STATE_HOME` or `$HOME/.local/state`. Caller must free.
pub fn xdgStateHome(allocator: Allocator, env: ?*const EnvironMap) ![]u8 {
    if (try getAbsEnvVar(allocator, env, "XDG_STATE_HOME")) |v| return v;
    const home = try getHomeDir(allocator, env);
    defer allocator.free(home);
    return std.mem.join(allocator, "/", &.{ home, ".local", "state" });
}

/// `$XDG_CACHE_HOME` or `$HOME/.cache`. Caller must free.
pub fn xdgCacheHome(allocator: Allocator, env: ?*const EnvironMap) ![]u8 {
    if (try getAbsEnvVar(allocator, env, "XDG_CACHE_HOME")) |v| return v;
    const home = try getHomeDir(allocator, env);
    defer allocator.free(home);
    return std.mem.join(allocator, "/", &.{ home, ".cache" });
}

/// `$HOME/.local/bin` (no env var override per spec). Caller must free.
pub fn xdgExecutableHome(allocator: Allocator, env: ?*const EnvironMap) ![]u8 {
    const home = try getHomeDir(allocator, env);
    defer allocator.free(home);
    return std.mem.join(allocator, "/", &.{ home, ".local", "bin" });
}

/// `$XDG_RUNTIME_DIR` when set to an absolute path; otherwise null.
///
/// The specification allows an application to choose a replacement directory
/// when this variable is unavailable. Returning a guessed `/run/user/$UID`
/// path is not a safe replacement: it may not exist and its ownership,
/// lifetime, and permissions cannot be assumed. Callers that need a fallback
/// must create and own one with the appropriate platform-specific guarantees.
///
/// Caller must free the returned slice when non-null.
pub fn xdgRuntimeDir(allocator: Allocator) !?[]u8 {
    return xdgRuntimeDirFromEnv(allocator, null);
}

/// As `xdgRuntimeDir`, but reads from `env` when supplied.
pub fn xdgRuntimeDirFromEnv(allocator: Allocator, env: ?*const EnvironMap) !?[]u8 {
    return getAbsEnvVar(allocator, env, "XDG_RUNTIME_DIR");
}

/// Return `$XDG_RUNTIME_DIR` only when it passes the observable security
/// checks in `validateRuntimeDir`. Caller owns a non-null result.
pub fn xdgRuntimeDirValidated(allocator: Allocator, io: Io, env: ?*const EnvironMap) !?[]u8 {
    const path = try xdgRuntimeDirFromEnv(allocator, env);
    errdefer if (path) |value| allocator.free(value);
    if (path) |value| try validateRuntimeDir(io, value);
    return path;
}

/// Check the portable security requirements that can be observed for a runtime
/// directory: it must be an absolute directory and, on POSIX targets, must not
/// grant group or other permissions. The operating system owns the remaining
/// lifetime and ownership guarantees of `$XDG_RUNTIME_DIR`.
pub fn validateRuntimeDir(io: Io, path: []const u8) !void {
    if (!fsp.isAbsolute(path)) return error.InvalidRuntimeDirectory;

    const stat = try Io.Dir.cwd().statFile(io, path, .{});
    if (stat.kind != .directory) return error.InvalidRuntimeDirectory;

    if (comptime builtin.os.tag != .windows and builtin.os.tag != .wasi) {
        if (stat.permissions.toMode() & 0o077 != 0) {
            return error.InsecureRuntimeDirectory;
        }
    }
}

/// `[xdgDataHome] ++ $XDG_DATA_DIRS` (default: /usr/local/share, /usr/share).
///
/// Relative paths in the env var are silently skipped. Caller must `freeDirs`.
pub fn xdgDataDirs(allocator: Allocator, env: ?*const EnvironMap) ![][]u8 {
    var list: std.ArrayList([]u8) = .empty;
    errdefer freeDirsList(allocator, &list);

    try list.append(allocator, try xdgDataHome(allocator, env));

    const dirs_val = try envGet(allocator, env, "XDG_DATA_DIRS");
    if (dirs_val) |dv| {
        defer allocator.free(dv);
        if (dv.len > 0) {
            try collectAbsolutePaths(allocator, dv, &list);
        } else {
            try list.append(allocator, try allocator.dupe(u8, "/usr/local/share"));
            try list.append(allocator, try allocator.dupe(u8, "/usr/share"));
        }
    } else {
        try list.append(allocator, try allocator.dupe(u8, "/usr/local/share"));
        try list.append(allocator, try allocator.dupe(u8, "/usr/share"));
    }

    return list.toOwnedSlice(allocator);
}

/// `[xdgConfigHome] ++ $XDG_CONFIG_DIRS` (default: /etc/xdg).
///
/// Relative paths in the env var are silently skipped. Caller must `freeDirs`.
pub fn xdgConfigDirs(allocator: Allocator, env: ?*const EnvironMap) ![][]u8 {
    var list: std.ArrayList([]u8) = .empty;
    errdefer freeDirsList(allocator, &list);

    try list.append(allocator, try xdgConfigHome(allocator, env));

    const dirs_val = try envGet(allocator, env, "XDG_CONFIG_DIRS");
    if (dirs_val) |dv| {
        defer allocator.free(dv);
        if (dv.len > 0) {
            try collectAbsolutePaths(allocator, dv, &list);
        } else {
            try list.append(allocator, try allocator.dupe(u8, "/etc/xdg"));
        }
    } else {
        try list.append(allocator, try allocator.dupe(u8, "/etc/xdg"));
    }

    return list.toOwnedSlice(allocator);
}

/// Whether `resource` can safely be resolved below an XDG base directory.
///
/// Absolute paths and parent-directory components would escape the selected
/// base directory and therefore are not valid XDG resource paths.
pub fn isValidResourcePath(resource: []const u8) bool {
    if (resource.len == 0 or fsp.isAbsolute(resource)) return false;

    var components = std.mem.tokenizeAny(u8, resource, "/\\");
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, "..")) return false;
    }
    return true;
}

/// Search data dirs for a relative `resource` path; return first existing match.
///
/// Caller must free the returned path (when non-null).
pub fn findDataFile(allocator: Allocator, io: Io, env: ?*const EnvironMap, resource: []const u8) !?[]u8 {
    if (!isValidResourcePath(resource)) return error.InvalidResourcePath;
    const dirs = try xdgDataDirs(allocator, env);
    defer freeDirs(allocator, dirs);
    for (dirs) |dir| {
        const candidate = try std.mem.join(allocator, "/", &.{ dir, resource });
        if (Io.Dir.accessAbsolute(io, candidate, .{})) |_| {
            return candidate;
        } else |_| {
            allocator.free(candidate);
        }
    }
    return null;
}

/// Search config dirs for a relative `resource` path; return first existing match.
///
/// Caller must free the returned path (when non-null).
pub fn findConfigFile(allocator: Allocator, io: Io, env: ?*const EnvironMap, resource: []const u8) !?[]u8 {
    if (!isValidResourcePath(resource)) return error.InvalidResourcePath;
    const dirs = try xdgConfigDirs(allocator, env);
    defer freeDirs(allocator, dirs);
    for (dirs) |dir| {
        const candidate = try std.mem.join(allocator, "/", &.{ dir, resource });
        if (Io.Dir.accessAbsolute(io, candidate, .{})) |_| {
            return candidate;
        } else |_| {
            allocator.free(candidate);
        }
    }
    return null;
}

/// Ensure a private directory exists below `$XDG_DATA_HOME` and return it.
pub fn ensureDataPath(allocator: Allocator, io: Io, env: ?*const EnvironMap, resource: []const u8) ![]u8 {
    const base = try xdgDataHome(allocator, env);
    defer allocator.free(base);
    return ensurePrivatePath(allocator, io, base, resource);
}

/// Ensure a private directory exists below `$XDG_CONFIG_HOME` and return it.
pub fn ensureConfigPath(allocator: Allocator, io: Io, env: ?*const EnvironMap, resource: []const u8) ![]u8 {
    const base = try xdgConfigHome(allocator, env);
    defer allocator.free(base);
    return ensurePrivatePath(allocator, io, base, resource);
}

/// Ensure a private directory exists below `$XDG_CACHE_HOME` and return it.
pub fn ensureCachePath(allocator: Allocator, io: Io, env: ?*const EnvironMap, resource: []const u8) ![]u8 {
    const base = try xdgCacheHome(allocator, env);
    defer allocator.free(base);
    return ensurePrivatePath(allocator, io, base, resource);
}

/// Ensure a private directory exists below `$XDG_STATE_HOME` and return it.
pub fn ensureStatePath(allocator: Allocator, io: Io, env: ?*const EnvironMap, resource: []const u8) ![]u8 {
    const base = try xdgStateHome(allocator, env);
    defer allocator.free(base);
    return ensurePrivatePath(allocator, io, base, resource);
}

fn ensurePrivatePath(allocator: Allocator, io: Io, base: []const u8, resource: []const u8) ![]u8 {
    if (!isValidResourcePath(resource)) return error.InvalidResourcePath;
    const path = try std.mem.join(allocator, "/", &.{ base, resource });
    errdefer allocator.free(path);

    _ = try Io.Dir.cwd().createDirPathStatus(io, path, privateDirPermissions());
    return path;
}

fn privateDirPermissions() Io.File.Permissions {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return .default_dir;
    return @enumFromInt(0o700);
}

/// Free a slice of owned path strings returned by xdgDataDirs / xdgConfigDirs.
pub fn freeDirs(allocator: Allocator, dirs: [][]u8) void {
    for (dirs) |d| allocator.free(d);
    allocator.free(dirs);
}

fn makeEnv(allocator: Allocator) !EnvironMap {
    var env = EnvironMap.init(allocator);
    try env.put("HOME", "/home/testuser");
    return env;
}

fn processEnviron() std.process.Environ {
    return .{ .block = if (builtin.os.tag == .windows) .global else .empty };
}

test "xdgDataHome: default from HOME" {
    const allocator = std.testing.allocator;
    var env = try makeEnv(allocator);
    defer env.deinit();
    const h = try xdgDataHome(allocator, &env);
    defer allocator.free(h);
    try std.testing.expectEqualStrings("/home/testuser/.local/share", h);
}

test "xdgDataHome: env var override" {
    const allocator = std.testing.allocator;
    var env = try makeEnv(allocator);
    defer env.deinit();
    try env.put("XDG_DATA_HOME", "/custom/data");
    const h = try xdgDataHome(allocator, &env);
    defer allocator.free(h);
    try std.testing.expectEqualStrings("/custom/data", h);
}

test "xdgDataHome: relative path in env var is ignored (falls back to default)" {
    const allocator = std.testing.allocator;
    var env = try makeEnv(allocator);
    defer env.deinit();
    try env.put("XDG_DATA_HOME", "relative/path");
    const h = try xdgDataHome(allocator, &env);
    defer allocator.free(h);
    try std.testing.expectEqualStrings("/home/testuser/.local/share", h);
}

test "xdgConfigHome: default from HOME" {
    const allocator = std.testing.allocator;
    var env = try makeEnv(allocator);
    defer env.deinit();
    const h = try xdgConfigHome(allocator, &env);
    defer allocator.free(h);
    try std.testing.expectEqualStrings("/home/testuser/.config", h);
}

test "xdgStateHome: default from HOME" {
    const allocator = std.testing.allocator;
    var env = try makeEnv(allocator);
    defer env.deinit();
    const h = try xdgStateHome(allocator, &env);
    defer allocator.free(h);
    try std.testing.expectEqualStrings("/home/testuser/.local/state", h);
}

test "xdgCacheHome: default from HOME" {
    const allocator = std.testing.allocator;
    var env = try makeEnv(allocator);
    defer env.deinit();
    const h = try xdgCacheHome(allocator, &env);
    defer allocator.free(h);
    try std.testing.expectEqualStrings("/home/testuser/.cache", h);
}

test "xdgExecutableHome: always HOME/.local/bin" {
    const allocator = std.testing.allocator;
    var env = try makeEnv(allocator);
    defer env.deinit();
    const h = try xdgExecutableHome(allocator, &env);
    defer allocator.free(h);
    try std.testing.expectEqualStrings("/home/testuser/.local/bin", h);
}

test "xdgDataDirs: first element is xdgDataHome" {
    const allocator = std.testing.allocator;
    var env = try makeEnv(allocator);
    defer env.deinit();
    const dirs = try xdgDataDirs(allocator, &env);
    defer freeDirs(allocator, dirs);
    try std.testing.expect(dirs.len >= 1);
    try std.testing.expectEqualStrings("/home/testuser/.local/share", dirs[0]);
}

test "xdgDataDirs: default extra dirs when XDG_DATA_DIRS unset" {
    const allocator = std.testing.allocator;
    var env = try makeEnv(allocator);
    defer env.deinit();
    const dirs = try xdgDataDirs(allocator, &env);
    defer freeDirs(allocator, dirs);
    try std.testing.expectEqual(@as(usize, 3), dirs.len);
    try std.testing.expectEqualStrings("/usr/local/share", dirs[1]);
    try std.testing.expectEqualStrings("/usr/share", dirs[2]);
}

test "xdgDataDirs: custom XDG_DATA_DIRS" {
    const allocator = std.testing.allocator;
    var env = try makeEnv(allocator);
    defer env.deinit();

    const path1 = if (builtin.os.tag == .windows) "C:\\opt\\data" else "/opt/data";
    const path2 = if (builtin.os.tag == .windows) "D:\\srv\\data" else "/srv/data";
    const dirs_var = try std.fmt.allocPrint(
        allocator,
        "{s}{c}{s}",
        .{ path1, fsp.delimiter, path2 },
    );
    defer allocator.free(dirs_var);

    try env.put("XDG_DATA_DIRS", dirs_var);
    const dirs = try xdgDataDirs(allocator, &env);
    defer freeDirs(allocator, dirs);
    try std.testing.expectEqual(@as(usize, 3), dirs.len);
    try std.testing.expectEqualStrings(path1, dirs[1]);
    try std.testing.expectEqualStrings(path2, dirs[2]);
}

test "xdgDataDirs: relative paths in XDG_DATA_DIRS are filtered out" {
    const allocator = std.testing.allocator;
    var env = try makeEnv(allocator);
    defer env.deinit();

    const path1 = if (builtin.os.tag == .windows) "C:\\valid" else "/valid";
    const path2 = if (builtin.os.tag == .windows) "D:\\also_valid" else "/also_valid";
    const dirs_var = try std.fmt.allocPrint(
        allocator,
        "{s}{c}relative_bad{c}{s}",
        .{ path1, fsp.delimiter, fsp.delimiter, path2 },
    );
    defer allocator.free(dirs_var);

    try env.put("XDG_DATA_DIRS", dirs_var);
    const dirs = try xdgDataDirs(allocator, &env);
    defer freeDirs(allocator, dirs);
    // home + /valid + /also_valid (relative_bad filtered)
    try std.testing.expectEqual(@as(usize, 3), dirs.len);
    try std.testing.expectEqualStrings(path1, dirs[1]);
    try std.testing.expectEqualStrings(path2, dirs[2]);
}

test "xdgConfigDirs: default is /etc/xdg when XDG_CONFIG_DIRS unset" {
    const allocator = std.testing.allocator;
    var env = try makeEnv(allocator);
    defer env.deinit();
    const dirs = try xdgConfigDirs(allocator, &env);
    defer freeDirs(allocator, dirs);
    try std.testing.expectEqual(@as(usize, 2), dirs.len);
    try std.testing.expectEqualStrings("/home/testuser/.config", dirs[0]);
    try std.testing.expectEqualStrings("/etc/xdg", dirs[1]);
}

test "xdgConfigDirs: custom XDG_CONFIG_DIRS uses platform separator" {
    const allocator = std.testing.allocator;
    var env = try makeEnv(allocator);
    defer env.deinit();

    const path1 = if (builtin.os.tag == .windows) "C:\\etc\\xdg" else "/etc/xdg";
    const path2 = if (builtin.os.tag == .windows) "D:\\etc\\xdg-extra" else "/etc/xdg-extra";
    const dirs_var = try std.fmt.allocPrint(
        allocator,
        "{s}{c}{s}",
        .{ path1, fsp.delimiter, path2 },
    );
    defer allocator.free(dirs_var);

    try env.put("XDG_CONFIG_DIRS", dirs_var);

    const dirs = try xdgConfigDirs(allocator, &env);
    defer freeDirs(allocator, dirs);
    try std.testing.expectEqual(@as(usize, 3), dirs.len);
    try std.testing.expectEqualStrings("/home/testuser/.config", dirs[0]);
    try std.testing.expectEqualStrings(path1, dirs[1]);
    try std.testing.expectEqualStrings(path2, dirs[2]);
}

test "xdgRuntimeDir: absolute env value is honoured" {
    const allocator = std.testing.allocator;
    var env = try makeEnv(allocator);
    defer env.deinit();

    const runtime_dir = if (builtin.os.tag == .windows)
        "C:\\runtime\\xdg"
    else
        "/tmp/runtime-xdg";
    try env.put("XDG_RUNTIME_DIR", runtime_dir);

    const got = try xdgRuntimeDirFromEnv(allocator, &env);
    defer if (got) |g| allocator.free(g);
    try std.testing.expect(got != null);
    try std.testing.expectEqualStrings(runtime_dir, got.?);
}

test "xdgRuntimeDir: relative env value is ignored" {
    const allocator = std.testing.allocator;
    var env = try makeEnv(allocator);
    defer env.deinit();
    try env.put("XDG_RUNTIME_DIR", "relative/runtime");

    const got = try xdgRuntimeDirFromEnv(allocator, &env);
    defer if (got) |g| allocator.free(g);

    try std.testing.expect(got == null);
}

test "xdgRuntimeDir: unset has no unsafe guessed fallback" {
    const allocator = std.testing.allocator;
    var env = try makeEnv(allocator);
    defer env.deinit();

    const got = try xdgRuntimeDirFromEnv(allocator, &env);
    defer if (got) |g| allocator.free(g);
    try std.testing.expect(got == null);
}

test "resource paths cannot escape an XDG base directory" {
    const absolute = if (builtin.os.tag == .windows) "C:\\etc\\config.toml" else "/etc/config.toml";
    try std.testing.expect(isValidResourcePath("app/config.toml"));
    try std.testing.expect(isValidResourcePath("./app/config.toml"));
    try std.testing.expect(!isValidResourcePath(""));
    try std.testing.expect(!isValidResourcePath("../config.toml"));
    try std.testing.expect(!isValidResourcePath("app/../../config.toml"));
    try std.testing.expect(!isValidResourcePath(absolute));
}

test "xdgDataDirs: whitespace does not turn an invalid path into a valid one" {
    const allocator = std.testing.allocator;
    var env = try makeEnv(allocator);
    defer env.deinit();
    const valid = if (builtin.os.tag == .windows) "C:\\valid" else "/valid";
    const value = try std.fmt.allocPrint(allocator, " /invalid{c}{s}", .{ fsp.delimiter, valid });
    defer allocator.free(value);
    try env.put("XDG_DATA_DIRS", value);

    const dirs = try xdgDataDirs(allocator, &env);
    defer freeDirs(allocator, dirs);
    try std.testing.expectEqual(@as(usize, 2), dirs.len);
    try std.testing.expectEqualStrings(valid, dirs[1]);
}

test "ensureConfigPath creates a private resource directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var sandbox = std.testing.tmpDir(.{});
    defer sandbox.cleanup();

    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try sandbox.dir.realPathFile(io, ".", &root_buffer)];

    var env = EnvironMap.init(allocator);
    defer env.deinit();
    try env.put("XDG_CONFIG_HOME", root);

    const path = try ensureConfigPath(allocator, io, &env, "example/settings");
    defer allocator.free(path);
    const stat = try Io.Dir.cwd().statFile(io, path, .{});
    try std.testing.expectEqual(.directory, stat.kind);
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .wasi) {
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), stat.permissions.toMode() & 0o777);
    }
}

test "env map: xdgDataHome is absolute" {
    const allocator = std.testing.allocator;
    var env = try makeTestEnv(allocator);
    defer env.deinit();
    const h = try xdgDataHome(allocator, &env);
    defer allocator.free(h);
    try std.testing.expect(std.fs.path.isAbsolute(h));
}

test "env map: xdgConfigHome is absolute" {
    const allocator = std.testing.allocator;
    var env = try makeTestEnv(allocator);
    defer env.deinit();
    const h = try xdgConfigHome(allocator, &env);
    defer allocator.free(h);
    try std.testing.expect(std.fs.path.isAbsolute(h));
}

test "env map: xdgStateHome is absolute" {
    const allocator = std.testing.allocator;
    var env = try makeTestEnv(allocator);
    defer env.deinit();
    const h = try xdgStateHome(allocator, &env);
    defer allocator.free(h);
    try std.testing.expect(std.fs.path.isAbsolute(h));
}

test "env map: xdgCacheHome is absolute" {
    const allocator = std.testing.allocator;
    var env = try makeTestEnv(allocator);
    defer env.deinit();
    const h = try xdgCacheHome(allocator, &env);
    defer allocator.free(h);
    try std.testing.expect(std.fs.path.isAbsolute(h));
}

test "env map: xdgExecutableHome is absolute and ends with .local/bin" {
    const allocator = std.testing.allocator;
    var env = try makeTestEnv(allocator);
    defer env.deinit();
    const h = try xdgExecutableHome(allocator, &env);
    defer allocator.free(h);
    try std.testing.expect(std.fs.path.isAbsolute(h));
    try std.testing.expect(
        std.mem.endsWith(u8, h, ".local/bin") or
            std.mem.endsWith(u8, h, ".local\\bin"),
    );
}

test "process env: xdgRuntimeDir is null or absolute" {
    const allocator = std.testing.allocator;
    const rt = try xdgRuntimeDir(allocator);
    if (rt) |val| {
        defer allocator.free(val);
        try std.testing.expect(std.fs.path.isAbsolute(val));
    }
}

test "env map: xdgDataDirs first element equals xdgDataHome" {
    const allocator = std.testing.allocator;
    var env = try makeTestEnv(allocator);
    defer env.deinit();
    const home = try xdgDataHome(allocator, &env);
    defer allocator.free(home);
    const dirs = try xdgDataDirs(allocator, &env);
    defer freeDirs(allocator, dirs);
    try std.testing.expect(dirs.len >= 1);
    try std.testing.expectEqualStrings(home, dirs[0]);
}

test "env map: all xdgDataDirs entries are absolute" {
    const allocator = std.testing.allocator;
    var env = try makeTestEnv(allocator);
    defer env.deinit();
    const dirs = try xdgDataDirs(allocator, &env);
    defer freeDirs(allocator, dirs);
    for (dirs) |d| {
        try std.testing.expect(std.fs.path.isAbsolute(d));
    }
}

test "env map: xdgConfigDirs first element equals xdgConfigHome" {
    const allocator = std.testing.allocator;
    var env = try makeTestEnv(allocator);
    defer env.deinit();
    const home = try xdgConfigHome(allocator, &env);
    defer allocator.free(home);
    const dirs = try xdgConfigDirs(allocator, &env);
    defer freeDirs(allocator, dirs);
    try std.testing.expect(dirs.len >= 1);
    try std.testing.expectEqualStrings(home, dirs[0]);
}

test "env map: all xdgConfigDirs entries are absolute" {
    const allocator = std.testing.allocator;
    var env = try makeTestEnv(allocator);
    defer env.deinit();
    const dirs = try xdgConfigDirs(allocator, &env);
    defer freeDirs(allocator, dirs);
    for (dirs) |d| {
        try std.testing.expect(std.fs.path.isAbsolute(d));
    }
}

fn makeTestEnv(allocator: std.mem.Allocator) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(allocator);
    try env.put("HOME", "/home/xdgtest");
    return env;
}

test "override: XDG_DATA_HOME is honoured" {
    const allocator = std.testing.allocator;
    var env = try makeTestEnv(allocator);
    defer env.deinit();
    try env.put("XDG_DATA_HOME", "/custom/data");
    const h = try xdgDataHome(allocator, &env);
    defer allocator.free(h);
    try std.testing.expectEqualStrings("/custom/data", h);
}

test "override: relative XDG_DATA_HOME is ignored, fallback used" {
    const allocator = std.testing.allocator;
    var env = try makeTestEnv(allocator);
    defer env.deinit();
    try env.put("XDG_DATA_HOME", "relative/path");
    const h = try xdgDataHome(allocator, &env);
    defer allocator.free(h);
    try std.testing.expectEqualStrings("/home/xdgtest/.local/share", h);
}

test "override: XDG_CONFIG_HOME is honoured" {
    const allocator = std.testing.allocator;
    var env = try makeTestEnv(allocator);
    defer env.deinit();
    try env.put("XDG_CONFIG_HOME", "/custom/config");
    const h = try xdgConfigHome(allocator, &env);
    defer allocator.free(h);
    try std.testing.expectEqualStrings("/custom/config", h);
}

test "override: XDG_DATA_DIRS relative entries are filtered" {
    const allocator = std.testing.allocator;
    var env = try makeTestEnv(allocator);
    defer env.deinit();

    const path1 = if (builtin.os.tag == .windows) "C:\\abs1" else "/abs1";
    const path2 = if (builtin.os.tag == .windows) "D:\\abs2" else "/abs2";
    const dirs_var = try std.fmt.allocPrint(
        allocator,
        "{s}{c}not_absolute{c}{s}",
        .{ path1, std.fs.path.delimiter, std.fs.path.delimiter, path2 },
    );
    defer allocator.free(dirs_var);

    try env.put("XDG_DATA_DIRS", dirs_var);
    const dirs = try xdgDataDirs(allocator, &env);
    defer freeDirs(allocator, dirs);
    try std.testing.expectEqual(@as(usize, 3), dirs.len);
    try std.testing.expectEqualStrings(path1, dirs[1]);
    try std.testing.expectEqualStrings(path2, dirs[2]);
}

test "override: xdgRuntimeDir remains safe under synthetic-env tests" {
    const allocator = std.testing.allocator;
    const rt = try xdgRuntimeDir(allocator);
    if (rt) |val| {
        defer allocator.free(val);
        try std.testing.expect(std.fs.path.isAbsolute(val));
    }
}

comptime {
    std.testing.refAllDecls(@This());
}
