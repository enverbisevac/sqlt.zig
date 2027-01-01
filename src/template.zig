const std = @import("std");
const check_mod = @import("check.zig");
const eval = @import("eval.zig");
const explore = @import("explore.zig");
const options_mod = @import("options.zig");
const parser = @import("parser.zig");
const position = @import("position.zig");
const scope_mod = @import("scope.zig");
const tokenizer = @import("tokenizer.zig");
const types = @import("types.zig");
const value = @import("value.zig");
const Dialect = @import("dialect.zig").Dialect;
const Logger = @import("Logger.zig");
const Allocator = std.mem.Allocator;
const Expr = parser.Expr;
const Node = parser.Node;
const Scope = scope_mod.Scope;
const Token = tokenizer.Token;
const Value = value.Value;
const comptimePrint = std.fmt.comptimePrint;

pub const Options = struct {
    dialect: Dialect = .sqlite,
    /// A struct whose public functions and constants the template may use, in
    /// addition to those of the data struct.
    functions: type = struct {},
    /// Receives run-time events unless overridden per call.
    logger: ?Logger = null,
    /// Check the syntax of the SQL that the template can render. Takes longer to
    /// compile; see "SQL syntax" in the README for what is covered.
    validate_sql: bool = false,
};

/// SQL with placeholders, and the arguments to bind to them in order.
pub const Statement = struct {
    sql: []const u8,
    args: []const Value,
};

/// A `Statement` that owns its memory. Text and blob arguments still borrow
/// from the data it was rendered from.
pub const Query = struct {
    sql: []const u8,
    args: []const Value,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(query: Query) void {
        query.arena.deinit();
    }
};

/// Compiles `sql` for the data struct `T`. Any misuse is a compile error.
pub fn parse(comptime T: type, comptime sql: []const u8, comptime options: Options) Template(T, sql, options) {
    return .{};
}

/// Explains what is wrong with a template, or returns null if `parse` accepts
/// it. Useful for testing that a template is rejected.
pub fn check(comptime T: type, comptime sql: []const u8, comptime options: Options) ?[]const u8 {
    return switch (comptime compile(T, sql, options)) {
        .ok => null,
        .err => |message| message,
    };
}

/// The type of a compiled template. It has no state, so a template can be
/// shared freely between threads.
pub fn Template(comptime T: type, comptime sql: []const u8, comptime options: Options) type {
    const plan = switch (compile(T, sql, options)) {
        .ok => |ok| ok,
        .err => |message| @compileError("sqlt: " ++ message),
    };
    return struct {
        pub const Data = T;
        pub const dialect = options.dialect;
        const Self = @This();

        /// Renders the template. Free the result with `deinit`.
        pub fn process(self: Self, gpa: Allocator, data: T) !Query {
            return self.processWithLogger(gpa, data, options.logger);
        }

        /// Like `process`, sending events to `logger` instead of the configured one.
        pub fn processWithLogger(_: Self, gpa: Allocator, data: T, logger: ?Logger) !Query {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            errdefer arena.deinit();
            const statement = try render(arena.allocator(), &data, logger);
            return .{ .sql = statement.sql, .args = statement.args, .arena = arena };
        }

        /// Like `process`, leaving all memory to `arena`.
        pub fn processLeaky(_: Self, arena: Allocator, data: T) !Statement {
            return render(arena, &data, options.logger);
        }

        fn render(arena: Allocator, data: *const T, logger: ?Logger) !Statement {
            const statement = renderQuiet(arena, data, logger) catch |err| {
                if (logger) |l| l.emit(.{ .failure = err });
                return err;
            };
            if (logger) |l| l.emit(.{ .query = .{ .sql = statement.sql, .args = statement.args.len } });
            return statement;
        }

        /// Enough for most queries not to grow while rendering.
        fn sizeHint(data: *const T) struct { args: usize, sql: usize } {
            var args: usize = plan.param_count;
            if (plan.static_sql != null) return .{ .args = args, .sql = 0 };
            var placeholders: usize = 0;
            inline for (plan.expansions) |field| placeholders += types.items(&@field(data.*, field)).len;
            args += placeholders;
            const separator = 2;
            const width = separator + if (options.dialect.isNumbered()) Dialect.placeholderLen(args) else 1;
            // Identifiers are usually short, and replace an action that is not.
            return .{ .args = args, .sql = sql.len + 32 + placeholders * width };
        }

        fn renderQuiet(arena: Allocator, data: *const T, logger: ?Logger) !Statement {
            const scope = comptime rootScope(T, options);
            const size = sizeHint(data);
            var out: Output(plan, options.dialect) = .{
                .arena = arena,
                .logger = logger,
                // The larger one first: an arena then usually fits both in one block.
                .sql = if (size.sql > 0) try .initCapacity(arena, size.sql) else .init(arena),
                .args = try .initCapacity(arena, size.args),
            };
            // `data` ends with this call, but the arguments may point into it.
            const kept = if (plan.borrows) blk: {
                const copy = try arena.create(T);
                copy.* = data.*;
                break :blk copy;
            } else data;
            const env: eval.Env(scope, @TypeOf(.{})) = .{ .arena = &out.arena, .data = kept, .locals = .{} };
            _ = try out.nodes(plan.tree.root, scope, env);
            return .{ .sql = plan.static_sql orelse out.sql.written(), .args = out.args.items };
        }
    };
}

