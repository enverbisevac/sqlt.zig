//! End-to-end tests of the public API.

const std = @import("std");
const sqlt = @import("root.zig");
const testing = std.testing;
const Value = sqlt.Value;

const ById = struct { id: i64 };
const Ids = struct { ids: []const i64 };
const IdsArray = struct {
    ids: ?[]const i64,
    pub const db = .{ .ids = .{ .array = true } };
};
const IdsAllowEmpty = struct {
    ids: ?[]const i64,
    pub const db = .{ .ids = .{ .allow_empty = true } };
};

fn expectQuery(tmpl: anytype, data: @TypeOf(tmpl).Data, sql: []const u8, args: []const Value) !void {
    const query = try tmpl.process(testing.allocator, data);
    defer query.deinit();
    try testing.expectEqualStrings(sql, query.sql);
    try testing.expectEqualDeep(args, query.args);
}

/// Renders a template that only needs its SQL checked.
fn expectSql(comptime T: type, comptime source: []const u8, data: T, sql: []const u8) !void {
    errdefer std.debug.print("case: {s}\n", .{source});
    const query = try sqlt.parse(T, source, .{}).process(testing.allocator, data);
    defer query.deinit();
    try testing.expectEqualStrings(sql, query.sql);
}

fn expectAccepted(comptime T: type, comptime sql: []const u8) !void {
    if (comptime sqlt.check(T, sql, .{})) |message| {
        std.debug.print("rejected: {s}\n  {s}\n", .{ sql, message });
        return error.Rejected;
    }
}

fn expectRejected(comptime T: type, comptime sql: []const u8, comptime want: []const u8) !void {
    const message = comptime sqlt.check(T, sql, .{}) orelse {
        std.debug.print("accepted: {s}\n", .{sql});
        return error.Accepted;
    };
    if (std.mem.find(u8, message, want) == null) {
        std.debug.print("case: {s}\n  message: {s}\n", .{ sql, message });
        return error.WrongMessage;
    }
}

test "quick start" {
    const ListUsers = struct { table: []const u8, min_age: i64, ids: []const i64 };
    const list_users = sqlt.parse(ListUsers,
        \\SELECT * FROM {{ table }}
        \\WHERE age > :min_age
        \\{%- if (ids.len > 0) %} AND id IN (:ids){% end %}
    , .{ .dialect = .postgres });
    try expectQuery(list_users, .{ .table = "users", .min_age = 18, .ids = &.{ 1, 2, 3 } },
        \\SELECT * FROM users
        \\WHERE age > $1 AND id IN ($2, $3, $4)
    , &.{ .{ .int = 18 }, .{ .int = 1 }, .{ .int = 2 }, .{ .int = 3 } });
}

test "placeholders follow the dialect" {
    const sql = "SELECT * FROM users WHERE id = :id AND other = :id";
    inline for (.{ .postgres, .sqlite }) |dialect| {
        try expectQuery(sqlt.parse(ById, sql, .{ .dialect = dialect }), .{ .id = 7 }, "SELECT * FROM users WHERE id = $1 AND other = $2", &.{ .{ .int = 7 }, .{ .int = 7 } });
    }
    inline for (.{ .mysql, .clickhouse }) |dialect| {
        try expectQuery(sqlt.parse(ById, sql, .{ .dialect = dialect }), .{ .id = 7 }, "SELECT * FROM users WHERE id = ? AND other = ?", &.{ .{ .int = 7 }, .{ .int = 7 } });
    }
}

test "templates without statements are rendered at compile time" {
    const tmpl = sqlt.parse(ById, "SELECT * FROM t WHERE id = :id", .{});
    const a = try tmpl.process(testing.allocator, .{ .id = 1 });
    defer a.deinit();
    const b = try tmpl.process(testing.allocator, .{ .id = 2 });
    defer b.deinit();
    try testing.expectEqual(a.sql.ptr, b.sql.ptr);
}

test "if, else if and optionals" {
    const S = struct { name: ?[]const u8 = null, age: i64 = 0, active: ?bool = null };
    const source = "SELECT 1 FROM t WHERE 1=1{% if (name) |n| %} AND name = :n{% end %}" ++
        "{% if (age > 10 and active orelse false) %} AND age > :age{% else if (active) |_| %} AND active{% else %} AND 2=2{% end %}";
    const tmpl = sqlt.parse(S, source, .{});
    try expectQuery(tmpl, .{}, "SELECT 1 FROM t WHERE 1=1 AND 2=2", &.{});
    try expectQuery(tmpl, .{ .name = "" }, "SELECT 1 FROM t WHERE 1=1 AND name = $1 AND 2=2", &.{.{ .text = "" }});
    try expectQuery(tmpl, .{ .name = "a", .age = 11, .active = true }, "SELECT 1 FROM t WHERE 1=1 AND name = $1 AND age > $2", &.{ .{ .text = "a" }, .{ .int = 11 } });
    try expectQuery(tmpl, .{ .age = 11, .active = false }, "SELECT 1 FROM t WHERE 1=1 AND active", &.{});
}

const Sort = enum {
    name,
    created_at,

    pub fn column(sort: Sort) []const u8 {
        return switch (sort) {
            .name => "u.name",
            .created_at => "u.created_at",
        };
    }
};

