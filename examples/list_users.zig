const std = @import("std");
const sqlt = @import("sqlt_zig");

const ListUsers = struct {
    table: []const u8 = "users",
    filters: []const Filter = &.{},
    sort: Sort = .id,
    limit: i64 = 50,

    const Filter = union(enum) {
        name: []const u8,
        min_age: i64,
        ids: []const i64,
    };

    // Only these columns can ever reach the SQL.
    const Sort = enum { id, name, created_at };
};

const list_users = sqlt.parse(ListUsers,
    \\SELECT id, name FROM {{ table }}
    \\WHERE deleted_at IS NULL
    \\{%- for (filters) |filter| -%}
    \\  {% switch (filter) %}
    \\    {%- .name => |name| %} AND name = :name
    \\    {%- .min_age => |age| %} AND age >= :age
    \\    {%- .ids => |ids| %}{% if (ids.len > 0) %} AND id IN (:ids){% else %} AND FALSE{% end %}
    \\  {%- end -%}
    \\{% end %}
    \\ORDER BY {{ sort }} LIMIT :limit
, .{ .dialect = .postgres, .validate_sql = true });

pub fn main(init: std.process.Init) !void {
    try show(init.gpa, .{});
    try show(init.gpa, .{
        .filters = &.{ .{ .min_age = 18 }, .{ .name = "Ada" }, .{ .ids = &.{ 1, 2, 3 } } },
        .sort = .created_at,
    });
}

fn show(gpa: std.mem.Allocator, data: ListUsers) !void {
    const query = try list_users.process(gpa, data);
    defer query.deinit();
    std.debug.print("{s}\n", .{query.sql});
    for (query.args, 1..) |arg, i| switch (arg) {
        .text => |text| std.debug.print("  ${d} = '{s}'\n", .{ i, text }),
        else => std.debug.print("  ${d} = {any}\n", .{ i, arg }),
    };
}
