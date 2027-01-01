//! Type-checks a template against its data struct, and proves that a list is
//! never empty where it is expanded. Runs entirely at compile time.

const std = @import("std");
const options_mod = @import("options.zig");
const parser = @import("parser.zig");
const scope_mod = @import("scope.zig");
const types = @import("types.zig");
const value = @import("value.zig");
const Allocator = std.mem.Allocator;
const Expr = parser.Expr;
const Local = scope_mod.Local;
const Node = parser.Node;
const Options = options_mod.Options;
const Scope = scope_mod.Scope;
const comptimePrint = std.fmt.comptimePrint;
const isUntyped = scope_mod.isUntyped;

const Error = error{Invalid};

pub const Checker = struct {
    tree: parser.Tree,
    failure: parser.Failure = .{ .pos = 0, .message = "" },
    /// The template functions being expanded.
    includes: []const []const u8 = &.{},
    /// Whether a value may point into the data struct itself: what a Zig function
    /// returns, and a slice of an array.
    borrows: bool = false,

    fn fail(c: *Checker, pos: usize, comptime fmt: []const u8, args: anytype) Error {
        c.failure = .{ .pos = pos, .message = comptimePrint(fmt, args) };
        return error.Invalid;
    }

    // --- Nodes ---------------------------------------------------------------

    pub fn walk(c: *Checker, comptime outer: Scope, comptime nodes: []const Node) Error!void {
        var scope = outer;
        for (nodes) |node| switch (node) {
            .text, .@"break", .@"continue", .fail => {},
            .bind => |expr| _ = try c.bind(scope, expr),
            .print => |expr| try c.print(scope, expr),
            .declare => |d| scope = try c.declare(scope, d),
            .assign => |a| try c.assign(scope, a),
            .branch => |b| {
                try c.walk(try c.thenScope(scope, b.cond, b.capture), b.then);
                try c.walk(elseScope(scope, b.cond, b.capture), b.otherwise);
                scope = afterBranch(scope, b);
            },
            .@"for" => |f| {
                try c.walk(try c.forScope(scope, f), f.body);
                try c.walk(scope, f.otherwise);
            },
            .@"while" => |w| {
                try c.walk(try c.thenScope(scope, w.cond, w.capture), w.body);
                if (w.step) |step| try c.assign(scope, step);
                try c.walk(elseScope(scope, w.cond, w.capture), w.otherwise);
            },
            .@"switch" => |s| {
                try c.checkSwitch(scope, s.prongs, s.operand.*);
                for (s.prongs) |prong| try c.walk(try c.prongScope(scope, s.operand.*, prong), prong.body);
            },
            .include => |include| {
                const function = c.tree.find(include.name) orelse
                    return c.fail(include.pos, "no template fn is named {s}; to print a value, write {{{{ value }}}}", .{include.name});
                for (c.includes) |name| if (std.mem.eql(u8, name, include.name)) {
                    return c.fail(include.pos, "fn {s} calls itself", .{name});
                };
                const inner = try c.includeScope(scope, function, include);
                const outer_includes = c.includes;
                c.includes = outer_includes ++ &[_][]const u8{include.name};
                try c.walk(inner, function.body);
                c.includes = outer_includes;
            },
        };
    }

    pub const Bind = struct {
        /// Whether it becomes one placeholder per element.
        expands: bool,
    };

    pub fn bind(c: *Checker, comptime scope: Scope, comptime expr: Expr) Error!Bind {
        const name = paramName(expr);
        const T = try c.typeOf(scope, expr);
        if (value.conversionError(T)) |message| return c.fail(expr.pos, ":{s}: {s}", .{ name, message });
        if (types.Element(T) == null) return .{ .expands = false };
        const options = try c.optionsOf(scope, expr);
        if (options.array) return .{ .expands = false };
        if (!options.allow_empty and !types.isNeverEmpty(T) and !scope.isFilled(expr)) {
            const guard = if (types.isOptional(T)) comptimePrint("({s} orelse &.{{}})", .{name}) else name;
            return c.fail(
                expr.pos,
                "list :{s} may be empty here; wrap it with {{% if ({s}.len > 0) %}}...{{% end %}}, " ++
                    "or set the db option .array (bind the list as one argument) or .allow_empty (accept IN (NULL))",
                .{ name, guard },
            );
        }
        return .{ .expands = true };
    }

    /// The options of the field that `expr` reads or was captured from.
    fn optionsOf(c: *Checker, comptime scope: Scope, comptime expr: Expr) Error!Options {
        switch (expr.kind) {
            .name => |name| switch (scope.lookup(name) orelse return .{}) {
                .local => |i| return scope.locals[i].options,
                .field => return options_mod.of(scope.Data, name),
                .decl, .arena => {},
            },
            .field => |f| {
                const S = try c.typeOf(scope, f.base.*);
                if (@typeInfo(S) == .@"struct" and @hasField(S, f.name)) {
                    if (options_mod.problem(S)) |message| return c.fail(expr.pos, "{s}: {s}", .{ @typeName(S), message });
                    return options_mod.of(S, f.name);
                }
            },
            .unwrap => |base| return c.optionsOf(scope, base.*),
            .binary => |b| if (b.op == .@"orelse") return c.optionsOf(scope, b.left.*),
            else => {},
        }
        return .{};
    }

    fn print(c: *Checker, comptime scope: Scope, comptime expr: Expr) Error!void {
        const T = try c.typeOf(scope, expr);
        if (types.isString(T) or types.isNumber(T) or T == bool or types.isExhaustiveEnum(T)) return;
        if (types.isOptional(T)) return c.fail(expr.pos, "cannot print {s}, which may be null; " ++ unwrap_hint, .{@typeName(T)});
        if (types.Element(T) != null) return c.fail(expr.pos, "cannot print {s}; loop over it with {{% for (list) |x| %}}", .{@typeName(T)});
        return c.fail(expr.pos, "cannot print {s}", .{@typeName(T)});
    }

    pub fn declare(c: *Checker, comptime scope: Scope, comptime d: Node.Declare) Error!Scope {
        const literal = isUntyped(scope.resolve(d.value));
        if (d.mutable and literal and d.Type == null) {
            return c.fail(d.pos, "give the variable a type: {{% var {s}: usize = ... %}}", .{d.name});
        }
        const T = if (d.Type) |t| blk: {
            const Declared = try c.typeNamed(scope, t);
            try c.coerce(scope, d.value, Declared);
            break :blk Declared;
        } else if (literal) void else try c.typeOf(scope, d.value);
        const fixed = !d.mutable;
        return c.with(scope, d.pos, .{
            .name = d.name,
            .Type = T,
            .mutable = d.mutable,
            .value = if (fixed and d.Type == null) d.value else null,
            .options = if (literal) .{} else try c.optionsOf(scope, d.value),
            .path = if (fixed) scope.path(d.value) else null,
        });
    }

    fn typeNamed(c: *Checker, comptime scope: Scope, comptime t: parser.TypeName) Error!type {
        const names = .{ bool, usize, isize, u8, u16, u32, u64, i8, i16, i32, i64, f32, f64, []const u8 };
        const T = for (names) |T| {
            if (std.mem.eql(u8, @typeName(T), t.name)) break T;
        } else blk: {
            if (scope.lookup(t.name)) |found| if (found == .decl) {
                const decl = @field(found.decl, t.name);
                if (@TypeOf(decl) == type) break :blk types.Logical(decl);
            };
            return c.fail(t.pos, "unknown type {s}", .{t.name});
        };
        return if (t.optional) ?T else T;
    }

    fn assign(c: *Checker, comptime scope: Scope, comptime a: Node.Assign) Error!void {
        const found = scope.lookup(a.name) orelse return c.fail(a.pos, "unknown name {s}", .{a.name});
        if (found != .local or !scope.locals[found.local].mutable) {
            return c.fail(a.pos, "cannot assign to {s}, which is not a var", .{a.name});
        }
        try c.coerce(scope, a.value, scope.locals[found.local].Type);
    }

    /// Adds a local. As in Zig, it may not hide another name.
    fn with(c: *Checker, comptime scope: Scope, comptime pos: usize, comptime local: Local) Error!Scope {
        if (scope.lookup(local.name)) |found| return c.fail(pos, "{s} hides {s} of the same name", .{ local.name, switch (found) {
            .local => "a local",
            .field => "a field of the data struct",
            .decl => "a declaration",
            .arena => "the allocator",
        } });
        return scope.with(local);
    }

    /// The scope inside `if (cond) |capture|` or the same `while`.
    pub fn thenScope(
        c: *Checker,
        comptime scope: Scope,
        comptime cond: Expr,
        comptime capture: ?parser.Capture,
    ) Error!Scope {
        const name = capture orelse {
            const T = try c.typeOf(scope, cond);
            if (types.isOptional(T)) return c.fail(
                cond.pos,
                "expected bool, found {s}; compare it with null, or unwrap it with if (x) |value|",
                .{@typeName(T)},
            );
            try c.requireBool(scope, cond);
            return scope.assume(cond, true);
        };
        const T = try c.typeOf(scope, cond);
        if (!types.isOptional(T)) return c.fail(cond.pos, "only an optional can be captured, found {s}", .{@typeName(T)});
        if (isDiscard(name)) return scope;
        return c.with(scope, name.pos, .{
            .name = name.name,
            .Type = types.Logical(types.NonOptional(T)),
            .options = try c.optionsOf(scope, cond),
            .path = scope.path(cond),
        });
    }

    pub fn forScope(c: *Checker, comptime scope: Scope, comptime f: Node.For) Error!Scope {
        var inner = scope;
        for (f.over, f.captures) |over, capture| {
            const Child = switch (over) {
                .range => |r| blk: {
                    try c.coerce(scope, r.from, usize);
                    if (r.to) |to| try c.coerce(scope, to, usize);
                    break :blk usize;
                },
                .list => |list| blk: {
                    const T = try c.typeOf(scope, list);
                    if (types.isOptional(T)) return c.fail(list.pos, "cannot loop over {s}, which may be null; " ++ unwrap_hint, .{@typeName(T)});
                    const Child = types.Element(T) orelse return c.fail(list.pos, "cannot loop over {s}", .{@typeName(T)});
                    if (scope.path(list)) |path| inner = inner.withFilled(&.{path});
                    break :blk types.Logical(Child);
                },
            };
            if (capture) |name| inner = try c.with(inner, name.pos, .{ .name = name.name, .Type = Child });
        }
        return inner;
    }

    /// A template function sees the data struct and its parameters only.
    pub fn includeScope(
        c: *Checker,
        comptime scope: Scope,
        comptime function: parser.Function,
        comptime include: Node.Include,
    ) Error!Scope {
        if (function.params.len != include.args.len) return c.fail(
            include.pos,
            "{s} takes {d} arguments, found {d}",
            .{ include.name, function.params.len, include.args.len },
        );
        var inner = scope;
        inner.locals = &.{};
        for (function.params, include.args) |param, arg| {
            const literal = scope.resolve(arg);
            inner = try c.with(inner, param.pos, if (isUntyped(literal)) .{
                .name = param.name,
                .Type = void,
                .value = literal,
            } else .{
                .name = param.name,
                .Type = try c.typeOf(scope, arg),
                .options = try c.optionsOf(scope, arg),
                .path = scope.path(arg),
            });
        }
        return inner;
    }

    // --- Switch --------------------------------------------------------------

    fn checkSwitch(c: *Checker, comptime scope: Scope, comptime prongs: anytype, comptime operand: Expr) Error!void {
        const T = try c.typeOf(scope, operand);
        const info = @typeInfo(T);
        const Tag: ?type = switch (info) {
            .@"enum" => T,
            .@"union" => |u| u.tag_type orelse
                return c.fail(operand.pos, "cannot switch on the untagged union {s}", .{@typeName(T)}),
            .bool, .int => null,
            .optional => return c.fail(operand.pos, "cannot switch on {s}, which may be null; " ++ unwrap_hint, .{@typeName(T)}),
            else => return c.fail(operand.pos, "cannot switch on {s}", .{@typeName(T)}),
        };
        var seen: []const parser.Item = &.{};
        var has_else = false;
        for (prongs) |prong| {
            if (has_else) return c.fail(prong.pos, "the else prong must come last", .{});
            has_else = prong.items.len == 0;
            for (prong.items) |raw| {
                const item: parser.Item = .{
                    .from = scope.resolve(raw.from),
                    .to = if (raw.to) |to| scope.resolve(to) else null,
                };
                const from = item.from;
                if (Tag) |E| {
                    if (from.kind != .tag or item.to != null) return c.fail(from.pos, "expected a tag such as .{s}", .{@typeInfo(E).@"enum".field_names[0]});
                    if (!@hasField(E, from.kind.tag)) return c.fail(from.pos, "{s} has no .{s}", .{ @typeName(T), from.kind.tag });
                } else if (T == bool) {
                    if (from.kind != .bool or item.to != null) return c.fail(from.pos, "expected true or false", .{});
                } else {
                    const to = item.to orelse from;
                    if (from.kind != .int or to.kind != .int) return c.fail(from.pos, "a case must be known at compile time", .{});
                    try c.coerce(scope, from, T);
                    try c.coerce(scope, to, T);
                    if (from.kind.int > to.kind.int) return c.fail(from.pos, "the range is empty", .{});
                }
                for (seen) |other| if (overlaps(item, other)) return c.fail(from.pos, "duplicate case", .{});
                seen = seen ++ &[_]parser.Item{item};
            }
        }
        const all: ?usize = if (Tag) |E|
            (if (types.isExhaustiveEnum(E)) @typeInfo(E).@"enum".field_names.len else null)
        else if (T == bool) 2 else null;
        const complete = all != null and seen.len == all.?;
        if (!has_else and !complete) {
            if (Tag) |E| if (all != null) for (@typeInfo(E).@"enum".field_names) |name| {
                if (!covers(seen, name)) return c.fail(operand.pos, "switch does not handle .{s}", .{name});
            };
            return c.fail(operand.pos, "switch needs an else prong", .{});
        }
        if (has_else and complete) return c.fail(prongs[prongs.len - 1].pos, "unreachable else prong; all cases are handled", .{});
    }

    fn overlaps(a: parser.Item, b: parser.Item) bool {
        return switch (a.from.kind) {
            .tag => |name| std.mem.eql(u8, name, b.from.kind.tag),
            .bool => |v| v == b.from.kind.bool,
            else => a.from.kind.int <= (b.to orelse b.from).kind.int and b.from.kind.int <= (a.to orelse a.from).kind.int,
        };
    }

    fn covers(seen: []const parser.Item, name: []const u8) bool {
        for (seen) |item| if (std.mem.eql(u8, item.from.kind.tag, name)) return true;
        return false;
    }

    /// The scope inside a prong, whose capture is the payload of a tagged union.
    pub fn prongScope(c: *Checker, comptime scope: Scope, comptime operand: Expr, comptime prong: anytype) Error!Scope {
        const capture = prong.capture orelse return scope;
        const U = try c.typeOf(scope, operand);
        if (@typeInfo(U) != .@"union" or prong.items.len == 0) {
            return c.fail(capture.pos, "only the payload of a tagged union can be captured", .{});
        }
        const Payload = @FieldType(U, prong.items[0].from.kind.tag);
        for (prong.items[1..]) |item| if (@FieldType(U, item.from.kind.tag) != Payload) {
            return c.fail(capture.pos, "these cases have payloads of different types", .{});
        };
        if (Payload == void) return c.fail(capture.pos, ".{s} has no payload", .{prong.items[0].from.kind.tag});
        if (isDiscard(capture)) return scope;
        return c.with(scope, capture.pos, .{ .name = capture.name, .Type = types.Logical(Payload) });
    }

    // --- Expressions ---------------------------------------------------------

    /// The logical type of `expr`.
    pub fn typeOf(c: *Checker, comptime scope: Scope, comptime expr: Expr) Error!type {
        const T = try c.typeOrError(scope, expr);
        if (@typeInfo(T) == .error_union) return c.fail(expr.pos, "the call may fail; use try or catch", .{});
        return T;
    }

    /// Like `typeOf`, but allows a call that may fail.
    fn typeOrError(c: *Checker, comptime scope: Scope, comptime expr: Expr) Error!type {
        switch (expr.kind) {
            .bool => return bool,
            .float => return f64,
            .string => return []const u8,
            .int => |v| {
                if (std.math.cast(i64, v) != null) return i64;
                return if (std.math.cast(u64, v) != null) u64 else c.fail(expr.pos, "{d} does not fit in 64 bits", .{v});
            },
            .null, .empty_list => return c.fail(expr.pos, "this literal has no type of its own", .{}),
            .tag => |name| return if (scope.lookup(name) != null)
                c.fail(expr.pos, ".{0s} is an enum literal; did you mean {0s}?", .{name})
            else
                c.fail(expr.pos, "cannot tell the type of .{s} here", .{name}),
            .name => |name| {
                const found = scope.lookup(name) orelse {
                    if (c.tree.find(name) != null) return c.fail(expr.pos, "{0s} is a template fn; call it with {{% {0s}(...) %}}", .{name});
                    if (std.mem.eql(u8, name, "end")) return c.fail(expr.pos, "a block is closed with {{% end %}}", .{});
                    return c.fail(expr.pos, "no field or declaration {s} in {s}", .{ name, @typeName(scope.Data) });
                };
                switch (found) {
                    .local => |i| {
                        const literal = scope.resolve(expr);
                        return if (isUntyped(literal)) c.typeOf(scope, literal) else scope.locals[i].Type;
                    },
                    .field => return types.Logical(@FieldType(scope.Data, name)),
                    .arena => return Allocator,
                    .decl => |C| {
                        const D = @TypeOf(@field(C, name));
                        if (D == type) return c.fail(expr.pos, "{s} is a type", .{name});
                        if (@typeInfo(D) == .@"fn") return c.fail(expr.pos, "{s} is a function; call it", .{name});
                        return types.Logical(D);
                    },
                }
            },
            .field => |f| {
                const Base = try c.typeOf(scope, f.base.*);
                const is_list = types.isString(Base) or (types.Element(Base) != null and !types.isOptional(Base));
                if (is_list and std.mem.eql(u8, f.name, "len")) return usize;
                switch (@typeInfo(Base)) {
                    .@"struct" => if (@hasField(Base, f.name)) return types.Logical(@FieldType(Base, f.name)),
                    .optional => return c.fail(expr.pos, "cannot read .{s} of {s}, which may be null; " ++ unwrap_hint, .{ f.name, @typeName(Base) }),
                    .@"union" => return c.fail(expr.pos, "cannot read .{s} of the union {s}; use switch", .{ f.name, @typeName(Base) }),
                    else => {},
                }
                return c.fail(expr.pos, "no field .{s} in {s}", .{ f.name, @typeName(Base) });
            },
            .unwrap => |base| {
                const T = try c.typeOf(scope, base.*);
                if (!types.isOptional(T)) return c.fail(expr.pos, "{s} is not an optional", .{@typeName(T)});
                return types.Logical(types.NonOptional(T));
            },
            .index => |i| {
                const T = try c.typeOf(scope, i.base.*);
                try c.coerce(scope, i.at.*, usize);
                if (types.isString(T)) return u8;
                if (types.Element(T) == null or types.isOptional(T)) return c.fail(expr.pos, "cannot index {s}", .{@typeName(T)});
                return types.Logical(types.Element(T).?);
            },
            .slice => |s| {
                const T = try c.typeOf(scope, s.base.*);
                try c.coerce(scope, s.from.*, usize);
                if (s.to) |to| try c.coerce(scope, to.*, usize);
                if (types.isString(T)) return []const u8;
                if (types.Element(T) == null or types.isOptional(T)) return c.fail(expr.pos, "cannot slice {s}", .{@typeName(T)});
                return []const types.Element(T).?;
            },
            .not => |inner| {
                try c.requireBool(scope, inner.*);
                return bool;
            },
            .negate => |inner| {
                const T = try c.typeOf(scope, inner.*);
                const info = @typeInfo(T);
                if (info == .float or (info == .int and info.int.signedness == .signed)) return T;
                return c.fail(expr.pos, "cannot negate {s}", .{@typeName(T)});
            },
            .@"try" => |inner| {
                const T = try c.typeOrError(scope, inner.*);
                if (@typeInfo(T) != .error_union) return c.fail(expr.pos, "try of {s}, which cannot fail", .{@typeName(T)});
                return types.Logical(@typeInfo(T).error_union.payload);
            },
            .binary => |b| return c.typeOfBinary(scope, expr.pos, b),
            .@"if" => |i| return c.unify(expr.pos, &.{
                .{ .scope = try c.thenScope(scope, i.cond.*, i.capture), .expr = i.then.* },
                .{ .scope = elseScope(scope, i.cond.*, i.capture), .expr = i.otherwise.* },
            }),
            .@"switch" => |s| {
                try c.checkSwitch(scope, s.prongs, s.operand.*);
                var results: []const Result = &.{};
                for (s.prongs) |prong| results = results ++ &[_]Result{.{
                    .scope = try c.prongScope(scope, s.operand.*, prong),
                    .expr = prong.body,
                }};
                return c.unify(expr.pos, results);
            },
            .call => |call| {
                const callee = try c.resolveCall(scope, call);
                const R = callee.Return;
                if (@typeInfo(R) == .error_union) return R;
                if (R == void or R == noreturn or R == type) return c.fail(expr.pos, "the function returns {s}", .{@typeName(R)});
                return types.Logical(R);
            },
        }
    }

    fn typeOfBinary(c: *Checker, comptime scope: Scope, comptime pos: usize, comptime b: Expr.Binary) Error!type {
        switch (b.op) {
            .@"and", .@"or" => {
                try c.requireBool(scope, b.left.*);
                // The right side is only reached when the left one was true (or false).
                try c.requireBool(scope, b.right.*);
                return bool;
            },
            .eql, .neq, .lt, .lte, .gt, .gte => {
                try c.checkComparison(scope, pos, b);
                return bool;
            },
            .@"orelse" => {
                const Left = try c.typeOf(scope, b.left.*);
                if (!types.isOptional(Left)) return c.fail(pos, "{s} is not an optional", .{@typeName(Left)});
                if (!isUntyped(scope.resolve(b.right.*)) and try c.typeOf(scope, b.right.*) == Left) return Left;
                const Child = types.Logical(types.NonOptional(Left));
                try c.coerce(scope, b.right.*, Child);
                return Child;
            },
            .@"catch" => {
                const Left = try c.typeOrError(scope, b.left.*);
                if (@typeInfo(Left) != .error_union) return c.fail(pos, "catch on {s}, which cannot fail", .{@typeName(Left)});
                const Payload = types.Logical(@typeInfo(Left).error_union.payload);
                try c.coerce(scope, b.right.*, Payload);
                return Payload;
            },
            .concat => {
                for (.{ b.left.*, b.right.* }) |side| {
                    const T = try c.typeOf(scope, side);
                    if (!types.isString(T)) return c.fail(pos, "++ joins strings, found {s}", .{@typeName(T)});
                }
                return []const u8;
            },
            .add, .sub, .mul, .div, .rem => {
                const T = try c.unify(pos, &.{
                    .{ .scope = scope, .expr = b.left.* },
                    .{ .scope = scope, .expr = b.right.* },
                });
                if (!types.isNumber(T)) return c.fail(pos, "{s} needs numbers, found {s}", .{ b.op.symbol(), @typeName(T) });
                return T;
            },
        }
    }

    fn requireBool(c: *Checker, comptime scope: Scope, comptime expr: Expr) Error!void {
        const T = try c.typeOf(scope, expr);
        if (T == bool) return;
        const hint = if (types.isString(T) or types.Element(T) != null) "; check its .len" else "";
        return c.fail(expr.pos, "expected bool, found {s}" ++ hint, .{@typeName(T)});
    }

    fn checkComparison(c: *Checker, comptime scope: Scope, comptime pos: usize, comptime b: Expr.Binary) Error!void {
        const ordered = b.op != .eql and b.op != .neq;
        const flipped = isUntyped(scope.resolve(b.left.*));
        const left = if (flipped) b.right.* else b.left.*;
        const right = scope.resolve(if (flipped) b.left.* else b.right.*);
        const Left = try c.typeOf(scope, left);
        if (right.kind == .null) {
            if (ordered or !types.isOptional(Left)) return c.fail(pos, "only an optional can be compared with null, found {s}", .{@typeName(Left)});
            return;
        }
        const Base = if (ordered) Left else types.Logical(types.NonOptional(Left));
        if (ordered and !types.isNumber(Base)) return c.fail(pos, "{s} needs numbers, found {s}", .{ b.op.symbol(), @typeName(Left) });
        if (isUntyped(right)) {
            if (@typeInfo(Base) == .@"union") {
                const Tag = @typeInfo(Base).@"union".tag_type;
                if (Left == Base and Tag != null and right.kind == .tag and @hasField(Tag.?, right.kind.tag)) return;
            } else if (right.kind != .empty_list) return c.coerce(scope, right, Base);
            return c.fail(pos, "cannot compare {s} with this literal", .{@typeName(Left)});
        }
        const Right = try c.typeOf(scope, right);
        const Other = if (ordered) Right else types.Logical(types.NonOptional(Right));
        const same_kind = types.isNumber(Base) and std.meta.activeTag(@typeInfo(Base)) == std.meta.activeTag(@typeInfo(Other));
        const same_type = Base == Other and (types.isString(Base) or Base == bool or @typeInfo(Base) == .@"enum");
        if (!same_kind and !same_type) return c.fail(pos, "cannot compare {s} with {s}", .{ @typeName(Left), @typeName(Right) });
    }

    const Result = struct { scope: Scope, expr: Expr };

    /// The one type all `results` can take.
    fn unify(c: *Checker, comptime pos: usize, comptime results: []const Result) Error!type {
        var found: ?type = null;
        var has_null = false;
        var literal: ?type = null;
        for (results) |result| {
            const expr = result.scope.resolve(result.expr);
            switch (expr.kind) {
                .null => has_null = true,
                .int => literal = literal orelse try c.typeOf(result.scope, expr),
                .float => literal = f64,
                .tag, .empty_list => {},
                else => {
                    const T = try c.typeOf(result.scope, expr);
                    found = if (found) |Before| Peer(Before, T) orelse
                        return c.fail(pos, "{s} and {s} do not mix", .{ @typeName(Before), @typeName(T) }) else T;
                },
            }
        }
        const known: ?type = if (found != null) found else literal;
        var T = known orelse return c.fail(pos, "cannot tell the type of these literals", .{});
        if (has_null and !types.isOptional(T)) {
            if (types.isAggregate(T)) return c.fail(pos, "{s} and null do not mix", .{@typeName(T)});
            T = ?T;
        }
        for (results) |result| try c.coerce(result.scope, result.expr, T);
        return T;
    }

    fn Peer(comptime A: type, comptime B: type) ?type {
        if (types.isAssignable(B, A)) return A;
        if (types.isAssignable(A, B)) return B;
        return null;
    }

    /// Checks that `expr` can be used where a `To` is expected.
    fn coerce(c: *Checker, comptime scope: Scope, comptime expr: Expr, comptime To: type) Error!void {
        const e = scope.resolve(expr);
        const Base = types.NonOptional(To);
        const info = @typeInfo(Base);
        switch (e.kind) {
            .null => if (types.isOptional(To)) return,
            .int => |v| switch (info) {
                .float => {
                    if (std.math.isFinite(@as(Base, @floatFromInt(v)))) return;
                    return c.fail(expr.pos, "{d} does not fit in {s}", .{ v, @typeName(Base) });
                },
                .int => {
                    if (std.math.cast(Base, v) != null) return;
                    return c.fail(expr.pos, "{d} does not fit in {s}", .{ v, @typeName(Base) });
                },
                else => {},
            },
            .float => |v| if (info == .float) {
                // Digits may be lost, but a number never becomes infinity.
                if (std.math.isFinite(@as(Base, @floatCast(v)))) return;
                return c.fail(expr.pos, "{e} does not fit in {s}", .{ v, @typeName(Base) });
            },
            .tag => |name| switch (info) {
                .@"enum" => return if (!@hasField(Base, name)) c.fail(expr.pos, "{s} has no .{s}", .{ @typeName(Base), name }),
                .@"union" => |u| {
                    if (u.tag_type != null and @hasField(Base, name) and @FieldType(Base, name) == void) return;
                },
                else => {},
            },
            .empty_list => if (info == .pointer and info.pointer.size == .slice and info.pointer.attrs.@"const" and
                info.pointer.sentinel() == null) return,
            else => {
                const From = try c.typeOf(scope, expr);
                if (types.isAssignable(From, To)) {
                    if (@typeInfo(From) == .array) c.borrows = true;
                    return;
                }
                if (types.isOptional(From) and types.isAssignable(types.Logical(types.NonOptional(From)), To)) {
                    return c.fail(expr.pos, "expected {s}, found {s}, which may be null; " ++ unwrap_hint, .{ @typeName(To), @typeName(From) });
                }
                return c.fail(expr.pos, "expected {s}, found {s}", .{ @typeName(To), @typeName(From) });
            },
        }
        return c.fail(expr.pos, "expected {s}", .{@typeName(To)});
    }

    // --- Calls ---------------------------------------------------------------

    /// The Zig function behind a call.
    pub const Target = struct {
        /// The type that declares it, and its name there.
        Container: type,
        name: []const u8,
        receiver: union(enum) { none, data, expr: Expr },
        /// The type each argument is passed as, without the receiver.
        Args: []const type,
        Return: type,
    };

    pub fn resolveCall(c: *Checker, comptime scope: Scope, comptime call: Expr.Call) Error!Target {
        const callee = call.callee.*;
        const Container, const name = switch (callee.kind) {
            .name => |name| blk: {
                const found = scope.lookup(name) orelse {
                    _ = try c.typeOf(scope, callee);
                    unreachable;
                };
                if (found != .decl) return c.fail(callee.pos, "{s} is not a function", .{name});
                break :blk .{ found.decl, name };
            },
            .field => |f| blk: {
                const Base = try c.typeOf(scope, f.base.*);
                switch (@typeInfo(Base)) {
                    .@"struct", .@"union", .@"enum" => if (@hasDecl(Base, f.name)) break :blk .{ Base, f.name },
                    .optional => return c.fail(callee.pos, "cannot call .{s} of {s}, which may be null; " ++ unwrap_hint, .{ f.name, @typeName(Base) }),
                    else => {},
                }
                return c.fail(callee.pos, "no function .{s} in {s}", .{ f.name, @typeName(Base) });
            },
            else => return c.fail(callee.pos, "this is not a function", .{}),
        };
        const F = @TypeOf(@field(Container, name));
        if (@typeInfo(F) != .@"fn") return c.fail(callee.pos, "{s} is not a function", .{name});
        const info = @typeInfo(F).@"fn";

        const is_method = callee.kind == .field;
        const takes_self = info.param_types.len > 0 and
            (info.param_types[0] == Container or info.param_types[0] == *const Container);
        if (is_method and !takes_self) {
            return c.fail(callee.pos, "the first parameter of {s} must be {s} or a const pointer to it", .{ name, @typeName(Container) });
        }
        const on_data = !is_method and takes_self and Container == scope.Data and info.param_types.len == call.args.len + 1;
        const params = info.param_types[@intFromBool(is_method or on_data)..];
        if (params.len != call.args.len) {
            return c.fail(callee.pos, "{s} takes {d} arguments, found {d}", .{ name, params.len, call.args.len });
        }

        var Args: []const type = &.{};
        for (params, call.args) |Param, arg| {
            if (Param) |P| try c.coerce(scope, arg, P);
            Args = Args ++ &[_]type{Param orelse try c.typeOf(scope, arg)};
        }
        const result: Target = .{
            .Container = Container,
            .name = name,
            .receiver = if (is_method) .{ .expr = callee.kind.field.base.* } else if (on_data) .data else .none,
            .Args = Args,
            .Return = void,
        };
        const Return = info.return_type orelse
            @TypeOf(@call(.auto, @field(Container, name), @as(ArgsTuple(result), undefined)));
        c.borrows = true;
        var typed = result;
        typed.Return = Return;
        return typed;
    }
};

