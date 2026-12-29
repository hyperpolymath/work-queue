// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
//! Read the board's lanes collection for `q next`: a JSON array of
//! `{"id","name","share","order","spent"}`. Anything else is refused, so a
//! misspelt or missing field cannot quietly change which lane is named.

const std = @import("std");
const balance = @import("balance");

pub const Diagnostic = struct { msg: []const u8 = "" };
pub const Error = error{ BadLanes, OutOfMemory };

fn bad(d: *Diagnostic, msg: []const u8) Error {
    d.msg = msg;
    return error.BadLanes;
}

/// The lanes of `text`, every one with work; the caller marks the idle ones.
pub fn parse(arena: std.mem.Allocator, text: []const u8, d: *Diagnostic) Error![]balance.Lane {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{ .duplicate_field_behavior = .@"error" }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return bad(d, "not JSON, or a key is given twice"),
    };
    if (v != .array) return bad(d, "not a JSON array of lanes");
    const out = try arena.alloc(balance.Lane, v.array.items.len);
    for (v.array.items, out, 0..) |item, *l, n| {
        if (item != .object) return bad(d, "a lane is not an object");
        const o = item.object;
        // Five keys, each of the five present below: so no other key.
        if (o.count() != 5) return bad(d, "a lane needs exactly id, name, share, order and spent");
        const id = try text_(o, "id", d);
        if (id.len == 0) return bad(d, "a lane has an empty id");
        for (id) |ch| if (ch < 0x20 or ch == 0x7f) return bad(d, "a lane id has a control character");
        for (out[0..n]) |p| if (std.mem.eql(u8, p.id, id)) return bad(d, "two lanes have the same id");
        _ = try text_(o, "name", d);
        l.* = .{
            .id = id,
            .share = try number(o, "share", d),
            .spent = try number(o, "spent", d),
            .order = try number(o, "order", d),
        };
        if (l.share < 0) return bad(d, "a share is negative");
        if (l.spent < 0) return bad(d, "a spent is negative");
    }
    return out;
}

fn text_(o: std.json.ObjectMap, key: []const u8, d: *Diagnostic) Error![]const u8 {
    const x = o.get(key) orelse return bad(d, "a lane needs exactly id, name, share, order and spent");
    return if (x == .string) x.string else bad(d, "id and name must be strings");
}

fn number(o: std.json.ObjectMap, key: []const u8, d: *Diagnostic) Error!f64 {
    const x = o.get(key) orelse return bad(d, "a lane needs exactly id, name, share, order and spent");
    const f: f64 = switch (x) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        // An integer too large for i64, or a float too large for f64.
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return bad(d, "share, order and spent must be numbers"),
        else => return bad(d, "share, order and spent must be numbers"),
    };
    if (!std.math.isFinite(f)) return bad(d, "a number is out of range");
    return f;
}

const testing = std.testing;

fn refused(src: []const u8, why: []const u8) !void {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var d: Diagnostic = .{};
    try testing.expectError(error.BadLanes, parse(a.allocator(), src, &d));
    try testing.expect(std.mem.indexOf(u8, d.msg, why) != null);
}

test "lanes are read, integers and decimals alike" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var d: Diagnostic = .{};
    const l = try parse(a.allocator(),
        \\[{"id":"p","name":"Proofs","share":0.5,"order":2,"spent":1e2}]
    , &d);
    try testing.expectEqual(1, l.len);
    try testing.expectEqualStrings("p", l[0].id);
    try testing.expectEqual(0.5, l[0].share);
    try testing.expectEqual(100.0, l[0].spent);
    try testing.expectEqual(2.0, l[0].order);
    try testing.expect(l[0].has_work);
    try testing.expectEqual(0, (try parse(a.allocator(), "[]", &d)).len);
}

test "bad lanes are refused" {
    const ok = "\"id\":\"a\",\"name\":\"A\",\"share\":1,\"order\":1,\"spent\":0";
    try refused("{", "not JSON");
    try refused("{}", "not a JSON array");
    try refused("[1]", "not an object");
    try refused("[{\"id\":\"a\",\"name\":\"A\",\"share\":1,\"order\":1}]", "exactly");
    try refused("[{\"id\":\"a\",\"name\":\"A\",\"share\":1,\"order\":1,\"spnet\":0}]", "exactly");
    try refused("[{" ++ ok ++ ",\"x\":1}]", "exactly");
    try refused("[{" ++ ok ++ ",\"spent\":9}]", "twice");
    try refused("[{" ++ ok ++ "},{" ++ ok ++ "}]", "same id");
    try refused("[{\"id\":\"\",\"name\":\"A\",\"share\":1,\"order\":1,\"spent\":0}]", "empty id");
    try refused("[{\"id\":\"a\\nb\",\"name\":\"A\",\"share\":1,\"order\":1,\"spent\":0}]", "control");
    try refused("[{\"id\":1,\"name\":\"A\",\"share\":1,\"order\":1,\"spent\":0}]", "strings");
    try refused("[{\"id\":\"a\",\"name\":null,\"share\":1,\"order\":1,\"spent\":0}]", "strings");
    try refused("[{\"id\":\"a\",\"name\":\"A\",\"share\":\"1\",\"order\":1,\"spent\":0}]", "numbers");
    try refused("[{\"id\":\"a\",\"name\":\"A\",\"share\":-1,\"order\":1,\"spent\":0}]", "negative");
    try refused("[{\"id\":\"a\",\"name\":\"A\",\"share\":1,\"order\":1,\"spent\":-1}]", "negative");
    try refused("[{\"id\":\"a\",\"name\":\"A\",\"share\":1e999,\"order\":1,\"spent\":0}]", "range");
}
