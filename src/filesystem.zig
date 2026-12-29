//! Whether locks can be relied on in the filesystem that holds a file.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const osError = @import("os_storage.zig").osError;
const Error = @import("storage.zig").Storage.Error;

/// The type names given by macOS that are refused. Their files are across a network, where
/// byte-range locks cannot be relied on.
const refused_types = [_][]const u8{ "afpfs", "smbfs", "webdav" };

/// Decides from the type name reported by `statfs` on macOS whether the filesystem can be used.
pub fn isSupported(type_name: []const u8) bool {
    for (refused_types) |refused| {
        if (std.mem.eql(u8, type_name, refused)) return false;
    }
    return true;
}

/// Returns `error.UnsupportedFilesystem` if the open file is somewhere locks cannot be relied on.
/// Nothing is refused on Linux.
pub fn check(fd: posix.fd_t) Error!void {
    switch (builtin.os.tag) {
        .linux => {},
        .macos => {
            var stat: darwin.Statfs = undefined;
            while (true) switch (posix.errno(darwin.fstatfs(fd, &stat))) {
                .SUCCESS => break,
                .INTR => continue,
                else => |err| return osError(err),
            };
            if (!isSupported(std.mem.sliceTo(&stat.type_name, 0))) return error.UnsupportedFilesystem;
        },
        else => @compileError("OsStorage supports only Linux and macOS"),
    }
}

/// macOS declarations missing from `std.c`. libSystem is always used on macOS.
const darwin = struct {
    /// The `struct statfs` of `<sys/mount.h>` with 64-bit inodes.
    const Statfs = extern struct {
        block_size: u32,
        io_size: i32,
        blocks: u64,
        blocks_free: u64,
        blocks_available: u64,
        files: u64,
        files_free: u64,
        id: [2]i32,
        owner: u32,
        type: u32,
        flags: u32,
        subtype: u32,
        /// Ends with a 0.
        type_name: [16]u8,
        mounted_on: [1024]u8,
        mounted_from: [1024]u8,
        extended_flags: u32,
        reserved: [7]u32,
    };

    // On x86_64, the name without a suffix writes the old layout with 32-bit inodes.
    const fstatfs = @extern(*const fn (posix.fd_t, *Statfs) callconv(.c) c_int, .{
        .name = if (builtin.cpu.arch == .x86_64) "fstatfs$INODE64" else "fstatfs",
    });
};

const testing = std.testing;

test "filesystem: only AFP, SMB and WebDAV are refused" {
    for ([_][]const u8{ "afpfs", "smbfs", "webdav" }) |name| try testing.expect(!isSupported(name));
    for ([_][]const u8{ "apfs", "hfs", "nfs", "msdos", "exfat", "tmpfs", "", "smb", "smbfs2", "SMBFS" }) |name| {
        try testing.expect(isSupported(name));
    }
}

test "filesystem: the statfs of macOS has the size that the system writes" {
    try testing.expectEqual(2168, @sizeOf(darwin.Statfs));
    try testing.expectEqual(72, @offsetOf(darwin.Statfs, "type_name"));
}
