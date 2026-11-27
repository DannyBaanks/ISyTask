//! Pure parsers for /proc and /sys text, plus Windows-style number formatting.
//! No I/O, no GTK: everything here is unit-tested with `zig build test`.
const std = @import("std");

pub const ProcStat = struct {
    comm: []const u8,
    state: u8,
    ppid: i32,
    ticks: u64, // utime + stime
    nice: i32,
    threads: u32,
    starttime: u64,
};

/// /proc/<pid>/stat. `comm` may contain spaces and ')' so we split on the LAST ')'.
pub fn procStat(buf: []const u8) ?ProcStat {
    const open = std.mem.indexOfScalar(u8, buf, '(') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, buf, ')') orelse return null;
    if (close < open or close + 2 >= buf.len) return null;
    var it = std.mem.tokenizeScalar(u8, buf[close + 2 ..], ' ');
    var f: [20][]const u8 = undefined;
    var n: usize = 0;
    while (it.next()) |tok| : (n += 1) {
        if (n == f.len) break;
        f[n] = tok;
    }
    if (n < 20) return null;
    // indices relative to the field after ')': 0=state 1=ppid 11=utime 12=stime 16=nice 17=threads 19=starttime
    return .{
        .comm = buf[open + 1 .. close],
        .state = f[0][0],
        .ppid = std.fmt.parseInt(i32, f[1], 10) catch return null,
        .ticks = (std.fmt.parseInt(u64, f[11], 10) catch return null) +
            (std.fmt.parseInt(u64, f[12], 10) catch return null),
        .nice = std.fmt.parseInt(i32, f[16], 10) catch 0,
        .threads = std.fmt.parseInt(u32, f[17], 10) catch 1,
        .starttime = std.fmt.parseInt(u64, f[19], 10) catch 0,
    };
}

/// /proc/<pid>/statm -> private resident pages (resident - shared).
pub fn statmPrivatePages(buf: []const u8) u64 {
    var it = std.mem.tokenizeAny(u8, buf, " \n");
    _ = it.next() orelse return 0;
    const res = std.fmt.parseInt(u64, it.next() orelse return 0, 10) catch return 0;
    const shared = std.fmt.parseInt(u64, it.next() orelse return 0, 10) catch return 0;
    return res -| shared;
}

/// First number after `key` in "Key:  123 ..." line-oriented files (status, io, meminfo).
pub fn keyNumber(buf: []const u8, key: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, buf, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        var it = std.mem.tokenizeAny(u8, line[key.len..], " \t:");
        return std.fmt.parseInt(u64, it.next() orelse return null, 10) catch null;
    }
    return null;
}

pub const CpuTimes = struct { total: u64 = 0, idle: u64 = 0 };

/// One "cpu..." line of /proc/stat.
pub fn cpuLine(line: []const u8) ?CpuTimes {
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    const head = it.next() orelse return null;
    if (!std.mem.startsWith(u8, head, "cpu")) return null;
    var ct: CpuTimes = .{};
    var i: usize = 0;
    while (it.next()) |tok| : (i += 1) {
        if (i >= 8) break; // guest/guest_nice are already counted in user/nice
        const v = std.fmt.parseInt(u64, tok, 10) catch return null;
        ct.total += v;
        if (i == 3 or i == 4) ct.idle += v; // idle + iowait
    }
    return ct;
}

pub const DiskStat = struct { name: []const u8, sectors_read: u64, sectors_written: u64, io_ms: u64 };

pub fn diskLine(line: []const u8) ?DiskStat {
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    var f: [13][]const u8 = undefined;
    var n: usize = 0;
    while (it.next()) |tok| : (n += 1) {
        if (n == f.len) break;
        f[n] = tok;
    }
    if (n < 13) return null;
    return .{
        .name = f[2],
        .sectors_read = std.fmt.parseInt(u64, f[5], 10) catch return null,
        .sectors_written = std.fmt.parseInt(u64, f[9], 10) catch return null,
        .io_ms = std.fmt.parseInt(u64, f[12], 10) catch return null,
    };
}