// --- Compile time ------------------------------------------------------------

const Plan = struct {
    Data: type,
    source: []const u8,
    tokens: []const Token,
    tree: parser.Tree,
    /// How many `:params` the source contains.
    param_count: usize,
    /// The list fields bound by a `:param`, once per occurrence.
    expansions: []const []const u8,
    /// The final SQL, when it is the same for all data.
    static_sql: ?[]const u8,
    /// Whether an argument may point into the data struct itself.
    borrows: bool,
};

const Compiled = union(enum) { ok: Plan, err: []const u8 };

fn rootScope(comptime T: type, comptime options: Options) Scope {
    return .{ .Data = T, .functions = options.functions };
}

fn compile(comptime T: type, comptime sql: []const u8, comptime options: Options) Compiled {
    comptime {
        @setEvalBranchQuota(std.math.maxInt(u32));
        switch (@typeInfo(T)) {
            .@"struct" => |s| if (s.is_tuple) return .{ .err = @typeName(T) ++ " is a tuple, expected a struct" },
            else => return .{ .err = @typeName(T) ++ " is not a struct" },
        }
        if (options_mod.problem(T)) |message| return .{ .err = message };

        const tokens = tokenizer.tokenize(sql, options.dialect);
        if (position.findActionInLiteral(sql, tokens)) |violation| return misplaced(sql, violation);
        const tree = switch (parser.parse(sql, tokens)) {
            .ok => |ok| ok,
            .err => |failure| return fail(sql, failure),
        };
        // Also rejects undefined and recursive functions, which the next check follows.
        var checker: check_mod.Checker = .{ .tree = tree };
        checker.walk(rootScope(T, options), tree.root) catch return fail(sql, checker.failure);
        if (position.findMisplaced(sql, tokens, tree)) |violation| return misplaced(sql, violation);
        if (options.validate_sql) {
            if (explore.findInvalid(sql, tokens, tree, rootScope(T, options), options.dialect)) |failure| return fail(sql, failure);
        }

        var param_count: usize = 0;
        var expansions: []const []const u8 = &.{};
        for (tokens) |token| {
            if (token.kind != .param) continue;
            param_count += 1;
            const name = sql[token.start + 1 .. token.end];
            if (!@hasField(T, name) or types.Element(@FieldType(T, name)) == null) continue;
            if (!options_mod.of(T, name).array) expansions = expansions ++ &[_][]const u8{name};
        }
        var plan: Plan = .{
            .Data = T,
            .source = sql,
            .tokens = tokens,
            .tree = tree,
            .param_count = param_count,
            .expansions = expansions,
            .static_sql = null,
            .borrows = checker.borrows,
        };
        plan.static_sql = staticSql(plan, rootScope(T, options), options.dialect);
        return .{ .ok = plan };
    }
}

