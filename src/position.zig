//! Enforces the separation that keeps templates injection-safe: `{{ value }}`
//! may only produce identifiers and clauses, `:params` may only stand for values.
//!
//! The SQL is read left to right by a small state machine that knows what may
//! come next. At a branch every path is followed, so an action or param must be
//! well placed whichever way the conditions turn out.

const std = @import("std");
const parser = @import("parser.zig");
const tokenizer = @import("tokenizer.zig");
const Expr = parser.Expr;
const Node = parser.Node;
const Token = tokenizer.Token;

pub const Violation = struct {
    kind: Kind,
    pos: usize,

    pub const Kind = enum {
        /// Any action inside a string, quoted identifier or comment.
        action_in_literal,
        /// A printed value where a SQL value is expected.
        action_as_value,
        /// A param where an identifier or keyword is expected.
        param_not_as_value,
        /// Trimming joined a `-- comment` with what follows it.
        comment_unterminated,
        /// More nesting or more distinct paths than we are willing to follow.
        too_complex,
    };
};

/// Returns the first action inside a string, quoted identifier or comment.
/// Everything else relies on such actions not existing.
pub fn findActionInLiteral(sql: []const u8, tokens: []const Token) ?Violation {
    for (tokens) |token| switch (token.kind) {
        .string, .quoted_identifier, .comment => for (token.start..token.end) |pos| {
            if (tokenizer.opensAction(sql, pos)) return .{ .kind = .action_in_literal, .pos = pos };
        },
        else => {},
    };
    return null;
}

/// Returns the first misplaced action or param.
pub fn findMisplaced(
    comptime sql: []const u8,
    comptime tokens: []const Token,
    comptime tree: parser.Tree,
) ?Violation {
    comptime {
        @setEvalBranchQuota(std.math.maxInt(u32));
        var walker: Walker = .{ .sql = sql, .tokens = tokens, .tree = tree };
        _ = walker.walk(tree.root, &.{.{}}) catch return walker.violation;
        return null;
    }
}

fn literalBool(expr: Expr) ?bool {
    return if (expr.kind == .bool) expr.kind.bool else null;
}

const max_depth = 64;
const max_states = 64;

