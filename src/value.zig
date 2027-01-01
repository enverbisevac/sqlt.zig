const std = @import("std");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;

/// An argument to bind to a placeholder. Text and blobs borrow from the data
/// passed to `process`; they are not copied.
pub const Value = union(enum) {
    null,
    bool: bool,
    int: i64,
    /// Only used for integers above `maxInt(i64)`; everything else is `int`.
    uint: u64,
    float: f64,
    text: []const u8,
    blob: []const u8,
    /// A whole list bound to one placeholder (the `array` option).
    array: []const Value,

    /// Converts `v`; `conversionError(@TypeOf(v))` must be null.
    pub fn from(arena: Allocator, v: anytype) Allocator.Error!Value {
        const T = @TypeOf(v);
        if (T == Value) return v;
        if (T == Blob) return .{ .blob = v.bytes };
        if (comptime hasToSqlValue(T)) {
            if (comptime @typeInfo(@TypeOf(T.toSqlValue)).@"fn".param_types[0] == T) return v.toSqlValue(arena);
            // Given a pointer, it may return a part of what that points to.
            const kept = try arena.create(T);
            kept.* = v;
            return kept.toSqlValue(arena);
        }
        if (comptime types.isString(T)) return .{ .text = v };
        return switch (@typeInfo(T)) {
            .null => .null,
            .bool => .{ .bool = v },
            .int => if (std.math.cast(i64, v)) |int| .{ .int = int } else .{ .uint = @intCast(v) },
            .float => .{ .float = v },
            .@"enum" => .{ .text = @tagName(v) },
            .optional => if (v) |inner| from(arena, inner) else .null,
            else => {
                const list = types.items(&v);
                const values = try arena.alloc(Value, list.len);
                for (values, list) |*value, item| value.* = try from(arena, item);
                return .{ .array = values };
            },
        };
    }
};

/// Marks bytes to be bound as a blob; a plain `[]const u8` is bound as text.
pub const Blob = struct { bytes: []const u8 };

fn hasToSqlValue(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => @hasDecl(T, "toSqlValue"),
        else => false,
    };
}

/// Explains why `T` cannot be bound, or returns null if it can.
pub fn conversionError(comptime T: type) ?[]const u8 {
    if (T == Value or T == Blob or hasToSqlValue(T) or types.isString(T)) return null;
    if (types.Element(T)) |Child| return conversionError(Child);
    switch (@typeInfo(T)) {
        .null, .bool => return null,
        .int => |int| if (int.bits <= 64) return null,
        .float => |float| if (float.bits <= 64) return null,
        .@"enum" => if (types.isExhaustiveEnum(T)) return null,
        .optional => |o| return conversionError(o.child),
        .array => return "cannot bind " ++ @typeName(T) ++
            ": use []const u8 for text or sqlt.Blob for bytes",
        else => {},
    }
    return "cannot bind " ++ @typeName(T) ++
        ": declare `pub fn toSqlValue(self, arena: std.mem.Allocator) std.mem.Allocator.Error!sqlt.Value`";
}

const testing = std.testing;

test "conversions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Color = enum { red };
    const Point = struct {
        x: u8,
        pub fn toSqlValue(self: @This(), a: Allocator) Allocator.Error!Value {
            return .{ .text = try std.fmt.allocPrint(a, "({d})", .{self.x}) };
        }
    };

    try testing.expectEqual(Value{ .int = -3 }, try Value.from(arena, @as(i8, -3)));
    try testing.expectEqual(Value{ .int = 7 }, try Value.from(arena, @as(u64, 7)));
    try testing.expectEqual(Value{ .uint = std.math.maxInt(u64) }, try Value.from(arena, @as(u64, std.math.maxInt(u64))));
    try testing.expectEqual(Value{ .float = 1.5 }, try Value.from(arena, @as(f32, 1.5)));
    try testing.expectEqual(Value{ .bool = true }, try Value.from(arena, true));
    try testing.expectEqual(Value.null, try Value.from(arena, @as(?i64, null)));
    try testing.expectEqual(Value{ .int = 1 }, try Value.from(arena, @as(?i64, 1)));
    try testing.expectEqualStrings("a", (try Value.from(arena, "a")).text);
    try testing.expectEqualStrings("a", (try Value.from(arena, Blob{ .bytes = "a" })).blob);
    try testing.expectEqualStrings("red", (try Value.from(arena, Color.red)).text);
    try testing.expectEqualStrings("(4)", (try Value.from(arena, Point{ .x = 4 })).text);

    const array = (try Value.from(arena, @as([]const u32, &.{ 1, 2 }))).array;
    try testing.expectEqualDeep(@as([]const Value, &.{ .{ .int = 1 }, .{ .int = 2 } }), array);
    try testing.expectEqual(Value.null, try Value.from(arena, @as(?[]const u32, null)));
}

test "unsupported types are explained" {
    try testing.expect(comptime conversionError(i128) != null);
    try testing.expect(comptime conversionError([16]u8) != null);
    try testing.expect(comptime conversionError([]const struct {}) != null);
    try testing.expectEqual(null, comptime conversionError(?[]const ?f64));
}
