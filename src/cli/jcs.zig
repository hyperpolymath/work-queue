// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
//! Writing I-JSON (RFC 7493) in the JCS form (RFC 8785). Callers emit object
//! members in sorted key order themselves (every key the tool writes is
//! ASCII, so UTF-16 order is byte order); this file gets strings and numbers
//! exactly right.

const std = @import("std");
const Writer = std.Io.Writer;

/// RFC 8785 section 3.2.2.2: escape `"` `\` and controls; \b \t \n \f \r
/// short forms; other controls as lowercase \u00xx; everything else literal.
pub fn string(w: *Writer, s: []const u8) Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        0x08 => try w.writeAll("\\b"),
        '\t' => try w.writeAll("\\t"),
        '\n' => try w.writeAll("\\n"),
        0x0c => try w.writeAll("\\f"),
        '\r' => try w.writeAll("\\r"),
        0...0x07, 0x0b, 0x0e...0x1f => try w.print("\\u{x:0>4}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

/// An integer inside I-JSON's exact range (|n| < 2^53).
pub fn int(w: *Writer, n: i64) Writer.Error!void {
    std.debug.assert(@abs(n) < (1 << 53));
    try w.print("{d}", .{n});
}

/// A finite number exactly as ECMAScript Number::toString prints it, which is
/// what RFC 8785 section 3.2.2.3 requires: the shortest round-trip digits,
/// plain decimal for 1e-6 <= |x| < 1e21, exponent form (`1e-7`, `1e+21`)
/// outside it, and `0` for both zeros.
pub fn number(w: *Writer, x: f64) Writer.Error!void {
    std.debug.assert(std.math.isFinite(x));
    if (x == 0) return w.writeAll("0");
    if (x < 0) try w.writeByte('-');
    // Shortest round-trip digits and decimal exponent: "d[.ddd]e<exp>".
    var buf: [64]u8 = undefined;
    const sci = std.fmt.bufPrint(&buf, "{e}", .{@abs(x)}) catch unreachable;
    const epos = std.mem.indexOfScalar(u8, sci, 'e').?;
    var dbuf: [32]u8 = undefined;
    var k: usize = 0;
    for (sci[0..epos]) |ch| if (ch != '.') {
        dbuf[k] = ch;
        k += 1;
    };
    const s = dbuf[0..k];
    // ES: x = 0.s * 10^n with s the digits (k of them).
    const n: i32 = (std.fmt.parseInt(i32, sci[epos + 1 ..], 10) catch unreachable) + 1;
    const ki: i32 = @intCast(k);
    if (ki <= n and n <= 21) {
        try w.writeAll(s);
        try w.splatByteAll('0', @intCast(n - ki));
    } else if (0 < n and n <= 21) {
        try w.print("{s}.{s}", .{ s[0..@intCast(n)], s[@intCast(n)..] });
    } else if (-6 < n and n <= 0) {
        try w.writeAll("0.");
        try w.splatByteAll('0', @intCast(-n));
        try w.writeAll(s);
    } else {
        try w.writeByte(s[0]);
        if (k > 1) try w.print(".{s}", .{s[1..]});
        try w.print("e{c}{d}", .{ @as(u8, if (n - 1 < 0) '-' else '+'), @abs(n - 1) });
    }
}

/// A share fraction; see `number`.
pub fn fraction(w: *Writer, x: f64) Writer.Error!void {
    return number(w, x);
}

test "ECMAScript number form: RFC 8785 appendix B vectors" {
    const cases = [_]struct { f64, []const u8 }{
        .{ 0.0, "0" },                                          .{ -0.0, "0" },
        .{ 5e-324, "5e-324" },                                  .{ 1e-7, "1e-7" },
        .{ 0.000001, "0.000001" },                              .{ 2e-3, "0.002" },
        .{ 4.5, "4.5" },                                        .{ 333333333.3333333, "333333333.3333333" },
        .{ 9007199254740992, "9007199254740992" },              .{ 295147905179352830000.0, "295147905179352830000" },
        .{ 1e21, "1e+21" },                                     .{ 1e23, "1e+23" },
        .{ 1.7976931348623157e308, "1.7976931348623157e+308" }, .{ -1.5e-9, "-1.5e-9" },
        .{ 1.0 / 1000001.0, "9.99999000001e-7" },               .{ 0.4, "0.4" },
    };
    for (cases) |cs| {
        var buf: [64]u8 = undefined;
        var w: Writer = .fixed(&buf);
        try number(&w, cs[0]);
        try std.testing.expectEqualStrings(cs[1], w.buffered());
    }
}

test "JCS strings and numbers" {
    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try string(&w, "a\"b\\c\n\x01é€");
    try w.writeByte(' ');
    try fraction(&w, 0.4);
    try w.writeByte(' ');
    try fraction(&w, 1.0 / 3.0);
    try w.writeByte(' ');
    try fraction(&w, 1);
    try w.writeByte(' ');
    try fraction(&w, 0.000001);
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\n\\u0001é€\" 0.4 0.3333333333333333 1 0.000001", w.buffered());
}
