//! Hand-written SQL scanner. It knows just enough SQL to tell where a
//! template action or a `:param` sits; it does not parse statements.

const std = @import("std");
const Dialect = @import("dialect.zig").Dialect;

pub const Token = struct {
    kind: Kind,
    start: usize,
    end: usize,

    pub const Kind = enum {
        /// An unquoted identifier or keyword.
        word,
        /// =, <, ||, ->, ...
        operator,
        /// {{ print }}, {% statement %} or {# comment #}
        action,
        /// :name or :name.field
        param,
        /// 'text' or $tag$text$tag$
        string,
        /// "quoted", `quoted` or [quoted]
        quoted_identifier,
        /// -- line, # line or /* block */
        comment,
        number,
        /// ( ) , . ; ::
        punctuation,
        whitespace,
        unknown,
    };

    pub fn text(token: Token, sql: []const u8) []const u8 {
        return sql[token.start..token.end];
    }

    pub fn isTrivia(token: Token) bool {
        return token.kind == .whitespace or token.kind == .comment;
    }
};

pub fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

pub fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

pub fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// A byte that stands for text which is not known yet, scanned as part of a word.
pub const hole = 1;

/// Databases accept any non-ASCII letter, and `$` after the first character.
fn isWordChar(c: u8) bool {
    return isIdentChar(c) or c == '$' or c >= 0x80 or c == hole;
}

fn isOperatorByte(c: u8) bool {
    return switch (c) {
        '|', '&', '~', '@', '?', '+', '-', '*', '/', '%', '^', '!' => true,
        else => false,
    };
}

/// Whether an action opens at `start`: `{{`, `{%` or `{#`.
pub fn opensAction(source: []const u8, start: usize) bool {
    if (start + 1 >= source.len or source[start] != '{') return false;
    return switch (source[start + 1]) {
        '{', '%', '#' => true,
        else => false,
    };
}

/// Returns the offset just past the delimiter closing the action opened at
/// `start`, or null when it is never closed. Zig strings in the action may
/// contain the delimiter, and `{{ }}` may contain a `switch` with braces.
pub fn actionEnd(source: []const u8, start: usize) ?usize {
    var i = start + 2;
    if (source[start + 1] == '#') return if (std.mem.findPos(u8, source, i, "#}")) |end| end + 2 else null;
    const statement = source[start + 1] == '%';
    var depth: usize = 0;
    while (i < source.len) : (i += 1) switch (source[i]) {
        '"', '\'' => |quote| {
            i += 1;
            while (i < source.len and source[i] != quote) : (i += 1) {
                if (source[i] == '\\') i += 1;
            }
        },
        '%' => if (statement and i + 1 < source.len and source[i + 1] == '}') return i + 2,
        '{' => depth += 1,
        '}' => if (depth > 0) {
            depth -= 1;
        } else if (!statement and i + 1 < source.len and source[i + 1] == '}') {
            return i + 2;
        },
        else => {},
    };
    return null;
}

