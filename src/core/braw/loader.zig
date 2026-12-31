//! Runtime loading of the Blackmagic RAW library (the plugin is never linked
//! against it). Mirrors the SDK's own BlackmagicRawAPIDispatch.cpp:
//! dlopen/LoadLibraryExW + resolve `CreateBlackmagicRawFactoryInstance`.
//!
//! One library handle is shared process-wide (the factory is a singleton in
//! the SDK anyway); `acquire`/`release` refcount it.

const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const sync = @import("../sync.zig");

const is_windows = api.is_windows;
const is_macos = api.is_macos;

pub const lib_file_name = if (is_windows)
    "BlackmagicRawAPI.dll"
else if (is_macos)
    "BlackmagicRawAPI.framework/BlackmagicRawAPI"
else
    "libBlackmagicRawAPI.so";

/// Primary deployment location: a per-OS deps folder next to the plugin
/// binary. The runtime libraries (BlackmagicRawAPI + sibling decoders)
/// are simply copied in there.
pub const deps_subdir = if (is_windows)
    "blackmagic_win_deps"
else if (is_macos)
    "blackmagic_mac_deps"
else
    "blackmagic_linux_deps";

/// pip-wheel deployment location: the plugin lands in
/// site-packages/vapoursynth/plugins/, and the runtime lives two levels up
/// in site-packages/vapoursynth_brawsource.libs/ (the auditwheel
/// convention, e.g. BestSource). It cannot live inside plugins/: the
/// VapourSynth autoloader recursively tries every *.so there and warns
/// about each runtime library.
pub const pip_libs_subdir = ".." ++ std.fs.path.sep_str ++ ".." ++ std.fs.path.sep_str ++ "vapoursynth_brawsource.libs";

/// Default install locations of the Blackmagic RAW runtime per OS
/// (Blackmagic RAW desktop software and DaVinci Resolve).
pub const default_dirs: []const []const u8 = if (is_windows) &.{
    "C:\\Program Files (x86)\\Blackmagic Design\\Blackmagic RAW\\Blackmagic RAW Player\\BlackmagicRawAPI",
    "C:\\Program Files (x86)\\Blackmagic Design\\Blackmagic RAW\\Blackmagic RAW Speed Test\\BlackmagicRawAPI",
    "C:\\Program Files (x86)\\Blackmagic Design\\Blackmagic RAW\\Blackmagic RAW SDK\\Win\\Libraries",
    "C:\\Program Files\\Blackmagic Design\\Blackmagic RAW\\Blackmagic RAW Player\\BlackmagicRawAPI",
    "C:\\Program Files\\Blackmagic Design\\Blackmagic RAW\\Blackmagic RAW Speed Test\\BlackmagicRawAPI",
    "C:\\Program Files\\Blackmagic Design\\Blackmagic RAW\\Blackmagic RAW SDK\\Win\\Libraries",
    "C:\\Program Files\\Blackmagic Design\\DaVinci Resolve",
} else if (is_macos) &.{
    "/Applications/Blackmagic RAW/Blackmagic RAW SDK/Mac/Libraries",
    "/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Libraries",
    "/Library/Application Support/Blackmagic Design/Blackmagic RAW/Libraries",
} else &.{
    "/usr/lib64/blackmagic/BlackmagicRAWPlayer/BlackmagicRawAPI",
    "/usr/lib64/blackmagic/BlackmagicRAWSpeedTest/BlackmagicRawAPI",
    "/usr/lib/blackmagic/BlackmagicRAWPlayer/BlackmagicRawAPI",
    "/opt/resolve/libs",
};

pub const env_var = "BRAW_LIBRARY";

// Win32 externs (zig 0.16's std.os.windows.kernel32 no longer declares these)
const win32 = if (is_windows) struct {
    pub const INVALID_FILE_ATTRIBUTES: u32 = 0xFFFF_FFFF;
    pub const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;
    pub const LOAD_WITH_ALTERED_SEARCH_PATH: u32 = 0x8;
    pub const FILE_SHARE_ALL: u32 = 0x7;
    pub const OPEN_EXISTING: u32 = 3;
    /// Longest path or environment variable, including the terminator.
    pub const MAX_WIDE = 32768;
    /// BY_HANDLE_FILE_INFORMATION
    pub const FileInfo = extern struct {
        attributes: u32,
        times: [6]u32,
        volume: u32,
        size: [2]u32,
        links: u32,
        index: [2]u32,
    };
    pub extern "kernel32" fn GetFileAttributesW([*:0]const u16) callconv(.winapi) u32;
    pub extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?*anyopaque, u32) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    pub extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?*const anyopaque;
    pub extern "kernel32" fn GetEnvironmentVariableW([*:0]const u16, [*]u16, u32) callconv(.winapi) u32;
    pub extern "kernel32" fn GetFullPathNameW([*:0]const u16, u32, [*]u16, ?*anyopaque) callconv(.winapi) u32;
    pub extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?*anyopaque) callconv(.winapi) usize;
    pub extern "kernel32" fn GetFileInformationByHandle(usize, *FileInfo) callconv(.winapi) c_int;
    pub extern "kernel32" fn CloseHandle(usize) callconv(.winapi) c_int;
} else struct {};

