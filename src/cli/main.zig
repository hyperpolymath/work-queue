// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
//! `q`: the imperative shell around the work-queue core.
//!
//! Store ($WQ_HOME, default $XDG_STATE_HOME/work-queue):
//!   events.jsonl        append-only event log, I-JSON in JCS form, one per line
//!   jobs/<id>/<rev>.toml  immutable job revisions
//!   host/<rev>.toml       immutable host revisions
//! Every write holds an exclusive flock on events.jsonl for read, check and
//! append. Exit codes: 0 done, 3 refused (guard named on stderr), 2 usage,
//! 1 internal error (including a log that does not replay).
//!
//! WQ_NOW (RFC 3339, UTC) overrides the clock, for tests.

const std = @import("std");
const core = @import("queue");
const toml = @import("toml.zig");
const time = @import("time.zig");
const jcs = @import("jcs.zig");
const ledger = @import("ledger.zig");
const launch = @import("launch");
const html = @import("html");
const observe = @import("observe.zig");
const balance = @import("balance");
const lanes = @import("lanes.zig");

const Io = std.Io;
const Writer = Io.Writer;
const Ledger = ledger.Ledger;
const Kind = ledger.Kind;
const Event = ledger.Event;

const Exit = enum(u8) { done = 0, internal = 1, usage = 2, refused = 3, attention = 4 };

const Fail = error{ Usage, Refused, Internal, Attention };

const Ctx = struct {
    io: Io,
    arena: std.mem.Allocator,
    home: []const u8,
    now: i64,
    out: *Writer,
    err: *Writer,
    /// The words of the last refusal, for callers that report it themselves.
    last_refusal: []const u8 = "",
    /// True when WQ_NOW pinned the clock (tests): `board --html --watch` then
    /// re-renders on log changes only, never on elapsed time.
    clock_fixed: bool = false,

    fn path(c: *Ctx, parts: []const []const u8) ![]const u8 {
        var all: std.ArrayList([]const u8) = .empty;
        try all.append(c.arena, c.home);
        try all.appendSlice(c.arena, parts);
        return std.fs.path.join(c.arena, all.items);
    }

    fn usage(c: *Ctx, comptime fmt: []const u8, args: anytype) Fail {
        c.err.print("q: " ++ fmt ++ "\n", args) catch {};
        return error.Usage;
    }

    fn refuse(c: *Ctx, comptime fmt: []const u8, args: anytype) Fail {
        c.last_refusal = std.fmt.allocPrint(c.arena, fmt, args) catch "";
        c.err.print("q: refused: " ++ fmt ++ "\n", args) catch {};
        return error.Refused;
    }

    fn internal(c: *Ctx, comptime fmt: []const u8, args: anytype) Fail {
        c.err.print("q: internal error: " ++ fmt ++ "\n", args) catch {};
        return error.Internal;
    }
};

// ------------------------------------------------------------- records I/O

fn readFile(c: *Ctx, p: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(c.io, p, c.arena, .limited(1 << 20));
}

fn parseToml(c: *Ctx, what: []const u8, src: []const u8) Fail!toml.Table {
    var d: toml.Diagnostic = .{};
    return toml.parse(c.arena, src, &d) catch |e| switch (e) {
        error.OutOfMemory => c.internal("out of memory", .{}),
        else => c.usage("{s}: line {d}: {s}", .{ what, d.line, d.msg }),
    };
}

fn jobFromSource(c: *Ctx, what: []const u8, src: []const u8, rev: u32) Fail!ledger.JobRev {
    const t = try parseToml(c, what, src);
    var p: ledger.Problem = .{};
    return ledger.parseJob(c.arena, t, rev, &p) catch |e| switch (e) {
        error.OutOfMemory => c.internal("out of memory", .{}),
        error.BadRecord => c.usage("{s}: bad or unknown key: {s}", .{ what, p.msg }),
    };
}

fn hostFromSource(c: *Ctx, what: []const u8, src: []const u8, rev: u32) Fail!ledger.Host {
    const t = try parseToml(c, what, src);
    var p: ledger.Problem = .{};
    return ledger.parseHost(c.arena, t, rev, &p) catch |e| switch (e) {
        error.OutOfMemory => c.internal("out of memory", .{}),
        error.BadRecord => c.usage("{s}: bad, missing or unknown key: {s}", .{ what, p.msg }),
    };
}

fn revName(c: *Ctx, rev: u32) ![]const u8 {
    return std.fmt.allocPrint(c.arena, "{d}.toml", .{rev});
}

/// Make a directory's entries durable (fsync on the directory itself), so a
/// file the log is about to name survives a crash with its name.
fn syncDir(c: *Ctx, path: []const u8) Fail!void {
    var d = Io.Dir.cwd().openDir(c.io, path, .{ .iterate = true }) catch |e|
        return c.internal("cannot open {s} to sync it: {t}", .{ path, e });
    defer d.close(c.io);
    std.posix.fdatasync(d.handle) catch |e| return c.internal("cannot sync directory {s}: {t}", .{ path, e });
}

/// Write an immutable revision. The bytes go to a staging file in the same
/// directory, are synced, and are then installed with a hard link, which
/// never replaces an existing file; the directories are synced before the
/// caller appends the event that names the revision. If a failed append left
/// the same bytes at the final path, that is the same revision; different
/// bytes are not. Writers hold the log's exclusive flock, so the staging
/// name cannot collide.
fn writeRevision(c: *Ctx, parts: []const []const u8, name: []const u8, bytes: []const u8) Fail!void {
    const cwd = Io.Dir.cwd();
    const dir = c.path(parts) catch return c.internal("out of memory", .{});
    cwd.createDirPath(c.io, dir) catch |e| return c.internal("cannot create {s}: {t}", .{ dir, e });
    const p = std.fs.path.join(c.arena, &.{ dir, name }) catch return c.internal("out of memory", .{});
    const tmp = std.fmt.allocPrint(c.arena, "{s}/.{s}.staging", .{ dir, name }) catch return c.internal("out of memory", .{});
    if (readFile(c, p)) |old| {
        if (!std.mem.eql(u8, old, bytes)) return c.internal("{s} exists with other content; revisions are immutable", .{p});
    } else |e| switch (e) {
        error.FileNotFound => {
            const f = cwd.createFile(c.io, tmp, .{}) catch |e2| return c.internal("cannot create {s}: {t}", .{ tmp, e2 });
            const ok = blk: {
                f.writeStreamingAll(c.io, bytes) catch break :blk false;
                f.sync(c.io) catch break :blk false;
                break :blk true;
            };
            f.close(c.io);
            if (!ok) {
                cwd.deleteFile(c.io, tmp) catch {};
                return c.internal("cannot write and sync {s}", .{tmp});
            }
            cwd.hardLink(tmp, cwd, p, c.io, .{}) catch |e2| {
                cwd.deleteFile(c.io, tmp) catch {};
                return c.internal("cannot install {s}: {t}", .{ p, e2 });
            };
            cwd.deleteFile(c.io, tmp) catch {};
        },
        else => return c.internal("cannot read {s}: {t}", .{ p, e }),
    }
    // The revision's directory, and each ancestor up to $WQ_HOME, which
    // createDirPath may have just made.
    var depth = parts.len;
    while (true) : (depth -= 1) {
        try syncDir(c, c.path(parts[0..depth]) catch return c.internal("out of memory", .{}));
        if (depth == 0) break;
    }
}

// ----------------------------------------------------------------- events