test "expressions" {
    const Inner = struct { x: u8 = 7, label: []const u8 = "in" };
    const S = struct {
        a: i64 = 2,
        b: u8 = 250,
        f: f32 = 1.5,
        s: []const u8 = "x",
        z: [:0]const u8 = "zz",
        sort: Sort = .created_at,
        o: ?i64 = null,
        os: ?[]const u8 = "set",
        list: []const []const u8 = &.{ "p", "q", "r" },
        fixed: [2]u32 = .{ 8, 9 },
        inner: Inner = .{},
        pointer: *const Inner = &.{ .x = 1 },
        maybe: ?Inner = .{ .x = 3 },
        nothing: ?Inner = null,
        none: []const i64 = &.{},
        pub const limit = 5;
        pub const suffix = "_archive";
    };
    inline for (.{
        .{ "a", "2" },
        .{ "a + 1 * 3 - -1", "6" },
        .{ "(a + 1) * 3", "9" },
        .{ "7 / 2", "3" },
        .{ "-7 / 2", "-3" },
        .{ "-7 % 2", "-1" },
        .{ "-a", "-2" },
        .{ "f * 2", "3" },
        .{ "f + 0.1", "1.6" },
        .{ "f > 0.1 and 0.1 < f", "true" },
        .{ "f < 16777217", "true" },
        .{ "'a'", "97" },
        .{ "0x10", "16" },
        .{ "a == 2 and !(b < 3) or s.len == 0", "true" },
        .{ "a < b", "true" },
        .{ "5 > a", "true" },
        .{ "s == \"x\"", "true" },
        .{ "os != \"set\"", "false" },
        .{ "z ++ s ++ \"y\"", "zzxy" },
        .{ "s ++ suffix", "x_archive" },
        .{ "limit + list.len", "8" },
        .{ "sort", "created_at" },
        .{ "sort == .name", "false" },
        .{ "sort.column()", "u.created_at" },
        .{ "o == null", "true" },
        .{ "o != 3", "true" },
        .{ "o orelse 4", "4" },
        .{ "o orelse a", "2" },
        .{ "os orelse \"d\"", "set" },
        .{ "os.?", "set" },
        .{ "if (o) |v| v else 12", "12" },
        .{ "if (os) |v| v ++ \"!\" else \"none\"", "set!" },
        .{ "if (a > 1) \"yes\" else \"no\"", "yes" },
        .{ "(if (a > 1) null else o) orelse 6", "6" },
        .{ "switch (sort) { .name => \"n\", .created_at => \"c\" }", "c" },
        .{ "switch (a) { 0, 1 => \"low\", 2...9 => \"mid\", else => \"high\" }", "mid" },
        .{ "switch (a == 2) { true => \"t\", false => \"f\" }", "t" },
        .{ "list[1]", "q" },
        .{ "list[1..][1]", "r" },
        .{ "list[0..2].len", "2" },
        .{ "s[0..1]", "x" },
        .{ "fixed[1]", "9" },
        .{ "fixed[1..][0]", "9" },
        .{ "fixed.len", "2" },
        .{ "inner.x + 1", "8" },
        .{ "pointer.x", "1" },
        .{ "maybe.?.x", "3" },
        .{ "if (maybe) |m| m.label else \"\"", "in" },
        .{ "(nothing orelse inner).x", "7" },
        .{ "(if (a == 2) inner else maybe.?).x", "7" },
        .{ "(none).len", "0" },
    }) |case| try expectSql(S, "{{ " ++ case[0] ++ " }}", .{}, case[1]);
}

test "constants and variables" {
    const S = struct {
        name: []const u8 = "ab",
        ids: []const i64 = &.{ 4, 5 },
        sort: Sort = .name,
        pub const Order = Sort;
    };
    try expectQuery(
        sqlt.parse(S, "{% const pattern = \"%\" ++ name ++ \"%\" %}SELECT 1 FROM t WHERE name LIKE :pattern", .{}),
        .{},
        "SELECT 1 FROM t WHERE name LIKE $1",
        &.{.{ .text = "%ab%" }},
    );
    try expectSql(S, "{% var n: usize = 0 %}{% for (ids) |id| %}{% if (id > 4) %}{% n += 2 %}{% end %}{% end %}{{ n }}", .{}, "2");
    try expectSql(S, "{% var s: Order = .created_at %}{{ s }}{% s = sort %} {{ s }}", .{}, "created_at name");
    try expectSql(S, "{% var x: ?i64 = null %}{{ x orelse 1 }}{% x = 5 %} {{ x.? }}{% x = null %} {{ x == null }}", .{}, "1 5 true");
    try expectSql(S, "{% const five = 5 %}{% const c = .name %}{{ ids.len + five }}{{ sort == c }}", .{}, "7true");
    try expectSql(S, "{% var i: u8 = 3 %}{% while (i > 0) : (i -= 1) %}{% if (i == 2) %}{% continue %}{% end %}{{ i }}{% end %}", .{}, "31");
}

test "for" {
    const Column = struct { name: []const u8, desc: bool = false };
    const S = struct { cols: []const Column, widths: []const u8 = &.{}, ids: []const i64 = &.{ 1, 2, 3 } };
    const source = "SELECT {% for (cols, 0..) |c, i| %}{% if (i > 0) %}, {% end %}{{ c.name }}{% end %}" ++
        "{% if (cols.len == 0) %}*{% end %} FROM t{% for (cols) |c| %} {{ c.name }}{% if (c.desc) %} DESC{% end %}{% end %}";
    try expectSql(S, source, .{ .cols = &.{ .{ .name = "a", .desc = true }, .{ .name = "b" } } }, "SELECT a, b FROM t a DESC b");
    try expectSql(S, source, .{ .cols = &.{} }, "SELECT * FROM t");
    try expectSql(S, "{% for (1..4) |i| %}{{ i }}{% end %}", .{ .cols = &.{} }, "123");
    try expectSql(S, "{% for (ids, ids[0..], 5..8) |a, b, i| %}{{ a + b }} {{ i }},{% end %}", .{ .cols = &.{} }, "2 5,4 6,6 7,");
    try expectSql(S, "{% for (ids) |a| %}{% for (ids) |b| %}{% if (b == a) %}{% break %}{% end %}{{ b }}{% end %};{% end %}", .{ .cols = &.{} }, ";1;12;");

    const find = "{% for (ids) |id| %}{% if (id == 2) %}found{% break %}{% end %}{% else %}missing{% end %}";
    try expectSql(S, find, .{ .cols = &.{} }, "found");
    try expectSql(S, find, .{ .cols = &.{}, .ids = &.{4} }, "missing");
    try testing.expectError(error.LengthMismatch, sqlt.parse(S, "{% for (ids, cols) |_, _| %}{% end %}", .{}).process(testing.allocator, .{ .cols = &.{} }));
}

const Filter = union(enum) {
    name: []const u8,
    min_age: i64,
    max_age: i64,
    ids: []const i64,
    deleted,
};