const unwrap_hint = "unwrap it with if (x) |value|, orelse or .?";

/// The arguments of a call, with the receiver first.
pub fn ArgsTuple(comptime target: Checker.Target) type {
    const Receiver = @typeInfo(@TypeOf(@field(target.Container, target.name))).@"fn".param_types;
    const first: []const type = if (target.receiver == .none) &.{} else &.{Receiver[0].?};
    return @Tuple(first ++ target.Args);
}

/// The scope when `cond` was false or null.
fn elseScope(comptime scope: Scope, comptime cond: Expr, comptime capture: ?parser.Capture) Scope {
    return if (capture == null) scope.assume(cond, false) else scope;
}

/// The scope after an `if`. When one side always leaves, the other was taken.
pub fn afterBranch(comptime scope: Scope, comptime b: Node.Branch) Scope {
    comptime {
        @setEvalBranchQuota(std.math.maxInt(u32));
        if (b.capture != null) return scope;
        if (leaves(b.then)) return scope.assume(b.cond, false);
        return if (leaves(b.otherwise)) scope.assume(b.cond, true) else scope;
    }
}

fn leaves(nodes: []const Node) bool {
    if (nodes.len == 0) return false;
    return switch (nodes[nodes.len - 1]) {
        .@"break", .@"continue", .fail => true,
        .branch => |b| leaves(b.then) and leaves(b.otherwise),
        else => false,
    };
}