const Walker = struct {
    sql: []const u8,
    tokens: []const Token,
    tree: parser.Tree,
    /// The states in which the innermost loop is left or continued.
    breaks: []const State = &.{},
    continues: []const State = &.{},
    /// The loop indexes and variables in scope whose value may be tracked.
    tracked: []const Tracked = &.{},
    violation: Violation = undefined,

    /// `id` is where it was declared.
    const Tracked = struct { name: []const u8, id: usize };

    const Error = error{Violation};

    fn fail(w: *Walker, kind: Violation.Kind, pos: usize) Error {
        w.violation = .{ .kind = kind, .pos = pos };
        return error.Violation;
    }

    /// Follows `nodes` from each of `states`; returns the states it can end in.
    /// There are none when it always leaves through a break or continue.
    fn walk(w: *Walker, nodes: []const Node, from: []const State) Error![]const State {
        const outer = w.tracked;
        const states = try w.walkNodes(nodes, from);
        w.tracked = outer;
        return w.forget(states);
    }

    fn walkNodes(w: *Walker, nodes: []const Node, from: []const State) Error![]const State {
        var states = from;
        for (nodes) |node| switch (node) {
            .text => |text| states = try w.walkText(text, states),
            .bind => |expr| {
                for (states) |state| if (!state.allowsParam()) return w.fail(.param_not_as_value, expr.pos);
                states = try w.stepAll(states, .param, "", expr.pos);
            },
            .print => |expr| {
                for (states) |state| if (state.want == .value) return w.fail(.action_as_value, expr.pos);
                states = try w.stepAll(states, .action, "", expr.pos);
            },
            .declare => |d| if (d.mutable) {
                w.tracked = w.tracked ++ &[_]Tracked{.{ .name = d.name, .id = d.pos }};
                states = try w.learn(states, d.pos, literalBool(d.value), d.pos);
            },
            .assign => |a| if (w.idOf(a.name)) |id| {
                states = try w.learn(states, id, literalBool(a.value), a.pos);
            },
            .branch => |b| {
                var then: []const State = &.{};
                var otherwise: []const State = &.{};
                for (states) |state| {
                    const known: ?bool = if (b.capture == null) w.evaluate(b.cond, state) else null;
                    if (known != false) then = then ++ &[_]State{state};
                    if (known != true) otherwise = otherwise ++ &[_]State{state};
                }
                states = try w.merge(try w.walk(b.then, then), try w.walk(b.otherwise, otherwise), b.cond.pos);
            },
            .@"for" => |f| {
                const index: ?Tracked = for (f.over, f.captures) |over, capture| {
                    if (capture == null or over != .range) continue;
                    const start = over.range.from.kind;
                    if (start == .int and start.int == 0) break .{ .name = capture.?.name, .id = capture.?.pos };
                } else null;
                states = try w.walkLoop(f.body, f.otherwise, states, index, null, f.pos);
            },
            .@"while" => |l| states = try w.walkLoop(l.body, l.otherwise, states, null, l.step, l.pos),
            .@"switch" => |s| {
                var all: []const State = &.{};
                for (s.prongs) |prong| all = try w.merge(all, try w.walk(prong.body, states), prong.pos);
                states = all;
            },
            .include => |include| {
                // A function does not see the locals of its caller.
                const outer = w.tracked;
                var hidden: []const Tracked = &.{};
                for (outer) |t| hidden = hidden ++ &[_]Tracked{.{ .name = "", .id = t.id }};
                w.tracked = hidden;
                states = try w.walk(w.tree.find(include.name).?.body, states);
                w.tracked = outer;
            },
            .@"break" => {
                w.breaks = try w.merge(w.breaks, states, 0);
                return &.{};
            },
            .@"continue" => {
                w.continues = try w.merge(w.continues, states, 0);
                return &.{};
            },
            .fail => return &.{},
        };
        return states;
    }

    /// Any number of iterations: repeats until no new state turns up.
    fn walkLoop(
        w: *Walker,
        body: []const Node,
        otherwise: []const Node,
        from: []const State,
        index: ?Tracked,
        step: ?Node.Assign,
        pos: usize,
    ) Error![]const State {
        const outer = .{ w.breaks, w.continues, w.tracked };
        w.breaks = &.{};
        w.continues = &.{};
        var states = from;
        if (index) |i| {
            w.tracked = w.tracked ++ &[_]Tracked{i};
            states = try w.learn(states, i.id, false, pos);
        }
        while (true) {
            var next = try w.merge(try w.walk(body, states), try w.forget(w.continues), pos);
            if (index) |i| next = try w.learn(next, i.id, true, pos);
            if (step) |s| if (w.idOf(s.name)) |id| {
                next = try w.learn(next, id, literalBool(s.value), s.pos);
            };
            const all = try w.merge(states, next, pos);
            if (all.len == states.len) break;
            states = all;
        }
        const breaks = w.breaks;
        w.breaks, w.continues, w.tracked = outer;
        return w.merge(try w.walk(otherwise, try w.forget(states)), try w.forget(breaks), pos);
    }

    fn idOf(w: *Walker, name: []const u8) ?usize {
        for (w.tracked) |t| if (std.mem.eql(u8, t.name, name)) return t.id;
        return null;
    }

    /// Records whether the value declared at `id` is true, or not 0.
    fn learn(w: *Walker, states: []const State, id: usize, set: ?bool, pos: usize) Error![]const State {
        var next: []const State = &.{};
        for (states) |state| {
            var s = state;
            s.facts = &.{};
            for (state.facts) |fact| if (fact.id != id) {
                s.facts = s.facts ++ &[_]Fact{fact};
            };
            if (set) |v| s.facts = s.facts ++ &[_]Fact{.{ .id = id, .set = v }};
            next = try w.add(next, s, pos);
        }
        return next;
    }

    /// Drops what is known about names that are no longer in scope.
    fn forget(w: *Walker, states: []const State) Error![]const State {
        var next: []const State = &.{};
        for (states) |state| {
            var s = state;
            s.facts = &.{};
            for (state.facts) |fact| for (w.tracked) |t| if (t.id == fact.id) {
                s.facts = s.facts ++ &[_]Fact{fact};
            };
            next = try w.add(next, s, 0);
        }
        return next;
    }

    /// What `cond` must be in `state`, or null if it can be either.
    fn evaluate(w: *Walker, cond: Expr, state: State) ?bool {
        switch (cond.kind) {
            .bool => |v| return v,
            .not => |inner| return !(w.evaluate(inner.*, state) orelse return null),
            .name => |name| return state.factOf(w.idOf(name) orelse return null),
            .binary => |b| {
                if (b.op == .@"and" or b.op == .@"or") {
                    const decisive = b.op == .@"or";
                    const left = w.evaluate(b.left.*, state);
                    const right = w.evaluate(b.right.*, state);
                    if (left == decisive or right == decisive) return decisive;
                    return if (left == null or right == null) null else !decisive;
                }
                if (!b.op.isComparison()) return null;
                // `i > 0` or `0 < i`
                const flip = b.left.kind == .int;
                const name = if (flip) b.right.* else b.left.*;
                const literal = if (flip) b.left.* else b.right.*;
                if (name.kind != .name or literal.kind != .int) return null;
                const set = state.factOf(w.idOf(name.kind.name) orelse return null) orelse return null;
                const op = if (flip) b.op.compareOperator().reverse() else b.op.compareOperator();
                const v = literal.kind.int;
                if (!set) return std.math.compare(0, op, v);
                // Later in the loop the index is at least 1.
                return switch (op) {
                    .gt, .neq => if (v <= 0) true else null,
                    .gte => if (v <= 1) true else null,
                    .lte, .eq => if (v <= 0) false else null,
                    .lt => if (v <= 1) false else null,
                };
            },
            else => return null,
        }
    }

    fn walkText(w: *Walker, text: Node.Text, from: []const State) Error![]const State {
        var states = from;
        for (w.tokens[text.first..text.end], text.first..) |token, i| {
            if (token.kind == .whitespace) continue;
            if (token.kind == .comment) {
                // The newline ending a line comment is the token after it.
                if (w.sql[token.start] != '/' and i + 1 == text.end and token.end < w.sql.len) {
                    return w.fail(.comment_unterminated, token.start);
                }
                continue;
            }
            states = try w.stepAll(states, token.kind, token.text(w.sql), token.start);
        }
        return states;
    }

    fn stepAll(w: *Walker, states: []const State, kind: Token.Kind, text: []const u8, pos: usize) Error![]const State {
        var next: []const State = &.{};
        for (states) |state| {
            var s = state;
            s.step(kind, text);
            if (s.depth > max_depth) return w.fail(.too_complex, pos);
            next = try w.add(next, s, pos);
        }
        return next;
    }

    fn add(w: *Walker, states: []const State, state: State, pos: usize) Error![]const State {
        for (states) |other| if (state.eql(other)) return states;
        if (states.len == max_states) return w.fail(.too_complex, pos);
        return states ++ &[_]State{state};
    }

    fn merge(w: *Walker, a: []const State, b: []const State, pos: usize) Error![]const State {
        var all = a;
        for (b) |state| all = try w.add(all, state, pos);
        return all;
    }
};