test "switch on a tagged union" {
    const S = struct { filters: []const Filter };
    const tmpl = sqlt.parse(S,
        \\SELECT * FROM users WHERE 1=1
        \\{%- for (filters) |filter| -%}
        \\  {% switch (filter) %}
        \\    {%- .name => |v| %} AND name = :v
        \\    {%- .min_age, .max_age => |v| %} AND age {{ if (filter == .min_age) ">=" else "<=" }} :v
        \\    {%- .ids => |v| %}{% if (v.len > 0) %} AND id IN (:v){% else %} AND FALSE{% end %}
        \\    {%- .deleted => %} AND deleted_at IS NOT NULL
        \\  {%- end -%}
        \\{% end %}
    , .{});
    try expectQuery(tmpl, .{ .filters = &.{ .{ .name = "a" }, .{ .min_age = 3 }, .{ .ids = &.{ 7, 8 } }, .deleted, .{ .ids = &.{} } } },
        \\SELECT * FROM users WHERE 1=1 AND name = $1 AND age >= $2 AND id IN ($3, $4) AND deleted_at IS NOT NULL AND FALSE
    , &.{ .{ .text = "a" }, .{ .int = 3 }, .{ .int = 7 }, .{ .int = 8 } });
}

test "bulk insert" {
    const Row = struct { name: []const u8, age: ?u8 };
    const tmpl = sqlt.parse(struct { rows: []const Row },
        \\INSERT INTO users (name, age) VALUES
        \\{%- for (rows, 0..) |row, i| %}{% if (i > 0) %},{% end %} (:row.name, :row.age){% end %}
    , .{ .dialect = .mysql });
    try expectQuery(
        tmpl,
        .{ .rows = &.{ .{ .name = "a", .age = 1 }, .{ .name = "b", .age = null } } },
        "INSERT INTO users (name, age) VALUES (?, ?), (?, ?)",
        &.{ .{ .text = "a" }, .{ .int = 1 }, .{ .text = "b" }, .null },
    );
}

test "template functions" {
    const S = struct { table: []const u8 = "t", ids: []const i64 = &.{ 1, 2 }, more: []const i64 = &.{3}, id: i64 = 9 };
    const source =
        \\{% fn from(name, alias) -%} FROM {{ name }} AS {{ alias }} {%- end -%}
        \\{% fn any(column, list) -%}
        \\  {% if (list.len > 0) %} AND {{ column }} IN (:list){% end %}
        \\{%- end -%}
        \\SELECT * {% from(table, "x") %} WHERE id = :id{% any("id", ids) %}{% any("other", more) %}
    ;
    try expectQuery(sqlt.parse(S, source, .{}), .{}, "SELECT * FROM t AS x WHERE id = $1 AND id IN ($2, $3) AND other IN ($4)", &.{
        .{ .int = 9 }, .{ .int = 1 }, .{ .int = 2 }, .{ .int = 3 },
    });
    // Functions see the data struct, may call each other, and can be shared by concatenation.
    const shared = "{% fn outer(s) %}{% inner(s, 1) %}{% end %}{% fn inner(s, n) %}{{ table }}{{ s == .name }}{{ n + 1 }}{% end %}";
    const Sorted = struct { table: []const u8 = "t", sort: Sort = .name };
    try expectSql(Sorted, shared ++ "{% outer(sort) %}", .{}, "ttrue2");
}

const helpers = struct {
    pub const max_columns = 3;

    /// A function that allocates and may fail.
    pub fn quoted(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidIdentifier;
        return std.fmt.allocPrint(arena, "\"{s}\"", .{name});
    }

    pub fn twice(v: anytype) @TypeOf(v) {
        return v + v;
    }

    pub fn first(ids: []const i64) ?i64 {
        return if (ids.len > 0) ids[0] else null;
    }

    pub fn isName(sort: Sort) bool {
        return sort == .name;
    }

    pub fn pair(a: i64) struct { a: i64, ids: [2]i64 } {
        return .{ .a = a, .ids = .{ a, a + 1 } };
    }
};

test "Zig functions" {
    const S = struct {
        table: []const u8 = "users",
        sort: Sort = .name,
        n: i64 = 4,
        ids: []const i64 = &.{ 6, 7 },

        const Self = @This();
        pub fn qualified(self: Self, arena: std.mem.Allocator, schema: []const u8) std.mem.Allocator.Error![]const u8 {
            return std.mem.concat(arena, u8, &.{ schema, ".", self.table });
        }
        pub fn size(self: *const Self) usize {
            return self.ids.len;
        }
    };
    const options: sqlt.Options = .{ .functions = helpers };
    inline for (.{
        .{ "try quoted(arena, table)", "\"users\"" },
        .{ "quoted(arena, \"a b\") catch \"bad\"", "bad" },
        .{ "try qualified(arena, \"app\")", "app.users" },
        .{ "size() + 1", "3" },
        .{ "twice(n)", "8" },
        .{ "twice(1.5)", "3" },
        .{ "first(ids) orelse 0", "6" },
        .{ "isName(.created_at)", "false" },
        .{ "max_columns", "3" },
        .{ "pair(n).ids[1]", "5" },
    }) |case| {
        errdefer std.debug.print("case: {s}\n", .{case[0]});
        const query = try sqlt.parse(S, "{{ " ++ case[0] ++ " }}", options).process(testing.allocator, .{});
        defer query.deinit();
        try testing.expectEqualStrings(case[1], query.sql);
    }
    // The errors of a function come out of `process`.
    const tmpl = sqlt.parse(S, "SELECT * FROM {{ try quoted(arena, table) }}", options);
    try testing.expectError(error.InvalidIdentifier, tmpl.process(testing.allocator, .{ .table = "x; --" }));
    // The result of a function can be bound too.
    const bound = sqlt.parse(S, "{% const p = pair(n) %}SELECT 1 FROM t WHERE a = :p.a AND b IN (:p.ids)", options);
    try expectQuery(bound, .{}, "SELECT 1 FROM t WHERE a = $1 AND b IN ($2, $3)", &.{ .{ .int = 4 }, .{ .int = 4 }, .{ .int = 5 } });
}

test "a list field keeps its options when captured" {
    const source = "SELECT 1 FROM t{% if (ids) |list| %} WHERE id = ANY(:list){% end %}";
    try expectQuery(sqlt.parse(IdsArray, source, .{}), .{ .ids = &.{1} }, "SELECT 1 FROM t WHERE id = ANY($1)", &.{.{ .array = &.{.{ .int = 1 }} }});
    const Nested = struct { inner: IdsArray };
    try expectQuery(sqlt.parse(Nested, "SELECT 1 WHERE id = ANY(:inner.ids)", .{}), .{ .inner = .{ .ids = &.{1} } }, "SELECT 1 WHERE id = ANY($1)", &.{.{ .array = &.{.{ .int = 1 }} }});
}

