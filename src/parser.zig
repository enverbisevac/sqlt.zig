//! Compile-time parser for the template language. Actions hold ordinary Zig:
//! they are read with Zig's own tokenizer and follow Zig's operator precedence.

const std = @import("std");
const tokenizer = @import("tokenizer.zig");
const comptimePrint = std.fmt.comptimePrint;
const Tag = std.zig.Token.Tag;

pub const Expr = struct {
    /// Offset in the template source.
    pos: usize,
    kind: Kind,

    pub const Kind = union(enum) {
        null,
        bool: bool,
        int: i128,
        float: f64,
        string: []const u8,
        /// `.name`
        tag: []const u8,
        /// `&.{}`
        empty_list,
        name: []const u8,
        field: Field,
        /// `x.?`
        unwrap: *const Expr,
        index: struct { base: *const Expr, at: *const Expr },
        slice: struct { base: *const Expr, from: *const Expr, to: ?*const Expr },
        call: Call,
        not: *const Expr,
        negate: *const Expr,
        @"try": *const Expr,
        binary: Binary,
        @"if": If,
        @"switch": Switch(Expr),
    };

    pub const Field = struct { base: *const Expr, name: []const u8 };
    pub const Call = struct { callee: *const Expr, args: []const Expr };
    pub const Binary = struct { op: Op, left: *const Expr, right: *const Expr };
    pub const If = struct { cond: *const Expr, capture: ?Capture, then: *const Expr, otherwise: *const Expr };
};

pub const Op = enum {
    @"or",
    @"and",
    eql,
    neq,
    lt,
    lte,
    gt,
    gte,
    @"orelse",
    @"catch",
    add,
    sub,
    concat,
    mul,
    div,
    rem,

    fn of(tag: Tag) ?Op {
        return switch (tag) {
            .keyword_or => .@"or",
            .keyword_and => .@"and",
            .equal_equal => .eql,
            .bang_equal => .neq,
            .angle_bracket_left => .lt,
            .angle_bracket_left_equal => .lte,
            .angle_bracket_right => .gt,
            .angle_bracket_right_equal => .gte,
            .keyword_orelse => .@"orelse",
            .keyword_catch => .@"catch",
            .plus => .add,
            .minus => .sub,
            .plus_plus => .concat,
            .asterisk => .mul,
            .slash => .div,
            .percent => .rem,
            else => null,
        };
    }

    fn precedence(op: Op) u8 {
        return switch (op) {
            .@"or" => 1,
            .@"and" => 2,
            .eql, .neq, .lt, .lte, .gt, .gte => 3,
            .@"orelse", .@"catch" => 4,
            .add, .sub, .concat => 5,
            .mul, .div, .rem => 6,
        };
    }

    pub fn isComparison(op: Op) bool {
        return op.precedence() == 3;
    }

    pub fn compareOperator(op: Op) std.math.CompareOperator {
        return switch (op) {
            .eql => .eq,
            .neq => .neq,
            .lt => .lt,
            .lte => .lte,
            .gt => .gt,
            .gte => .gte,
            else => unreachable,
        };
    }

    pub fn symbol(op: Op) []const u8 {
        return switch (op) {
            .@"or", .@"and", .@"orelse", .@"catch" => @tagName(op),
            .eql => "==",
            .neq => "!=",
            .lt => "<",
            .lte => "<=",
            .gt => ">",
            .gte => ">=",
            .add => "+",
            .sub => "-",
            .concat => "++",
            .mul => "*",
            .div => "/",
            .rem => "%",
        };
    }
};

/// A name between pipes. `_` is no capture at all.
pub const Capture = struct { name: []const u8, pos: usize };

pub fn Switch(comptime Body: type) type {
    return struct {
        operand: *const Expr,
        prongs: []const Prong,

        pub const Prong = struct {
            pos: usize,
            /// Empty for `else`.
            items: []const Item,
            capture: ?Capture,
            body: Body,
        };
    };
}

/// A switch case. `to` is the end of an inclusive range.
pub const Item = struct { from: Expr, to: ?Expr = null };

/// `var x: ?i64`
pub const TypeName = struct { name: []const u8, optional: bool, pos: usize };

pub const Node = union(enum) {
    text: Text,
    /// A `:param`.
    bind: Expr,
    print: Expr,
    declare: Declare,
    assign: Assign,
    branch: Branch,
    @"for": For,
    @"while": While,
    @"switch": Switch([]const Node),
    include: Include,
    @"break",
    @"continue",
    /// `return error.Name`: rendering ends with this error.
    fail: []const u8,

    /// A range of SQL tokens. Whitespace removed by `-` is not part of it.
    pub const Text = struct { first: usize, end: usize };
    pub const Declare = struct { name: []const u8, pos: usize, mutable: bool, Type: ?TypeName, value: Expr };
    pub const Assign = struct { name: []const u8, pos: usize, value: Expr };
    pub const Branch = struct { cond: Expr, capture: ?Capture, then: []const Node, otherwise: []const Node };
    pub const For = struct {
        pos: usize,
        over: []const Over,
        captures: []const ?Capture,
        body: []const Node,
        otherwise: []const Node,
    };
    pub const Over = union(enum) {
        list: Expr,
        range: struct { from: Expr, to: ?Expr },
    };
    pub const While = struct {
        pos: usize,
        cond: Expr,
        capture: ?Capture,
        step: ?Assign,
        body: []const Node,
        otherwise: []const Node,
    };
    pub const Include = struct { name: []const u8, pos: usize, args: []const Expr };
};

