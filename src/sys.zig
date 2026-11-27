//! System sampler: reads /proc and /sys once per tick into a Snapshot.
//! Strings in a Snapshot live in `arena` and are valid until the next sample().
const std = @import("std");
const c = @import("c");
const parse = @import("parse.zig");
const Io = std.Io;

pub const page_size: u64 = 4096;
const clk_tck: f64 = 100.0; // USER_HZ on Linux is always 100 for /proc

pub const Section = enum(u8) { apps = 0, background = 1, system = 2 };

pub const Proc = struct {
    pid: i32,
    ppid: i32,
    name: [:0]const u8, // display executable name
    group: [:0]const u8, // grouping key (exe name; kernel threads collapse)
    exe: [:0]const u8,
    cmdline: [:0]const u8,
    user: [:0]const u8,
    uid: u32,
    state: u8,
    cpu: f64, // % of the whole machine
    mem: u64, // private bytes
    disk: ?f64, // bytes/s, null when /proc/<pid>/io is not readable
    threads: u32,
    nice: i32,
    has_window: bool,
    wm_class: []const u8 = "", // WM_CLASS res_class of its window, if any
    kernel: bool,

    pub fn section(p: Proc) Section {
        if (p.has_window) return .apps;
        if (p.kernel or p.uid < 1000) return .system;
        return .background;
    }
};

pub const Disk = struct {
    name: []const u8,
    model: []const u8,
    capacity: u64,
    ssd: ?bool = null, // null: kernel did not say
    active: f64 = 0,
    read_bps: f64 = 0,
    write_bps: f64 = 0,
    prev: ?parse.DiskStat = null,
};

pub const Nic = struct {
    name: []const u8,
    wifi: bool,
    up: bool = false,
    rx_bps: f64 = 0,
    tx_bps: f64 = 0,
    addr: [64]u8 = @splat(0),
    prev_rx: u64 = 0,
    prev_tx: u64 = 0,
    have_prev: bool = false,
};

pub const Gpu = struct {
    name: [128]u8 = @splat(0),
    util: f64 = 0,
    mem_used: f64 = 0,
    mem_total: f64 = 0,
    temp: ?f64 = null,
    power: ?f64 = null,
    valid: bool = false,
};

pub const Snapshot = struct {
    procs: []Proc = &.{},
    cpu_total: f64 = 0,
    cores: []f64 = &.{},
    freq_ghz: f64 = 0,
    max_ghz: f64 = 0,
    uptime_s: u64 = 0,
    n_threads: u64 = 0,
    mem_total: u64 = 0,
    mem_avail: u64 = 0,
    mem_cached: u64 = 0,
    swap_total: u64 = 0,
    swap_free: u64 = 0,
    committed: u64 = 0,
    commit_limit: u64 = 0,
};

const Prev = struct { ticks: u64, io: ?u64, start: u64 };