test "list expansion" {
    const tmpl = sqlt.parse(IdsAllowEmpty, "SELECT * FROM t WHERE id IN (:ids)", .{});
    try expectQuery(tmpl, .{ .ids = &.{ 1, 2, 3 } }, "SELECT * FROM t WHERE id IN ($1, $2, $3)", &.{ .{ .int = 1 }, .{ .int = 2 }, .{ .int = 3 } });
    try expectQuery(tmpl, .{ .ids = &.{} }, "SELECT * FROM t WHERE id IN (NULL)", &.{});
    try expectQuery(tmpl, .{ .ids = null }, "SELECT * FROM t WHERE id IN (NULL)", &.{});

    // A fixed-size array cannot be empty, so it needs no guard.
    const Fixed = struct { pair: [2]i64 };
    try expectQuery(sqlt.parse(Fixed, "SELECT 1 WHERE id IN (:pair)", .{}), .{ .pair = .{ 4, 5 } }, "SELECT 1 WHERE id IN ($1, $2)", &.{ .{ .int = 4 }, .{ .int = 5 } });
}

test "numbering continues after a large list" {
    const S = struct { id: i64, ids: []const i64 };
    inline for (comptime std.enums.values(sqlt.Dialect)) |dialect| {
        const tmpl = sqlt.parse(S, "SELECT * FROM t WHERE x = :id{% if (ids.len > 0) %} AND y IN (:ids){% end %} AND z = :id", .{ .dialect = dialect });
        var ids: [1000]i64 = undefined;
        for (&ids, 1..) |*id, i| id.* = @intCast(i);
        const query = try tmpl.process(testing.allocator, .{ .id = -1, .ids = &ids });
        defer query.deinit();
        try testing.expectEqual(1002, query.args.len);
        for (ids, query.args[1..1001]) |id, arg| try testing.expectEqual(id, arg.int);
        try testing.expectEqual(-1, query.args[1001].int);

        var want: std.Io.Writer.Allocating = .init(testing.allocator);
        defer want.deinit();
        const w = &want.writer;
        const numbered = dialect.isNumbered();
        try w.writeAll(if (numbered) "SELECT * FROM t WHERE x = $1 AND y IN (" else "SELECT * FROM t WHERE x = ? AND y IN (");
        for (2..1002) |i| {
            if (i > 2) try w.writeAll(", ");
            if (numbered) try w.print("${d}", .{i}) else try w.writeByte('?');
        }
        try w.writeAll(if (numbered) ") AND z = $1002" else ") AND z = ?");
        try testing.expectEqualStrings(want.written(), query.sql);
    }
}

test "the array option binds one argument" {
    const tmpl = sqlt.parse(IdsArray, "SELECT * FROM users WHERE id = ANY(:ids)", .{ .dialect = .postgres });
    const sql = "SELECT * FROM users WHERE id = ANY($1)";
    try expectQuery(tmpl, .{ .ids = &.{ 1, 2 } }, sql, &.{.{ .array = &.{ .{ .int = 1 }, .{ .int = 2 } } }});
    try expectQuery(tmpl, .{ .ids = &.{} }, sql, &.{.{ .array = &.{} }});
    try expectQuery(tmpl, .{ .ids = null }, sql, &.{.null});
}

test "blobs and mixed values" {
    const S = struct { meta: sqlt.Blob, any: []const Value };
    const tmpl = sqlt.parse(S, "SELECT 1 FROM t WHERE b = :meta{% if (any.len > 0) %} AND c IN (:any){% end %}", .{});
    try expectQuery(tmpl, .{ .meta = .{ .bytes = "{}" }, .any = &.{ .null, .{ .text = "x" } } }, "SELECT 1 FROM t WHERE b = $1 AND c IN ($2, $3)", &.{ .{ .blob = "{}" }, .null, .{ .text = "x" } });
}

