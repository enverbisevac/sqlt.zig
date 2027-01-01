//! Runs rendered queries against a real, in-memory SQLite database.

const std = @import("std");
const sqlt = @import("sqlt_zig");
const testing = std.testing;
const gpa = testing.allocator;

const c = struct {
    const Handle = opaque {};
    const Stmt = opaque {};
    const ok = 0;
    const row = 100;
    const done = 101;
    extern fn sqlite3_open(path: [*:0]const u8, db: *?*Handle) c_int;
    extern fn sqlite3_close(db: ?*Handle) c_int;
    extern fn sqlite3_errmsg(db: ?*Handle) [*:0]const u8;
    extern fn sqlite3_changes(db: ?*Handle) c_int;
    extern fn sqlite3_prepare_v2(db: ?*Handle, sql: [*]const u8, len: c_int, stmt: *?*Stmt, tail: ?*?[*]const u8) c_int;
    extern fn sqlite3_finalize(stmt: ?*Stmt) c_int;
    extern fn sqlite3_step(stmt: ?*Stmt) c_int;
    extern fn sqlite3_bind_parameter_count(stmt: ?*Stmt) c_int;
    extern fn sqlite3_bind_null(stmt: ?*Stmt, i: c_int) c_int;
    extern fn sqlite3_bind_int64(stmt: ?*Stmt, i: c_int, v: i64) c_int;
    extern fn sqlite3_bind_double(stmt: ?*Stmt, i: c_int, v: f64) c_int;
    extern fn sqlite3_bind_text(stmt: ?*Stmt, i: c_int, v: [*]const u8, len: c_int, destructor: ?*const anyopaque) c_int;
    extern fn sqlite3_bind_blob(stmt: ?*Stmt, i: c_int, v: [*]const u8, len: c_int, destructor: ?*const anyopaque) c_int;
    extern fn sqlite3_column_int64(stmt: ?*Stmt, i: c_int) i64;
    extern fn sqlite3_column_bytes(stmt: ?*Stmt, i: c_int) c_int;
    extern fn sqlite3_column_blob(stmt: ?*Stmt, i: c_int) ?[*]const u8;
};

const Db = struct {
    handle: ?*c.Handle,

    fn open() !Db {
        var db: Db = .{ .handle = null };
        try testing.expectEqual(c.ok, c.sqlite3_open(":memory:", &db.handle));
        return db;
    }

    fn close(db: Db) void {
        _ = c.sqlite3_close(db.handle);
    }

    fn run(db: Db, sql: []const u8, args: []const sqlt.Value) !Rows {
        var stmt: ?*c.Stmt = null;
        if (c.sqlite3_prepare_v2(db.handle, sql.ptr, @intCast(sql.len), &stmt, null) != c.ok) {
            std.debug.print("{s}\n  {s}\n", .{ c.sqlite3_errmsg(db.handle), sql });
            return error.Prepare;
        }
        errdefer _ = c.sqlite3_finalize(stmt);
        // SQLite itself must agree with us on how many arguments there are.
        try testing.expectEqual(args.len, @as(usize, @intCast(c.sqlite3_bind_parameter_count(stmt))));
        for (args, 1..) |arg, n| {
            const i: c_int = @intCast(n);
            try testing.expectEqual(c.ok, switch (arg) {
                .null => c.sqlite3_bind_null(stmt, i),
                .bool => |v| c.sqlite3_bind_int64(stmt, i, @intFromBool(v)),
                .int => |v| c.sqlite3_bind_int64(stmt, i, v),
                .float => |v| c.sqlite3_bind_double(stmt, i, v),
                .text => |v| c.sqlite3_bind_text(stmt, i, v.ptr, @intCast(v.len), null),
                .blob => |v| c.sqlite3_bind_blob(stmt, i, v.ptr, @intCast(v.len), null),
                .uint, .array => return error.UnsupportedBySqlite,
            });
        }
        return .{ .stmt = stmt };
    }

    fn count(db: Db, tmpl: anytype, data: @TypeOf(tmpl).Data) !usize {
        const query = try tmpl.process(gpa, data);
        defer query.deinit();
        const rows = try db.run(query.sql, query.args);
        defer rows.close();
        var n: usize = 0;
        while (try rows.next()) n += 1;
        return n;
    }

    /// Runs a statement and returns the number of rows it changed.
    fn exec(db: Db, tmpl: anytype, data: @TypeOf(tmpl).Data) !usize {
        try testing.expectEqual(0, try db.count(tmpl, data));
        return @intCast(c.sqlite3_changes(db.handle));
    }
};

