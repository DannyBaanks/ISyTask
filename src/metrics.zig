//! isytask-metrics: headless, read-only, versioned process metrics.
//!
//! Reuses the GUI's Sampler (sys.zig) in headless mode: no GTK window, no X11,
//! no disks/NICs/GPUs, no cmdline. Takes two samples `--interval-ms` apart and
//! prints ONE JSON document (schema isytask.process-metrics v1) on stdout, then
//! exits. No socket, no port, no daemon: the caller owns the cadence.
//!
//! Never emitted: environment, argv/cmdline, exe path, user names, credentials.
//! Never done: signals or any write to another process.
const std = @import("std");
const sys = @import("sys.zig");
const core = @import("metrics_core.zig");
const parse = @import("parse.zig");
const Io = std.Io;

const usage =
    \\usage: isytask-metrics [--interval-ms N] [--sort cpu|mem|io|pid] [--limit N]
    \\                       [--pid N] [--min-cpu PCT] [--min-mem BYTES] [--min-io BPS]
    \\                       [--include-kernel] [--version]
    \\  Prints one JSON document (schema isytask.process-metrics v1). Read-only.
    \\  --interval-ms  100..5000 (default 1000): time between the two samples
    \\  --limit        1..4096, 0 = all (default 20)
    \\
;

const Args = struct {
    interval_ms: u32 = 1000,
    filter: core.Filter = .{},
};

fn fail(comptime fmt: []const u8, a: anytype) noreturn {
    std.debug.print("isytask-metrics: " ++ fmt ++ "\n" ++ usage, a);
    std.process.exit(2);
}

fn parseArgs(argv: []const [:0]const u8) Args {
    var out: Args = .{};
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const k = argv[i];
        if (std.mem.eql(u8, k, "--version")) {
            std.debug.print("{s} v{d}\n", .{ core.schema_name, core.schema_version });
            std.process.exit(0);
        }
        if (std.mem.eql(u8, k, "--help") or std.mem.eql(u8, k, "-h")) {
            std.debug.print(usage, .{});
            std.process.exit(0);
        }
        if (std.mem.eql(u8, k, "--include-kernel")) {
            out.filter.include_kernel = true;
            continue;
        }
        if (i + 1 >= argv.len) fail("missing value for {s}", .{k});
        i += 1;
        const v = argv[i];
        if (std.mem.eql(u8, k, "--interval-ms")) {
            const n = std.fmt.parseInt(u32, v, 10) catch fail("bad --interval-ms {s}", .{v});
            if (n < 100 or n > 5000) fail("--interval-ms out of range (100..5000): {d}", .{n});
            out.interval_ms = n;
        } else if (std.mem.eql(u8, k, "--sort")) {
            out.filter.sort = core.SortKey.parse(v) orelse fail("bad --sort {s}", .{v});
        } else if (std.mem.eql(u8, k, "--limit")) {
            const n = std.fmt.parseInt(usize, v, 10) catch fail("bad --limit {s}", .{v});
            if (n > core.max_limit) fail("--limit out of range (0..{d}): {d}", .{ core.max_limit, n });
            out.filter.limit = n;
        } else if (std.mem.eql(u8, k, "--pid")) {
            const n = std.fmt.parseInt(i32, v, 10) catch fail("bad --pid {s}", .{v});
            if (n <= 0) fail("--pid must be > 0", .{});
            out.filter.pid = n;
        } else if (std.mem.eql(u8, k, "--min-cpu")) {
            out.filter.min_cpu_pct = std.fmt.parseFloat(f64, v) catch fail("bad --min-cpu {s}", .{v});
        } else if (std.mem.eql(u8, k, "--min-mem")) {
            out.filter.min_mem_bytes = std.fmt.parseInt(u64, v, 10) catch fail("bad --min-mem {s}", .{v});
        } else if (std.mem.eql(u8, k, "--min-io")) {
            out.filter.min_io_bps = std.fmt.parseFloat(f64, v) catch fail("bad --min-io {s}", .{v});
        } else fail("unknown argument {s}", .{k});
    }
    return out;
}

fn cpuMs() f64 {
    const ru = std.posix.getrusage(0); // RUSAGE_SELF
    const us = (@as(f64, @floatFromInt(ru.utime.sec)) + @as(f64, @floatFromInt(ru.stime.sec))) * 1e6 +
        @as(f64, @floatFromInt(ru.utime.usec)) + @as(f64, @floatFromInt(ru.stime.usec));
    return us / 1000.0;
}

