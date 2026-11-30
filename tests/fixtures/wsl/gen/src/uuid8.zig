// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell <j.d.a.jewell@open.ac.uk>
//
// uuid8.zig - ADR-008 profile C identifiers, and their MS-GUID byte order.
//
// Profile C (standards docs/decisions/ADR-008-uuid-v8-estate-standard.adoc):
//   bytes 0..15 of SHA-256( domain ":" name )
//   then byte 6 high nibble = 0b1000 (version 8), byte 8 top two bits = 0b10.
// The domain must be non-empty printable ASCII without ':'.
//
// The fixture domain is `subsystem-warrior-fixture`. It is not registered in
// the standards domain register yet (draft U11, docs/plan/UPSTREAM-DRAFTS.adoc).

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

/// The profile C domain every E1 fixture identifier is derived in.
pub const fixture_domain = "subsystem-warrior-fixture";

pub const DomainError = error{InvalidDomain};

/// Return the 16 RFC 9562 bytes (big-endian, as printed) of the profile C id
/// for (domain, name).
pub fn profileC(domain: []const u8, name: []const u8) DomainError![16]u8 {
    if (domain.len == 0) return error.InvalidDomain;
    for (domain) |c| {
        if (c < 0x21 or c > 0x7e or c == ':') return error.InvalidDomain;
    }
    var h = Sha256.init(.{});
    h.update(domain);
    h.update(":");
    h.update(name);
    var digest: [Sha256.digest_length]u8 = undefined;
    h.final(&digest);
    var b: [16]u8 = digest[0..16].*;
    b[6] = (b[6] & 0x0f) | 0x80; // version 8
    b[8] = (b[8] & 0x3f) | 0x80; // variant 0b10
    return b;
}

/// Convert RFC byte order to the mixed-endian GUID layout that [MS-VHDX]
/// stores on disk (Data1 u32 LE, Data2 u16 LE, Data3 u16 LE, Data4 as is), so
/// a VHDX reader prints the same string as the RFC form. The conversion is
/// its own inverse.
pub fn toMsGuid(rfc: [16]u8) [16]u8 {
    var g = rfc;
    std.mem.reverse(u8, g[0..4]);
    std.mem.reverse(u8, g[4..6]);
    std.mem.reverse(u8, g[6..8]);
    return g;
}

/// Format RFC-order bytes as the lower-case 8-4-4-4-12 string.
pub fn format(rfc: [16]u8) [36]u8 {
    const hex = "0123456789abcdef";
    var out: [36]u8 = undefined;
    var o: usize = 0;
    for (rfc, 0..) |byte, i| {
        if (i == 4 or i == 6 or i == 8 or i == 10) {
            out[o] = '-';
            o += 1;
        }
        out[o] = hex[byte >> 4];
        out[o + 1] = hex[byte & 0x0f];
        o += 2;
    }
    return out;
}

// Vectors computed with the estate's reference generator,
// `bun scripts/uuid-v8.js c subsystem-warrior-fixture <name>` in
// metadatastician/standards at b598ae8 (2026-11-30). X-CLEAN also matches the
// filesystem UUID E6 derived independently in bash
// (verification/tests/m0/E6-receipt.adoc).
const Vector = struct { name: []const u8, id: []const u8 };
const vectors = [_]Vector{
    .{ .name = "X-CLEAN", .id = "75351ccf-5cb9-8193-aaac-9dac07270838" },
    .{ .name = "X-CLEAN/hash_seed", .id = "fbed5dd7-9904-8256-b458-73e3e17e010b" },
    .{ .name = "X-CLEAN/FileWriteGuid", .id = "311965f3-26e4-801d-9762-f98b9757481f" },
    .{ .name = "X-CLEAN/DataWriteGuid", .id = "71c08584-e0df-87ce-9c53-0b417370c73c" },
    .{ .name = "X-CLEAN/Page83Data", .id = "255092f2-c3d3-809e-8c3e-089e98d0bd20" },
};

test "profile C matches the standards reference generator" {
    for (vectors) |v| {
        const id = try profileC(fixture_domain, v.name);
        try std.testing.expectEqualStrings(v.id, &format(id));
    }
}

test "profile C sets version 8 and variant 0b10" {
    const id = try profileC(fixture_domain, "anything");
    try std.testing.expectEqual(@as(u8, 0x80), id[6] & 0xf0);
    try std.testing.expectEqual(@as(u8, 0x80), id[8] & 0xc0);
}

test "profile C refuses a domain with ':' or outside printable ASCII" {
    try std.testing.expectError(error.InvalidDomain, profileC("a:b", "x"));
    try std.testing.expectError(error.InvalidDomain, profileC("", "x"));
    try std.testing.expectError(error.InvalidDomain, profileC("a b", "x"));
}

test "MS-GUID order swaps the first three groups and is its own inverse" {
    const id = try profileC(fixture_domain, "X-CLEAN");
    const g = toMsGuid(id);
    // 75351ccf-5cb9-8193-... is stored cf 1c 35 75 b9 5c 93 81 ...
    try std.testing.expectEqualSlices(u8, &.{ 0xcf, 0x1c, 0x35, 0x75, 0xb9, 0x5c, 0x93, 0x81 }, g[0..8]);
    try std.testing.expectEqualSlices(u8, id[8..16], g[8..16]);
    try std.testing.expectEqual(id, toMsGuid(g));
}
