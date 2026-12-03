//! Pure core of the headless process-metrics interface (no /proc, no GTK).
//!
//! - `delta` / `Tracker`: per-PID CPU and I/O deltas between two samples. A
//!   PID whose starttime changed (recycled) or that has no previous sample is
//!   *cold*: its CPU/I/O are unknown (null), never a fake 0.
//! - `Filter` / `select`: strict limits, filters and ordering.
//! - `writeRow`: the JSON row of schema `isytask.process-metrics` v1.
//!
//! Everything here is unit-tested with `zig build test`.
const std = @import("std");

pub const schema_name = "isytask.process-metrics";
pub const schema_version: u32 = 1;
pub const clk_tck: f64 = 100.0; // USER_HZ for /proc on Linux
pub const max_limit: usize = 4096;

/// What one /proc sample knows about a PID.
pub const Sample = struct {
    ticks: u64, // utime + stime
    io: ?u64, // read_bytes + write_bytes; null when /proc/<pid>/io is not readable
    start: u64, // starttime (clock ticks since boot): PID identity
};

pub const IoUnknown = enum { cold, not_readable };

pub const Delta = struct {
    /// % of the whole machine (all cores = 100). null = cold.
    cpu_pct: ?f64,
    /// storage bytes/s (read_bytes + write_bytes). null = see io_unknown.
    io_bps: ?f64,
    io_unknown: ?IoUnknown,

    pub fn cold(d: Delta) bool {
        return d.cpu_pct == null;
    }
};

/// Delta between `prev` and `cur` for the same PID. `prev` with a different
/// starttime belongs to a previous process that had this PID: cold.
pub fn delta(prev: ?Sample, cur: Sample, dt_s: f64, ncpu: usize) Delta {
    const p = prev orelse return coldDelta(cur);
    if (p.start != cur.start or dt_s <= 0) return coldDelta(cur);
    const total_ticks = dt_s * clk_tck * @as(f64, @floatFromInt(@max(ncpu, 1)));
    const cpu = @min(100.0, 100.0 * @as(f64, @floatFromInt(cur.ticks -| p.ticks)) / total_ticks);
    const now_io = cur.io orelse return .{ .cpu_pct = cpu, .io_bps = null, .io_unknown = .not_readable };
    const old_io = p.io orelse return .{ .cpu_pct = cpu, .io_bps = null, .io_unknown = .cold };
    return .{ .cpu_pct = cpu, .io_bps = @as(f64, @floatFromInt(now_io -| old_io)) / dt_s, .io_unknown = null };
}

fn coldDelta(cur: Sample) Delta {
    return .{ .cpu_pct = null, .io_bps = null, .io_unknown = if (cur.io == null) .not_readable else .cold };
}

/// Remembers the previous sample of each PID across ticks. PIDs not observed
/// in a tick are forgotten at `endTick`, so a reused PID never inherits old
/// counters even if its starttime happened to match.
pub const Tracker = struct {
    prev: std.AutoHashMapUnmanaged(i32, Sample) = .empty,
    seen: std.AutoHashMapUnmanaged(i32, void) = .empty,

    pub fn deinit(self: *Tracker, gpa: std.mem.Allocator) void {
        self.prev.deinit(gpa);
        self.seen.deinit(gpa);
    }

    pub fn observe(self: *Tracker, gpa: std.mem.Allocator, pid: i32, cur: Sample, dt_s: f64, ncpu: usize) !Delta {
        const gop = try self.prev.getOrPut(gpa, pid);
        const d = delta(if (gop.found_existing) gop.value_ptr.* else null, cur, dt_s, ncpu);
        gop.value_ptr.* = cur;
        try self.seen.put(gpa, pid, {});
        return d;
    }

    pub fn endTick(self: *Tracker, gpa: std.mem.Allocator) !void {
        var dead: std.ArrayList(i32) = .empty;
        defer dead.deinit(gpa);
        var it = self.prev.keyIterator();
        while (it.next()) |pid| {
            if (!self.seen.contains(pid.*)) try dead.append(gpa, pid.*);
        }
        for (dead.items) |pid| _ = self.prev.remove(pid);
        self.seen.clearRetainingCapacity();
    }
};

