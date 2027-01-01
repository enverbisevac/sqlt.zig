//! Checks the syntax of the SQL that a template can render, at compile time.
//!
//! The template is rendered without data. Where it depends on the data, one
//! outcome is chosen, and later the others. What was chosen is remembered, so
//! that `{% if (ids.len > 0) %}` has the same outcome wherever it is repeated.

const std = @import("std");
const check = @import("check.zig");
const parser = @import("parser.zig");
const scope_mod = @import("scope.zig");
const syntax = @import("syntax.zig");
const tokenizer = @import("tokenizer.zig");
const types = @import("types.zig");
const Dialect = @import("dialect.zig").Dialect;
const Expr = parser.Expr;
const Node = parser.Node;
const Scope = scope_mod.Scope;
const Token = tokenizer.Token;
const comptimePrint = std.fmt.comptimePrint;

/// How many different ways to render a template are tried at most.
const max_paths = 64;
/// After this many rounds, a `while` whose condition is not decided ends.
const max_rounds = 3;
const max_steps = 20_000;

/// Returns the first syntax error in something the template can render.
pub fn findInvalid(
    comptime sql: []const u8,
    comptime tokens: []const Token,
    comptime tree: parser.Tree,
    comptime scope: Scope,
    comptime dialect: Dialect,
) ?parser.Failure {
    comptime {
        @setEvalBranchQuota(std.math.maxInt(u32));
        var builder: Builder = .{ .sql = sql, .tokens = tokens, .tree = tree, .dialect = dialect };
        const ops = builder.nodes(tree.root, scope, 0);

        var seen: []const []const u8 = &.{};
        var scanned: Scanned = .{};
        // Starting from data that is mostly there, then from data that mostly is not.
        for ([_]bool{ true, false }) |filled| {
            var queue: []const []const usize = &.{&.{}};
            var at: usize = 0;
            while (at < queue.len and at < max_paths / 2) : (at += 1) {
                var run: Runner = .{ .script = queue[at], .filled = filled };
                const finished = if (run.exec(ops)) |_| true else |_| false;
                // Each choice made without the script has alternatives to try.
                for (queue[at].len..run.choices.len) |i| for (1..run.choices[i].count) |other| {
                    if (queue.len < max_paths) queue = queue ++ &[_][]const usize{run.taken(i) ++ &[_]usize{other}};
                };
                if (!finished) continue;
                const text = run.render();
                if (for (seen) |other| (if (std.mem.eql(u8, other, text)) break true) else false) continue;
                seen = seen ++ &[_][]const u8{text};
                if (syntax.checkTokens(text, dialect, scanned.tokensOf(run.pieces, dialect))) |failure| return explain(sql, tokens, run, text, failure);
            }
            if (at == queue.len) break; // Nothing is left to try.
        }
        return null;
    }
}

fn explain(
    comptime sql: []const u8,
    comptime tokens: []const Token,
    comptime run: Runner,
    comptime text: []const u8,
    comptime failure: syntax.Failure,
) parser.Failure {
    // Where the offending piece comes from, and the SQL with the actions whose text is unknown.
    var pos: usize = 0;
    var start: usize = 0;
    var shown: []const u8 = "";
    for (run.pieces) |piece| {
        if (piece.text.len == 0) continue;
        const offset = @min(failure.start -| start, piece.text.len - 1);
        if (failure.start >= start) pos = if (piece.is_source) piece.pos + offset else piece.pos;
        start += piece.text.len;
        const action = for (tokens) |token| {
            if (token.kind == .action and token.start <= piece.pos and piece.pos < token.end) break token.text(sql);
        } else "";
        const is_unknown = std.mem.findScalar(u8, piece.text, syntax.hole) != null;
        shown = shown ++ if (is_unknown) action else piece.text;
    }
    const near = text[failure.start..failure.end];
    const place = if (near.len == 0)
        "at the end"
    else if (std.mem.findScalar(u8, near, syntax.hole) != null)
        "here"
    else
        comptimePrint("at \"{s}\"", .{near[0..@min(near.len, 40)]});
    return .{ .pos = pos, .message = comptimePrint(
        "invalid SQL {s}, expected {s}; this can be rendered:\n{s}",
        .{ place, failure.expected, std.mem.trim(u8, shown, " \t\r\n") },
    ) };
}

/// The tokens of each piece of SQL, which most paths have in common.
const Scanned = struct {
    runs: []const Run = &.{},

    const Run = struct { text: []const u8, tokens: []const syntax.Token };

    /// The tokens of all `pieces` together.
    fn tokensOf(s: *Scanned, pieces: []const Runner.Piece, dialect: Dialect) []const syntax.Token {
        var tokens: []const syntax.Token = &.{};
        var start: usize = 0;
        var text: []const u8 = "";
        for (pieces, 1..) |piece, next| {
            text = text ++ piece.text;
            // A token may continue in the next piece.
            if (next < pieces.len and !(endsToken(text) or startsToken(pieces[next].text))) continue;
            tokens = tokens ++ shifted(s.scan(text, dialect), start);
            start += text.len;
            text = "";
        }
        return tokens;
    }

    fn scan(s: *Scanned, text: []const u8, dialect: Dialect) []const syntax.Token {
        for (s.runs) |run| if (std.mem.eql(u8, run.text, text)) return run.tokens;
        const tokens = syntax.tokenize(text, dialect);
        s.runs = s.runs ++ &[_]Run{.{ .text = text, .tokens = tokens }};
        return tokens;
    }

    fn shifted(tokens: []const syntax.Token, offset: usize) []const syntax.Token {
        var moved: [tokens.len]syntax.Token = tokens[0..tokens.len].*;
        for (&moved) |*token| {
            token.start += offset;
            token.end += offset;
        }
        const final = moved;
        return &final;
    }

    fn endsToken(text: []const u8) bool {
        return text.len > 0 and isSeparate(text[text.len - 1]);
    }

    fn startsToken(text: []const u8) bool {
        return text.len > 0 and isSeparate(text[0]);
    }

    fn isSeparate(c: u8) bool {
        return tokenizer.isSpace(c) or c == '(' or c == ')' or c == ',';
    }
};