/// `{% fn name(params) %}`
pub const Function = struct { name: []const u8, params: []const Capture, body: []const Node };

pub const Tree = struct {
    root: []const Node,
    functions: []const Function,

    pub fn find(tree: Tree, name: []const u8) ?Function {
        for (tree.functions) |function| {
            if (std.mem.eql(u8, function.name, name)) return function;
        }
        return null;
    }
};

pub const Failure = struct { pos: usize, message: []const u8 };

pub const Result = union(enum) { ok: Tree, err: Failure };

/// Parses a template whose SQL was split into `tokens`.
pub fn parse(comptime source: []const u8, comptime tokens: []const tokenizer.Token) Result {
    comptime {
        @setEvalBranchQuota(std.math.maxInt(u32));
        var p: Parser = .{ .source = source, .sql = tokens };
        const list = p.parseList(null, .{}) catch return .{ .err = p.failure };
        return .{ .ok = .{ .root = list.nodes, .functions = p.functions } };
    }
}

const Error = error{Invalid};

const Parser = struct {
    source: []const u8,
    /// The SQL tokens, and the next one to read.
    sql: []const tokenizer.Token,
    at: usize = 0,
    /// Set after `-}}` or `-%}`: the whitespace that follows is dropped.
    trim_next: bool = false,
    functions: []const Function = &.{},
    in_loop: bool = false,
    /// Whether the innermost loop contains a `break`.
    has_break: bool = false,
    failure: Failure = .{ .pos = 0, .message = "" },

    /// The Zig tokens of the current action, and the next one to read.
    zig: []const std.zig.Token = &.{},
    zig_at: usize = 0,
    /// Where the action's Zig code starts in `source`.
    zig_start: usize = 0,
    is_statement: bool = false,
    action_pos: usize = 0,

    const Stop = struct { at_else: bool = false, at_prong: bool = false };
    const Terminator = enum { eof, end, @"else", prong };
    const List = struct { nodes: []const Node, terminator: Terminator };

    fn failAt(p: *Parser, pos: usize, comptime fmt: []const u8, args: anytype) Error {
        p.failure = .{ .pos = pos, .message = comptimePrint(fmt, args) };
        return error.Invalid;
    }

    /// Fails at the next Zig token.
    fn fail(p: *Parser, comptime fmt: []const u8, args: anytype) Error {
        return p.failAt(p.offset(), fmt, args);
    }

    // --- Nodes ---------------------------------------------------------------

    /// Reads nodes up to the `{% end %}` of the block opened at `opened`, or to
    /// the end of the source. An `else` or a prong is left for the caller.
    fn parseList(p: *Parser, opened: ?usize, stop: Stop) Error!List {
        var nodes: []const Node = &.{};
        while (try p.nextAction(&nodes)) {
            if (!p.is_statement) {
                switch (p.peek()) {
                    .keyword_const, .keyword_var, .keyword_for, .keyword_while, .keyword_fn, .keyword_break, .keyword_continue, .keyword_return => return p.fail("{s} is a statement: write it between {{% and %}}", .{p.text()}),
                    else => {},
                }
                const expr = try p.parseExpr();
                try p.expectEof();
                try p.append(&nodes, .{ .print = expr });
                continue;
            }
            const terminator: ?Terminator = if (p.isWord("end") and p.zig[1].tag == .eof)
                .end
            else if (p.isProng())
                .prong
            else if (p.peek() == .keyword_else)
                .@"else"
            else
                null;
            if (terminator) |t| {
                const expected = opened != null and switch (t) {
                    .end => true,
                    .@"else" => stop.at_else,
                    .prong => stop.at_prong,
                    .eof => unreachable,
                };
                if (!expected) return p.fail("unexpected {s}", .{if (t == .prong) "switch prong" else p.text()});
                return .{ .nodes = nodes, .terminator = t };
            }
            if (p.peek() == .keyword_fn) {
                if (opened != null) return p.fail("fn is only allowed at the top level", .{});
                try p.parseFunction();
                continue;
            }
            const node = try p.parseStatement();
            try p.append(&nodes, node);
        }
        if (opened) |start| return p.failAt(start, "block is never closed with {{% end %}}", .{});
        return .{ .nodes = nodes, .terminator = .eof };
    }

    fn append(p: *Parser, nodes: *[]const Node, node: Node) Error!void {
        if (nodes.len > 0) switch (nodes.*[nodes.len - 1]) {
            .@"break", .@"continue", .fail => {
                if (node == .text and p.isBlank(node.text)) return;
                return p.failAt(p.action_pos, "unreachable code after break, continue or return", .{});
            },
            else => {},
        };
        nodes.* = nodes.* ++ &[_]Node{node};
    }

    fn isBlank(p: *Parser, t: Node.Text) bool {
        for (p.sql[t.first..t.end]) |token| if (token.kind != .whitespace) return false;
        return true;
    }

    fn parseStatement(p: *Parser) Error!Node {
        const start = p.offset();
        switch (p.peek()) {
            .keyword_if => {
                p.zig_at += 1;
                return .{ .branch = try p.parseBranch(start) };
            },
            .keyword_for => return .{ .@"for" = try p.parseFor() },
            .keyword_while => return .{ .@"while" = try p.parseWhile() },
            .keyword_switch => return .{ .@"switch" = try p.parseSwitch() },
            .keyword_const, .keyword_var => {
                const mutable = p.peek() == .keyword_var;
                p.zig_at += 1;
                const name = try p.parseNewName();
                const Type: ?TypeName = if (p.skip(.colon)) try p.parseTypeName() else null;
                try p.expect(.equal, "=");
                const value = try p.parseExpr();
                try p.expectEof();
                return .{ .declare = .{ .name = name.name, .pos = name.pos, .mutable = mutable, .Type = Type, .value = value } };
            },
            .keyword_break, .keyword_continue => {
                const is_break = p.peek() == .keyword_break;
                if (!p.in_loop) return p.fail("{s} outside of a loop", .{p.text()});
                p.zig_at += 1;
                try p.expectEof();
                if (is_break) p.has_break = true;
                return if (is_break) .@"break" else .@"continue";
            },
            .keyword_return => {
                p.zig_at += 1;
                if (p.peek() != .keyword_error) return p.fail("only an error can be returned, as in return error.NoRows", .{});
                p.zig_at += 1;
                try p.expect(.period, ".");
                const name = try p.parseName();
                try p.expectEof();
                return .{ .fail = name };
            },
            .identifier => switch (p.zig[p.zig_at + 1].tag) {
                .equal, .plus_equal, .minus_equal, .asterisk_equal, .slash_equal, .percent_equal => {
                    const assign = try p.parseAssign();
                    try p.expectEof();
                    return .{ .assign = assign };
                },
                .l_paren => {
                    const name = p.text();
                    p.zig_at += 2;
                    const args = try p.parseArgs();
                    try p.expectEof();
                    return .{ .include = .{ .name = name, .pos = start, .args = args } };
                },
                else => {},
            },
            else => {},
        }
        return p.fail("expected a statement; to print a value, write {{{{ value }}}}", .{});
    }

    /// Reads from after the `if` through the `{% end %}`.
    fn parseBranch(p: *Parser, opened: usize) Error!Node.Branch {
        const cond = try p.parseParens("if");
        const capture = try p.parseCapture();
        try p.expectEof();
        const then = try p.parseList(opened, .{ .at_else = true });
        return .{
            .cond = cond,
            .capture = capture,
            .then = then.nodes,
            .otherwise = if (then.terminator == .@"else") try p.parseElse(opened, true) else &.{},
        };
    }

    /// Reads from the `else` through the `{% end %}`.
    fn parseElse(p: *Parser, opened: usize, allow_if: bool) Error![]const Node {
        p.zig_at += 1;
        if (allow_if and p.skip(.keyword_if)) {
            // `else if` nests, and shares the `{% end %}` of the outer block.
            const branch = try p.parseBranch(opened);
            return &[_]Node{.{ .branch = branch }};
        }
        try p.expectEof();
        return (try p.parseList(opened, .{})).nodes;
    }

    const Loop = struct { body: []const Node, otherwise: []const Node };

    fn parseLoop(p: *Parser, opened: usize) Error!Loop {
        const outer = .{ p.in_loop, p.has_break };
        p.in_loop = true;
        p.has_break = false;
        const body = try p.parseList(opened, .{ .at_else = true });
        const has_break = p.has_break;
        p.in_loop, p.has_break = outer;
        if (body.terminator != .@"else") return .{ .body = body.nodes, .otherwise = &.{} };
        if (!has_break) return p.fail("without a break, the else of a loop always runs, as in Zig; " ++
            "to handle an empty list, use {{% if (list.len == 0) %}}", .{});
        return .{ .body = body.nodes, .otherwise = try p.parseElse(opened, false) };
    }

    fn parseFor(p: *Parser) Error!Node.For {
        const start = p.offset();
        p.zig_at += 1;
        try p.expect(.l_paren, "( after for");
        var over: []const Node.Over = &.{};
        var bounded = false;
        while (true) {
            const from = try p.parseExpr();
            const item: Node.Over = if (p.skip(.ellipsis2)) blk: {
                const open_end = p.peek() == .comma or p.peek() == .r_paren;
                break :blk .{ .range = .{ .from = from, .to = if (open_end) null else try p.parseExpr() } };
            } else .{ .list = from };
            if (item == .list or item.range.to != null) bounded = true;
            over = over ++ &[_]Node.Over{item};
            if (!p.skip(.comma)) break;
        }
        try p.expect(.r_paren, ")");
        if (!bounded) return p.failAt(start, "unbounded for loop", .{});

        const pipe = p.offset();
        try p.expect(.pipe, "|capture|");
        var captures: []const ?Capture = &.{};
        while (true) {
            const capture = try p.parseCaptureName();
            captures = captures ++ &[_]?Capture{capture};
            if (!p.skip(.comma)) break;
        }
        try p.expect(.pipe, "|");
        try p.expectEof();
        if (captures.len != over.len) {
            return p.failAt(pipe, "for loops over {d} operands but captures {d}", .{ over.len, captures.len });
        }
        const loop = try p.parseLoop(start);
        return .{ .pos = start, .over = over, .captures = captures, .body = loop.body, .otherwise = loop.otherwise };
    }

    fn parseWhile(p: *Parser) Error!Node.While {
        const start = p.offset();
        p.zig_at += 1;
        const cond = try p.parseParens("while");
        const capture = try p.parseCapture();
        var step: ?Node.Assign = null;
        if (p.skip(.colon)) {
            try p.expect(.l_paren, "( after :");
            if (p.peek() != .identifier) return p.fail("expected an assignment", .{});
            step = try p.parseAssign();
            try p.expect(.r_paren, ")");
        }
        try p.expectEof();
        const loop = try p.parseLoop(start);
        return .{
            .pos = start,
            .cond = cond,
            .capture = capture,
            .step = step,
            .body = loop.body,
            .otherwise = loop.otherwise,
        };
    }

    fn parseSwitch(p: *Parser) Error!Switch([]const Node) {
        const start = p.offset();
        p.zig_at += 1;
        const operand = try p.parseParens("switch");
        try p.expectEof();
        var list = try p.parseList(start, .{ .at_prong = true });
        for (list.nodes) |node| {
            if (node != .text or !p.isBlank(node.text)) {
                return p.failAt(start, "only whitespace may come between the switch and its first prong", .{});
            }
        }
        var prongs: []const Switch([]const Node).Prong = &.{};
        while (list.terminator == .prong) {
            const head = try p.parseProngHead();
            try p.expectEof();
            list = try p.parseList(start, .{ .at_prong = true });
            prongs = prongs ++ &[_]Switch([]const Node).Prong{.{
                .pos = head.pos,
                .items = head.items,
                .capture = head.capture,
                .body = list.nodes,
            }};
        }
        return .{ .operand = &operand, .prongs = prongs };
    }

    const ProngHead = struct { pos: usize, items: []const Item, capture: ?Capture };

    /// `.a, .b => |x|`
    fn parseProngHead(p: *Parser) Error!ProngHead {
        const start = p.offset();
        var items: []const Item = &.{};
        // `else` has no items.
        const is_else = p.skip(.keyword_else);
        if (!is_else) while (p.peek() != .equal_angle_bracket_right) {
            const from = try p.parseExpr();
            const to: ?Expr = if (p.skip(.ellipsis3)) try p.parseExpr() else null;
            items = items ++ &[_]Item{.{ .from = from, .to = to }};
            if (!p.skip(.comma)) break;
        };
        if (!is_else and items.len == 0) return p.fail("expected a case before =>", .{});
        try p.expect(.equal_angle_bracket_right, "=>");
        return .{ .pos = start, .items = items, .capture = try p.parseCapture() };
    }

    /// Whether the action has a `=>` outside of any parentheses or braces.
    fn isProng(p: *Parser) bool {
        var depth: usize = 0;
        for (p.zig) |token| switch (token.tag) {
            .l_paren, .l_brace, .l_bracket => depth += 1,
            .r_paren, .r_brace, .r_bracket => depth -|= 1,
            .equal_angle_bracket_right => if (depth == 0) return true,
            else => {},
        };
        return false;
    }

    fn parseFunction(p: *Parser) Error!void {
        const start = p.offset();
        p.zig_at += 1;
        const name = try p.parseNewName();
        if (p.functionNamed(name.name)) return p.failAt(name.pos, "fn {s} is defined twice", .{name.name});
        try p.expect(.l_paren, "(");
        var params: []const Capture = &.{};
        while (p.peek() != .r_paren) {
            const param = try p.parseNewName();
            if (p.peek() == .colon) return p.fail("fn parameters have no type; it follows from each call", .{});
            params = params ++ &[_]Capture{param};
            if (!p.skip(.comma)) break;
        }
        try p.expect(.r_paren, ")");
        try p.expectEof();
        const body = try p.parseList(start, .{});
        p.functions = p.functions ++ &[_]Function{.{ .name = name.name, .params = params, .body = body.nodes }};
    }

    fn functionNamed(p: *Parser, name: []const u8) bool {
        for (p.functions) |function| if (std.mem.eql(u8, function.name, name)) return true;
        return false;
    }

    /// `x = 1` or `x += 1`, which means `x = x + 1`.
    fn parseAssign(p: *Parser) Error!Node.Assign {
        const start = p.offset();
        const name = try p.parseName();
        const op: ?Op = switch (p.peek()) {
            .equal => null,
            .plus_equal => .add,
            .minus_equal => .sub,
            .asterisk_equal => .mul,
            .slash_equal => .div,
            .percent_equal => .rem,
            else => return p.fail("expected an assignment", .{}),
        };
        const op_pos = p.offset();
        p.zig_at += 1;
        const right = try p.parseExpr();
        const left: Expr = .{ .pos = start, .kind = .{ .name = name } };
        return .{ .name = name, .pos = start, .value = if (op) |o| .{
            .pos = op_pos,
            .kind = .{ .binary = .{ .op = o, .left = &left, .right = &right } },
        } else right };
    }

    fn parseTypeName(p: *Parser) Error!TypeName {
        const start = p.offset();
        const optional = p.skip(.question_mark);
        if (p.skip(.l_bracket)) {
            try p.expect(.r_bracket, "]");
            try p.expect(.keyword_const, "const");
            if (!p.isWord("u8")) return p.fail("the only slice type supported here is []const u8", .{});
            p.zig_at += 1;
            return .{ .name = "[]const u8", .optional = optional, .pos = start };
        }
        return .{ .name = try p.parseName(), .optional = optional, .pos = start };
    }

    /// `|name|`, if there is one.
    fn parseCapture(p: *Parser) Error!?Capture {
        if (!p.skip(.pipe)) return null;
        const capture = try p.parseCaptureName();
        try p.expect(.pipe, "|");
        // A discarded capture still makes the condition an optional.
        return capture orelse .{ .name = "_", .pos = p.offset() };
    }

    fn parseCaptureName(p: *Parser) Error!?Capture {
        if (p.peek() == .asterisk) return p.fail("capturing by pointer is not supported", .{});
        if (p.isWord("_")) {
            p.zig_at += 1;
            return null;
        }
        return try p.parseNewName();
    }

    fn parseNewName(p: *Parser) Error!Capture {
        const start = p.offset();
        for ([_][]const u8{ "true", "false", "null", "undefined", "_" }) |reserved| {
            if (p.isWord(reserved)) return p.fail("{s} cannot be used as a name", .{reserved});
        }
        return .{ .name = try p.parseName(), .pos = start };
    }

    fn parseName(p: *Parser) Error![]const u8 {
        if (p.peek() != .identifier) return p.fail("expected a name, found {s}", .{p.text()});
        const raw = p.text();
        p.zig_at += 1;
        return if (raw[0] == '@') p.parseString(raw[1..]) else raw;
    }

    // --- Expressions ---------------------------------------------------------

    fn parseParens(p: *Parser, comptime after: []const u8) Error!Expr {
        try p.expect(.l_paren, "( after " ++ after);
        const expr = try p.parseExpr();
        try p.expect(.r_paren, ")");
        return expr;
    }

    fn parseExpr(p: *Parser) Error!Expr {
        return p.parseBinary(1);
    }

    fn parseBinary(p: *Parser, min: u8) Error!Expr {
        var left = try p.parseUnary();
        while (Op.of(p.peek())) |op| {
            if (op.precedence() < min) break;
            const op_pos = p.offset();
            p.zig_at += 1;
            if (op == .@"catch" and p.peek() == .pipe) return p.fail("catch cannot capture the error here", .{});
            const right = try p.parseBinary(op.precedence() + 1);
            const operand = left;
            left = .{ .pos = op_pos, .kind = .{ .binary = .{ .op = op, .left = &operand, .right = &right } } };
            if (op.isComparison()) if (Op.of(p.peek())) |next| if (next.isComparison()) {
                return p.fail("comparisons cannot be chained", .{});
            };
        }
        switch (p.peek()) {
            .pipe_pipe => return p.fail("use `or`, not ||", .{}),
            .ampersand => return p.fail("use `and`, not &", .{}),
            else => {},
        }
        return left;
    }

    fn parseUnary(p: *Parser) Error!Expr {
        const start = p.offset();
        switch (p.peek()) {
            .bang, .minus, .keyword_try => |tag| {
                p.zig_at += 1;
                const operand = try p.parseUnary();
                return .{ .pos = start, .kind = switch (tag) {
                    .bang => .{ .not = &operand },
                    .keyword_try => .{ .@"try" = &operand },
                    else => switch (operand.kind) {
                        .int => |v| .{ .int = -v },
                        .float => |v| .{ .float = -v },
                        else => .{ .negate = &operand },
                    },
                } };
            },
            else => return p.parsePostfix(try p.parsePrimary()),
        }
    }

    fn parsePostfix(p: *Parser, first: Expr) Error!Expr {
        var expr = first;
        while (true) {
            const base = expr;
            const start = p.offset();
            switch (p.peek()) {
                .period => {
                    p.zig_at += 1;
                    expr = if (p.skip(.question_mark))
                        .{ .pos = start, .kind = .{ .unwrap = &base } }
                    else
                        .{ .pos = start, .kind = .{ .field = .{ .base = &base, .name = try p.parseName() } } };
                },
                .l_bracket => {
                    p.zig_at += 1;
                    const from = try p.parseExpr();
                    if (p.skip(.ellipsis2)) {
                        const to: ?*const Expr = if (p.peek() == .r_bracket) null else blk: {
                            const to = try p.parseExpr();
                            break :blk &to;
                        };
                        expr = .{ .pos = start, .kind = .{ .slice = .{ .base = &base, .from = &from, .to = to } } };
                    } else {
                        expr = .{ .pos = start, .kind = .{ .index = .{ .base = &base, .at = &from } } };
                    }
                    try p.expect(.r_bracket, "]");
                },
                .l_paren => {
                    p.zig_at += 1;
                    const args = try p.parseArgs();
                    expr = .{ .pos = base.pos, .kind = .{ .call = .{ .callee = &base, .args = args } } };
                },
                else => return expr,
            }
        }
    }

    /// Reads arguments through the closing parenthesis.
    fn parseArgs(p: *Parser) Error![]const Expr {
        var args: []const Expr = &.{};
        while (p.peek() != .r_paren) {
            const arg = try p.parseExpr();
            args = args ++ &[_]Expr{arg};
            if (!p.skip(.comma)) break;
        }
        try p.expect(.r_paren, ")");
        return args;
    }

    fn parsePrimary(p: *Parser) Error!Expr {
        const start = p.offset();
        const raw = p.text();
        const tag = p.peek();
        switch (tag) {
            .l_paren => {
                p.zig_at += 1;
                const expr = try p.parseExpr();
                try p.expect(.r_paren, ")");
                return expr;
            },
            .keyword_if => {
                p.zig_at += 1;
                const cond = try p.parseParens("if");
                const capture = try p.parseCapture();
                const then = try p.parseExpr();
                try p.expect(.keyword_else, "else: an if expression needs both branches");
                const otherwise = try p.parseExpr();
                return .{ .pos = start, .kind = .{ .@"if" = .{
                    .cond = &cond,
                    .capture = capture,
                    .then = &then,
                    .otherwise = &otherwise,
                } } };
            },
            .keyword_switch => {
                p.zig_at += 1;
                const operand = try p.parseParens("switch");
                try p.expect(.l_brace, "{");
                var prongs: []const Switch(Expr).Prong = &.{};
                while (p.peek() != .r_brace) {
                    const head = try p.parseProngHead();
                    const body = try p.parseExpr();
                    prongs = prongs ++ &[_]Switch(Expr).Prong{.{
                        .pos = head.pos,
                        .items = head.items,
                        .capture = head.capture,
                        .body = body,
                    }};
                    if (!p.skip(.comma)) break;
                }
                try p.expect(.r_brace, "}");
                return .{ .pos = start, .kind = .{ .@"switch" = .{ .operand = &operand, .prongs = prongs } } };
            },
            .period => {
                p.zig_at += 1;
                return .{ .pos = start, .kind = .{ .tag = try p.parseName() } };
            },
            .ampersand => {
                p.zig_at += 1;
                if (p.skip(.period) and p.skip(.l_brace) and p.skip(.r_brace)) {
                    return .{ .pos = start, .kind = .empty_list };
                }
                return p.failAt(start, "the only literal supported after & is the empty list &.{{}}", .{});
            },
            .identifier => {
                if (std.mem.eql(u8, raw, "undefined")) return p.fail("undefined is not allowed here", .{});
                const name = try p.parseName();
                return .{ .pos = start, .kind = if (std.mem.eql(u8, raw, "null"))
                    .null
                else if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "false"))
                    .{ .bool = raw[0] == 't' }
                else
                    .{ .name = name } };
            },
            .number_literal => {
                p.zig_at += 1;
                return .{ .pos = start, .kind = switch (std.zig.parseNumberLiteral(raw)) {
                    .int => |v| .{ .int = v },
                    .float => .{ .float = std.fmt.parseFloat(f64, raw) catch
                        return p.failAt(start, "invalid number {s}", .{raw}) },
                    else => return p.failAt(start, "invalid number {s}", .{raw}),
                } };
            },
            .char_literal => {
                p.zig_at += 1;
                // Decoded as a string, where a lone " would need an escape.
                const inner = raw[1 .. raw.len - 1];
                const char = if (std.mem.eql(u8, inner, "\"")) inner else try p.parseString("\"" ++ inner ++ "\"");
                if (char.len != 1) return p.failAt(start, "expected one ASCII character, found {s}", .{raw});
                return .{ .pos = start, .kind = .{ .int = char[0] } };
            },
            .string_literal => {
                p.zig_at += 1;
                return .{ .pos = start, .kind = .{ .string = try p.parseString(raw) } };
            },
            .builtin => return p.fail("{s} is not available; call a function of the data struct instead", .{raw}),
            .eof => return p.fail("expected a value", .{}),
            else => return p.fail("expected a value, found {s}", .{raw}),
        }
    }

    /// Decodes a quoted Zig string.
    fn parseString(p: *Parser, raw: []const u8) Error![]const u8 {
        var buf: [raw.len]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        const parsed = std.zig.string_literal.parseWrite(&w, raw) catch unreachable;
        if (parsed != .success) return p.fail("invalid string {s}", .{raw});
        const decoded = buf[0..w.end].*;
        return &decoded;
    }

    // --- Tokens --------------------------------------------------------------

    fn peek(p: *Parser) Tag {
        return p.zig[p.zig_at].tag;
    }

    /// The source of the next Zig token.
    fn text(p: *Parser) []const u8 {
        const loc = p.zig[p.zig_at].loc;
        if (p.peek() == .eof) return "the end";
        return p.source[p.zig_start..][loc.start..loc.end];
    }

    /// Where the next Zig token is in the template source.
    fn offset(p: *Parser) usize {
        return if (p.zig.len == 0) p.action_pos else p.zig_start + p.zig[p.zig_at].loc.start;
    }

    fn isWord(p: *Parser, word: []const u8) bool {
        return p.peek() == .identifier and std.mem.eql(u8, p.text(), word);
    }

    fn skip(p: *Parser, tag: Tag) bool {
        if (p.peek() != tag) return false;
        p.zig_at += 1;
        return true;
    }

    fn expect(p: *Parser, tag: Tag, comptime what: []const u8) Error!void {
        if (!p.skip(tag)) return p.fail("expected {s}, found {s}", .{ what, p.text() });
    }

    fn expectEof(p: *Parser) Error!void {
        if (p.peek() != .eof) return p.fail("unexpected {s}", .{p.text()});
    }

    /// Appends the SQL up to the next action, then opens that action. Returns
    /// false at the end of the source.
    fn nextAction(p: *Parser, nodes: *[]const Node) Error!bool {
        var first = p.at;
        while (p.at < p.sql.len) {
            const token = p.sql[p.at];
            if (p.trim_next and token.kind == .whitespace) first += 1;
            p.trim_next = false;
            switch (token.kind) {
                .param => {
                    try p.appendText(nodes, first, p.at);
                    try p.append(nodes, .{ .bind = paramExpr(p.source, token) });
                },
                .action => {
                    const trims = p.source[token.start + 2 ..].len > 0 and p.source[token.start + 2] == '-';
                    const end = if (trims and p.at > first and p.sql[p.at - 1].kind == .whitespace) p.at - 1 else p.at;
                    p.action_pos = token.start;
                    try p.appendText(nodes, first, end);
                    p.at += 1;
                    if (try p.openAction(token)) return true;
                    first = p.at;
                    continue;
                },
                else => {
                    p.at += 1;
                    continue;
                },
            }
            p.at += 1;
            first = p.at;
        }
        try p.appendText(nodes, first, p.at);
        return false;
    }

    fn appendText(p: *Parser, nodes: *[]const Node, first: usize, end: usize) Error!void {
        if (first < end) try p.append(nodes, .{ .text = .{ .first = first, .end = end } });
    }

    /// Splits an action into Zig tokens. Returns false for a comment.
    fn openAction(p: *Parser, token: tokenizer.Token) Error!bool {
        p.zig = &.{};
        const action = token.text(p.source);
        const end = tokenizer.actionEnd(p.source, token.start) orelse
            return p.failAt(token.start, "action is never closed", .{});
        if (end != token.end) unreachable;
        var start: usize = 2;
        var stop = action.len - 2;
        if (start < stop and action[start] == '-') start += 1;
        if (start < stop and action[stop - 1] == '-') {
            stop -= 1;
            p.trim_next = true;
        }
        if (action[1] == '#') return false;
        p.is_statement = action[1] == '%';
        p.zig_start = token.start + start;
        p.zig_at = 0;
        const code: [:0]const u8 = action[start..stop] ++ [_:0]u8{};
        var scanner: std.zig.Tokenizer = .init(code);
        while (true) {
            const next = scanner.next();
            p.zig = p.zig ++ &[_]std.zig.Token{next};
            if (next.tag == .eof) break;
            if (next.tag == .invalid) {
                p.zig_at = p.zig.len - 1;
                return p.fail("invalid token {s}", .{p.text()});
            }
        }
        if (p.zig.len == 1) return p.failAt(token.start, "empty action", .{});
        return true;
    }
};