/// One process row of the public interface. No cmdline, env, exe path or user name.
pub const Row = struct {
    pid: i32,
    ppid: i32,
    name: []const u8,
    starttime: u64,
    state: u8,
    threads: u32,
    uid: u32,
    kernel: bool,
    cpu_pct: ?f64,
    mem_private_bytes: u64,
    io_bps: ?f64,
    io_unknown: ?IoUnknown,
};

pub const SortKey = enum {
    cpu,
    mem,
    io,
    pid,

    pub fn parse(s: []const u8) ?SortKey {
        return std.meta.stringToEnum(SortKey, s);
    }
};

pub const Filter = struct {
    pid: ?i32 = null,
    min_cpu_pct: ?f64 = null,
    min_mem_bytes: ?u64 = null,
    min_io_bps: ?f64 = null,
    include_kernel: bool = false,
    sort: SortKey = .cpu,
    limit: usize = 20, // 1..max_limit; 0 = all (capped at max_limit)

    pub fn keep(f: Filter, r: Row) bool {
        if (f.pid) |p| return r.pid == p; // an explicit PID is always returned, even a kernel thread
        if (r.kernel and !f.include_kernel) return false;
        // a threshold on an unknown value excludes the row: unknown is not "above"
        if (f.min_cpu_pct) |m| if ((r.cpu_pct orelse return false) < m) return false;
        if (f.min_mem_bytes) |m| if (r.mem_private_bytes < m) return false;
        if (f.min_io_bps) |m| if ((r.io_bps orelse return false) < m) return false;
        return true;
    }
};

fn lessThan(key: SortKey, a: Row, b: Row) bool {
    // descending by metric, unknown (null) last, ties by pid ascending: deterministic
    const Ord = std.math.Order;
    const o: Ord = switch (key) {
        .pid => Ord.eq,
        .mem => std.math.order(b.mem_private_bytes, a.mem_private_bytes),
        .cpu => optOrder(a.cpu_pct, b.cpu_pct),
        .io => optOrder(a.io_bps, b.io_bps),
    };
    if (o != .eq) return o == .lt;
    return a.pid < b.pid;
}

fn optOrder(a: ?f64, b: ?f64) std.math.Order {
    if (a == null and b == null) return .eq;
    if (a == null) return .gt;
    if (b == null) return .lt;
    return std.math.order(b.?, a.?);
}

/// Filters in place, sorts and truncates. Returns the kept prefix of `rows`
/// and how many rows matched before the limit.
pub fn select(rows: []Row, f: Filter) struct { rows: []Row, matched: usize } {
    var n: usize = 0;
    for (rows) |r| {
        if (!f.keep(r)) continue;
        rows[n] = r;
        n += 1;
    }
    const kept = rows[0..n];
    std.mem.sort(Row, kept, f.sort, lessThan);
    const lim = if (f.limit == 0) max_limit else @min(f.limit, max_limit);
    return .{ .rows = kept[0..@min(n, lim)], .matched = n };
}

/// Process name safe for JSON consumers: valid UTF-8, no control characters.
pub fn safeName(buf: []u8, name: []const u8) []const u8 {
    const n = @min(buf.len, name.len);
    const valid = std.unicode.utf8ValidateSlice(name[0..n]);
    for (name[0..n], 0..) |ch, i| {
        buf[i] = if (ch < 0x20 or ch == 0x7f or (!valid and ch >= 0x80)) '?' else ch;
    }
    return buf[0..n];
}

pub fn writeRow(w: *std.Io.Writer, r: Row) !void {
    var nb: [64]u8 = undefined;
    try w.print("{{\"pid\":{d},\"ppid\":{d},\"name\":", .{ r.pid, r.ppid });
    try std.json.Stringify.encodeJsonString(safeName(&nb, r.name), .{}, w);
    try w.print(",\"starttime_ticks\":{d},\"state\":\"{c}\",\"threads\":{d},\"uid\":{d},\"kernel\":{}", .{
        r.starttime, if (std.ascii.isPrint(r.state)) r.state else '?', r.threads, r.uid, r.kernel,
    });
    if (r.cpu_pct) |v| try w.print(",\"cpu_pct\":{d:.3},\"cpu_unknown\":null", .{v}) else try w.writeAll(",\"cpu_pct\":null,\"cpu_unknown\":\"cold\"");
    try w.print(",\"mem_private_bytes\":{d}", .{r.mem_private_bytes});
    if (r.io_bps) |v| try w.print(",\"io_bps\":{d:.1},\"io_unknown\":null", .{v}) else try w.print(",\"io_bps\":null,\"io_unknown\":\"{s}\"", .{@tagName(r.io_unknown orelse .cold)});
    try w.writeAll("}");
}

