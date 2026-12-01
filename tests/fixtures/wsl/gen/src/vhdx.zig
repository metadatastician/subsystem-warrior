// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell <j.d.a.jewell@open.ac.uk>
//
// vhdx.zig - the E1 fixture normaliser and the field map behind the
// random-field diff (docs/plan/m0/E1-fixtures.adoc, "VHDX" and step 1).
//
// This is generator code. It shares nothing with the M1 VHDX reader (LAYOUT
// note 2): it knows only the few structures it rewrites.
//
// Layout sources, read 2026-11-30:
//   * [MS-VHDX] (Microsoft Open Specifications): header, region table and
//     metadata table structures.
//   * qemu block/vhdx.h and block/vhdx.c at 4d147a8, the producer of every
//     E1 image. vhdx_create_new_headers() draws the header SequenceNumber with
//     g_random_int() and FileWriteGuid / DataWriteGuid with a random UUID;
//     vhdx_create_new_metadata() draws Page83Data. Those four are the random
//     fields known before the step-1 diff; the diff looks for any others.
//   * qemu block/vhdx-log.c vhdx_parse_log(): "If either the log guid, or log
//     length is zero, then a replay log is not present."
//   * Checksums: CRC-32C (Castagnoli) over the 4 KiB header and the 64 KiB
//     region table, with the 4-byte checksum field at offset 4 taken as zero
//     (qemu vhdx_update_checksum, vhdx_checksum_is_valid).
//
// Normalisation rewrites, in both headers:
//   * FileWriteGuid and DataWriteGuid to profile C ids of
//     "<fixture-id>/FileWriteGuid" and "<fixture-id>/DataWriteGuid";
//   * SequenceNumber to 1 (the older header) and 2 (the current one), keeping
//     which header is current;
// and Page83Data to the profile C id of "<fixture-id>/Page83Data". It then
// recomputes both header checksums. The metadata region has no checksum.
//
// The log region: an all-zero LogGuid means "no valid log" ([MS-VHDX]), so a
// reader ignores the log region. qemu-img convert still leaves stale log
// entries there from its own metadata writes, each carrying a random session
// LogGuid and a checksum over it (observed 2026-11-30, qemu 8.2.2: six "loge"
// entries 8 KiB apart differed between two conversions of one raw image).
// The normaliser zeroes the whole log region, so "no active log" always means
// "an all-zero log region". This goes beyond the card's "rewrite every random
// GUID": the stale entries carry nothing a reader may use.
//
// The normaliser only accepts a fresh image, so it refuses a non-zero LogGuid
// instead of guessing. C-LOG-UNREPLAYED sets one later, with its log entries.

const std = @import("std");
const uuid8 = @import("uuid8.zig");
const Crc32c = std.hash.crc.Crc32Iscsi;

const KiB = 1024;

pub const file_id_offset: usize = 0;
pub const header_offsets = [2]usize{ 64 * KiB, 128 * KiB };
pub const header_size: usize = 4 * KiB;
pub const region_table_offsets = [2]usize{ 192 * KiB, 256 * KiB };
pub const region_table_size: usize = 64 * KiB;
/// Everything below this offset is the fixed header section.
pub const header_section_end: usize = 1024 * KiB;

// Field offsets inside one 4 KiB header.
pub const h_signature: usize = 0;
pub const h_checksum: usize = 4;
pub const h_sequence: usize = 8;
pub const h_file_write_guid: usize = 16;
pub const h_data_write_guid: usize = 32;
pub const h_log_guid: usize = 48;
pub const h_log_length: usize = 68;
pub const h_log_offset: usize = 72;

// Region table: 16-byte header, then 32-byte entries.
const r_checksum: usize = 4;
const r_entry_count: usize = 8;
const r_entries: usize = 16;
const r_entry_size: usize = 32;
const max_region_entries: usize = (region_table_size - r_entries) / r_entry_size;

// Metadata table: 32-byte header, then 32-byte entries.
const m_entry_count: usize = 10;
const m_entries: usize = 32;
const m_entry_size: usize = 32;
const max_metadata_entries: usize = 2047;

const file_signature = "vhdxfile";
const header_signature = "head";
const region_signature = "regi";
const metadata_signature = "metadata";