test "arguments may point into the data itself" {
    const Uuid = struct {
        bytes: [4]u8,
        pub fn toSqlValue(self: *const @This(), _: std.mem.Allocator) std.mem.Allocator.Error!Value {
            return .{ .blob = &self.bytes };
        }
    };
    const S = struct {
        id: Uuid,
        buf: [8]u8,
        len: usize,
        pub fn name(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
    };
    const tmpl = sqlt.parse(S, "{% const n = name() %}SELECT 1 FROM t WHERE id = :id AND name = :n", .{});
    const query = try tmpl.process(testing.allocator, .{ .id = .{ .bytes = "abcd".* }, .buf = "efghijkl".*, .len = 3 });
    defer query.deinit();
    // Overwrites what was on the stack.
    var noise: [4096]u8 = undefined;
    @memset(&noise, 7);
    std.mem.doNotOptimizeAway(&noise);
    try testing.expectEqualStrings("abcd", query.args[0].blob);
    try testing.expectEqualStrings("efg", query.args[1].text);
}

test "text may be a slice of an array in the data" {
    const S = struct { buf: [4]u8, name: ?[]const u8 = null, on: bool = true };
    inline for (.{
        "{% const s: []const u8 = buf %}SELECT 1 FROM t WHERE a = :s",
        "{% const s = name orelse buf %}SELECT 1 FROM t WHERE a = :s",
        "{% const s = if (on) buf else \"x\" %}SELECT 1 FROM t WHERE a = :s",
    }) |sql| {
        const query = try sqlt.parse(S, sql, .{}).process(testing.allocator, .{ .buf = "abcd".* });
        defer query.deinit();
        // Overwrites what was on the stack.
        var noise: [4096]u8 = undefined;
        @memset(&noise, 7);
        std.mem.doNotOptimizeAway(&noise);
        try testing.expectEqualStrings("abcd", query.args[0].text);
    }
}

test "params inside literals, comments and casts are left alone" {
    const cases = .{
        .{ .sqlite, "SELECT 1 -- ignored=:id\nFROM users WHERE id = :id", "SELECT 1 -- ignored=:id\nFROM users WHERE id = $1" },
        .{ .sqlite, "SELECT 'a:b:id' FROM t WHERE id = :id", "SELECT 'a:b:id' FROM t WHERE id = $1" },
        .{ .postgres, "SELECT (id)::text FROM t WHERE id = :id", "SELECT (id)::text FROM t WHERE id = $1" },
        .{ .postgres, "SELECT $$ignored=:id$$ FROM users WHERE id = :id", "SELECT $$ignored=:id$$ FROM users WHERE id = $1" },
        .{ .mysql, "SELECT * FROM users WHERE id = 10--:id", "SELECT * FROM users WHERE id = 10--?" },
    };
    inline for (cases) |case| {
        try expectQuery(sqlt.parse(ById, case[1], .{ .dialect = case[0] }), .{ .id = 7 }, case[2], &.{.{ .int = 7 }});
    }
}

test "a rendered identifier is never searched for params" {
    const S = struct { col: []const u8, id: i64 };
    try expectQuery(sqlt.parse(S, "SELECT {{ col }} FROM t WHERE id = :id", .{}), .{ .col = ":id", .id = 1 }, "SELECT :id FROM t WHERE id = $1", &.{.{ .int = 1 }});
}

test "the empty template" {
    try expectQuery(sqlt.parse(struct {}, "", .{}), .{}, "", &.{});
}

test "unguarded lists are rejected" {
    inline for (.{
        "SELECT 1 WHERE id IN (:ids)",
        "SELECT 1 WHERE id IN (1, :ids)",
        "SELECT 1 WHERE id IN (:maybe)",
        "SELECT 1 WHERE {% if (ids.len > 0) %}id = 1{% else %}id IN (:ids){% end %}",
        "SELECT 1 WHERE {% if (other.len > 0) %}id IN (:ids){% end %}",
        "SELECT 1 WHERE {% if (ids.len > 0 or flag) %}id IN (:ids){% end %}",
        "SELECT 1 WHERE {% if (!(ids.len > 0)) %}id IN (:ids){% end %}",
        "SELECT 1 WHERE {% if (ids.len == 0) %}id IN (:ids){% end %}",
        "SELECT 1 WHERE {% if (ids.len >= 0) %}id IN (:ids){% end %}",
        "SELECT 1 WHERE {% if (ids.len > n) %}id IN (:ids){% end %}",
        "SELECT 1 WHERE {% if (maybe != null) %}id IN (:maybe){% end %}",
        "SELECT 1 WHERE {% if (maybe) |list| %}id IN (:list){% end %}",
        "SELECT 1 WHERE {% for (items) |x| %}{% if (ids.len > 0) %}id IN (:x.ids){% end %}{% end %}",
        "SELECT 1 WHERE {% for (items) |x| %}{% if (x.ids.len > 0) %}1=1{% end %}{% end %}{% for (items) |x| %}id IN (:x.ids){% end %}",
        "SELECT 1 WHERE {% if (ids.len > 0) %}{% const part = ids[1..] %}id IN (:part){% end %}",
        "SELECT 1 WHERE {% var l: Row = items[0] %}{% if (l.ids.len > 0) %}{% l = items[1] %}id IN (:l.ids){% end %}",
        "{% fn f(l) %}id IN (:l){% end %}SELECT 1 WHERE {% if (ids.len > 0) %}{% f(ids) %} OR {% f(other) %}{% end %}",
    }) |sql| try expectRejected(Guarded, sql, "may be empty here");
}

const Guarded = struct {
    ids: []const i64,
    maybe: ?[]const i64 = null,
    other: []const i64 = &.{},
    flag: bool = false,
    n: usize = 0,
    items: []const Row = &.{},

    pub const Row = Ids;
};

test "guarded lists are accepted" {
    inline for (.{
        "SELECT 1 WHERE {% if (ids.len > 0) %}id IN (:ids){% end %}",
        "SELECT 1 WHERE {% if (ids.len != 0) %}id IN (:ids){% end %}",
        "SELECT 1 WHERE {% if (0 < ids.len) %}id IN (:ids){% end %}",
        "SELECT 1 WHERE {% if (ids.len == 3) %}id IN (:ids){% end %}",
        "SELECT 1 WHERE {% if (flag and ids.len > 0) %}id IN (:ids){% end %}",
        "SELECT 1 WHERE {% if (ids.len == 0 or flag) %}1=1{% else %}id IN (:ids){% end %}",
        "SELECT 1 WHERE {% if (ids.len > 0) %}{% if (flag) %}id IN (:ids){% end %}{% end %}",
        "SELECT 1 WHERE {% const any = ids.len > 0 %}{% if (any) %}id IN (:ids){% end %}",
        "SELECT 1 WHERE {% for (ids) |_| %}id IN (:ids){% end %}",
        "SELECT 1 WHERE {% for (items) |x| %}{% if (x.ids.len > 0) %}id IN (:x.ids){% end %}{% end %}",
        "SELECT 1 WHERE {% if (maybe) |list| %}{% if (list.len > 0) %}id IN (:list) AND a IN (:maybe){% end %}{% end %}",
        "SELECT 1 WHERE {% if (maybe != null and maybe.?.len > 0) %}id IN (:maybe){% end %}",
        "SELECT 1 WHERE {% if ((maybe orelse &.{}).len > 0) %}id IN (:maybe){% end %}",
        "SELECT 1 WHERE {% const list = maybe orelse &.{} %}{% if (list.len > 0) %}id IN (:list){% end %}",
        "{% fn f(l) %}id IN (:l){% end %}SELECT 1 WHERE {% if (ids.len > 0) %}{% f(ids) %}{% end %}",
        "{% fn f() %}id IN (:ids){% end %}SELECT 1 WHERE {% if (ids.len > 0) %}{% f() %}{% end %}",
    }) |sql| try expectAccepted(Guarded, sql);
    try expectAccepted(ById, "SELECT 1 WHERE id IN (:id)");
    try expectAccepted(struct { blob: sqlt.Blob }, "SELECT 1 WHERE b = :blob");
}

test "misuse is rejected with a useful message" {
    const Color = enum { red, green };
    const S = struct {
        id: i64,
        name: []const u8,
        ids: []const i64,
        color: Color,
        opt: ?i64,
        big: i128,
        sub: struct { x: i64 },
        filter: Filter,
        n: u8 = 0,
        half: f16 = 0,
        flag: bool,

        pub const Kind = Color;
        pub fn join(a: []const u8, b: []const u8) []const u8 {
            return if (a.len > 0) a else b;
        }
        pub fn mutate(self: *@This()) i64 {
            return self.id;
        }
        pub fn mayFail() !i64 {
            return error.No;
        }
    };
    @setEvalBranchQuota(100_000);
    inline for (.{
        .{ "SELECT 1 WHERE id = {{ id }}", "template:1:24: action in a value position" },
        .{ "SELECT 1\nWHERE id = '{{ id }}'", "template:2:13: action inside a SQL literal" },
        .{ "SELECT * FROM :name", "template:1:15: param is not in a value position" },
        .{ "SELECT 1 WHERE id = :nope", "template:1:21: no field or declaration nope" },
        .{ "SELECT {{ nope }}", "template:1:11: no field or declaration nope" },
        .{ "SELECT {{ .name }}", "did you mean name?" },
        .{ "{{ end }}", "closed with {% end %}" },
        .{ "SELECT {{ sub.y }}", "no field .y" },
        .{ "SELECT 1 WHERE id = :sub.y", "no field .y" },
        .{ "SELECT {{ id.y }}", "no field .y in i64" },
        .{ "SELECT {{ filter.name }}", "use switch" },
        .{ "SELECT {{ ids }}", "loop over it" },
        .{ "SELECT {{ sub }}", "cannot print" },
        .{ "SELECT {{ opt }}", "may be null; unwrap" },
        .{ "SELECT {{ opt + 1 }}", "needs numbers, found ?i64" },
        .{ "SELECT {{ id.? }}", "not an optional" },
        .{ "SELECT {{ id orelse 1 }}", "not an optional" },
        .{ "{% if (name) %}1{% end %}", "expected bool, found []const u8; check its .len" },
        .{ "{% if (id) %}1{% end %}", "expected bool, found i64" },
        .{ "{% if (opt) %}1{% end %}", "expected bool, found ?i64; compare it with null" },
        .{ "{% if (id) |x| %}1{% end %}", "only an optional can be captured" },
        .{ "{{ color == .blue }}", "has no .blue" },
        .{ "{{ color == \"red\" }}", "cannot compare" },
        .{ "{{ id == \"x\" }}", "cannot compare i64 with []const u8" },
        .{ "{{ name < \"x\" }}", "needs numbers" },
        .{ "{{ opt < 1 }}", "needs numbers" },
        .{ "{{ id == null }}", "only an optional" },
        .{ "{{ n == 300 }}", "300 does not fit in u8" },
        .{ "{{ n + 300 }}", "300 does not fit in u8" },
        .{ "{% const x: f32 = 1e39 %}", "1e39 does not fit in f32" },
        .{ "{{ half < 70000 }}", "70000 does not fit in f16" },
        .{ "{% const u: u64 = 1 %}{{ id + u }}", "do not mix" },
        .{ "{{ id + 1.5 }}", "expected i64" },
        .{ "{{ -n }}", "cannot negate u8" },
        .{ "{{ id ++ name }}", "joins strings" },
        .{ "{{ if (flag) id else name }}", "do not mix" },
        .{ "{{ ids[-1] }}", "-1 does not fit in usize" },
        .{ "{{ id[0] }}", "cannot index" },
        .{ "{{ join(name) }}", "join takes 2 arguments, found 1" },
        .{ "{{ join(name, id) }}", "expected []const u8, found i64" },
        .{ "{{ mutate() }}", "takes 1 arguments" },
        .{ "{{ mayFail() }}", "may fail; use try or catch" },
        .{ "{{ try id }}", "cannot fail" },
        .{ "{{ join }}", "is a function; call it" },
        .{ "{{ id() }}", "not a function" },
        .{ "{{ Kind }}", "is a type" },
        .{ "{% for (id) |x| %}{% end %}", "cannot loop over i64" },
        .{ "{% for (0..id) |x| %}{% end %}", "expected usize, found i64" },
        .{ "{% for (ids) |id| %}{% end %}", "hides a field" },
        .{ "{% const a = 1 %}{% const a = 2 %}", "hides a local" },
        .{ "{% var a = 1 %}", "give the variable a type" },
        .{ "{% var a: Nope = 1 %}", "unknown type Nope" },
        .{ "{% var a: u8 = id %}", "expected u8, found i64" },
        .{ "{% const a = 1 %}{% a = 2 %}", "not a var" },
        .{ "{% id = 2 %}", "not a var" },
        .{ "{% var a: bool = true %}{% a = 1 %}", "expected bool" },
        .{ "{% where(id) %}", "no template fn is named where" },
        .{ "{% fn x() %}{% end %}{{ x() }}", "x is a template fn" },
        .{ "{% fn x(a) %}{% end %}{% x() %}", "x takes 1 arguments, found 0" },
        .{ "{% fn x() %}{% y() %}{% end %}{% fn y() %}{% x() %}{% end %}{% x() %}", "calls itself" },
        .{ "{% fn x() %}{{ a }}{% end %}{% const a = 1 %}{% x() %}", "no field or declaration a" },
        .{ "{% switch (color) %}{% .red => %}{% end %}", "does not handle .green" },
        .{ "{% switch (color) %}{% .blue => %}{% else => %}{% end %}", "has no .blue" },
        .{ "{% switch (color) %}{% .red, .green => %}{% else => %}{% end %}", "unreachable else" },
        .{ "{% switch (color) %}{% else => %}{% .red => %}{% end %}", "must come last" },
        .{ "{% switch (color) %}{% .red, .red => %}{% else => %}{% end %}", "duplicate case" },
        .{ "{% switch (id) %}{% 1...5, 3 => %}{% else => %}{% end %}", "duplicate case" },
        .{ "{% switch (id) %}{% 1 => %}{% end %}", "needs an else" },
        .{ "{% switch (name) %}{% else => %}{% end %}", "cannot switch on" },
        .{ "{% switch (opt) %}{% else => %}{% end %}", "may be null" },
        .{ "{% switch (filter) %}{% .name, .ids => |v| %}{% else => %}{% end %}", "different types" },
        .{ "{% switch (filter) %}{% .deleted => |v| %}{% else => %}{% end %}", "has no payload" },
        .{ "SELECT 1 WHERE id = :big", "cannot bind i128" },
    }) |case| try expectRejected(S, case[0], case[1]);
    try expectRejected(i64, "SELECT 1", "not a struct");
    try expectRejected(struct { i64 }, "SELECT 1", "is a tuple");
}

test "run-time errors" {
    const S = struct { col: ?[]const u8 = null, list: []const []const u8 = &.{}, n: u8 = 255, zero: i64 = 0 };
    inline for (.{
        .{ "{{ col.? }}", error.NullValue },
        .{ "{{ list[0] }}", error.IndexOutOfBounds },
        .{ "{{ list[1..].len }}", error.IndexOutOfBounds },
        .{ "{{ n + 1 }}", error.Overflow },
        .{ "{{ 1 / zero }}", error.DivisionByZero },
    }) |case| try testing.expectError(case[1], sqlt.parse(S, case[0], .{}).process(testing.allocator, .{}));
}

test "allocation failures do not leak" {
    const S = struct { table: []const u8, ids: []const i64 };
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            const tmpl = sqlt.parse(S, "SELECT {{ \"x\" ++ table }}{% if (ids.len > 0) %} WHERE id IN (:ids){% end %}", .{});
            const ids: [500]i64 = @splat(1);
            const query = try tmpl.process(gpa, .{ .table = "t", .ids = &ids });
            query.deinit();
        }
    }.run, .{});
}