fn fail(comptime sql: []const u8, comptime failure: parser.Failure) Compiled {
    const loc = std.zig.findLineColumn(sql, failure.pos);
    return .{ .err = comptimePrint("template:{d}:{d}: {s}", .{ loc.line + 1, loc.column + 1, failure.message }) };
}

fn misplaced(comptime sql: []const u8, comptime violation: position.Violation) Compiled {
    return fail(sql, .{ .pos = violation.pos, .message = switch (violation.kind) {
        .action_in_literal => "action inside a SQL literal, quoted identifier or comment; " ++
            "use :param for values and {# #} for comments about template code",
        .action_as_value => "action in a value position, use :param instead",
        .param_not_as_value => "param is not in a value position",
        .comment_unterminated => "the - after this comment removes the newline that ends it",
        .too_complex => "template has too much nesting or too many paths to check",
    } });
}

fn staticSql(comptime plan: Plan, comptime scope: Scope, comptime dialect: Dialect) ?[]const u8 {
    var sql: []const u8 = "";
    var index: usize = 0;
    for (plan.tree.root) |node| switch (node) {
        .text => |text| sql = sql ++ textOf(plan, text),
        .bind => |expr| {
            if (check_mod.bindOf(scope, expr).expands) return null;
            index += 1;
            sql = sql ++ if (dialect.isNumbered()) comptimePrint("${d}", .{index}) else "?";
        },
        else => return null,
    };
    return sql;
}

fn textOf(comptime plan: Plan, comptime text: Node.Text) []const u8 {
    return plan.source[plan.tokens[text.first].start..plan.tokens[text.end - 1].end];
}

// --- Run time ----------------------------------------------------------------

/// How a list of nodes was left.
const Flow = enum { next, @"break", @"continue" };

fn itemsOf(comptime T: type, v: types.Repr(T)) []const types.Element(T).? {
    if (comptime types.isOptional(T)) {
        return itemsOf(types.Logical(types.NonOptional(T)), types.unwrap(T, v) orelse return &.{});
    }
    return v;
}

/// A tuple with the values of `locals`.
fn Reprs(comptime locals: []const scope_mod.Local) type {
    comptime {
        var Types: [locals.len]type = undefined;
        for (locals, &Types) |local, *T| T.* = types.Repr(local.Type);
        const Final = Types;
        return @Tuple(&Final);
    }
}