/// What the next token may be.
const Want = enum {
    /// An identifier or keyword.
    name,
    /// A value, so an action would be an injection.
    value,
    /// An expression that commonly starts with a column: `WHERE <here> = 1`.
    either,
    /// An operand just ended; an operator or keyword follows.
    done,
};

/// What the last token was, as far as it changes the meaning of the next one.
const Prev = enum {
    other,
    /// An opening parenthesis or bracket.
    open,
    comma,
    dot,
    /// An identifier, or a keyword that is also a function name.
    word,
    /// AS, `::` or REFERENCES: a name follows, perhaps with a column list.
    as,
    /// The name after `as`.
    alias,
    /// A printed value after an operand: a direction, a join or an operator.
    fragment,
    /// USING or CONFLICT: a parenthesis opens a column list.
    columns,
    in,
    values,
    is,
    is_distinct,
    /// FETCH or SIMILAR: the word after the next one precedes a value.
    fetch,
};

/// The innermost parenthesis, bracket or CASE, or the statement itself.
const Frame = struct {
    kind: enum { query, group, columns, values, case } = .query,
    /// What may follow a comma.
    base: Want = .name,
    /// Whether `name (` opens a column list instead of a call.
    columns: bool = false,
    /// Whether `, (` opens another row of VALUES.
    rows: bool = false,
    /// Whether the next AND belongs to a BETWEEN.
    between: bool = false,

    /// Starts a clause whose items are names or expressions.
    fn clause(frame: *Frame, columns: bool) void {
        frame.* = .{ .kind = frame.kind, .columns = columns };
    }
};

const Word = enum {
    SELECT,
    WITH,
    VALUES,
    NOT, // The only ones that keep their meaning after AS.
    AND,
    OR,
    XOR,
    IS,
    IN,
    BETWEEN,
    LIKE,
    ILIKE,
    RLIKE,
    REGEXP,
    GLOB,
    MATCH,
    SIMILAR,
    TO,
    ESCAPE,
    DISTINCT,
    ALL,
    FROM,
    FOR,
    JOIN,
    ON,
    WHERE,
    PREWHERE,
    HAVING,
    QUALIFY,
    BY,
    RETURNING,
    USING,
    LIMIT,
    OFFSET,
    FETCH,
    FIRST,
    NEXT,
    UNION,
    INTERSECT,
    EXCEPT,
    AS,
    REFERENCES,
    CASE,
    WHEN,
    THEN,
    ELSE,
    END,
    INTO,
    TABLE,
    INDEX,
    UPDATE,
    SET,
    CONFLICT,
    INTERVAL,
    ZONE,
    DIV,
    MOD,

    fn parse(text: []const u8) ?Word {
        for (std.enums.values(Word)) |word| {
            if (std.ascii.eqlIgnoreCase(@tagName(word), text)) return word;
        }
        return null;
    }
};