const Recorder = struct {
    queries: usize = 0,
    params: usize = 0,
    failures: usize = 0,

    fn logger(r: *Recorder, verbosity: sqlt.Logger.Verbosity) sqlt.Logger {
        return .{ .context = r, .verbosity = verbosity, .logFn = record };
    }

    fn record(context: ?*anyopaque, event: sqlt.Logger.Event) void {
        const r: *Recorder = @ptrCast(@alignCast(context.?));
        switch (event) {
            .query => r.queries += 1,
            .param => r.params += 1,
            .failure => r.failures += 1,
        }
    }
};

test "logging" {
    const Static = struct {
        var recorder: Recorder = .{};
    };
    const S = struct { id: i64 = 1, col: ?[]const u8 = "c" };
    const tmpl = sqlt.parse(S, "SELECT {{ col.? }} FROM t WHERE id = :id", .{
        .logger = .{ .context = &Static.recorder, .logFn = Recorder.record },
    });
    (try tmpl.process(testing.allocator, .{})).deinit();
    try testing.expectEqual(Recorder{ .queries = 1 }, Static.recorder);

    // A logger given per call wins over the configured one.
    var override: Recorder = .{};
    (try tmpl.processWithLogger(testing.allocator, .{}, override.logger(.params))).deinit();
    try testing.expectEqual(Recorder{ .queries = 1, .params = 1 }, override);
    try testing.expectError(error.NullValue, tmpl.processWithLogger(testing.allocator, .{ .col = null }, override.logger(.errors)));
    try testing.expectEqual(Recorder{ .queries = 1, .params = 1, .failures = 1 }, override);
    try testing.expectEqual(Recorder{ .queries = 1 }, Static.recorder);

    (try tmpl.processWithLogger(testing.allocator, .{}, sqlt.Logger.stdLog(.sqlt, .params))).deinit();
}