// Filesystem probing goes through libc/win32 directly: the core must stay
// free of the std.Io plumbing (it runs inside host plugin threads).
fn pathExists(path: [:0]const u8) bool {
    if (api.is_windows) {
        const w = std.unicode.utf8ToUtf16LeAllocZ(std.heap.c_allocator, path) catch return false;
        defer std.heap.c_allocator.free(w);
        return win32.GetFileAttributesW(w.ptr) != win32.INVALID_FILE_ATTRIBUTES;
    }
    return std.c.access(path.ptr, 0) == 0;
}

fn isDir(path: []const u8) bool {
    const z = std.heap.c_allocator.dupeSentinel(u8, path, 0) catch return false;
    defer std.heap.c_allocator.free(z);
    if (api.is_windows) {
        const w = std.unicode.utf8ToUtf16LeAllocZ(std.heap.c_allocator, z) catch return false;
        defer std.heap.c_allocator.free(w);
        const attrs = win32.GetFileAttributesW(w.ptr);
        if (attrs == win32.INVALID_FILE_ATTRIBUTES) return false;
        return attrs & win32.FILE_ATTRIBUTE_DIRECTORY != 0;
    }
    const d = std.c.opendir(z.ptr) orelse return false;
    _ = std.c.closedir(d);
    return true;
}

/// Value of an environment variable, null if unset or empty. Caller frees.
fn getEnv(gpa: std.mem.Allocator, comptime name: [:0]const u8) error{OutOfMemory}!?[]u8 {
    if (is_windows) {
        // getenv returns ANSI text, which garbles non-ASCII paths
        const buf = try gpa.alloc(u16, win32.MAX_WIDE);
        defer gpa.free(buf);
        const n = win32.GetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral(name), buf.ptr, win32.MAX_WIDE);
        if (n == 0 or n >= win32.MAX_WIDE) return null;
        return try std.unicode.wtf16LeToWtf8Alloc(gpa, buf[0..n]);
    }
    const s = std.mem.span(std.c.getenv(name.ptr) orelse return null);
    return if (s.len == 0) null else try gpa.dupe(u8, s);
}

/// Absolute form of `path`, symlinks unresolved. Returns a copy of `path` if
/// that fails. Caller frees.
fn absolutePath(gpa: std.mem.Allocator, path: [:0]const u8) error{OutOfMemory}![:0]u8 {
    if (is_windows) {
        const w = std.unicode.utf8ToUtf16LeAllocZ(gpa, path) catch return try gpa.dupeSentinel(u8, path, 0);
        defer gpa.free(w);
        const buf = try gpa.alloc(u16, win32.MAX_WIDE);
        defer gpa.free(buf);
        const n = win32.GetFullPathNameW(w.ptr, win32.MAX_WIDE, buf.ptr, null);
        if (n == 0 or n >= win32.MAX_WIDE) return try gpa.dupeSentinel(u8, path, 0);
        return try std.unicode.wtf16LeToWtf8AllocZ(gpa, buf[0..n]);
    }
    var buf: [std.c.PATH_MAX]u8 = undefined;
    if (std.fs.path.isAbsolute(path) or std.c.getcwd(&buf, buf.len) == null) return try gpa.dupeSentinel(u8, path, 0);
    return try std.fs.path.joinZ(gpa, &.{ std.mem.sliceTo(&buf, 0), path });
}

