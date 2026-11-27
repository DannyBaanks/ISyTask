//! "Servicios": systemd units (system or user), listed with
//! `systemctl --output=json` and controlled with start/stop/restart.
//! Every systemctl runs as an async GSubprocess, so the UI never blocks;
//! system units go through polkit, which shows GNOME's password prompt.
const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");

const S = struct {
    const name = 0;
    const desc = 1;
    const state = 2;
    const startup = 3;
    const raw = 4;
    const n = 5;
};

var gpa: std.mem.Allocator = undefined;
var toast: *const fn ([*:0]const u8) void = undefined;
var store: *c.GtkListStore = undefined;
var view: *c.GtkTreeView = undefined;
var user_btn: *c.GtkWidget = undefined;
var busy = false;
var files: std.StringHashMapUnmanaged([:0]const u8) = .empty;
var files_arena: std.heap.ArenaAllocator = undefined;

pub fn build(alloc: std.mem.Allocator, toast_fn: *const fn ([*:0]const u8) void) *c.GtkWidget {
    gpa = alloc;
    toast = toast_fn;
    files_arena = .init(alloc);
    const root = ui.vbox(0);
    const bar = ui.hbox(6);
    c.gtk_widget_set_margin_start(bar, 12);
    c.gtk_widget_set_margin_end(bar, 12);
    c.gtk_widget_set_margin_top(bar, 8);
    c.gtk_widget_set_margin_bottom(bar, 8);

    const sys_btn = c.gtk_toggle_button_new_with_label("Sistema");
    user_btn = c.gtk_toggle_button_new_with_label("Usuario");
    c.gtk_toggle_button_set_group(@ptrCast(@alignCast(user_btn)), @ptrCast(@alignCast(sys_btn)));
    c.gtk_toggle_button_set_active(@ptrCast(@alignCast(sys_btn)), 1);
    const linked = ui.hbox(0);
    c.gtk_widget_add_css_class(linked, "linked");
    c.gtk_box_append(@ptrCast(@alignCast(linked)), sys_btn);
    c.gtk_box_append(@ptrCast(@alignCast(linked)), user_btn);
    ui.connect(user_btn, "toggled", &onScope, null);
    c.gtk_box_append(@ptrCast(@alignCast(bar)), linked);

    const spacer = ui.hbox(0);
    c.gtk_widget_set_hexpand(spacer, 1);
    c.gtk_box_append(@ptrCast(@alignCast(bar)), spacer);
    inline for (.{ .{ "Iniciar", "start" }, .{ "Detener", "stop" }, .{ "Reiniciar", "restart" } }) |b| {
        const btn = c.gtk_button_new_with_label(b[0]);
        ui.connect(btn, "clicked", &onAction, @constCast(@ptrCast(@alignCast(b[1].ptr))));
        c.gtk_box_append(@ptrCast(@alignCast(bar)), btn);
    }
    const reload = c.gtk_button_new_from_icon_name("view-refresh-symbolic");
    c.gtk_widget_set_tooltip_text(reload, "Actualizar");
    ui.connect(reload, "clicked", &onReload, null);
    c.gtk_box_append(@ptrCast(@alignCast(bar)), reload);
    c.gtk_box_append(@ptrCast(@alignCast(root)), bar);

    var types = [_]c.GType{ c.G_TYPE_STRING, c.G_TYPE_STRING, c.G_TYPE_STRING, c.G_TYPE_STRING, c.G_TYPE_STRING };
    store = c.gtk_list_store_newv(S.n, &types);
    c.gtk_tree_sortable_set_sort_column_id(@ptrCast(@alignCast(store)), S.name, c.GTK_SORT_ASCENDING);
    view = @ptrCast(@alignCast(c.gtk_tree_view_new_with_model(@ptrCast(store))));
    c.gtk_tree_view_set_search_column(view, S.name);
    _ = ui.textColumn(view, "Nombre", S.name, S.name, null, false, 240);
    const d = ui.textColumn(view, "Descripción", S.desc, S.desc, null, false, 260);
    c.gtk_tree_view_column_set_expand(d, 1);
    _ = ui.textColumn(view, "Estado", S.state, S.state, null, false, 130);
    _ = ui.textColumn(view, "Tipo de inicio", S.startup, S.startup, null, false, 130);
    c.gtk_box_append(@ptrCast(@alignCast(root)), ui.scrolled(@ptrCast(@alignCast(view))));
    return root;
}

