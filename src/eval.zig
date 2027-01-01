//! Evaluates checked expressions at run time, with static types.

const std = @import("std");
const check = @import("check.zig");
const parser = @import("parser.zig");
const scope_mod = @import("scope.zig");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;
const Expr = parser.Expr;
const Scope = scope_mod.Scope;
const Repr = types.Repr;
const TypeOf = check.TypeOf;

/// What rendering can fail with, besides the errors of your own functions.
pub const Error = error{
    OutOfMemory,
    /// `.?` on null.
    NullValue,
    /// An index or slice went past the end of a list.
    IndexOutOfBounds,
    /// The lists of one `for` have different lengths.
    LengthMismatch,
    Overflow,
    DivisionByZero,
};

/// The values behind a `Scope`. `Locals` is a tuple matching `scope.locals`:
/// a `const` is stored as its `Repr`, a `var` as a pointer to it.
pub fn Env(comptime scope: Scope, comptime Locals: type) type {
    return struct {
        /// A pointer because `arena` in a template is a struct, hence passed by pointer.
        arena: *const Allocator,
        data: *const scope.Data,
        locals: Locals,

        const Self = @This();

        /// The same values in a scope that knows more about them.
        pub fn in(env: Self, comptime inner: Scope) Env(inner, Locals) {
            return .{ .arena = env.arena, .data = env.data, .locals = env.locals };
        }

        /// Adds the locals that `inner` has in addition to `scope`.
        pub fn with(env: Self, comptime inner: Scope, added: anytype) Env(inner, @TypeOf(env.locals ++ added)) {
            return .{ .arena = env.arena, .data = env.data, .locals = env.locals ++ added };
        }

        pub fn eval(env: Self, comptime expr: Expr) !Repr(TypeOf(scope, expr)) {
            const T = TypeOf(scope, expr);
            const literal = comptime scope.resolve(expr);
            if (comptime scope_mod.isUntyped(literal)) return literalAs(T, literal);
            switch (expr.kind) {
                .bool => |v| return v,
                .string => |v| return v,
                .int, .float, .null, .empty_list, .tag => unreachable,
                .name => |name| switch (comptime scope.lookup(name).?) {
                    .local => |i| return if (scope.locals[i].mutable) env.locals[i].* else env.locals[i],
                    .field => return types.load(&@field(env.data.*, name)),
                    .decl => |C| return types.load(&@field(C, name)),
                    .arena => return env.arena,
                },
                .field => |f| {
                    const base = try env.eval(f.base.*);
                    if (comptime !types.isAggregate(TypeOf(scope, f.base.*)) or std.mem.eql(u8, f.name, "len")) {
                        if (comptime @typeInfo(TypeOf(scope, f.base.*)) != .@"struct") return base.len;
                    }
                    return types.load(&@field(base.*, f.name));
                },
                .unwrap => |base| return types.unwrap(TypeOf(scope, base.*), try env.eval(base.*)) orelse error.NullValue,
                .index => |i| {
                    const base = try env.eval(i.base.*);
                    const at = try env.as(usize, i.at.*);
                    if (at >= base.len) return error.IndexOutOfBounds;
                    return types.load(&base[at]);
                },
                .slice => |s| {
                    const base = try env.eval(s.base.*);
                    const from = try env.as(usize, s.from.*);
                    const to = if (s.to) |to| try env.as(usize, to.*) else base.len;
                    if (from > to or to > base.len) return error.IndexOutOfBounds;
                    return base[from..to];
                },
                .not => |inner| return !try env.eval(inner.*),
                .negate => |inner| {
                    const v = try env.eval(inner.*);
                    return if (@typeInfo(T) == .int) std.math.negate(v) else -v;
                },
                .@"try" => |inner| return types.hold(env.arena.*, try (try env.call(inner.*))),
                .binary => |b| return env.evalBinary(T, b),
                .@"if" => |i| {
                    const then = comptime check.branchScope(scope, i.cond.*, i.capture, true);
                    if (i.capture) |capture| {
                        if (types.unwrap(TypeOf(scope, i.cond.*), try env.eval(i.cond.*))) |v| {
                            const inner = if (comptime check.isDiscard(capture)) env.in(then) else env.with(then, .{v});
                            return inner.store(T, i.then.*);
                        }
                    } else if (try env.eval(i.cond.*)) return env.in(then).store(T, i.then.*);
                    return env.in(comptime check.branchScope(scope, i.cond.*, i.capture, false)).store(T, i.otherwise.*);
                },
                .@"switch" => |s| {
                    const operand = try env.eval(s.operand.*);
                    inline for (s.prongs) |prong| {
                        const inner = comptime check.prongScope(scope, s.operand.*, prong);
                        if (prong.items.len == 0) return env.in(inner).store(T, prong.body);
                        inline for (prong.items) |item| if (env.matches(operand, item)) {
                            return (env.inProng(inner, operand, prong, item)).store(T, prong.body);
                        };
                    }
                    unreachable; // The cases are exhaustive.
                },
                .call => return types.hold(env.arena.*, try env.call(expr)),
            }
        }

        /// Evaluates `expr` as the logical type `T`.
        pub fn store(env: Self, comptime T: type, comptime expr: Expr) !Repr(T) {
            if (comptime !scope_mod.isUntyped(scope.resolve(expr))) {
                if (comptime TypeOf(scope, expr) == T) return env.eval(expr);
            }
            return types.hold(env.arena.*, try env.as(T, expr));
        }

        /// Evaluates `expr` as the exact type `T`.
        pub fn as(env: Self, comptime T: type, comptime expr: Expr) !T {
            const literal = comptime scope.resolve(expr);
            if (comptime scope_mod.isUntyped(literal)) return literalAs(T, literal);
            return types.give(T, TypeOf(scope, expr), try env.eval(expr));
        }

        fn evalBinary(env: Self, comptime T: type, comptime b: Expr.Binary) !Repr(T) {
            switch (b.op) {
                .@"and" => return try env.eval(b.left.*) and try env.eval(b.right.*),
                .@"or" => return try env.eval(b.left.*) or try env.eval(b.right.*),
                .eql, .neq, .lt, .lte, .gt, .gte => return env.compare(b),
                .@"orelse" => {
                    const Left = TypeOf(scope, b.left.*);
                    const left = try env.eval(b.left.*);
                    const inner = types.unwrap(Left, left) orelse return env.store(T, b.right.*);
                    return if (Left == T) left else inner;
                },
                .@"catch" => {
                    const v = try env.call(b.left.*) catch return env.store(T, b.right.*);
                    return types.hold(env.arena.*, v);
                },
                .concat => return std.mem.concat(env.arena.*, u8, &.{ try env.eval(b.left.*), try env.eval(b.right.*) }),
                .add, .sub, .mul, .div, .rem => {
                    const left = try env.as(T, b.left.*);
                    const right = try env.as(T, b.right.*);
                    if ((b.op == .div or b.op == .rem) and right == 0) return error.DivisionByZero;
                    if (@typeInfo(T) == .float) return switch (b.op) {
                        .add => left + right,
                        .sub => left - right,
                        .mul => left * right,
                        .div => left / right,
                        .rem => @rem(left, right),
                        else => comptime unreachable,
                    };
                    return switch (b.op) {
                        .add => std.math.add(T, left, right),
                        .sub => std.math.sub(T, left, right),
                        .mul => std.math.mul(T, left, right),
                        .div => std.math.divTrunc(T, left, right),
                        // minInt % -1 would overflow in hardware.
                        .rem => if (@typeInfo(T).int.signedness == .signed and right == -1) 0 else @rem(left, right),
                        else => comptime unreachable,
                    };
                },
            }
        }

        fn compare(env: Self, comptime b: Expr.Binary) !bool {
            const flipped = comptime scope_mod.isUntyped(scope.resolve(b.left.*));
            const left = if (flipped) b.right.* else b.left.*;
            const right = comptime scope.resolve(if (flipped) b.left.* else b.right.*);
            const op = comptime if (flipped) b.op.compareOperator().reverse() else b.op.compareOperator();
            const Left = TypeOf(scope, left);
            const a = try env.eval(left);
            if (right.kind == .null) return (types.unwrap(Left, a) == null) == (op == .eq);
            if (comptime !scope_mod.isUntyped(right)) return order(a, op, try env.eval(right));
            if (@typeInfo(Left) == .@"union") {
                const same = std.meta.activeTag(a.*) == @field(@typeInfo(Left).@"union".tag_type.?, right.kind.tag);
                return same == (op == .eq);
            }
            const Base = types.Logical(types.NonOptional(Left));
            return order(a, op, literalAs(Base, right));
        }

        /// Whether `operand` is one of the values of a switch case.
        pub fn matches(_: Self, operand: anytype, comptime raw: parser.Item) bool {
            const from = comptime scope.resolve(raw.from);
            switch (from.kind) {
                .tag => |name| {
                    if (@typeInfo(@TypeOf(operand)) == .@"enum") return operand == @field(@TypeOf(operand), name);
                    const U = @typeInfo(@TypeOf(operand)).pointer.child;
                    return std.meta.activeTag(operand.*) == @field(@typeInfo(U).@"union".tag_type.?, name);
                },
                .bool => |v| return operand == v,
                else => {
                    const to = comptime if (raw.to) |to| scope.resolve(to) else from;
                    return operand >= from.kind.int and operand <= to.kind.int;
                },
            }
        }

        fn ProngLocals(comptime inner: Scope, comptime captures: bool) type {
            if (!captures) return Locals;
            return @TypeOf(@as(Locals, undefined) ++ @as(struct { Repr(inner.locals[inner.locals.len - 1].Type) }, undefined));
        }

        fn hasCapture(comptime prong: anytype) bool {
            return if (prong.capture) |capture| !check.isDiscard(capture) else false;
        }

        /// The environment of a prong, whose case `item` matched.
        pub fn inProng(
            env: Self,
            comptime inner: Scope,
            operand: anytype,
            comptime prong: anytype,
            comptime item: parser.Item,
        ) Env(inner, ProngLocals(inner, hasCapture(prong))) {
            if (comptime !hasCapture(prong)) return env.in(inner);
            const name = comptime scope.resolve(item.from).kind.tag;
            return env.with(inner, .{types.load(&@field(operand.*, name))});
        }

        fn Called(comptime expr: Expr) type {
            return check.targetOf(scope, expr.kind.call).Return;
        }

        /// Calls a Zig function. The outer error is about the arguments; the
        /// result may be an error union of its own.
        fn call(env: Self, comptime expr: Expr) !Called(expr) {
            const target = comptime check.targetOf(scope, expr.kind.call);
            var args: check.ArgsTuple(target) = undefined;
            const offset = @intFromBool(target.receiver != .none);
            switch (target.receiver) {
                .none => {},
                .data => args[0] = types.give(@TypeOf(args[0]), scope.Data, env.data),
                .expr => |receiver| args[0] = types.give(
                    @TypeOf(args[0]),
                    TypeOf(scope, receiver),
                    try env.eval(receiver),
                ),
            }
            inline for (expr.kind.call.args, target.Args, 0..) |arg, T, i| args[offset + i] = try env.as(T, arg);
            return @call(.auto, @field(target.Container, target.name), args);
        }
    };
}