/// That a tracked variable is true, or a tracked index not 0.
const Fact = struct { id: usize, set: bool };

const State = struct {
    want: Want = .name,
    prev: Prev = .other,
    top: Frame = .{},
    /// The enclosing frames.
    below: ?*const Link = null,
    depth: usize = 0,
    facts: []const Fact = &.{},

    const Link = struct { frame: Frame, below: ?*const Link };

    fn eql(a: State, b: State) bool {
        if (a.want != b.want or a.prev != b.prev or a.depth != b.depth or !std.meta.eql(a.top, b.top)) return false;
        if (a.facts.len != b.facts.len) return false;
        for (a.facts) |fact| if (b.factOf(fact.id) != fact.set) return false;
        var x = a.below;
        var y = b.below;
        while (x != y) {
            if (!std.meta.eql(x.?.frame, y.?.frame)) return false;
            x = x.?.below;
            y = y.?.below;
        }
        return true;
    }

    fn factOf(s: State, id: usize) ?bool {
        for (s.facts) |fact| if (fact.id == id) return fact.set;
        return null;
    }

    fn push(s: *State, frame: Frame) void {
        const link: Link = .{ .frame = s.top, .below = s.below };
        s.below = &link;
        s.depth += 1;
        s.top = frame;
        s.expect(frame.base, .open);
    }

    fn pop(s: *State) void {
        const link = s.below orelse return;
        s.top = link.frame;
        s.below = link.below;
        s.depth -= 1;
    }

    fn expect(s: *State, want: Want, prev: Prev) void {
        s.want = want;
        s.prev = prev;
    }

    fn allowsParam(s: State) bool {
        return s.want == .value or s.want == .either or s.prev == .fragment;
    }

    /// An identifier, or an action standing for one.
    fn name(s: *State) void {
        s.expect(.done, if (s.prev == .as) .alias else .word);
    }

    fn step(s: *State, kind: Token.Kind, text: []const u8) void {
        switch (kind) {
            .whitespace, .comment => {},
            .quoted_identifier => s.name(),
            .action => if (s.want == .done) s.expect(.done, .fragment) else s.name(),
            .param, .string, .number => s.expect(.done, .other),
            .word => s.stepWord(text),
            .operator => {
                // `SELECT *`, `t.*`, `COUNT(*)`: an operand, not a multiplication.
                const star = std.mem.eql(u8, text, "*") and s.want != .done;
                s.expect(if (star) .done else .value, .other);
            },
            .punctuation => switch (text[0]) {
                '(' => s.open(),
                ')' => s.close(),
                ',' => s.expect(s.top.base, .comma),
                '.' => s.expect(.name, if (s.prev == .alias) .as else .dot),
                ';' => s.* = .{ .facts = s.facts },
                else => s.expect(.name, .as), // `::` and the type after it
            },
            .unknown => switch (text[0]) {
                '[' => s.push(.{ .kind = .values, .base = .value }),
                ']' => s.close(),
                ':' => s.expect(.value, .other),
                else => {},
            },
        }
    }

    fn open(s: *State) void {
        const values: Frame = .{ .kind = .values, .base = .value };
        const columns: Frame = .{ .kind = .columns, .columns = true };
        s.push(switch (s.prev) {
            .in, .values => values,
            .alias, .columns => columns,
            .word, .fragment => if (s.top.columns) columns else values,
            else => if (s.prev == .comma and s.top.rows)
                values
            else
                // A grouping or a tuple: its items are what it stands for.
                .{ .kind = .group, .base = if (s.want == .done) .name else s.want },
        });
    }

    fn close(s: *State) void {
        while (s.top.kind == .case) s.pop();
        s.pop();
        s.expect(.done, .other);
    }

    fn stepWord(s: *State, text: []const u8) void {
        if (s.prev == .dot) return s.name();
        const word = Word.parse(text) orelse return s.name();
        if (s.prev == .as and @backingInt(word) > @backingInt(Word.NOT)) return s.name();
        const top = &s.top;
        switch (word) {
            .SELECT => {
                top.* = .{};
                s.expect(.name, .other);
            },
            .WITH => {
                // Elsewhere it is part of a clause: `timestamp with time zone`.
                if (s.want == .done) return s.name();
                top.* = .{ .columns = true };
                s.expect(.name, .other);
            },
            .VALUES => {
                // MySQL's VALUES(col) function.
                if (s.want == .value and s.prev != .open) return s.name();
                top.* = .{ .rows = true };
                s.expect(.name, .values);
            },
            .INTO, .TABLE, .INDEX => {
                top.clause(true);
                s.expect(.name, .other);
            },
            .UPDATE, .SET, .JOIN, .RETURNING => {
                top.clause(false);
                s.expect(.name, .other);
            },
            .FROM => if (s.prev == .is_distinct) {
                s.expect(.value, .other);
            } else if (top.kind == .values) {
                s.expect(.either, .other); // EXTRACT(day FROM x)
            } else {
                top.clause(false);
                s.expect(.name, .other);
            },
            .FOR => if (top.kind == .values) s.expect(.value, .other) else s.name(),
            .BY => {
                top.base = .name;
                s.expect(.name, .other);
            },
            .UNION, .INTERSECT, .EXCEPT => {
                top.rows = false;
                s.expect(.name, .other);
            },
            .AS, .REFERENCES => s.expect(.name, .as),
            .USING, .CONFLICT => {
                top.rows = false;
                s.expect(.name, .columns);
            },
            .ON => if (top.columns) {
                s.expect(.name, .other); // CREATE INDEX i ON t
            } else {
                top.clause(false);
                s.expect(.either, .other);
            },
            .WHERE, .PREWHERE, .HAVING, .QUALIFY => {
                top.clause(false);
                s.expect(.either, .other);
            },
            .CASE => {
                s.push(.{ .kind = .case, .base = .either });
                s.prev = .other;
            },
            .END => {
                if (top.kind == .case) s.pop();
                s.expect(.done, .other);
            },
            .WHEN, .OR, .XOR => {
                top.between = false;
                s.expect(.either, .other);
            },
            .AND => {
                s.expect(if (top.between) .value else .either, .other);
                top.between = false;
            },
            .BETWEEN => {
                top.between = true;
                s.expect(.value, .other);
            },
            .IS => s.expect(.either, .is),
            .NOT => s.expect(.either, if (s.prev == .is) .is else .other),
            .DISTINCT => s.expect(.name, if (s.prev == .is) .is_distinct else .other),
            .ALL => if (s.want == .value) s.name() else s.expect(.name, .other),
            .IN => s.expect(.value, .in),
            .LIKE, .ILIKE, .RLIKE, .REGEXP, .GLOB, .ESCAPE, .THEN, .ELSE => s.expect(.value, .other),
            .MATCH, .INTERVAL, .DIV, .MOD => s.expect(.value, .word),
            .LIMIT, .OFFSET => {
                top.clause(false);
                top.base = .value;
                s.expect(.value, .other);
            },
            .FETCH, .SIMILAR => s.expect(.done, .fetch),
            .FIRST, .NEXT, .TO => if (s.prev == .fetch) s.expect(.value, .other) else s.name(),
            .ZONE => s.expect(.either, .other), // AT TIME ZONE
        }
    }
};