pub const Sampler = struct {
    gpa: std.mem.Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    prev: std.AutoHashMapUnmanaged(i32, Prev) = .empty,
    prev_cpu: []parse.CpuTimes,
    ncpu: usize,
    users: std.AutoHashMapUnmanaged(u32, [:0]const u8) = .empty,
    disks: std.ArrayList(Disk) = .empty,
    nics: std.ArrayList(Nic) = .empty,
    gpu: Gpu = .{},
    cpu_model: [:0]const u8 = "CPU",
    last_ns: i96 = 0,
    dt: f64 = 1.0,
    snap: Snapshot = .{},
    win_pids: std.AutoHashMapUnmanaged(i32, WinClass) = .empty,
    x11: ?X11 = null,
    buf: []u8,
    self_uid: u32,

    pub fn init(gpa: std.mem.Allocator, io: Io) !Sampler {
        const ncpu = std.Thread.getCpuCount() catch 1;
        var s: Sampler = .{
            .gpa = gpa,
            .io = io,
            .arena = .init(gpa),
            .prev_cpu = try gpa.alloc(parse.CpuTimes, ncpu + 1),
            .ncpu = ncpu,
            .buf = try gpa.alloc(u8, 1 << 20),
            .self_uid = @intCast(c.getuid()),
        };
        @memset(s.prev_cpu, .{});
        try s.loadUsers();
        try s.discoverDevices();
        s.cpu_model = try s.readCpuModel();
        s.x11 = X11.open();
        return s;
    }

    /// Whole small file into the shared buffer. libc open/read on purpose:
    /// /proc/<pid>/io of non-dumpable processes fails at read() with EACCES,
    /// which std.Io treats as "unexpected errno" and logs on stderr.
    fn read(s: *Sampler, path: []const u8) ?[]u8 {
        var z: [256]u8 = undefined;
        const pz = std.fmt.bufPrintSentinel(&z, "{s}", .{path}, 0) catch return null;
        const fd = c.open(pz.ptr, c.O_RDONLY | c.O_CLOEXEC);
        if (fd < 0) return null;
        defer _ = c.close(fd);
        var len: usize = 0;
        while (len < s.buf.len) {
            const n = c.read(fd, s.buf[len..].ptr, s.buf.len - len);
            if (n < 0) return null;
            if (n == 0) break;
            len += @intCast(n);
        }
        return s.buf[0..len];
    }

    fn readCpuModel(s: *Sampler) ![:0]const u8 {
        const txt = s.read("/proc/cpuinfo") orelse return "CPU";
        var lines = std.mem.splitScalar(u8, txt, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "model name")) {
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse break;
                return try s.gpa.dupeZ(u8, std.mem.trim(u8, line[colon + 1 ..], " \t"));
            }
        }
        return "CPU";
    }

    fn loadUsers(s: *Sampler) !void {
        const txt = s.read("/etc/passwd") orelse return;
        var lines = std.mem.splitScalar(u8, txt, '\n');
        while (lines.next()) |line| {
            const e = parse.passwdLine(line) orelse continue;
            const gop = try s.users.getOrPut(s.gpa, e.uid);
            if (!gop.found_existing) gop.value_ptr.* = try s.gpa.dupeZ(u8, e.name);
        }
    }

    fn discoverDevices(s: *Sampler) !void {
        var link: [512]u8 = undefined;
        var block = Io.Dir.openDirAbsolute(s.io, "/sys/block", .{ .iterate = true }) catch return;
        defer block.close(s.io);
        var it = block.iterate();
        while (try it.next(s.io)) |e| {
            const n = block.readLink(s.io, e.name, &link) catch continue;
            if (std.mem.indexOf(u8, link[0..n], "/virtual/") != null) continue;
            var p: [256]u8 = undefined;
            const name = try s.gpa.dupe(u8, e.name);
            const model_path = std.fmt.bufPrint(&p, "/sys/block/{s}/device/model", .{e.name}) catch continue;
            const model = try s.gpa.dupe(u8, std.mem.trim(u8, s.read(model_path) orelse name, " \n"));
            const size_path = std.fmt.bufPrint(&p, "/sys/block/{s}/size", .{e.name}) catch continue;
            const sectors = std.fmt.parseInt(u64, std.mem.trim(u8, s.read(size_path) orelse "0", " \n"), 10) catch 0;
            const rot_path = std.fmt.bufPrint(&p, "/sys/block/{s}/queue/rotational", .{e.name}) catch continue;
            const ssd: ?bool = if (s.read(rot_path)) |r| std.mem.trim(u8, r, " \n").len > 0 and std.mem.trim(u8, r, " \n")[0] == '0' else null;
            try s.disks.append(s.gpa, .{ .name = name, .model = model, .capacity = sectors * 512, .ssd = ssd });
        }
        var net = Io.Dir.openDirAbsolute(s.io, "/sys/class/net", .{ .iterate = true }) catch return;
        defer net.close(s.io);
        var nit = net.iterate();
        while (try nit.next(s.io)) |e| {
            var p: [256]u8 = undefined;
            const dev = std.fmt.bufPrint(&p, "{s}/device", .{e.name}) catch continue;
            net.access(s.io, dev, .{}) catch continue; // virtual NICs have no device/
            const wl = std.fmt.bufPrint(&p, "{s}/wireless", .{e.name}) catch continue;
            const wifi = if (net.access(s.io, wl, .{})) |_| true else |_| false;
            try s.nics.append(s.gpa, .{ .name = try s.gpa.dupe(u8, e.name), .wifi = wifi });
        }
    }

    fn userName(s: *Sampler, uid: u32) [:0]const u8 {
        if (s.users.get(uid)) |n| return n;
        // no passwd entry (containers, snaps, DynamicUser): show the number
        var b: [16]u8 = undefined;
        const txt = std.fmt.bufPrint(&b, "{d}", .{uid}) catch return "?";
        const owned = s.gpa.dupeZ(u8, txt) catch return "?";
        s.users.put(s.gpa, uid, owned) catch return owned;
        return owned;
    }

    pub fn sample(s: *Sampler) !*const Snapshot {
        _ = s.arena.reset(.retain_capacity);
        const a = s.arena.allocator();
        const now = Io.Clock.awake.now(s.io).nanoseconds;
        if (s.last_ns != 0) s.dt = @max(0.05, @as(f64, @floatFromInt(now - s.last_ns)) / 1e9);
        s.last_ns = now;

        var snap: Snapshot = .{};
        try s.sampleCpu(a, &snap);
        s.sampleMem(&snap);
        if (s.x11) |*x| x.pids(s.gpa, &s.win_pids);
        snap.procs = try s.sampleProcs(a, &snap);
        s.sampleDisks();
        s.sampleNets();
        if (s.read("/proc/uptime")) |u| {
            var it = std.mem.tokenizeAny(u8, u, " .");
            snap.uptime_s = std.fmt.parseInt(u64, it.next() orelse "0", 10) catch 0;
        }
        s.snap = snap;
        return &s.snap;
    }

    fn sampleCpu(s: *Sampler, a: std.mem.Allocator, snap: *Snapshot) !void {
        snap.cores = try a.alloc(f64, s.ncpu);
        @memset(snap.cores, 0);
        const txt = s.read("/proc/stat") orelse return;
        var lines = std.mem.splitScalar(u8, txt, '\n');
        var idx: usize = 0;
        while (lines.next()) |line| : (idx += 1) {
            if (idx > s.ncpu) break;
            const ct = parse.cpuLine(line) orelse break;
            const p = s.prev_cpu[idx];
            const dt = ct.total -| p.total;
            const di = ct.idle -| p.idle;
            const busy: f64 = if (dt == 0) 0 else 100.0 * @as(f64, @floatFromInt(dt -| di)) / @as(f64, @floatFromInt(dt));
            s.prev_cpu[idx] = ct;
            if (idx == 0) snap.cpu_total = busy else snap.cores[idx - 1] = busy;
        }
        var sum: f64 = 0;
        var n: f64 = 0;
        for (0..s.ncpu) |i| {
            var p: [96]u8 = undefined;
            const path = std.fmt.bufPrint(&p, "/sys/devices/system/cpu/cpu{d}/cpufreq/scaling_cur_freq", .{i}) catch continue;
            const v = std.fmt.parseFloat(f64, std.mem.trim(u8, s.read(path) orelse continue, " \n")) catch continue;
            sum += v;
            n += 1;
        }
        if (n > 0) snap.freq_ghz = sum / n / 1e6;
        if (s.read("/sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq")) |m|
            snap.max_ghz = (std.fmt.parseFloat(f64, std.mem.trim(u8, m, " \n")) catch 0) / 1e6;
    }

    fn sampleMem(s: *Sampler, snap: *Snapshot) void {
        const m = s.read("/proc/meminfo") orelse return;
        const k = struct {
            fn v(txt: []const u8, key: []const u8) u64 {
                return (parse.keyNumber(txt, key) orelse 0) * 1024;
            }
        }.v;
        snap.mem_total = k(m, "MemTotal:");
        snap.mem_avail = k(m, "MemAvailable:");
        snap.mem_cached = k(m, "Cached:") + k(m, "Buffers:");
        snap.swap_total = k(m, "SwapTotal:");
        snap.swap_free = k(m, "SwapFree:");
        snap.committed = k(m, "Committed_AS:");
        snap.commit_limit = k(m, "CommitLimit:");
    }

    fn sampleProcs(s: *Sampler, a: std.mem.Allocator, snap: *Snapshot) ![]Proc {
        var list: std.ArrayList(Proc) = .empty;
        var seen: std.AutoHashMapUnmanaged(i32, void) = .empty;
        var proc = try Io.Dir.openDirAbsolute(s.io, "/proc", .{ .iterate = true });
        defer proc.close(s.io);
        var it = proc.iterate();
        const total_ticks = s.dt * clk_tck * @as(f64, @floatFromInt(s.ncpu));
        while (try it.next(s.io)) |e| {
            const pid = std.fmt.parseInt(i32, e.name, 10) catch continue;
            var p: [64]u8 = undefined;
            const stat_txt = s.read(std.fmt.bufPrint(&p, "/proc/{d}/stat", .{pid}) catch continue) orelse continue;
            const st = parse.procStat(stat_txt) orelse continue;
            const comm = try a.dupe(u8, st.comm);
            const kernel = pid == 2 or st.ppid == 2;

            const statm = s.read(std.fmt.bufPrint(&p, "/proc/{d}/statm", .{pid}) catch continue) orelse "";
            const mem = parse.statmPrivatePages(statm) * page_size;

            const status = s.read(std.fmt.bufPrint(&p, "/proc/{d}/status", .{pid}) catch continue) orelse "";
            const uid: u32 = @intCast(parse.keyNumber(status, "Uid:") orelse 0);

            const own = uid == s.self_uid or s.self_uid == 0;
            const io_txt = if (own) s.read(std.fmt.bufPrint(&p, "/proc/{d}/io", .{pid}) catch continue) else null;
            var io_total: ?u64 = null;
            if (io_txt) |txt| io_total = (parse.keyNumber(txt, "read_bytes:") orelse 0) + (parse.keyNumber(txt, "write_bytes:") orelse 0);

            var cmd: [:0]const u8 = "";
            if (!kernel) {
                if (s.read(std.fmt.bufPrint(&p, "/proc/{d}/cmdline", .{pid}) catch continue)) |raw| {
                    const trimmed = std.mem.trimEnd(u8, raw, "\x00");
                    const owned = try a.dupeZ(u8, trimmed);
                    // NULs separate argv; newlines/tabs inside an argument
                    // (multi-line prompts) would make the row grow.
                    for (owned) |*ch| {
                        if (ch.* < 0x20) ch.* = ' ';
                    }
                    cmd = owned;
                }
            }
            var exe: [:0]const u8 = "";
            var link: [512]u8 = undefined;
            // libc readlink: non-dumpable processes give EACCES, which std.Io
            // reports as "unexpected errno" on stderr in Debug builds.
            if (!kernel and own) {
                const lp = std.fmt.bufPrintSentinel(&p, "/proc/{d}/exe", .{pid}, 0) catch continue;
                const n = c.readlink(lp.ptr, &link, link.len);
                if (n > 0) exe = try a.dupeZ(u8, std.mem.trimEnd(u8, link[0..@intCast(n)], " (deleted)"));
            }
            // comm is cut at 15 bytes; the exe basename is the real name then.
            var name: []const u8 = comm;
            if (exe.len > 0 and comm.len >= 15) name = std.fs.path.basename(exe);
            const group: []const u8 = if (kernel) parse.kernelGroupName(comm) else name;

            const gop = try s.prev.getOrPut(s.gpa, pid);
            var cpu: f64 = 0;
            var disk: ?f64 = if (io_total == null) null else 0;
            if (gop.found_existing and gop.value_ptr.start == st.starttime) {
                cpu = 100.0 * @as(f64, @floatFromInt(st.ticks -| gop.value_ptr.ticks)) / total_ticks;
                if (io_total) |now_io| if (gop.value_ptr.io) |old| {
                    disk = @as(f64, @floatFromInt(now_io -| old)) / s.dt;
                };
            }
            gop.value_ptr.* = .{ .ticks = st.ticks, .io = io_total, .start = st.starttime };
            try seen.put(a, pid, {});

            snap.n_threads += st.threads;
            try list.append(a, .{
                .pid = pid,
                .ppid = st.ppid,
                .name = try a.dupeZ(u8, name),
                .group = try a.dupeZ(u8, group),
                .exe = exe,
                .cmdline = cmd,
                .user = s.userName(uid),
                .uid = uid,
                .state = st.state,
                .cpu = @min(100.0, cpu),
                .mem = mem,
                .disk = disk,
                .threads = st.threads,
                .nice = st.nice,
                .has_window = s.win_pids.contains(pid),
                .wm_class = if (s.win_pids.getPtr(pid)) |wc| try a.dupe(u8, wc.slice()) else "",
                .kernel = kernel,
            });
        }
        // forget exited pids so a reused pid never inherits old counters
        var pit = s.prev.iterator();
        var dead: std.ArrayList(i32) = .empty;
        while (pit.next()) |kv| {
            if (!seen.contains(kv.key_ptr.*)) try dead.append(a, kv.key_ptr.*);
        }
        for (dead.items) |pid| _ = s.prev.remove(pid);
        return list.items;
    }

    fn sampleDisks(s: *Sampler) void {
        const txt = s.read("/proc/diskstats") orelse return;
        var lines = std.mem.splitScalar(u8, txt, '\n');
        while (lines.next()) |line| {
            const d = parse.diskLine(line) orelse continue;
            for (s.disks.items) |*disk| {
                if (!std.mem.eql(u8, disk.name, d.name)) continue;
                if (disk.prev) |old| {
                    disk.active = @min(100.0, @as(f64, @floatFromInt(d.io_ms -| old.io_ms)) / (s.dt * 10.0));
                    disk.read_bps = @as(f64, @floatFromInt((d.sectors_read -| old.sectors_read) * 512)) / s.dt;
                    disk.write_bps = @as(f64, @floatFromInt((d.sectors_written -| old.sectors_written) * 512)) / s.dt;
                }
                disk.prev = .{ .name = "", .sectors_read = d.sectors_read, .sectors_written = d.sectors_written, .io_ms = d.io_ms };
            }
        }
    }

    fn sampleNets(s: *Sampler) void {
        const txt = s.read("/proc/net/dev") orelse return;
        var lines = std.mem.splitScalar(u8, txt, '\n');
        while (lines.next()) |line| {
            const n = parse.netLine(line) orelse continue;
            for (s.nics.items) |*nic| {
                if (!std.mem.eql(u8, nic.name, n.name)) continue;
                if (nic.have_prev) {
                    nic.rx_bps = @as(f64, @floatFromInt(n.rx -| nic.prev_rx)) / s.dt;
                    nic.tx_bps = @as(f64, @floatFromInt(n.tx -| nic.prev_tx)) / s.dt;
                }
                nic.prev_rx = n.rx;
                nic.prev_tx = n.tx;
                nic.have_prev = true;
            }
        }
        for (s.nics.items) |*nic| {
            var p: [128]u8 = undefined;
            const path = std.fmt.bufPrint(&p, "/sys/class/net/{s}/operstate", .{nic.name}) catch continue;
            nic.up = std.mem.startsWith(u8, s.read(path) orelse "", "up");
            nic.addr = @splat(0);
        }
        var ifa: ?*c.struct_ifaddrs = null;
        if (c.getifaddrs(&ifa) != 0) return;
        defer c.freeifaddrs(ifa);
        var cur = ifa;
        while (cur) |e| : (cur = e.ifa_next) {
            const sa = e.ifa_addr orelse continue;
            if (sa.*.sa_family != c.AF_INET) continue;
            const ifname = std.mem.span(e.ifa_name);
            for (s.nics.items) |*nic| {
                if (!std.mem.eql(u8, nic.name, ifname)) continue;
                const sin: *const c.struct_sockaddr_in = @ptrCast(@alignCast(sa));
                _ = c.inet_ntop(c.AF_INET, &sin.sin_addr, &nic.addr, nic.addr.len);
            }
        }
    }

    /// Parse the output of nvidia-smi (fetched asynchronously by the UI).
    pub fn setGpu(s: *Sampler, out: []const u8) void {
        var lines = std.mem.splitScalar(u8, out, '\n');
        const line = lines.next() orelse return;
        const g = parse.nvidiaLine(line) orelse {
            s.gpu.valid = false;
            return;
        };
        s.gpu = .{ .util = g.util, .mem_used = g.mem_used_mib * 1048576, .mem_total = g.mem_total_mib * 1048576, .temp = g.temp, .power = g.power, .valid = true };
        const n = @min(g.name.len, s.gpu.name.len - 1);
        @memcpy(s.gpu.name[0..n], g.name[0..n]);
    }
};

