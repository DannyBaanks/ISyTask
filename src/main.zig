//! IsyTask — a Windows-style Task Manager for GNOME, in Zig + GTK4/libadwaita.
const std = @import("std");
const c = @import("c");
const sys = @import("sys.zig");
const parse = @import("parse.zig");
const graph = @import("graph.zig");
const startup = @import("startup.zig");
const services = @import("services.zig");
const ui = @import("ui.zig");

const Graph = graph.Graph;
const Iter = c.GtkTreeIter;

// ---------------------------------------------------------------- columns
const P = struct {
    const name = 0;
    const icon = 1;
    const pid = 2;
    const cpu = 3;
    const cpu_t = 4;
    const mem = 5;
    const mem_t = 6;
    const disk = 7;
    const disk_t = 8;
    const status = 9;
    const user = 10;
    const cpu_bg = 11;
    const mem_bg = 12;
    const disk_bg = 13;
    const kind = 14; // 0 section, 1 group/app, 2 child process
    const rank = 15;
    const weight = 16;
    const pid_t = 17; // text, empty for sections/groups
    const n = 18;
};
const D = struct {
    const name = 0;
    const icon = 1;
    const pid = 2;
    const status = 3;
    const user = 4;
    const cpu = 5;
    const cpu_t = 6;
    const mem = 7;
    const mem_t = 8;
    const threads = 9;
    const nice = 10;
    const cmd = 11;
    const n = 12;
};
const U = struct {
    const name = 0;
    const procs = 1;
    const cpu = 2;
    const cpu_t = 3;
    const mem = 4;
    const mem_t = 5;
    const n = 6;
};

const Group = struct {
    iter: Iter,
    section: sys.Section,
    children: std.AutoHashMapUnmanaged(i32, Iter) = .empty,
    seen: bool = false,
};

const AppMeta = struct { name: [:0]const u8, icon: *c.GIcon };

const DevKind = enum { cpu, mem, disk, net, gpu };
const Dev = struct {
    kind: DevKind,
    idx: usize = 0,
    mini: *Graph,
    big: *Graph,
    big2: ?*Graph = null,
    sub: *c.GtkWidget,
    model_lbl: ?*c.GtkWidget = null,
    row_widget: ?*c.GtkWidget = null,
    scale1: ?*c.GtkWidget = null,
    scale2: ?*c.GtkWidget = null,
    tiles: [8]?*c.GtkWidget = @splat(null),
    cores: []*Graph = &.{},
};

// ------------------------------------------------------------------ state
const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    sampler: sys.Sampler,
    app: *c.GtkApplication,
    win: ?*c.GtkWidget = null,
    toasts: *c.AdwToastOverlay = undefined,
    title: *c.AdwWindowTitle = undefined,
    stack: *c.GtkStack = undefined,
    end_btn: *c.GtkWidget = undefined,
    search: *c.GtkWidget = undefined,

    pstore: *c.GtkTreeStore = undefined,
    pfilter: *c.GtkTreeModel = undefined,
    psort: *c.GtkTreeModel = undefined,
    pview: *c.GtkTreeView = undefined,
    pcols: [4]*c.GtkTreeViewColumn = undefined,
    sections: [3]Iter = undefined,
    groups: std.StringHashMapUnmanaged(Group) = .empty,

    dstore: *c.GtkListStore = undefined,
    dfilter: *c.GtkTreeModel = undefined,
    dsort: *c.GtkTreeModel = undefined,
    dview: *c.GtkTreeView = undefined,
    drows: std.AutoHashMapUnmanaged(i32, Iter) = .empty,

    ustore: *c.GtkListStore = undefined,

    devs: std.ArrayList(Dev) = .empty,
    perf_list: *c.GtkListBox = undefined,
    perf_stack: *c.GtkStack = undefined,

    icons: std.StringHashMapUnmanaged(AppMeta) = .empty,
    noicon: std.StringHashMapUnmanaged(void) = .empty,
    gui_apps: std.StringHashMapUnmanaged(void) = .empty,
    hidden_apps: std.StringHashMapUnmanaged(void) = .empty,
    fallback_icon: *c.GIcon = undefined,
    query: [128]u8 = @splat(0),
    query_len: usize = 0,
    gpu_busy: bool = false,
    gpu_fail: u32 = 0,
    expanded: bool = false,
    status: *c.GtkWidget = undefined,
    menu: *c.GtkWidget = undefined,
    menu_view: ?*c.GtkTreeView = null,
    self_pid: i32 = 0,
};
var G: App = undefined;

// ------------------------------------------------------------------- main
pub fn main(init: std.process.Init) !void {
    // c_allocator: GTK owns most lifetimes and the process exits with the window.
    G = .{
        .gpa = std.heap.c_allocator,
        .io = init.io,
        .sampler = try sys.Sampler.init(std.heap.c_allocator, init.io),
        .app = @ptrCast(@alignCast(c.adw_application_new("dev.isyco.IsyTask", c.G_APPLICATION_DEFAULT_FLAGS))),
        .self_pid = @intCast(c.getpid()),
    };
    ui.connect(G.app, "activate", &onActivate, null);
    const status = c.g_application_run(@ptrCast(@alignCast(G.app)), 0, null);
    std.process.exit(@intCast(status));
}

fn onActivate(_: *c.GtkApplication, _: ?*anyopaque) callconv(.c) void {
    if (G.win) |w| {
        c.gtk_window_present(@ptrCast(@alignCast(w)));
        return;
    }
    c.gtk_window_set_default_icon_name("dev.isyco.IsyTask");
    loadAppIcons();
    buildWindow();
    _ = tick(null);
    _ = c.g_timeout_add(1000, &tick, null);
}

// ------------------------------------------------------------ app icons
// A process and its .desktop rarely share a name: brave <-> brave-browser-stable,
// chrome <-> google-chrome-stable, gnome-terminal-server <-> gnome-terminal.
// Every entry is indexed under several normalized keys (exe, StartupWMClass,
// desktop id) and a process is looked up by its window's WM_CLASS first, then
// its own name, then an icon-theme icon of the same name.

/// Lowercase, then drop packaging noise until nothing changes.
fn normKey(buf: []u8, raw: []const u8) []const u8 {
    const n = @min(raw.len, buf.len);
    var k = std.ascii.lowerString(buf[0..n], raw[0..n]);
    const suffixes = [_][]const u8{ "-stable", "-beta", "-nightly", "-browser", "-server", "-bin", ".bin", "-wrapper", "-launcher", ".desktop" };
    var changed = true;
    while (changed) {
        changed = false;
        for (suffixes) |suf| {
            if (k.len > suf.len and std.mem.endsWith(u8, k, suf)) {
                k = k[0 .. k.len - suf.len];
                changed = true;
            }
        }
    }
    if (std.mem.startsWith(u8, k, "google-") and k.len > 7) k = k[7..];
    return k;
}

fn putIcon(raw: []const u8, meta: AppMeta) void {
    var b: [128]u8 = undefined;
    const k = normKey(&b, raw);
    if (k.len == 0 or G.icons.contains(k)) return; // earlier (stronger) key wins
    const key = G.gpa.dupe(u8, k) catch return;
    G.icons.put(G.gpa, key, meta) catch {};
}

fn putKeySet(set: *std.StringHashMapUnmanaged(void), raw: []const u8) void {
    var b: [128]u8 = undefined;
    const k = normKey(&b, raw);
    if (k.len == 0 or set.contains(k)) return;
    const key = G.gpa.dupe(u8, k) catch return;
    set.put(G.gpa, key, {}) catch {};
}

fn loadAppIcons() void {
    G.fallback_icon = c.g_themed_icon_new("application-x-executable").?;
    // launchers whose exe says nothing about the app they start
    const skip = [_][]const u8{ "flatpak", "env", "sh", "bash", "python3", "python", "snap", "gjs", "java", "electron", "node", "wine", "steam", "xdg-open", "gtk-launch" };
    const all: ?*c.GList = c.g_app_info_get_all();
    // ourselves first: no .desktop is installed for isytask
    G.icons.put(G.gpa, "isytask", .{ .name = "Administrador de tareas", .icon = c.g_themed_icon_new("utilities-system-monitor").? }) catch {};
    putKeySet(&G.gui_apps, "isytask");
    // pass 0: exe basename · pass 1: StartupWMClass · pass 2: desktop id.
    // Each pass runs twice, visible entries before NoDisplay ones, so
    // "Terminal" beats "Preferencias de la terminal" for gnome-terminal.
    for (0..6) |round| {
        const pass = round / 2;
        const want_visible = round % 2 == 0;
        var l = all;
        while (l) |node| : (l = node.next) {
            const info: *c.GAppInfo = @ptrCast(@alignCast(node.data));
            const is_visible = c.g_app_info_should_show(info) != 0;
            if (is_visible != want_visible) continue;
            const dinfo: *c.GDesktopAppInfo = @ptrCast(@alignCast(info));
            const is_term = c.g_desktop_app_info_get_boolean(dinfo, "Terminal") != 0;
            const icon = c.g_app_info_get_icon(info);
            const meta: ?AppMeta = if (icon) |ic| .{
                .name = G.gpa.dupeZ(u8, std.mem.span(c.g_app_info_get_display_name(info))) catch continue,
                .icon = ic,
            } else null;
            const target_set: ?*std.StringHashMapUnmanaged(void) = if (is_visible and !is_term)
                &G.gui_apps
            else if (!is_visible)
                &G.hidden_apps
            else
                null;

            switch (pass) {
                0 => {
                    const exe_c = c.g_app_info_get_executable(info) orelse continue;
                    const base = std.fs.path.basename(std.mem.span(exe_c));
                    var skipped = base.len == 0;
                    for (skip) |sk| {
                        if (std.mem.eql(u8, sk, base)) skipped = true;
                    }
                    if (!skipped) {
                        if (meta) |m| putIcon(base, m);
                        if (target_set) |ts| putKeySet(ts, base);
                    }
                },
                1 => if (c.g_desktop_app_info_get_startup_wm_class(dinfo)) |wm| {
                    const wms = std.mem.span(wm);
                    if (meta) |m| putIcon(wms, m);
                    if (target_set) |ts| putKeySet(ts, wms);
                },
                else => if (c.g_app_info_get_id(info)) |idc| {
                    const id = std.mem.span(idc);
                    if (meta) |m| putIcon(id, m); // "org.gnome.Terminal.desktop" -> "org.gnome.terminal"
                    if (target_set) |ts| putKeySet(ts, id);
                    const stem = if (std.mem.endsWith(u8, id, ".desktop")) id[0 .. id.len - 8] else id;
                    if (std.mem.lastIndexOfScalar(u8, stem, '.')) |dot| {
                        if (meta) |m| putIcon(stem[dot + 1 ..], m);
                        if (target_set) |ts| putKeySet(ts, stem[dot + 1 ..]);
                    }
                },
            }
            if (icon) |ic| _ = c.g_object_ref(ic);
        }
    }
    // A visible GUI app always takes precedence over any secondary NoDisplay .desktop sharing a key.
    var it = G.gui_apps.keyIterator();
    while (it.next()) |kp| _ = G.hidden_apps.remove(kp.*);
}

