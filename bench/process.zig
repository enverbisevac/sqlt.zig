//! How long `process` takes, including freeing the result.

const std = @import("std");
const sqlt = @import("sqlt_zig");

const Ids = struct {
    ids: []const i64,
    pub const db = .{ .ids = .{ .allow_empty = true } };
};
const Conditional = struct { name: []const u8, age: i64, active: bool };
const Multiple = struct { id: i64, name: []const u8, age: i64, status: []const u8 };
const Complex = struct {
    schema: []const u8,
    table: []const u8,
    id: i64,
    name: []const u8,
    status: []const u8,
    ids: []const i64,
    limit: i64,
    sort_col: []const u8,
    pub const db = .{ .ids = .{ .allow_empty = true } };
};

const simple = sqlt.parse(struct { id: i64 }, "SELECT * FROM users WHERE id = :id", .{});
const multiple = sqlt.parse(Multiple, "SELECT * FROM users WHERE id = :id AND name = :name AND age = :age AND status = :status", .{});
const slice = sqlt.parse(Ids, "SELECT * FROM users WHERE id IN (:ids)", .{});
const conditional = sqlt.parse(Conditional, "SELECT * FROM users WHERE 1=1{% if (name.len > 0) %} AND name = :name{% end %}{% if (age > 0) %} AND age > :age{% end %}{% if (active) %} AND active = true{% end %}", .{});
const complex = sqlt.parse(Complex, "SELECT * FROM {{ schema }}.{{ table }} WHERE id = :id AND name = :name AND status = :status AND category_id IN (:ids) ORDER BY {{ sort_col }} LIMIT :limit", .{});

fn measure(io: std.Io, name: []const u8, tmpl: anytype, data: @TypeOf(tmpl).Data) !void {
    const gpa = std.heap.smp_allocator;
    var input = data;
    var iterations: usize = 1000;
    while (true) : (iterations *= 4) {
        const start = std.Io.Clock.awake.now(io);
        for (0..iterations) |_| {
            std.mem.doNotOptimizeAway(&input);
            const query = try tmpl.process(gpa, input);
            std.mem.doNotOptimizeAway(query.sql.ptr);
            query.deinit();
        }
        const ns: f64 = @floatFromInt(start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
        // Long enough to drown out timer and scheduler noise.
        if (ns < 300 * std.time.ns_per_ms) continue;
        std.debug.print("{s: <24}{d: >10.1} ns/op\n", .{ name, ns / @as(f64, @floatFromInt(iterations)) });
        return;
    }
}

pub fn main(init: std.process.Init) !void {
    var ids: [500]i64 = undefined;
    for (&ids, 1..) |*id, i| id.* = @intCast(i);
    const io = init.io;
    try measure(io, "Simple", simple, .{ .id = 123 });
    try measure(io, "MultipleBinds", multiple, .{ .id = 123, .name = "John", .age = 30, .status = "active" });
    try measure(io, "SliceSmall", slice, .{ .ids = ids[0..3] });
    try measure(io, "SliceMedium", slice, .{ .ids = ids[0..50] });
    try measure(io, "SliceLarge", slice, .{ .ids = &ids });
    try measure(io, "ConditionalAllTrue", conditional, .{ .name = "John", .age = 30, .active = true });
    try measure(io, "ConditionalAllFalse", conditional, .{ .name = "", .age = 0, .active = false });
    try measure(io, "Complex", complex, .{ .schema = "public", .table = "users", .id = 123, .name = "John Doe", .status = "active", .ids = ids[0..5], .limit = 100, .sort_col = "created_at" });
}