/// Bytes that are equal for all paths to the same file, empty if there is no
/// such file. Caller frees.
fn fileId(gpa: std.mem.Allocator, path: [:0]const u8) error{OutOfMemory}![]u8 {
    if (is_windows) {
        const w = std.unicode.utf8ToUtf16LeAllocZ(gpa, path) catch return gpa.alloc(u8, 0);
        defer gpa.free(w);
        const file = win32.CreateFileW(w.ptr, 0, win32.FILE_SHARE_ALL, null, win32.OPEN_EXISTING, 0, null);
        if (file == std.math.maxInt(usize)) return gpa.alloc(u8, 0);
        defer _ = win32.CloseHandle(file);
        var info: win32.FileInfo = undefined;
        if (win32.GetFileInformationByHandle(file, &info) == 0) return gpa.alloc(u8, 0);
        return gpa.dupe(u8, std.mem.sliceAsBytes(&[_]u32{ info.volume, info.index[0], info.index[1] }));
    }
    var buf: [std.c.PATH_MAX]u8 = undefined;
    const real = std.c.realpath(path.ptr, &buf) orelse return gpa.alloc(u8, 0);
    return gpa.dupe(u8, std.mem.span(real));
}

/// Path of the library inside `dir`. On macOS `dir` can be the framework
/// itself, which the library name already contains.
fn libraryIn(gpa: std.mem.Allocator, dir: []const u8, lib_name: []const u8) error{OutOfMemory}![:0]u8 {
    if (std.fs.path.dirname(lib_name)) |framework| {
        if (std.mem.eql(u8, std.fs.path.basename(dir), framework)) {
            return try std.fs.path.joinZ(gpa, &.{ dir, std.fs.path.basename(lib_name) });
        }
    }
    return try std.fs.path.joinZ(gpa, &.{ dir, lib_name });
}

const CreateFactoryFn = *const fn () callconv(.c) ?*api.IBlackmagicRawFactory;
const VariantFn = *const fn (*api.Variant) callconv(.c) api.HRESULT;
const SafeArrayDataFn = *const fn (*api.SafeArray, *?*anyopaque) callconv(.c) api.HRESULT;
const SafeArrayNoArgFn = *const fn (*api.SafeArray) callconv(.c) api.HRESULT;

pub const Lib = struct {
    handle: *anyopaque,
    path: [:0]u8, // absolute
    file_id: []u8, // at the time of loading
    refs: usize,

    createFactory: CreateFactoryFn,
    variantInit: VariantFn,
    variantClear: VariantFn,
    safeArrayAccessData: SafeArrayDataFn,
    safeArrayUnaccessData: SafeArrayNoArgFn,
};

var global: ?*Lib = null;
var global_mutex: sync.Mutex = .{};

pub const Error = error{ LibraryNotFound, UnsupportedRuntime, OtherLibraryLoaded, OutOfMemory };

/// Build the candidate list for diagnostics and probing.
/// `explicit` may be a file or a directory. Caller frees the result.
pub fn candidatePaths(
    gpa: std.mem.Allocator,
    explicit: ?[]const u8,
    plugin_dir: ?[]const u8,
) ![][:0]u8 {
    var list: std.ArrayList([:0]u8) = .empty;
    errdefer {
        for (list.items) |p| gpa.free(p);
        list.deinit(gpa);
    }

    // an explicit path or env var may point at the library file itself or
    // at the directory containing it
    const appendFileOrDir = struct {
        fn f(g: std.mem.Allocator, l: *std.ArrayList([:0]u8), base: []const u8) !void {
            if (isDir(base)) {
                try l.append(g, try libraryIn(g, base, lib_file_name));
            } else {
                try l.append(g, try g.dupeSentinel(u8, base, 0));
            }
        }
    }.f;

    if (explicit) |e| {
        try appendFileOrDir(gpa, &list, e);
        return try list.toOwnedSlice(gpa);
    }
    if (try getEnv(gpa, env_var)) |env_val| {
        defer gpa.free(env_val);
        try appendFileOrDir(gpa, &list, env_val);
        return try list.toOwnedSlice(gpa);
    }

    if (plugin_dir) |pd| {
        try list.append(gpa, try std.fs.path.joinZ(gpa, &.{ pd, deps_subdir, lib_file_name }));
        try list.append(gpa, try std.fs.path.joinZ(gpa, &.{ pd, pip_libs_subdir, lib_file_name }));
        try list.append(gpa, try std.fs.path.joinZ(gpa, &.{ pd, "BlackmagicRawAPI", lib_file_name }));
        try list.append(gpa, try std.fs.path.joinZ(gpa, &.{ pd, lib_file_name }));
    }
    for (default_dirs) |d| {
        try list.append(gpa, try std.fs.path.joinZ(gpa, &.{ d, lib_file_name }));
    }
    return try list.toOwnedSlice(gpa);
}

pub fn freeCandidates(gpa: std.mem.Allocator, paths: [][:0]u8) void {
    for (paths) |p| gpa.free(p);
    gpa.free(paths);
}