fn isNativeApp(p: sys.Proc) bool {
    if (p.has_window or p.pid == G.self_pid) return true;
    if (p.kernel or p.uid < 1000) return false;
    var b: [128]u8 = undefined;
    if (p.cgroup_app.len > 0) {
        const ck = normKey(&b, p.cgroup_app);
        if (ck.len > 0 and G.hidden_apps.contains(ck)) return false;
        // Also check short stem after last '.' (e.g. org.gnome.SettingsDaemon.DiskUtilityNotify)
        if (std.mem.lastIndexOfScalar(u8, p.cgroup_app, '.')) |dot| {
            const sk = normKey(&b, p.cgroup_app[dot + 1 ..]);
            if (sk.len > 0 and G.hidden_apps.contains(sk)) return false;
        }
        return true;
    }
    if (!p.in_bg_slice and p.uid == G.sampler.self_uid) {
        const gk = normKey(&b, p.group);
        if (gk.len > 0 and G.gui_apps.contains(gk)) return true;
    }
    return false;
}

fn metaFor(group: []const u8, wm_class: []const u8, cgroup_app: []const u8) ?AppMeta {
    var b: [128]u8 = undefined;
    if (wm_class.len > 0) {
        if (G.icons.get(normKey(&b, wm_class))) |m| return m;
    }
    if (cgroup_app.len > 0) {
        if (G.icons.get(normKey(&b, cgroup_app))) |m| return m;
        if (std.mem.lastIndexOfScalar(u8, cgroup_app, '.')) |dot| {
            if (G.icons.get(normKey(&b, cgroup_app[dot + 1 ..]))) |m| return m;
        }
    }
    const k = normKey(&b, group);
    if (G.icons.get(k)) |m| return m;
    if (G.noicon.contains(k)) return null;
    // last resort: the icon theme may know the program by name (htop, docker…)
    const key = G.gpa.dupe(u8, k) catch return null;
    const theme = c.gtk_icon_theme_get_for_display(c.gdk_display_get_default());
    var nb: [129]u8 = undefined;
    const kz = std.fmt.bufPrintSentinel(&nb, "{s}", .{k}, 0) catch return null;
    if (theme != null and c.gtk_icon_theme_has_icon(theme, kz.ptr) != 0) {
        const icon = c.g_themed_icon_new(kz.ptr) orelse return null;
        const name = G.gpa.dupeZ(u8, group) catch return null;
        G.icons.put(G.gpa, key, .{ .name = name, .icon = icon }) catch {};
        return G.icons.get(key);
    }
    G.noicon.put(G.gpa, key, {}) catch {};
    return null;
}

// ----------------------------------------------------------------- window
const pages = [_]struct { id: [:0]const u8, title: [:0]const u8, icon: [:0]const u8 }{
    .{ .id = "procs", .title = "Procesos", .icon = "view-app-grid-symbolic" },
    .{ .id = "perf", .title = "Rendimiento", .icon = "utilities-system-monitor-symbolic" },
    .{ .id = "startup", .title = "Aplicaciones de inicio", .icon = "system-run-symbolic" },
    .{ .id = "users", .title = "Usuarios", .icon = "system-users-symbolic" },
    .{ .id = "details", .title = "Detalles", .icon = "view-list-symbolic" },
    .{ .id = "services", .title = "Servicios", .icon = "preferences-system-symbolic" },
};

fn buildWindow() void {
    const win = c.adw_application_window_new(G.app);
    G.win = win;
    c.gtk_window_set_title(@ptrCast(@alignCast(win)), "Administrador de tareas");
    c.gtk_window_set_default_size(@ptrCast(@alignCast(win)), 1060, 700);
    c.gtk_window_set_icon_name(@ptrCast(@alignCast(win)), "utilities-system-monitor");
    ui.loadCss();

    // sidebar
    const side_tv = c.adw_toolbar_view_new();
    const side_hb = c.adw_header_bar_new();
    c.adw_header_bar_set_title_widget(@ptrCast(@alignCast(side_hb)), ui.label("Administrador de tareas", &.{"heading"}));
    c.adw_header_bar_set_show_end_title_buttons(@ptrCast(@alignCast(side_hb)), 0);
    c.adw_toolbar_view_add_top_bar(@ptrCast(@alignCast(side_tv)), side_hb);
    const nav = c.gtk_list_box_new();
    c.gtk_widget_add_css_class(nav, "navigation-sidebar");
    for (pages) |pg| {
        const row = ui.hbox(12);
        c.gtk_widget_set_margin_start(row, 6);
        c.gtk_widget_set_margin_top(row, 6);
        c.gtk_widget_set_margin_bottom(row, 6);
        c.gtk_box_append(@ptrCast(@alignCast(row)), c.gtk_image_new_from_icon_name(pg.icon));
        c.gtk_box_append(@ptrCast(@alignCast(row)), ui.label(pg.title, &.{}));
        c.gtk_list_box_append(@ptrCast(@alignCast(nav)), row);
    }
    ui.connect(nav, "row-selected", &onNav, null);
    c.adw_toolbar_view_set_content(@ptrCast(@alignCast(side_tv)), nav);

    // content
    const tv = c.adw_toolbar_view_new();
    const hb = c.adw_header_bar_new();
    G.title = @ptrCast(@alignCast(c.adw_window_title_new("Procesos", null)));
    c.adw_header_bar_set_title_widget(@ptrCast(@alignCast(hb)), @ptrCast(@alignCast(G.title)));

    const run_btn = c.gtk_button_new();
    c.gtk_button_set_child(@ptrCast(@alignCast(run_btn)), c.adw_button_content_new());
    c.adw_button_content_set_icon_name(@ptrCast(@alignCast(c.gtk_button_get_child(@ptrCast(run_btn)))), "list-add-symbolic");
    c.adw_button_content_set_label(@ptrCast(@alignCast(c.gtk_button_get_child(@ptrCast(run_btn)))), "Ejecutar nueva tarea");
    ui.connect(run_btn, "clicked", &onRunTask, null);
    c.adw_header_bar_pack_start(@ptrCast(@alignCast(hb)), run_btn);

    G.end_btn = c.gtk_button_new_with_label("Finalizar tarea");
    c.gtk_widget_add_css_class(G.end_btn, "destructive-action");
    ui.connect(G.end_btn, "clicked", &onEndClicked, null);
    c.adw_header_bar_pack_end(@ptrCast(@alignCast(hb)), G.end_btn);

    G.search = c.gtk_search_entry_new();
    c.gtk_search_entry_set_placeholder_text(@ptrCast(@alignCast(G.search)), "Escriba un nombre, PID…");
    c.gtk_widget_set_size_request(G.search, 240, -1);
    ui.connect(G.search, "search-changed", &onSearch, null);
    c.adw_header_bar_pack_end(@ptrCast(@alignCast(hb)), G.search);
    c.adw_toolbar_view_add_top_bar(@ptrCast(@alignCast(tv)), hb);

    G.stack = @ptrCast(@alignCast(c.gtk_stack_new()));
    c.gtk_stack_set_transition_type(G.stack, c.GTK_STACK_TRANSITION_TYPE_CROSSFADE);
    _ = c.gtk_stack_add_named(G.stack, buildProcesses(), "procs");
    _ = c.gtk_stack_add_named(G.stack, buildPerformance(), "perf");
    _ = c.gtk_stack_add_named(G.stack, startup.build(G.gpa, &toast), "startup");
    _ = c.gtk_stack_add_named(G.stack, buildUsers(), "users");
    _ = c.gtk_stack_add_named(G.stack, buildDetails(), "details");
    _ = c.gtk_stack_add_named(G.stack, services.build(G.gpa, &toast), "services");
    G.toasts = @ptrCast(@alignCast(c.adw_toast_overlay_new()));
    c.adw_toast_overlay_set_child(G.toasts, @ptrCast(@alignCast(G.stack)));
    c.adw_toolbar_view_set_content(@ptrCast(@alignCast(tv)), @ptrCast(@alignCast(G.toasts)));
    G.status = ui.label("", &.{ "caption", "dim-label" });
    c.gtk_widget_set_margin_start(G.status, 12);
    c.gtk_widget_set_margin_top(G.status, 4);
    c.gtk_widget_set_margin_bottom(G.status, 4);
    c.adw_toolbar_view_add_bottom_bar(@ptrCast(@alignCast(tv)), G.status);

    const split = c.adw_overlay_split_view_new();
    c.adw_overlay_split_view_set_sidebar(@ptrCast(@alignCast(split)), side_tv);
    c.adw_overlay_split_view_set_content(@ptrCast(@alignCast(split)), tv);
    c.adw_overlay_split_view_set_min_sidebar_width(@ptrCast(@alignCast(split)), 230);
    c.adw_application_window_set_content(@ptrCast(@alignCast(win)), split);

    buildActions(win);
    var start: c_int = 0;
    if (c.getenv("ISYTASK_PAGE")) |want| {
        for (pages, 0..) |pg, i| {
            if (std.mem.eql(u8, pg.id, std.mem.span(want))) start = @intCast(i);
        }
    }
    c.gtk_list_box_select_row(@ptrCast(@alignCast(nav)), c.gtk_list_box_get_row_at_index(@ptrCast(@alignCast(nav)), start));

    // Ctrl+F focuses the search box
    c.gtk_application_set_accels_for_action(G.app, "win.find", &[_:null]?[*:0]const u8{"<Control>f"});
    c.gtk_window_present(@ptrCast(@alignCast(win)));
}

fn onNav(_: *c.GtkListBox, row: ?*c.GtkListBoxRow, _: ?*anyopaque) callconv(.c) void {
    const r = row orelse return;
    const i: usize = @intCast(c.gtk_list_box_row_get_index(r));
    c.gtk_stack_set_visible_child_name(G.stack, pages[i].id);
    c.adw_window_title_set_title(G.title, pages[i].title);
    const is_proc = i == 0 or i == 4;
    c.gtk_widget_set_visible(G.end_btn, @intFromBool(is_proc));
    c.gtk_widget_set_visible(G.search, @intFromBool(is_proc));
    if (std.mem.eql(u8, pages[i].id, "services")) services.refresh();
    if (std.mem.eql(u8, pages[i].id, "startup")) startup.refresh();
    _ = tick(null);
}

fn visible(id: []const u8) bool {
    const cur = c.gtk_stack_get_visible_child_name(G.stack) orelse return false;
    return std.mem.eql(u8, std.mem.span(cur), id);
}

pub fn toast(msg: [*:0]const u8) void {
    const t = c.adw_toast_new(msg);
    c.adw_toast_set_timeout(t, 4);
    c.adw_toast_overlay_add_toast(G.toasts, t);
}

