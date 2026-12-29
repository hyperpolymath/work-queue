// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
//! Which lane to start next, from each lane's share and what it has used.
//! Pure: no clock, no I/O, no allocation, no state.
//!
//! The rule: among the lanes that have work and a share above zero, take the
//! one with the smallest `spent / share`. Equal ratios go to the smaller
//! `order`, then to the smaller `id`, so the answer does not depend on the
//! order the lanes are listed in.
//!
//! This is BOINC's idea of a resource-share debt, read from a running total.
//! It is not the queue's own share rule (`shareFirst` in queue.zig), which
//! looks only at what is reserved now and stays a tie-break inside a priority.
//!
//! What it needs from the caller, and cannot check: a lane that is started
//! must have its `spent` go up. A start that records nothing leaves the answer
//! as it was, and the same lane is named again.

const std = @import("std");

pub const Lane = struct {
    id: []const u8,
    /// Weight relative to the other lanes; any unit. 0: never started.
    share: f64,
    /// Used so far, in any unit, the same for every lane.
    spent: f64,
    /// Breaks ties: the smaller goes first.
    order: f64,
    has_work: bool = true,
};

fn eligible(l: Lane) bool {
    return l.has_work and l.share > 0;
}

/// `a` goes before `b`; both eligible. The ratios are compared by
/// cross-multiplying. The product of two f64 values is exact in f128, so no
/// rounding can turn an unequal pair into a tie or the reverse.
fn before(a: Lane, b: Lane) bool {
    const x = @as(f128, a.spent) * @as(f128, b.share);
    const y = @as(f128, b.spent) * @as(f128, a.share);
    if (x != y) return x < y;
    if (a.order != b.order) return a.order < b.order;
    return std.mem.lessThan(u8, a.id, b.id);
}

/// The index of the lane to start next, or null when no lane with a share has
/// work. Numbers must be finite, and `share` and `spent` not negative.
pub fn next(lanes: []const Lane) ?usize {
    var best: ?usize = null;
    for (lanes, 0..) |l, i| {
        if (!eligible(l)) continue;
        if (best == null or before(l, lanes[best.?])) best = i;
    }
    return best;
}

// ------------------------------------------------------------------- tests

const testing = std.testing;

fn lane(id: []const u8, share: f64, spent: f64, order: f64) Lane {
    return .{ .id = id, .share = share, .spent = spent, .order = order };
}

fn expectNext(want: ?[]const u8, lanes: []const Lane) !void {
    const got = if (next(lanes)) |i| lanes[i].id else null;
    if (want) |w| try testing.expectEqualStrings(w, got.?) else try testing.expectEqual(@as(?[]const u8, null), got);
}

test "the lane furthest below its share goes next" {
    // 60/3 = 20, 10/1 = 10: b is further below although it used less share.
    try expectNext("b", &.{ lane("a", 3, 60, 1), lane("b", 1, 10, 2) });
    try expectNext("a", &.{ lane("a", 3, 60, 1), lane("b", 1, 21, 2) });
}

test "zero share is never started" {
    try expectNext("b", &.{ lane("a", 0, 0, 1), lane("b", 1, 1000, 2) });
    try expectNext(null, &.{ lane("a", 0, 0, 1), lane("b", 0, 5, 2) });
    var idle = lane("b", 1, 0, 2);
    idle.has_work = false;
    // Nobody else has work: a zero share still does not run.
    try expectNext(null, &.{ lane("a", 0, 0, 1), idle });
}

test "a lane with no work is passed over" {
    var a = lane("a", 9, 0, 1);
    a.has_work = false;
    try expectNext("b", &.{ a, lane("b", 1, 50, 2) });
    try expectNext(null, &.{a});
    try expectNext(null, &.{});
}

test "nothing used yet: order decides, not share or listing" {
    try expectNext("b", &.{ lane("a", 9, 0, 2), lane("b", 1, 0, 1) });
    try expectNext("b", &.{ lane("b", 1, 0, 1), lane("a", 9, 0, 2) });
}

test "ties: equal ratio goes by order, then id" {
    // 2/1 = 6/3 exactly.
    try expectNext("y", &.{ lane("x", 1, 2, 5), lane("y", 3, 6, 4) });
    try expectNext("x", &.{ lane("y", 3, 6, 5), lane("x", 1, 2, 5) });
    try expectNext("x", &.{ lane("x", 1, 2, 5), lane("y", 3, 6, 5) });
}

test "ratios that round to the same f64 are still told apart" {
    // (n-1)(n+1) = n*n - 1, which as f64 rounds to n*n when n = 2^52. So a is
    // ahead by the last digit only; a tie would go to b by order.
    const n: f64 = 4503599627370496;
    try expectNext("a", &.{ lane("a", n, n - 1, 2), lane("b", n + 1, n, 1) });
}

/// Start `n` lanes one at a time, each start adding its cost to `spent`.
fn run(lanes: []Lane, costs: []const f64, starts: []u32, n: usize) void {
    for (0..n) |_| {
        const i = next(lanes).?;
        lanes[i].spent += costs[i];
        starts[i] += 1;
    }
}

