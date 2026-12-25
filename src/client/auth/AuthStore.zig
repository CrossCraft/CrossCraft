//! Dedicated client credential store (`auth.dat`), kept separate from
//! `options.json` and world saves so sharing configs or worlds never leaks keys.
const std = @import("std");
const ae = @import("aether");
const core = @import("core");

const assert = std.debug.assert;
const log = std.log.scoped(.auth);

pub const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const file_name = "auth.dat";
const tmp_file_name = "auth.dat.tmp";
const backup_file_name = "auth.dat.bak";

// Version 1 binary layout (96 bytes):
//   0..8   magic "CCCLAUTH"
//   8..12  u32 little-endian version (1)
//   12     active provider (0=none, 1=crosscraft, 2=classicube)
//   13     flags (bit 0 = has_seed, bit 1 = crosscraft_linked)
//   14     username length (0..16)
//   15     reserved (0)
//   16..48 Ed25519 32-byte seed (zeroed when !has_seed)
//   48..64 UTF-8/ASCII username (zero-padded)
//   64..96 SHA-256 checksum of bytes 0..64
const magic = "CCCLAUTH";
const format_version: u32 = 1;
const payload_len: usize = 64;
const checksum_len: usize = Sha256.digest_length;
const file_len: usize = payload_len + checksum_len;

const flag_has_seed: u8 = 1 << 0;
const flag_crosscraft_linked: u8 = 1 << 1;

pub const seed_len: usize = Ed25519.KeyPair.seed_length;
pub const public_key_len: usize = Ed25519.PublicKey.encoded_length;
pub const public_key_hex_len: usize = public_key_len * 2;
pub const fingerprint_len: usize = 14;
pub const username_max: usize = 16;

const private_file_permissions: std.Io.File.Permissions =
    if (std.Io.File.Permissions.has_executable_bit) .fromMode(0o600) else .default_file;

pub const Provider = enum(u8) {
    none = 0,
    crosscraft = 1,
    classicube = 2,
};

pub var current: Store = .{};