fn eventLine(c: *Ctx, ev: Event) ![]const u8 {
    var aw: Writer.Allocating = .init(c.arena);
    const w = &aw.writer;
    // JCS: members in sorted key order: action, at, job, rev, seq, worker.
    try w.writeAll("{\"action\":");
    try jcs.string(w, @tagName(ev.kind));
    try w.writeAll(",\"at\":");
    try jcs.string(w, &time.format(ev.at));
    if (!ev.kind.isHostEvent()) {
        try w.writeAll(",\"job\":");
        try jcs.string(w, ev.job);
    }
    if (ev.kind != .host_hold and ev.kind != .host_release) {
        try w.writeAll(",\"rev\":");
        try jcs.int(w, ev.rev);
    }
    try w.writeAll(",\"seq\":");
    try jcs.int(w, @intCast(ev.seq));
    if (ev.kind == .start) {
        try w.writeAll(",\"worker\":");
        try jcs.string(w, ev.worker);
    }
    try w.writeAll("}\n");
    return aw.written();
}

fn parseEvent(c: *Ctx, line: []const u8, n: usize) Fail!Event {
    const v = std.json.parseFromSliceLeaky(std.json.Value, c.arena, line, .{}) catch
        return c.internal("events.jsonl line {d} is not JSON", .{n});
    if (v != .object) return c.internal("events.jsonl line {d} is not an object", .{n});
    const o = v.object;
    const s = struct {
        fn get(m: std.json.ObjectMap, k: []const u8) ?[]const u8 {
            const x = m.get(k) orelse return null;
            return if (x == .string) x.string else null;
        }
        fn int(m: std.json.ObjectMap, k: []const u8) ?i64 {
            const x = m.get(k) orelse return null;
            return if (x == .integer) x.integer else null;
        }
    };
    const kind = std.meta.stringToEnum(Kind, s.get(o, "action") orelse "") orelse
        return c.internal("events.jsonl line {d}: unknown action", .{n});
    const at = time.parse(s.get(o, "at") orelse "") catch return c.internal("events.jsonl line {d}: bad at", .{n});
    const seq = s.int(o, "seq") orelse return c.internal("events.jsonl line {d}: no seq", .{n});
    const rev = s.int(o, "rev") orelse 0;
    if (seq < 1 or rev < 0 or rev > std.math.maxInt(u32)) return c.internal("events.jsonl line {d}: bad seq or rev", .{n});
    return .{
        .kind = kind,
        .at = at,
        .seq = @intCast(seq),
        .job = s.get(o, "job") orelse "",
        .rev = @intCast(rev),
        .worker = s.get(o, "worker") orelse "",
    };
}

/// Fold the whole log. Any event a guard refuses means the log is corrupt.
fn replay(c: *Ctx, l: *Ledger, log: []const u8) Fail!void {
    var it = std.mem.splitScalar(u8, log, '\n');
    var n: usize = 0;
    while (it.next()) |line| {
        n += 1;
        if (line.len == 0) {
            if (it.peek() == null) break;
            return c.internal("events.jsonl line {d} is empty", .{n});
        }
        const ev = try parseEvent(c, line, n);
        var hr: ?ledger.Host = null;
        var jr: ?ledger.JobRev = null;
        switch (ev.kind) {
            .host_amend => {
                const p = c.path(&.{ "host", revName(c, ev.rev) catch unreachable }) catch unreachable;
                const src = readFile(c, p) catch |e| return c.internal("cannot read {s}: {t}", .{ p, e });
                hr = hostFromSource(c, p, src, ev.rev) catch return c.internal("{s} no longer parses", .{p});
            },
            .add, .amend => {
                if (!ledger.validId(ev.job)) return c.internal("events.jsonl line {d}: bad job id", .{n});
                const p = c.path(&.{ "jobs", ev.job, revName(c, ev.rev) catch unreachable }) catch unreachable;
                const src = readFile(c, p) catch |e| return c.internal("cannot read {s}: {t}", .{ p, e });
                jr = jobFromSource(c, p, src, ev.rev) catch return c.internal("{s} no longer parses", .{p});
            },
            else => {},
        }
        const r = l.apply(ev, hr, jr) catch return c.internal("out of memory", .{});
        if (r) |why| return c.internal("events.jsonl line {d} (seq {d}, {t}) does not replay: {s}", .{ n, ev.seq, ev.kind, why.words });
    }
}

const Session = struct {
    file: ?Io.File,
    len: u64,
    l: Ledger,
};

fn open(c: *Ctx, write: bool) Fail!Session {
    const p = c.path(&.{"events.jsonl"}) catch return c.internal("out of memory", .{});
    const cwd = Io.Dir.cwd();
    var f: Io.File = undefined;
    if (write) {
        cwd.createDirPath(c.io, c.home) catch |e| return c.internal("cannot create {s}: {t}", .{ c.home, e });
        f = cwd.createFile(c.io, p, .{ .read = true, .truncate = false, .lock = .exclusive }) catch |e|
            return c.internal("cannot open {s}: {t}", .{ p, e });
    } else {
        f = cwd.openFile(c.io, p, .{ .lock = .shared }) catch |e| switch (e) {
            error.FileNotFound => return .{ .file = null, .len = 0, .l = .{ .arena = c.arena } },
            else => return c.internal("cannot open {s}: {t}", .{ p, e }),
        };
    }
    const len = f.length(c.io) catch |e| return c.internal("cannot stat {s}: {t}", .{ p, e });
    const buf = c.arena.alloc(u8, len) catch return c.internal("out of memory", .{});
    const got = f.readPositionalAll(c.io, buf, 0) catch |e| return c.internal("cannot read {s}: {t}", .{ p, e });
    if (got != len) return c.internal("short read of {s}", .{p});
    if (len > 0 and buf[len - 1] != '\n') return c.internal("{s} does not end in a newline (a torn append?)", .{p});
    // A log just created: make its name durable before anything is appended.
    if (write and len == 0) {
        try syncDir(c, c.home);
        if (std.fs.path.dirname(c.home)) |up| try syncDir(c, up);
    }
    var s = Session{ .file = f, .len = len, .l = .{ .arena = c.arena } };
    try replay(c, &s.l, buf);
    return s;
}

fn close(c: *Ctx, s: *Session) void {
    if (s.file) |f| f.close(c.io); // closing releases the flock
}

/// Check an event against the ledger, then append it. Refusals exit 3.
fn commit(c: *Ctx, s: *Session, ev0: Event, hr: ?ledger.Host, jr: ?ledger.JobRev) Fail!void {
    var ev = ev0;
    ev.seq = s.l.seq + 1;
    ev.at = c.now;
    const r = s.l.apply(ev, hr, jr) catch return c.internal("out of memory", .{});
    if (r) |why| return c.refuse("{s}", .{why.words});
    const line = eventLine(c, ev) catch return c.internal("out of memory", .{});
    const f = s.file.?;
    const ok = blk: {
        f.writePositionalAll(c.io, line, s.len) catch break :blk false;
        f.sync(c.io) catch break :blk false;
        break :blk true;
    };
    if (!ok) {
        // A partial line would make the log unreadable for every later
        // command. Still under the exclusive lock: cut it back to the last
        // committed event.
        f.setLength(c.io, s.len) catch return c.internal("append failed and events.jsonl could not be cut back; truncate it to {d} bytes to repair it", .{s.len});
        f.sync(c.io) catch return c.internal("append failed and the cut-back of events.jsonl did not sync; check it ends at {d} bytes", .{s.len});
        return c.internal("cannot append to events.jsonl; the log is unchanged", .{});
    }
    s.len += line.len;
    c.out.print("{d} {t}{s}{s}\n", .{ ev.seq, ev.kind, if (ev.job.len > 0) " " else "", ev.job }) catch {};
}