pub fn isDiscard(capture: parser.Capture) bool {
    return std.mem.eql(u8, capture.name, "_");
}

/// The name as written in the SQL, without the colon.
pub fn paramName(comptime expr: Expr) []const u8 {
    return switch (expr.kind) {
        .name => |name| name,
        .field => |f| paramName(f.base.*) ++ "." ++ f.name,
        else => unreachable,
    };
}

// --- For templates that were already checked ---------------------------------

const no_tree: parser.Tree = .{ .root = &.{}, .functions = &.{} };

pub fn TypeOf(comptime scope: Scope, comptime expr: Expr) type {
    comptime {
        @setEvalBranchQuota(std.math.maxInt(u32));
        var c: Checker = .{ .tree = no_tree };
        return c.typeOf(scope, expr) catch unreachable;
    }
}

pub fn targetOf(comptime scope: Scope, comptime call: Expr.Call) Checker.Target {
    comptime {
        @setEvalBranchQuota(std.math.maxInt(u32));
        var c: Checker = .{ .tree = no_tree };
        return c.resolveCall(scope, call) catch unreachable;
    }
}

pub fn bindOf(comptime scope: Scope, comptime expr: Expr) Checker.Bind {
    comptime {
        @setEvalBranchQuota(std.math.maxInt(u32));
        var c: Checker = .{ .tree = no_tree };
        return c.bind(scope, expr) catch unreachable;
    }
}