pub const Store = struct {
    provider: Provider = .none,
    has_seed: bool = false,
    crosscraft_linked: bool = false,
    seed: [seed_len]u8 = @splat(0),
    username_buf: [username_max]u8 = @splat(0),
    username_len: u8 = 0,

    pub fn username(self: *const Store) []const u8 {
        assert(self.username_len <= self.username_buf.len);
        return self.username_buf[0..self.username_len];
    }

    pub fn has_crosscraft_account(self: *const Store) bool {
        if (self.provider != .crosscraft) return false;
        if (!self.crosscraft_linked or !self.has_seed) return false;
        return self.username_len > 0;
    }

    pub fn crosscraft_username(self: *const Store) ?[]const u8 {
        return if (self.has_crosscraft_account()) self.username() else null;
    }

    pub fn keypair(self: *const Store) !?Ed25519.KeyPair {
        if (!self.has_seed) return null;
        return try Ed25519.KeyPair.generateDeterministic(self.seed);
    }

    /// Generates and persists a fresh Ed25519 seed on first use via the
    /// platform CSPRNG; fails loudly if cryptographic entropy is unavailable.
    pub fn ensure_public_key(self: *Store, io: std.Io, dir: std.Io.Dir) !Ed25519.PublicKey {
        if (self.has_seed) {
            var kp = try Ed25519.KeyPair.generateDeterministic(self.seed);
            defer std.crypto.secureZero(u8, &kp.secret_key.bytes);

            return kp.public_key;
        }

        var seed: [seed_len]u8 = undefined;
        defer std.crypto.secureZero(u8, &seed);

        var attempts: u8 = 0;
        var kp = while (attempts < 4) : (attempts += 1) {
            try ae.Core.Io.random_secure(io, &seed);
            break Ed25519.KeyPair.generateDeterministic(seed) catch |err| switch (err) {
                error.IdentityElement => continue,
            };
        } else return error.EntropyUnavailable;
        defer std.crypto.secureZero(u8, &kp.secret_key.bytes);

        self.seed = seed;
        self.has_seed = true;
        errdefer {
            std.crypto.secureZero(u8, &self.seed);
            self.has_seed = false;
        }

        try self.save(io, dir);
        assert(self.has_seed);
        return kp.public_key;
    }

    pub fn mark_crosscraft_linked(self: *Store, io: std.Io, dir: std.Io.Dir, name: []const u8) !void {
        if (!self.has_seed) return error.MissingDeviceKey;
        if (!core.Server.Client.valid_username(name)) return error.InvalidUsername;

        var previous = self.*;
        defer std.crypto.secureZero(u8, &previous.seed);
        errdefer self.* = previous;

        self.provider = .crosscraft;
        self.crosscraft_linked = true;
        self.username_buf = @splat(0);
        @memcpy(self.username_buf[0..name.len], name);
        self.username_len = @intCast(name.len);
        assert(self.has_crosscraft_account());

        try self.save(io, dir);
    }

    /// Clears local CrossCraft link state and rotates away the old seed so the
    /// next link generates a new device key.
    pub fn clear_crosscraft_link(self: *Store, io: std.Io, dir: std.Io.Dir) !void {
        std.crypto.secureZero(u8, &self.seed);
        self.has_seed = false;
        self.crosscraft_linked = false;
        self.username_buf = @splat(0);
        self.username_len = 0;
        if (self.provider == .crosscraft) self.provider = .none;
        assert(!self.has_crosscraft_account());

        self.save(io, dir) catch |err| {
            // If storage is full and no other credentials remain, deleting auth.dat still persists unlinking.
            if (self.provider == .none and !self.has_seed) {
                dir.deleteFile(io, file_name) catch |del_err| switch (del_err) {
                    error.FileNotFound => {},
                    else => return err,
                };
                if (comptime !ae.Core.Io.rename_replaces_destination) {
                    dir.deleteFile(io, backup_file_name) catch {};
                    dir.deleteFile(io, tmp_file_name) catch {};
                }
                return;
            }
            return err;
        };
    }

    pub fn load(self: *Store, io: std.Io, dir: std.Io.Dir) !void {
        // On targets where rename cannot overwrite (PSP/Switch), recover a
        // validated backup/temp file if power loss interrupted the rename dance.
        const candidates: []const []const u8 = if (comptime ae.Core.Io.rename_replaces_destination)
            &.{file_name}
        else
            &.{ file_name, backup_file_name, tmp_file_name };

        for (candidates, 0..) |candidate, index| {
            var buf: [file_len + 1]u8 = undefined;
            defer std.crypto.secureZero(u8, &buf);

            const len = blk: {
                const file = dir.openFile(io, candidate, .{}) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                defer file.close(io);

                break :blk try file.readPositionalAll(io, &buf, 0);
            };

            if (len != file_len or !std.mem.eql(u8, buf[0..magic.len], magic)) {
                if (index == 0) return error.InvalidAuthFile;
                continue;
            }
            if (std.mem.readInt(u32, buf[8..12], .little) != format_version) {
                if (index == 0) return error.UnsupportedAuthVersion;
                continue;
            }

            var expected_checksum: [checksum_len]u8 = undefined;
            Sha256.hash(buf[0..payload_len], &expected_checksum, .{});
            const provider_opt = std.enums.fromInt(Provider, buf[12]);
            const flags = buf[13];
            const has_seed = (flags & flag_has_seed) != 0;
            const linked = (flags & flag_crosscraft_linked) != 0;
            const name_len = buf[14];
            const reserved = buf[15];
            const seed_bytes = buf[16..48];
            const name_bytes = buf[48..64];

            const fields_ok = std.mem.eql(u8, &expected_checksum, buf[payload_len..file_len]) and
                provider_opt != null and
                (flags & ~(flag_has_seed | flag_crosscraft_linked)) == 0 and
                reserved == 0 and
                name_len <= username_max and
                std.mem.allEqual(u8, name_bytes[name_len..], 0) and
                (has_seed or (!linked and std.mem.allEqual(u8, seed_bytes, 0))) and
                (if (linked)
                    core.Server.Client.valid_username(name_bytes[0..name_len])
                else
                    provider_opt.? != .crosscraft and name_len == 0);
            if (!fields_ok) {
                if (index == 0) return error.InvalidAuthFile;
                continue;
            }
            if (has_seed) {
                var kp = Ed25519.KeyPair.generateDeterministic(seed_bytes.*) catch {
                    if (index == 0) return error.InvalidAuthFile;
                    continue;
                };
                std.crypto.secureZero(u8, &kp.secret_key.bytes);
            }

            std.crypto.secureZero(u8, &self.seed);
            self.* = .{
                .provider = provider_opt.?,
                .has_seed = has_seed,
                .crosscraft_linked = linked,
                .seed = seed_bytes.*,
                .username_buf = name_bytes.*,
                .username_len = name_len,
            };
            if (index > 0) {
                dir.rename(candidate, dir, file_name, io) catch |err| {
                    log.warn("failed to promote recovered {s} to {s}: {}", .{ candidate, file_name, err });
                };
            }
            assert(self.username_len <= username_max);
            return;
        }

        std.crypto.secureZero(u8, &self.seed);
        self.* = .{};
    }

    pub fn save(self: *const Store, io: std.Io, dir: std.Io.Dir) !void {
        assert(self.username_len <= username_max);
        assert(!self.crosscraft_linked or (self.has_seed and self.username_len > 0));
        assert(self.provider != .crosscraft or self.crosscraft_linked);

        var buf: [file_len]u8 = @splat(0);
        defer std.crypto.secureZero(u8, &buf);

        @memcpy(buf[0..magic.len], magic);
        std.mem.writeInt(u32, buf[8..12], format_version, .little);
        buf[12] = @backingInt(self.provider);
        buf[13] = (if (self.has_seed) flag_has_seed else 0) |
            (if (self.crosscraft_linked) flag_crosscraft_linked else 0);
        buf[14] = self.username_len;
        buf[15] = 0;
        if (self.has_seed) @memcpy(buf[16..48], &self.seed);
        @memcpy(buf[48 .. 48 + self.username_len], self.username_buf[0..self.username_len]);
        Sha256.hash(buf[0..payload_len], buf[payload_len..file_len], .{});

        // Remove any leftover temp file from an interrupted previous write so
        // exclusive creation guarantees fresh 0o600 permissions on POSIX.
        dir.deleteFile(io, tmp_file_name) catch {};
        const file = try dir.createFile(io, tmp_file_name, .{
            .exclusive = true,
            .read = true,
            .permissions = private_file_permissions,
        });
        var keep_tmp = false;
        errdefer if (!keep_tmp) dir.deleteFile(io, tmp_file_name) catch {};

        {
            defer file.close(io);

            try file.writeStreamingAll(io, &buf);
            try file.sync(io);
        }

        if (comptime ae.Core.Io.rename_replaces_destination) {
            try dir.rename(tmp_file_name, dir, file_name, io);
            return;
        }

        // PSP and Switch fail rename when the destination already exists.
        const dest_exists = blk: {
            _ = dir.statFile(io, file_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => break :blk false,
                else => return err,
            };
            break :blk true;
        };
        if (!dest_exists) {
            try dir.rename(tmp_file_name, dir, file_name, io);
            return;
        }

        dir.deleteFile(io, backup_file_name) catch {};
        try dir.rename(file_name, dir, backup_file_name, io);
        dir.rename(tmp_file_name, dir, file_name, io) catch |err| {
            dir.rename(backup_file_name, dir, file_name, io) catch {
                keep_tmp = true;
                return error.RollbackFailed;
            };
            return err;
        };
        dir.deleteFile(io, backup_file_name) catch {};
    }
};

pub fn load_current(io: std.Io, dir: std.Io.Dir) void {
    current.load(io, dir) catch |err| {
        log.warn("load {s} failed: {} -- using unlinked defaults", .{ file_name, err });
        std.crypto.secureZero(u8, &current.seed);
        current = .{};
    };
}

pub fn public_key_hex(pk: Ed25519.PublicKey) [public_key_hex_len]u8 {
    return std.fmt.bytesToHex(pk.toBytes(), .lower);
}

/// Matches crosscraft.io/link so players can spot a MITM public-key swap.
pub fn fingerprint(pk: Ed25519.PublicKey) [fingerprint_len]u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(&pk.toBytes(), &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..6], .lower);
    var out: [fingerprint_len]u8 = undefined;
    @memcpy(out[0..4], hex[0..4]);
    out[4] = '-';
    @memcpy(out[5..9], hex[4..8]);
    out[9] = '-';
    @memcpy(out[10..14], hex[8..12]);
    assert(out[4] == '-' and out[9] == '-');
    return out;
}
