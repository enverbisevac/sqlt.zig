//! The `pub const db = .{ .field = .{ ... } }` declaration of a struct, which
//! says how its lists are bound.

const std = @import("std");
const types = @import("types.zig");
const comptimePrint = std.fmt.comptimePrint;

pub const Options = struct {
    /// Bind the whole list as one argument.
    array: bool = false,
    /// Render an empty list as `NULL` instead of asking for a guard.
    allow_empty: bool = false,
};

/// Explains what is wrong with the declaration, or returns null.
pub fn problem(comptime T: type) ?[]const u8 {
    comptime {
        @setEvalBranchQuota(std.math.maxInt(u32));
        if (!@hasDecl(T, "db")) return null;
        for (std.meta.fieldNames(@TypeOf(T.db))) |name| {
            if (!@hasField(T, name)) {
                return comptimePrint("db options given for unknown field \"{s}\"", .{name});
            }
            for (std.meta.fieldNames(@TypeOf(@field(T.db, name)))) |option| {
                if (!@hasField(Options, option)) return comptimePrint(
                    "unknown db option \"{s}\" for field \"{s}\" (expected array or allow_empty)",
                    .{ option, name },
                );
            }
            if (types.Element(@FieldType(T, name)) == null) return comptimePrint(
                "db options need a list, but field \"{s}\" is {s}",
                .{ name, @typeName(@FieldType(T, name)) },
            );
        }
        return null;
    }
}

/// The options of `field`; `problem(T)` must be null.
pub fn of(comptime T: type, comptime field: []const u8) Options {
    comptime {
        var options: Options = .{};
        if (@hasDecl(T, "db") and @hasField(@TypeOf(T.db), field)) {
            const given = @field(T.db, field);
            for (std.meta.fieldNames(@TypeOf(given))) |option| @field(options, option) = @field(given, option);
        }
        return options;
    }
}

const testing = std.testing;

test "options" {
    const S = struct {
        ids: []const i64,
        arr: []const i64,
        pub const db = .{ .arr = .{ .array = true } };
    };
    try testing.expectEqual(null, comptime problem(S));
    try testing.expectEqual(Options{}, comptime of(S, "ids"));
    try testing.expectEqual(Options{ .array = true }, comptime of(S, "arr"));
}

fn expectProblem(comptime T: type, comptime want: []const u8) !void {
    try testing.expect(comptime std.mem.find(u8, problem(T).?, want) != null);
}

test "invalid declarations" {
    try expectProblem(struct {
        a: i64,
        pub const db = .{ .b = .{} };
    }, "unknown field \"b\"");
    try expectProblem(struct {
        a: []const i64,
        pub const db = .{ .a = .{ .allowempty = true } };
    }, "unknown db option \"allowempty\"");
    try expectProblem(struct {
        a: i64,
        pub const db = .{ .a = .{ .array = true } };
    }, "need a list");
}