// [MS-VHDX] constants, in on-disk (MS-GUID) byte order. They are protocol
// constants, not estate ids.
// hypatia: allow-next-line uuid/external -- [MS-VHDX] metadata region GUID
// 8b7ca206-4790-4b9a-b8fe-575f050f886e
pub const metadata_region_guid = [16]u8{ 0x06, 0xa2, 0x7c, 0x8b, 0x90, 0x47, 0x9a, 0x4b, 0xb8, 0xfe, 0x57, 0x5f, 0x05, 0x0f, 0x88, 0x6e };
// hypatia: allow-next-line uuid/external -- [MS-VHDX] BAT region GUID
// 2dc27766-f623-4200-9d64-115e9bfd4a08
pub const bat_region_guid = [16]u8{ 0x66, 0x77, 0xc2, 0x2d, 0x23, 0xf6, 0x00, 0x42, 0x9d, 0x64, 0x11, 0x5e, 0x9b, 0xfd, 0x4a, 0x08 };
// hypatia: allow-next-line uuid/external -- [MS-VHDX] Page 83 Data metadata item GUID
// beca12ab-b2e6-4523-93ef-c309e000c746
pub const page83_item_guid = [16]u8{ 0xab, 0x12, 0xca, 0xbe, 0xe6, 0xb2, 0x23, 0x45, 0x93, 0xef, 0xc3, 0x09, 0xe0, 0x00, 0xc7, 0x46 };

pub const Error = error{
    TooSmall,
    BadFileSignature,
    BadHeaderSignature,
    BadHeaderChecksum,
    BadRegionSignature,
    BadRegionChecksum,
    BadRegionTable,
    NoMetadataRegion,
    BadMetadataTable,
    NoPage83Data,
    EqualSequenceNumbers,
    NonZeroLogGuid,
    BadLogRegion,
    FixtureIdTooLong,
    InvalidDomain,
};

/// CRC-32C of `buf[off .. off+size]` with the 4 bytes at `off+4` taken as zero.
pub fn checksum(buf: []const u8, off: usize, size: usize) u32 {
    var c = Crc32c.init();
    c.update(buf[off .. off + 4]);
    c.update(&[_]u8{ 0, 0, 0, 0 });
    c.update(buf[off + 8 .. off + size]);
    return c.final();
}

fn storedChecksum(buf: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, buf[off + 4 ..][0..4], .little);
}

fn setChecksum(buf: []u8, off: usize, size: usize) void {
    std.mem.writeInt(u32, buf[off + 4 ..][0..4], checksum(buf, off, size), .little);
}

pub fn headerChecksumOk(buf: []const u8, which: usize) bool {
    const off = header_offsets[which];
    return storedChecksum(buf, off) == checksum(buf, off, header_size);
}

pub fn regionChecksumOk(buf: []const u8, which: usize) bool {
    const off = region_table_offsets[which];
    return storedChecksum(buf, off) == checksum(buf, off, region_table_size);
}

/// Where the Page83Data GUID lives, found through region table 1 and the
/// metadata table.
pub fn page83Offset(buf: []const u8) Error!usize {
    const rt = region_table_offsets[0];
    if (!std.mem.eql(u8, buf[rt .. rt + 4], region_signature)) return error.BadRegionSignature;
    const count = std.mem.readInt(u32, buf[rt + r_entry_count ..][0..4], .little);
    if (count > max_region_entries) return error.BadRegionTable;
    var meta_off: ?usize = null;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const e = rt + r_entries + i * r_entry_size;
        if (std.mem.eql(u8, buf[e .. e + 16], &metadata_region_guid)) {
            const off = std.mem.readInt(u64, buf[e + 16 ..][0..8], .little);
            if (off > buf.len) return error.BadRegionTable;
            meta_off = @intCast(off);
        }
    }
    const mo = meta_off orelse return error.NoMetadataRegion;
    if (mo + m_entries > buf.len) return error.BadMetadataTable;
    if (!std.mem.eql(u8, buf[mo .. mo + 8], metadata_signature)) return error.BadMetadataTable;
    const n = std.mem.readInt(u16, buf[mo + m_entry_count ..][0..2], .little);
    if (n > max_metadata_entries or mo + m_entries + @as(usize, n) * m_entry_size > buf.len) return error.BadMetadataTable;
    var j: usize = 0;
    while (j < n) : (j += 1) {
        const e = mo + m_entries + j * m_entry_size;
        if (std.mem.eql(u8, buf[e .. e + 16], &page83_item_guid)) {
            const item_off = std.mem.readInt(u32, buf[e + 16 ..][0..4], .little);
            const item_len = std.mem.readInt(u32, buf[e + 20 ..][0..4], .little);
            const at = mo + item_off;
            if (item_len != 16 or at + 16 > buf.len) return error.BadMetadataTable;
            return at;
        }
    }
    return error.NoPage83Data;
}