// --- Instructions --------------------------------------------------------------

/// What needs to be known about the type of an unknown value.
const Shape = union(enum) {
    bool,
    number: Number,
    text,
    /// The tags of an enum or tagged union.
    tags: []const []const u8,
    optional: *const Shape,
    list: *const Shape,
    other,

    const Number = struct { min: ?i128 = null, sample: i128 = 1 };

    /// For a logical type.
    fn of(comptime T: type) Shape {
        if (types.isString(T)) return .text;
        if (types.Element(T)) |Child| if (!types.isOptional(T)) {
            const child = Shape.of(types.Logical(Child));
            return .{ .list = &child };
        };
        return switch (@typeInfo(T)) {
            .bool => .bool,
            .int => .{ .number = .{ .min = std.math.minInt(T) } },
            .float => .{ .number = .{} },
            .@"enum" => |e| if (e.mode == .exhaustive) .{ .tags = e.field_names } else .other,
            .@"union" => |u| if (u.tag_type) |Tag| .{ .tags = @typeInfo(Tag).@"enum".field_names } else .other,
            .optional => |o| blk: {
                const child = Shape.of(types.Logical(o.child));
                break :blk .{ .optional = &child };
            },
            else => .other,
        };
    }
};

const Value = union(enum) {
    null,
    bool: bool,
    int: i128,
    /// May contain holes.
    text: []const u8,
    tag: []const u8,
    list: []const Value,
    unknown: Unknown,

    /// Two values with the same key are equal.
    const Unknown = struct { key: []const u8, shape: Shape };

    fn key(v: Value) []const u8 {
        return switch (v) {
            .null => "null",
            .bool => |b| if (b) "true" else "false",
            .int => |i| comptimePrint("{d}", .{i}),
            .text => |text| comptimePrint("\"{s}\"", .{text}),
            .tag => |tag| "." ++ tag,
            .list => |list| blk: {
                var all: []const u8 = "{";
                for (list) |item| all = all ++ item.key() ++ ",";
                break :blk all ++ "}";
            },
            .unknown => |u| u.key,
        };
    }

    /// Whether two known values are equal, or null if that is not known.
    fn eql(a: Value, b: Value) ?bool {
        if (a == .unknown or b == .unknown) return null;
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .null => true,
            .bool => |v| v == b.bool,
            .int => |v| v == b.int,
            .text => |v| if (isKnown(v) and isKnown(b.text)) std.mem.eql(u8, v, b.text) else null,
            .tag => |v| std.mem.eql(u8, v, b.tag),
            .list, .unknown => null,
        };
    }

    fn isKnown(text: []const u8) bool {
        return std.mem.findScalar(u8, text, syntax.hole) == null;
    }
};

const Code = union(enum) {
    value: Value,
    slot: usize,
    field: struct { base: *const Code, name: []const u8, shape: Shape },
    len: *const Code,
    unwrap: *const Code,
    index: struct { base: *const Code, at: *const Code, shape: Shape },
    /// An unknown value that depends on others in this way.
    derived: struct { name: []const u8, from: []const Code, shape: Shape },
    not: *const Code,
    binary: struct { op: parser.Op, left: *const Code, right: *const Code, shape: Shape },
    branch: struct { cond: *const Code, slot: ?usize, captures: bool, then: *const Code, otherwise: *const Code },
    cases: struct { operand: *const Code, cases: []const Case, bodies: []const Code },
};

/// One value of one prong of a switch.
const Case = struct {
    /// Which of the bodies it leads to.
    body: usize,
    what: union(enum) { tag: []const u8, bool: bool, range: struct { from: i128, to: i128 }, rest },
    /// Where the payload goes, and its shape.
    slot: ?usize = null,
    shape: Shape = .other,
};

const Op = union(enum) {
    /// SQL of the template, or that of a placeholder.
    text: struct { pos: usize, text: []const u8, is_source: bool },
    print: struct { pos: usize, code: Code },
    set: struct { slot: usize, code: Code },
    /// The arguments of a template function, for the slots from `slot` on.
    args: struct { slot: usize, codes: []const Code },
    branch: struct { cond: Code, slot: ?usize, captures: bool, then: []const Op, otherwise: []const Op },
    loop: struct { over: []const Over, body: []const Op, otherwise: []const Op },
    @"while": struct { cond: Code, slot: ?usize, captures: bool, step: []const Op, body: []const Op, otherwise: []const Op },
    cases: struct { operand: Code, cases: []const Case, bodies: []const []const Op },
    @"break",
    @"continue",
    /// Nothing is rendered after all.
    fail,

    const Over = struct {
        slot: ?usize,
        what: union(enum) { list: Code, range: struct { from: Code, to: ?Code } },
    };
};