pub fn declared(comptime scope: Scope, comptime d: Node.Declare) Scope {
    comptime {
        @setEvalBranchQuota(std.math.maxInt(u32));
        var c: Checker = .{ .tree = no_tree };
        return c.declare(scope, d) catch unreachable;
    }
}

pub fn branchScope(
    comptime scope: Scope,
    comptime cond: Expr,
    comptime capture: ?parser.Capture,
    comptime truth: bool,
) Scope {
    comptime {
        @setEvalBranchQuota(std.math.maxInt(u32));
        var c: Checker = .{ .tree = no_tree };
        if (!truth) return elseScope(scope, cond, capture);
        return c.thenScope(scope, cond, capture) catch unreachable;
    }
}

pub fn loopScope(comptime scope: Scope, comptime f: Node.For) Scope {
    comptime {
        @setEvalBranchQuota(std.math.maxInt(u32));
        var c: Checker = .{ .tree = no_tree };
        return c.forScope(scope, f) catch unreachable;
    }
}

pub fn prongScope(comptime scope: Scope, comptime operand: Expr, comptime prong: anytype) Scope {
    comptime {
        @setEvalBranchQuota(std.math.maxInt(u32));
        var c: Checker = .{ .tree = no_tree };
        return c.prongScope(scope, operand, prong) catch unreachable;
    }
}

pub fn includeScope(comptime scope: Scope, comptime function: parser.Function, comptime include: Node.Include) Scope {
    comptime {
        @setEvalBranchQuota(std.math.maxInt(u32));
        var c: Checker = .{ .tree = no_tree };
        return c.includeScope(scope, function, include) catch unreachable;
    }
}