/// Check what the normaliser relies on: size, signatures and checksums.
pub fn validate(buf: []const u8) Error!void {
    if (buf.len < header_section_end) return error.TooSmall;
    if (!std.mem.eql(u8, buf[0..8], file_signature)) return error.BadFileSignature;
    for (0..2) |w| {
        const h = header_offsets[w];
        if (!std.mem.eql(u8, buf[h .. h + 4], header_signature)) return error.BadHeaderSignature;
        if (!headerChecksumOk(buf, w)) return error.BadHeaderChecksum;
        const r = region_table_offsets[w];
        if (!std.mem.eql(u8, buf[r .. r + 4], region_signature)) return error.BadRegionSignature;
        if (!regionChecksumOk(buf, w)) return error.BadRegionChecksum;
    }
}

/// The log region [offset, offset+length) both headers name. It must be
/// MiB-aligned, past the header section and inside the file.
pub fn logRegion(buf: []const u8) Error!struct { offset: usize, len: usize } {
    const h0 = header_offsets[0];
    const h1 = header_offsets[1];
    const len = std.mem.readInt(u32, buf[h0 + h_log_length ..][0..4], .little);
    const off = std.mem.readInt(u64, buf[h0 + h_log_offset ..][0..8], .little);
    if (len != std.mem.readInt(u32, buf[h1 + h_log_length ..][0..4], .little)) return error.BadLogRegion;
    if (off != std.mem.readInt(u64, buf[h1 + h_log_offset ..][0..8], .little)) return error.BadLogRegion;
    const mib = 1024 * KiB;
    if (len % mib != 0 or off % mib != 0 or off < header_section_end) return error.BadLogRegion;
    if (off > buf.len or len > buf.len - off) return error.BadLogRegion;
    return .{ .offset = @intCast(off), .len = len };
}

fn derived(fixture_id: []const u8, field: []const u8) Error![16]u8 {
    var name_buf: [160]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "{s}/{s}", .{ fixture_id, field }) catch return error.FixtureIdTooLong;
    const id = uuid8.profileC(uuid8.fixture_domain, name) catch return error.InvalidDomain;
    return uuid8.toMsGuid(id);
}

/// Rewrite every known random field to its deterministic value and recompute
/// the checksums that cover them. `buf` must be a fresh, valid image.
pub fn normalise(buf: []u8, fixture_id: []const u8) Error!void {
    try validate(buf);
    const zero = [_]u8{0} ** 16;
    for (header_offsets) |h| {
        if (!std.mem.eql(u8, buf[h + h_log_guid ..][0..16], &zero)) return error.NonZeroLogGuid;
    }
    const s0 = std.mem.readInt(u64, buf[header_offsets[0] + h_sequence ..][0..8], .little);
    const s1 = std.mem.readInt(u64, buf[header_offsets[1] + h_sequence ..][0..8], .little);
    if (s0 == s1) return error.EqualSequenceNumbers;
    const p83 = try page83Offset(buf);
    const log = try logRegion(buf);

    const fwg = try derived(fixture_id, "FileWriteGuid");
    const dwg = try derived(fixture_id, "DataWriteGuid");
    const page83 = try derived(fixture_id, "Page83Data");

    for (header_offsets, 0..) |h, w| {
        const mine = if (w == 0) s0 else s1;
        const other = if (w == 0) s1 else s0;
        const seq: u64 = if (mine > other) 2 else 1;
        std.mem.writeInt(u64, buf[h + h_sequence ..][0..8], seq, .little);
        @memcpy(buf[h + h_file_write_guid ..][0..16], &fwg);
        @memcpy(buf[h + h_data_write_guid ..][0..16], &dwg);
        setChecksum(buf, h, header_size);
    }
    @memcpy(buf[p83..][0..16], &page83);
    @memset(buf[log.offset..][0..log.len], 0);
}

/// A named byte range of the image.
pub const Field = struct { start: usize, len: usize, name: []const u8 };