/// Reads `:a.b` as the expression `a.b`.
fn paramExpr(comptime source: []const u8, comptime token: tokenizer.Token) Expr {
    var names = std.mem.splitScalar(u8, source[token.start + 1 .. token.end], '.');
    var expr: Expr = .{ .pos = token.start, .kind = .{ .name = names.first() } };
    while (names.next()) |name| {
        const base = expr;
        expr = .{ .pos = token.start, .kind = .{ .field = .{ .base = &base, .name = name } } };
    }
    return expr;
}

const testing = std.testing;

fn parseTest(comptime source: []const u8) Result {
    return parse(source, tokenizer.tokenize(source, .postgres));
}

fn expectFailure(comptime source: []const u8, comptime want: []const u8) !void {
    const result = comptime parseTest(source);
    if (result != .err) return error.ExpectedFailure;
    if (std.mem.find(u8, result.err.message, want) == null) {
        std.debug.print("message: {s}\n", .{result.err.message});
        return error.WrongMessage;
    }
}

/// Writes an expression with every operation in parentheses.
fn show(comptime expr: Expr) []const u8 {
    return switch (expr.kind) {
        .name => |name| name,
        .tag => |name| "." ++ name,
        .int => |v| comptimePrint("{d}", .{v}),
        .not => |e| "!" ++ show(e.*),
        .negate => |e| "-" ++ show(e.*),
        .@"try" => |e| "(try " ++ show(e.*) ++ ")",
        .unwrap => |e| show(e.*) ++ ".?",
        .field => |f| show(f.base.*) ++ "." ++ f.name,
        .index => |i| show(i.base.*) ++ "[" ++ show(i.at.*) ++ "]",
        .call => |c| show(c.callee.*) ++ "()",
        .binary => |b| "(" ++ show(b.left.*) ++ " " ++ b.op.symbol() ++ " " ++ show(b.right.*) ++ ")",
        .@"if" => |i| "(if " ++ show(i.cond.*) ++ " " ++ show(i.then.*) ++ " else " ++ show(i.otherwise.*) ++ ")",
        else => @tagName(expr.kind),
    };
}