/// Translates nodes, whose types are then no longer needed.
const Builder = struct {
    sql: []const u8,
    tokens: []const Token,
    tree: parser.Tree,
    dialect: Dialect,

    /// `base` is the slot of the first local of `scope`.
    fn nodes(b: *Builder, comptime list: []const Node, comptime outer: Scope, comptime base: usize) []const Op {
        var scope = outer;
        var ops: []const Op = &.{};
        for (list) |node| {
            const op: Op = switch (node) {
                .text => |text| .{ .text = .{
                    .pos = b.tokens[text.first].start,
                    .text = b.sql[b.tokens[text.first].start..b.tokens[text.end - 1].end],
                    .is_source = true,
                } },
                .bind => |expr| .{ .text = .{
                    .pos = expr.pos,
                    .text = blk: {
                        const placeholder = if (b.dialect.isNumbered()) "$1" else "?";
                        break :blk if (check.bindOf(scope, expr).expands) placeholder ++ ", " ++ placeholder else placeholder;
                    },
                    .is_source = false,
                } },
                .print => |expr| .{ .print = .{ .pos = expr.pos, .code = b.code(expr, scope, base) } },
                .declare => |d| blk: {
                    const v = b.code(d.value, scope, base);
                    const slot = base + scope.locals.len;
                    scope = check.declared(scope, d);
                    break :blk .{ .set = .{ .slot = slot, .code = v } };
                },
                .assign => |a| b.assign(a, scope, base),
                .branch => |branch| blk: {
                    const then = check.branchScope(scope, branch.cond, branch.capture, true);
                    const otherwise = check.branchScope(scope, branch.cond, branch.capture, false);
                    const op: Op = .{ .branch = .{
                        .cond = b.code(branch.cond, scope, base),
                        .slot = slotOf(branch.capture, scope, base),
                        .captures = branch.capture != null,
                        .then = b.nodes(branch.then, then, base),
                        .otherwise = b.nodes(branch.otherwise, otherwise, base),
                    } };
                    scope = check.afterBranch(scope, branch);
                    break :blk op;
                },
                .@"for" => |f| blk: {
                    const inner = check.loopScope(scope, f);
                    var over: []const Op.Over = &.{};
                    var slot = base + scope.locals.len;
                    for (f.over, f.captures) |operand, capture| {
                        over = over ++ &[_]Op.Over{.{
                            .slot = if (capture != null) slot else null,
                            .what = switch (operand) {
                                .list => |expr| .{ .list = b.code(expr, scope, base) },
                                .range => |r| .{ .range = .{
                                    .from = b.code(r.from, scope, base),
                                    .to = if (r.to) |to| b.code(to, scope, base) else null,
                                } },
                            },
                        }};
                        if (capture != null) slot += 1;
                    }
                    break :blk .{ .loop = .{
                        .over = over,
                        .body = b.nodes(f.body, inner, base),
                        .otherwise = b.nodes(f.otherwise, scope, base),
                    } };
                },
                .@"while" => |w| .{ .@"while" = .{
                    .cond = b.code(w.cond, scope, base),
                    .slot = slotOf(w.capture, scope, base),
                    .captures = w.capture != null,
                    .step = if (w.step) |step| &[_]Op{b.assign(step, scope, base)} else &.{},
                    .body = b.nodes(w.body, check.branchScope(scope, w.cond, w.capture, true), base),
                    .otherwise = b.nodes(w.otherwise, check.branchScope(scope, w.cond, w.capture, false), base),
                } },
                .@"switch" => |s| blk: {
                    var bodies: []const []const Op = &.{};
                    for (s.prongs) |prong| {
                        bodies = bodies ++ &[_][]const Op{b.nodes(prong.body, check.prongScope(scope, s.operand.*, prong), base)};
                    }
                    break :blk .{ .cases = .{
                        .operand = b.code(s.operand.*, scope, base),
                        .cases = cases(s, scope, base),
                        .bodies = bodies,
                    } };
                },
                .include => |include| {
                    const function = b.tree.find(include.name).?;
                    const inner = check.includeScope(scope, function, include);
                    // The locals of the caller stay where they are.
                    const inner_base = base + scope.locals.len;
                    var args: []const Code = &.{};
                    for (include.args) |arg| args = args ++ &[_]Code{b.code(arg, scope, base)};
                    ops = ops ++ &[_]Op{.{ .args = .{ .slot = inner_base, .codes = args } }} ++ b.nodes(function.body, inner, inner_base);
                    continue;
                },
                .@"break" => .@"break",
                .@"continue" => .@"continue",
                .fail => .fail,
            };
            ops = ops ++ &[_]Op{op};
        }
        return ops;
    }

    fn assign(b: *Builder, comptime a: Node.Assign, comptime scope: Scope, comptime base: usize) Op {
        return .{ .set = .{ .slot = base + scope.lookup(a.name).?.local, .code = b.code(a.value, scope, base) } };
    }

    /// Where a capture goes.
    fn slotOf(comptime capture: ?parser.Capture, comptime scope: Scope, comptime base: usize) ?usize {
        return if (capture == null or check.isDiscard(capture.?)) null else base + scope.locals.len;
    }

    fn cases(comptime s: anytype, comptime scope: Scope, comptime base: usize) []const Case {
        const T = check.TypeOf(scope, s.operand.*);
        var all: []const Case = &.{};
        for (s.prongs, 0..) |prong, body| {
            if (prong.items.len == 0) all = all ++ &[_]Case{.{ .body = body, .what = .rest }};
            for (prong.items) |item| {
                const from = scope.resolve(item.from);
                const to = if (item.to) |to| scope.resolve(to) else from;
                all = all ++ &[_]Case{.{
                    .body = body,
                    .what = switch (from.kind) {
                        .tag => |tag| .{ .tag = tag },
                        .bool => |v| .{ .bool = v },
                        else => .{ .range = .{ .from = from.kind.int, .to = to.kind.int } },
                    },
                    .slot = slotOf(prong.capture, scope, base),
                    .shape = if (prong.capture != null) .of(types.Logical(@FieldType(T, from.kind.tag))) else .other,
                }};
            }
        }
        return all;
    }

    fn pointer(b: *Builder, comptime expr: Expr, comptime scope: Scope, comptime base: usize) *const Code {
        const c = b.code(expr, scope, base);
        return &c;
    }

    fn code(b: *Builder, comptime unresolved: Expr, comptime scope: Scope, comptime base: usize) Code {
        const expr = scope.resolve(unresolved);
        switch (expr.kind) {
            .null => return .{ .value = .null },
            .bool => |v| return .{ .value = .{ .bool = v } },
            .int => |v| return .{ .value = .{ .int = v } },
            .float => |v| return .{ .value = .{ .unknown = .{ .key = comptimePrint("{d}", .{v}), .shape = .{ .number = .{} } } } },
            .string => |v| return .{ .value = .{ .text = v } },
            .tag => |v| return .{ .value = .{ .tag = v } },
            .empty_list => return .{ .value = .{ .list = &.{} } },
            .name => |name| return switch (scope.lookup(name).?) {
                .local => |i| .{ .slot = base + i },
                .field => .{ .value = .{ .unknown = .{ .key = name, .shape = shapeOf(expr, scope) } } },
                .decl => |C| .{ .value = constant("@" ++ name, @field(C, name)) },
                .arena => .{ .value = .{ .unknown = .{ .key = "@arena", .shape = .other } } },
            },
            .field => |f| {
                const Base = check.TypeOf(scope, f.base.*);
                const from = b.pointer(f.base.*, scope, base);
                if (@typeInfo(Base) != .@"struct") return .{ .len = from };
                return .{ .field = .{ .base = from, .name = f.name, .shape = shapeOf(expr, scope) } };
            },
            .unwrap => |inner| return .{ .unwrap = b.pointer(inner.*, scope, base) },
            .index => |i| return .{ .index = .{
                .base = b.pointer(i.base.*, scope, base),
                .at = b.pointer(i.at.*, scope, base),
                .shape = shapeOf(expr, scope),
            } },
            .slice => |s| return .{ .derived = .{
                .name = "slice",
                .from = &[_]Code{
                    b.code(s.base.*, scope, base),
                    b.code(s.from.*, scope, base),
                    if (s.to) |to| b.code(to.*, scope, base) else .{ .value = .null },
                },
                .shape = shapeOf(expr, scope),
            } },
            .not => |inner| return .{ .not = b.pointer(inner.*, scope, base) },
            .negate => |inner| {
                const zero: Code = .{ .value = .{ .int = 0 } };
                return .{ .binary = .{ .op = .sub, .left = &zero, .right = b.pointer(inner.*, scope, base), .shape = shapeOf(expr, scope) } };
            },
            .@"try" => |inner| return b.call(inner.*, scope, base, shapeOf(expr, scope)),
            .call => return b.call(expr, scope, base, shapeOf(expr, scope)),
            .binary => |x| {
                const shape = shapeOf(expr, scope);
                const left = if (x.op == .@"catch") blk: {
                    const c = b.call(x.left.*, scope, base, shape);
                    break :blk &c;
                } else b.pointer(x.left.*, scope, base);
                return .{ .binary = .{ .op = x.op, .left = left, .right = b.pointer(x.right.*, scope, base), .shape = shape } };
            },
            .@"if" => |i| return .{ .branch = .{
                .cond = b.pointer(i.cond.*, scope, base),
                .slot = slotOf(i.capture, scope, base),
                .captures = i.capture != null,
                .then = b.pointer(i.then.*, check.branchScope(scope, i.cond.*, i.capture, true), base),
                .otherwise = b.pointer(i.otherwise.*, check.branchScope(scope, i.cond.*, i.capture, false), base),
            } },
            .@"switch" => |s| {
                var bodies: []const Code = &.{};
                for (s.prongs) |prong| {
                    bodies = bodies ++ &[_]Code{b.code(prong.body, check.prongScope(scope, s.operand.*, prong), base)};
                }
                return .{ .cases = .{
                    .operand = b.pointer(s.operand.*, scope, base),
                    .cases = cases(s, scope, base),
                    .bodies = bodies,
                } };
            },
        }
    }

    /// Functions are not run: the same arguments give the same unknown result.
    fn call(b: *Builder, comptime expr: Expr, comptime scope: Scope, comptime base: usize, shape: Shape) Code {
        const target = check.targetOf(scope, expr.kind.call);
        var from: []const Code = &.{};
        if (target.receiver == .expr) from = from ++ &[_]Code{b.code(target.receiver.expr, scope, base)};
        for (expr.kind.call.args) |arg| from = from ++ &[_]Code{b.code(arg, scope, base)};
        return .{ .derived = .{ .name = @typeName(target.Container) ++ "." ++ target.name, .from = from, .shape = shape } };
    }

    fn shapeOf(comptime expr: Expr, comptime scope: Scope) Shape {
        return .of(check.TypeOf(scope, expr));
    }

    /// The value of a declaration.
    fn constant(comptime name: []const u8, comptime v: anytype) Value {
        const T = @TypeOf(v);
        if (types.isString(T)) return .{ .text = v };
        switch (@typeInfo(T)) {
            .bool => return .{ .bool = v },
            .int, .comptime_int => return .{ .int = v },
            .@"enum" => |e| if (e.mode == .exhaustive) return .{ .tag = @tagName(v) },
            .optional => return if (v) |inner| constant(name, inner) else .null,
            .null => return .null,
            else => {},
        }
        if (types.Element(T) != null) {
            const items = types.items(&v);
            if (items.len <= 32) {
                var list: []const Value = &.{};
                for (items, 0..) |item, i| list = list ++ &[_]Value{constant(comptimePrint("{s}[{d}]", .{ name, i }), item)};
                return .{ .list = list };
            }
        }
        return .{ .unknown = .{ .key = name, .shape = .of(types.Logical(T)) } };
    }
};

