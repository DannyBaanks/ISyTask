//! "Aplicaciones de inicio": XDG autostart entries with an on/off switch.
//! Disabling never deletes anything: it writes a user override in
//! ~/.config/autostart/<file>.desktop with X-GNOME-Autostart-enabled=false,
//! which is exactly what GNOME's own tools do.
const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");

const Entry = struct {
    basename: [:0]const u8,
    path: [:0]u8,
    name: [:0]const u8,
};

var gpa: std.mem.Allocator = undefined;
var toast: *const fn ([*:0]const u8) void = undefined;
var group: *c.GtkWidget = undefined;
var rows: std.ArrayList(*c.GtkWidget) = .empty;
var loading = false;

pub fn build(alloc: std.mem.Allocator, toast_fn: *const fn ([*:0]const u8) void) *c.GtkWidget {
    gpa = alloc;
    toast = toast_fn;
    const page = c.adw_preferences_page_new();
    group = c.adw_preferences_group_new();
    c.adw_preferences_group_set_title(@ptrCast(@alignCast(group)), "Aplicaciones que se inician con la sesión");
    c.adw_preferences_group_set_description(@ptrCast(@alignCast(group)), "Desactivar crea una copia en ~/.config/autostart con X-GNOME-Autostart-enabled=false. No se borra ningún archivo.");
    c.adw_preferences_page_add(@ptrCast(@alignCast(page)), @ptrCast(@alignCast(group)));
    refresh();
    return page;
}

fn userDir(buf: []u8) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/autostart", .{std.mem.span(c.g_get_user_config_dir())}, 0) catch "";
}

pub fn refresh() void {
    for (rows.items) |r| c.adw_preferences_group_remove(@ptrCast(@alignCast(group)), r);
    rows.clearRetainingCapacity();

    // basename -> path, user dir first so its overrides win
    var seen: std.StringArrayHashMapUnmanaged([:0]u8) = .empty;
    defer seen.deinit(gpa);
    var ub: [512]u8 = undefined;
    scanDir(userDir(&ub), &seen);
    const sys_dirs = c.g_get_system_config_dirs();
    var i: usize = 0;
    while (sys_dirs[i] != null) : (i += 1) {
        var b: [512]u8 = undefined;
        const d = std.fmt.bufPrintSentinel(&b, "{s}/autostart", .{std.mem.span(sys_dirs[i])}, 0) catch continue;
        scanDir(d, &seen);
    }

    loading = true;
    defer loading = false;
    var it = seen.iterator();
    while (it.next()) |kv| addRow(kv.key_ptr.*, kv.value_ptr.*);
    if (rows.items.len == 0) {
        const r = c.adw_action_row_new();
        c.adw_preferences_row_set_title(@ptrCast(@alignCast(r)), "No hay aplicaciones de inicio");
        c.adw_preferences_group_add(@ptrCast(@alignCast(group)), r);
        rows.append(gpa, r) catch {};
    }
}

fn scanDir(dir: [:0]const u8, seen: *std.StringArrayHashMapUnmanaged([:0]u8)) void {
    const d = c.g_dir_open(dir.ptr, 0, null) orelse return;
    defer c.g_dir_close(d);
    while (c.g_dir_read_name(d)) |n| {
        const name = std.mem.span(n);
        if (!std.mem.endsWith(u8, name, ".desktop") or seen.contains(name)) continue;
        const key = gpa.dupeZ(u8, name) catch continue;
        const path = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ dir, name }, 0) catch continue;
        seen.put(gpa, key, path) catch {};
    }
}