/// Append one lease_lapse for every running job whose lease has expired.
fn tick(c: *Ctx, s: *Session) Fail!void {
    for (s.l.jobs.items, 0..) |j, i| {
        if (j.st == .running and c.now >= s.l.lease_until.items[i]) {
            try commit(c, s, .{ .kind = .lease_lapse, .at = c.now, .seq = 0, .job = s.l.ids.items[i], .rev = s.l.revs.items[i].rev }, null, null);
        }
    }
}

// ------------------------------------------------------------------ board

fn reasonWords(r: core.Reason) []const u8 {
    return switch (r) {
        .none => "none",
        .no_record => "no record",
        .gate => "gate",
        .awaiting_start => "awaiting start",
        .validating => "validating",
        .lease_expired => "lease expired",
        .held_by_owner => "held by owner",
        .preempted => "preempted",
        .reject_limit => "reject limit",
    };
}

fn workerName(c: *Ctx, w: u32) []const u8 {
    return std.fmt.allocPrint(c.arena, "w{d}", .{w + 1}) catch "w?";
}

/// Rule R2: every job says why it waits, who holds it, or how it is going.
fn statusLine(c: *Ctx, l: *const Ledger, i: usize) ![]const u8 {
    const j = l.jobs.items[i];
    const r = l.revs.items[i];
    const a = c.arena;
    return switch (j.st) {
        .queued => if (r.missing) |m|
            std.fmt.allocPrint(a, "Waiting: admission record incomplete: {s}", .{m})
        else
            a.dupe(u8, "Waiting: admission record complete; q record makes it ready"),
        .ready => switch (core.transition(l.view(), l.decl.items, l.host.?.params, .{ .tag = .admit, .job = @intCast(i) })) {
            .refused => |g| std.fmt.allocPrint(a, "Waiting: {s}", .{g.words()}),
            .ok => a.dupe(u8, "Waiting: the gate is open; q admit admits it"),
        },
        .admitted => a.dupe(u8, "Waiting: admitted, awaiting start on a worker"),
        .running => blk: {
            const left = l.lease_until.items[i] - c.now;
            break :blk if (left > 0)
                std.fmt.allocPrint(a, "Progress: running on {s}, lease {d}m left", .{ workerName(c, j.lease), @divFloor(left + 59, 60) })
            else
                std.fmt.allocPrint(a, "Progress: running on {s}, lease expired; the next q tick lapses it", .{workerName(c, j.lease)});
        },
        .checkpoint => a.dupe(u8, "Waiting: checkpoint taken, awaiting q accept or q reject"),
        .held => switch (j.reason) {
            .lease_expired => a.dupe(u8, "Held by: lease expired; q release returns it to the gate"),
            .reject_limit => a.dupe(u8, "Held by: reject limit; needs an owner edit"),
            else => a.dupe(u8, "Held by: owner; q release returns it to the gate"),
        },
        .completed => a.dupe(u8, "Progress: completed"),
        .dropped => a.dupe(u8, "Progress: dropped"),
    };
}

fn boardJson(c: *Ctx, l: *const Ledger, w: *Writer) !void {
    const h = l.host.?;
    const v = l.view();
    const reserved = core.reserved(v);
    var wsum: u64 = 0;
    for (h.params.weights) |x| wsum += x;
    try w.writeAll("{\"categories\":[");
    for (h.cats, 0..) |name, ci| {
        if (ci > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try jcs.string(w, name);
        try w.writeAll(",\"share_target\":");
        try jcs.fraction(w, @as(f64, @floatFromInt(h.params.weights[ci])) / @as(f64, @floatFromInt(wsum)));
        try w.writeAll(",\"share_used\":");
        const u = core.used(v, l.decl.items, @intCast(ci));
        try jcs.fraction(w, if (reserved == 0) 0 else @as(f64, @floatFromInt(u)) / @as(f64, @floatFromInt(reserved)));
        try w.writeByte('}');
    }
    try w.writeAll("],\"generated_at\":");
    try jcs.string(w, &time.format(c.now));
    try w.print(",\"host\":{{\"cap\":{d},\"heavy_running\":{d},\"hold\":{},\"reserved\":{d},\"slots\":{d},\"workers\":{d}}}", .{
        h.params.cap, core.heavyRunning(v, l.decl.items), l.host_hold, reserved, h.params.slots, h.params.workers,
    });
    try w.writeAll(",\"jobs\":[");
    const order = try c.arena.alloc(usize, l.ids.items.len);
    for (order, 0..) |*o, i| o.* = i;
    std.mem.sort(usize, order, l, struct {
        fn lt(ll: *const Ledger, x: usize, y: usize) bool {
            return std.mem.lessThan(u8, ll.ids.items[x], ll.ids.items[y]);
        }
    }.lt);
    for (order, 0..) |i, n| {
        const j = l.jobs.items[i];
        const r = l.revs.items[i];
        if (n > 0) try w.writeByte(',');
        try w.writeAll("{\"category\":");
        try jcs.string(w, r.category);
        try w.writeAll(",\"id\":");
        try jcs.string(w, r.id);
        try w.writeAll(",\"lease\":");
        if (j.st == .running) {
            try w.writeAll("{\"expires_at\":");
            try jcs.string(w, &time.format(l.lease_until.items[i]));
            try w.writeAll(",\"worker\":");
            try jcs.string(w, workerName(c, j.lease));
            try w.writeByte('}');
        } else try w.writeAll("null");
        try w.writeAll(",\"line\":");
        try jcs.string(w, try statusLine(c, l, i));
        try w.print(",\"measured\":{},\"owner\":", .{j.measured});
        try jcs.string(w, r.owner);
        try w.print(",\"priority\":{d},\"reason\":", .{r.priority});
        try jcs.string(w, reasonWords(j.reason));
        try w.print(",\"rejects\":{d},\"res\":{d},\"state\":", .{ j.rejects, j.res });
        try jcs.string(w, @tagName(j.st));
        try w.writeAll(",\"title\":");
        try jcs.string(w, r.title);
        try w.writeByte('}');
    }
    try w.writeAll("],\"schema\":\"work-queue/board/v1\"}\n");
}

fn boardText(c: *Ctx, l: *const Ledger, w: *Writer) !void {
    const h = l.host.?;
    try w.print("host rev {d}: reserved {d}/{d} GiB, heavy {d}/{d}, workers {d}{s}\n", .{
        h.rev,                                  core.reserved(l.view()), h.params.cap, core.heavyRunning(l.view(), l.decl.items), h.params.slots, h.params.workers,
        if (l.host_hold) ", HOST HELD" else "",
    });
    for (l.ids.items, 0..) |id, i| try w.print("{s}  {t}  {s}\n", .{ id, l.jobs.items[i].st, try statusLine(c, l, i) });
}

// -------------------------------------------------------------------- run
//
// `q run` adds no state transition. It composes `start`, `beat`, `checkpoint`
// and (through every mutating verb's tick) `lease_lapse`, each applied by
// `commit` through the core's guards. The log lock is held only for one
// read-check-append at a time, never while the job runs.

const plan = launch.plan;
const sup = launch.supervisor;

const RunOpts = struct {
    id: []const u8,
    worker: []const u8,
    limiter: plan.Limiter = .systemd,
    dry: bool = false,
    grace_s: i64 = 30,
};

fn parseRun(c: *Ctx, rest: []const []const u8) Fail!RunOpts {
    const u = "run <id> --worker <wN> [--limiter systemd|none] [--grace <dur>] [--dry-run]";
    if (rest.len == 0) return c.usage("{s}", .{u});
    var o = RunOpts{ .id = rest[0], .worker = "" };
    var i: usize = 1;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--dry-run")) {
            o.dry = true;
        } else if (i + 1 < rest.len and std.mem.eql(u8, a, "--worker")) {
            i += 1;
            o.worker = rest[i];
        } else if (i + 1 < rest.len and std.mem.eql(u8, a, "--limiter")) {
            i += 1;
            o.limiter = std.meta.stringToEnum(plan.Limiter, rest[i]) orelse return c.usage("--limiter is systemd or none", .{});
        } else if (i + 1 < rest.len and std.mem.eql(u8, a, "--grace")) {
            i += 1;
            o.grace_s = time.parseDuration(rest[i]) catch return c.usage("--grace is a duration like 30s or 2m", .{});
        } else return c.usage("{s}", .{u});
    }
    if (o.worker.len == 0) return c.usage("{s}", .{u});
    return o;
}