fn dlopenAbs(path: [:0]const u8) ?*anyopaque {
    if (is_windows) {
        const w = std.unicode.utf8ToUtf16LeAllocZ(std.heap.c_allocator, path) catch return null;
        defer std.heap.c_allocator.free(w);
        // LOAD_WITH_ALTERED_SEARCH_PATH so sibling decoder DLLs resolve.
        return win32.LoadLibraryExW(w.ptr, null, win32.LOAD_WITH_ALTERED_SEARCH_PATH);
    }
    return std.c.dlopen(path.ptr, .{ .NOW = true, .GLOBAL = false });
}

fn dlsymFn(comptime T: type, handle: *anyopaque, name: [:0]const u8) ?T {
    if (is_windows) {
        const p = win32.GetProcAddress(handle, name.ptr) orelse return null;
        return @ptrCast(@alignCast(p));
    }
    const p = std.c.dlsym(handle, name.ptr) orelse return null;
    return @ptrCast(@alignCast(p));
}

/// Load one library and check that this plugin can use it: it must export the
/// API and create a codec with the SDK 6 interface. A rejected library stays
/// loaded, because the SDK may already have started threads.
fn loadRuntime(path: [:0]const u8) error{ LoadFailed, NotUsable, UnsupportedRuntime, OutOfMemory }!*Lib {
    const h = dlopenAbs(path) orelse return error.LoadFailed;
    const createFactory = dlsymFn(CreateFactoryFn, h, "CreateBlackmagicRawFactoryInstance") orelse
        return error.NotUsable;

    const factory = createFactory() orelse return error.NotUsable;
    defer api.release(factory);
    const codec = factory.createCodec() catch |e| return switch (e) {
        error.UnsupportedRuntime => error.UnsupportedRuntime,
        error.CodecFailed => error.NotUsable,
    };
    api.release(codec);

    // The Lib registration lives for the rest of the process (the SDK spins
    // up worker threads; unloading from a plugin is unsafe), so it must not
    // borrow the caller's allocator.
    const process_gpa = std.heap.c_allocator;
    const lib = try process_gpa.create(Lib);
    errdefer process_gpa.destroy(lib);
    lib.* = .{
        .handle = h,
        .path = undefined,
        .file_id = undefined,
        .refs = 1,
        .createFactory = createFactory,
        .variantInit = undefined,
        .variantClear = undefined,
        .safeArrayAccessData = undefined,
        .safeArrayUnaccessData = undefined,
    };
    // On Windows Variant/SafeArray helpers come from oleaut32 (see
    // variant.zig); the BRAW dll only provides the factory.
    if (!is_windows) {
        lib.variantInit = dlsymFn(VariantFn, h, "VariantInit") orelse return error.NotUsable;
        lib.variantClear = dlsymFn(VariantFn, h, "VariantClear") orelse return error.NotUsable;
        lib.safeArrayAccessData = dlsymFn(SafeArrayDataFn, h, "SafeArrayAccessData") orelse return error.NotUsable;
        lib.safeArrayUnaccessData = dlsymFn(SafeArrayNoArgFn, h, "SafeArrayUnaccessData") orelse return error.NotUsable;
    }
    lib.path = try process_gpa.dupeSentinel(u8, path, 0);
    errdefer process_gpa.free(lib.path);
    lib.file_id = try fileId(process_gpa, path);
    return lib;
}

/// Whether `path` names the loaded library. The file can be gone by now, then
/// only the spelling it was loaded with counts.
fn isLoaded(gpa: std.mem.Allocator, lib: *const Lib, path: [:0]const u8) error{OutOfMemory}!bool {
    const full = try absolutePath(gpa, path);
    defer gpa.free(full);
    // a folder that is gone does not count as one in candidatePaths
    const inside = try libraryIn(gpa, full, lib_file_name);
    defer gpa.free(inside);
    if (std.mem.eql(u8, full, lib.path) or std.mem.eql(u8, inside, lib.path)) return true;
    const id = try fileId(gpa, path);
    defer gpa.free(id);
    return id.len > 0 and std.mem.eql(u8, id, lib.file_id);
}

/// Append the system loader's reason for the last failed dlopenAbs.
fn appendLoadError(gpa: std.mem.Allocator, list: *std.ArrayList(u8)) !void {
    if (is_windows) return list.print(gpa, " (cannot be loaded, Windows error {d})", .{win32.GetLastError()});
    const reason = std.c.dlerror() orelse return list.appendSlice(gpa, " (cannot be loaded)");
    try list.print(gpa, " (cannot be loaded: {s})", .{std.mem.span(reason)});
}