pub const NetStat = struct { name: []const u8, rx: u64, tx: u64 };

pub fn netLine(line: []const u8) ?NetStat {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    const name = std.mem.trim(u8, line[0..colon], " ");
    var it = std.mem.tokenizeScalar(u8, line[colon + 1 ..], ' ');
    var f: [9][]const u8 = undefined;
    var n: usize = 0;
    while (it.next()) |tok| : (n += 1) {
        if (n == f.len) break;
        f[n] = tok;
    }
    if (n < 9) return null;
    return .{
        .name = name,
        .rx = std.fmt.parseInt(u64, f[0], 10) catch return null,
        .tx = std.fmt.parseInt(u64, f[8], 10) catch return null,
    };
}

pub const Gpu = struct {
    name: []const u8,
    util: f64,
    mem_used_mib: f64,
    mem_total_mib: f64,
    temp: ?f64,
    power: ?f64,
};

/// One line of `nvidia-smi --query-gpu=name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw --format=csv,noheader,nounits`
pub fn nvidiaLine(line: []const u8) ?Gpu {
    var it = std.mem.splitScalar(u8, line, ',');
    var f: [6][]const u8 = undefined;
    var n: usize = 0;
    while (it.next()) |tok| : (n += 1) {
        if (n == f.len) break;
        f[n] = std.mem.trim(u8, tok, " \r");
    }
    if (n < 6) return null;
    return .{
        .name = f[0],
        .util = std.fmt.parseFloat(f64, f[1]) catch 0,
        .mem_used_mib = std.fmt.parseFloat(f64, f[2]) catch 0,
        .mem_total_mib = std.fmt.parseFloat(f64, f[3]) catch 0,
        .temp = std.fmt.parseFloat(f64, f[4]) catch null,
        .power = std.fmt.parseFloat(f64, f[5]) catch null,
    };
}

pub const CgroupSlice = enum(u8) { app, session, background, system, other };
pub const CgroupInfo = struct {
    slice: CgroupSlice = .other,
    app_id: []const u8 = "",
};