/// The fields the diff labels a differing byte with. Fields of the headers and
/// region tables are fixed; Page83Data is located when the image allows it.
pub fn fieldMap(buf: []const u8, out: *[16]Field) []Field {
    var n: usize = 0;
    const names = [2][6][]const u8{
        .{ "header1.Checksum", "header1.SequenceNumber", "header1.FileWriteGuid", "header1.DataWriteGuid", "header1.LogGuid", "header1" },
        .{ "header2.Checksum", "header2.SequenceNumber", "header2.FileWriteGuid", "header2.DataWriteGuid", "header2.LogGuid", "header2" },
    };
    for (header_offsets, 0..) |h, w| {
        out[n] = .{ .start = h + h_checksum, .len = 4, .name = names[w][0] };
        out[n + 1] = .{ .start = h + h_sequence, .len = 8, .name = names[w][1] };
        out[n + 2] = .{ .start = h + h_file_write_guid, .len = 16, .name = names[w][2] };
        out[n + 3] = .{ .start = h + h_data_write_guid, .len = 16, .name = names[w][3] };
        out[n + 4] = .{ .start = h + h_log_guid, .len = 16, .name = names[w][4] };
        n += 5;
    }
    if (buf.len >= header_section_end) {
        if (logRegion(buf)) |log| {
            out[n] = .{ .start = log.offset, .len = log.len, .name = "log" };
            n += 1;
        } else |_| {}
    }
    out[n] = .{ .start = region_table_offsets[0] + r_checksum, .len = 4, .name = "regiontable1.Checksum" };
    out[n + 1] = .{ .start = region_table_offsets[1] + r_checksum, .len = 4, .name = "regiontable2.Checksum" };
    n += 2;
    if (buf.len >= header_section_end) {
        if (page83Offset(buf)) |p| {
            out[n] = .{ .start = p, .len = 16, .name = "metadata.Page83Data" };
            n += 1;
        } else |_| {}
    }
    return out[0..n];
}