fn msSince(io: Io, t0: i96) f64 {
    return @as(f64, @floatFromInt(Io.Clock.awake.now(io).nanoseconds - t0)) / 1e6;
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const io = init.io;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    const args = parseArgs(argv);

    var s = try sys.Sampler.initOpts(gpa, io, .{ .headless = true });

    // Host identity: (boot_id, pid, starttime) names a process unambiguously.
    var boot_id: [36]u8 = @splat('?');
    if (sys.Sampler.readSmallFile("/proc/sys/kernel/random/boot_id", &boot_id)) |b| {
        const tb = std.mem.trim(u8, b, " \n");
        if (tb.len != 36) boot_id = @splat('?');
    }
    var btime: u64 = 0;
    var stat_buf: [64 * 1024]u8 = undefined;
    if (sys.Sampler.readSmallFile("/proc/stat", &stat_buf)) |st| btime = parse.keyNumber(st, "btime") orelse 0;

    const t_first = Io.Clock.awake.now(io).nanoseconds;
    _ = try s.sample(); // baseline: every row of this snapshot is cold
    const first_ms = msSince(io, t_first);
    try Io.sleep(io, .fromMilliseconds(args.interval_ms), .awake);
    const t_second = Io.Clock.awake.now(io).nanoseconds;
    const snap = try s.sample();
    const second_ms = msSince(io, t_second);
    const sampled_at_ms = @divTrunc(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms);

    const a = s.arena.allocator();
    const rows = try a.alloc(core.Row, snap.procs.len);
    for (snap.procs, rows) |p, *r| r.* = .{
        .pid = p.pid,
        .ppid = p.ppid,
        .name = p.name,
        .starttime = p.starttime,
        .state = p.state,
        .threads = p.threads,
        .uid = p.uid,
        .kernel = p.kernel,
        .cpu_pct = if (p.cold) null else p.cpu,
        .mem_private_bytes = p.mem,
        .io_bps = if (p.cold) null else p.disk,
        .io_unknown = p.io_unknown,
    };
    const sel = core.select(rows, args.filter);

    var out_buf: [16 * 1024]u8 = undefined;
    var fw = Io.File.stdout().writer(io, &out_buf);
    const w = &fw.interface;
    try w.print("{{\"schema\":\"{s}\",\"version\":{d},", .{ core.schema_name, core.schema_version });
    try w.print("\"host\":{{\"boot_id\":\"{s}\",\"btime\":{d},\"ncpu\":{d},\"clk_tck\":{d},\"mem_total_bytes\":{d}}},", .{
        boot_id[0..36], btime, s.ncpu, @as(u32, @intFromFloat(core.clk_tck)), snap.mem_total,
    });
    try w.print("\"sampled_at_ms\":{d},\"interval_ms\":{d:.1},\"requested_interval_ms\":{d},", .{ sampled_at_ms, s.dt * 1000.0, args.interval_ms });
    try w.writeAll("\"units\":{\"cpu_pct\":\"percent of the whole machine (all cores = 100) over interval_ms\"," ++
        "\"mem_private_bytes\":\"bytes, statm resident minus shared (private resident memory, ~RssAnon)\"," ++
        "\"io_bps\":\"bytes/s of storage I/O (read_bytes + write_bytes) over interval_ms\"," ++
        "\"starttime_ticks\":\"clock ticks after boot (clk_tck per second); identity together with boot_id and pid\"},");
    try w.writeAll("\"unknown\":{\"cold\":\"no valid previous sample of this (pid, starttime): value not measured\"," ++
        "\"not_readable\":\"/proc/<pid>/io not readable for this user\"},");
    try w.print("\"overhead\":{{\"first_sample_ms\":{d:.2},\"second_sample_ms\":{d:.2},\"self_cpu_ms\":{d:.2},\"procs_scanned\":{d}}},", .{
        first_ms, second_ms, cpuMs(), snap.procs.len,
    });
    const f = args.filter;
    try w.print("\"query\":{{\"sort\":\"{s}\",\"limit\":{d},\"include_kernel\":{}", .{ @tagName(f.sort), f.limit, f.include_kernel });
    if (f.pid) |p| try w.print(",\"pid\":{d}", .{p});
    if (f.min_cpu_pct) |m| try w.print(",\"min_cpu_pct\":{d}", .{m});
    if (f.min_mem_bytes) |m| try w.print(",\"min_mem_bytes\":{d}", .{m});
    if (f.min_io_bps) |m| try w.print(",\"min_io_bps\":{d}", .{m});
    try w.print("}},\"matched\":{d},\"returned\":{d},\"processes\":[", .{ sel.matched, sel.rows.len });
    for (sel.rows, 0..) |r, i| {
        if (i > 0) try w.writeAll(",");
        try core.writeRow(w, r);
    }
    try w.writeAll("]}\n");
    try w.flush();
}