const testing = std.testing;

fn violationOf(comptime sql: []const u8) ?Violation.Kind {
    comptime {
        const tokens = tokenizer.tokenize(sql, .postgres);
        if (findActionInLiteral(sql, tokens)) |v| return v.kind;
        return if (findMisplaced(sql, tokens, parser.parse(sql, tokens).ok)) |v| v.kind else null;
    }
}

fn expectAll(want: ?Violation.Kind, comptime cases: []const []const u8) !void {
    inline for (cases) |sql| {
        errdefer std.debug.print("case: {s}\n", .{sql});
        try testing.expectEqual(want, comptime violationOf(sql));
    }
}

test "actions are allowed as identifiers and clauses" {
    try expectAll(null, &.{
        "SELECT * FROM {{ schema }}.users",
        "SELECT {{ columns }} FROM users",
        "SELECT a, {{ columns }} FROM users",
        "SELECT *{% if (x) %}, {{ extra }}{% end %} FROM users u {{ join }}",
        "SELECT * FROM users ORDER BY {{ sort_column }} {{ dir }}, {{ other }}",
        "SELECT * FROM {{ schema }}.{{ table }}",
        "SELECT * FROM t WHERE {{ col }} = :x AND ({{ col }} > 1 OR {{ col }} IS NULL)",
        "SELECT * FROM t WHERE a BETWEEN 1 AND 2 AND {{ col }} = 1",
        "SELECT CASE WHEN {{ col }} = :x THEN 1 END, {{ col }} FROM t",
        "SELECT a FROM t GROUP BY ({{ a }}, {{ b }})",
        "SELECT EXTRACT(day FROM {{ col }}), CAST(a AS {{ type }}), a::{{ type }} FROM t",
        "SELECT f({% if (x) %}1{% else %}2{% end %}) FROM t",
        "INSERT INTO users ({{ cols }}) VALUES (:vals)",
        "INSERT INTO {{ schema }}.users (id, {{ cols }}) VALUES (:vals) ON CONFLICT ({{ key }}) DO UPDATE SET {{ col }} = :x, {{ col }} = :y",
        "UPDATE t SET a = :a, {{ col }} = :b",
        "CREATE TABLE {{ table }} ({{ defs }}, c VARCHAR({{ n }}), PRIMARY KEY ({{ key }}))",
        "CREATE INDEX idx_name ON users ({{ cols }})",
        "WITH t ({{ cols }}) AS (SELECT 1) SELECT * FROM t JOIN u USING ({{ key }})",
        "SELECT * FROM (VALUES (:a)) AS t ({{ cols }})",
        "SELECT * FROM {% if (use_archive) %}archive{% else %}users{% end %} WHERE id = :id",
        "SELECT * FROM users WHERE id = :id ORDER BY {% if (by_name) %}name{% else %}created_at{% end %}",
        "SELECT {% for (cols, 0..) |c, i| %}{% if (i > 0) %}, {% end %}{{ c }}{% end %} FROM t",
    });
}

