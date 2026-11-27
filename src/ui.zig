//! Small GTK helpers shared by every page.
const std = @import("std");
const c = @import("c");

pub fn connect(obj: anytype, sig: [*:0]const u8, cb: anytype, data: ?*anyopaque) void {
    _ = c.g_signal_connect_data(@ptrCast(@alignCast(obj)), sig, @ptrCast(@alignCast(cb)), data, null, 0);
}

pub fn label(text: [:0]const u8, classes: []const [*:0]const u8) *c.GtkWidget {
    const l = c.gtk_label_new(text.ptr);
    c.gtk_label_set_xalign(@ptrCast(@alignCast(l)), 0);
    for (classes) |cl| c.gtk_widget_add_css_class(l, cl);
    return l;
}

pub fn hbox(spacing: c_int) *c.GtkWidget {
    return c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, spacing);
}

pub fn vbox(spacing: c_int) *c.GtkWidget {
    return c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, spacing);
}

pub fn scrolled(child: *c.GtkWidget) *c.GtkWidget {
    const sw = c.gtk_scrolled_window_new();
    c.gtk_scrolled_window_set_child(@ptrCast(@alignCast(sw)), child);
    c.gtk_widget_set_vexpand(sw, 1);
    c.gtk_widget_set_hexpand(sw, 1);
    return sw;
}

/// A text column; `bg_col` (if any) feeds the Windows-style heat tint.
pub fn textColumn(view: *c.GtkTreeView, title: [:0]const u8, text_col: c_int, sort_col: c_int, bg_col: ?c_int, right: bool, min_w: c_int) *c.GtkTreeViewColumn {
    const r = c.gtk_cell_renderer_text_new();
    const col = c.gtk_tree_view_column_new().?;
    c.gtk_tree_view_column_set_title(col, title.ptr);
    c.gtk_tree_view_column_pack_start(col, r, 1);
    c.gtk_tree_view_column_add_attribute(col, r, "text", text_col);
    if (bg_col) |b| c.gtk_tree_view_column_add_attribute(col, r, "cell-background", b);
    if (right) {
        c.g_object_set(@ptrCast(@alignCast(r)), "xalign", @as(f64, 1.0), @as(?*anyopaque, null));
        c.gtk_tree_view_column_set_alignment(col, 1.0);
    }
    c.g_object_set(@ptrCast(@alignCast(r)), "ellipsize", c.PANGO_ELLIPSIZE_END, @as(?*anyopaque, null));
    c.gtk_tree_view_column_set_resizable(col, 1);
    c.gtk_tree_view_column_set_min_width(col, min_w);
    c.gtk_tree_view_column_set_sort_column_id(col, sort_col);
    _ = c.gtk_tree_view_append_column(view, col);
    return col;
}

/// Doubles must NOT go through gtk_*_store_set(...) varargs from Zig: past the
/// six integer/pointer register slots the f64 arrives as garbage (seen as
/// ~1e-300 on x86_64 with Zig 0.16), while ints/pointers survive. So doubles
/// are written one by one through a GValue.
pub fn treeSetDouble(store: *c.GtkTreeStore, it: [*c]c.GtkTreeIter, col: c_int, v: f64) void {
    var gv: c.GValue = std.mem.zeroes(c.GValue);
    _ = c.g_value_init(&gv, c.G_TYPE_DOUBLE);
    c.g_value_set_double(&gv, v);
    c.gtk_tree_store_set_value(store, it, col, &gv);
    c.g_value_unset(&gv);
}

pub fn listSetDouble(store: *c.GtkListStore, it: [*c]c.GtkTreeIter, col: c_int, v: f64) void {
    var gv: c.GValue = std.mem.zeroes(c.GValue);
    _ = c.g_value_init(&gv, c.G_TYPE_DOUBLE);
    c.g_value_set_double(&gv, v);
    c.gtk_list_store_set_value(store, it, col, &gv);
    c.g_value_unset(&gv);
}

pub fn getInt(model: ?*c.GtkTreeModel, it: [*c]c.GtkTreeIter, col: c_int) c_int {
    var v: c_int = 0;
    c.gtk_tree_model_get(model, it, col, &v, @as(c_int, -1));
    return v;
}

pub fn getDouble(model: ?*c.GtkTreeModel, it: [*c]c.GtkTreeIter, col: c_int) f64 {
    var v: f64 = 0;
    c.gtk_tree_model_get(model, it, col, &v, @as(c_int, -1));
    return v;
}

pub fn getInt64(model: ?*c.GtkTreeModel, it: [*c]c.GtkTreeIter, col: c_int) i64 {
    var v: i64 = 0;
    c.gtk_tree_model_get(model, it, col, &v, @as(c_int, -1));
    return v;
}

pub fn cmp(comptime T: type, a: T, b: T) c_int {
    return if (a < b) -1 else if (a > b) 1 else 0;
}

pub fn cmpStr(model: ?*c.GtkTreeModel, a: [*c]c.GtkTreeIter, b: [*c]c.GtkTreeIter, col: c_int) c_int {
    var sa: ?[*:0]u8 = null;
    var sb: ?[*:0]u8 = null;
    c.gtk_tree_model_get(model, a, col, &sa, @as(c_int, -1));
    c.gtk_tree_model_get(model, b, col, &sb, @as(c_int, -1));
    defer c.g_free(sa);
    defer c.g_free(sb);
    if (sa == null or sb == null) return cmp(u1, @intFromBool(sa != null), @intFromBool(sb != null));
    return c.g_utf8_collate(sa.?, sb.?);
}

/// bufPrintSentinel that never fails the caller: "" when the buffer is too small.
pub fn fmtz(buf: []u8, comptime fmt: []const u8, args: anytype) [*:0]const u8 {
    const s = std.fmt.bufPrintSentinel(buf, fmt, args, 0) catch return "";
    return s.ptr;
}

pub fn cstr(s: ?[:0]const u8) ?[*:0]const u8 {
    return if (s) |v| v.ptr else null;
}

const css =
    \\treeview.view header button { padding: 2px 8px; }
    \\treeview.view header button label { font-size: 0.92em; }
    \\.perf-tile { margin-right: 18px; }
;

pub fn loadCss() void {
    const p = c.gtk_css_provider_new();
    c.gtk_css_provider_load_from_string(p, css);
    c.gtk_style_context_add_provider_for_display(c.gdk_display_get_default(), @ptrCast(@alignCast(p)), c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
}