// -------------------------------------------------------------- processes
fn buildProcesses() *c.GtkWidget {
    var types = [_]c.GType{
        c.G_TYPE_STRING, c.g_icon_get_type(), c.G_TYPE_INT,    c.G_TYPE_DOUBLE, c.G_TYPE_STRING,
        c.G_TYPE_INT64,  c.G_TYPE_STRING,     c.G_TYPE_DOUBLE, c.G_TYPE_STRING, c.G_TYPE_STRING,
        c.G_TYPE_STRING, c.G_TYPE_STRING,     c.G_TYPE_STRING, c.G_TYPE_STRING, c.G_TYPE_INT,
        c.G_TYPE_INT,    c.G_TYPE_INT,    c.G_TYPE_STRING,
    };
    G.pstore = c.gtk_tree_store_newv(P.n, &types);
    const titles = [_][:0]const u8{ "Aplicaciones", "Procesos en segundo plano", "Procesos del sistema" };
    for (titles, 0..) |t, i| {
        c.gtk_tree_store_append(G.pstore, &G.sections[i], null);
        c.gtk_tree_store_set(G.pstore, &G.sections[i], @as(c_int, P.name), t.ptr, @as(c_int, P.kind), @as(c_int, 0), @as(c_int, P.rank), @as(c_int, @intCast(i)), @as(c_int, P.weight), @as(c_int, 700), @as(c_int, -1));
    }
    G.pfilter = c.gtk_tree_model_filter_new(@ptrCast(@alignCast(G.pstore)), null).?;
    c.gtk_tree_model_filter_set_visible_func(@ptrCast(@alignCast(G.pfilter)), &procVisible, null, null);
    G.psort = c.gtk_tree_model_sort_new_with_model(G.pfilter).?;
    const sortable: *c.GtkTreeSortable = @ptrCast(@alignCast(G.psort));
    inline for (.{ P.name, P.pid, P.cpu, P.mem, P.disk, P.status, P.user }) |col| {
        c.gtk_tree_sortable_set_sort_func(sortable, col, &procCompare, @ptrFromInt(col + 1), null);
    }
    c.gtk_tree_sortable_set_sort_column_id(sortable, P.cpu, c.GTK_SORT_DESCENDING);
    _ = c.g_signal_connect_data(@ptrCast(sortable), "sort-column-changed", @ptrCast(&onSortChanged), null, null, 0);

    G.pview = @ptrCast(@alignCast(c.gtk_tree_view_new_with_model(G.psort)));
    c.gtk_tree_view_set_enable_search(G.pview, 0);

    // name column: icon + text
    const name_col = c.gtk_tree_view_column_new();
    c.gtk_tree_view_column_set_title(name_col, "Nombre");
    const pix = c.gtk_cell_renderer_pixbuf_new();
    c.gtk_tree_view_column_pack_start(name_col, pix, 0);
    c.gtk_tree_view_column_add_attribute(name_col, pix, "gicon", P.icon);
    const txt = c.gtk_cell_renderer_text_new();
    c.g_object_set(@ptrCast(@alignCast(txt)), "ellipsize", c.PANGO_ELLIPSIZE_END, @as(?*anyopaque, null));
    c.gtk_tree_view_column_pack_start(name_col, txt, 1);
    c.gtk_tree_view_column_add_attribute(name_col, txt, "text", P.name);
    c.gtk_tree_view_column_add_attribute(name_col, txt, "weight", P.weight);
    c.gtk_tree_view_column_set_expand(name_col, 1);
    c.gtk_tree_view_column_set_resizable(name_col, 1);
    c.gtk_tree_view_column_set_min_width(name_col, 280);
    c.gtk_tree_view_column_set_sort_column_id(name_col, P.name);
    _ = c.gtk_tree_view_append_column(G.pview, name_col);

    _ = ui.textColumn(G.pview, "Estado", P.status, P.status, null, false, 90);
    G.pcols[0] = ui.textColumn(G.pview, "CPU", P.cpu_t, P.cpu, P.cpu_bg, true, 80);
    G.pcols[1] = ui.textColumn(G.pview, "Memoria", P.mem_t, P.mem, P.mem_bg, true, 100);
    G.pcols[2] = ui.textColumn(G.pview, "Disco", P.disk_t, P.disk, P.disk_bg, true, 95);
    _ = ui.textColumn(G.pview, "PID", P.pid_t, P.pid, null, true, 70);
    _ = ui.textColumn(G.pview, "Usuario", P.user, P.user, null, false, 90);

    attachContextMenu(G.pview);
    return ui.scrolled(@ptrCast(@alignCast(G.pview)));
}

fn procVisible(model: ?*c.GtkTreeModel, it: [*c]Iter, _: ?*anyopaque) callconv(.c) c_int {
    if (G.query_len == 0) return 1;
    const kind = ui.getInt(model, it, P.kind);
    if (kind == 0) return 1;
    if (matches(model, it)) return 1;
    if (kind == 1) { // group: visible if any child matches
        var child: Iter = undefined;
        var ok = c.gtk_tree_model_iter_children(model, &child, it);
        while (ok != 0) : (ok = c.gtk_tree_model_iter_next(model, &child)) {
            if (matches(model, &child)) return 1;
        }
        return 0;
    }
    var parent: Iter = undefined;
    if (c.gtk_tree_model_iter_parent(model, &parent, it) != 0 and matches(model, &parent)) return 1;
    return 0;
}

fn matches(model: ?*c.GtkTreeModel, it: [*c]Iter) bool {
    const q = G.query[0..G.query_len];
    var name: ?[*:0]u8 = null;
    c.gtk_tree_model_get(model, it, @as(c_int, P.name), &name, @as(c_int, -1));
    defer c.g_free(name);
    if (name) |n| if (std.ascii.indexOfIgnoreCase(std.mem.span(n), q) != null) return true;
    var buf: [16]u8 = undefined;
    const pid = std.fmt.bufPrint(&buf, "{d}", .{ui.getInt(model, it, P.pid)}) catch return false;
    return std.mem.eql(u8, pid, q);
}

var last_sort_col: c_int = P.cpu;
var resorting = false;

/// GtkTreeModelSort only re-places a changed row by binary search, which goes
/// wrong when every row changes at once; Windows re-sorts on every refresh, so
/// bounce through "unsorted" and back to force a full sort.
fn resort(model: *c.GtkTreeModel) void {
    const s: *c.GtkTreeSortable = @ptrCast(@alignCast(model));
    var id: c_int = 0;
    var ord: c.GtkSortType = c.GTK_SORT_ASCENDING;
    if (c.gtk_tree_sortable_get_sort_column_id(s, &id, &ord) == 0) return;
    resorting = true;
    defer resorting = false;
    c.gtk_tree_sortable_set_sort_column_id(s, c.GTK_TREE_SORTABLE_UNSORTED_SORT_COLUMN_ID, ord);
    c.gtk_tree_sortable_set_sort_column_id(s, id, ord);
}

/// Windows opens numeric columns biggest-first; GTK always starts ascending.
fn onSortChanged(sortable: *c.GtkTreeSortable, _: ?*anyopaque) callconv(.c) void {
    if (resorting) return;
    var id: c_int = 0;
    var ord: c.GtkSortType = c.GTK_SORT_ASCENDING;
    _ = c.gtk_tree_sortable_get_sort_column_id(sortable, &id, &ord);
    const fresh = id != last_sort_col;
    last_sort_col = id;
    const numeric = id == P.cpu or id == P.mem or id == P.disk;
    if (fresh and numeric and ord == c.GTK_SORT_ASCENDING)
        c.gtk_tree_sortable_set_sort_column_id(sortable, id, c.GTK_SORT_DESCENDING);
}

fn procCompare(model: ?*c.GtkTreeModel, a: [*c]Iter, b: [*c]Iter, data: ?*anyopaque) callconv(.c) c_int {
    const col: c_int = @intCast(@intFromPtr(data) - 1);
    const ka = ui.getInt(model, a, P.kind);
    const kb = ui.getInt(model, b, P.kind);
    if (ka == 0 and kb == 0) {
        // sections keep Windows order whatever the sort direction
        var id: c_int = 0;
        var order: c.GtkSortType = c.GTK_SORT_ASCENDING;
        _ = c.gtk_tree_sortable_get_sort_column_id(@ptrCast(@alignCast(G.psort)), &id, &order);
        const d = ui.getInt(model, a, P.rank) - ui.getInt(model, b, P.rank);
        return if (order == c.GTK_SORT_DESCENDING) -d else d;
    }
    return switch (col) {
        P.cpu, P.disk => ui.cmp(f64, ui.getDouble(model, a, col), ui.getDouble(model, b, col)),
        P.mem => ui.cmp(i64, ui.getInt64(model, a, col), ui.getInt64(model, b, col)),
        P.pid => blk: {
            const r = ui.cmp(c_int, ui.getInt(model, a, col), ui.getInt(model, b, col));
            break :blk if (r != 0) r else ui.cmpStr(model, a, b, P.name);
        },
        else => ui.cmpStr(model, a, b, col),
    };
}

fn stateText(s: u8, long: bool) [:0]const u8 {
    return switch (s) {
        'R' => "En ejecución",
        'S' => if (long) "En espera" else "",
        'D' => "Esperando E/S",
        'T', 't' => "Suspendido",
        'Z' => "Zombi",
        'I' => if (long) "Inactivo" else "",
        else => "",
    };
}

const Agg = struct {
    idx: std.ArrayList(usize) = .empty,
    window: bool = false,
    all_system: bool = true,
};

