//! System sampler: reads /proc and /sys once per tick into a Snapshot.
//! Strings in a Snapshot live in `arena` and are valid until the next sample().
const std = @import("std");
const c = @import("c");
const parse = @import("parse.zig");
const core = @import("metrics_core.zig");
const Io = std.Io;

pub const page_size: u64 = 4096;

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
    starttime: u64 = 0, // clock ticks since boot: (boot_id, pid, starttime) identifies the process
    cold: bool = true, // no valid previous sample: cpu/disk are placeholders, not measurements
    io_unknown: ?core.IoUnknown = null,
    threads: u32,
    nice: i32,
    has_window: bool,
    wm_class: []const u8 = "", // WM_CLASS res_class of its window, if any
    cgroup_app: []const u8 = "", // app id from /proc/<pid>/cgroup (app.slice), Wayland/X11 agnostic
    in_bg_slice: bool = false, // true when in session.slice / background.slice / system.slice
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

pub const GpuBackend = enum { amdgpu, intel, nvidia, generic };

pub const Gpu = struct {
    card: []const u8 = "", // e.g. "card1"
    driver: []const u8 = "", // e.g. "amdgpu", "i915", "nvidia"
    backend: GpuBackend = .generic,
    hwmon_dir: [128]u8 = @splat(0), // e.g. "/sys/class/drm/card2/device/hwmon/hwmon10"
    name: [128]u8 = @splat(0),
    util: f64 = 0,
    has_util: bool = false,
    freq_mhz: ?f64 = null,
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


pub const Sampler = struct {
    gpa: std.mem.Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    prev: core.Tracker = .{},
    prev_cpu: []parse.CpuTimes,
    ncpu: usize,
    users: std.AutoHashMapUnmanaged(u32, [:0]const u8) = .empty,
    disks: std.ArrayList(Disk) = .empty,
    nics: std.ArrayList(Nic) = .empty,
    gpus: std.ArrayList(Gpu) = .empty,
    has_nvidia: bool = false,
    cpu_model: [:0]const u8 = "CPU",
    last_ns: i96 = 0,
    dt: f64 = 1.0,
    snap: Snapshot = .{},
    win_pids: std.AutoHashMapUnmanaged(i32, WinClass) = .empty,
    x11: ?X11 = null,
    buf: []u8,
    self_uid: u32,
    headless: bool = false,

    pub const Options = struct {
        /// Processes, CPU and memory only: no X11, no disks/NICs/GPUs, no cmdline.
        headless: bool = false,
    };

    pub fn init(gpa: std.mem.Allocator, io: Io) !Sampler {
        return initOpts(gpa, io, .{});
    }

    pub fn initOpts(gpa: std.mem.Allocator, io: Io, opts: Options) !Sampler {
        const ncpu = std.Thread.getCpuCount() catch 1;
        var s: Sampler = .{
            .gpa = gpa,
            .io = io,
            .arena = .init(gpa),
            .prev_cpu = try gpa.alloc(parse.CpuTimes, ncpu + 1),
            .ncpu = ncpu,
            .buf = try gpa.alloc(u8, 1 << 20),
            .self_uid = @intCast(c.getuid()),
            .headless = opts.headless,
        };
        @memset(s.prev_cpu, .{});
        try s.loadUsers();
        if (opts.headless) return s;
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
        try s.discoverGpus();
    }

    fn isCardDir(name: []const u8) bool {
        if (!std.mem.startsWith(u8, name, "card") or name.len <= 4) return false;
        for (name[4..]) |ch| {
            if (ch < '0' or ch > '9') return false;
        }
        return true;
    }

    pub fn readSmallFile(path: []const u8, out: []u8) ?[]u8 {
        var z: [256]u8 = undefined;
        const pz = std.fmt.bufPrintSentinel(&z, "{s}", .{path}, 0) catch return null;
        const fd = c.open(pz.ptr, c.O_RDONLY | c.O_CLOEXEC);
        if (fd < 0) return null;
        defer _ = c.close(fd);
        var len: usize = 0;
        while (len < out.len) {
            const n = c.read(fd, out[len..].ptr, out.len - len);
            if (n < 0) return null;
            if (n == 0) break;
            len += @intCast(n);
        }
        return out[0..len];
    }

    fn loadPciIds(gpa: std.mem.Allocator) ?[]u8 {
        for ([_][:0]const u8{ "/usr/share/misc/pci.ids", "/usr/share/hwdata/pci.ids" }) |p| {
            const fd = c.open(p.ptr, c.O_RDONLY | c.O_CLOEXEC);
            if (fd < 0) continue;
            defer _ = c.close(fd);
            var list: std.ArrayList(u8) = .empty;
            var chunk: [16384]u8 = undefined;
            while (true) {
                const n = c.read(fd, &chunk, chunk.len);
                if (n <= 0) break;
                list.appendSlice(gpa, chunk[0..@intCast(n)]) catch {
                    list.deinit(gpa);
                    return null;
                };
            }
            return list.toOwnedSlice(gpa) catch null;
        }
        return null;
    }

    fn findHwmon(io: Io, dev_dir: []const u8, out: *[128]u8) void {
        var p: [192]u8 = undefined;
        const hp = std.fmt.bufPrint(&p, "{s}/hwmon", .{dev_dir}) catch return;
        var dir = Io.Dir.openDirAbsolute(io, hp, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            if (!std.mem.startsWith(u8, e.name, "hwmon")) continue;
            _ = std.fmt.bufPrint(out, "{s}/{s}", .{ hp, e.name }) catch return;
            return;
        }
    }

    fn discoverGpus(s: *Sampler) !void {
        var drm = Io.Dir.openDirAbsolute(s.io, "/sys/class/drm", .{ .iterate = true }) catch return;
        defer drm.close(s.io);
        var cards: std.ArrayList([]const u8) = .empty;
        defer {
            for (cards.items) |name| s.gpa.free(name);
            cards.deinit(s.gpa);
        }
        var it = drm.iterate();
        while (try it.next(s.io)) |e| {
            if (isCardDir(e.name)) try cards.append(s.gpa, try s.gpa.dupe(u8, e.name));
        }
        if (cards.items.len == 0) return;
        std.mem.sort([]const u8, cards.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);

        const pci_ids = loadPciIds(s.gpa);
        defer if (pci_ids) |buf| s.gpa.free(buf);

        for (cards.items) |card| {
            var p: [256]u8 = undefined;
            var tmp: [2048]u8 = undefined;
            const dev_dir = std.fmt.bufPrint(&p, "/sys/class/drm/{s}/device", .{card}) catch continue;
            var uev_path: [256]u8 = undefined;
            const uev_txt = readSmallFile(std.fmt.bufPrint(&uev_path, "{s}/uevent", .{dev_dir}) catch continue, &tmp) orelse continue;
            const driver = parse.ueventValue(uev_txt, "DRIVER") orelse "";
            // Skip pure virtual/framebuffer drivers with no hardware metrics
            if (std.mem.eql(u8, driver, "simpledrm") or std.mem.eql(u8, driver, "vkms") or
                std.mem.eql(u8, driver, "bochs-drm") or std.mem.eql(u8, driver, "virtio-pci") or
                std.mem.eql(u8, driver, "qxl") or std.mem.eql(u8, driver, "vmwgfx")) continue;

            var vbuf: [32]u8 = undefined;
            var dbuf: [32]u8 = undefined;
            var vp: [256]u8 = undefined;
            var dp: [256]u8 = undefined;
            const vendor_raw = std.mem.trim(u8, readSmallFile(std.fmt.bufPrint(&vp, "{s}/vendor", .{dev_dir}) catch "", &vbuf) orelse "", " \n\r");
            const device_raw = std.mem.trim(u8, readSmallFile(std.fmt.bufPrint(&dp, "{s}/device", .{dev_dir}) catch "", &dbuf) orelse "", " \n\r");
            const vendor_hex = if (std.mem.startsWith(u8, vendor_raw, "0x")) vendor_raw[2..] else vendor_raw;
            const device_hex = if (std.mem.startsWith(u8, device_raw, "0x")) device_raw[2..] else device_raw;

            const backend: GpuBackend = if (std.mem.eql(u8, driver, "amdgpu") or std.ascii.eqlIgnoreCase(vendor_hex, "1002"))
                .amdgpu
            else if (std.mem.eql(u8, driver, "i915") or std.mem.eql(u8, driver, "xe") or std.ascii.eqlIgnoreCase(vendor_hex, "8086"))
                .intel
            else if (std.mem.eql(u8, driver, "nvidia"))
                .nvidia
            else
                .generic;

            var g: Gpu = .{
                .card = try s.gpa.dupe(u8, card),
                .driver = try s.gpa.dupe(u8, driver),
                .backend = backend,
            };
            findHwmon(s.io, dev_dir, &g.hwmon_dir);

            // Resolve display name: product_name -> pci.ids -> vendor fallback
            var name_buf: [128]u8 = undefined;
            var pp: [256]u8 = undefined;
            const prod = if (readSmallFile(std.fmt.bufPrint(&pp, "{s}/product_name", .{dev_dir}) catch "", &name_buf)) |raw|
                std.mem.trim(u8, raw, " \n\r")
            else
                "";
            const resolved: []const u8 = if (prod.len > 0)
                prod
            else if (pci_ids != null and vendor_hex.len == 4 and device_hex.len == 4)
                parse.pciIdsLookup(pci_ids.?, vendor_hex, device_hex, &name_buf) orelse switch (backend) {
                    .amdgpu => "AMD GPU",
                    .intel => "Intel GPU",
                    .nvidia => "NVIDIA GPU",
                    .generic => "GPU",
                }
            else switch (backend) {
                .amdgpu => "AMD GPU",
                .intel => "Intel GPU",
                .nvidia => "NVIDIA GPU",
                .generic => "GPU",
            };
            const n = @min(resolved.len, g.name.len - 1);
            @memcpy(g.name[0..n], resolved[0..n]);

            if (backend == .nvidia) s.has_nvidia = true;
            try s.gpus.append(s.gpa, g);
        }
        s.sampleGpus();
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
        if (!s.headless) {
            s.sampleDisks();
            s.sampleNets();
            s.sampleGpus();
        }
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
        var proc = try Io.Dir.openDirAbsolute(s.io, "/proc", .{ .iterate = true });
        defer proc.close(s.io);
        var it = proc.iterate();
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
            if (!kernel and !s.headless) {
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

            // One delta implementation (metrics_core) for the GUI and the headless interface.
            // The GUI keeps showing a cold row as 0 % / 0 B/s; `cold` says it is not a measurement.
            const d = try s.prev.observe(s.gpa, pid, .{ .ticks = st.ticks, .io = io_total, .start = st.starttime }, s.dt, s.ncpu);
            const cpu: f64 = d.cpu_pct orelse 0;
            const disk: ?f64 = if (io_total == null) null else (d.io_bps orelse 0);

            var cgroup_app: []const u8 = "";
            var in_bg_slice = false;
            if (!kernel) {
                if (s.read(std.fmt.bufPrint(&p, "/proc/{d}/cgroup", .{pid}) catch continue)) |cg_txt| {
                    var cg_buf: [128]u8 = undefined;
                    const cg = parse.parseCgroup(cg_txt, &cg_buf);
                    if (cg.slice == .app and cg.app_id.len > 0) {
                        cgroup_app = try a.dupe(u8, cg.app_id);
                    } else if (cg.slice == .session or cg.slice == .background or cg.slice == .system) {
                        in_bg_slice = true;
                    }
                }
            }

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
                .starttime = st.starttime,
                .cold = d.cold(),
                .io_unknown = d.io_unknown,
                .threads = st.threads,
                .nice = st.nice,
                .has_window = s.win_pids.contains(pid),
                .wm_class = if (s.win_pids.getPtr(pid)) |wc| try a.dupe(u8, wc.slice()) else "",
                .cgroup_app = cgroup_app,
                .in_bg_slice = in_bg_slice,
                .kernel = kernel,
            });
        }
        // forget exited pids so a reused pid never inherits old counters
        try s.prev.endTick(s.gpa);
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

    fn readSysU64(s: *Sampler, path: []const u8) ?u64 {
        const txt = s.read(path) orelse return null;
        return std.fmt.parseInt(u64, std.mem.trim(u8, txt, " \t\n\r"), 10) catch null;
    }

    fn readHwmon(s: *Sampler, g: *Gpu) void {
        const hw = std.mem.sliceTo(&g.hwmon_dir, 0);
        if (hw.len == 0) return;
        var p: [192]u8 = undefined;
        if (s.readSysU64(std.fmt.bufPrint(&p, "{s}/temp1_input", .{hw}) catch "")) |mc| {
            g.temp = @as(f64, @floatFromInt(mc)) / 1000.0;
        }
        if (s.readSysU64(std.fmt.bufPrint(&p, "{s}/power1_average", .{hw}) catch "") orelse
            s.readSysU64(std.fmt.bufPrint(&p, "{s}/power1_input", .{hw}) catch "")) |uw|
        {
            g.power = @as(f64, @floatFromInt(uw)) / 1e6;
        }
    }

    /// Synchronous native sysfs sampling for AMD (amdgpu), Intel (i915/xe), and generic DRM GPUs.
    /// Zero subprocesses, zero NVIDIA dependency.
    pub fn sampleGpus(s: *Sampler) void {
        var p: [192]u8 = undefined;
        for (s.gpus.items) |*g| {
            if (g.backend == .nvidia) continue; // updated asynchronously via nvidia-smi if present
            const dev = std.fmt.bufPrint(&p, "/sys/class/drm/{s}/device", .{g.card}) catch continue;
            var fp: [224]u8 = undefined;
            g.has_util = false;
            g.freq_mhz = null;
            g.temp = null;
            g.power = null;

            if (s.readSysU64(std.fmt.bufPrint(&fp, "{s}/gpu_busy_percent", .{dev}) catch "")) |busy| {
                g.util = @min(100.0, @as(f64, @floatFromInt(busy)));
                g.has_util = true;
            } else if (g.backend == .intel) {
                // Intel i915/xe: estimate activity from current vs max GPU clock when busy % is unavailable unprivileged.
                const act = s.readSysU64(std.fmt.bufPrint(&fp, "/sys/class/drm/{s}/gt/gt0/rps_act_freq_mhz", .{g.card}) catch "") orelse
                    s.readSysU64(std.fmt.bufPrint(&fp, "/sys/class/drm/{s}/gt_act_freq_mhz", .{g.card}) catch "");
                const max = s.readSysU64(std.fmt.bufPrint(&fp, "/sys/class/drm/{s}/gt/gt0/rps_max_freq_mhz", .{g.card}) catch "") orelse
                    s.readSysU64(std.fmt.bufPrint(&fp, "/sys/class/drm/{s}/gt_max_freq_mhz", .{g.card}) catch "");
                if (act) |a_mhz| {
                    g.freq_mhz = @floatFromInt(a_mhz);
                    if (max) |m_mhz| if (m_mhz > 0) {
                        g.util = @min(100.0, 100.0 * @as(f64, @floatFromInt(a_mhz)) / @as(f64, @floatFromInt(m_mhz)));
                        g.has_util = true;
                    };
                }
            }

            // Dedicated VRAM (amdgpu / Intel Arc / discrete); fallback to GTT for integrated AMD APUs if VRAM is 0.
            var v_used = s.readSysU64(std.fmt.bufPrint(&fp, "{s}/mem_info_vram_used", .{dev}) catch "") orelse 0;
            var v_total = s.readSysU64(std.fmt.bufPrint(&fp, "{s}/mem_info_vram_total", .{dev}) catch "") orelse 0;
            if (v_total == 0) {
                v_used = s.readSysU64(std.fmt.bufPrint(&fp, "{s}/mem_info_gtt_used", .{dev}) catch "") orelse 0;
                v_total = s.readSysU64(std.fmt.bufPrint(&fp, "{s}/mem_info_gtt_total", .{dev}) catch "") orelse 0;
            }
            g.mem_used = @floatFromInt(v_used);
            g.mem_total = @floatFromInt(v_total);

            s.readHwmon(g);
            g.valid = g.has_util or g.mem_total > 0 or g.temp != null or g.power != null;
        }
    }

    /// Parse the output of nvidia-smi (fetched asynchronously by the UI) and update NVIDIA GPU entries.
    pub fn setNvidiaGpus(s: *Sampler, out: []const u8) bool {
        var lines = std.mem.splitScalar(u8, out, '\n');
        var updated = false;
        for (s.gpus.items) |*g| {
            if (g.backend != .nvidia) continue;
            while (lines.next()) |line| {
                const trimmed = std.mem.trim(u8, line, " \r\t");
                if (trimmed.len == 0) continue;
                const parsed = parse.nvidiaLine(trimmed) orelse continue;
                g.util = parsed.util;
                g.has_util = true;
                g.mem_used = parsed.mem_used_mib * 1048576.0;
                g.mem_total = parsed.mem_total_mib * 1048576.0;
                g.temp = parsed.temp;
                g.power = parsed.power;
                g.valid = true;
                g.name = @splat(0);
                const n = @min(parsed.name.len, g.name.len - 1);
                @memcpy(g.name[0..n], parsed.name[0..n]);
                updated = true;
                break;
            }
        }
        return updated;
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