/// Acquire the shared library handle, loading it on first use. The first
/// usable candidate wins; unusable ones are skipped and searched again next
/// time. On failure `diagnostics` (optional) receives a newline-separated
/// list of every path tried, with the reason if a file was there (caller
/// frees).
///
/// A process uses one library. Once it is loaded, a different `explicit` one
/// is an error, and `diagnostics` receives the path in use.
pub fn acquire(
    gpa: std.mem.Allocator,
    explicit: ?[]const u8,
    plugin_dir: ?[]const u8,
    diagnostics: ?*?[]u8,
) Error!*Lib {
    global_mutex.lock();
    defer global_mutex.unlock();

    if (global) |lib| if (explicit == null) {
        lib.refs += 1;
        return lib;
    };

    const paths = candidatePaths(gpa, explicit, plugin_dir) catch return error.OutOfMemory;
    defer freeCandidates(gpa, paths);

    if (global) |lib| {
        if (!try isLoaded(gpa, lib, paths[0])) {
            if (diagnostics) |d| d.* = gpa.dupe(u8, lib.path) catch null;
            return error.OtherLibraryLoaded;
        }
        lib.refs += 1;
        return lib;
    }

    var tried: std.ArrayList(u8) = .empty;
    defer tried.deinit(gpa);
    var too_old = false;
    for (paths) |p| {
        try tried.appendSlice(gpa, p);
        if (pathExists(p)) {
            // dlopen looks up a bare name in the system folders instead
            const full = try absolutePath(gpa, p);
            defer gpa.free(full);
            if (loadRuntime(full)) |lib| {
                global = lib;
                return lib;
            } else |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.LoadFailed => try appendLoadError(gpa, &tried),
                error.NotUsable => try tried.appendSlice(gpa, " (not a usable Blackmagic RAW library)"),
                error.UnsupportedRuntime => {
                    too_old = true;
                    try tried.appendSlice(gpa, " (older than 6.0)");
                },
            }
        }
        try tried.append(gpa, '\n');
    }
    if (diagnostics) |d| d.* = tried.toOwnedSlice(gpa) catch null;
    return if (too_old) error.UnsupportedRuntime else error.LibraryNotFound;
}

/// Drop a reference. The library intentionally stays loaded until process
/// exit even at refcount 0: the SDK spins up internal worker threads and
/// unloading it from a plugin is not safe.
pub fn release(lib: *Lib) void {
    global_mutex.lock();
    defer global_mutex.unlock();
    if (lib.refs > 0) lib.refs -= 1;
}

test "candidate paths: explicit file wins" {
    const gpa = std.testing.allocator;
    const paths = try candidatePaths(gpa, "/nonexistent/libFoo.so", null);
    defer freeCandidates(gpa, paths);
    try std.testing.expectEqual(@as(usize, 1), paths.len);
    try std.testing.expectEqualStrings("/nonexistent/libFoo.so", paths[0]);
}

test "library inside a folder or inside the macOS framework itself" {
    const gpa = std.testing.allocator;
    const framework = "Braw.framework/Braw";
    for ([_][3][]const u8{
        .{ "/libs", "libBraw.so", "/libs/libBraw.so" },
        .{ "/libs", framework, "/libs/Braw.framework/Braw" },
        .{ "/libs/Braw.framework", framework, "/libs/Braw.framework/Braw" },
        .{ "Braw.framework/", framework, "Braw.framework/Braw" },
    }) |case| {
        const path = try libraryIn(gpa, case[0], case[1]);
        defer gpa.free(path);
        try std.testing.expectEqualStrings(case[2], path);
    }
}

test "candidate paths: per-os deps dir first, then pip libs, then fallbacks" {
    // hermetic: a developer's BRAW_LIBRARY would short-circuit the
    // candidate list and fail the expectations below
    if (comptime builtin.os.tag != .windows) {
        const posix = struct {
            extern "c" fn unsetenv([*:0]const u8) c_int;
        };
        _ = posix.unsetenv(env_var);
    }
    const gpa = std.testing.allocator;
    const paths = try candidatePaths(gpa, null, "/plug");
    defer freeCandidates(gpa, paths);
    try std.testing.expect(paths.len >= 4 + default_dirs.len);
    try std.testing.expect(std.mem.indexOf(u8, paths[0], deps_subdir) != null);
    try std.testing.expect(std.mem.startsWith(u8, paths[0], "/plug"));
    try std.testing.expect(std.mem.indexOf(u8, paths[1], "vapoursynth_brawsource.libs") != null);
    try std.testing.expect(std.mem.indexOf(u8, paths[2], "BlackmagicRawAPI") != null);
}