fn addRow(basename: []const u8, path: [:0]u8) void {
    const kf = c.g_key_file_new();
    defer c.g_key_file_free(kf);
    if (c.g_key_file_load_from_file(kf, path.ptr, c.G_KEY_FILE_KEEP_TRANSLATIONS, null) == 0) return;
    const grp = "Desktop Entry";
    if (c.g_key_file_get_boolean(kf, grp, "NoDisplay", null) != 0) return;
    if (c.g_key_file_has_key(kf, grp, "OnlyShowIn", null) != 0) {
        const only = c.g_key_file_get_string(kf, grp, "OnlyShowIn", null);
        defer c.g_free(only);
        if (only == null or std.mem.indexOf(u8, std.mem.span(only), "GNOME") == null) return;
    }
    const name = c.g_key_file_get_locale_string(kf, grp, "Name", null, null) orelse return;
    defer c.g_free(name);
    const comment = c.g_key_file_get_locale_string(kf, grp, "Comment", null, null);
    defer c.g_free(comment);
    const exec = c.g_key_file_get_string(kf, grp, "Exec", null);
    defer c.g_free(exec);
    const icon = c.g_key_file_get_string(kf, grp, "Icon", null);
    defer c.g_free(icon);
    var enabled = c.g_key_file_get_boolean(kf, grp, "Hidden", null) == 0;
    if (c.g_key_file_has_key(kf, grp, "X-GNOME-Autostart-enabled", null) != 0 and
        c.g_key_file_get_boolean(kf, grp, "X-GNOME-Autostart-enabled", null) == 0) enabled = false;

    const row = c.adw_switch_row_new();
    c.adw_preferences_row_set_use_markup(@ptrCast(@alignCast(row)), 0);
    c.adw_preferences_row_set_title(@ptrCast(@alignCast(row)), name);
    const sub = if (comment != null) comment else exec;
    if (sub != null) c.adw_action_row_set_subtitle(@ptrCast(@alignCast(row)), sub);
    c.adw_action_row_set_subtitle_lines(@ptrCast(@alignCast(row)), 1);
    const img = if (icon != null and icon[0] == '/')
        c.gtk_image_new_from_file(icon)
    else
        c.gtk_image_new_from_icon_name(if (icon != null) icon else "application-x-executable");
    c.gtk_image_set_pixel_size(@ptrCast(@alignCast(img)), 32);
    c.adw_action_row_add_prefix(@ptrCast(@alignCast(row)), img);
    c.adw_switch_row_set_active(@ptrCast(@alignCast(row)), @intFromBool(enabled));

    const e = gpa.create(Entry) catch return;
    e.* = .{
        .basename = gpa.dupeZ(u8, basename) catch return,
        .path = path,
        .name = gpa.dupeZ(u8, std.mem.span(name)) catch return,
    };
    ui.connect(row, "notify::active", &onToggle, e);
    c.adw_preferences_group_add(@ptrCast(@alignCast(group)), row);
    rows.append(gpa, row) catch {};
}

fn onToggle(row: *c.AdwSwitchRow, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    if (loading) return;
    const e: *Entry = @ptrCast(@alignCast(data));
    const on = c.adw_switch_row_get_active(row) != 0;
    const kf = c.g_key_file_new();
    defer c.g_key_file_free(kf);
    var err: ?*c.GError = null;
    if (c.g_key_file_load_from_file(kf, e.path.ptr, c.G_KEY_FILE_KEEP_COMMENTS | c.G_KEY_FILE_KEEP_TRANSLATIONS, &err) == 0) {
        report(err);
        return;
    }
    c.g_key_file_set_boolean(kf, "Desktop Entry", "X-GNOME-Autostart-enabled", @intFromBool(on));
    if (on and c.g_key_file_has_key(kf, "Desktop Entry", "Hidden", null) != 0)
        c.g_key_file_set_boolean(kf, "Desktop Entry", "Hidden", 0);

    var ub: [512]u8 = undefined;
    const dir = userDir(&ub);
    _ = c.g_mkdir_with_parents(dir.ptr, 0o700);
    const dest = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ dir, e.basename }, 0) catch return;
    if (c.g_key_file_save_to_file(kf, dest.ptr, &err) == 0) {
        report(err);
        return;
    }
    e.path = dest;
    var b: [256]u8 = undefined;
    const msg = std.fmt.bufPrintSentinel(&b, "«{s}» {s} al iniciar sesión", .{ e.name, if (on) "se iniciará" else "ya no se iniciará" }, 0) catch return;
    toast(msg.ptr);
}

fn report(err: ?*c.GError) void {
    if (err) |e| {
        toast(e.message);
        c.g_error_free(e);
    }
}