/// The name of the field that holds byte `off`, or null when no known field does.
pub fn fieldAt(fields: []const Field, off: usize) ?[]const u8 {
    for (fields) |f| {
        if (off >= f.start and off < f.start + f.len) return f.name;
    }
    return null;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const test_size: usize = 4 * 1024 * KiB;
const test_metadata_off: usize = 2 * 1024 * KiB;
const test_page83_rel: usize = 64 * KiB;

/// A minimal image with the structures the normaliser touches, filled from
/// `seed` the way qemu fills its random fields.
fn testImage(gpa: std.mem.Allocator, seed: u64) ![]u8 {
    const buf = try gpa.alloc(u8, test_size);
    @memset(buf, 0);
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    @memcpy(buf[0..8], file_signature);
    const seq = rnd.int(u32);
    for (header_offsets, 0..) |h, w| {
        @memcpy(buf[h .. h + 4], header_signature);
        std.mem.writeInt(u64, buf[h + h_sequence ..][0..8], @as(u64, seq) + @as(u64, @intCast(w)), .little);
        std.mem.writeInt(u16, buf[h + 66 ..][0..2], 1, .little); // Version
        std.mem.writeInt(u32, buf[h + 68 ..][0..4], 1024 * KiB, .little); // LogLength
        std.mem.writeInt(u64, buf[h + 72 ..][0..8], 1024 * KiB, .little); // LogOffset
    }
    var g: [32]u8 = undefined;
    rnd.bytes(&g);
    for (header_offsets) |h| {
        @memcpy(buf[h + h_file_write_guid ..][0..16], g[0..16]);
        @memcpy(buf[h + h_data_write_guid ..][0..16], g[16..32]);
        setChecksum(buf, h, header_size);
    }
    for (region_table_offsets) |r| {
        @memcpy(buf[r .. r + 4], region_signature);
        std.mem.writeInt(u32, buf[r + r_entry_count ..][0..4], 2, .little);
        const e0 = r + r_entries;
        @memcpy(buf[e0 .. e0 + 16], &bat_region_guid);
        std.mem.writeInt(u64, buf[e0 + 16 ..][0..8], 3 * 1024 * KiB, .little);
        std.mem.writeInt(u32, buf[e0 + 24 ..][0..4], 1024 * KiB, .little);
        std.mem.writeInt(u32, buf[e0 + 28 ..][0..4], 1, .little);
        const e1 = e0 + r_entry_size;
        @memcpy(buf[e1 .. e1 + 16], &metadata_region_guid);
        std.mem.writeInt(u64, buf[e1 + 16 ..][0..8], test_metadata_off, .little);
        std.mem.writeInt(u32, buf[e1 + 24 ..][0..4], 1024 * KiB, .little);
        std.mem.writeInt(u32, buf[e1 + 28 ..][0..4], 1, .little);
        setChecksum(buf, r, region_table_size);
    }
    const mo = test_metadata_off;
    @memcpy(buf[mo .. mo + 8], metadata_signature);
    std.mem.writeInt(u16, buf[mo + m_entry_count ..][0..2], 1, .little);
    const me = mo + m_entries;
    @memcpy(buf[me .. me + 16], &page83_item_guid);
    std.mem.writeInt(u32, buf[me + 16 ..][0..4], test_page83_rel, .little);
    std.mem.writeInt(u32, buf[me + 20 ..][0..4], 16, .little);
    rnd.bytes(buf[mo + test_page83_rel ..][0..16]);
    // A stale log entry, as qemu-img convert leaves one: "loge", then a
    // random checksum and session LogGuid.
    const le = 1024 * KiB;
    @memcpy(buf[le .. le + 4], "loge");
    rnd.bytes(buf[le + 4 ..][0..4]);
    rnd.bytes(buf[le + 32 ..][0..16]);
    return buf;
}

test "CRC-32C is the Castagnoli check value" {
    try testing.expectEqual(@as(u32, 0xe3069283), Crc32c.hash("123456789"));
}

test "a synthetic image validates and its Page83Data is found" {
    const buf = try testImage(testing.allocator, 1);
    defer testing.allocator.free(buf);
    try validate(buf);
    try testing.expectEqual(test_metadata_off + test_page83_rel, try page83Offset(buf));
}

test "normalise writes the profile C ids, sequence 1/2 and valid checksums" {
    const buf = try testImage(testing.allocator, 2);
    defer testing.allocator.free(buf);
    try normalise(buf, "X-CLEAN");
    try validate(buf);
    const fwg = uuid8.toMsGuid(try uuid8.profileC(uuid8.fixture_domain, "X-CLEAN/FileWriteGuid"));
    const dwg = uuid8.toMsGuid(try uuid8.profileC(uuid8.fixture_domain, "X-CLEAN/DataWriteGuid"));
    const p83 = uuid8.toMsGuid(try uuid8.profileC(uuid8.fixture_domain, "X-CLEAN/Page83Data"));
    for (header_offsets, 0..) |h, w| {
        try testing.expectEqualSlices(u8, &fwg, buf[h + h_file_write_guid ..][0..16]);
        try testing.expectEqualSlices(u8, &dwg, buf[h + h_data_write_guid ..][0..16]);
        try testing.expectEqualSlices(u8, &([_]u8{0} ** 16), buf[h + h_log_guid ..][0..16]);
        try testing.expectEqual(@as(u64, @intCast(w + 1)), std.mem.readInt(u64, buf[h + h_sequence ..][0..8], .little));
    }
    try testing.expectEqualSlices(u8, &p83, buf[test_metadata_off + test_page83_rel ..][0..16]);
}

test "two images that differ only in random fields normalise to identical bytes" {
    const a = try testImage(testing.allocator, 3);
    defer testing.allocator.free(a);
    const b = try testImage(testing.allocator, 4);
    defer testing.allocator.free(b);
    try testing.expect(!std.mem.eql(u8, a, b));
    try normalise(a, "X-CLEAN");
    try normalise(b, "X-CLEAN");
    try testing.expectEqualSlices(u8, a, b);
}

test "normalise zeroes the inactive log region" {
    const buf = try testImage(testing.allocator, 15);
    defer testing.allocator.free(buf);
    const log = try logRegion(buf);
    try testing.expectEqual(@as(usize, 1024 * KiB), log.offset);
    try testing.expect(!std.mem.allEqual(u8, buf[log.offset..][0..log.len], 0));
    try normalise(buf, "X-CLEAN");
    try testing.expect(std.mem.allEqual(u8, buf[log.offset..][0..log.len], 0));
}

test "normalise refuses a log region the headers disagree on or that leaves the file" {
    const gpa = testing.allocator;
    {
        const buf = try testImage(gpa, 16);
        defer gpa.free(buf);
        std.mem.writeInt(u64, buf[header_offsets[1] + h_log_offset ..][0..8], 2048 * KiB, .little);
        setChecksum(buf, header_offsets[1], header_size);
        try testing.expectError(error.BadLogRegion, normalise(buf, "X-CLEAN"));
    }
    {
        const buf = try testImage(gpa, 17);
        defer gpa.free(buf);
        for (header_offsets) |h| {
            std.mem.writeInt(u64, buf[h + h_log_offset ..][0..8], 64 * 1024 * KiB, .little);
            setChecksum(buf, h, header_size);
        }
        try testing.expectError(error.BadLogRegion, normalise(buf, "X-CLEAN"));
    }
}

test "normalising twice changes nothing" {
    const a = try testImage(testing.allocator, 5);
    defer testing.allocator.free(a);
    try normalise(a, "X-CLEAN");
    const once = try testing.allocator.dupe(u8, a);
    defer testing.allocator.free(once);
    try normalise(a, "X-CLEAN");
    try testing.expectEqualSlices(u8, once, a);
}

test "different fixture ids give different images" {
    const a = try testImage(testing.allocator, 6);
    defer testing.allocator.free(a);
    const b = try testing.allocator.dupe(u8, a);
    defer testing.allocator.free(b);
    try normalise(a, "X-CLEAN");
    try normalise(b, "F-HTREE");
    try testing.expect(!std.mem.eql(u8, a, b));
}

test "the current header stays current" {
    const buf = try testImage(testing.allocator, 7);
    defer testing.allocator.free(buf);
    // Make header 1 the current one, as after an update by a writer.
    std.mem.writeInt(u64, buf[header_offsets[0] + h_sequence ..][0..8], 900, .little);
    std.mem.writeInt(u64, buf[header_offsets[1] + h_sequence ..][0..8], 899, .little);
    setChecksum(buf, header_offsets[0], header_size);
    setChecksum(buf, header_offsets[1], header_size);
    try normalise(buf, "X-CLEAN");
    try testing.expectEqual(@as(u64, 2), std.mem.readInt(u64, buf[header_offsets[0] + h_sequence ..][0..8], .little));
    try testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, buf[header_offsets[1] + h_sequence ..][0..8], .little));
}