test "expressions follow Zig's precedence" {
    inline for (.{
        .{ "a or b and c == d", "(a or (b and (c == d)))" },
        .{ "a orelse b > 1 + 2 * 3", "((a orelse b) > (1 + (2 * 3)))" },
        .{ "a - b - c", "((a - b) - c)" },
        .{ "!a.b.?.c and -1 < -x", "(!a.b.?.c and (-1 < -x))" },
        .{ "try f(a)[0].x catch b", "((try f()[0].x) catch b)" },
        .{ "if (a) b else c + 1", "(if a b else (c + 1))" },
        .{ "(a ++ b) ++ c", "((a ++ b) ++ c)" },
        .{ "x == .@\"a\"", "(x == .a)" },
    }) |case| {
        const nodes = comptime parseTest("{{ " ++ case[0] ++ " }}").ok.root;
        try testing.expectEqualStrings(case[1], comptime show(nodes[0].print));
    }
}

test "text trimming and params" {
    const source = "a  {{- x -}}  b :p.q {# c -#}  d";
    const tokens = comptime tokenizer.tokenize(source, .postgres);
    const nodes = comptime parse(source, tokens).ok.root;
    try testing.expectEqual(6, nodes.len);
    try testing.expectEqual(tokens[0].start, nodes[0].text.first);
    try testing.expectEqual(1, nodes[0].text.end);
    try testing.expectEqualStrings("p.q", comptime show(nodes[3].bind));
    try testing.expectEqualStrings("d", tokens[nodes[5].text.first].text(source));
}