fn updateProcesses(snap: *const sys.Snapshot) void {
    const a = G.sampler.arena.allocator();
    var by: std.StringHashMapUnmanaged(Agg) = .empty;
    for (snap.procs, 0..) |p, i| {
        const gop = by.getOrPut(a, p.group) catch return;
        if (!gop.found_existing) gop.value_ptr.* = .{};
        gop.value_ptr.idx.append(a, i) catch return;
        if (isNativeApp(p)) gop.value_ptr.window = true;
        if (p.section() != .system) gop.value_ptr.all_system = false;
    }

    // drop groups that vanished
    var dead: std.ArrayList([]const u8) = .empty;
    var git = G.groups.iterator();
    while (git.next()) |kv| {
        if (!by.contains(kv.key_ptr.*)) dead.append(a, kv.key_ptr.*) catch {};
    }
    for (dead.items) |k| removeGroup(k);

    var counts = [_]usize{ 0, 0, 0 };
    var bit = by.iterator();
    while (bit.next()) |kv| {
        const agg = kv.value_ptr;
        const sec: sys.Section = if (agg.window) .apps else if (agg.all_system) .system else .background;
        counts[@intFromEnum(sec)] += 1;
        var g = G.groups.getPtr(kv.key_ptr.*);
        if (g != null and g.?.section != sec) {
            removeGroup(kv.key_ptr.*);
            g = null;
        }
        if (g == null) {
            const key = G.gpa.dupe(u8, kv.key_ptr.*) catch continue;
            var it: Iter = undefined;
            c.gtk_tree_store_append(G.pstore, &it, &G.sections[@intFromEnum(sec)]);
            G.groups.put(G.gpa, key, .{ .iter = it, .section = sec }) catch continue;
            g = G.groups.getPtr(key);
        }
        const grp = g.?;
        var wm_class: []const u8 = "";
        var cgroup_app: []const u8 = "";
        for (agg.idx.items) |i| {
            if (wm_class.len == 0 and snap.procs[i].wm_class.len > 0) wm_class = snap.procs[i].wm_class;
            if (cgroup_app.len == 0 and snap.procs[i].cgroup_app.len > 0) cgroup_app = snap.procs[i].cgroup_app;
            if (wm_class.len > 0 and cgroup_app.len > 0) break;
        }
        const meta = metaFor(kv.key_ptr.*, wm_class, cgroup_app);
        const icon = if (meta) |m| m.icon else G.fallback_icon;

        var cpu: f64 = 0;
        var mem: u64 = 0;
        var disk: f64 = 0;
        const multi = agg.idx.items.len > 1;
        var alive: std.AutoHashMapUnmanaged(i32, void) = .empty;
        for (agg.idx.items) |i| {
            const p = snap.procs[i];
            cpu += p.cpu;
            mem += p.mem;
            disk += p.disk orelse 0;
            if (!multi) continue;
            alive.put(a, p.pid, {}) catch {};
            const cg = grp.children.getOrPut(G.gpa, p.pid) catch continue;
            if (!cg.found_existing) c.gtk_tree_store_append(G.pstore, cg.value_ptr, &grp.iter);
            setProcRow(cg.value_ptr, p.name, icon, p.pid, p.cpu, p.mem, p.disk orelse 0, p.disk == null, stateText(p.state, false), p.user, 2);
        }
        // children that exited (or the group shrank to a single process)
        var stale: std.ArrayList(i32) = .empty;
        var cit = grp.children.iterator();
        while (cit.next()) |ch| {
            if (!multi or !alive.contains(ch.key_ptr.*)) stale.append(a, ch.key_ptr.*) catch {};
        }
        for (stale.items) |pid| {
            if (grp.children.fetchRemove(pid)) |ch| {
                var it = ch.value;
                _ = c.gtk_tree_store_remove(G.pstore, &it);
            }
        }
        const first = snap.procs[agg.idx.items[0]];
        var nbuf: [160]u8 = undefined;
        const base: []const u8 = if (meta) |m| m.name else kv.key_ptr.*;
        const label = if (multi)
            std.fmt.bufPrintSentinel(&nbuf, "{s} ({d})", .{ base, agg.idx.items.len }, 0) catch "?"
        else
            std.fmt.bufPrintSentinel(&nbuf, "{s}", .{base}, 0) catch "?";
        setProcRow(&grp.iter, label, icon, if (multi) 0 else first.pid, cpu, mem, disk, !multi and first.disk == null, if (multi) "" else stateText(first.state, false), first.user, 1);
    }

    const titles = [_][]const u8{ "Aplicaciones", "Procesos en segundo plano", "Procesos del sistema" };
    for (titles, 0..) |t, i| {
        var b: [96]u8 = undefined;
        const s = std.fmt.bufPrintSentinel(&b, "{s} ({d})", .{ t, counts[i] }, 0) catch continue;
        c.gtk_tree_store_set(G.pstore, &G.sections[i], @as(c_int, P.name), s.ptr, @as(c_int, -1));
    }

    if (!G.expanded) {
        // Windows shows the three sections open and every app group closed.
        G.expanded = true;
        for ([_][*:0]const u8{ "0", "1", "2" }) |ps| {
            const path = c.gtk_tree_path_new_from_string(ps);
            defer c.gtk_tree_path_free(path);
            _ = c.gtk_tree_view_expand_row(G.pview, path, 0);
        }
    }

    // Windows puts the machine total above each column name.
    var hb: [64]u8 = undefined;
    const used_mem = snap.mem_total - snap.mem_avail;
    const mem_pct = 100.0 * @as(f64, @floatFromInt(used_mem)) / @as(f64, @floatFromInt(@max(1, snap.mem_total)));
    c.gtk_tree_view_column_set_title(G.pcols[0], ui.fmtz(&hb, "{d:.0} %\nCPU", .{snap.cpu_total}));
    c.gtk_tree_view_column_set_title(G.pcols[1], ui.fmtz(&hb, "{d:.0} %\nMemoria", .{mem_pct}));
    var active: f64 = 0;
    for (G.sampler.disks.items) |d| active = @max(active, d.active);
    c.gtk_tree_view_column_set_title(G.pcols[2], ui.fmtz(&hb, "{d:.0} %\nDisco", .{active}));
}

fn setProcRow(it: *Iter, name: [:0]const u8, icon: *c.GIcon, pid: i32, cpu: f64, mem: u64, disk: f64, disk_na: bool, status: [:0]const u8, user: [:0]const u8, kind: c_int) void {
    var cb: [32]u8 = undefined;
    var mb: [32]u8 = undefined;
    var db: [32]u8 = undefined;
    var pb: [16]u8 = undefined;
    const pid_txt: [*:0]const u8 = if (pid > 0) ui.fmtz(&pb, "{d}", .{pid}) else "";
    const disk_txt: [:0]const u8 = if (disk_na) "—" else parse.rate(&db, disk);
    const mem_pct = 100.0 * @as(f64, @floatFromInt(mem)) / @as(f64, @floatFromInt(@max(1, G.sampler.snap.mem_total)));
    c.gtk_tree_store_set(G.pstore, it,
        @as(c_int, P.name), name.ptr,
        @as(c_int, P.icon), icon,
        @as(c_int, P.pid), @as(c_int, pid),
        @as(c_int, P.cpu_t), parse.pct(&cb, cpu).ptr,
        @as(c_int, P.mem), @as(i64, @intCast(mem)),
        @as(c_int, P.mem_t), parse.mb(&mb, mem).ptr,
        @as(c_int, P.disk_t), disk_txt.ptr,
        @as(c_int, P.status), status.ptr,
        @as(c_int, P.user), user.ptr,
        @as(c_int, P.cpu_bg), ui.cstr(parse.heat(cpu)),
        @as(c_int, P.mem_bg), ui.cstr(parse.heat(mem_pct * 4)),
        @as(c_int, P.disk_bg), ui.cstr(parse.heat(disk / (1024 * 1024))),
        @as(c_int, P.kind), kind,
        @as(c_int, P.weight), @as(c_int, 400),
        @as(c_int, P.pid_t), pid_txt,
        @as(c_int, -1));
    ui.treeSetDouble(G.pstore, it, P.cpu, cpu);
    ui.treeSetDouble(G.pstore, it, P.disk, disk);
}

fn removeGroup(key: []const u8) void {
    const kv = G.groups.fetchRemove(key) orelse return;
    var g = kv.value;
    var it = g.iter;
    _ = c.gtk_tree_store_remove(G.pstore, &it); // removes the children too
    g.children.deinit(G.gpa);
    G.gpa.free(kv.key);
}

// ---------------------------------------------------------------- details
fn buildDetails() *c.GtkWidget {
    var types = [_]c.GType{
        c.G_TYPE_STRING, c.g_icon_get_type(), c.G_TYPE_INT,    c.G_TYPE_STRING, c.G_TYPE_STRING, c.G_TYPE_DOUBLE,
        c.G_TYPE_STRING, c.G_TYPE_INT64,      c.G_TYPE_STRING, c.G_TYPE_INT,    c.G_TYPE_INT,    c.G_TYPE_STRING,
    };
    G.dstore = c.gtk_list_store_newv(D.n, &types);
    G.dfilter = c.gtk_tree_model_filter_new(@ptrCast(@alignCast(G.dstore)), null).?;
    c.gtk_tree_model_filter_set_visible_func(@ptrCast(@alignCast(G.dfilter)), &detailVisible, null, null);
    G.dsort = c.gtk_tree_model_sort_new_with_model(G.dfilter).?;
    c.gtk_tree_sortable_set_sort_column_id(@ptrCast(@alignCast(G.dsort)), D.cpu, c.GTK_SORT_DESCENDING);
    G.dview = @ptrCast(@alignCast(c.gtk_tree_view_new_with_model(G.dsort)));
    c.gtk_tree_view_set_enable_search(G.dview, 0);

    const name_col = c.gtk_tree_view_column_new();
    c.gtk_tree_view_column_set_title(name_col, "Nombre");
    const pix = c.gtk_cell_renderer_pixbuf_new();
    c.gtk_tree_view_column_pack_start(name_col, pix, 0);
    c.gtk_tree_view_column_add_attribute(name_col, pix, "gicon", D.icon);
    const txt = c.gtk_cell_renderer_text_new();
    c.gtk_tree_view_column_pack_start(name_col, txt, 1);
    c.gtk_tree_view_column_add_attribute(name_col, txt, "text", D.name);
    c.gtk_tree_view_column_set_resizable(name_col, 1);
    c.gtk_tree_view_column_set_min_width(name_col, 200);
    c.gtk_tree_view_column_set_sort_column_id(name_col, D.name);
    _ = c.gtk_tree_view_append_column(G.dview, name_col);
    _ = ui.textColumn(G.dview, "PID", D.pid, D.pid, null, true, 70);
    _ = ui.textColumn(G.dview, "Estado", D.status, D.status, null, false, 110);
    _ = ui.textColumn(G.dview, "Usuario", D.user, D.user, null, false, 90);
    _ = ui.textColumn(G.dview, "CPU", D.cpu_t, D.cpu, null, true, 70);
    _ = ui.textColumn(G.dview, "Memoria (privada)", D.mem_t, D.mem, null, true, 120);
    _ = ui.textColumn(G.dview, "Subprocesos", D.threads, D.threads, null, true, 90);
    _ = ui.textColumn(G.dview, "Prioridad (nice)", D.nice, D.nice, null, true, 100);
    const cmd = ui.textColumn(G.dview, "Línea de comandos", D.cmd, D.cmd, null, false, 300);
    c.gtk_tree_view_column_set_expand(cmd, 1);
    attachContextMenu(G.dview);
    return ui.scrolled(@ptrCast(@alignCast(G.dview)));
}

fn detailVisible(model: ?*c.GtkTreeModel, it: [*c]Iter, _: ?*anyopaque) callconv(.c) c_int {
    if (G.query_len == 0) return 1;
    return @intFromBool(matchesCol(model, it, D.name, D.pid));
}

fn matchesCol(model: ?*c.GtkTreeModel, it: [*c]Iter, name_col: c_int, pid_col: c_int) bool {
    const q = G.query[0..G.query_len];
    var name: ?[*:0]u8 = null;
    c.gtk_tree_model_get(model, it, name_col, &name, @as(c_int, -1));
    defer c.g_free(name);
    if (name) |n| if (std.ascii.indexOfIgnoreCase(std.mem.span(n), q) != null) return true;
    var buf: [16]u8 = undefined;
    const pid = std.fmt.bufPrint(&buf, "{d}", .{ui.getInt(model, it, pid_col)}) catch return false;
    return std.mem.eql(u8, pid, q);
}

fn updateDetails(snap: *const sys.Snapshot) void {
    const a = G.sampler.arena.allocator();
    var alive: std.AutoHashMapUnmanaged(i32, void) = .empty;
    for (snap.procs) |p| {
        alive.put(a, p.pid, {}) catch {};
        const gop = G.drows.getOrPut(G.gpa, p.pid) catch continue;
        if (!gop.found_existing) c.gtk_list_store_append(G.dstore, gop.value_ptr);
        var cb: [32]u8 = undefined;
        var mb: [32]u8 = undefined;
        const icon = if (metaFor(p.group, p.wm_class, p.cgroup_app)) |m| m.icon else G.fallback_icon;
        c.gtk_list_store_set(G.dstore, gop.value_ptr,
            @as(c_int, D.name), p.name.ptr,
            @as(c_int, D.icon), icon,
            @as(c_int, D.pid), @as(c_int, p.pid),
            @as(c_int, D.status), stateText(p.state, true).ptr,
            @as(c_int, D.user), p.user.ptr,
            @as(c_int, D.cpu_t), parse.pct(&cb, p.cpu).ptr,
            @as(c_int, D.mem), @as(i64, @intCast(p.mem)),
            @as(c_int, D.mem_t), parse.mb(&mb, p.mem).ptr,
            @as(c_int, D.threads), @as(c_int, @intCast(p.threads)),
            @as(c_int, D.nice), @as(c_int, p.nice),
            @as(c_int, D.cmd), (if (p.cmdline.len > 0) p.cmdline else p.name).ptr,
            @as(c_int, -1));
        ui.listSetDouble(G.dstore, gop.value_ptr, D.cpu, p.cpu);
    }
    var stale: std.ArrayList(i32) = .empty;
    var it = G.drows.iterator();
    while (it.next()) |kv| {
        if (!alive.contains(kv.key_ptr.*)) stale.append(a, kv.key_ptr.*) catch {};
    }
    for (stale.items) |pid| {
        if (G.drows.fetchRemove(pid)) |kv| {
            var row = kv.value;
            _ = c.gtk_list_store_remove(G.dstore, &row);
        }
    }
}