fn specOf(l: *const Ledger, i: u32) plan.Spec {
    const r = l.revs.items[i];
    return .{
        .id = r.id,
        .command = r.command,
        .cwd = r.cwd,
        .ram_mib = plan.ramMib(r.ram_gib),
        .cpu_pct = if (r.cpu) |x| plan.cpuPercent(x) else null,
    };
}

/// Why the job cannot be running on this lease any more, in words.
fn lostWords(c: *Ctx, l: *const Ledger, i: u32) []const u8 {
    const j = l.jobs.items[i];
    const w: []const u8 = switch (j.st) {
        .ready => if (j.reason == .preempted) "preempted" else "released to ready",
        .held => switch (j.reason) {
            .lease_expired => "lease expired",
            .held_by_owner => "held by owner",
            else => "held",
        },
        .running => "the lease was taken over by another start",
        .checkpoint => "checkpointed elsewhere",
        else => @tagName(j.st),
    };
    return c.arena.dupe(u8, w) catch w;
}

const RunEnv = struct {
    io: Io,
    mono0: i64,
    base: i64, // c.now when q run began (WQ_NOW or the clock)

    fn mono(e: *const RunEnv) i64 {
        return Io.Timestamp.now(e.io, .awake).toMilliseconds();
    }
    pub fn nowMs(e: *RunEnv) u64 {
        return @intCast(@max(0, e.mono() - e.mono0));
    }
    pub fn sleepMs(e: *RunEnv, ms: u64) void {
        e.io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
    }
    pub fn interrupted(_: *RunEnv) bool {
        return launch.proc.interrupted();
    }
    fn secs(e: *const RunEnv) i64 {
        return e.base + @divFloor(e.mono() - e.mono0, 1000);
    }
};

/// The supervisor's view of the queue: one short locked section per call.
const RunStore = struct {
    c: *Ctx,
    env: *RunEnv,
    id: []const u8,
    my_seq: u64,
    store_failed: bool = false,

    fn mine(s: *const RunStore, l: *const Ledger) ?u32 {
        const i = l.find(s.id) orelse return null;
        return if (l.jobs.items[i].st == .running and l.lease_seq.items[i] == s.my_seq) i else null;
    }

    fn lostInternal(s: *RunStore) sup.Lease {
        s.store_failed = true;
        return .{ .lost = "q cannot read or replay the store (internal error)" };
    }

    pub fn observe(s: *RunStore) sup.Lease {
        var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer ar.deinit();
        var cc = s.c.*;
        cc.arena = ar.allocator();
        cc.now = s.env.secs();
        var rd = open(&cc, false) catch return s.lostInternal();
        const i = s.mine(&rd.l);
        const expired = if (i) |k| cc.now >= rd.l.lease_until.items[k] else false;
        const words: []const u8 = if (i == null)
            (if (rd.l.find(s.id)) |k| lostWords(s.c, &rd.l, k) else "the job is gone")
        else
            "lease expired";
        const dup = s.c.arena.dupe(u8, words) catch words;
        close(&cc, &rd);
        if (i != null and !expired) return .held;
        if (expired) { // let the log say so: tick appends the lease_lapse
            var wr = open(&cc, true) catch return s.lostInternal();
            defer close(&cc, &wr);
            tick(&cc, &wr) catch return s.lostInternal();
            s.c.out.flush() catch {};
        }
        return .{ .lost = dup };
    }

    pub fn beat(s: *RunStore) sup.Lease {
        var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer ar.deinit();
        var cc = s.c.*;
        cc.arena = ar.allocator();
        cc.now = s.env.secs();
        var wr = open(&cc, true) catch return s.lostInternal();
        defer close(&cc, &wr);
        tick(&cc, &wr) catch return s.lostInternal(); // may lapse this very lease
        const i = s.mine(&wr.l) orelse {
            const w = if (wr.l.find(s.id)) |k| lostWords(s.c, &wr.l, k) else "the job is gone";
            return .{ .lost = s.c.arena.dupe(u8, w) catch w };
        };
        defer s.c.out.flush() catch {};
        commit(&cc, &wr, .{ .kind = .beat, .at = cc.now, .seq = 0, .job = s.id, .rev = wr.l.revs.items[i].rev }, null, null) catch |e| switch (e) {
            error.Refused => return .{ .lost = s.c.arena.dupe(u8, cc.last_refusal) catch "beat refused" },
            else => return s.lostInternal(),
        };
        return .held;
    }

    pub fn checkpoint(s: *RunStore) sup.Checkpoint {
        var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer ar.deinit();
        var cc = s.c.*;
        cc.arena = ar.allocator();
        cc.now = s.env.secs();
        var wr = open(&cc, true) catch return .{ .refused = "q cannot read or replay the store (internal error)" };
        defer close(&cc, &wr);
        defer s.c.out.flush() catch {};
        tick(&cc, &wr) catch return .{ .refused = "q cannot append to the store (internal error)" };
        const i = wr.l.find(s.id) orelse return .{ .refused = "the job is gone" };
        commit(&cc, &wr, .{ .kind = .checkpoint, .at = cc.now, .seq = 0, .job = s.id, .rev = wr.l.revs.items[i].rev }, null, null) catch |e| switch (e) {
            error.Refused => return .{ .refused = s.c.arena.dupe(u8, cc.last_refusal) catch "checkpoint refused" },
            else => return .{ .refused = "q cannot append to the store (internal error)" },
        };
        return .recorded;
    }
};

fn describe(st: sup.Status, buf: []u8) []const u8 {
    return switch (st) {
        .exited => |n| std.fmt.bufPrint(buf, "exited with status {d}", .{n}) catch "exited",
        .signaled => |n| std.fmt.bufPrint(buf, "was killed by signal {d}", .{n}) catch "was killed",
    };
}