pub const Scanner = struct {
    sql: []const u8,
    dialect: Dialect,
    pos: usize = 0,

    pub fn next(s: *Scanner) ?Token {
        const start = s.pos;
        if (start >= s.sql.len) return null;
        const token = s.scan(start);
        s.pos = token.end;
        return token;
    }

    /// Whether a string, quoted identifier or block comment has its closing delimiter.
    pub fn isClosed(s: *const Scanner, token: Token) bool {
        const sql = s.sql;
        if (token.end < sql.len) return true;
        const start = token.start;
        return switch (token.kind) {
            .comment => sql[start] != '/' or blockCommentEnd(sql, start, s.dialect == .postgres) != null,
            .string, .quoted_identifier => switch (sql[start]) {
                '$' => blk: {
                    const body = dollarDelimiterEnd(sql, start).?;
                    break :blk token.end - body >= body - start and std.mem.endsWith(u8, sql, sql[start..body]);
                },
                '[' => findClose(sql, start, ']', false) != null,
                '\'' => findClose(sql, start, '\'', s.escapesIn(start)) != null,
                else => |quote| findClose(sql, start, quote, s.nameEscapes(quote)) != null,
            },
            else => true,
        };
    }

    /// Whether a backslash escapes in names with these quotes. In MySQL, text in
    /// double quotes is a string unless a mode says otherwise.
    fn nameEscapes(s: *const Scanner, quote: u8) bool {
        return s.dialect == .clickhouse or (s.dialect == .mysql and quote == '"');
    }

    /// Whether a backslash escapes the next character of the string at `start`.
    fn escapesIn(s: *const Scanner, start: usize) bool {
        if (s.dialect == .mysql or s.dialect == .clickhouse) return true;
        return s.dialect == .postgres and start > 0 and s.sql[start - 1] | 0x20 == 'e' and
            (start == 1 or !isIdentChar(s.sql[start - 2]));
    }

    /// The byte at `i`, or 0 past the end.
    fn at(s: *const Scanner, i: usize) u8 {
        return if (i < s.sql.len) s.sql[i] else 0;
    }

    fn scan(s: *const Scanner, start: usize) Token {
        const sql = s.sql;
        const n = sql.len;
        const c = sql[start];
        const c1 = s.at(start + 1);
        const hash_comments = s.dialect == .mysql or s.dialect == .clickhouse;
        var i = start;

        if (isSpace(c)) {
            while (i < n and isSpace(sql[i])) i += 1;
            return .{ .kind = .whitespace, .start = start, .end = i };
        }

        // MySQL only treats `--` as a comment when whitespace follows it.
        const dash_comment = c == '-' and c1 == '-' and
            (s.dialect != .mysql or start + 2 >= n or sql[start + 2] <= ' ');
        if (dash_comment or (c == '#' and hash_comments)) {
            while (i < n and sql[i] != '\n' and sql[i] != '\r') i += 1;
            return .{ .kind = .comment, .start = start, .end = i };
        }

        if (c == '/' and c1 == '*') {
            i = blockCommentEnd(sql, start, s.dialect == .postgres) orelse n;
            return .{ .kind = .comment, .start = start, .end = i };
        }

        if (opensAction(sql, start)) {
            return .{ .kind = .action, .start = start, .end = actionEnd(sql, start) orelse n };
        }

        if (c == '$' and (s.dialect == .postgres or s.dialect == .clickhouse)) {
            if (dollarDelimiterEnd(sql, start)) |body| {
                const delimiter = sql[start..body];
                const end = if (std.mem.findPos(u8, sql, body, delimiter)) |p| p + delimiter.len else n;
                return .{ .kind = .string, .start = start, .end = end };
            }
        }

        if (c == '\'') {
            const end = quotedEnd(sql, start, '\'', s.escapesIn(start));
            return .{ .kind = .string, .start = start, .end = end };
        }
        if (c == '"') {
            return .{ .kind = .quoted_identifier, .start = start, .end = quotedEnd(sql, start, '"', s.nameEscapes('"')) };
        }
        if (c == '`' and s.dialect != .postgres) {
            return .{ .kind = .quoted_identifier, .start = start, .end = quotedEnd(sql, start, '`', s.nameEscapes('`')) };
        }
        if (c == '[' and s.dialect == .sqlite) {
            return .{ .kind = .quoted_identifier, .start = start, .end = quotedEnd(sql, start, ']', false) };
        }

        if (c == ':') {
            // `::` is a Postgres cast, not two parameters.
            if (c1 == ':') return .{ .kind = .punctuation, .start = start, .end = start + 2 };
            if (isIdentStart(c1)) {
                i += 2;
                while (i < n and (isIdentChar(sql[i]) or (sql[i] == '.' and isIdentStart(s.at(i + 1))))) i += 1;
                return .{ .kind = .param, .start = start, .end = i };
            }
            return .{ .kind = .unknown, .start = start, .end = start + 1 };
        }

        if ((c1 == '=' and (c == '<' or c == '>' or c == '!')) or (c == '<' and c1 == '>')) {
            return .{ .kind = .operator, .start = start, .end = start + 2 };
        }
        if (c == '=' or c == '<' or c == '>') {
            return .{ .kind = .operator, .start = start, .end = start + 1 };
        }
        if (c == '(' or c == ')' or c == ',' or c == '.' or c == ';') {
            return .{ .kind = .punctuation, .start = start, .end = start + 1 };
        }

        if (isOperatorByte(c)) {
            i += 1;
            while (i < n and isOperatorByte(sql[i])) : (i += 1) {
                // An adjacent comment opener is the next token.
                const following = s.at(i + 1);
                if ((sql[i] == '/' and following == '*') or (sql[i] == '-' and following == '-')) break;
            }
            return .{ .kind = .operator, .start = start, .end = i };
        }

        if (std.ascii.isDigit(c)) {
            while (i < n and (isIdentChar(sql[i]) or sql[i] == '.')) i += 1;
            return .{ .kind = .number, .start = start, .end = i };
        }

        if (isWordChar(c)) {
            while (i < n and isWordChar(sql[i])) i += 1;
            return .{ .kind = .word, .start = start, .end = i };
        }

        return .{ .kind = .unknown, .start = start, .end = start + 1 };
    }
};

