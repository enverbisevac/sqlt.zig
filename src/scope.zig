//! The names visible at some point of a template, and what is known about them.

const std = @import("std");
const parser = @import("parser.zig");
const Options = @import("options.zig").Options;
const Expr = parser.Expr;

pub const Names = []const []const u8;

pub const Local = struct {
    name: []const u8,
    /// The logical type; void when `value` is an untyped literal.
    Type: type,
    mutable: bool = false,
    /// The value of a `const`, if its names still mean the same in this scope.
    value: ?Expr = null,
    /// Inherited from the field it was captured from.
    options: Options = .{},
    /// What the value is known as in `Scope.filled`; null if it can change.
    path: ?[]const u8 = null,
};

pub const Scope = struct {
    Data: type,
    functions: type,
    locals: []const Local = &.{},
    /// The paths of the lists that are known not to be empty.
    filled: Names = &.{},
    next_id: usize = 0,

    pub const Found = union(enum) {
        local: usize,
        /// A field of the data struct.
        field,
        /// A declaration of this type.
        decl: type,
        /// The allocator for functions that need one.
        arena,
    };

    pub fn lookup(comptime scope: Scope, comptime name: []const u8) ?Found {
        for (scope.locals, 0..) |local, i| if (std.mem.eql(u8, local.name, name)) return .{ .local = i };
        if (@hasField(scope.Data, name)) return .field;
        if (@hasDecl(scope.Data, name)) return .{ .decl = scope.Data };
        if (@hasDecl(scope.functions, name)) return .{ .decl = scope.functions };
        return if (std.mem.eql(u8, name, "arena")) .arena else null;
    }

    pub fn with(comptime scope: Scope, comptime local: Local) Scope {
        var added = local;
        // A path of its own. Names cannot start with #, so it clashes with nothing.
        if (added.path == null and !added.mutable) added.path = std.fmt.comptimePrint("#{d}", .{scope.next_id});
        var inner = scope;
        inner.locals = scope.locals ++ &[_]Local{added};
        inner.next_id += 1;
        return inner;
    }

    /// Replaces a literal constant with its value.
    pub fn resolve(comptime scope: Scope, comptime expr: Expr) Expr {
        if (expr.kind != .name) return expr;
        const name = expr.kind.name;
        switch (scope.lookup(name) orelse return expr) {
            .local => |i| if (scope.locals[i].value) |v| {
                const value = scope.resolve(v);
                if (isUntyped(value)) return .{ .pos = expr.pos, .kind = value.kind };
            },
            .decl => |C| {
                const v = @field(C, name);
                switch (@typeInfo(@TypeOf(v))) {
                    .comptime_int => return .{ .pos = expr.pos, .kind = .{ .int = v } },
                    .comptime_float => return .{ .pos = expr.pos, .kind = .{ .float = v } },
                    else => {},
                }
            },
            .field, .arena => {},
        }
        return expr;
    }

    /// Identifies a value that cannot change, so that what is learned about it
    /// in one place holds in another. Null for anything else.
    pub fn path(comptime scope: Scope, comptime expr: Expr) ?[]const u8 {
        return switch (expr.kind) {
            .name => |name| switch (scope.lookup(name) orelse return null) {
                .local => |i| scope.locals[i].path,
                .field => name,
                .decl, .arena => null,
            },
            .field => |f| if (scope.path(f.base.*)) |base| base ++ "." ++ f.name else null,
            .unwrap => |base| scope.path(base.*),
            // `ids orelse &.{}` is empty exactly when there are no ids.
            .binary => |b| if (b.op == .@"orelse" and scope.resolve(b.right.*).kind == .empty_list)
                scope.path(b.left.*)
            else
                null,
            else => null,
        };
    }

    pub fn isFilled(comptime scope: Scope, comptime expr: Expr) bool {
        return contains(scope.filled, scope.path(expr) orelse return false);
    }

    pub fn withFilled(comptime scope: Scope, comptime names: Names) Scope {
        var inner = scope;
        inner.filled = scope.filled ++ names;
        return inner;
    }

    /// The scope in which `cond` turned out to be `truth`.
    pub fn assume(comptime scope: Scope, comptime cond: Expr, comptime truth: bool) Scope {
        return scope.withFilled(scope.implied(cond, truth));
    }

    /// The lists that cannot be empty when `cond` is `truth`.
    fn implied(comptime scope: Scope, comptime cond: Expr, comptime truth: bool) Names {
        switch (cond.kind) {
            .not => |inner| return scope.implied(inner.*, !truth),
            .name => |name| {
                const found = scope.lookup(name) orelse return &.{};
                if (found == .local) if (scope.locals[found.local].value) |value| return scope.implied(value, truth);
            },
            .binary => |b| {
                if (b.op == .@"and" or b.op == .@"or") {
                    const left = scope.implied(b.left.*, truth);
                    const right = scope.implied(b.right.*, truth);
                    // A true `and` means both are true; a false one, that either is not.
                    return if ((b.op == .@"and") == truth) left ++ right else intersection(left, right);
                }
                // `ids.len > 0` proves something when an empty list fails it.
                if (b.op.isComparison()) {
                    const op = b.op.compareOperator();
                    const left = scope.resolve(b.left.*);
                    const right = scope.resolve(b.right.*);
                    if (right.kind == .int) if (scope.lenOf(left)) |name| {
                        if (std.math.compare(0, op, right.kind.int) != truth) return &.{name};
                    };
                    if (left.kind == .int) if (scope.lenOf(right)) |name| {
                        if (std.math.compare(left.kind.int, op, 0) != truth) return &.{name};
                    };
                }
            },
            else => {},
        }
        return &.{};
    }

    fn lenOf(comptime scope: Scope, comptime expr: Expr) ?[]const u8 {
        if (expr.kind != .field or !std.mem.eql(u8, expr.kind.field.name, "len")) return null;
        return scope.path(expr.kind.field.base.*);
    }
};

/// Literals that take their type from where they are used.
pub fn isUntyped(expr: Expr) bool {
    return switch (expr.kind) {
        .null, .int, .float, .tag, .empty_list => true,
        else => false,
    };
}

fn contains(names: Names, name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

fn intersection(comptime a: Names, comptime b: Names) Names {
    var both: Names = &.{};
    for (a) |name| if (contains(b, name)) {
        both = both ++ &[_][]const u8{name};
    };
    return both;
}