/// Is the user manager reachable, and are memory and cpu delegated to it?
/// Without both, systemd-run accepts MemoryMax and CPUQuota and enforces
/// nothing: the run would look limited and not be. Null means fine.
fn limiterProblem(c: *Ctx) ?[]const u8 {
    const uid = std.os.linux.getuid();
    const p = std.fmt.allocPrint(c.arena, "/sys/fs/cgroup/user.slice/user-{d}.slice/user@{d}.service/cgroup.controllers", .{ uid, uid }) catch return "out of memory";
    const txt = readFile(c, p) catch
        return "cannot read the user manager's cgroup.controllers (no systemd user session, or not cgroup v2)";
    if (!plan.controllersOk(txt))
        return "memory and cpu are not delegated to the user manager, so MemoryMax and CPUQuota would not be enforced";
    var ch = std.process.spawn(c.io, .{
        .argv = &.{ "systemctl", "--user", "show", "--property=Version" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return "systemctl is not available";
    const term = ch.wait(c.io) catch return "systemctl --user did not finish";
    if (term != .exited or term.exited != 0) return "systemctl --user cannot reach the user manager (no systemd user session)";
    return null;
}

fn runJob(c: *Ctx, rest: []const []const u8) Fail!void {
    const o = try parseRun(c, rest);
    // Phase 1, read only: everything that can be refused is refused before
    // `start` is written, so a refusal never leaves a lease behind.
    var spec: plan.Spec = undefined;
    var beat_s: i64 = 0;
    {
        var s = try open(c, false);
        defer close(c, &s);
        const h = s.l.host orelse return c.refuse("no host record yet: run q host amend first", .{});
        const i = s.l.find(o.id) orelse return c.refuse("no such job: {s}", .{o.id});
        const w = s.l.workerIndex(o.worker) orelse return c.refuse("no such worker: {s}", .{o.worker});
        spec = specOf(&s.l, i);
        beat_s = @max(1, @divFloor(h.ttl, 3));
        if (plan.problem(spec)) |why| return c.refuse("cannot launch {s}: {s}", .{ o.id, why });
        const verdict = core.transition(s.l.view(), s.l.decl.items, h.params, .{ .tag = .start, .job = i, .worker = w });
        if (o.dry) {
            const note: []const u8 = switch (verdict) {
                .ok => "enabled now",
                .refused => |g| std.fmt.allocPrint(c.arena, "refused now: {s}", .{g.words()}) catch "refused now",
            };
            plan.dryRun(c.arena, c.out, spec, o.worker, o.limiter, .{ .beat_s = beat_s, .grace_s = o.grace_s }, note) catch return c.internal("cannot write", .{});
            if (verdict == .refused) return c.refuse("start is not enabled: {s}", .{verdict.refused.words()});
            return;
        }
        if (verdict == .refused) return c.refuse("{s}", .{verdict.refused.words()});
    }
    if (comptime !launch.proc.supported) return c.usage("q run is built for Linux only", .{});
    if (o.limiter == .systemd) {
        if (limiterProblem(c)) |why| return c.internal("no limits can be enforced here: {s}. Nothing was started. Use --limiter none to run unlimited, or --dry-run to see the argv.", .{why});
    } else c.err.writeAll("q: --limiter none: no memory or cpu limit is applied\n") catch {};
    const argv = plan.runArgv(c.arena, spec, o.limiter) catch return c.internal("out of memory", .{});
    const stop = plan.stopArgv(c.arena, spec) catch return c.internal("out of memory", .{});

    // Phase 2: take the lease (one `start`), then let go of the lock.
    var my_seq: u64 = 0;
    var ttl: i64 = 0;
    {
        var s = try open(c, true);
        defer close(c, &s);
        try tick(c, &s);
        const i = s.l.find(o.id) orelse return c.refuse("no such job: {s}", .{o.id});
        try commit(c, &s, .{ .kind = .start, .at = c.now, .seq = 0, .job = o.id, .rev = s.l.revs.items[i].rev, .worker = o.worker }, null, null);
        my_seq = s.l.seq;
        ttl = s.l.host.?.ttl;
    }
    c.out.flush() catch {};

    // Phase 3: launch and supervise.
    var proc = launch.proc.Proc.start(c.io, spec, argv, o.limiter, stop) catch |e| {
        // The lease is ours and nothing runs under it: hold, so the board
        // does not show a running job with no process.
        c.err.print("q: could not launch {s}: {t}\n", .{ o.id, e }) catch {};
        holdAfterFailure(c, o.id);
        return error.Internal;
    };
    launch.proc.catchInterrupts();
    var env = RunEnv{ .io = c.io, .mono0 = Io.Timestamp.now(c.io, .awake).toMilliseconds(), .base = c.now };
    var store = RunStore{ .c = c, .env = &env, .id = o.id, .my_seq = my_seq };
    const beat_ms: u64 = @intCast(@max(1, @divFloor(ttl, 3)) * 1000);
    const outcome = sup.supervise(&store, &proc, &env, .{
        .beat_every_ms = beat_ms,
        .grace_ms = @intCast(o.grace_s * 1000),
        .poll_ms = @min(2000, beat_ms),
        .reap_ms = if (o.limiter == .systemd) 120_000 else 10_000,
    });
    var nb: [64]u8 = undefined;
    switch (outcome) {
        .finished => |f| {
            c.out.print("q run: {s} {s}\n", .{ o.id, describe(f.status, &nb) }) catch {};
            switch (f.checkpoint) {
                .recorded => {
                    if (f.status.ok()) return;
                    c.err.print("q: {s} did not exit cleanly; the checkpoint is recorded, and q accept or q reject is the owner's call\n", .{o.id}) catch {};
                    return error.Attention;
                },
                .refused => |why| {
                    c.err.print("q: the job ended but its checkpoint was refused: {s}\n", .{why}) catch {};
                    return error.Attention;
                },
            }
        },
        .stopped => |st| {
            c.err.print("q: stopped {s}: {s}; SIGTERM, then {s}; it {s}; no checkpoint recorded\n", .{
                o.id, st.why, if (st.forced) "a forced stop after the grace period" else "it left within the grace period", describe(st.status, &nb),
            }) catch {};
            if (st.cause == .interrupted) holdAfterFailure(c, o.id);
            return error.Attention;
        },
        .stuck => |st| {
            c.err.print("q: {s} is STILL RUNNING after the forced stop ({s}). Stop it by hand: {s}\n", .{
                o.id, st.why, if (o.limiter == .systemd) "systemctl --user stop wq-<id>.scope" else "kill -9 -- -<pgid of the job>",
            }) catch {};
            return error.Internal;
        },
    }
}

/// Record `hold` for a job this run holds a lease on but cannot keep running.
fn holdAfterFailure(c: *Ctx, id: []const u8) void {
    var ar = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer ar.deinit();
    var cc = c.*;
    cc.arena = ar.allocator();
    var wr = open(&cc, true) catch return;
    defer close(&cc, &wr);
    tick(&cc, &wr) catch return;
    const i = wr.l.find(id) orelse return;
    commit(&cc, &wr, .{ .kind = .hold, .at = cc.now, .seq = 0, .job = id, .rev = wr.l.revs.items[i].rev }, null, null) catch {};
    c.out.flush() catch {};
}

// ---------------------------------------------------------------- observe

/// `q observe <id> <snapshot|->`: one thread-steward session snapshot, applied
/// to the job that session owns. At most one event, Beat or Checkpoint, through
/// the same `commit` and guards as the manual verbs.
fn observeJob(c: *Ctx, rest: []const []const u8) Fail!void {
    if (rest.len != 2) return c.usage("observe <id> <snapshot.flat|->", .{});
    const id = rest[0];
    // Read and parse before the store opens: a slow pipe must not hold the
    // log's lock, and a bad snapshot must change nothing.
    const text = if (std.mem.eql(u8, rest[1], "-")) blk: {
        var buf: [4096]u8 = undefined;
        var r = Io.File.stdin().readerStreaming(c.io, &buf);
        break :blk r.interface.allocRemaining(c.arena, .limited(1 << 20)) catch |e| return c.usage("cannot read stdin: {t}", .{e});
    } else readFile(c, rest[1]) catch |e| return c.usage("cannot read {s}: {t}", .{ rest[1], e });
    var d: observe.Diagnostic = .{};
    const o = observe.parse(text, &d) catch return c.usage("not a usable session snapshot: {s}", .{d.msg});

    var s = try open(c, true);
    defer close(c, &s);
    try tick(c, &s);
    const i = s.l.find(id) orelse return c.refuse("no such job: {s}", .{id});
    const r = s.l.revs.items[i];
    const prefix = "session:";
    if (!std.mem.startsWith(u8, r.owner, prefix) or !std.mem.eql(u8, r.owner[prefix.len..], o.id))
        return c.refuse("the snapshot is of session {s}, but {s} is owned by {s}", .{ o.id, id, if (r.owner.len == 0) "nobody" else r.owner });
    const kind: Kind = switch (observe.decide(s.l.jobs.items[i].st, s.l.host.?.ttl, o)) {
        .beat => .beat,
        .checkpoint => .checkpoint,
        .nothing => |why| {
            c.out.print("{s}: no beat, no checkpoint: {s}\n", .{ id, why }) catch {};
            return;
        },
        .attention => |why| {
            c.err.print("q: {s}: {s}\n", .{ id, why }) catch {};
            return error.Attention;
        },
        .refuse => |why| return c.refuse("{s}: {s}", .{ id, why }),
    };
    try commit(c, &s, .{ .kind = kind, .at = c.now, .seq = 0, .job = id, .rev = r.rev }, null, null);
    if (kind != .checkpoint) return;
    if (o.unpushed == null) c.err.print("q: {s}: the snapshot does not say whether everything is pushed; check before q accept\n", .{id}) catch {};
    if (o.state == .Failed) {
        c.err.print("q: {s}: the session failed; the checkpoint is recorded, and q accept or q reject is the owner's call\n", .{id}) catch {};
        return error.Attention;
    }
}

// ------------------------------------------------------------------- next

/// `next` reads only the lanes file: no store, no lock, no event.
fn nextLane(c: *Ctx, rest: []const []const u8) Fail!void {
    const shape = "next <lanes.json|-> [--idle <id>]...";
    if (rest.len == 0 or rest.len % 2 != 1) return c.usage(shape, .{});
    const text = if (std.mem.eql(u8, rest[0], "-")) blk: {
        var buf: [4096]u8 = undefined;
        var r = Io.File.stdin().readerStreaming(c.io, &buf);
        break :blk r.interface.allocRemaining(c.arena, .limited(1 << 20)) catch |e| return c.usage("cannot read stdin: {t}", .{e});
    } else readFile(c, rest[0]) catch |e| return c.usage("cannot read {s}: {t}", .{ rest[0], e });
    var d: lanes.Diagnostic = .{};
    const ls = lanes.parse(c.arena, text, &d) catch |e| switch (e) {
        error.OutOfMemory => return c.internal("out of memory", .{}),
        error.BadLanes => return c.usage("not a usable lanes file: {s}", .{d.msg}),
    };
    var k: usize = 1;
    while (k < rest.len) : (k += 2) {
        if (!std.mem.eql(u8, rest[k], "--idle")) return c.usage(shape, .{});
        // An id that names no lane is a mistake, not a lane to skip.
        for (ls) |*l| {
            if (std.mem.eql(u8, l.id, rest[k + 1])) {
                l.has_work = false;
                break;
            }
        } else return c.usage("--idle {s}: no such lane", .{rest[k + 1]});
    }
    const i = balance.next(ls) orelse return c.refuse("no lane to start: none with a share above zero has work", .{});
    c.out.print("{s}\n", .{ls[i].id}) catch return c.internal("cannot write the answer", .{});
}

// ------------------------------------------------------------ board (HTML)

/// `board --html --watch` looks at events.jsonl this often.
const watch_poll_ms = 1000;
/// The default meta refresh of a watched page, in seconds (`--refresh N`; 0 = none).
const watch_refresh_s = 10;
/// A watched page is also rewritten this often with a real clock, so the
/// "lease 12m left" lines do not go stale between events.
const watch_regen_s = 60;

/// Render the board once: fold the log (shared lock, read only), derive the
/// page from the board JSON, and write it. Nothing in the store is touched;
/// the page is replaced atomically so a browser never reads half of it.
fn renderPage(c: *Ctx, dest: ?[]const u8, refresh: ?u32) Fail!void {
    var s = try open(c, false);
    defer close(c, &s);
    if (s.l.host == null) return c.refuse("no host record yet: run q host amend first", .{});
    var json: Writer.Allocating = .init(c.arena);
    boardJson(c, &s.l, &json.writer) catch return c.internal("cannot write the board", .{});
    var page: Writer.Allocating = .init(c.arena);
    html.render(c.arena, json.written(), .{ .refresh_seconds = refresh }, &page.writer) catch |e|
        return c.internal("cannot render the board page: {t}", .{e});
    const path = dest orelse {
        c.out.writeAll(page.written()) catch return c.internal("cannot write the board", .{});
        return;
    };
    var af = Io.Dir.cwd().createFileAtomic(c.io, path, .{ .replace = true }) catch |e|
        return c.internal("cannot write {s}: {t}", .{ path, e });
    defer af.deinit(c.io);
    var buf: [4096]u8 = undefined;
    var fw = af.file.writer(c.io, &buf);
    fw.interface.writeAll(page.written()) catch |e| return c.internal("cannot write {s}: {t}", .{ path, e });
    fw.interface.flush() catch |e| return c.internal("cannot write {s}: {t}", .{ path, e });
    af.replace(c.io) catch |e| return c.internal("cannot replace {s}: {t}", .{ path, e });
    c.out.print("wrote {s}\n", .{path}) catch {};
    c.out.flush() catch {};
}

const LogStamp = struct { size: u64, mtime: i96 };

fn logStamp(c: *Ctx) Fail!LogStamp {
    const p = c.path(&.{"events.jsonl"}) catch return c.internal("out of memory", .{});
    const st = Io.Dir.cwd().statFile(c.io, p, .{}) catch |e| switch (e) {
        error.FileNotFound => return .{ .size = 0, .mtime = 0 },
        else => return c.internal("cannot stat {s}: {t}", .{ p, e }),
    };
    return .{ .size = st.size, .mtime = st.mtime.nanoseconds };
}

/// `q board --html [--watch] [--out FILE]`. A log that does not replay ends
/// the watch with exit 1, as everywhere else: a page that looked fine while
/// the log was broken would be a silent green.
fn boardHtml(c: *Ctx, rest: []const []const u8) Fail!void {
    var out_path: ?[]const u8 = null;
    var watch = false;
    var refresh_given = false;
    var refresh: ?u32 = watch_refresh_s;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--html")) continue;
        if (std.mem.eql(u8, a, "--watch")) {
            watch = true;
        } else if (std.mem.eql(u8, a, "--refresh") and i + 1 < rest.len) {
            i += 1;
            const n = std.fmt.parseInt(u32, rest[i], 10) catch return c.usage("--refresh takes whole seconds (0 = no refresh)", .{});
            refresh = if (n == 0) null else n;
            refresh_given = true;
        } else if (std.mem.eql(u8, a, "--out") and i + 1 < rest.len) {
            i += 1;
            out_path = rest[i];
        } else return c.usage("board --html takes --watch, --refresh N and --out FILE", .{});
    }
    const to_stdout = if (out_path) |p| std.mem.eql(u8, p, "-") else false;
    if (watch and to_stdout) return c.usage("--watch needs a file: --out - writes to stdout", .{});
    if (refresh_given and !watch) return c.usage("--refresh only applies with --watch", .{});
    const dest: ?[]const u8 = if (to_stdout) null else out_path orelse c.path(&.{"board.html"}) catch return c.internal("out of memory", .{});
    try renderPage(c, dest, if (watch) refresh else null);
    if (!watch) return;

    c.err.print("q: watching {s}; Ctrl-C to stop\n", .{c.path(&.{"events.jsonl"}) catch "events.jsonl"}) catch {};
    c.err.flush() catch {};
    var last = try logStamp(c);
    var last_render = c.now;
    while (true) {
        c.io.sleep(.fromMilliseconds(watch_poll_ms), .real) catch return;
        const now = if (c.clock_fixed) c.now else Io.Timestamp.now(c.io, .real).toSeconds();
        const st = try logStamp(c);
        const changed = st.size != last.size or st.mtime != last.mtime;
        if (!changed and (c.clock_fixed or now - last_render < watch_regen_s)) continue;
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var c2 = c.*;
        c2.arena = arena.allocator();
        c2.now = now;
        try renderPage(&c2, dest, refresh);
        last = st;
        last_render = now;
    }
}

// ------------------------------------------------------------------ verbs

const usage_text =
    \\usage: q <verb> [args]
    \\  q add <file.toml>              store revision 1 of a new job (queued)
    \\  q amend <id> <file.toml>       new job revision (only while queued or dropped)
    \\  q record <id>                  queued -> ready, once the admission record is complete
    \\  q gate <id>                    say which guard blocks admission, in words
    \\  q admit <id>                   ready -> admitted
    \\  q start <id> --worker <wN>     admitted -> running, with a lease of the host TTL
    \\  q run <id> --worker <wN> [--limiter systemd|none] [--grace <dur>] [--dry-run]
    \\                                 start, run the job's command under limits, beat, checkpoint at exit
    \\  q beat <id>                    extend the lease to now + TTL
    \\  q observe <id> <snapshot|->    beat or checkpoint, from the owning session's snapshot
    \\                                 (thread-steward-flat/1; `-` is stdin): working beats, ended checkpoints
    \\  q tick                         lapse every expired lease
    \\  q checkpoint <id>              running -> checkpoint (measurement recorded)
    \\  q accept <id> | q reject <id>  checkpoint -> completed | ready (or held at the reject limit)
    \\  q preempt <id>                 running -> ready, for a more urgent ready job
    \\  q hold <id> | q release <id> | q drop <id>
    \\  q host amend <file.toml>       new host revision
    \\  q host hold | q host release   close or reopen the gate for every job
    \\  q board [--json]               the board, as text or as work-queue/board/v1 JSON
    \\  q board --html [--watch [--refresh N]] [--out FILE]
    \\                                 the board as one static page (default FILE: $WQ_HOME/board.html,
    \\                                 `-` is stdout); --watch rewrites it when events.jsonl changes (page refresh N s, default 10, 0 = none)
    \\  q next <lanes.json|-> [--idle <id>]...
    \\                                 name the lane to start next from its share and spent; --idle: it has no work
    \\
;

const job_verbs = [_]struct { []const u8, Kind }{
    .{ "record", .record },         .{ "admit", .admit },   .{ "beat", .beat },
    .{ "checkpoint", .checkpoint }, .{ "accept", .accept }, .{ "reject", .reject },
    .{ "preempt", .preempt },       .{ "hold", .hold },     .{ "release", .release },
    .{ "drop", .drop },
};

/// Usage errors for every mutating verb, before anything is written.
fn checkShape(c: *Ctx, verb: []const u8, rest: []const []const u8) Fail!void {
    const eq = std.mem.eql;
    if (eq(u8, verb, "tick")) {
        if (rest.len != 0) return c.usage("tick takes no arguments", .{});
    } else if (eq(u8, verb, "add")) {
        if (rest.len != 1) return c.usage("add <file.toml>", .{});
    } else if (eq(u8, verb, "amend")) {
        if (rest.len != 2) return c.usage("amend <id> <file.toml>", .{});
    } else if (eq(u8, verb, "start")) {
        if (rest.len != 3 or !eq(u8, rest[1], "--worker")) return c.usage("start <id> --worker <wN>", .{});
    } else if (eq(u8, verb, "host")) {
        const ok = (rest.len == 1 and (eq(u8, rest[0], "hold") or eq(u8, rest[0], "release"))) or
            (rest.len == 2 and eq(u8, rest[0], "amend"));
        if (!ok) return c.usage("host amend <file.toml> | host hold | host release", .{});
    } else {
        inline for (job_verbs) |jv| {
            if (eq(u8, verb, jv[0])) {
                if (rest.len != 1) return c.usage("{s} <id>", .{jv[0]});
                return;
            }
        }
        return c.usage("unknown verb {s}\n{s}", .{ verb, usage_text });
    }
    // A record file that cannot be read is a usage error too.
    if (eq(u8, verb, "add") or eq(u8, verb, "amend") or (eq(u8, verb, "host") and rest.len == 2)) {
        const file = rest[rest.len - 1];
        _ = readFile(c, file) catch |e| return c.usage("cannot read {s}: {t}", .{ file, e });
    }
}

fn run(c: *Ctx, args: []const []const u8) Fail!void {
    if (args.len == 0) return c.usage("no verb\n{s}", .{usage_text});
    const verb = args[0];
    const rest = args[1..];

    if (std.mem.eql(u8, verb, "board") and for (rest) |a| {
        if (std.mem.eql(u8, a, "--html")) break true;
    } else false) return boardHtml(c, rest);

    if (std.mem.eql(u8, verb, "board") or std.mem.eql(u8, verb, "gate")) {
        var s = try open(c, false);
        defer close(c, &s);
        if (s.l.host == null) return c.refuse("no host record yet: run q host amend first", .{});
        if (std.mem.eql(u8, verb, "board")) {
            if (rest.len == 1 and std.mem.eql(u8, rest[0], "--json")) {
                boardJson(c, &s.l, c.out) catch return c.internal("cannot write the board", .{});
            } else if (rest.len == 0) {
                boardText(c, &s.l, c.out) catch return c.internal("cannot write the board", .{});
            } else return c.usage("board takes --json, --html [--watch] [--out FILE], or nothing", .{});
            return;
        }
        if (rest.len != 1) return c.usage("gate <id>", .{});
        const i = s.l.find(rest[0]) orelse return c.refuse("no such job: {s}", .{rest[0]});
        const msg = statusLine(c, &s.l, i) catch return c.internal("out of memory", .{});
        c.out.print("{s}  {t}  {s}\n", .{ rest[0], s.l.jobs.items[i].st, msg }) catch {};
        return;
    }

    if (std.mem.eql(u8, verb, "run")) return runJob(c, rest);
    if (std.mem.eql(u8, verb, "observe")) return observeJob(c, rest);
    if (std.mem.eql(u8, verb, "next")) return nextLane(c, rest);

    // A usage error must change nothing, so the command's shape is checked
    // before the session opens and the implicit tick can append.
    try checkShape(c, verb, rest);
    var s = try open(c, true);
    defer close(c, &s);
    try tick(c, &s);

    if (std.mem.eql(u8, verb, "tick")) {
        if (rest.len != 0) return c.usage("tick takes no arguments", .{});
        return;
    }
    if (std.mem.eql(u8, verb, "add") or std.mem.eql(u8, verb, "amend")) {
        const is_add = std.mem.eql(u8, verb, "add");
        if (rest.len != @as(usize, if (is_add) 1 else 2)) return c.usage("{s}", .{if (is_add) "add <file.toml>" else "amend <id> <file.toml>"});
        const file = rest[rest.len - 1];
        const src = readFile(c, file) catch |e| return c.usage("cannot read {s}: {t}", .{ file, e });
        var rev: u32 = 1;
        if (!is_add) {
            const i = s.l.find(rest[0]) orelse return c.refuse("no such job: {s}", .{rest[0]});
            rev = s.l.revs.items[i].rev + 1;
        }
        const r = try jobFromSource(c, file, src, rev);
        if (!is_add and !std.mem.eql(u8, r.id, rest[0])) return c.usage("{s} has id {s}, not {s}", .{ file, r.id, rest[0] });
        // Check first; write the revision only once the event will apply.
        var probe = s.l;
        probe.ids = s.l.ids.clone(c.arena) catch return c.internal("out of memory", .{});
        probe.revs = s.l.revs.clone(c.arena) catch return c.internal("out of memory", .{});
        probe.decl = s.l.decl.clone(c.arena) catch return c.internal("out of memory", .{});
        probe.jobs = s.l.jobs.clone(c.arena) catch return c.internal("out of memory", .{});
        probe.lease_until = s.l.lease_until.clone(c.arena) catch return c.internal("out of memory", .{});
        probe.lease_seq = s.l.lease_seq.clone(c.arena) catch return c.internal("out of memory", .{});
        probe.obligations = s.l.obligations.clone(c.arena) catch return c.internal("out of memory", .{});
        const ev = Event{ .kind = if (is_add) .add else .amend, .at = c.now, .seq = s.l.seq + 1, .job = r.id, .rev = rev };
        if (probe.apply(ev, null, r) catch return c.internal("out of memory", .{})) |why| return c.refuse("{s}", .{why.words});
        try writeRevision(c, &.{ "jobs", r.id }, revName(c, rev) catch unreachable, src);
        return commit(c, &s, ev, null, r);
    }
    if (std.mem.eql(u8, verb, "host")) {
        if (rest.len == 0) return c.usage("host amend <file.toml> | host hold | host release", .{});
        if (std.mem.eql(u8, rest[0], "hold") and rest.len == 1)
            return commit(c, &s, .{ .kind = .host_hold, .at = c.now, .seq = 0 }, null, null);
        if (std.mem.eql(u8, rest[0], "release") and rest.len == 1)
            return commit(c, &s, .{ .kind = .host_release, .at = c.now, .seq = 0 }, null, null);
        if (std.mem.eql(u8, rest[0], "amend") and rest.len == 2) {
            const src = readFile(c, rest[1]) catch |e| return c.usage("cannot read {s}: {t}", .{ rest[1], e });
            const rev: u32 = if (s.l.host) |h| h.rev + 1 else 1;
            const h = try hostFromSource(c, rest[1], src, rev);
            var probe = s.l;
            probe.decl = s.l.decl.clone(c.arena) catch return c.internal("out of memory", .{});
            probe.obligations = s.l.obligations.clone(c.arena) catch return c.internal("out of memory", .{});
            const ev = Event{ .kind = .host_amend, .at = c.now, .seq = s.l.seq + 1, .rev = rev };
            if (probe.apply(ev, h, null) catch return c.internal("out of memory", .{})) |why| return c.refuse("{s}", .{why.words});
            try writeRevision(c, &.{"host"}, revName(c, rev) catch unreachable, src);
            return commit(c, &s, ev, h, null);
        }
        return c.usage("host amend <file.toml> | host hold | host release", .{});
    }
    if (std.mem.eql(u8, verb, "start")) {
        if (rest.len != 3 or !std.mem.eql(u8, rest[1], "--worker")) return c.usage("start <id> --worker <wN>", .{});
        const i = s.l.find(rest[0]) orelse return c.refuse("no such job: {s}", .{rest[0]});
        return commit(c, &s, .{ .kind = .start, .at = c.now, .seq = 0, .job = rest[0], .rev = s.l.revs.items[i].rev, .worker = rest[2] }, null, null);
    }
    inline for (job_verbs) |jv| {
        if (std.mem.eql(u8, verb, jv[0])) {
            if (rest.len != 1) return c.usage("{s} <id>", .{jv[0]});
            const i = s.l.find(rest[0]) orelse return c.refuse("no such job: {s}", .{rest[0]});
            return commit(c, &s, .{ .kind = jv[1], .at = c.now, .seq = 0, .job = rest[0], .rev = s.l.revs.items[i].rev }, null, null);
        }
    }
    return c.usage("unknown verb {s}\n{s}", .{ verb, usage_text });
}

pub fn main(init: std.process.Init) u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    var obuf: [8192]u8 = undefined;
    var ebuf: [1024]u8 = undefined;
    // Streaming, not positional: a positional writer starts at offset 0 and
    // overwrites what other commands already wrote to a redirected file.
    var ow = Io.File.stdout().writerStreaming(io, &obuf);
    var ew = Io.File.stderr().writerStreaming(io, &ebuf);
    const code = body(init, io, arena, &ow.interface, &ew.interface);
    ow.interface.flush() catch {};
    ew.interface.flush() catch {};
    return @backingInt(code);
}

fn body(init: std.process.Init, io: Io, arena: std.mem.Allocator, out: *Writer, err: *Writer) Exit {
    const argv = init.minimal.args.toSlice(arena) catch return .internal;
    const env = init.environ_map;
    const home = env.get("WQ_HOME") orelse blk: {
        if (env.get("XDG_STATE_HOME")) |x| if (x.len > 0) break :blk std.fs.path.join(arena, &.{ x, "work-queue" }) catch return .internal;
        const h = env.get("HOME") orelse {
            err.writeAll("q: set WQ_HOME, XDG_STATE_HOME or HOME\n") catch {};
            return .usage;
        };
        break :blk std.fs.path.join(arena, &.{ h, ".local", "state", "work-queue" }) catch return .internal;
    };
    const now = if (env.get("WQ_NOW")) |s| time.parse(s) catch {
        err.writeAll("q: WQ_NOW is not an RFC 3339 UTC time like 2026-11-18T09:00:00Z\n") catch {};
        return .usage;
    } else Io.Timestamp.now(io, .real).toSeconds();
    var c = Ctx{ .io = io, .arena = arena, .home = home, .now = now, .out = out, .err = err, .clock_fixed = env.get("WQ_NOW") != null };
    const args = arena.alloc([]const u8, argv.len - 1) catch return .internal;
    for (argv[1..], 0..) |a, i| args[i] = a;
    run(&c, args) catch |e| return switch (e) {
        error.Usage => .usage,
        error.Refused => .refused,
        error.Internal => .internal,
        error.Attention => .attention,
    };
    return .done;
}

test {
    _ = toml;
    _ = time;
    _ = jcs;
    _ = ledger;
    _ = html;
    _ = observe;
    _ = lanes;
}