fn userScope() bool {
    return c.gtk_toggle_button_get_active(@ptrCast(@alignCast(user_btn))) != 0;
}

fn spawn(args: []const [*:0]const u8, cb: c.GAsyncReadyCallback, data: ?*anyopaque) bool {
    var argv: [12:null]?[*:0]const u8 = @splat(null);
    var n: usize = 0;
    argv[n] = "systemctl";
    n += 1;
    if (userScope()) {
        argv[n] = "--user";
        n += 1;
    }
    for (args) |a| {
        argv[n] = a;
        n += 1;
    }
    var err: ?*c.GError = null;
    const p = c.g_subprocess_newv(&argv, c.G_SUBPROCESS_FLAGS_STDOUT_PIPE | c.G_SUBPROCESS_FLAGS_STDERR_PIPE, &err);
    if (p == null) {
        if (err) |e| {
            toast(e.message);
            c.g_error_free(e);
        }
        return false;
    }
    c.g_subprocess_communicate_utf8_async(p, null, null, cb, data);
    return true;
}

pub fn refresh() void {
    if (busy) return;
    busy = spawn(&.{ "list-unit-files", "--type=service", "--output=json", "--no-pager" }, &onFiles, null);
}

fn finish(src: ?*c.GObject, res: ?*c.GAsyncResult) ?[*:0]u8 {
    const p: *c.GSubprocess = @ptrCast(@alignCast(src));
    defer c.g_object_unref(p);
    var out: [*c]u8 = null;
    var errout: [*c]u8 = null;
    if (c.g_subprocess_communicate_utf8_finish(p, res, &out, &errout, null) == 0) return null;
    defer c.g_free(errout);
    if (c.g_subprocess_get_exit_status(p) != 0 and errout != null and errout[0] != 0) {
        toast(errout);
    }
    return out;
}

fn onFiles(src: ?*c.GObject, res: ?*c.GAsyncResult, _: ?*anyopaque) callconv(.c) void {
    _ = files_arena.reset(.retain_capacity);
    files = .empty;
    if (finish(src, res)) |out| {
        defer c.g_free(out);
        const a = files_arena.allocator();
        if (std.json.parseFromSlice(std.json.Value, a, std.mem.span(out), .{})) |parsed| {
            if (parsed.value == .array) for (parsed.value.array.items) |v| {
                if (v != .object) continue;
                const unit = str(v, "unit_file") orelse continue;
                const state = str(v, "state") orelse continue;
                files.put(a, a.dupe(u8, unit) catch continue, a.dupeZ(u8, state) catch continue) catch {};
            };
        } else |_| {}
    }
    if (!spawn(&.{ "list-units", "--type=service", "--all", "--output=json", "--no-pager" }, &onUnits, null)) busy = false;
}

fn str(v: std.json.Value, key: []const u8) ?[]const u8 {
    const x = v.object.get(key) orelse return null;
    return if (x == .string) x.string else null;
}

fn startupText(state: []const u8) [:0]const u8 {
    if (std.mem.eql(u8, state, "enabled") or std.mem.eql(u8, state, "enabled-runtime")) return "Automático";
    if (std.mem.eql(u8, state, "disabled")) return "Manual";
    if (std.mem.eql(u8, state, "static")) return "Estático";
    if (std.mem.eql(u8, state, "masked")) return "Deshabilitado";
    if (std.mem.eql(u8, state, "indirect")) return "Indirecto";
    if (std.mem.eql(u8, state, "alias")) return "Alias";
    if (std.mem.eql(u8, state, "generated") or std.mem.eql(u8, state, "transient")) return "Generado";
    return "—";
}