test "actions are rejected as values" {
    try expectAll(.action_as_value, &.{
        "SELECT * FROM users WHERE id = {{ id }}",
        "SELECT * FROM users WHERE name LIKE {{ pattern }}",
        "INSERT INTO users (name) VALUES ({{ name }})",
        "INSERT INTO users (name) VALUES (:a), ({{ name }})",
        "INSERT INTO users (name) VALUES (1) RETURNING f({{ x }})",
        "SELECT * FROM users LIMIT {{ limit }}",
        "SELECT * FROM users LIMIT 10, {{ limit }}",
        "SELECT * FROM users OFFSET {{ offset }}",
        "SELECT * FROM users FETCH FIRST {{ n }} ROWS ONLY",
        "SELECT * FROM users WHERE id IN ({{ ids }})",
        "SELECT * FROM users WHERE id IN (1, 2, {{ y }})",
        "UPDATE users SET name = :name, age = {{ age }}",
        "SELECT status, COUNT(*) FROM users GROUP BY status HAVING COUNT(*) > {{ min_count }}",
        "SELECT * FROM t WHERE id = ((/* group */ {{ id }}))",
        "SELECT * FROM t WHERE id = 1 +/* :ignored */ {{ id }}",
        "SELECT * FROM t WHERE (a, b) > (:a, {{ b }})",
        "SELECT * FROM users WHERE id BETWEEN 1 AND {{ max }}",
        "SELECT * FROM users WHERE id BETWEEN (1+2) AND {{ max }}",
        "SELECT * FROM users WHERE id BETWEEN CASE WHEN a AND b THEN 1 END AND {{ max }}",
        "SELECT * FROM users WHERE name = 'a' || {{ suffix }}",
        "SELECT * FROM users WHERE age = 18 - {{ bonus }}",
        "SELECT a * {{ x }} FROM t",
        "SELECT * FROM users WHERE name ~ {{ pattern }}",
        "SELECT * FROM users WHERE x = COALESCE(name, {{ fallback }})",
        "SELECT * FROM users WHERE id = ANY({{ ids }})",
        "SELECT * FROM users WHERE id <> ALL({{ ids }})",
        "SELECT CASE WHEN a THEN {{ x }} END FROM t",
        "SELECT CASE WHEN a THEN 1 ELSE {{ x }} END FROM t",
        "SELECT ARRAY[:a, {{ x }}] FROM t",
        "SELECT * FROM t WHERE a IS DISTINCT FROM {{ x }}",
        "SELECT LEFT(a, {{ n }}) FROM t",
        // Only one of the paths is bad.
        "SELECT * FROM users WHERE 1=1 {% if (name) %}AND name = {{ name }}{% end %}",
        "SELECT * FROM users WHERE {% if (a) %}s = :s{% else %}id = {{ id }}{% end %}",
        "SELECT * FROM users WHERE a = {% if (a) %}{{ b }}{% else %}1{% end %}",
        "SELECT * FROM users WHERE a {% if (a) %}={% end %} {{ b }}",
        "SELECT * FROM users WHERE a {% for (a) |x| %}{{ x }} = {% end %} 1",
        "{% fn x(y) %}{{ y }}{% end %}SELECT * FROM users WHERE a = {% x(a) %}",
    });
}

