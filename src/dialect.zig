const std = @import("std");

/// The SQL dialect a template is written for. It selects the placeholder style
/// and the lexical rules (comments, quoting, escapes) used to find `:params`.
pub const Dialect = enum {
    sqlite,
    postgres,
    mysql,
    clickhouse,

    /// True for dialects with numbered placeholders (`$1`), false for `?`.
    pub fn isNumbered(dialect: Dialect) bool {
        return switch (dialect) {
            .sqlite, .postgres => true,
            .mysql, .clickhouse => false,
        };
    }

    /// Writes the placeholder for the argument at the 1-based `index` to the
    /// start of `buf`, which must have room for it. Returns its length.
    pub inline fn putPlaceholder(dialect: Dialect, buf: []u8, index: usize) usize {
        if (!dialect.isNumbered()) {
            buf[0] = '?';
            return 1;
        }
        const len = placeholderLen(index);
        var rest = index;
        var i = len;
        while (rest >= 100) : (rest /= 100) {
            i -= 2;
            buf[i..][0..2].* = std.fmt.digits2(@intCast(rest % 100));
        }
        if (rest >= 10) {
            buf[1..3].* = std.fmt.digits2(@intCast(rest));
        } else {
            buf[1] = '0' + @as(u8, @intCast(rest));
        }
        buf[0] = '$';
        return len;
    }

    /// An upper bound on the length of any placeholder up to `index`.
    pub fn placeholderLen(index: usize) usize {
        return 2 + @as(usize, if (index < 10) 0 else std.math.log10_int(index));
    }
};

fn expectPlaceholder(dialect: Dialect, index: usize, want: []const u8) !void {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings(want, buf[0..dialect.putPlaceholder(&buf, index)]);
}

test "putPlaceholder" {
    for ([_]usize{ 9, 10, 99, 100, 999, 1000, 65535, std.math.maxInt(u32) }) |index| {
        var buf: [32]u8 = undefined;
        try expectPlaceholder(.postgres, index, try std.fmt.bufPrint(&buf, "${d}", .{index}));
    }
    try expectPlaceholder(.postgres, 1, "$1");
    try expectPlaceholder(.postgres, 10, "$10");
    try expectPlaceholder(.postgres, 1234, "$1234");
    try expectPlaceholder(.sqlite, 1, "$1");
    try expectPlaceholder(.mysql, 1, "?");
    try expectPlaceholder(.mysql, 1000, "?");
    try expectPlaceholder(.clickhouse, 1, "?");
}