fn hexVal(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

/// Unescape systemd's \xHH sequences (e.g. \x2d -> '-') into `out`.
pub fn unescapeCgroup(raw: []const u8, out: []u8) []const u8 {
    var i: usize = 0;
    var w: usize = 0;
    while (i < raw.len and w < out.len) {
        if (i + 3 < raw.len and raw[i] == '\\' and raw[i + 1] == 'x') {
            if (hexVal(raw[i + 2])) |hi| {
                if (hexVal(raw[i + 3])) |lo| {
                    out[w] = (hi << 4) | lo;
                    w += 1;
                    i += 4;
                    continue;
                }
            }
        }
        out[w] = raw[i];
        w += 1;
        i += 1;
    }
    return out[0..w];
}

fn isHexOrDash(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| {
        if (!((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f') or (ch >= 'A' and ch <= 'F') or ch == '-')) return false;
    }
    return true;
}

/// Extract the application identifier from a systemd unit name inside app.slice.
/// Examples:
///   app-gnome-brave\x2dbrowser-1158455.scope       -> brave-browser
///   app-com.google.Chrome-897390.scope             -> com.google.Chrome
///   app-flatpak-com.spotify.Client-12345.scope     -> com.spotify.Client
///   app-org.gnome.Terminal.slice                   -> org.gnome.Terminal
///   snap.firefox.firefox-1234abcd.scope            -> firefox
pub fn cgroupUnitAppId(unit: []const u8, out: []u8) ?[]const u8 {
    if (std.mem.startsWith(u8, unit, "vte-spawn-") or std.mem.startsWith(u8, unit, "tmux-spawn-")) return null;
    var s = unescapeCgroup(unit, out);
    if (std.mem.startsWith(u8, s, "snap.")) {
        const rest = s[5..];
        const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return null;
        return if (dot > 0) rest[0..dot] else null;
    }
    if (!std.mem.startsWith(u8, s, "app-")) return null;
    if (std.mem.startsWith(u8, s, "app-gnome-session-manager")) return null;
    s = s[4..];
    // strip launcher prefix if present
    for ([_][]const u8{ "gnome-", "flatpak-", "kde-", "dbus-" }) |pfx| {
        if (std.mem.startsWith(u8, s, pfx) and s.len > pfx.len) {
            s = s[pfx.len..];
            break;
        }
    }
    // strip unit type suffix
    for ([_][]const u8{ ".scope", ".service", ".slice" }) |suf| {
        if (std.mem.endsWith(u8, s, suf)) {
            s = s[0 .. s.len - suf.len];
            break;
        }
    }
    // strip @autostart / @... instance
    if (std.mem.indexOfScalar(u8, s, '@')) |at| s = s[0..at];
    // strip trailing random/PID instance suffix "-12345" or "-<uuid>"
    if (std.mem.lastIndexOfScalar(u8, s, '-')) |dash| {
        const tail = s[dash + 1 ..];
        if (tail.len > 0 and isHexOrDash(tail)) {
            // UUIDs have multiple dashes; peel while last segment is hex/digits
            var cut = dash;
            while (cut > 0) {
                if (std.mem.lastIndexOfScalar(u8, s[0..cut], '-')) |prev| {
                    const seg = s[prev + 1 .. cut];
                    if (seg.len >= 4 and isHexOrDash(seg)) {
                        cut = prev;
                        continue;
                    }
                }
                break;
            }
            if (cut > 0) s = s[0..cut];
        }
    }
    return if (s.len > 0) s else null;
}

/// Parse /proc/<pid>/cgroup (v2 unified or v1 systemd) to classify the process
/// natively without talking to X11 or a Wayland compositor.
pub fn parseCgroup(txt: []const u8, out: []u8) CgroupInfo {
    var path: []const u8 = "";
    var lines = std.mem.splitScalar(u8, txt, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (std.mem.startsWith(u8, trimmed, "0::")) {
            path = trimmed[3..];
            break;
        }
        if (path.len == 0) {
            if (std.mem.indexOf(u8, trimmed, ":name=systemd:")) |idx| {
                path = trimmed[idx + ":name=systemd:".len ..];
            }
        }
    }
    if (path.len == 0) return .{};
    if (std.mem.indexOf(u8, path, "/system.slice/") != null or std.mem.endsWith(u8, path, "/system.slice")) {
        return .{ .slice = .system };
    }
    if (std.mem.indexOf(u8, path, "/background.slice/") != null) {
        return .{ .slice = .background };
    }
    if (std.mem.indexOf(u8, path, "/session.slice/") != null) {
        return .{ .slice = .session };
    }
    if (std.mem.indexOf(u8, path, "/app.slice/")) |idx| {
        const tail = path[idx + "/app.slice/".len ..];
        if (tail.len == 0) return .{ .slice = .other };
        // Could be "app-foo.scope" or "app-org.gnome.Terminal.slice/gnome-terminal-server.service"
        // or "app-org.gnome.Terminal.slice/tmux-spawn-xxx.scope"
        if (std.mem.indexOfScalar(u8, tail, '/')) |slash| {
            const parent = tail[0..slash];
            const leaf = tail[slash + 1 ..];
            if (std.mem.startsWith(u8, parent, "app-gnome\\x2dsession\\x2dmanager") or std.mem.startsWith(u8, parent, "app-gnome-session-manager")) {
                return .{ .slice = .session };
            }
            // Interactive CLI shells/sessions spawned inside a terminal are NOT GUI apps.
            if (std.mem.startsWith(u8, leaf, "vte-spawn-") or std.mem.startsWith(u8, leaf, "tmux-spawn-")) {
                return .{ .slice = .other };
            }
            if (cgroupUnitAppId(leaf, out)) |id| return .{ .slice = .app, .app_id = id };
            if (cgroupUnitAppId(parent, out)) |id| return .{ .slice = .app, .app_id = id };
            return .{ .slice = .background };
        }
        if (cgroupUnitAppId(tail, out)) |id| return .{ .slice = .app, .app_id = id };
        return .{ .slice = .background };
    }
    return .{ .slice = .other };
}

/// Extract a value for `KEY=VAL` from a sysfs uevent file.
pub fn ueventValue(txt: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, txt, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (std.mem.startsWith(u8, trimmed, key) and trimmed.len > key.len and trimmed[key.len] == '=') {
            return trimmed[key.len + 1 ..];
        }
    }
    return null;
}

/// Look up a PCI vendor:device pair (4-char lowercase hex, without "0x") in pci.ids text.
/// Writes a concise display name into `out` and returns the slice, or null if not found.
pub fn pciIdsLookup(pci_ids: []const u8, vendor_hex: []const u8, device_hex: []const u8, out: []u8) ?[]const u8 {
    var in_vendor = false;
    var vendor_name: []const u8 = "";
    var lines = std.mem.splitScalar(u8, pci_ids, '\n');
    while (lines.next()) |raw| {
        if (raw.len == 0 or raw[0] == '#') continue;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (line[0] != '\t') {
            if (in_vendor) break;
            if (line.len >= 6 and std.ascii.eqlIgnoreCase(line[0..4], vendor_hex) and line[4] == ' ') {
                in_vendor = true;
                vendor_name = std.mem.trim(u8, line[4..], " \t");
            }
        } else if (in_vendor and (line.len < 2 or line[1] != '\t')) {
            if (line.len >= 7 and std.ascii.eqlIgnoreCase(line[1..5], device_hex) and line[5] == ' ') {
                const dev_name = std.mem.trim(u8, line[5..], " \t");
                // If device name has a friendly bracketed marketing name like "AD107M [GeForce RTX 4050]", prefer it.
                const clean_dev = blk: {
                    if (std.mem.indexOfScalar(u8, dev_name, '[')) |lb| {
                        if (std.mem.indexOfScalarPos(u8, dev_name, lb + 1, ']')) |rb| {
                            if (rb > lb + 1) break :blk dev_name[lb + 1 .. rb];
                        }
                    }
                    break :blk dev_name;
                };
                const short_vendor = if (std.mem.indexOf(u8, vendor_name, "NVIDIA") != null)
                    "NVIDIA"
                else if (std.mem.indexOf(u8, vendor_name, "AMD") != null or std.mem.indexOf(u8, vendor_name, "Advanced Micro") != null)
                    "AMD"
                else if (std.mem.indexOf(u8, vendor_name, "Intel") != null)
                    "Intel"
                else
                    vendor_name;
                return std.fmt.bufPrint(out, "{s} {s}", .{ short_vendor, clean_dev }) catch null;
            }
        }
    }
    return null;
}

/// /etc/passwd line -> (name, uid)
pub fn passwdLine(line: []const u8) ?struct { name: []const u8, uid: u32 } {
    var it = std.mem.splitScalar(u8, line, ':');
    const name = it.next() orelse return null;
    _ = it.next() orelse return null;
    const uid = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    return .{ .name = name, .uid = uid };
}

/// Group key for kernel threads: "kworker/u32:5-events" -> "kworker".
pub fn kernelGroupName(comm: []const u8) []const u8 {
    const cut = std.mem.indexOfAny(u8, comm, "/:") orelse comm.len;
    return if (cut == 0) comm else comm[0..cut];
}

// ------------------------------------------------------------------ format
/// Spanish-Windows decimals use a comma: "12,5".
fn comma(s: []u8) []u8 {
    for (s) |*ch| {
        if (ch.* == '.') ch.* = ',';
    }
    return s;
}

pub fn pct(buf: []u8, v: f64) [:0]const u8 {
    const s = std.fmt.bufPrintSentinel(buf, "{d:.1} %", .{v}, 0) catch return "?";
    _ = comma(s);
    return s;
}

/// Process memory column, always MB like Windows.
pub fn mb(buf: []u8, n: u64) [:0]const u8 {
    const v = @as(f64, @floatFromInt(n)) / (1024.0 * 1024.0);
    const s = std.fmt.bufPrintSentinel(buf, "{d:.1} MB", .{v}, 0) catch return "?";
    _ = comma(s);
    return s;
}

/// Bytes with an adaptive unit: "512 KB", "3,4 GB".
pub fn bytes(buf: []u8, n: f64) [:0]const u8 {
    const units = [_][]const u8{ "B", "KB", "MB", "GB", "TB" };
    var v = n;
    var u: usize = 0;
    while (v >= 1024 and u + 1 < units.len) : (u += 1) v /= 1024;
    const s = (if (u == 0)
        std.fmt.bufPrintSentinel(buf, "{d:.0} {s}", .{ v, units[u] }, 0)
    else
        std.fmt.bufPrintSentinel(buf, "{d:.1} {s}", .{ v, units[u] }, 0)) catch return "?";
    _ = comma(s);
    return s;
}

pub fn rate(buf: []u8, bytes_per_s: f64) [:0]const u8 {
    var tmp: [32]u8 = undefined;
    const b = bytes(&tmp, bytes_per_s);
    return std.fmt.bufPrintSentinel(buf, "{s}/s", .{b}, 0) catch "?";
}

/// Network uses bits per second like Windows: "Kbps", "Mbps".
pub fn bits(buf: []u8, bytes_per_s: f64) [:0]const u8 {
    var v = bytes_per_s * 8;
    const units = [_][]const u8{ "bps", "Kbps", "Mbps", "Gbps" };
    var u: usize = 0;
    while (v >= 1000 and u + 1 < units.len) : (u += 1) v /= 1000;
    const s = std.fmt.bufPrintSentinel(buf, "{d:.1} {s}", .{ v, units[u] }, 0) catch return "?";
    _ = comma(s);
    return s;
}

/// Uptime "d:hh:mm:ss" like the CPU page in Windows.
pub fn uptime(buf: []u8, secs: u64) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{d}:{d:0>2}:{d:0>2}:{d:0>2}", .{
        secs / 86400, (secs / 3600) % 24, (secs / 60) % 60, secs % 60,
    }, 0) catch "?";
}

