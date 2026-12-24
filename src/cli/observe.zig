// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
//! What one read-only observation of an agent session says about the job that
//! session owns. Pure: text in, decision out; no clock, no store.
//!
//! The input is thread-steward's shared schema in its implemented wire form,
//! `thread-steward-flat/1` (hyperpolymath/thread-steward: the record is
//! `Session` in affinescript/schema.affine, the reader affinescript/flat.affine,
//! the writer scripts/adapters/claude-code/session-to-flat.sh). This file reads
//! that form; it defines no schema of its own. A field this file does not need
//! is ignored, so the schema can grow without breaking q.
//!
//! The decision adds no state transition: it is Beat, Checkpoint or nothing,
//! and the caller still puts the event through the core's guards.

const std = @import("std");
const core = @import("queue");

/// `RunState` of the shared schema, same names.
pub const RunState = enum {
    Working,
    Idle,
    Blocked,
    ReviewReady,
    Completed,
    Failed,
};

pub const Observation = struct {
    /// Opaque session id; the adapter hashes the platform's own id.
    id: []const u8,
    state: RunState,
    /// Null when the adapter could not tell. Never guessed.
    idle_minutes: ?u32,
    unpushed: ?bool,
};

pub const Diagnostic = struct { msg: []const u8 = "" };

const format_line = "thread-steward-flat/1";
const keys = [_][]const u8{ "format", "id", "window", "used", "state", "idle_minutes", "unpushed", "focus_hint" };

/// Stricter than the schema's own reader, because here a wrong answer writes an
/// event. Refused as well: an unknown `state` or `unpushed`, a non-numeric
/// `idle_minutes`, an empty `id`, a key given twice, and a missing optional
/// line. The adapter always writes every line, empty when it does not know, and
/// `focus_hint` last, so a missing one means the snapshot was cut short.
pub fn parse(text: []const u8, d: *Diagnostic) error{BadSnapshot}!Observation {
    var got: [keys.len]?[]const u8 = @splat(null);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        for (keys, 0..) |k, i| if (std.mem.eql(u8, line[0..eq], k)) {
            if (got[i] != null) return bad(d, "a key is given twice");
            got[i] = line[eq + 1 ..];
        };
    }
    const f = struct {
        fn get(g: []const ?[]const u8, comptime k: []const u8) []const u8 {
            inline for (keys, 0..) |x, i| if (comptime std.mem.eql(u8, x, k)) return g[i] orelse "";
            comptime unreachable;
        }
    };
    if (!std.mem.eql(u8, f.get(&got, "format"), format_line)) return bad(d, "the first field must be format=" ++ format_line);
    const id = f.get(&got, "id");
    if (id.len == 0) return bad(d, "missing id");
    // The schema's reader requires both; a snapshot without them is not one.
    _ = number(f.get(&got, "window")) orelse return bad(d, "missing or non-numeric window");
    _ = number(f.get(&got, "used")) orelse return bad(d, "missing or non-numeric used");
    const state = std.meta.stringToEnum(RunState, f.get(&got, "state")) orelse return bad(d, "missing or unknown state");
    if (got[keys.len - 1] == null) return bad(d, "no focus_hint line: the snapshot is cut short");
    if (got[keys.len - 2] == null or got[keys.len - 3] == null) return bad(d, "no idle_minutes or unpushed line");
    const idle = f.get(&got, "idle_minutes");
    const unp = f.get(&got, "unpushed");
    return .{
        .id = id,
        .state = state,
        .idle_minutes = if (idle.len == 0) null else number(idle) orelse return bad(d, "non-numeric idle_minutes"),
        .unpushed = if (unp.len == 0) null else if (std.mem.eql(u8, unp, "true")) true else if (std.mem.eql(u8, unp, "false")) false else return bad(d, "unpushed is true, false or empty"),
    };
}

fn bad(d: *Diagnostic, msg: []const u8) error{BadSnapshot} {
    d.msg = msg;
    return error.BadSnapshot;
}