fn literalAs(comptime T: type, comptime literal: Expr) T {
    const Base = types.NonOptional(T);
    return switch (literal.kind) {
        .null => null,
        .int => |v| if (@typeInfo(Base) == .float) @as(Base, @floatFromInt(v)) else @as(Base, v),
        // Rounded, as 0.1 is in Zig.
        .float => |v| @as(Base, @floatCast(v)),
        .tag => |name| if (@typeInfo(Base) == .@"union") @unionInit(Base, name, {}) else @as(Base, @field(Base, name)),
        .empty_list => @as(Base, &.{}),
        else => comptime unreachable,
    };
}

fn order(a: anytype, comptime op: std.math.CompareOperator, b: anytype) bool {
    const A = @TypeOf(a);
    const B = @TypeOf(b);
    if (comptime types.isOptional(A)) {
        const inner = a orelse return if (comptime types.isOptional(B)) (b == null) == (op == .eq) else op == .neq;
        return order(inner, op, b);
    }
    if (comptime types.isOptional(B)) return if (b) |inner| order(a, op, inner) else op == .neq;
    if (comptime types.isString(A)) return std.mem.eql(u8, a, b) == (op == .eq);
    if (comptime types.isNumber(A)) return std.math.compare(a, op, b);
    return (a == b) == (op == .eq);
}

/// Writes `v` verbatim. The writer must only fail by running out of memory.
pub fn print(w: *std.Io.Writer, v: anytype) error{OutOfMemory}!void {
    const T = @TypeOf(v);
    (if (comptime types.isString(T))
        w.writeAll(v)
    else if (@typeInfo(T) == .@"enum")
        w.writeAll(@tagName(v))
    else if (T == bool)
        w.writeAll(if (v) "true" else "false")
    else
        w.print("{d}", .{v})) catch return error.OutOfMemory;
}