test "processLeaky uses the caller's arena" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const statement = try sqlt.parse(struct { name: []const u8 }, "SELECT 1 WHERE name = :name", .{}).processLeaky(arena.allocator(), .{ .name = "a" });
    try testing.expectEqualStrings("SELECT 1 WHERE name = $1", statement.sql);
    try testing.expectEqualStrings("a", statement.args[0].text);
}

const Report = struct {
    table: []const u8,
    columns: []const []const u8,
    ids: []const i64,
    rows: []const Row,
    filters: []const Condition,
    name: ?[]const u8,
    age: ?i64,
    where: []const u8,
    active: bool,
    limit: u32,
    order: Order,

    const Row = struct { a: i64, b: []const u8 };
    const Condition = union(enum) { name: []const u8, age: i64, ids: []const i64 };
    const Order = enum { id, created_at, desc };
    pub const fields = [_][]const u8{ "id", "name" };
    pub const db = .{ .ids = .{ .allow_empty = true } };
};

const validating: sqlt.Options = .{ .dialect = .postgres, .validate_sql = true };

test "templates that only render valid SQL" {
    inline for (.{
        "SELECT 1",
        "SELECT * FROM {{ table }} WHERE a = :limit{% if (active) %} AND b{% end %} AND c IN (:ids) LIMIT :limit",
        // The same condition has the same outcome everywhere.
        "SELECT a FROM t{% if (active or name != null) %} WHERE TRUE{% end %}{% if (name) |n| %} AND a = :n{% end %}{% if (active) %} AND b{% end %}",
        "SELECT {% for (columns, 0..) |c, i| %}{% if (i > 0) %}, {% end %}{{ c }}{% end %}{% if (columns.len == 0) %}*{% end %} FROM t",
        "SELECT {% if (columns.len > 0) %}{% for (columns) |c| %}{{ c }}, {% end %}{% end %}id FROM t",
        "SELECT {% for (fields, 0..) |f, i| %}{{ if (i > 0) \", \" else \"\" }}{{ f }}{% end %} FROM t",
        "SELECT a FROM t WHERE {% var first = true %}{% for (filters) |f| %}{% if (!first) %} AND {% end %}{% first = false %}" ++
            "{% switch (f) %}{% .name => |v| %}n = :v{% .age => |v| %}g > :v{% .ids => |v| %}{% if (v.len > 0) %}i IN (:v){% else %}FALSE{% end %}{% end %}{% end %}{% if (first) %}TRUE{% end %}",
        "SELECT a FROM t ORDER BY {{ if (order == .desc) \"id DESC\" else \"id\" }}",
        "SELECT a FROM t{% if (where.len > 0) %} WHERE {{ where }}{% end %}",
        // Impossible combinations are not reported.
        "SELECT a FROM t{% if (limit > 9) %}{% if (limit < 5) %} UNION{% end %}{% end %}",
        "SELECT a FROM t{% if (limit >= 1) %} LIMIT 1{% else if (limit != 0) %} UNION{% end %}",
        "SELECT a FROM t{% if (order == .id) %}{% else if (order == .desc) %}{% else if (order != .created_at) %} UNION{% end %}",
        "SELECT 0{% var i: u32 = 0 %}{% while (i < limit) : (i += 1) %}, {{ i }}{% end %}",
        "{% fn filter(column, list) %}{% if (list.len > 0) %} AND {{ column }} IN (:list){% end %}{% end %}SELECT a FROM t WHERE TRUE{% filter(\"x\", ids) %}{% filter(\"y\", columns) %}",
        "CREATE TABLE {{ table }} (id bigint PRIMARY KEY{% for (columns) |c| %}, {{ c }} text NOT NULL{% end %}{% if (active) %}, CHECK (id > 0){% end %})",
        "ALTER TABLE {{ table }}{% for (columns, 0..) |c, i| %}{% if (i > 0) %},{% end %} DROP COLUMN {{ c }}{% end %}{% if (columns.len == 0) %} ADD a int{% end %}",
        "SELECT a FROM t{% if (order == .id) %}{% else %}{% switch (order) %}{% .desc, .created_at => %}{% else => %} UNION{% end %}{% end %}",
        // An argument is not affected by the captures of the next one.
        "{% fn f(x, y) %} {{ x }} {{ y + 1 }}{% end %}SELECT a FROM t ORDER BY a{% f(\" DESC, a +\", if (age) |n| n else 5) %}",
        "{% if (rows.len == 0) %}{% return error.NoRows %}{% end %}INSERT INTO t (a, b) VALUES{% for (rows, 0..) |r, i| %}{% if (i > 0) %},{% end %} (:r.a, :r.b){% end %}",
    }) |sql| {
        if (comptime sqlt.check(Report, sql, validating)) |message| {
            std.debug.print("rejected: {s}\n  {s}\n", .{ sql, message });
            return error.Rejected;
        }
    }
}