fn Output(comptime plan: Plan, comptime dialect: Dialect) type {
    return struct {
        arena: Allocator,
        logger: ?Logger,
        sql: std.Io.Writer.Allocating,
        args: std.ArrayList(Value),

        const Self = @This();

        fn nodes(out: *Self, comptime list: []const Node, comptime scope: Scope, env: anytype) !Flow {
            inline for (list, 0..) |node, i| switch (node) {
                .text => |text| try out.write(comptime textOf(plan, text)),
                .bind => |expr| try out.bind(scope, env, expr),
                .print => |expr| try eval.print(&out.sql.writer, try env.eval(expr)),
                .declare => |d| {
                    // The name is visible to the rest of this block.
                    const inner = comptime check_mod.declared(scope, d);
                    const T = inner.locals[inner.locals.len - 1].Type;
                    var v: types.Repr(T) = if (T == void) {} else try env.store(T, d.value);
                    return out.nodes(list[i + 1 ..], inner, env.with(inner, .{if (d.mutable) &v else v}));
                },
                .assign => |a| try assign(scope, env, a),
                .branch => |b| {
                    const flow = flow: {
                        if (b.capture) |capture| {
                            const T = check_mod.TypeOf(scope, b.cond);
                            if (types.unwrap(T, try env.eval(b.cond))) |v| break :flow try out.captured(b.then, scope, env, b.cond, capture, v);
                        } else if (try env.eval(b.cond)) {
                            const then = comptime check_mod.branchScope(scope, b.cond, null, true);
                            break :flow try out.nodes(b.then, then, env.in(then));
                        }
                        const otherwise = comptime check_mod.branchScope(scope, b.cond, b.capture, false);
                        break :flow try out.nodes(b.otherwise, otherwise, env.in(otherwise));
                    };
                    if (flow != .next) return flow;
                    const after = comptime check_mod.afterBranch(scope, b);
                    if (after.filled.len != scope.filled.len) return out.nodes(list[i + 1 ..], after, env.in(after));
                },
                .@"for" => |f| {
                    const flow = try out.loop(f, scope, env);
                    if (flow != .next) return flow;
                },
                .@"while" => |w| {
                    const flow = flow: {
                        while (true) {
                            const flow = if (w.capture) |capture| blk: {
                                const T = check_mod.TypeOf(scope, w.cond);
                                const v = types.unwrap(T, try env.eval(w.cond)) orelse break;
                                break :blk try out.captured(w.body, scope, env, w.cond, capture, v);
                            } else blk: {
                                if (!try env.eval(w.cond)) break;
                                const inner = comptime check_mod.branchScope(scope, w.cond, null, true);
                                break :blk try out.nodes(w.body, inner, env.in(inner));
                            };
                            if (flow == .@"break") break :flow .next;
                            if (w.step) |step| try assign(scope, env, step);
                        }
                        const otherwise = comptime check_mod.branchScope(scope, w.cond, w.capture, false);
                        break :flow try out.nodes(w.otherwise, otherwise, env.in(otherwise));
                    };
                    if (flow != .next) return flow;
                },
                .@"switch" => |s| {
                    const operand = try env.eval(s.operand.*);
                    const flow = flow: {
                        inline for (s.prongs) |prong| {
                            const inner = comptime check_mod.prongScope(scope, s.operand.*, prong);
                            if (prong.items.len == 0) break :flow try out.nodes(prong.body, inner, env.in(inner));
                            inline for (prong.items) |item| if (env.matches(operand, item)) {
                                break :flow try out.nodes(prong.body, inner, env.inProng(inner, operand, prong, item));
                            };
                        }
                        unreachable; // The cases are exhaustive.
                    };
                    if (flow != .next) return flow;
                },
                .include => |include| {
                    const function = comptime plan.tree.find(include.name).?;
                    const inner = comptime check_mod.includeScope(scope, function, include);
                    var args: Reprs(inner.locals) = undefined;
                    inline for (include.args, inner.locals, &args) |arg, local, *v| {
                        if (local.Type != void) v.* = try env.eval(arg);
                    }
                    const inner_env: eval.Env(inner, @TypeOf(args)) = .{ .arena = &out.arena, .data = env.data, .locals = args };
                    _ = try out.nodes(function.body, inner, inner_env);
                },
                .@"break" => return .@"break",
                .@"continue" => return .@"continue",
                .fail => |name| return @field(anyerror, name),
            };
            return .next;
        }

        /// Renders `body` with the content of the optional `cond`.
        fn captured(
            out: *Self,
            comptime body: []const Node,
            comptime scope: Scope,
            env: anytype,
            comptime cond: Expr,
            comptime capture: parser.Capture,
            v: anytype,
        ) !Flow {
            const inner = comptime check_mod.branchScope(scope, cond, capture, true);
            return out.nodes(body, inner, if (comptime check_mod.isDiscard(capture)) env.in(inner) else env.with(inner, .{v}));
        }

        fn assign(comptime scope: Scope, env: anytype, comptime a: Node.Assign) !void {
            const i = comptime scope.lookup(a.name).?.local;
            env.locals[i].* = try env.store(scope.locals[i].Type, a.value);
        }

        fn loop(out: *Self, comptime f: Node.For, comptime scope: Scope, env: anytype) !Flow {
            const inner = comptime check_mod.loopScope(scope, f);
            // A slice for every list, the first index for every range.
            const Operands = comptime blk: {
                var Types: [f.over.len]type = undefined;
                for (f.over, &Types) |over, *T| T.* = switch (over) {
                    .list => |list| []const types.Element(check_mod.TypeOf(scope, list)).?,
                    .range => usize,
                };
                const Final = Types;
                break :blk @Tuple(&Final);
            };
            var operands: Operands = undefined;
            var bound: ?usize = null;
            inline for (f.over, &operands) |over, *operand| {
                const len = switch (over) {
                    .list => |list| blk: {
                        operand.* = try env.eval(list);
                        break :blk operand.len;
                    },
                    .range => |r| blk: {
                        operand.* = try env.as(usize, r.from);
                        const to = try env.as(usize, r.to orelse continue);
                        break :blk try std.math.sub(usize, to, operand.*);
                    },
                };
                if (bound != null and bound.? != len) return error.LengthMismatch;
                bound = len;
            }

            for (0..bound.?) |n| {
                var captures: Reprs(inner.locals[scope.locals.len..]) = undefined;
                comptime var at = 0;
                inline for (f.over, f.captures, operands) |over, capture, operand| if (capture != null) {
                    captures[at] = if (over == .list) types.load(&operand[n]) else try std.math.add(usize, operand, n);
                    at += 1;
                };
                if (try out.nodes(f.body, inner, env.with(inner, captures)) == .@"break") return .next;
            }
            return out.nodes(f.otherwise, scope, env);
        }

        fn write(out: *Self, text: []const u8) error{OutOfMemory}!void {
            if (plan.static_sql != null) return;
            out.sql.writer.writeAll(text) catch return error.OutOfMemory;
        }

        fn bind(out: *Self, comptime scope: Scope, env: anytype, comptime expr: Expr) !void {
            const T = check_mod.TypeOf(scope, expr);
            const name = comptime check_mod.paramName(expr);
            const v = try env.eval(expr);
            const first = out.args.items.len + 1;
            if (comptime !check_mod.bindOf(scope, expr).expands) {
                try out.args.append(out.arena, try .from(out.arena, types.give(T, T, v)));
                if (plan.static_sql == null) {
                    const w = &out.sql.writer;
                    const buf = w.writableSliceGreedy(Dialect.placeholderLen(first)) catch return error.OutOfMemory;
                    w.advance(dialect.putPlaceholder(buf, first));
                }
                out.logParam(name, if (types.Element(T) != null) .array else .scalar, first, 1);
                return;
            }

            const list = itemsOf(T, v);
            if (list.len == 0) {
                try out.write("NULL");
                out.logParam(name, .empty_list, first, 0);
                return;
            }
            const args = try out.args.addManyAsSlice(out.arena, list.len);
            for (args, list) |*arg, item| arg.* = try .from(out.arena, item);

            const separator = ", ";
            const last = first + list.len - 1;
            const w = &out.sql.writer;
            const buf = w.writableSliceGreedy(list.len * (separator.len + Dialect.placeholderLen(last))) catch
                return error.OutOfMemory;
            var len = dialect.putPlaceholder(buf, first);
            for (first + 1..last + 1) |index| {
                buf[len..][0..separator.len].* = separator.*;
                len += separator.len;
                len += dialect.putPlaceholder(buf[len..], index);
            }
            w.advance(len);
            out.logParam(name, .list, first, list.len);
        }

        fn logParam(
            out: *Self,
            name: []const u8,
            kind: @FieldType(Logger.ParamEvent, "kind"),
            first: usize,
            count: usize,
        ) void {
            if (out.logger) |l| l.emit(.{ .param = .{ .name = name, .kind = kind, .first = first, .count = count } });
        }
    };
}