test "a share changed mid-week moves the split from then on" {
    var l = [_]Lane{ lane("a", 1, 0, 1), lane("b", 1, 0, 2) };
    var s = [_]u32{ 0, 0 };
    run(&l, &.{ 1, 1 }, &s, 100);
    try testing.expectEqualSlices(u32, &.{ 50, 50 }, &s);

    // b's share is raised to 3 with the week's spend kept: b is now below
    // (50/3 < 50/1) and runs until it catches up, at 150.
    l[1].share = 3;
    s = .{ 0, 0 };
    run(&l, &.{ 1, 1 }, &s, 100);
    try testing.expectEqualSlices(u32, &.{ 0, 100 }, &s);
    // From there the split is 1 to 3, and a is not left out.
    s = .{ 0, 0 };
    run(&l, &.{ 1, 1 }, &s, 400);
    try testing.expectEqualSlices(u32, &.{ 100, 300 }, &s);

    // Lowered to zero: b stops at once. Restored: it is considered again.
    l[1].share = 0;
    s = .{ 0, 0 };
    run(&l, &.{ 1, 1 }, &s, 40);
    try testing.expectEqualSlices(u32, &.{ 40, 0 }, &s);
    l[1].share = 3;
    // a has 190/1, b has 450/3 = 150.
    try expectNext("b", &l);
}

test "no lane with a share is starved" {
    // Random shares over four orders of magnitude, random cost per lane, some
    // zero shares and idle lanes. From spent = 0 the rule keeps, for every
    // pair of eligible lanes i, j:
    //   spent[i] / share[i] <= spent[j] / share[j] + cost[i] / share[i]
    // so no lane falls more than one start behind.
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const r = prng.random();
    const ids = [_][]const u8{ "a", "b", "c", "d", "e", "f" };
    for (0..300) |_| {
        const n = r.intRangeAtMost(usize, 2, ids.len);
        var l: [ids.len]Lane = undefined;
        var costs: [ids.len]f64 = undefined;
        var starts: [ids.len]u32 = @splat(0);
        for (0..n) |i| {
            const share: f64 = if (r.uintLessThan(u8, 8) == 0) 0 else @floatFromInt(r.intRangeAtMost(u32, 1, 10_000));
            l[i] = lane(ids[i], share, 0, @floatFromInt(r.uintLessThan(u8, 3)));
            l[i].has_work = r.uintLessThan(u8, 8) != 0;
            costs[i] = @floatFromInt(r.intRangeAtMost(u32, 1, 100));
        }
        if (next(l[0..n]) == null) continue;
        for (0..2000) |_| {
            run(l[0..n], costs[0..n], starts[0..n], 1);
            for (l[0..n], 0..) |a, i| for (l[0..n]) |b| {
                if (!eligible(a) or !eligible(b)) continue;
                const lhs = @as(f128, a.spent) * @as(f128, b.share);
                const rhs = @as(f128, b.spent) * @as(f128, a.share) + @as(f128, costs[i]) * @as(f128, b.share);
                try testing.expect(lhs <= rhs);
            };
        }
        for (l[0..n], 0..) |a, i| {
            if (!eligible(a)) try testing.expectEqual(@as(u32, 0), starts[i]);
        }
    }
}

test "from any spend, every lane with a share is started within a bound" {
    // Lane i waits only while the others are chosen, and lane j is chosen
    // only while spent[j] / share[j] <= spent[i] / share[i]. So j takes at most
    //   (spent[i] * share[j] / share[i] - spent[j]) / cost[j] + 1
    // starts before i is started. Run one more than the sum of those.
    var prng = std.Random.DefaultPrng.init(0xb01c);
    const r = prng.random();
    const ids = [_][]const u8{ "a", "b", "c", "d", "e" };
    for (0..500) |_| {
        const n = r.intRangeAtMost(usize, 2, ids.len);
        var l: [ids.len]Lane = undefined;
        var costs: [ids.len]f64 = undefined;
        var share: [ids.len]u64 = undefined;
        var spent: [ids.len]u64 = undefined;
        var cost: [ids.len]u64 = undefined;
        for (0..n) |i| {
            share[i] = r.intRangeAtMost(u64, 1, 50);
            spent[i] = r.intRangeAtMost(u64, 0, 200);
            cost[i] = r.intRangeAtMost(u64, 1, 20);
            costs[i] = @floatFromInt(cost[i]);
        }
        for (0..n) |i| {
            var bound: u64 = 0;
            for (0..n) |j| {
                const reach = spent[i] * share[j] / share[i];
                if (j != i and reach >= spent[j]) bound += (reach - spent[j]) / cost[j] + 1;
            }
            for (0..n) |k| l[k] = lane(ids[k], @floatFromInt(share[k]), @floatFromInt(spent[k]), 0);
            var starts: [ids.len]u32 = @splat(0);
            run(l[0..n], costs[0..n], starts[0..n], bound + 1);
            try testing.expect(starts[i] > 0);
        }
    }
}

test "every lane with a share is started, however small" {
    var l = [_]Lane{ lane("big", 1000, 0, 1), lane("small", 1, 0, 2) };
    var s = [_]u32{ 0, 0 };
    run(&l, &.{ 1, 1 }, &s, 3003);
    try testing.expectEqualSlices(u32, &.{ 3000, 3 }, &s);
}