test "params are allowed as values" {
    try expectAll(null, &.{
        "SELECT * FROM t WHERE id = ((/* group */ :id))",
        "SELECT * FROM t WHERE id = 1 +/* :ignored */ :id",
        "SELECT * FROM users WHERE id = :id AND name LIKE :name ESCAPE :e",
        "SELECT * FROM users WHERE :id = id OR :a < b AND NOT :flag",
        "SELECT * FROM users u JOIN t ON :id = t.id WHERE :flag",
        "INSERT INTO users (name, age) VALUES (:name, :age)",
        "INSERT INTO users (name, age) VALUES (:name, :age), (now(), :age), (:name, f(:age))",
        "INSERT INTO users (a) VALUES (1) ON CONFLICT (a) WHERE b = :b DO UPDATE SET a = :a RETURNING f(:a)",
        "INSERT INTO t (a) VALUES (:a) ON DUPLICATE KEY UPDATE a = VALUES(a), b = :b",
        "SELECT * FROM users LIMIT :offset, :limit",
        "SELECT * FROM users OFFSET :a ROWS FETCH NEXT :b ROWS ONLY",
        "SELECT * FROM users WHERE id IN (:ids) AND (a, b) IN ((:a, :b), (:c, :d))",
        "SELECT * FROM users WHERE (a, b) > (:a, :b) AND (:a, :b) > (c, d)",
        "SELECT {{ columns }} FROM {{ schema }}.users WHERE id = :id",
        "UPDATE users SET (a, b) = (:a, :b), c = :c WHERE id = :id",
        "SELECT status, COUNT(*) FROM users GROUP BY status HAVING COUNT(*) > :min_count",
        "SELECT * FROM users WHERE id BETWEEN :min AND :max AND :a = b",
        "SELECT * FROM users WHERE name = 'a' || :suffix OR a * :b > 1 OR t.a % :c = 0",
        "SELECT * FROM users WHERE id = ANY(:ids) OR id <> ALL(:ids)",
        "SELECT * FROM users WHERE x = COALESCE(name, LOWER(:fallback), :b)",
        "SELECT CASE :x WHEN :a THEN :b WHEN a > :c THEN 2 ELSE :d END AS r, f(:a) FROM t",
        "SELECT * FROM t WHERE a IS NOT :a OR b IS NOT DISTINCT FROM :b",
        "SELECT LEFT(a, :n), SUBSTRING(a FROM :x FOR :y), ARRAY[:a, :b], a[:i] FROM t",
        "SELECT now() - INTERVAL :n DAY, a AT TIME ZONE :tz FROM generate_series(:a, :b)",
        "SELECT a::timestamp with time zone, f(a::text, :b), CAST(:a AS numeric(10, 2)) FROM t",
        "SELECT a AS index, f(:a) AS values, g(:b) FROM t AS x(a, b) WHERE t.limit = :c",
        "SELECT naïve FROM t WHERE naïve(:a) = :b",
        "WITH t (a) AS (SELECT f(:a)) SELECT * FROM t WHERE a = :a",
        "SELECT * FROM a UNION ALL SELECT * FROM (SELECT * FROM b WHERE c = :c) AS d WHERE e = :e",
        "SELECT SUM(a) FILTER (WHERE b = :b) OVER (ORDER BY c ROWS BETWEEN :n PRECEDING AND :m FOLLOWING) FROM t",
        "SELECT * FROM users WHERE 1=1 {% if (name) %}AND name = :name{% end %} {% if (age) %}AND age > :age{% end %}",
        "SELECT * FROM users WHERE {% if (a) %}s = :s{% else %}id = :id{% end %}",
        "SELECT * FROM users WHERE a = {% if (a) %}:a{% else %}:b{% end %} AND b = /* c */ {# d #} :b",
        "INSERT INTO t (a{% if (b) %}, b{% end %}) VALUES (:a{% if (b) %}, :b{% end %})",
        "{% fn x() %}id = :id{% end %}SELECT 1 FROM t WHERE {% x() %}",
        "SELECT 1; DELETE FROM t WHERE a = :a",
        "SELECT 1 FROM t WHERE a {{ op }} :b AND {{ col }} {{ op }} f(:c)",
    });
}

test "params are rejected as identifiers" {
    try expectAll(.param_not_as_value, &.{
        "SELECT * FROM :table",
        "SELECT :col FROM users",
        "SELECT a, :col FROM users",
        "SELECT a.:col FROM users",
        "SELECT a FROM t ORDER BY :col",
        "SELECT a FROM t WHERE a = 1 ORDER BY f(:x), :col",
        "INSERT INTO t (:col) VALUES (1)",
        "UPDATE t SET a = 1, :col = 2",
        "CREATE INDEX i ON :t (a)",
        "SELECT a AS :b FROM t",
        "SELECT a FROM t WHERE a :b",
        "SELECT a FROM {{ t }} :b",
        "SELECT a FROM t {% if (x) %}WHERE{% end %} :b",
    });
}

test "actions are rejected inside literals, quoted identifiers and comments" {
    try expectAll(.action_in_literal, &.{
        "SELECT * FROM users WHERE name = '{{ name }}'",
        "SELECT 1 -- {{ injected }}\nFROM users",
        "SELECT /* {{ injected }} */ 1",
        "SELECT \"{{ column }}\" FROM users",
        "SELECT $body${{ value }}$body$",
        "SELECT * FROM t {% if (a) %}WHERE a = 'x{% end %}' OR b = 1",
        "SELECT 1 -- {% if (x) %}\nFROM users",
        "SELECT '{# x #}'",
    });
}