const Rows = struct {
    stmt: ?*c.Stmt,

    fn close(rows: Rows) void {
        _ = c.sqlite3_finalize(rows.stmt);
    }

    fn next(rows: Rows) !bool {
        return switch (c.sqlite3_step(rows.stmt)) {
            c.row => true,
            c.done => false,
            else => error.Step,
        };
    }

    fn text(rows: Rows, column: c_int) []const u8 {
        const len: usize = @intCast(c.sqlite3_column_bytes(rows.stmt, column));
        return if (c.sqlite3_column_blob(rows.stmt, column)) |ptr| ptr[0..len] else "";
    }
};

const Status = enum { active, inactive, pending };
const seed_size = 1000;

const create = sqlt.parse(struct { table: []const u8 },
    \\CREATE TABLE {{ table }} (
    \\  id INTEGER PRIMARY KEY, name TEXT NOT NULL, age INTEGER NOT NULL,
    \\  status TEXT NOT NULL, active INTEGER NOT NULL, meta BLOB
    \\)
, .{});

const Insert = struct { id: ?i64 = null, name: []const u8, age: u8, status: Status, active: bool, meta: ?sqlt.Blob = null };
const insert = sqlt.parse(Insert, "INSERT INTO users (id, name, age, status, active, meta) VALUES (:id, :name, :age, :status, :active, :meta)", .{});

const ById = struct { id: i64 };
const select_by_id = sqlt.parse(ById, "SELECT id, name, meta FROM users WHERE id = :id", .{});
const select_by_id_qmark = sqlt.parse(ById, "SELECT id, name, meta FROM users WHERE id = :id", .{ .dialect = .mysql });
const delete_by_id = sqlt.parse(ById, "DELETE FROM users WHERE id = :id", .{});
const update_status = sqlt.parse(struct { id: i64, status: Status }, "UPDATE users SET status = :status WHERE id = :id", .{});

const Search = struct { name: ?[]const u8 = null, min_age: ?i64 = null, status: ?Status = null };
const search = sqlt.parse(Search,
    \\SELECT id FROM users WHERE 1=1
    \\{%- if (name != null) %} AND name = :name{% end %}
    \\{%- if (min_age != null) %} AND age >= :min_age{% end %}
    \\{%- if (status != null) %} AND status = :status{% end %}
    \\ORDER BY id
, .{ .validate_sql = true });

const by_ids = sqlt.parse(struct { ids: []const i64 }, "SELECT id FROM users WHERE 1=1 {% if (ids.len > 0) %}AND id IN (:ids){% end %}", .{ .validate_sql = true });
const by_ids_allow_empty = sqlt.parse(struct {
    ids: []const i64,
    pub const db = .{ .ids = .{ .allow_empty = true } };
}, "SELECT id FROM users WHERE id IN (:ids)", .{ .validate_sql = true });

const Filter = union(enum) { name_like: []const u8, min_age: u8, statuses: []const Status };
const filtered = sqlt.parse(struct { filters: []const Filter, sort: enum { id, name } = .id, desc: bool = false },
    \\SELECT id FROM users WHERE 1=1
    \\{%- for (filters) |filter| -%}
    \\  {% switch (filter) %}
    \\    {%- .name_like => |text| %}{% const pattern = text ++ "%" %} AND name LIKE :pattern
    \\    {%- .min_age => |age| %} AND age >= :age
    \\    {%- .statuses => |list| %}{% if (list.len > 0) %} AND status IN (:list){% else %} AND 1=0{% end %}
    \\  {%- end -%}
    \\{% end %}
    \\ORDER BY {{ sort }} {{ if (desc) "DESC" else "ASC" }}
, .{ .validate_sql = true });

const Row = struct { id: i64, name: []const u8, age: u8, status: Status };
const insert_many = sqlt.parse(struct { rows: []const Row },
    \\{% if (rows.len == 0) %}{% return error.NoRows %}{% end -%}
    \\INSERT INTO users (id, name, age, status, active) VALUES
    \\{%- for (rows, 0..) |row, i| %}{% if (i > 0) %},{% end %} (:row.id, :row.name, :row.age, :row.status, 1){% end %}
, .{ .validate_sql = true });

fn seeded() !Db {
    const db = try Db.open();
    errdefer db.close();
    _ = try db.count(create, .{ .table = "users" });
    for (1..seed_size + 1) |i| {
        var buf: [16]u8 = undefined;
        try testing.expectEqual(1, try db.exec(insert, .{
            .id = @intCast(i),
            .name = try std.fmt.bufPrint(&buf, "User{d}", .{i}),
            .age = @intCast(18 + i % 50),
            .status = @fromBackingInt(@intCast(i % 3)),
            .active = i % 2 == 1,
        }));
    }
    return db;
}