/// Digits only: no sign, no `_` separators (std.fmt.parseInt takes both).
fn number(s: []const u8) ?u32 {
    if (s.len == 0) return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

pub const Decision = union(enum) {
    /// The session is alive: extend the lease.
    beat,
    /// The session ended: hand the job to the owner for accept or reject.
    checkpoint,
    /// Nothing to record, and why.
    nothing: []const u8,
    /// Nothing to record, but the owner must look (exit 4), and why.
    attention: []const u8,
    /// The observation and the queue disagree, or the evidence is not enough.
    refuse: []const u8,
};

/// Total over every job state and session state: both switches are exhaustive,
/// so a state added to either side does not compile until it is decided here.
pub fn decide(st: core.St, lease_ttl_s: i64, o: Observation) Decision {
    if (st == .completed or st == .dropped) return .{ .nothing = "the job is finished" };
    const ended = o.state == .Completed or o.state == .Failed;
    // A checkpoint claims the work can be recovered; unpushed work in a
    // container that is reclaimed cannot be. Said whatever the job state, so a
    // round that comes after the lease ended does not hide it.
    if (ended and o.unpushed == true) return .{ .refuse = "the session ended with unpushed work: push it before the job is checkpointed or accepted" };
    switch (st) {
        .running => {},
        .completed, .dropped => unreachable,
        .queued, .ready, .admitted, .checkpoint, .held => return switch (o.state) {
            .Working, .Blocked => .{ .refuse = "the session is working but this job holds no lease" },
            .Failed => .{ .attention = "the session failed, and this job is not running" },
            .Idle, .ReviewReady, .Completed => .{ .nothing = "neither the job nor the session is running" },
        },
    }
    switch (o.state) {
        .Working, .Blocked => {
            const idle = o.idle_minutes orelse return .{ .refuse = "the snapshot does not say when the session was last active, so it cannot extend a lease" };
            // A session that is "working" but silent for a whole lease is what
            // leases exist to catch.
            if (@as(i64, idle) * 60 >= lease_ttl_s) return .{ .refuse = "the session's last activity is older than the lease TTL, so it cannot extend the lease" };
            return .beat;
        },
        .Idle => return .{ .nothing = "the session is idle, so the lease is not extended" },
        // Not an end: a session waiting on CI or a review says this after every
        // turn and then goes back to work, and each reject counts to the limit.
        .ReviewReady => return .{ .nothing = "the session is ready for review, so the lease is not extended; q checkpoint it if you agree it is done" },
        .Completed, .Failed => return .checkpoint,
    }
}

// ------------------------------------------------------------------ tests

const t = std.testing;

const sample =
    \\format=thread-steward-flat/1
    \\id=118c015b2568
    \\class=Upkeep
    \\window=523162
    \\used=477512
    \\threshold=490162
    \\state=Working
    \\idle_minutes=7
    \\unpushed=false
    \\focus_hint=
    \\
;

fn swap(comptime from: []const u8, comptime to: []const u8) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(20_000);
        const at = std.mem.indexOf(u8, sample, from).?;
        break :blk sample[0..at] ++ to ++ sample[at + from.len ..];
    };
}

test "a full snapshot parses, unknown keys are ignored" {
    var d: Diagnostic = .{};
    const o = try parse(sample, &d);
    try t.expectEqualStrings("118c015b2568", o.id);
    try t.expectEqual(RunState.Working, o.state);
    try t.expectEqual(@as(?u32, 7), o.idle_minutes);
    try t.expectEqual(@as(?bool, false), o.unpushed);
}

test "an empty optional field is unknown, not zero or false" {
    var d: Diagnostic = .{};
    const o = try parse(swap("idle_minutes=7\nunpushed=false\n", "idle_minutes=\nunpushed=\n"), &d);
    try t.expectEqual(@as(?u32, null), o.idle_minutes);
    try t.expectEqual(@as(?bool, null), o.unpushed);
}

test "a snapshot that is not one is refused" {
    var d: Diagnostic = .{};
    inline for (.{
        "",
        "{\"ccr\":{}}",
        swap("flat/1", "flat/2"),
        swap("id=118c015b2568", "id="),
        swap("window=523162", "window=null"),
        swap("used=477512", "used="),
        swap("state=Working", "state=working"),
        swap("state=Working", "state="),
        swap("state=Working", "state=Working\nstate=Completed"),
        swap("idle_minutes=7", "idle_minutes=-7"),
        swap("idle_minutes=7", "idle_minutes=1_0"),
        swap("idle_minutes=7", "idle_minutes=99999999999"),
        swap("unpushed=false", "unpushed=no"),
        swap("idle_minutes=7\n", ""),
        swap("unpushed=false\n", ""),
        swap("focus_hint=\n", ""),
        sample[0 .. std.mem.indexOf(u8, sample, "=7\n").? + 1],
    }) |s| {
        d = .{};
        try t.expectError(error.BadSnapshot, parse(s, &d));
        try t.expect(d.msg.len > 0);
    }
}

// The whole decision table: every job state against every session state, idle
// time and unpushed value, checked against the rules stated independently.
test "decision table, exhaustively" {
    const ttl = 15 * 60;
    const idles = [_]?u32{ null, 0, 14, 15, 16, std.math.maxInt(u32) };
    const unps = [_]?bool{ null, false, true };
    var beats: usize = 0;
    var checkpoints: usize = 0;
    for (std.enums.values(core.St)) |st| for (std.enums.values(RunState)) |rs| for (idles) |idle| for (unps) |unp| {
        const got = decide(st, ttl, .{ .id = "x", .state = rs, .idle_minutes = idle, .unpushed = unp });
        const active = rs == .Working or rs == .Blocked;
        const ended = rs == .Completed or rs == .Failed;
        try t.expect(!(active and ended));
        // An event is only ever decided for a running job, and only from evidence.
        const want_beat = st == .running and active and idle != null and idle.? < 15;
        const want_ckpt = st == .running and ended and unp != true;
        try t.expectEqual(want_beat, got == .beat);
        try t.expectEqual(want_ckpt, got == .checkpoint);
        const finished = st == .completed or st == .dropped;
        // Off-lease work, a failure and unpushed work are reported unless the job is finished.
        if (finished) try t.expect(got == .nothing);
        if (!finished and ended and unp == true) try t.expect(got == .refuse);
        if (!finished and active and st != .running) try t.expect(got == .refuse);
        try t.expectEqual(!finished and st != .running and rs == .Failed and unp != true, got == .attention);
        if (st == .running and (rs == .Idle or rs == .ReviewReady)) try t.expect(got == .nothing);
        beats += @intFromBool(want_beat);
        checkpoints += @intFromBool(want_ckpt);
    };
    try t.expectEqual(@as(usize, 2 * 2 * 3), beats); // the table reaches both events
    try t.expectEqual(@as(usize, 2 * 6 * 2), checkpoints);
}
