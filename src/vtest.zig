const std = @import("std");
const c = @import("c");
pub fn main() !void {
    var types = [_]c.GType{ c.G_TYPE_DOUBLE, c.G_TYPE_INT64, c.G_TYPE_STRING };
    const store = c.gtk_list_store_newv(3, &types);
    c.gtk_tree_sortable_set_sort_column_id(@ptrCast(store), 0, c.GTK_SORT_DESCENDING);
    var id: c_int = -99;
    var ord: c.GtkSortType = 9;
    const r = c.gtk_tree_sortable_get_sort_column_id(@ptrCast(store), &id, &ord);
    std.debug.print("get_sort ret={d} id={d} order={d} DESC={d}\n", .{ r, id, ord, c.GTK_SORT_DESCENDING });
    for ([_]f64{ 1, 30, 5, 0.5, 12 }) |v| {
        var it: c.GtkTreeIter = undefined;
        c.gtk_list_store_append(store, &it);
        c.gtk_list_store_set(store, &it, @as(c_int, 0), v, @as(c_int, -1));
    }
    var it: c.GtkTreeIter = undefined;
    var ok = c.gtk_tree_model_get_iter_first(@ptrCast(store), &it);
    while (ok != 0) : (ok = c.gtk_tree_model_iter_next(@ptrCast(store), &it)) {
        var rd: f64 = -1;
        c.gtk_tree_model_get(@ptrCast(store), &it, @as(c_int, 0), &rd, @as(c_int, -1));
        std.debug.print("{d} ", .{rd});
    }
    std.debug.print("\n", .{});
}