// ------------------------------------------------------------------ users
fn buildUsers() *c.GtkWidget {
    var types = [_]c.GType{ c.G_TYPE_STRING, c.G_TYPE_INT, c.G_TYPE_DOUBLE, c.G_TYPE_STRING, c.G_TYPE_INT64, c.G_TYPE_STRING };
    G.ustore = c.gtk_list_store_newv(U.n, &types);
    c.gtk_tree_sortable_set_sort_column_id(@ptrCast(@alignCast(G.ustore)), U.cpu, c.GTK_SORT_DESCENDING);
    const view: *c.GtkTreeView = @ptrCast(c.gtk_tree_view_new_with_model(@ptrCast(@alignCast(G.ustore))));
    const name = ui.textColumn(view, "Usuario", U.name, U.name, null, false, 200);
    c.gtk_tree_view_column_set_expand(name, 1);
    _ = ui.textColumn(view, "Procesos", U.procs, U.procs, null, true, 90);
    _ = ui.textColumn(view, "CPU", U.cpu_t, U.cpu, null, true, 90);
    _ = ui.textColumn(view, "Memoria", U.mem_t, U.mem, null, true, 120);
    return ui.scrolled(@ptrCast(@alignCast(view)));
}

fn updateUsers(snap: *const sys.Snapshot) void {
    const a = G.sampler.arena.allocator();
    const Row = struct { n: c_int = 0, cpu: f64 = 0, mem: u64 = 0 };
    var by: std.StringArrayHashMapUnmanaged(Row) = .empty;
    for (snap.procs) |p| {
        const gop = by.getOrPut(a, p.user) catch continue;
        if (!gop.found_existing) gop.value_ptr.* = .{};
        gop.value_ptr.n += 1;
        gop.value_ptr.cpu += p.cpu;
        gop.value_ptr.mem += p.mem;
    }
    c.gtk_list_store_clear(G.ustore);
    var it = by.iterator();
    while (it.next()) |kv| {
        var row: Iter = undefined;
        var cb: [32]u8 = undefined;
        var mb: [32]u8 = undefined;
        const name = a.dupeZ(u8, kv.key_ptr.*) catch continue;
        c.gtk_list_store_append(G.ustore, &row);
        c.gtk_list_store_set(G.ustore, &row,
            @as(c_int, U.name), name.ptr,
            @as(c_int, U.procs), kv.value_ptr.n,
            @as(c_int, U.cpu_t), parse.pct(&cb, kv.value_ptr.cpu).ptr,
            @as(c_int, U.mem), @as(i64, @intCast(kv.value_ptr.mem)),
            @as(c_int, U.mem_t), parse.mb(&mb, kv.value_ptr.mem).ptr,
            @as(c_int, -1));
        ui.listSetDouble(G.ustore, &row, U.cpu, kv.value_ptr.cpu);
    }
}

// ------------------------------------------------------------ performance
fn buildPerformance() *c.GtkWidget {
    const root = ui.hbox(0);
    G.perf_list = @ptrCast(@alignCast(c.gtk_list_box_new()));
    c.gtk_widget_add_css_class(@ptrCast(@alignCast(G.perf_list)), "navigation-sidebar");
    const side = ui.scrolled(@ptrCast(@alignCast(G.perf_list)));
    c.gtk_scrolled_window_set_policy(@ptrCast(@alignCast(side)), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_widget_set_size_request(side, 250, -1);
    c.gtk_widget_set_hexpand(side, 0);
    c.gtk_box_append(@ptrCast(@alignCast(root)), side);
    c.gtk_box_append(@ptrCast(@alignCast(root)), c.gtk_separator_new(c.GTK_ORIENTATION_VERTICAL));
    G.perf_stack = @ptrCast(@alignCast(c.gtk_stack_new()));
    c.gtk_widget_set_hexpand(@ptrCast(@alignCast(G.perf_stack)), 1);
    c.gtk_box_append(@ptrCast(@alignCast(root)), @ptrCast(@alignCast(G.perf_stack)));

    const s = &G.sampler;
    addDev(.cpu, 0, "CPU", s.cpu_model, graph.cpu, "% de uso", null);
    addDev(.mem, 0, "Memoria", "", graph.mem, "Uso de memoria", null);
    for (s.disks.items, 0..) |d, i| {
        var t: [64]u8 = undefined;
        const title = std.fmt.bufPrintSentinel(&t, "Disco {d} ({s})", .{ i, d.name }, 0) catch "Disco";
        const model = G.gpa.dupeZ(u8, d.model) catch "";
        addDev(.disk, i, title, model, graph.disk, "Tiempo activo", "Velocidad de transferencia");
    }
    for (s.nics.items, 0..) |n, i| {
        const title = if (n.wifi) "Wi-Fi" else "Ethernet";
        const name = G.gpa.dupeZ(u8, n.name) catch "";
        addDev(.net, i, title, name, graph.net, "Rendimiento", null);
    }
    for (s.gpus.items, 0..) |g, i| {
        var t: [32]u8 = undefined;
        const title = std.fmt.bufPrintSentinel(&t, "GPU {d}", .{i}, 0) catch "GPU";
        const model = G.gpa.dupeZ(u8, std.mem.sliceTo(&g.name, 0)) catch "GPU";
        const cap2: ?[:0]const u8 = if (g.mem_total > 0 or g.backend == .nvidia) "Uso de memoria de GPU dedicada" else null;
        addDev(.gpu, i, title, model, graph.gpu, "Uso de GPU", cap2);
    }
    ui.connect(G.perf_list, "row-selected", &onPerfRow, null);
    c.gtk_list_box_select_row(G.perf_list, c.gtk_list_box_get_row_at_index(G.perf_list, 0));
    return root;
}

fn onPerfRow(_: *c.GtkListBox, row: ?*c.GtkListBoxRow, _: ?*anyopaque) callconv(.c) void {
    const r = row orelse return;
    var b: [16]u8 = undefined;
    const id = std.fmt.bufPrintSentinel(&b, "d{d}", .{c.gtk_list_box_row_get_index(r)}, 0) catch return;
    c.gtk_stack_set_visible_child_name(G.perf_stack, id.ptr);
}

const tile_names = struct {
    const cpu = [_][:0]const u8{ "Uso", "Velocidad", "Procesos", "Subprocesos", "Tiempo activo", "Velocidad máxima", "Procesadores lógicos", "Carga media" };
    const mem = [_][:0]const u8{ "En uso", "Disponible", "Confirmada", "En caché", "Swap", "Total" };
    const disk = [_][:0]const u8{ "Tiempo activo", "Velocidad de lectura", "Velocidad de escritura", "Capacidad" };
    const net = [_][:0]const u8{ "Enviar", "Recibir", "Dirección IPv4", "Adaptador", "Estado" };
    const gpu = [_][:0]const u8{ "Uso", "Memoria dedicada", "Temperatura", "Consumo" };
};

fn addDev(kind: DevKind, idx: usize, title: [:0]const u8, model: [:0]const u8, color: graph.Color, cap1: [:0]const u8, cap2: ?[:0]const u8) void {
    const autoscale = kind == .net;
    var dev: Dev = .{
        .kind = kind,
        .idx = idx,
        .mini = Graph.create(G.gpa, color, if (autoscale) 2 else 1, if (autoscale) null else 100, true),
        .big = Graph.create(G.gpa, color, if (autoscale) 2 else 1, if (autoscale) null else 100, false),
        .sub = ui.label("", &.{ "caption", "dim-label" }),
    };
    // sidebar row
    const row = ui.hbox(10);
    c.gtk_widget_set_margin_top(row, 4);
    c.gtk_widget_set_margin_bottom(row, 4);
    c.gtk_box_append(@ptrCast(@alignCast(row)), dev.mini.widget);
    const tb = ui.vbox(2);
    c.gtk_widget_set_valign(tb, c.GTK_ALIGN_CENTER);
    c.gtk_box_append(@ptrCast(@alignCast(tb)), ui.label(title, &.{"heading"}));
    c.gtk_box_append(@ptrCast(@alignCast(tb)), dev.sub);
    c.gtk_box_append(@ptrCast(@alignCast(row)), tb);
    c.gtk_list_box_append(G.perf_list, row);

    // detail page
    const page = ui.vbox(6);
    c.gtk_widget_set_margin_start(page, 24);
    c.gtk_widget_set_margin_end(page, 24);
    c.gtk_widget_set_margin_top(page, 18);
    c.gtk_widget_set_margin_bottom(page, 18);
    const head = ui.hbox(12);
    c.gtk_box_append(@ptrCast(@alignCast(head)), ui.label(title, &.{"title-1"}));
    const ml = ui.label(model, &.{ "title-4", "dim-label" });
    c.gtk_widget_set_hexpand(ml, 1);
    c.gtk_label_set_xalign(@ptrCast(@alignCast(ml)), 1);
    c.gtk_label_set_ellipsize(@ptrCast(@alignCast(ml)), c.PANGO_ELLIPSIZE_END);
    c.gtk_box_append(@ptrCast(@alignCast(head)), ml);
    dev.model_lbl = ml;
    dev.row_widget = c.gtk_widget_get_parent(row);
    c.gtk_box_append(@ptrCast(@alignCast(page)), head);

    var graph_area: *c.GtkWidget = dev.big.widget;
    if (kind == .cpu) {
        // "Cambiar gráfico a: procesadores lógicos"
        const inner: *c.GtkStack = @ptrCast(@alignCast(c.gtk_stack_new()));
        _ = c.gtk_stack_add_named(inner, dev.big.widget, "total");
        const grid = c.gtk_grid_new();
        c.gtk_grid_set_row_spacing(@ptrCast(@alignCast(grid)), 4);
        c.gtk_grid_set_column_spacing(@ptrCast(@alignCast(grid)), 4);
        c.gtk_grid_set_row_homogeneous(@ptrCast(@alignCast(grid)), 1);
        c.gtk_grid_set_column_homogeneous(@ptrCast(@alignCast(grid)), 1);
        const n = G.sampler.ncpu;
        const cols: usize = if (n <= 4) 2 else if (n <= 16) 4 else 8;
        const cores: []*Graph = G.gpa.alloc(*Graph, n) catch @panic("OOM");
        for (cores, 0..) |*cg, i| {
            cg.* = Graph.create(G.gpa, color, 1, 100, false);
            c.gtk_widget_set_size_request(cg.*.widget, 60, 40);
            c.gtk_grid_attach(@ptrCast(@alignCast(grid)), cg.*.widget, @intCast(i % cols), @intCast(i / cols), 1, 1);
        }
        dev.cores = cores;
        _ = c.gtk_stack_add_named(inner, grid, "cores");
        graph_area = @ptrCast(@alignCast(inner));
        const toggle = c.gtk_toggle_button_new_with_label("Procesadores lógicos");
        c.gtk_widget_set_halign(toggle, c.GTK_ALIGN_END);
        ui.connect(toggle, "toggled", &onCoreToggle, inner);
        c.gtk_box_append(@ptrCast(@alignCast(page)), toggle);
    }

    dev.scale1 = captionRow(page, cap1, if (autoscale) "" else "100 %");
    c.gtk_box_append(@ptrCast(@alignCast(page)), graph_area);
    _ = captionRow(page, "60 segundos", "0");
    if (cap2) |cp| {
        dev.big2 = Graph.create(G.gpa, color, if (kind == .disk) 2 else 1, if (kind == .disk) null else 100, false);
        c.gtk_widget_set_size_request(dev.big2.?.widget, 240, 90);
        dev.scale2 = captionRow(page, cp, if (kind == .disk) "" else "100 %");
        c.gtk_box_append(@ptrCast(@alignCast(page)), dev.big2.?.widget);
    }

    const flow = c.gtk_flow_box_new();
    c.gtk_flow_box_set_selection_mode(@ptrCast(@alignCast(flow)), c.GTK_SELECTION_NONE);
    c.gtk_flow_box_set_max_children_per_line(@ptrCast(@alignCast(flow)), 4);
    c.gtk_flow_box_set_column_spacing(@ptrCast(@alignCast(flow)), 24);
    c.gtk_widget_set_margin_top(flow, 10);
    const names: []const [:0]const u8 = switch (kind) {
        .cpu => &tile_names.cpu,
        .mem => &tile_names.mem,
        .disk => &tile_names.disk,
        .net => &tile_names.net,
        .gpu => &tile_names.gpu,
    };
    for (names, 0..) |nm, i| {
        const t = ui.vbox(0);
        c.gtk_box_append(@ptrCast(@alignCast(t)), ui.label(nm, &.{ "caption", "dim-label" }));
        const v = ui.label("—", &.{"title-3"});
        c.gtk_box_append(@ptrCast(@alignCast(t)), v);
        c.gtk_flow_box_append(@ptrCast(@alignCast(flow)), t);
        dev.tiles[i] = v;
    }
    c.gtk_box_append(@ptrCast(@alignCast(page)), flow);

    var b: [16]u8 = undefined;
    const id = std.fmt.bufPrintSentinel(&b, "d{d}", .{G.devs.items.len}, 0) catch return;
    _ = c.gtk_stack_add_named(G.perf_stack, page, id.ptr);
    G.devs.append(G.gpa, dev) catch {};
    if (kind == .gpu and idx < G.sampler.gpus.items.len and !G.sampler.gpus.items[idx].valid) {
        // hidden until sysfs or nvidia-smi provides valid metrics
        if (dev.row_widget) |rw| c.gtk_widget_set_visible(rw, 0);
    }
}

fn captionRow(page: *c.GtkWidget, left: [:0]const u8, right: [:0]const u8) *c.GtkWidget {
    const r = ui.hbox(0);
    const l = ui.label(left, &.{ "caption", "dim-label" });
    c.gtk_widget_set_hexpand(l, 1);
    c.gtk_box_append(@ptrCast(@alignCast(r)), l);
    const rl = ui.label(right, &.{ "caption", "dim-label" });
    c.gtk_box_append(@ptrCast(@alignCast(r)), rl);
    c.gtk_box_append(@ptrCast(@alignCast(page)), r);
    return rl;
}

fn onCoreToggle(btn: *c.GtkToggleButton, data: ?*anyopaque) callconv(.c) void {
    const inner: *c.GtkStack = @ptrCast(@alignCast(data));
    c.gtk_stack_set_visible_child_name(inner, if (c.gtk_toggle_button_get_active(btn) != 0) "cores" else "total");
}

fn setTile(dev: *Dev, i: usize, comptime fmt: []const u8, args: anytype) void {
    var b: [96]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&b, fmt, args, 0) catch return;
    for (s) |*ch| {
        if (ch.* == '.') ch.* = ',';
    }
    if (dev.tiles[i]) |l| c.gtk_label_set_text(@ptrCast(@alignCast(l)), s.ptr);
}