test "templates that can render invalid SQL" {
    inline for (.{
        .{ "SELECT * FORM t", "template:1:10: invalid SQL at \"FORM\", expected the end of the statement" },
        .{ "SELECT a FROM t WHERE{% if (active) %} a{% end %}", "invalid SQL at the end, expected a value; this can be rendered:\nSELECT a FROM t WHERE" },
        .{ "SELECT a FROM {{ table }}\n{% if (active) %} AND b{% end %}", "template:2:19: invalid SQL at \"AND\", expected the end of the statement; this can be rendered:\nSELECT a FROM {{ table }}\n AND b" },
        .{ "SELECT {% for (columns) |c| %}{{ c }}, {% end %} FROM t", "expected a value" },
        // Only with two or three elements.
        .{ "SELECT {% if (columns.len == 0) %}0{% end %}{% for (columns) |_| %}(1) {% end %}, 1 FROM t", "at \"(\"" },
        .{ "SELECT a FROM t WHERE TRUE{% for (columns, 0..) |_, i| %} AND a{% if (i > 0) %} ORDER BY a{% end %}{% end %}", "at \"ORDER\"" },
        .{ "SELECT a FROM t{% if (name) |n| %} WHERE b = :n{% end %}{% if (active) %} AND c{% end %}", "at \"AND\"" },
        // A tag that is a keyword.
        .{ "SELECT a FROM t ORDER BY {{ order }}", "at \"desc\"" },
        .{ "INSERT INTO t (a, b) VALUES{% for (rows, 0..) |r, i| %}{% if (i > 0) %},{% end %} (:r.a, :r.b){% end %}", "expected a row in parentheses" },
        .{ "CREATE TABLE {{ table }} (id int PRIMRY KEY)", "at \"PRIMRY\", expected a column constraint, a comma or )" },
        .{ "CREATE TABLE t (id int,{% for (columns) |c| %} {{ c }} text,{% end %})", "expected a column or constraint" },
        .{ "ALTER TABLE t{% if (active) %} ADD a int{% end %} DROP b", "at \"DROP\"" },
        .{ "SELECT a FROM t{% if (limit > 9) %}{% if (limit > 20) %} UNION{% end %}{% end %}", "expected SELECT" },
        .{ "SELECT a FROM t{% switch (limit) %}{% 0...9 => %}{% 10 => %} UNION{% else => %}{% end %}", "expected SELECT" },
    }) |case| {
        const message = comptime sqlt.check(Report, case[0], validating) orelse {
            std.debug.print("accepted: {s}\n", .{case[0]});
            return error.Accepted;
        };
        if (std.mem.find(u8, message, case[1]) == null) {
            std.debug.print("case: {s}\n  message: {s}\n", .{ case[0], message });
            return error.WrongMessage;
        }
        // Without the option, nothing is wrong with it.
        try testing.expectEqual(null, comptime sqlt.check(Report, case[0], .{ .dialect = .postgres }));
    }
}

test "return ends rendering with an error" {
    const tmpl = sqlt.parse(Ids, "{% if (ids.len == 0) %}{% return error.NoIds %}{% end %}SELECT a FROM t WHERE id IN (:ids)", .{});
    try testing.expectError(error.NoIds, tmpl.process(testing.allocator, .{ .ids = &.{} }));
    try expectQuery(tmpl, .{ .ids = &.{ 1, 2 } }, "SELECT a FROM t WHERE id IN ($1, $2)", &.{ .{ .int = 1 }, .{ .int = 2 } });
}

test "what leaving a block early proves" {
    const Lists = struct { lists: []const Ids, ids: []const i64, a: bool };
    try expectSql(
        Lists,
        "SELECT 1{% for (lists) |l| %}{% if (l.ids.len == 0) %}{% continue %}{% end %} IN (:l.ids){% end %}",
        .{ .lists = &.{ .{ .ids = &.{} }, .{ .ids = &.{ 1, 2 } } }, .ids = &.{}, .a = true },
        "SELECT 1 IN ($1, $2)",
    );
    try expectAccepted(Lists, "{% if (ids.len > 0) %}{% else %}{% return error.X %}{% end %}SELECT 1 IN (:ids)");
    try expectAccepted(Lists, "{% if (ids.len == 0) %}{% if (a) %}{% return error.X %}{% else %}{% return error.Y %}{% end %}{% end %}SELECT 1 IN (:ids)");
    try expectRejected(Lists, "{% if (ids.len == 0) %}{% if (a) %}{% return error.X %}{% end %}{% end %}SELECT 1 IN (:ids)", "may be empty");
    try expectRejected(Lists, "{% if (ids.len == 0 and a) %}{% return error.X %}{% end %}SELECT 1 IN (:ids)", "may be empty");
    try expectRejected(Lists, "{% return 1 %}", "only an error can be returned");
    try expectRejected(Lists, "{% return error.X %} SELECT 1", "unreachable code");
}