/// Scans a quoted run opened at `start`, up to the end if it is not closed.
fn quotedEnd(sql: []const u8, start: usize, close: u8, backslash_escapes: bool) usize {
    return findClose(sql, start, close, backslash_escapes) orelse sql.len;
}

/// A doubled `close` is an escaped one, except for brackets.
fn findClose(sql: []const u8, start: usize, close: u8, backslash_escapes: bool) ?usize {
    var i = start + 1;
    while (i < sql.len) {
        if (sql[i] == close) {
            if (close != ']' and i + 1 < sql.len and sql[i + 1] == close) {
                i += 2;
                continue;
            }
            return i + 1;
        }
        i += if (backslash_escapes and sql[i] == '\\') 2 else 1;
    }
    return null;
}

/// Returns the end of the `/* */` at `start`, or null if it is not closed.
fn blockCommentEnd(sql: []const u8, start: usize, nests: bool) ?usize {
    var i = start + 2;
    var depth: usize = 1;
    while (i + 1 < sql.len) {
        if (nests and sql[i] == '/' and sql[i + 1] == '*') {
            depth += 1;
            i += 2;
        } else if (sql[i] == '*' and sql[i + 1] == '/') {
            depth -= 1;
            i += 2;
            if (depth == 0) return i;
        } else i += 1;
    }
    return null;
}

/// Returns the end of the `$tag$` delimiter at `start`, or null if there is none.
fn dollarDelimiterEnd(sql: []const u8, start: usize) ?usize {
    var i = start + 1;
    if (i >= sql.len) return null;
    if (sql[i] == '$') return i + 1;
    if (!isIdentStart(sql[i])) return null;
    while (i < sql.len) : (i += 1) {
        if (sql[i] == '$') return i + 1;
        if (!isIdentChar(sql[i])) return null;
    }
    return null;
}

/// Tokenizes `sql` at compile time.
pub fn tokenize(comptime sql: []const u8, comptime dialect: Dialect) []const Token {
    comptime {
        @setEvalBranchQuota(std.math.maxInt(u32));
        // No token is empty, so `sql.len` bounds the token count.
        var buf: [sql.len]Token = undefined;
        var len: usize = 0;
        var scanner: Scanner = .{ .sql = sql, .dialect = dialect };
        while (scanner.next()) |token| : (len += 1) buf[len] = token;
        const tokens = buf[0..len].*;
        return &tokens;
    }
}

const testing = std.testing;

fn expectKinds(sql: []const u8, want: []const Token.Kind) !void {
    var scanner: Scanner = .{ .sql = sql, .dialect = .sqlite };
    for (want) |kind| try testing.expectEqual(kind, (scanner.next() orelse return error.TooFewTokens).kind);
    try testing.expectEqual(null, scanner.next());
}

fn expectToken(sql: []const u8, dialect: Dialect, kind: Token.Kind, text: []const u8) !void {
    var scanner: Scanner = .{ .sql = sql, .dialect = dialect };
    while (scanner.next()) |token| {
        if (token.kind == kind and std.mem.eql(u8, token.text(sql), text)) return;
    }
    return error.TokenNotFound;
}

test "classifies a simple query" {
    try expectKinds("SELECT * FROM users WHERE id = :id", &.{
        .word, .whitespace, .operator, .whitespace, .word,     .whitespace, .word,  .whitespace,
        .word, .whitespace, .word,     .whitespace, .operator, .whitespace, .param,
    });
}

test "recognises casts, bare colons, numbers and operators" {
    try expectToken("SELECT id::text FROM t WHERE id = :id", .sqlite, .punctuation, "::");
    try expectToken("SELECT id::text FROM t WHERE id = :id", .sqlite, .param, ":id");
    try expectToken("SELECT : FROM t", .sqlite, .unknown, ":");
    try expectToken("SELECT 3.14 FROM t", .sqlite, .number, "3.14");
    try expectToken("SELECT 'a\\'b' FROM t", .mysql, .string, "'a\\'b'");
    inline for (.{ "<=", ">=", "<>", "!=" }) |op| {
        try expectToken("a " ++ op ++ " b", .sqlite, .operator, op);
    }
}