fn setText(w: ?*c.GtkWidget, txt: [:0]const u8) void {
    if (w) |l| c.gtk_label_set_text(@ptrCast(@alignCast(l)), txt.ptr);
}

fn updatePerformance(snap: *const sys.Snapshot) void {
    const s = &G.sampler;
    for (G.devs.items) |*dev| {
        var b1: [48]u8 = undefined;
        var b2: [48]u8 = undefined;
        var sub: [96]u8 = undefined;
        switch (dev.kind) {
            .cpu => {
                dev.mini.push(snap.cpu_total, 0);
                dev.big.push(snap.cpu_total, 0);
                for (dev.cores, 0..) |cg, i| {
                    if (i < snap.cores.len) cg.push(snap.cores[i], 0);
                }
                setText(dev.sub, std.fmt.bufPrintSentinel(&sub, "{d:.0} %  {d:.2} GHz", .{ snap.cpu_total, snap.freq_ghz }, 0) catch "");
                setTile(dev, 0, "{d:.0} %", .{snap.cpu_total});
                setTile(dev, 1, "{d:.2} GHz", .{snap.freq_ghz});
                setTile(dev, 2, "{d}", .{snap.procs.len});
                setTile(dev, 3, "{d}", .{snap.n_threads});
                setTile(dev, 4, "{s}", .{parse.uptime(&b1, snap.uptime_s)});
                setTile(dev, 5, "{d:.2} GHz", .{snap.max_ghz});
                setTile(dev, 6, "{d}", .{s.ncpu});
                if (G.sampler.buf.len > 0) {
                    var lb: [64]u8 = undefined;
                    const la = loadavg(&lb);
                    setTile(dev, 7, "{s}", .{la});
                }
            },
            .mem => {
                const used = snap.mem_total - snap.mem_avail;
                const pct = 100.0 * @as(f64, @floatFromInt(used)) / @as(f64, @floatFromInt(@max(1, snap.mem_total)));
                dev.mini.push(pct, 0);
                dev.big.push(pct, 0);
                const gb = 1024.0 * 1024.0 * 1024.0;
                const fu = @as(f64, @floatFromInt(used)) / gb;
                const ft = @as(f64, @floatFromInt(snap.mem_total)) / gb;
                setText(dev.sub, std.fmt.bufPrintSentinel(&sub, "{d:.1}/{d:.1} GB ({d:.0} %)", .{ fu, ft, pct }, 0) catch "");
                setText(dev.scale1, std.fmt.bufPrintSentinel(&b1, "{d:.1} GB", .{ft}, 0) catch "");
                setTile(dev, 0, "{d:.1} GB", .{fu});
                setTile(dev, 1, "{d:.1} GB", .{@as(f64, @floatFromInt(snap.mem_avail)) / gb});
                setTile(dev, 2, "{d:.1}/{d:.1} GB", .{ @as(f64, @floatFromInt(snap.committed)) / gb, @as(f64, @floatFromInt(snap.commit_limit)) / gb });
                setTile(dev, 3, "{d:.1} GB", .{@as(f64, @floatFromInt(snap.mem_cached)) / gb});
                setTile(dev, 4, "{d:.1}/{d:.1} GB", .{ @as(f64, @floatFromInt(snap.swap_total - snap.swap_free)) / gb, @as(f64, @floatFromInt(snap.swap_total)) / gb });
                setTile(dev, 5, "{d:.1} GB", .{ft});
            },
            .disk => {
                const d = s.disks.items[dev.idx];
                dev.mini.push(d.active, 0);
                dev.big.push(d.active, 0);
                if (dev.big2) |g2| {
                    g2.push(d.read_bps, d.write_bps);
                    setText(dev.scale2, parse.rate(&b2, g2.top()));
                }
                const kind: []const u8 = if (d.ssd) |ssd| (if (ssd) (if (std.mem.startsWith(u8, d.name, "nvme")) "SSD (NVMe)" else "SSD") else "HDD") else "Disco";
                setText(dev.sub, std.fmt.bufPrintSentinel(&sub, "{s}  {d:.0} %", .{ kind, d.active }, 0) catch "");
                setTile(dev, 0, "{d:.0} %", .{d.active});
                setTile(dev, 1, "{s}", .{parse.rate(&b1, d.read_bps)});
                setTile(dev, 2, "{s}", .{parse.rate(&b2, d.write_bps)});
                setTile(dev, 3, "{s}", .{parse.bytes(&b1, @floatFromInt(d.capacity))});
            },
            .net => {
                const n = s.nics.items[dev.idx];
                dev.mini.push(n.rx_bps, n.tx_bps);
                dev.big.push(n.rx_bps, n.tx_bps);
                setText(dev.scale1, parse.bits(&b1, dev.big.top()));
                if (n.up) {
                    setText(dev.sub, std.fmt.bufPrintSentinel(&sub, "E: {s}  R: {s}", .{ parse.bits(&b1, n.tx_bps), parse.bits(&b2, n.rx_bps) }, 0) catch "");
                } else setText(dev.sub, "Desconectado");
                setTile(dev, 0, "{s}", .{parse.bits(&b1, n.tx_bps)});
                setTile(dev, 1, "{s}", .{parse.bits(&b2, n.rx_bps)});
                const ip = std.mem.sliceTo(&n.addr, 0);
                setTile(dev, 2, "{s}", .{if (ip.len > 0) ip else "—"});
                setTile(dev, 3, "{s}", .{n.name});
                setTile(dev, 4, "{s}", .{if (n.up) "Conectado" else "Desconectado"});
            },
            .gpu => {
                if (dev.idx >= s.gpus.items.len) continue;
                const g = s.gpus.items[dev.idx];
                if (!g.valid) continue;
                if (dev.row_widget) |rw| c.gtk_widget_set_visible(rw, 1);
                const gname = std.mem.sliceTo(&g.name, 0);
                var name_z: [128]u8 = undefined;
                if (dev.model_lbl) |ml| {
                    setText(ml, std.fmt.bufPrintSentinel(&name_z, "{s}", .{gname}, 0) catch "");
                }
                if (g.has_util) {
                    dev.mini.push(g.util, 0);
                    dev.big.push(g.util, 0);
                    setText(dev.sub, std.fmt.bufPrintSentinel(&sub, "{s}  {d:.0} %", .{ gname, g.util }, 0) catch "");
                    setTile(dev, 0, "{d:.0} %", .{g.util});
                } else {
                    setText(dev.sub, std.fmt.bufPrintSentinel(&sub, "{s}", .{gname}, 0) catch "");
                    setTile(dev, 0, "—", .{});
                }
                if (g.mem_total > 0) {
                    const vram = 100.0 * g.mem_used / @max(1.0, g.mem_total);
                    if (dev.big2) |g2| g2.push(vram, 0);
                    setTile(dev, 1, "{d:.1}/{d:.1} GB", .{ g.mem_used / 1073741824.0, g.mem_total / 1073741824.0 });
                } else {
                    setTile(dev, 1, "—", .{});
                }
                if (g.temp) |t| setTile(dev, 2, "{d:.0} °C", .{t}) else setTile(dev, 2, "—", .{});
                if (g.power) |p| setTile(dev, 3, "{d:.1} W", .{p}) else setTile(dev, 3, "—", .{});
            },
        }
    }
}

