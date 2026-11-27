//! Windows Task Manager–style history graph drawn with cairo on a GtkDrawingArea.
const std = @import("std");
const c = @import("c");

pub const history = 60;

pub const Color = struct { r: f64, g: f64, b: f64 };
pub const cpu: Color = .{ .r = @as(f64, 0x11) / 255.0, .g = @as(f64, 0x7d) / 255.0, .b = @as(f64, 0xbb) / 255.0 };
pub const mem: Color = .{ .r = @as(f64, 0x8b) / 255.0, .g = @as(f64, 0x12) / 255.0, .b = @as(f64, 0xae) / 255.0 };
pub const disk: Color = .{ .r = @as(f64, 0x4d) / 255.0, .g = @as(f64, 0xa6) / 255.0, .b = @as(f64, 0x0c) / 255.0 };
pub const net: Color = .{ .r = @as(f64, 0xa7) / 255.0, .g = @as(f64, 0x4f) / 255.0, .b = @as(f64, 0x01) / 255.0 };
pub const gpu: Color = .{ .r = @as(f64, 0x0f) / 255.0, .g = @as(f64, 0x6c) / 255.0, .b = @as(f64, 0xbd) / 255.0 };

pub const Graph = struct {
    widget: *c.GtkWidget,
    color: Color,
    /// series[0] is filled, series[1] (optional) is drawn dashed on top
    series: [2][history]f64 = .{ @splat(0), @splat(0) },
    n_series: usize = 1,
    head: usize = 0,
    /// null = autoscale to a power-of-two multiple of 1 KiB (throughput graphs)
    fixed_max: ?f64 = 100,
    mini: bool = false,

    pub fn create(gpa: std.mem.Allocator, color: Color, n_series: usize, fixed_max: ?f64, mini: bool) *Graph {
        const g = gpa.create(Graph) catch @panic("OOM");
        g.* = .{ .widget = c.gtk_drawing_area_new(), .color = color, .n_series = n_series, .fixed_max = fixed_max, .mini = mini };
        const da: *c.GtkDrawingArea = @ptrCast(g.widget);
        c.gtk_drawing_area_set_draw_func(da, &draw, g, null);
        if (mini) {
            c.gtk_widget_set_size_request(g.widget, 64, 40);
        } else {
            c.gtk_widget_set_size_request(g.widget, 240, 140);
            c.gtk_widget_set_hexpand(g.widget, 1);
            c.gtk_widget_set_vexpand(g.widget, 1);
        }
        return g;
    }

    pub fn push(g: *Graph, a: f64, b: f64) void {
        g.series[0][g.head] = @max(0, a);
        g.series[1][g.head] = @max(0, b);
        g.head = (g.head + 1) % history;
        c.gtk_widget_queue_draw(g.widget);
    }

    fn at(g: *const Graph, s: usize, i: usize) f64 {
        return g.series[s][(g.head + i) % history];
    }

    pub fn top(g: *const Graph) f64 {
        if (g.fixed_max) |m| return m;
        var peak: f64 = 0;
        for (0..g.n_series) |s| for (g.series[s]) |v| {
            peak = @max(peak, v);
        };
        var nice: f64 = 1024 * 64; // 64 KB/s floor keeps idle links flat, not noisy
        while (nice < peak) nice *= 2;
        return nice;
    }

    fn draw(_: [*c]c.GtkDrawingArea, cr: ?*c.cairo_t, w_: c_int, h_: c_int, data: ?*anyopaque) callconv(.c) void {
        const g: *Graph = @ptrCast(@alignCast(data));
        const w: f64 = @floatFromInt(w_);
        const h: f64 = @floatFromInt(h_);
        const col = g.color;
        const dark = c.adw_style_manager_get_dark(c.adw_style_manager_get_default()) != 0;

        if (dark) c.cairo_set_source_rgb(cr, 0.11, 0.11, 0.12) else c.cairo_set_source_rgb(cr, 1, 1, 1);
        c.cairo_rectangle(cr, 0, 0, w, h);
        c.cairo_fill(cr);

        if (!g.mini) {
            c.cairo_set_source_rgba(cr, col.r, col.g, col.b, 0.16);
            c.cairo_set_line_width(cr, 1);
            for (1..10) |i| {
                const y = @floor(h * @as(f64, @floatFromInt(i)) / 10) + 0.5;
                c.cairo_move_to(cr, 0, y);
                c.cairo_line_to(cr, w, y);
            }
            for (1..20) |i| {
                const x = @floor(w * @as(f64, @floatFromInt(i)) / 20) + 0.5;
                c.cairo_move_to(cr, x, 0);
                c.cairo_line_to(cr, x, h);
            }
            c.cairo_stroke(cr);
        }

        const tp = @max(g.top(), 1e-9);
        const step = w / @as(f64, history - 1);
        for (0..g.n_series) |s| {
            for (0..history) |i| {
                const v = @min(1.0, g.at(s, i) / tp);
                const x = @as(f64, @floatFromInt(i)) * step;
                const y = h - v * (h - 1);
                if (i == 0) c.cairo_move_to(cr, x, y) else c.cairo_line_to(cr, x, y);
            }
            c.cairo_set_source_rgb(cr, col.r, col.g, col.b);
            if (s == 0) {
                c.cairo_set_line_width(cr, 1.3);
                c.cairo_stroke_preserve(cr);
                c.cairo_line_to(cr, w, h);
                c.cairo_line_to(cr, 0, h);
                c.cairo_close_path(cr);
                c.cairo_set_source_rgba(cr, col.r, col.g, col.b, 0.16);
                c.cairo_fill(cr);
            } else {
                const dash = [_]f64{ 4, 3 };
                c.cairo_set_dash(cr, &dash, 2, 0);
                c.cairo_set_line_width(cr, 1.0);
                c.cairo_stroke(cr);
                c.cairo_set_dash(cr, null, 0, 0);
            }
        }
        c.cairo_set_source_rgb(cr, col.r, col.g, col.b);
        c.cairo_set_line_width(cr, 1);
        c.cairo_rectangle(cr, 0.5, 0.5, w - 1, h - 1);
        c.cairo_stroke(cr);
    }
};