/// Windows heat-map background for a 0..100 load value (null = no tint).
pub fn heat(v: f64) ?[:0]const u8 {
    if (v < 0.5) return null;
    if (v < 5) return "rgba(255,196,0,0.12)";
    if (v < 15) return "rgba(255,196,0,0.25)";
    if (v < 35) return "rgba(255,170,0,0.38)";
    if (v < 60) return "rgba(255,140,0,0.50)";
    return "rgba(255,90,0,0.62)";
}

// ------------------------------------------------------------------- tests
const t = std.testing;

test "procStat handles spaces and parens in comm" {
    const line = "1234 (Web Content (x)) S 1000 1234 1234 0 -1 4194560 100 0 0 0 250 50 0 0 20 0 31 0 98765 1000 200 18446744073709551615";
    const s = procStat(line).?;
    try t.expectEqualStrings("Web Content (x)", s.comm);
    try t.expectEqual(@as(u8, 'S'), s.state);
    try t.expectEqual(@as(i32, 1000), s.ppid);
    try t.expectEqual(@as(u64, 300), s.ticks);
    try t.expectEqual(@as(i32, 0), s.nice);
    try t.expectEqual(@as(u32, 31), s.threads);
    try t.expectEqual(@as(u64, 98765), s.starttime);
}

test "procStat rejects truncated input" {
    try t.expect(procStat("12 (x) S 1") == null);
    try t.expect(procStat("garbage") == null);
}