// ------------------------------------------------------------------- tests
const t = std.testing;
const parse = @import("parse.zig");

// Two real-format /proc/<pid>/stat samples of the same process 1 s apart (fixtures).
const stat_a1 = "4242 (worker) R 1 4242 4242 0 -1 4194304 0 0 0 0 100 50 0 0 20 0 4 0 777000 1000 200 18446744073709551615";
const stat_a2 = "4242 (worker) R 1 4242 4242 0 -1 4194304 0 0 0 0 180 70 0 0 20 0 4 0 777000 1000 200 18446744073709551615";
// Same PID, recycled: a different process started later.
const stat_r2 = "4242 (other) S 1 4242 4242 0 -1 4194304 0 0 0 0 900 900 0 0 20 0 1 0 999999 1000 200 18446744073709551615";

fn sampleOf(stat: []const u8, io: ?u64) Sample {
    const s = parse.procStat(stat).?;
    return .{ .ticks = s.ticks, .io = io, .start = s.starttime };
}

test "cold first sample: cpu and io unknown, not zero" {
    const d = delta(null, sampleOf(stat_a1, 1000), 1.0, 4);
    try t.expect(d.cold());
    try t.expect(d.io_bps == null);
    try t.expectEqual(IoUnknown.cold, d.io_unknown.?);
}

test "valid delta over two fixture samples" {
    // 100 ticks in 1 s on 4 cores = 100 / (1 * 100 * 4) = 25 % of the machine
    const d = delta(sampleOf(stat_a1, 1000), sampleOf(stat_a2, 5096), 1.0, 4);
    try t.expectApproxEqAbs(@as(f64, 25.0), d.cpu_pct.?, 1e-9);
    try t.expectApproxEqAbs(@as(f64, 4096.0), d.io_bps.?, 1e-9);
    try t.expect(d.io_unknown == null);
}

test "true zero is distinguishable from cold" {
    const d = delta(sampleOf(stat_a1, 1000), sampleOf(stat_a1, 1000), 1.0, 4);
    try t.expectEqual(@as(f64, 0), d.cpu_pct.?);
    try t.expectEqual(@as(f64, 0), d.io_bps.?);
}

test "recycled pid (starttime changed) is cold, never a huge delta" {
    const d = delta(sampleOf(stat_a1, 1000), sampleOf(stat_r2, 1000), 1.0, 4);
    try t.expect(d.cold());
}

test "missing io: not_readable, cpu still valid" {
    const d = delta(sampleOf(stat_a1, null), sampleOf(stat_a2, null), 1.0, 4);
    try t.expectApproxEqAbs(@as(f64, 25.0), d.cpu_pct.?, 1e-9);
    try t.expect(d.io_bps == null);
    try t.expectEqual(IoUnknown.not_readable, d.io_unknown.?);
    // io readable now but not in the previous sample: cold for io only
    const d2 = delta(sampleOf(stat_a1, null), sampleOf(stat_a2, 10), 1.0, 4);
    try t.expect(d2.cpu_pct != null);
    try t.expectEqual(IoUnknown.cold, d2.io_unknown.?);
}

test "cpu clamps at 100 and counters going backwards saturate" {
    const d = delta(sampleOf(stat_a2, 5000), sampleOf(stat_a1, 1000), 1.0, 1);
    try t.expectEqual(@as(f64, 0), d.cpu_pct.?);
    try t.expectEqual(@as(f64, 0), d.io_bps.?);
    const hot = delta(.{ .ticks = 0, .io = null, .start = 1 }, .{ .ticks = 1000, .io = null, .start = 1 }, 1.0, 1);
    try t.expectEqual(@as(f64, 100), hot.cpu_pct.?);
}