test "params inside comments, strings and quoted identifiers are ignored" {
    const cases = [_]struct { []const u8, Dialect }{
        .{ "SELECT 1 -- ignored=:Ignored\nWHERE id = :ID", .sqlite },
        .{ "SELECT /* ignored=:Ignored */ :ID", .sqlite },
        .{ "SELECT /* outer /* ignored=:Ignored */ done */ :ID", .postgres },
        .{ "SELECT ':Ignored', :ID", .sqlite },
        .{ "SELECT 'it''s :Ignored', :ID", .sqlite },
        .{ "SELECT E'it\\'s :Ignored', :ID", .postgres },
        .{ "SELECT $tag$:Ignored$tag$, :ID", .postgres },
        .{ "SELECT \":Ignored\", :ID", .sqlite },
        .{ "SELECT `:Ignored`, :ID", .mysql },
        .{ "SELECT 1 # ignored=:Ignored\nWHERE id = :ID", .mysql },
        .{ "SELECT [:Ignored], :ID", .sqlite },
        .{ "SELECT foo$bar$, :ID, $$ :Ignored", .postgres },
    };
    for (cases) |case| {
        const sql, const dialect = case;
        var scanner: Scanner = .{ .sql = sql, .dialect = dialect };
        var found: usize = 0;
        while (scanner.next()) |token| {
            if (token.kind != .param) continue;
            try testing.expectEqualStrings(":ID", token.text(sql));
            found += 1;
        }
        try testing.expectEqual(1, found);
    }
}

test "params may name a field of a field" {
    try expectToken("WHERE a = :f.value.x)", .sqlite, .param, ":f.value.x");
    try expectToken("WHERE a = :f. x", .sqlite, .param, ":f");
}

test "unclosed strings, names and comments" {
    const cases = [_]struct { []const u8, Dialect, bool }{
        .{ "'a'", .postgres, true },       .{ "'a", .postgres, false },       .{ "'", .sqlite, false },
        .{ "'a''", .sqlite, false },       .{ "'a\\'", .mysql, false },       .{ "'a\\'", .sqlite, true },
        .{ "\"a\"", .sqlite, true },       .{ "\"", .sqlite, false },         .{ "`a", .mysql, false },
        .{ "[a]", .sqlite, true },         .{ "[a", .sqlite, false },         .{ "/* a */", .mysql, true },
        .{ "/*/", .mysql, false },         .{ "/* /* */", .postgres, false }, .{ "-- a", .mysql, true },
        .{ "$x$ a $x$", .postgres, true }, .{ "$x$ a $x", .postgres, false }, .{ "$$", .postgres, false },
        .{ "/* /* */", .sqlite, true },
    };
    for (cases) |case| {
        const sql, const dialect, const closed = case;
        var scanner: Scanner = .{ .sql = sql, .dialect = dialect };
        try testing.expectEqual(closed, scanner.isClosed(scanner.next().?));
        try testing.expectEqual(null, scanner.next());
    }
}

test "an action may contain its closing delimiter" {
    try expectToken("SELECT {{ f(\"}}\") }} x", .sqlite, .action, "{{ f(\"}}\") }}");
    try expectToken("SELECT {% if (c == '}' or s == \"%}\") %} x", .sqlite, .action, "{% if (c == '}' or s == \"%}\") %}");
    try expectToken("SELECT {{ switch (a) { .x => \"y\" }}} x", .sqlite, .action, "{{ switch (a) { .x => \"y\" }}}");
    try expectToken("SELECT {# it's {{ off }} #} x", .mysql, .action, "{# it's {{ off }} #}");
    try expectToken("SELECT {{- x -}} y", .sqlite, .action, "{{- x -}}");
}

test "scanning arbitrary bytes makes progress and covers the input" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [256]u8 = undefined;
            const sql = buf[0..smith.slice(&buf)];
            for (std.enums.values(Dialect)) |dialect| {
                var scanner: Scanner = .{ .sql = sql, .dialect = dialect };
                var pos: usize = 0;
                while (scanner.next()) |token| {
                    try testing.expectEqual(pos, token.start);
                    try testing.expect(token.end > token.start and token.end <= sql.len);
                    pos = token.end;
                }
                try testing.expectEqual(sql.len, pos);
            }
        }
    }.one, .{});
}

test "quotes and escapes differ between dialects" {
    const Case = struct { Dialect, []const u8, usize };
    for ([_]Case{
        .{ .clickhouse, "$a$it's$a$ b", 10 },
        .{ .clickhouse, "\"a\\\"b\" c", 6 },
        .{ .mysql, "\"a\\\"b\" c", 6 },
        // A backslash is nothing special in these names.
        .{ .mysql, "`a\\` b", 4 },
        .{ .postgres, "\"a\\\" b", 4 },
        .{ .sqlite, "`a\\` b", 4 },
    }) |case| {
        var scanner: Scanner = .{ .sql = case[1], .dialect = case[0] };
        try std.testing.expectEqual(case[2], scanner.next().?.end);
    }
}