pub const WinClass = struct {
    buf: [48]u8 = undefined,
    len: u8 = 0,
    pub fn slice(w: *const WinClass) []const u8 {
        return w.buf[0..w.len];
    }
};

/// PIDs owning a top-level window, through libX11 (_NET_CLIENT_LIST + _NET_WM_PID).
/// Under Wayland XOpenDisplay may still reach XWayland, which only knows X clients;
/// that is fine: native Wayland apps simply fall into "segundo plano".
const X11 = struct {
    dpy: *c.Display,
    root: c.Window,
    a_list: c.Atom,
    a_pid: c.Atom,

    fn ignore(_: ?*c.Display, _: [*c]c.XErrorEvent) callconv(.c) c_int {
        return 0; // a window can vanish between list and query: never abort
    }

    fn open() ?X11 {
        const dpy = c.XOpenDisplay(null) orelse return null;
        _ = c.XSetErrorHandler(&ignore);
        return .{
            .dpy = dpy,
            .root = c.XDefaultRootWindow(dpy),
            .a_list = c.XInternAtom(dpy, "_NET_CLIENT_LIST", 0),
            .a_pid = c.XInternAtom(dpy, "_NET_WM_PID", 0),
        };
    }

    fn prop(x: *X11, win: c.Window, atom: c.Atom, out: []c_ulong) usize {
        var typ: c.Atom = 0;
        var fmt: c_int = 0;
        var n: c_ulong = 0;
        var after: c_ulong = 0;
        var data: [*c]u8 = null;
        if (c.XGetWindowProperty(x.dpy, win, atom, 0, 4096, 0, c.AnyPropertyType, &typ, &fmt, &n, &after, &data) != 0) return 0;
        if (data == null) return 0;
        defer _ = c.XFree(data);
        if (fmt != 32) return 0;
        const arr: [*]const c_ulong = @ptrCast(@alignCast(data));
        const k = @min(@as(usize, @intCast(n)), out.len);
        @memcpy(out[0..k], arr[0..k]);
        return k;
    }

    fn pids(x: *X11, gpa: std.mem.Allocator, set: *std.AutoHashMapUnmanaged(i32, WinClass)) void {
        set.clearRetainingCapacity();
        var wins: [1024]c_ulong = undefined;
        const n = x.prop(x.root, x.a_list, &wins);
        for (wins[0..n]) |w| {
            var pid: [1]c_ulong = undefined;
            if (x.prop(w, x.a_pid, &pid) != 1) continue;
            var wc: WinClass = .{};
            var hint: c.XClassHint = .{ .res_name = null, .res_class = null };
            if (c.XGetClassHint(x.dpy, w, &hint) != 0) {
                if (hint.res_class) |cls| {
                    const span = std.mem.span(cls);
                    const k = @min(span.len, wc.buf.len);
                    @memcpy(wc.buf[0..k], span[0..k]);
                    wc.len = @intCast(k);
                }
                if (hint.res_class) |p| _ = c.XFree(p);
                if (hint.res_name) |p| _ = c.XFree(p);
            }
            set.put(gpa, @intCast(pid[0]), wc) catch {};
        }
    }
};