test "tracker forgets disappeared pids; reappearing pid starts cold" {
    const gpa = t.allocator;
    var tr: Tracker = .{};
    defer tr.deinit(gpa);
    _ = try tr.observe(gpa, 4242, sampleOf(stat_a1, 0), 1.0, 4);
    _ = try tr.observe(gpa, 7, .{ .ticks = 1, .io = 0, .start = 5 }, 1.0, 4);
    try tr.endTick(gpa);
    // tick 2: 4242 is gone
    _ = try tr.observe(gpa, 7, .{ .ticks = 2, .io = 0, .start = 5 }, 1.0, 4);
    try tr.endTick(gpa);
    try t.expect(!tr.prev.contains(4242));
    // tick 3: 4242 reappears with the SAME starttime: still cold (it was forgotten)
    const d = try tr.observe(gpa, 4242, sampleOf(stat_a2, 0), 1.0, 4);
    try t.expect(d.cold());
    const d7 = try tr.observe(gpa, 7, .{ .ticks = 2, .io = 0, .start = 5 }, 1.0, 4);
    try t.expectEqual(@as(f64, 0), d7.cpu_pct.?);
}

fn row(pid: i32, cpu: ?f64, mem: u64, io: ?f64, kernel: bool) Row {
    return .{
        .pid = pid, .ppid = 1, .name = "p", .starttime = 1, .state = 'S', .threads = 1, .uid = 1000, .kernel = kernel,
        .cpu_pct = cpu, .mem_private_bytes = mem, .io_bps = io, .io_unknown = if (io == null) .cold else null,
    };
}

test "select: sort by cpu desc with unknown last, ties by pid" {
    var rows = [_]Row{ row(5, null, 10, null, false), row(3, 2.0, 30, 1, false), row(4, 9.0, 20, 5, false), row(2, 2.0, 40, null, false) };
    const s = select(&rows, .{ .sort = .cpu, .limit = 0 });
    try t.expectEqual(@as(usize, 4), s.matched);
    try t.expectEqual(@as(i32, 4), s.rows[0].pid);
    try t.expectEqual(@as(i32, 2), s.rows[1].pid);
    try t.expectEqual(@as(i32, 3), s.rows[2].pid);
    try t.expectEqual(@as(i32, 5), s.rows[3].pid);
}

test "select: limits, thresholds and kernel threads" {
    const rows = [_]Row{ row(1, 50, 100, 10, false), row(2, 1, 5000, null, false), row(3, 80, 1, 1, true), row(4, null, 9000, 0, false) };
    var copy = rows;
    const lim = select(&copy, .{ .sort = .mem, .limit = 2 });
    try t.expectEqual(@as(usize, 3), lim.matched); // kernel excluded
    try t.expectEqual(@as(usize, 2), lim.rows.len);
    try t.expectEqual(@as(i32, 4), lim.rows[0].pid);
    copy = rows;
    const hot = select(&copy, .{ .min_cpu_pct = 10, .limit = 0 });
    try t.expectEqual(@as(usize, 1), hot.matched); // pid 4 is cold: unknown is not above the threshold
    copy = rows;
    const io = select(&copy, .{ .sort = .io, .min_io_bps = 0, .include_kernel = true, .limit = 0 });
    try t.expectEqual(@as(usize, 3), io.matched);
    try t.expectEqual(@as(i32, 1), io.rows[0].pid);
    copy = rows;
    const one = select(&copy, .{ .pid = 3 });
    try t.expectEqual(@as(usize, 1), one.matched);
    copy = rows;
    const none = select(&copy, .{ .pid = 99 });
    try t.expectEqual(@as(usize, 0), none.rows.len);
}

test "writeRow: unknowns explicit, name sanitised" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var r = row(9, null, 4096, null, false);
    r.name = "a\"b\x01\xff";
    try writeRow(&w, r);
    const out = w.buffered();
    try t.expect(std.mem.indexOf(u8, out, "\"cpu_pct\":null,\"cpu_unknown\":\"cold\"") != null);
    try t.expect(std.mem.indexOf(u8, out, "\"io_bps\":null,\"io_unknown\":\"cold\"") != null);
    try t.expect(std.mem.indexOf(u8, out, "\"name\":\"a\\\"b??\"") != null);
    try t.expect(std.unicode.utf8ValidateSlice(out));
}