test "else if shares one end" {
    const nodes = comptime parseTest("{% if (a) %}1{% else if (b) |x| %}2{% else %}3{% end %}4").ok.root;
    try testing.expectEqual(2, nodes.len);
    const nested = nodes[0].branch.otherwise;
    try testing.expectEqual(1, nested.len);
    try testing.expectEqualStrings("x", nested[0].branch.capture.?.name);
    try testing.expectEqual(1, nested[0].branch.otherwise.len);
}

test "syntax errors" {
    inline for (.{
        .{ "{% if (a) %}x", "never closed with {% end %}" },
        .{ "{{ a", "action is never closed" },
        .{ "{{ }}", "empty action" },
        .{ "x {% end %}", "unexpected end" },
        .{ "{% if (a) %}{% else %}{% else %}{% end %}", "unexpected else" },
        .{ "{% if a %}{% end %}", "expected ( after if, found a" },
        .{ "{% if (a) %}{% .x => %}{% end %}", "unexpected switch prong" },
        .{ "{% a %}", "expected a statement" },
        .{ "{{ const x = 1 }}", "const is a statement" },
        .{ "{{ a b }}", "unexpected b" },
        .{ "{{ (a }}", "expected ), found the end" },
        .{ "{{ a == b == c }}", "cannot be chained" },
        .{ "{{ a || b }}", "use `or`" },
        .{ "{{ a & b }}", "use `and`" },
        .{ "{{ 12x }}", "invalid number" },
        .{ "{{ @min(a, b) }}", "@min is not available" },
        .{ "{{ if (a) b }}", "needs both branches" },
        .{ "{{ &.{a} }}", "empty list" },
        .{ "{{ a ` }}", "invalid token" },
        .{ "{% break %}", "outside of a loop" },
        .{ "{% for (a) |x| %}{% break %}x{% end %}", "unreachable code" },
        .{ "{% for (a) |x| %}{% else %}{% end %}", "always runs" },
        .{ "{% for (a) |x| %}{% if (b) %}{% break %}{% end %}{% else if (c) %}{% end %}", "unexpected if" },
        .{ "{% for (a) %}{% end %}", "expected |capture|" },
        .{ "{% for (a, 0..) |x| %}{% end %}", "loops over 2 operands but captures 1" },
        .{ "{% for (0..) |x| %}{% end %}", "unbounded" },
        .{ "{% for (a) |*x| %}{% end %}", "by pointer" },
        .{ "{% switch (a) %}x{% .b => %}{% end %}", "only whitespace" },
        .{ "{% switch (a) %}{% => %}{% end %}", "expected a case" },
        .{ "{% fn a() %}{% end %}{% fn a() %}{% end %}", "defined twice" },
        .{ "{% if (a) %}{% fn b() %}{% end %}{% end %}", "top level" },
        .{ "{% fn a(x: i64) %}{% end %}", "have no type" },
        .{ "{% const null = 1 %}", "cannot be used as a name" },
        .{ "{% const x %}", "expected =" },
    }) |case| try expectFailure(case[0], case[1]);
}