test "normalise refuses what is not a fresh, valid image" {
    const gpa = testing.allocator;
    {
        const buf = try testImage(gpa, 8);
        defer gpa.free(buf);
        buf[header_offsets[1] + 200] ^= 0xff; // damage header 2 without fixing its checksum
        try testing.expectError(error.BadHeaderChecksum, normalise(buf, "X-CLEAN"));
    }
    {
        const buf = try testImage(gpa, 9);
        defer gpa.free(buf);
        buf[header_offsets[0] + h_log_guid] = 1;
        setChecksum(buf, header_offsets[0], header_size);
        try testing.expectError(error.NonZeroLogGuid, normalise(buf, "X-CLEAN"));
    }
    {
        const buf = try testImage(gpa, 10);
        defer gpa.free(buf);
        std.mem.writeInt(u64, buf[header_offsets[1] + h_sequence ..][0..8], 5, .little);
        std.mem.writeInt(u64, buf[header_offsets[0] + h_sequence ..][0..8], 5, .little);
        setChecksum(buf, header_offsets[0], header_size);
        setChecksum(buf, header_offsets[1], header_size);
        try testing.expectError(error.EqualSequenceNumbers, normalise(buf, "X-CLEAN"));
    }
    {
        const buf = try testImage(gpa, 11);
        defer gpa.free(buf);
        buf[0] = 'x';
        try testing.expectError(error.BadFileSignature, normalise(buf, "X-CLEAN"));
    }
    {
        const buf = try testImage(gpa, 12);
        defer gpa.free(buf);
        buf[region_table_offsets[0] + 100] ^= 1;
        try testing.expectError(error.BadRegionChecksum, normalise(buf, "X-CLEAN"));
    }
    {
        const small = try gpa.alloc(u8, 4096);
        defer gpa.free(small);
        @memset(small, 0);
        try testing.expectError(error.TooSmall, normalise(small, "X-CLEAN"));
    }
}

test "every byte two raw images differ in falls in a known random field" {
    const a = try testImage(testing.allocator, 13);
    defer testing.allocator.free(a);
    const b = try testImage(testing.allocator, 14);
    defer testing.allocator.free(b);
    var store: [16]Field = undefined;
    const fields = fieldMap(a, &store);
    var differing: usize = 0;
    for (a, b, 0..) |x, y, i| {
        if (x != y) {
            differing += 1;
            try testing.expect(fieldAt(fields, i) != null);
        }
    }
    try testing.expect(differing > 0);
    try testing.expectEqualStrings("metadata.Page83Data", fieldAt(fields, test_metadata_off + test_page83_rel).?);
    try testing.expect(fieldAt(fields, 5 * KiB) == null);
}
