// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell <j.d.a.jewell@open.ac.uk>
//
// vhdx-gen - the E1 fixture generator's command line (Zig 0.16).
//
//   vhdx-gen uuid <name>                      profile C id of <name> in the
//                                             fixture domain
//   vhdx-gen normalise <fixture-id> <in> <out>
//                                             rewrite the random fields of a
//                                             fresh qemu VHDX (see vhdx.zig)
//   vhdx-gen verify <file>                    header and region-table checksums
//   vhdx-gen diff <a> <b>                     the byte ranges two files differ
//                                             in, each labelled with the known
//                                             VHDX field it falls in
//
// Output is one JSON object per command on stdout (I-JSON; pipe it through
// scripts/ijson-jcs-cli.js canon for JCS).
// Exit: 0 = done (diff: done, whatever it found); 1 = the image is invalid or
// cannot be normalised; 2 = usage or I/O error.

const std = @import("std");
const vhdx = @import("vhdx.zig");
const uuid8 = @import("uuid8.zig");
const Io = std.Io;

const usage =
    \\usage: vhdx-gen uuid <name>
    \\       vhdx-gen normalise <fixture-id> <in> <out>
    \\       vhdx-gen verify <file>
    \\       vhdx-gen diff <a> <b>
    \\
;

fn fail(io: Io, code: u8, comptime fmt: []const u8, args: anytype) u8 {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "vhdx-gen: " ++ fmt ++ "\n", args) catch "vhdx-gen: error\n";
    Io.File.stderr().writeStreamingAll(io, msg) catch {};
    return code;
}

fn readAll(io: Io, gpa: std.mem.Allocator, path: []const u8) ?[]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited) catch |err| {
        _ = fail(io, 2, "cannot read {s}: {t}", .{ path, err });
        return null;
    };
}

fn emit(io: Io, bytes: []const u8) u8 {
    Io.File.stdout().writeStreamingAll(io, bytes) catch return 2;
    return 0;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) return fail(io, 2, "{s}", .{usage});
    const cmd = args[1];

    if (std.mem.eql(u8, cmd, "uuid") and args.len == 3) {
        const id = uuid8.profileC(uuid8.fixture_domain, args[2]) catch return fail(io, 2, "invalid domain", .{});
        const s = uuid8.format(id);
        return emit(io, try std.fmt.allocPrint(arena, "{s}\n", .{s[0..]}));
    }

    if (std.mem.eql(u8, cmd, "normalise") and args.len == 5) {
        const buf = readAll(io, arena, args[3]) orelse return 2;
        vhdx.normalise(buf, args[2]) catch |err| return fail(io, 1, "{s}: not normalised: {t}", .{ args[3], err });
        Io.Dir.cwd().writeFile(io, .{ .sub_path = args[4], .data = buf }) catch |err|
            return fail(io, 2, "cannot write {s}: {t}", .{ args[4], err });
        return emit(io, try std.fmt.allocPrint(arena, "{{\"fixture\":\"{s}\",\"normalised\":true}}\n", .{args[2]}));
    }

    if (std.mem.eql(u8, cmd, "verify") and args.len == 3) {
        const buf = readAll(io, arena, args[2]) orelse return 2;
        var err_name: ?[]const u8 = null;
        vhdx.validate(buf) catch |e| {
            err_name = @errorName(e);
        };
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, "{\"headers\":[");
        for (0..2) |w| {
            if (w > 0) try out.appendSlice(arena, ",");
            const ok = buf.len >= vhdx.header_section_end and vhdx.headerChecksumOk(buf, w);
            try out.print(arena, "{{\"copy\":{d},\"checksum_ok\":{s}}}", .{ w + 1, if (ok) "true" else "false" });
        }
        try out.appendSlice(arena, "],\"regions\":[");
        for (0..2) |w| {
            if (w > 0) try out.appendSlice(arena, ",");
            const ok = buf.len >= vhdx.header_section_end and vhdx.regionChecksumOk(buf, w);
            try out.print(arena, "{{\"copy\":{d},\"checksum_ok\":{s}}}", .{ w + 1, if (ok) "true" else "false" });
        }
        if (err_name) |name| {
            try out.print(arena, "],\"valid\":false,\"error\":\"{s}\"}}\n", .{name});
        } else {
            try out.appendSlice(arena, "],\"valid\":true}\n");
        }
        const rc = emit(io, out.items);
        if (rc != 0) return rc;
        return if (err_name == null) 0 else 1;
    }

    if (std.mem.eql(u8, cmd, "diff") and args.len == 4) {
        const a = readAll(io, arena, args[2]) orelse return 2;
        const b = readAll(io, arena, args[3]) orelse return 2;
        var store: [16]vhdx.Field = undefined;
        const fields = vhdx.fieldMap(a, &store);
        const n = @min(a.len, b.len);

        var out: std.ArrayList(u8) = .empty;
        try out.print(arena, "{{\"len_a\":{d},\"len_b\":{d},\"ranges\":[", .{ a.len, b.len });
        var differing: usize = 0;
        var unknown: usize = 0;
        var ranges: usize = 0;
        var i: usize = 0;
        while (i < n) {
            if (a[i] == b[i]) {
                i += 1;
                continue;
            }
            const start = i;
            while (i < n and a[i] != b[i]) i += 1;
            // The distinct labels in this range, in order of first byte.
            var names: [8][]const u8 = undefined;
            var name_count: usize = 0;
            var has_unknown = false;
            for (start..i) |k| {
                if (vhdx.fieldAt(fields, k)) |name| {
                    var seen = false;
                    for (names[0..name_count]) |prev| {
                        if (std.mem.eql(u8, prev, name)) seen = true;
                    }
                    if (!seen and name_count < names.len) {
                        names[name_count] = name;
                        name_count += 1;
                    }
                } else {
                    has_unknown = true;
                    unknown += 1;
                }
            }
            differing += i - start;
            if (ranges > 0) try out.appendSlice(arena, ",");
            try out.print(arena, "{{\"start\":{d},\"len\":{d},\"fields\":[", .{ start, i - start });
            for (names[0..name_count], 0..) |name, k| {
                if (k > 0) try out.appendSlice(arena, ",");
                try out.print(arena, "\"{s}\"", .{name});
            }
            if (has_unknown) {
                if (name_count > 0) try out.appendSlice(arena, ",");
                try out.appendSlice(arena, "\"UNKNOWN\"");
            }
            try out.appendSlice(arena, "]}");
            ranges += 1;
        }
        // Bytes past the shorter file are differences no field explains.
        const tail = @max(a.len, b.len) - n;
        unknown += tail;
        differing += tail;
        try out.print(arena, "],\"differing_bytes\":{d},\"unknown_bytes\":{d}}}\n", .{ differing, unknown });
        return emit(io, out.items);
    }

    return fail(io, 2, "{s}", .{usage});
}