test "select by id in both placeholder styles" {
    const db = try seeded();
    defer db.close();
    inline for (.{ select_by_id, select_by_id_qmark }) |tmpl| {
        for ([_]i64{ 1, 42, 500, seed_size }) |id| {
            const query = try tmpl.process(gpa, .{ .id = id });
            defer query.deinit();
            const rows = try db.run(query.sql, query.args);
            defer rows.close();
            try testing.expect(try rows.next());
            try testing.expectEqual(id, c.sqlite3_column_int64(rows.stmt, 0));
            var buf: [16]u8 = undefined;
            try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "User{d}", .{id}), rows.text(1));
            try testing.expect(!try rows.next());
        }
        try testing.expectEqual(0, try db.count(tmpl, .{ .id = 99999 }));
    }
}

test "conditional search" {
    const db = try seeded();
    defer db.close();
    try testing.expectEqual(seed_size, try db.count(search, .{}));
    try testing.expectEqual(1, try db.count(search, .{ .name = "User100" }));
    try testing.expectEqual(0, try db.count(search, .{ .name = "" }));
    try testing.expectEqual(333, try db.count(search, .{ .status = .active }));
    try testing.expectEqual(1, try db.count(search, .{ .name = "User5", .status = .pending, .min_age = 23 }));
    // ages are 18 + i % 50, so each value occurs 20 times
    try testing.expectEqual(20 * 38, try db.count(search, .{ .min_age = 30 }));
}

test "IN lists" {
    const db = try seeded();
    defer db.close();
    try testing.expectEqual(3, try db.count(by_ids, .{ .ids = &.{ 1, 500, 999 } }));
    try testing.expectEqual(0, try db.count(by_ids, .{ .ids = &.{ 99998, 99999 } }));
    try testing.expectEqual(seed_size, try db.count(by_ids, .{ .ids = &.{} }));
    try testing.expectEqual(0, try db.count(by_ids_allow_empty, .{ .ids = &.{} }));
    var ids: [500]i64 = undefined;
    for (&ids, 1..) |*id, i| id.* = @intCast(i);
    try testing.expectEqual(500, try db.count(by_ids, .{ .ids = &ids }));
}

test "insert, update and delete" {
    const db = try seeded();
    defer db.close();
    const hostile = "x'); DROP TABLE users; --";
    try testing.expectEqual(1, try db.exec(insert, .{
        .id = 5000,
        .name = hostile,
        .age = 30,
        .status = .active,
        .active = true,
        .meta = .{ .bytes = "\x00\x01" },
    }));
    const query = try select_by_id.process(gpa, .{ .id = 5000 });
    defer query.deinit();
    {
        const rows = try db.run(query.sql, query.args);
        defer rows.close();
        try testing.expect(try rows.next());
        try testing.expectEqualStrings(hostile, rows.text(1));
        try testing.expectEqualStrings("\x00\x01", rows.text(2));
    }
    try testing.expectEqual(1, try db.exec(update_status, .{ .id = 5000, .status = .inactive }));
    try testing.expectEqual(1, try db.count(search, .{ .name = hostile, .status = .inactive }));
    try testing.expectEqual(1, try db.exec(delete_by_id, .{ .id = 5000 }));
    try testing.expectEqual(seed_size, try db.count(search, .{}));
}

test "filters from a tagged union" {
    const db = try seeded();
    defer db.close();
    try testing.expectEqual(seed_size, try db.count(filtered, .{ .filters = &.{} }));
    // User10, User100 to User109, and User1000
    try testing.expectEqual(12, try db.count(filtered, .{ .filters = &.{.{ .name_like = "User10" }}, .sort = .name, .desc = true }));
    try testing.expectEqual(2 * 333 + 1, try db.count(filtered, .{ .filters = &.{.{ .statuses = &.{ .active, .inactive } }} }));
    try testing.expectEqual(0, try db.count(filtered, .{ .filters = &.{ .{ .min_age = 20 }, .{ .statuses = &.{} } } }));
}

test "bulk insert" {
    const db = try seeded();
    defer db.close();
    try testing.expectEqual(2, try db.exec(insert_many, .{ .rows = &.{
        .{ .id = 2001, .name = "Ada", .age = 36, .status = .active },
        .{ .id = 2002, .name = "Bob", .age = 40, .status = .pending },
    } }));
    try testing.expectEqual(1, try db.count(search, .{ .name = "Bob", .status = .pending }));
}