test "trimming must not extend a line comment" {
    try expectAll(.comment_unterminated, &.{"SELECT 1 -- note\n{%- if (x) %} WHERE a = :a{% end %}"});
    try expectAll(null, &.{
        "SELECT 1 -- note\n{% if (x) %} WHERE a = :a{% end %}",
        "SELECT 1 /* note */\n{%- if (x) %} WHERE a = :a{% end %} -- end",
    });
}

test "a line comment with trailing spaces is not extended either" {
    try expectAll(.comment_unterminated, &.{"SELECT 1 -- note  \n{%- if (x) %} WHERE a = :a{% end %}"});
}

test "loops, switches and early exits are followed on every path" {
    try expectAll(null, &.{
        "SELECT 1 FROM t WHERE {% for (a, 0..) |x, i| %}{% if (i > 0) %} AND {% end %}{{ x }} = :x{% end %}",
        "INSERT INTO t (a, b) VALUES {% for (rows, 0..) |r, i| %}{% if (i > 0) %}, {% end %}(:r.a, :r.b){% end %}",
        "SELECT 1 FROM t WHERE a = {% switch (a) %} {% .x => |v| %}:v{% .y => %}NULL{% else => %}1{% end %} AND {{ b }} = 1",
        "SELECT 1 FROM t WHERE {% for (a) |x| %}{% if (b) %}{% continue %}{% end %}{{ x }} = 1{% break %}{% else %}a = 1{% end %} AND {{ b }} = 1",
        "SELECT 1 FROM t WHERE a = {% for (a) |x| %}{% if (b) %}:x{% break %}{% end %}{% else %}1{% end %} AND {{ b }} = 1",
    });
    try expectAll(.action_as_value, &.{
        "SELECT 1 FROM t WHERE a = {% switch (a) %}{% .x => %}1{% else => %}{{ b }}{% end %}",
        // Left through the break, the value is still missing.
        "SELECT 1 FROM t WHERE {% for (a) |x| %}a = {% if (b) %}{% break %}{% end %}1{% end %}{{ c }}",
        "SELECT 1 FROM t WHERE {% for (a) |x| %}{{ x }} = {% if (b) %}{% continue %}{% end %}1 AND {% end %} a",
        "SELECT 1 FROM t WHERE {% while (a) : (i += 1) %}{{ x }} = {% end %} a",
        // The step of a loop changes the variable too.
        "SELECT 1 FROM t WHERE a = 1{% var first = true %}{% while (a) : (first = false) %}{% if (!first) %} AND b = {{ c }}{% end %}{% end %}",
    });
}

test "impossible paths are not followed" {
    try expectAll(null, &.{
        "SELECT 1 FROM t WHERE a IN ({% for (a, 0..) |x, i| %}{% if (i != 0) %}, {% end %}:x{% end %})",
        "SELECT 1 FROM t WHERE a IN ({% for (a, 0..) |x, i| %}{% if (0 == i) %}:x{% else %}, :x{% end %}{% end %})",
        "SELECT 1 FROM t WHERE a IN ({% var first = true %}{% for (a) |x| %}{% if (!first) %}, {% end %}{% first = false %}:x{% end %})",
        "SELECT 1 FROM t WHERE a IN ({% var i = true %}{% for (a) |x| %}{% if (b) %}{% continue %}{% end %}{% if (i) %}{% i = false %}{% else %}, {% end %}:x{% end %})",
        "SELECT 1 FROM t WHERE a IN ({% var first = true %}{% while (a) : (first = false) %}{% if (!first) %}, {% end %}:x{% end %})",
    });
    try expectAll(.param_not_as_value, &.{
        "SELECT 1 FROM t WHERE a IN ({% for (a, 0..) |x, i| %}{% if (i > 1) %}, {% end %}:x{% end %})",
        "SELECT 1 FROM t WHERE a IN ({% for (a, 1..) |x, i| %}{% if (i > 0) %}, {% end %}:x{% if (i == 0) %}:x{% end %}{% end %} :b)",
        "SELECT 1 FROM t WHERE a IN ({% var first = true %}{% for (a) |x| %}{% if (!first) %}, {% end %}{% first = b %}:x{% end %})",
        // The i of a function is not the i of the loop that calls it.
        "{% fn f(i) %}{% if (i > 0) %}, {% end %}:x{% end %}SELECT 1 FROM t WHERE a IN ({% for (a, 0..) |_, i| %}{% f(b) %}{% end %})",
    });
}

test "unbounded nesting is rejected" {
    try expectAll(.too_complex, &.{"SELECT {% for (x) |_| %}({% end %}"});
}