fn loadavg(buf: []u8) []const u8 {
    var tmp: [128]u8 = undefined;
    const fd = c.open("/proc/loadavg", c.O_RDONLY);
    if (fd < 0) return "—";
    defer _ = c.close(fd);
    const n = c.read(fd, &tmp, tmp.len);
    if (n <= 0) return "—";
    var it = std.mem.tokenizeScalar(u8, tmp[0..@intCast(n)], ' ');
    const a = it.next() orelse "";
    const b = it.next() orelse "";
    const d = it.next() orelse "";
    return std.fmt.bufPrint(buf, "{s} {s} {s}", .{ a, b, d }) catch "—";
}

// -------------------------------------------------------------------- GPU
fn pollGpu() void {
    // Only poll nvidia-smi when an NVIDIA DRM device is present; AMD/Intel are sampled natively via sysfs.
    if (!G.sampler.has_nvidia or G.gpu_busy or G.gpu_fail >= 3) return;
    var err: ?*c.GError = null;
    const argv = [_:null]?[*:0]const u8{ "nvidia-smi", "--query-gpu=name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw", "--format=csv,noheader,nounits" };
    const proc = c.g_subprocess_newv(&argv, c.G_SUBPROCESS_FLAGS_STDOUT_PIPE | c.G_SUBPROCESS_FLAGS_STDERR_SILENCE, &err);
    if (proc == null) {
        if (err) |e| c.g_error_free(e);
        G.gpu_fail = 3; // no nvidia-smi on this machine
        return;
    }
    G.gpu_busy = true;
    c.g_subprocess_communicate_utf8_async(proc, null, null, &onGpu, null);
}

fn onGpu(src: ?*c.GObject, res: ?*c.GAsyncResult, _: ?*anyopaque) callconv(.c) void {
    G.gpu_busy = false;
    const proc: *c.GSubprocess = @ptrCast(@alignCast(src));
    defer c.g_object_unref(proc);
    var out: [*c]u8 = null;
    if (c.g_subprocess_communicate_utf8_finish(proc, res, &out, null, null) == 0 or out == null) {
        G.gpu_fail += 1;
        return;
    }
    defer c.g_free(out);
    if (!G.sampler.setNvidiaGpus(std.mem.span(out))) {
        G.gpu_fail += 1;
        return;
    }
    G.gpu_fail = 0;
}

// ------------------------------------------------------------------- tick
fn tick(_: ?*anyopaque) callconv(.c) c_int {
    const snap = G.sampler.sample() catch return 1;
    pollGpu();
    updatePerformance(snap);
    if (visible("procs")) {
        updateProcesses(snap);
        resort(G.psort);
        c.gtk_widget_queue_draw(@ptrCast(@alignCast(G.pview)));
    }
    if (visible("details")) {
        updateDetails(snap);
        resort(G.dsort);
    }
    if (visible("users")) updateUsers(snap);
    if (c.getenv("ISYTASK_SORTTEST") != null) sortTest();

    var b: [128]u8 = undefined;
    const used = snap.mem_total - snap.mem_avail;
    const mem_pct = 100.0 * @as(f64, @floatFromInt(used)) / @as(f64, @floatFromInt(@max(1, snap.mem_total)));
    c.gtk_label_set_text(@ptrCast(@alignCast(G.status)), ui.fmtz(&b, "Procesos: {d}     Uso de CPU: {d:.0} %     Memoria física: {d:.0} %     Subprocesos: {d}", .{ snap.procs.len, snap.cpu_total, mem_pct, snap.n_threads }));
    return 1; // G_SOURCE_CONTINUE
}

var sort_tick: u32 = 0;

/// ISYTASK_SORTTEST=1: clicks Processes headers the way a user would and prints
/// the resulting order, so sorting is checked headless (no xdotool needed).
/// Each row prints the sort value next to the painted text: if they ever
/// differ, a double went through C varargs again (see ui.treeSetDouble).
fn sortTest() void {
    sort_tick += 1;
    // columns: 0 Nombre 1 Estado 2 CPU 3 Memoria 4 Disco 5 PID 6 Usuario
    const plan = [_]struct { col: c_int, label: []const u8 }{
        .{ .col = 3, .label = "Memoria" }, .{ .col = 3, .label = "Memoria(2)" },
        .{ .col = 5, .label = "PID" },     .{ .col = 0, .label = "Nombre" },
    };
    if (sort_tick < 6) return; // CPU needs a few samples to be meaningful
    const step = sort_tick - 6;
    if (step > plan.len) {
        std.debug.print("SORTTEST DONE\n", .{});
        std.process.exit(0);
    }
    if (step == 0) dumpProcs("(none, initial CPU)");
    if (step > 0) dumpProcs(plan[step - 1].label);
    if (step < plan.len) c.gtk_tree_view_column_clicked(c.gtk_tree_view_get_column(G.pview, plan[step].col));
}

fn dumpProcs(label: []const u8) void {
    const m: ?*c.GtkTreeModel = @ptrCast(@alignCast(G.psort));
    var id: c_int = -1;
    var ord: c.GtkSortType = 0;
    _ = c.gtk_tree_sortable_get_sort_column_id(@ptrCast(@alignCast(G.psort)), &id, &ord);
    std.debug.print("== after click {s}: sort_id={d} order={s}\n", .{ label, id, if (ord == c.GTK_SORT_DESCENDING) "desc" else "asc" });
    var sec: Iter = undefined;
    var ok = c.gtk_tree_model_get_iter_first(m, &sec);
    while (ok != 0) : (ok = c.gtk_tree_model_iter_next(m, &sec)) {
        var child: Iter = undefined;
        var k = c.gtk_tree_model_iter_children(m, &child, &sec);
        var n: usize = 0;
        while (k != 0 and n < 4) : ({
            k = c.gtk_tree_model_iter_next(m, &child);
            n += 1;
        }) {
            var name: [*c]u8 = null;
            var mt: [*c]u8 = null;
            var pid: c_int = 0;
            var mem: i64 = 0;
            var cpu: f64 = 0;
            c.gtk_tree_model_get(m, &child, @as(c_int, P.name), &name, @as(c_int, P.cpu_t), &mt, @as(c_int, P.pid), &pid, @as(c_int, P.mem), &mem, @as(c_int, P.cpu), &cpu, @as(c_int, -1));
            std.debug.print("   pid={d} cpu={d:.1} txt={s} mem={d} {s}\n", .{ pid, cpu, if (mt != null) std.mem.span(mt) else "?", mem, if (name != null) std.mem.span(name) else "?" });
            c.g_free(name);
            c.g_free(mt);
        }
        std.debug.print("   --\n", .{});
    }
}

fn onSearch(entry: *c.GtkSearchEntry, _: ?*anyopaque) callconv(.c) void {
    const txt = std.mem.span(c.gtk_editable_get_text(@ptrCast(@alignCast(entry))));
    const n = @min(txt.len, G.query.len);
    @memcpy(G.query[0..n], txt[0..n]);
    G.query_len = n;
    c.gtk_tree_model_filter_refilter(@ptrCast(@alignCast(G.pfilter)));
    c.gtk_tree_model_filter_refilter(@ptrCast(@alignCast(G.dfilter)));
    c.gtk_tree_view_expand_all(G.pview);
}

// --------------------------------------------------------- end task / menu
const Target = struct { pids: [512]i32 = undefined, n: usize = 0, name: [128]u8 = @splat(0), risky: bool = false };

const critical = [_][]const u8{
    "systemd",       "init",            "gnome-shell",   "Xorg",           "Xwayland",
    "gnome-session-binary", "gdm",      "gdm-x-session", "gdm-wayland-session", "dbus-daemon",
    "dbus-broker",   "pipewire",        "wireplumber",   "pulseaudio",     "NetworkManager",
    "polkitd",       "gnome-keyring-daemon", "mutter",   "kthreadd",       "isytask",
    "sshd",          "login",           "agetty",        "systemd-logind", "udisksd",
};

/// What the selected row points at: one pid, or every pid of an app group.
fn selected(view: *c.GtkTreeView) ?Target {
    const sel = c.gtk_tree_view_get_selection(view);
    var model: ?*c.GtkTreeModel = null;
    var it: Iter = undefined;
    if (c.gtk_tree_selection_get_selected(sel, &model, &it) == 0) return null;
    var t: Target = .{};
    var name: ?[*:0]u8 = null;
    if (view == G.pview) {
        const kind = ui.getInt(model, &it, P.kind);
        if (kind == 0) return null;
        c.gtk_tree_model_get(model, &it, @as(c_int, P.name), &name, @as(c_int, -1));
        const pid = ui.getInt(model, &it, P.pid);
        if (pid > 0) {
            t.pids[0] = pid;
            t.n = 1;
        } else {
            var child: Iter = undefined;
            var ok = c.gtk_tree_model_iter_children(model, &child, &it);
            while (ok != 0 and t.n < t.pids.len) : (ok = c.gtk_tree_model_iter_next(model, &child)) {
                t.pids[t.n] = ui.getInt(model, &child, P.pid);
                t.n += 1;
            }
        }
    } else {
        c.gtk_tree_model_get(model, &it, @as(c_int, D.name), &name, @as(c_int, -1));
        t.pids[0] = ui.getInt(model, &it, D.pid);
        t.n = 1;
    }
    if (name) |n| {
        const s = std.mem.span(n);
        const k = @min(s.len, t.name.len - 1);
        @memcpy(t.name[0..k], s[0..k]);
        c.g_free(n);
    }
    // never let one click take down the session: confirm system/other-user/critical
    for (t.pids[0..t.n]) |pid| {
        if (pid <= 2 or pid == G.self_pid) t.risky = true;
        for (G.sampler.snap.procs) |p| {
            if (p.pid != pid) continue;
            if (p.uid != G.sampler.self_uid or p.kernel) t.risky = true;
            for (critical) |cn| {
                if (std.mem.eql(u8, cn, p.name)) t.risky = true;
            }
        }
    }
    return t;
}

fn currentView() *c.GtkTreeView {
    if (G.menu_view) |v| return v;
    return if (visible("details")) G.dview else G.pview;
}

var pending: Target = .{};
var pending_sig: c_int = 0;