// --- Rendering -----------------------------------------------------------------

/// What was decided about the unknown value with this key.
const Fact = struct {
    key: []const u8,
    value: ?Value = null,
    /// For an optional.
    is_null: ?bool = null,
    min: ?i128 = null,
    max: ?i128 = null,
    not: []const Value = &.{},

    fn excludes(fact: Fact, v: Value) bool {
        for (fact.not) |other| if (v.eql(other) == true) return true;
        return v == .int and ((fact.min != null and v.int < fact.min.?) or (fact.max != null and v.int > fact.max.?));
    }
};

/// Renders once. Only usable at compile time.
const Runner = struct {
    /// What to choose, as far as that is prescribed.
    script: []const usize,
    /// Whether to choose lists with elements, optionals with a value, and so on.
    filled: bool,
    choices: []const Choice = &.{},
    facts: []const Fact = &.{},
    slots: []const Value = &.{},
    pieces: []const Piece = &.{},
    steps: usize = 0,

    const Choice = struct { taken: usize, count: usize };
    const Piece = struct { pos: usize, text: []const u8, is_source: bool };
    const Flow = enum { next, @"break", @"continue" };
    /// The path ends without a statement, or cannot be followed any further.
    const Error = error{Abandoned};

    /// The choices before the one at `i`.
    fn taken(run: *const Runner, i: usize) []const usize {
        var all: []const usize = &.{};
        for (run.choices[0..i]) |choice| all = all ++ &[_]usize{choice.taken};
        return all;
    }

    fn render(run: *const Runner) []const u8 {
        var len: usize = 0;
        for (run.pieces) |piece| len += piece.text.len;
        var all: [len]u8 = undefined;
        var at: usize = 0;
        for (run.pieces) |piece| {
            @memcpy(all[at..][0..piece.text.len], piece.text);
            at += piece.text.len;
        }
        const final = all;
        return &final;
    }

    fn choose(run: *Runner, count: usize) usize {
        if (count == 1) return 0;
        const i = run.choices.len;
        const choice = if (i < run.script.len) run.script[i] else 0;
        run.choices = run.choices ++ &[_]Choice{.{ .taken = choice, .count = count }};
        return choice;
    }

    /// Chooses whether something holds.
    fn chooseBool(run: *Runner, first: bool) bool {
        return (run.choose(2) == 0) == first;
    }

    fn factOf(run: *const Runner, key: []const u8) Fact {
        for (run.facts) |fact| if (std.mem.eql(u8, fact.key, key)) return fact;
        return .{ .key = key };
    }

    fn learn(run: *Runner, fact: Fact) void {
        var facts: []const Fact = &.{fact};
        for (run.facts) |other| if (!std.mem.eql(u8, other.key, fact.key)) {
            facts = facts ++ &[_]Fact{other};
        };
        run.facts = facts;
    }

    fn learnValue(run: *Runner, key: []const u8, v: Value) void {
        var fact = run.factOf(key);
        fact.value = v;
        run.learn(fact);
    }

    fn set(run: *Runner, slot: usize, v: Value) void {
        var slots: []const Value = run.slots[0..@min(slot, run.slots.len)];
        while (slots.len < slot) slots = slots ++ &[_]Value{.null};
        slots = slots ++ &[_]Value{v};
        if (slot + 1 < run.slots.len) slots = slots ++ run.slots[slot + 1 ..];
        run.slots = slots;
    }

    // --- Nodes ---------------------------------------------------------------

    fn exec(run: *Runner, ops: []const Op) Error!Flow {
        for (ops) |op| {
            run.steps += 1;
            if (run.steps > max_steps) return error.Abandoned;
            const flow: Flow = switch (op) {
                .text => |t| blk: {
                    run.pieces = run.pieces ++ &[_]Piece{.{ .pos = t.pos, .text = t.text, .is_source = t.is_source }};
                    break :blk .next;
                },
                .print => |p| blk: {
                    const text = run.print(try run.eval(p.code));
                    run.pieces = run.pieces ++ &[_]Piece{.{ .pos = p.pos, .text = text, .is_source = false }};
                    break :blk .next;
                },
                .set => |s| blk: {
                    run.set(s.slot, try run.eval(s.code));
                    break :blk .next;
                },
                .args => |a| blk: {
                    // All of them first: a capture in one uses the slots of the others.
                    var values: []const Value = &.{};
                    for (a.codes) |code| values = values ++ &[_]Value{try run.eval(code)};
                    for (values, a.slot..) |v, slot| run.set(slot, v);
                    break :blk .next;
                },
                .branch => |b| try run.exec(if (try run.holds(b.cond, b.captures, b.slot)) b.then else b.otherwise),
                .cases => |s| blk: {
                    const body = try run.match(s.operand, s.cases);
                    break :blk try run.exec(s.bodies[body]);
                },
                .loop => |l| try run.loop(l),
                .@"while" => |w| blk: {
                    var rounds: usize = 0;
                    while (true) : (rounds += 1) {
                        const before = run.choices.len;
                        if (!try run.holds(w.cond, w.captures, w.slot)) break;
                        if (rounds >= max_rounds and run.choices.len > before) return error.Abandoned;
                        if (try run.exec(w.body) == .@"break") break :blk .next;
                        _ = try run.exec(w.step);
                    }
                    break :blk try run.exec(w.otherwise);
                },
                .@"break" => .@"break",
                .@"continue" => .@"continue",
                .fail => return error.Abandoned,
            };
            if (flow != .next) return flow;
        }
        return .next;
    }

    /// Evaluates a condition, and stores what it captures.
    fn holds(run: *Runner, cond: Code, captures: bool, slot: ?usize) Error!bool {
        const v = try run.eval(cond);
        if (!captures) return run.truth(v);
        const inner = run.unwrap(v) orelse return false;
        if (slot) |s| run.set(s, inner);
        return true;
    }

    fn loop(run: *Runner, comptime l: @FieldType(Op, "loop")) Error!Flow {
        // Values for the lists, and the first index of the ranges.
        var operands: []const Value = &.{};
        var count: ?usize = null;
        var counts: []const Value = &.{};
        for (l.over) |over| switch (over.what) {
            .list => |code| {
                const list = try run.eval(code);
                operands = operands ++ &[_]Value{list};
                counts = counts ++ &[_]Value{lenOf(list)};
            },
            .range => |r| {
                const from = try run.eval(r.from);
                operands = operands ++ &[_]Value{from};
                if (r.to) |to| counts = counts ++ &[_]Value{arithmetic(.sub, try run.eval(to), from, .{ .number = .{ .min = 0, .sample = 2 } })};
            },
        };
        // A list whose length is known decides for the others.
        for (counts) |c| if (c == .int) {
            if (c.int < 0) return error.Abandoned;
            count = @min(c.int, 64);
        };
        for (counts) |c| {
            if (c == .int) continue;
            const key = c.unknown.key;
            const n = count orelse run.chooseCount(key);
            count = n;
            // Of a longer list only the first elements are rendered.
            if (!run.factOf(key).excludes(.{ .int = n })) run.learnValue(key, .{ .int = n });
        }

        for (0..count.?) |n| {
            for (l.over, operands) |over, operand| if (over.slot) |slot| run.set(slot, switch (over.what) {
                .list => element(operand, n),
                .range => arithmetic(.add, operand, .{ .int = n }, .{ .number = .{ .min = 0 } }),
            });
            if (try run.exec(l.body) == .@"break") return .next;
        }
        return run.exec(l.otherwise);
    }

    fn chooseCount(run: *Runner, key: []const u8) usize {
        const fact = run.factOf(key);
        if (fact.value) |v| return @min(v.int, 64);
        var options: []const usize = &.{};
        for (if (run.filled) [_]usize{ 2, 1, 0, 3 } else [_]usize{ 0, 1, 2, 3 }) |n| {
            if (!fact.excludes(.{ .int = n })) options = options ++ &[_]usize{n};
        }
        return if (options.len == 0) 2 else options[run.choose(options.len)];
    }

    /// Chooses a case; returns the index of its body.
    fn match(run: *Runner, operand: Code, cases: []const Case) Error!usize {
        const v = run.known(try run.eval(operand));
        var options: []const Case = &.{};
        for (cases) |case| {
            const matches: ?bool = switch (case.what) {
                .tag => |tag| v.eql(.{ .tag = tag }),
                .bool => |b| v.eql(.{ .bool = b }),
                .range => |r| if (v == .int) r.from <= v.int and v.int <= r.to else null,
                .rest => if (v == .unknown) null else options.len == 0,
            };
            if (matches == false) continue;
            if (v == .unknown) {
                const fact = run.factOf(v.unknown.key);
                const excluded = switch (case.what) {
                    .tag => |tag| fact.excludes(.{ .tag = tag }),
                    .bool => |b| fact.excludes(.{ .bool = b }),
                    .range => |r| (fact.min != null and r.to < fact.min.?) or (fact.max != null and r.from > fact.max.?) or
                        (r.from == r.to and fact.excludes(.{ .int = r.from })),
                    .rest => !hasRest(v.unknown, fact, cases),
                };
                if (excluded) continue;
            }
            options = options ++ &[_]Case{case};
            if (matches == true) break;
        }
        if (options.len == 0) return error.Abandoned;
        const case = options[run.choose(options.len)];
        if (v == .unknown) {
            var fact = run.factOf(v.unknown.key);
            switch (case.what) {
                .tag => |tag| fact.value = .{ .tag = tag },
                .bool => |b| fact.value = .{ .bool = b },
                .range => |r| if (r.from == r.to) {
                    fact.value = .{ .int = r.from };
                } else {
                    fact.min = @max(r.from, fact.min orelse r.from);
                    fact.max = @min(r.to, fact.max orelse r.to);
                },
                .rest => for (cases) |other| switch (other.what) {
                    .tag => |tag| fact.not = fact.not ++ &[_]Value{.{ .tag = tag }},
                    .bool => |b| fact.not = fact.not ++ &[_]Value{.{ .bool = b }},
                    .range => |r| if (r.from == r.to) {
                        fact.not = fact.not ++ &[_]Value{.{ .int = r.from }};
                    },
                    .rest => {},
                },
            }
            run.learn(fact);
        }
        if (case.slot) |slot| run.set(slot, .{ .unknown = .{
            .key = (try run.eval(operand)).key() ++ "." ++ case.what.tag,
            .shape = case.shape,
        } });
        return case.body;
    }

    /// Whether an unknown value can still be something that no case names.
    fn hasRest(u: Value.Unknown, fact: Fact, cases: []const Case) bool {
        if (u.shape != .tags) return true;
        for (u.shape.tags) |tag| {
            if (fact.excludes(.{ .tag = tag })) continue;
            const named = for (cases) |case| {
                if (case.what == .tag and std.mem.eql(u8, case.what.tag, tag)) break true;
            } else false;
            if (!named) return true;
        }
        return false;
    }

    /// The text that `{{ v }}` produces.
    fn print(run: *Runner, v: Value) []const u8 {
        switch (run.known(v)) {
            .null, .list => return "",
            .bool => |b| return if (b) "true" else "false",
            .int => |i| return comptimePrint("{d}", .{i}),
            .text, .tag => |text| return text,
            .unknown => |u| switch (u.shape) {
                .number => return "1",
                .bool => return if (run.truth(v)) "true" else "false",
                .tags => |tags| {
                    const fact = run.factOf(u.key);
                    // Names that are no keywords all mean the same to the syntax.
                    var options: []const []const u8 = &.{};
                    var has_name = false;
                    for (tags) |tag| {
                        if (fact.excludes(.{ .tag = tag })) continue;
                        const is_name = syntax.isPlainName(tag);
                        if (is_name and has_name) continue;
                        has_name = has_name or is_name;
                        options = options ++ &[_][]const u8{tag};
                    }
                    if (options.len == 0) return "";
                    const tag = options[run.choose(options.len)];
                    run.learnValue(u.key, .{ .tag = tag });
                    return tag;
                },
                // Nothing, if the length was found to be 0.
                else => return if (run.known(lenOf(v)).eql(.{ .int = 0 }) == true) "" else &[_]u8{syntax.hole},
            },
        }
    }

    // --- Expressions ---------------------------------------------------------

    /// The value that was chosen before, if there is one.
    fn known(run: *const Runner, v: Value) Value {
        if (v != .unknown) return v;
        return run.factOf(v.unknown.key).value orelse v;
    }

    fn truth(run: *Runner, v: Value) bool {
        const k = run.known(v);
        if (k == .bool) return k.bool;
        const b = run.chooseBool(run.filled);
        run.learnValue(k.unknown.key, .{ .bool = b });
        return b;
    }

    /// The content of an optional, or null if it has none.
    fn unwrap(run: *Runner, v: Value) ?Value {
        if (v == .null) return null;
        if (v != .unknown or v.unknown.shape != .optional) return v;
        var fact = run.factOf(v.unknown.key);
        if (fact.is_null == null) {
            fact.is_null = !run.chooseBool(run.filled);
            run.learn(fact);
        }
        if (fact.is_null.?) return null;
        return .{ .unknown = .{ .key = v.unknown.key ++ ".?", .shape = v.unknown.shape.optional.* } };
    }

    fn lenOf(v: Value) Value {
        return switch (v) {
            .list => |list| .{ .int = list.len },
            .text => |text| if (Value.isKnown(text)) .{ .int = text.len } else .{ .unknown = .{
                .key = v.key() ++ ".len",
                .shape = .{ .number = .{ .min = 0 } },
            } },
            else => .{
                .unknown = .{
                    .key = v.key() ++ ".len",
                    // Two elements show what is rendered between them.
                    .shape = .{ .number = .{ .min = 0, .sample = if (v == .unknown and v.unknown.shape == .list) 2 else 1 } },
                },
            },
        };
    }

    fn element(v: Value, at: usize) Value {
        if (v == .list) return v.list[at];
        return .{ .unknown = .{ .key = comptimePrint("{s}[{d}]", .{ v.key(), at }), .shape = switch (v.unknown.shape) {
            .list => |child| child.*,
            else => .other,
        } } };
    }

    fn arithmetic(op: parser.Op, a: Value, b: Value, shape: Shape) Value {
        if (a == .int and b == .int) {
            const result: ?i128 = switch (op) {
                .add => a.int + b.int,
                .sub => a.int - b.int,
                .mul => a.int * b.int,
                .div => if (b.int != 0) @divTrunc(a.int, b.int) else null,
                .rem => if (b.int != 0) @rem(a.int, b.int) else null,
                else => null,
            };
            if (result) |v| return .{ .int = v };
        }
        if (b == .int and b.int == 0 and (op == .add or op == .sub)) return a;
        return .{ .unknown = .{ .key = comptimePrint("({s} {s} {s})", .{ a.key(), op.symbol(), b.key() }), .shape = shape } };
    }

    fn eval(run: *Runner, code: Code) Error!Value {
        switch (code) {
            .value => |v| return v,
            .slot => |slot| return run.slots[slot],
            .field => |f| return .{ .unknown = .{ .key = (try run.eval(f.base.*)).key() ++ "." ++ f.name, .shape = f.shape } },
            .len => |base| return run.known(lenOf(run.known(try run.eval(base.*)))),
            .unwrap => |base| return run.unwrap(try run.eval(base.*)) orelse error.Abandoned,
            .index => |i| {
                const base = try run.eval(i.base.*);
                const at = run.known(try run.eval(i.at.*));
                if (base == .list and at == .int) return if (at.int < base.list.len) base.list[at.int] else error.Abandoned;
                return .{ .unknown = .{ .key = comptimePrint("{s}[{s}]", .{ base.key(), at.key() }), .shape = i.shape } };
            },
            .derived => |d| {
                var key: []const u8 = d.name ++ "(";
                for (d.from) |from| key = key ++ (try run.eval(from)).key() ++ ",";
                return .{ .unknown = .{ .key = key ++ ")", .shape = d.shape } };
            },
            .not => |inner| return .{ .bool = !run.truth(try run.eval(inner.*)) },
            .branch => |b| return run.eval(if (try run.holds(b.cond.*, b.captures, b.slot)) b.then.* else b.otherwise.*),
            .cases => |s| return run.eval(s.bodies[try run.match(s.operand.*, s.cases)]),
            .binary => |b| switch (b.op) {
                .@"and", .@"or" => {
                    const left = run.truth(try run.eval(b.left.*));
                    if (left == (b.op == .@"or")) return .{ .bool = left };
                    return .{ .bool = run.truth(try run.eval(b.right.*)) };
                },
                .@"orelse" => return run.unwrap(try run.eval(b.left.*)) orelse run.eval(b.right.*),
                .@"catch" => {
                    const left = try run.eval(b.left.*);
                    // Whether the call fails is a fact like any other.
                    const fails: Value = .{ .unknown = .{ .key = "!" ++ left.key(), .shape = .bool } };
                    if (run.known(fails) != .bool) run.learnValue(fails.key(), .{ .bool = run.chooseBool(false) });
                    return if (run.known(fails).bool) run.eval(b.right.*) else left;
                },
                .concat => {
                    const left = run.print(try run.eval(b.left.*));
                    return .{ .text = left ++ run.print(try run.eval(b.right.*)) };
                },
                .add, .sub, .mul, .div, .rem => {
                    const left = run.known(try run.eval(b.left.*));
                    return arithmetic(b.op, left, run.known(try run.eval(b.right.*)), b.shape);
                },
                .eql, .neq, .lt, .lte, .gt, .gte => {
                    const left = try run.eval(b.left.*);
                    return .{ .bool = try run.compare(b.op.compareOperator(), left, try run.eval(b.right.*)) };
                },
            },
        }
    }

    fn compare(run: *Runner, op: std.math.CompareOperator, left: Value, right: Value) Error!bool {
        const wanted = op == .eq;
        // Null equals only null.
        if (left == .null or right == .null) {
            const other = if (left == .null) right else left;
            return (run.unwrap(other) == null) == wanted;
        }
        const a = run.known(run.unwrap(left) orelse return (run.unwrap(right) == null) == wanted);
        const b = run.known(run.unwrap(right) orelse return !wanted);

        if (a == .int and b == .int) return std.math.compare(a.int, op, b.int);
        if (op == .eq or op == .neq) {
            if (a.eql(b)) |same| return same == wanted;
            if (std.mem.eql(u8, a.key(), b.key())) return wanted;
            if (a == .unknown and b != .unknown) return try run.isEqual(a.unknown, b) == wanted;
            if (b == .unknown and a != .unknown) return try run.isEqual(b.unknown, a) == wanted;
        } else {
            if (a == .unknown and b == .int) return run.isInRange(a.unknown, op, b.int);
            if (b == .unknown and a == .int) return run.isInRange(b.unknown, op.reverse(), a.int);
        }
        // Two unknown values. The opposite comparison has the opposite outcome.
        const base: std.math.CompareOperator = switch (op) {
            .eq, .neq => .eq,
            .lt, .gte => .lt,
            .gt, .lte => .gt,
        };
        const key = comptimePrint("({s} {s} {s})", .{ a.key(), @tagName(base), b.key() });
        const fact = run.truth(.{ .unknown = .{ .key = key, .shape = .bool } });
        return fact == (op == base);
    }

    /// Chooses whether an unknown value is `v`.
    fn isEqual(run: *Runner, u: Value.Unknown, v: Value) Error!bool {
        if (v == .bool) return run.truth(.{ .unknown = u }) == v.bool;
        var fact = run.factOf(u.key);
        if (u.shape == .number) {
            fact.min = fact.min orelse u.shape.number.min;
        }
        if (fact.excludes(v)) return false;
        const sample = switch (u.shape) {
            .number => |n| v == .int and v.int == if (run.filled) n.sample else 0,
            .tags => |tags| blk: {
                // The last tag left is the value.
                var left: []const []const u8 = &.{};
                for (tags) |tag| if (!fact.excludes(.{ .tag = tag })) {
                    left = left ++ &[_][]const u8{tag};
                };
                if (left.len == 1) return true;
                break :blk std.mem.eql(u8, left[0], v.tag);
            },
            else => false,
        };
        const same = if (v == .int and fact.min != null and fact.max != null and fact.min.? == fact.max.?)
            true
        else
            run.chooseBool(sample);
        if (same) fact.value = v else fact.not = fact.not ++ &[_]Value{v};
        run.learn(fact);
        return same;
    }

    /// Chooses whether `u op limit` for an unknown number.
    fn isInRange(run: *Runner, u: Value.Unknown, op: std.math.CompareOperator, limit: i128) bool {
        if (u.shape != .number) return run.chooseBool(run.filled);
        var fact = run.factOf(u.key);
        const min: ?i128 = fact.min orelse u.shape.number.min;
        // Write it as `u > bound` or its opposite.
        const bound = if (op == .gt or op == .lte) limit else limit - 1;
        const wanted = op == .gt or op == .gte;
        const above = if (min != null and min.? > bound)
            true
        else if (fact.max != null and fact.max.? <= bound)
            false
        else
            run.chooseBool((if (run.filled) u.shape.number.sample else 0) > bound);
        if (above) fact.min = @max(min orelse bound + 1, bound + 1) else {
            fact.min = min;
            fact.max = @min(fact.max orelse bound, bound);
            if (min != null and min.? == fact.max.?) fact.value = .{ .int = min.? };
        }
        run.learn(fact);
        return above == wanted;
    }
};