test "statm private pages saturates" {
    try t.expectEqual(@as(u64, 70), statmPrivatePages("500 100 30 1 0 50 0\n"));
    try t.expectEqual(@as(u64, 0), statmPrivatePages("500 10 30 1 0 50 0\n"));
}

test "keyNumber reads status, io and meminfo" {
    try t.expectEqual(@as(?u64, 1000), keyNumber("Name:\tbash\nUid:\t1000\t1000\t1000\t1000\n", "Uid:"));
    try t.expectEqual(@as(?u64, 4096), keyNumber("rchar: 1\nread_bytes: 4096\nwrite_bytes: 0\n", "read_bytes:"));
    try t.expectEqual(@as(?u64, 16000000), keyNumber("MemTotal:       16000000 kB\n", "MemTotal:"));
    try t.expect(keyNumber("a: 1\n", "b:") == null);
}

test "cpuLine sums the first 8 fields, idle = idle + iowait" {
    const c = cpuLine("cpu  100 5 50 800 20 3 2 0 7 0").?;
    try t.expectEqual(@as(u64, 980), c.total);
    try t.expectEqual(@as(u64, 820), c.idle);
    try t.expect(cpuLine("intr 1 2 3") == null);
}

test "diskLine and netLine" {
    const d = diskLine(" 259       0 nvme0n1 1000 0 2048 10 500 0 4096 20 0 777 30 0 0 0 0").?;
    try t.expectEqualStrings("nvme0n1", d.name);
    try t.expectEqual(@as(u64, 2048), d.sectors_read);
    try t.expectEqual(@as(u64, 4096), d.sectors_written);
    try t.expectEqual(@as(u64, 777), d.io_ms);
    const n = netLine("  wlo1: 123456 10 0 0 0 0 0 0 654321 20 0 0 0 0 0 0").?;
    try t.expectEqualStrings("wlo1", n.name);
    try t.expectEqual(@as(u64, 123456), n.rx);
    try t.expectEqual(@as(u64, 654321), n.tx);
}