fn onUnits(src: ?*c.GObject, res: ?*c.GAsyncResult, _: ?*anyopaque) callconv(.c) void {
    busy = false;
    const out = finish(src, res) orelse return;
    defer c.g_free(out);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = std.json.parseFromSlice(std.json.Value, a, std.mem.span(out), .{}) catch return;
    if (parsed.value != .array) return;

    // keep the selection across reloads
    var keep: ?[:0]u8 = null;
    if (selectedUnit(a)) |u| keep = u;
    c.gtk_list_store_clear(store);
    for (parsed.value.array.items) |v| {
        if (v != .object) continue;
        const unit = str(v, "unit") orelse continue;
        const active = str(v, "active") orelse "";
        const sub = str(v, "sub") orelse "";
        const load = str(v, "load") orelse "";
        if (std.mem.eql(u8, load, "not-found")) continue;
        const desc = str(v, "description") orelse "";
        var sb: [96]u8 = undefined;
        const state: [:0]const u8 = if (std.mem.eql(u8, sub, "running"))
            "En ejecución"
        else if (std.mem.eql(u8, active, "active"))
            std.fmt.bufPrintSentinel(&sb, "Activo ({s})", .{sub}, 0) catch "Activo"
        else if (std.mem.eql(u8, active, "failed"))
            "Error"
        else if (std.mem.eql(u8, active, "activating"))
            "Iniciando…"
        else if (std.mem.eql(u8, active, "deactivating"))
            "Deteniendo…"
        else
            "Detenido";
        const fs = files.get(unit) orelse "";
        var row: c.GtkTreeIter = undefined;
        c.gtk_list_store_append(store, &row);
        c.gtk_list_store_set(store, &row,
            @as(c_int, S.name), (a.dupeZ(u8, unit) catch continue).ptr,
            @as(c_int, S.desc), (a.dupeZ(u8, desc) catch continue).ptr,
            @as(c_int, S.state), state.ptr,
            @as(c_int, S.startup), startupText(fs).ptr,
            @as(c_int, S.raw), (a.dupeZ(u8, active) catch continue).ptr,
            @as(c_int, -1));
        if (keep) |k| if (std.mem.eql(u8, k, unit)) c.gtk_tree_selection_select_iter(c.gtk_tree_view_get_selection(view), &row);
    }
}

fn selectedUnit(a: std.mem.Allocator) ?[:0]u8 {
    var model: ?*c.GtkTreeModel = null;
    var it: c.GtkTreeIter = undefined;
    if (c.gtk_tree_selection_get_selected(c.gtk_tree_view_get_selection(view), &model, &it) == 0) return null;
    var name: ?[*:0]u8 = null;
    c.gtk_tree_model_get(model, &it, @as(c_int, S.name), &name, @as(c_int, -1));
    const n = name orelse return null;
    defer c.g_free(n);
    return a.dupeZ(u8, std.mem.span(n)) catch null;
}

var unit_buf: [256:0]u8 = @splat(0);

fn onAction(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const verb: [*:0]const u8 = @ptrCast(@alignCast(data));
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const unit = selectedUnit(arena.allocator()) orelse {
        toast("Seleccione un servicio primero");
        return;
    };
    const n = @min(unit.len, unit_buf.len);
    @memset(&unit_buf, 0);
    @memcpy(unit_buf[0..n], unit[0..n]);
    _ = spawn(&.{ verb, &unit_buf }, &onDone, null);
}

fn onDone(src: ?*c.GObject, res: ?*c.GAsyncResult, _: ?*anyopaque) callconv(.c) void {
    if (finish(src, res)) |out| c.g_free(out);
    refresh();
}

fn onScope(_: *c.GtkToggleButton, _: ?*anyopaque) callconv(.c) void {
    refresh();
}

fn onReload(_: *c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    refresh();
}