fn endTask(sig: c_int) void {
    const t = selected(currentView()) orelse return;
    if (t.risky) {
        pending = t;
        pending_sig = sig;
        var body: [384]u8 = undefined;
        const b = std.fmt.bufPrintSentinel(&body, "«{s}» es un proceso del sistema, de otro usuario o crítico para la sesión. Finalizarlo puede cerrar tu sesión o dejar el sistema inestable.", .{std.mem.sliceTo(&t.name, 0)}, 0) catch "";
        const dlg = c.adw_alert_dialog_new("¿Finalizar proceso del sistema?", b.ptr);
        c.adw_alert_dialog_add_response(@ptrCast(@alignCast(dlg)), "cancel", "Cancelar");
        c.adw_alert_dialog_add_response(@ptrCast(@alignCast(dlg)), "kill", "Finalizar proceso");
        c.adw_alert_dialog_set_response_appearance(@ptrCast(@alignCast(dlg)), "kill", c.ADW_RESPONSE_DESTRUCTIVE);
        c.adw_alert_dialog_set_default_response(@ptrCast(@alignCast(dlg)), "cancel");
        c.adw_alert_dialog_set_close_response(@ptrCast(@alignCast(dlg)), "cancel");
        ui.connect(dlg, "response", &onConfirmKill, null);
        c.adw_dialog_present(@ptrCast(@alignCast(dlg)), G.win);
        return;
    }
    signalTarget(t, sig);
}

fn onConfirmKill(_: *c.AdwAlertDialog, resp: [*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    if (std.mem.eql(u8, std.mem.span(resp), "kill")) signalTarget(pending, pending_sig);
}

fn signalTarget(t: Target, sig: c_int) void {
    var denied = false;
    for (t.pids[0..t.n]) |pid| {
        if (pid <= 0) continue;
        if (c.kill(pid, sig) != 0) denied = true;
    }
    if (denied) toast("Acceso denegado: el proceso pertenece a otro usuario o al sistema.");
    _ = tick(null);
}

fn onEndClicked(_: *c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    G.menu_view = null;
    endTask(c.SIGTERM);
}

fn actEnd(_: *c.GSimpleAction, _: ?*c.GVariant, _: ?*anyopaque) callconv(.c) void {
    endTask(c.SIGTERM);
}
fn actKill(_: *c.GSimpleAction, _: ?*c.GVariant, _: ?*anyopaque) callconv(.c) void {
    endTask(c.SIGKILL);
}
fn actStop(_: *c.GSimpleAction, _: ?*c.GVariant, _: ?*anyopaque) callconv(.c) void {
    endTask(c.SIGSTOP);
}
fn actCont(_: *c.GSimpleAction, _: ?*c.GVariant, _: ?*anyopaque) callconv(.c) void {
    const t = selected(currentView()) orelse return;
    signalTarget(t, c.SIGCONT);
}
fn actFind(_: *c.GSimpleAction, _: ?*c.GVariant, _: ?*anyopaque) callconv(.c) void {
    _ = c.gtk_widget_grab_focus(G.search);
}

fn actPrio(_: *c.GSimpleAction, param: ?*c.GVariant, _: ?*anyopaque) callconv(.c) void {
    const nice = c.g_variant_get_int32(param);
    const t = selected(currentView()) orelse return;
    var failed = false;
    for (t.pids[0..t.n]) |pid| {
        if (c.setpriority(c.PRIO_PROCESS, @intCast(pid), nice) != 0) failed = true;
    }
    if (failed) toast("No se pudo cambiar la prioridad (subirla requiere permisos de administrador).");
    _ = tick(null);
}

fn actOpen(_: *c.GSimpleAction, _: ?*c.GVariant, _: ?*anyopaque) callconv(.c) void {
    const t = selected(currentView()) orelse return;
    for (G.sampler.snap.procs) |p| {
        if (p.pid != t.pids[0]) continue;
        if (p.exe.len == 0) {
            toast("No se puede leer la ruta del ejecutable de este proceso.");
            return;
        }
        const file = c.g_file_new_for_path(p.exe.ptr);
        defer c.g_object_unref(file);
        const l = c.gtk_file_launcher_new(file);
        c.gtk_file_launcher_open_containing_folder(l, @ptrCast(@alignCast(G.win)), null, null, null);
        return;
    }
}

fn actCopy(_: *c.GSimpleAction, _: ?*c.GVariant, _: ?*anyopaque) callconv(.c) void {
    const t = selected(currentView()) orelse return;
    for (G.sampler.snap.procs) |p| {
        if (p.pid != t.pids[0]) continue;
        const clip = c.gtk_widget_get_clipboard(G.win);
        c.gdk_clipboard_set_text(clip, (if (p.cmdline.len > 0) p.cmdline else p.name).ptr);
        toast("Línea de comandos copiada");
        return;
    }
}

fn buildActions(win: *c.GtkWidget) void {
    const map: *c.GActionMap = @ptrCast(@alignCast(win));
    const plain = [_]struct { n: [:0]const u8, f: *const fn (*c.GSimpleAction, ?*c.GVariant, ?*anyopaque) callconv(.c) void }{
        .{ .n = "end", .f = &actEnd },   .{ .n = "kill", .f = &actKill }, .{ .n = "stop", .f = &actStop },
        .{ .n = "cont", .f = &actCont }, .{ .n = "open", .f = &actOpen }, .{ .n = "copy", .f = &actCopy },
        .{ .n = "find", .f = &actFind },
    };
    for (plain) |p| {
        const a = c.g_simple_action_new(p.n.ptr, null);
        ui.connect(a, "activate", p.f, null);
        c.g_action_map_add_action(map, @ptrCast(@alignCast(a)));
    }
    const prio = c.g_simple_action_new("prio", @ptrCast("i")); // G_VARIANT_TYPE_INT32 is an untranslatable cast macro
    ui.connect(prio, "activate", &actPrio, null);
    c.g_action_map_add_action(map, @ptrCast(@alignCast(prio)));

    const menu = c.g_menu_new();
    const s1 = c.g_menu_new();
    c.g_menu_append(s1, "Finalizar tarea", "win.end");
    c.g_menu_append(s1, "Forzar cierre", "win.kill");
    c.g_menu_append(s1, "Suspender", "win.stop");
    c.g_menu_append(s1, "Reanudar", "win.cont");
    c.g_menu_append_section(menu, null, @ptrCast(@alignCast(s1)));
    const pm = c.g_menu_new();
    const prios = [_]struct { l: [:0]const u8, v: [:0]const u8 }{
        .{ .l = "Alta (-10)", .v = "win.prio(-10)" },     .{ .l = "Superior a lo normal (-5)", .v = "win.prio(-5)" },
        .{ .l = "Normal (0)", .v = "win.prio(0)" },       .{ .l = "Inferior a lo normal (10)", .v = "win.prio(10)" },
        .{ .l = "Baja (19)", .v = "win.prio(19)" },
    };
    for (prios) |p| c.g_menu_append(pm, p.l.ptr, p.v.ptr);
    const s2 = c.g_menu_new();
    c.g_menu_append_submenu(s2, "Establecer prioridad", @ptrCast(@alignCast(pm)));
    c.g_menu_append(s2, "Abrir ubicación del archivo", "win.open");
    c.g_menu_append(s2, "Copiar línea de comandos", "win.copy");
    c.g_menu_append_section(menu, null, @ptrCast(@alignCast(s2)));
    G.menu = c.gtk_popover_menu_new_from_model(@ptrCast(@alignCast(menu)));
    c.gtk_popover_set_has_arrow(@ptrCast(@alignCast(G.menu)), 0);
    c.gtk_widget_set_halign(G.menu, c.GTK_ALIGN_START);
}

fn attachContextMenu(view: *c.GtkTreeView) void {
    const click = c.gtk_gesture_click_new();
    c.gtk_gesture_single_set_button(@ptrCast(@alignCast(click)), 3);
    ui.connect(click, "pressed", &onRightClick, view);
    c.gtk_widget_add_controller(@ptrCast(@alignCast(view)), @ptrCast(@alignCast(click)));
    const keys = c.gtk_event_controller_key_new();
    ui.connect(keys, "key-pressed", &onKey, view);
    c.gtk_widget_add_controller(@ptrCast(@alignCast(view)), keys);
}

fn onRightClick(_: *c.GtkGestureClick, _: c_int, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
    const view: *c.GtkTreeView = @ptrCast(@alignCast(data));
    var bx: c_int = 0;
    var by: c_int = 0;
    c.gtk_tree_view_convert_widget_to_bin_window_coords(view, @intFromFloat(x), @intFromFloat(y), &bx, &by);
    var path: ?*c.GtkTreePath = null;
    if (c.gtk_tree_view_get_path_at_pos(view, bx, by, &path, null, null, null) == 0) return;
    defer c.gtk_tree_path_free(path);
    c.gtk_tree_selection_select_path(c.gtk_tree_view_get_selection(view), path);
    if (selected(view) == null) return;
    G.menu_view = view;
    if (c.gtk_widget_get_parent(G.menu) != @as(?*c.GtkWidget, @ptrCast(@alignCast(view)))) {
        if (c.gtk_widget_get_parent(G.menu) != null) c.gtk_widget_unparent(G.menu);
        c.gtk_widget_set_parent(G.menu, @ptrCast(@alignCast(view)));
    }
    const rect: c.GdkRectangle = .{ .x = @intFromFloat(x), .y = @intFromFloat(y), .width = 1, .height = 1 };
    c.gtk_popover_set_pointing_to(@ptrCast(@alignCast(G.menu)), &rect);
    c.gtk_popover_popup(@ptrCast(@alignCast(G.menu)));
}

fn onKey(_: *c.GtkEventControllerKey, key: c_uint, _: c_uint, _: c.GdkModifierType, data: ?*anyopaque) callconv(.c) c_int {
    if (key != c.GDK_KEY_Delete) return 0;
    G.menu_view = @ptrCast(@alignCast(data));
    endTask(c.SIGTERM);
    return 1;
}

// ------------------------------------------------------------ run new task
var run_entry: ?*c.GtkWidget = null;

fn onRunTask(_: *c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    const dlg = c.adw_alert_dialog_new("Crear nueva tarea", "Escriba el nombre del programa o comando que desea abrir.");
    const entry = c.gtk_entry_new();
    c.gtk_entry_set_activates_default(@ptrCast(@alignCast(entry)), 1);
    c.gtk_entry_set_placeholder_text(@ptrCast(@alignCast(entry)), "p. ej. gnome-text-editor");
    run_entry = entry;
    c.adw_alert_dialog_set_extra_child(@ptrCast(@alignCast(dlg)), entry);
    c.adw_alert_dialog_add_response(@ptrCast(@alignCast(dlg)), "cancel", "Cancelar");
    c.adw_alert_dialog_add_response(@ptrCast(@alignCast(dlg)), "run", "Aceptar");
    c.adw_alert_dialog_set_response_appearance(@ptrCast(@alignCast(dlg)), "run", c.ADW_RESPONSE_SUGGESTED);
    c.adw_alert_dialog_set_default_response(@ptrCast(@alignCast(dlg)), "run");
    c.adw_alert_dialog_set_close_response(@ptrCast(@alignCast(dlg)), "cancel");
    ui.connect(dlg, "response", &onRunResponse, null);
    c.adw_dialog_present(@ptrCast(@alignCast(dlg)), G.win);
}

fn onRunResponse(_: *c.AdwAlertDialog, resp: [*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    if (!std.mem.eql(u8, std.mem.span(resp), "run")) return;
    const e = run_entry orelse return;
    const cmd = c.gtk_editable_get_text(@ptrCast(@alignCast(e)));
    if (std.mem.span(cmd).len == 0) return;
    var err: ?*c.GError = null;
    if (c.g_spawn_command_line_async(cmd, &err) == 0) {
        if (err) |er| {
            toast(er.message);
            c.g_error_free(er);
        }
    }
}