test "nvidiaLine tolerates [N/A]" {
    const g = nvidiaLine("NVIDIA GeForce RTX 4050 Laptop GPU, 7, 5171, 6141, 56, [N/A]").?;
    try t.expectEqualStrings("NVIDIA GeForce RTX 4050 Laptop GPU", g.name);
    try t.expectEqual(@as(f64, 7), g.util);
    try t.expectEqual(@as(?f64, 56), g.temp);
    try t.expect(g.power == null);
}

test "kernel thread group names" {
    try t.expectEqualStrings("kworker", kernelGroupName("kworker/u32:5-events"));
    try t.expectEqualStrings("ksoftirqd", kernelGroupName("ksoftirqd/3"));
    try t.expectEqualStrings("rcu_preempt", kernelGroupName("rcu_preempt"));
}

test "formatting uses comma decimals and adaptive units" {
    var b: [64]u8 = undefined;
    try t.expectEqualStrings("12,5 %", pct(&b, 12.5));
    try t.expectEqualStrings("1,5 MB", mb(&b, 1572864));
    try t.expectEqualStrings("512 B", bytes(&b, 512));
    try t.expectEqualStrings("2,0 KB", bytes(&b, 2048));
    try t.expectEqualStrings("1,0 MB/s", rate(&b, 1048576));
    try t.expectEqualStrings("8,0 Kbps", bits(&b, 1000));
    try t.expectEqualStrings("1:02:03:04", uptime(&b, 86400 + 2 * 3600 + 3 * 60 + 4));
    try t.expect(heat(0) == null);
}

test "parseCgroup classifies apps, terminals, session and system slices" {
    var buf: [128]u8 = undefined;
    const g1 = parseCgroup("0::/user.slice/user-1000.slice/user@1000.service/app.slice/app-gnome-brave\\x2dbrowser-1158455.scope\n", &buf);
    try t.expectEqual(CgroupSlice.app, g1.slice);
    try t.expectEqualStrings("brave-browser", g1.app_id);

    const g2 = parseCgroup("0::/user.slice/user-1000.slice/user@1000.service/app.slice/app-com.google.Chrome-897390.scope\n", &buf);
    try t.expectEqual(CgroupSlice.app, g2.slice);
    try t.expectEqualStrings("com.google.Chrome", g2.app_id);

    const g3 = parseCgroup("0::/user.slice/user-1000.slice/user@1000.service/app.slice/app-org.gnome.Terminal.slice/gnome-terminal-server.service\n", &buf);
    try t.expectEqual(CgroupSlice.app, g3.slice);
    try t.expectEqualStrings("org.gnome.Terminal", g3.app_id);

    // Processes inside tmux/vte inside Terminal are CLI processes, not GUI apps
    const g4 = parseCgroup("0::/user.slice/user-1000.slice/user@1000.service/app.slice/app-org.gnome.Terminal.slice/tmux-spawn-1a9c11a1-a1e3-4365-b00e-c6c629a7a9dc.scope\n", &buf);
    try t.expectEqual(CgroupSlice.other, g4.slice);
    try t.expectEqualStrings("", g4.app_id);

    const g5 = parseCgroup("0::/user.slice/user-1000.slice/user@1000.service/app.slice/snap.firefox.firefox-1234abcd.scope\n", &buf);
    try t.expectEqual(CgroupSlice.app, g5.slice);
    try t.expectEqualStrings("firefox", g5.app_id);

    const g6 = parseCgroup("0::/user.slice/user-1000.slice/user@1000.service/session.slice/pipewire.service\n", &buf);
    try t.expectEqual(CgroupSlice.session, g6.slice);

    const g7 = parseCgroup("0::/user.slice/user-1000.slice/user@1000.service/background.slice/tracker-miner-fs-3.service\n", &buf);
    try t.expectEqual(CgroupSlice.background, g7.slice);

    const g8 = parseCgroup("0::/system.slice/docker.service\n", &buf);
    try t.expectEqual(CgroupSlice.system, g8.slice);
}

test "ueventValue and pciIdsLookup" {
    const uev = "DRIVER=amdgpu\nPCI_CLASS=30000\nPCI_SLOT_NAME=0000:06:00.0\n";
    try t.expectEqualStrings("amdgpu", ueventValue(uev, "DRIVER").?);
    try t.expectEqualStrings("0000:06:00.0", ueventValue(uev, "PCI_SLOT_NAME").?);
    try t.expect(ueventValue(uev, "MISSING") == null);

    const sample_ids =
        "# PCI IDs\n" ++
        "1002  Advanced Micro Devices, Inc. [AMD/ATI]\n" ++
        "\t1900  Phoenix3\n" ++
        "10de  NVIDIA Corporation\n" ++
        "\t28a1  AD107M [GeForce RTX 4050 Max-Q / Mobile]\n" ++
        "8086  Intel Corporation\n" ++
        "\t9a49  TigerLake-LP GT2 [Iris Xe Graphics]\n";
    var out: [128]u8 = undefined;
    try t.expectEqualStrings("AMD Phoenix3", pciIdsLookup(sample_ids, "1002", "1900", &out).?);
    try t.expectEqualStrings("NVIDIA GeForce RTX 4050 Max-Q / Mobile", pciIdsLookup(sample_ids, "10de", "28a1", &out).?);
    try t.expectEqualStrings("Intel Iris Xe Graphics", pciIdsLookup(sample_ids, "8086", "9a49", &out).?);
    try t.expect(pciIdsLookup(sample_ids, "9999", "0000", &out) == null);
}
