//! Checks the syntax of SQL statements, without building a tree for them.
//!
//! This file has the grammar of queries and of INSERT, UPDATE, DELETE and MERGE;
//! statements.zig has the other statements. Whether names and types exist is
//! not checked.

const std = @import("std");
const tokenizer = @import("tokenizer.zig");
const statements = @import("statements.zig");
pub const Dialect = @import("dialect.zig").Dialect;

/// Stands for an unknown piece of SQL, such as a printed template value. It is
/// accepted as a name, and as any fragment that fits between two clauses.
pub const hole = tokenizer.hole;

pub const Failure = struct {
    /// The offending token; empty at the end of the SQL.
    start: usize,
    end: usize,
    /// What should have been there instead.
    expected: []const u8,
};

/// Returns the first syntax error, or null. Works at run time and compile time.
pub fn check(sql: []const u8, dialect: Dialect) ?Failure {
    // Scanning a token only once matters to the compiler.
    return checkTokens(sql, dialect, if (@inComptime()) tokenize(sql, dialect) else &.{});
}

/// For compile time only.
pub fn tokenize(sql: []const u8, dialect: Dialect) []const Token {
    const p: Parser = .{ .sql = sql, .dialect = dialect };
    var tokens: []const Token = &.{};
    var tok = p.scan(0);
    while (tok.kind != .end) : (tok = p.scan(tok.end)) tokens = tokens ++ &[_]Token{tok};
    return tokens;
}

/// Like `check`, for SQL whose tokens are known already. None means they are not.
pub fn checkTokens(sql: []const u8, dialect: Dialect, tokens: []const Token) ?Failure {
    var p: Parser = .{ .sql = sql, .dialect = dialect, .tokens = tokens };
    p.tok = p.after(.{});
    p.parseStatements() catch return p.failure;
    return null;
}

// zig fmt: off
/// Every word that means something somewhere in the grammar below.
const Keyword = enum {
    none,
    ABORT, ACCESSIBLE, ADD, AGAINST, ALL, ALTER, ANALYSE, ANALYZE, AND, ANTI, ANY, APPLY, ARRAY, AS, ASC,
    ASCENDING, ASENSITIVE, ASOF, ASYMMETRIC, AT, AUTHORIZATION, AUTOINCREMENT, BEFORE, BETWEEN, BIGINT, BINARY,
    BIT, BLOB, BOOLEAN, BOTH, BY, CALL, CASCADE, CASE, CAST, CHANGE, CHAR, CHARACTER, CHECK, COALESCE, COLLATE,
    COLLATION, COLUMN, COMMIT, CONCURRENTLY, CONDITION, CONFLICT, CONSTRAINT, CONTINUE, CONVERT, CREATE, CROSS,
    CUBE, CUME_DIST, CURRENT, CURRENT_CATALOG, CURRENT_DATE, CURRENT_ROLE, CURRENT_SCHEMA, CURRENT_TIME,
    CURRENT_TIMESTAMP, CURRENT_USER, CURSOR, CYCLE, DATABASE, DATABASES, DATE, DATETIME, DAY, DEC, DECIMAL,
    DECLARE, DEFAULT, DEFERRABLE, DELAYED, DELETE, DENSE_RANK, DESC, DESCENDING, DESCRIBE, DETERMINISTIC,
    DISTINCT, DISTINCTROW, DIV, DO, DOCUMENT, DOUBLE, DROP, DUAL, DUMPFILE, DUPLICATE, EACH, ELSE, ELSEIF,
    EMPTY, ENCLOSED, END, ESCAPE, ESCAPED, EXCEPT, EXCLUDE, EXECUTE, EXISTS, EXIT, EXPANSION, EXPLAIN, EXTRACT,
    FAIL, FALSE, FETCH, FILL, FILTER, FINAL, FIRST, FIRST_VALUE, FLOAT, FOLLOWING, FOR, FORCE, FOREIGN, FORMAT,
    FREEZE, FROM, FULL, FULLTEXT, FUNCTION, GENERATED, GEOMETRY, GEOMETRYCOLLECTION, GET, GLOB, GLOBAL, GRANT,
    GROUP, GROUPING, GROUPS, GROUP_CONCAT, HAVING, HIGH_PRIORITY, HOUR, IF, IGNORE, ILIKE, IN, INDEX, INDEXED,
    INET4, INET6, INFILE, INITIALLY, INNER, INOUT, INSENSITIVE, INSERT, INT, INTEGER, INTERPOLATE, INTERSECT,
    INTERVAL, INTO, IS, ISNULL, ITERATE, JOIN, JSON, JSON_ARRAY, JSON_ARRAYAGG, JSON_EXISTS, JSON_OBJECT,
    JSON_OBJECTAGG, JSON_QUERY, JSON_SERIALIZE, JSON_TABLE, JSON_VALUE, KEY, KEYS, KILL, LAG, LANGUAGE, LAST,
    LAST_VALUE, LATERAL, LEAD, LEADING, LEAVE, LEFT, LIKE, LIMIT, LINEAR, LINES, LINESTRING, LOAD, LOCAL,
    LOCALTIME, LOCALTIMESTAMP, LOCK, LOCKED, LONG, LONGBLOB, LONGTEXT, LOOP, LOW_PRIORITY, MATCH, MATCHED,
    MATERIALIZED, MAXVALUE, MEDIUMBLOB, MEDIUMINT, MEDIUMTEXT, MEMBER, MERGE, MINUS, MINUTE, MOD, MODE,
    MODIFIES, MONTH, MULTILINESTRING, MULTIPOINT, MULTIPOLYGON, NATIONAL, NATURAL, NCHAR, NEXT, NFC, NFD, NFKC,
    NFKD, NO, NORMALIZED, NOT, NOTHING, NOTNULL, NOWAIT, NTH_VALUE, NTILE, NULL, NULLS, NUMERIC, OBJECT, OF,
    OFFSET, ON, ONLY, OPERATOR, OPTIMIZE, OPTION, OPTIONALLY, OR, ORDER, ORDINALITY, OTHERS, OUT, OUTER,
    OUTFILE, OVER, OVERLAPS, OVERLAY, OVERRIDING, PARTITION, PASTE, PERCENT_RANK, PLACING, POINT, POLYGON,
    POSITION, PRECEDING, PRECISION, PREWHERE, PRIMARY, PROCEDURE, PURGE, QUALIFY, QUERY, QUICK, RANGE, RANK,
    READ, READS, REAL, RECURSIVE, REFERENCES, REGEXP, RELEASE, RENAME, REPEAT, REPEATABLE, REPLACE, REQUIRE,
    RESIGNAL, RESPECT, RESTRICT, RETURN, RETURNING, REVOKE, RIGHT, RLIKE, ROLLBACK, ROLLUP, ROW, ROWS,
    ROW_NUMBER, SAMPLE, SCALAR, SCHEMA, SCHEMAS, SEARCH, SECOND, SELECT, SEMI, SENSITIVE, SEPARATOR,
    SESSION_USER, SET, SETOF, SETS, SETTINGS, SHARE, SHOW, SIGNAL, SIGNED, SIMILAR, SKIP, SMALLINT, SOME,
    SOUNDS, SOURCE, SPATIAL, SPECIFIC, SQL, SQL_BIG_RESULT, SQL_BUFFER_RESULT, SQL_CACHE, SQL_CALC_FOUND_ROWS,
    SQL_NO_CACHE, SQL_SMALL_RESULT, SSL, STALENESS, STARTING, STEP, STORED, STRAIGHT_JOIN, STRICT, SUBSTR,
    SUBSTRING, SYMMETRIC, SYSTEM, SYSTEM_USER, TABLE, TABLESAMPLE, TARGET, TEMP, TEMPORARY, TERMINATED, THEN,
    TIES, TIME, TIMESTAMP, TINYBLOB, TINYINT, TINYTEXT, TO, TOP, TOTALS, TRAILING, TRANSACTION, TREAT, TRIGGER,
    TRIM, TRUE, TRUNCATE, UESCAPE, UNBOUNDED, UNDO, UNION, UNIQUE, UNKNOWN, UNLOCK, UNLOGGED, UNSIGNED, UPDATE,
    USAGE, USE, USER, USING, UTC_DATE, UTC_TIME, UTC_TIMESTAMP, UUID, VALUE, VALUES, VARBINARY, VARCHAR,
    VARIADIC, VARYING, VECTOR, VERBOSE, VIRTUAL, WAIT, WHEN, WHERE, WHILE, WINDOW, WITH, WITHIN, WITHOUT,
    WRITE, XMLATTRIBUTES, XMLELEMENT, XMLEXISTS, XMLFOREST, XMLPARSE, XMLPI, XMLROOT, XMLSERIALIZE, XMLTABLE,
    XOR, YEAR, ZEROFILL, ZONE,
};
// zig fmt: on

/// A hash table of the keywords, which is also quick when the compiler runs it.
const keywords = blk: {
    @setEvalBranchQuota(1_000_000);
    const all = std.enums.values(Keyword)[1..];
    var table: struct { first: [hash_size + 1]u16, words: [all.len]Keyword } = undefined;
    var len: usize = 0;
    var hashes: [all.len]usize = undefined;
    for (all, &hashes) |keyword, *h| h.* = hash(@tagName(keyword));
    for (table.first[0..hash_size], 0..) |*first, h| {
        first.* = len;
        for (all, hashes) |keyword, other| if (other == h) {
            table.words[len] = keyword;
            len += 1;
        };
    }
    table.first[hash_size] = len;
    break :blk table;
};

/// Whether this is a name that means nothing special anywhere.
pub fn isPlainName(word: []const u8) bool {
    if (word.len == 0 or !tokenizer.isIdentStart(word[0])) return false;
    for (word) |c| if (!tokenizer.isIdentChar(c)) return false;
    return keywordOf(word) == .none;
}

const hash_size = 256;

fn hash(word: []const u8) usize {
    const last = word[word.len - 1] | 0x20;
    const middle = word[word.len / 2] | 0x20;
    return ((word[0] | 0x20) + @as(usize, 5) * middle + @as(usize, 23) * last + @as(usize, 47) * word.len) % hash_size;
}

fn keywordOf(word: []const u8) Keyword {
    const h = hash(word);
    for (keywords.words[keywords.first[h]..keywords.first[h + 1]]) |keyword| {
        const name = @tagName(keyword);
        if (name.len != word.len) continue;
        // Characters of words that differ in only this bit are the two cases of a letter.
        for (name, word) |a, b| {
            if (a | 0x20 != b | 0x20) break;
        } else return keyword;
    }
    return .none;
}

fn setOf(comptime words: []const u8) std.EnumSet(Keyword) {
    @setEvalBranchQuota(100_000);
    var set: std.EnumSet(Keyword) = .empty;
    var it = std.mem.tokenizeAny(u8, words, " \n");
    while (it.next()) |word| set.insert(@field(Keyword, word));
    return set;
}

/// Words that cannot be a column or table name unless they are quoted.
const reserved: std.EnumArray(Dialect, std.EnumSet(Keyword)) = .init(.{
    .postgres = setOf(
        \\ALL ANALYSE ANALYZE AND ANY ARRAY AS ASC ASYMMETRIC BOTH CASE CAST CHECK COLLATE COLUMN CONSTRAINT
        \\CREATE CURRENT_CATALOG CURRENT_DATE CURRENT_ROLE CURRENT_TIME CURRENT_TIMESTAMP CURRENT_USER DEFAULT
        \\DEFERRABLE DESC DISTINCT DO ELSE END EXCEPT FALSE FETCH FOR FOREIGN FROM GRANT GROUP HAVING IN
        \\INITIALLY INTERSECT INTO LATERAL LEADING LIMIT LOCALTIME LOCALTIMESTAMP NOT NULL OFFSET ON ONLY OR
        \\ORDER PLACING PRIMARY REFERENCES RETURNING SELECT SESSION_USER SOME SYMMETRIC SYSTEM_USER TABLE THEN
        \\TO TRAILING TRUE UNION UNIQUE USER USING VARIADIC WHEN WHERE WINDOW WITH
        \\AUTHORIZATION BINARY COLLATION CONCURRENTLY CROSS CURRENT_SCHEMA FREEZE FULL ILIKE INNER IS ISNULL
        \\JOIN LEFT LIKE NATURAL NOTNULL OUTER OVERLAPS RIGHT SIMILAR TABLESAMPLE VERBOSE
    ),
    .mysql = setOf(
        \\ACCESSIBLE ADD ALL ALTER ANALYZE AND AS ASC ASENSITIVE BEFORE BETWEEN BIGINT BINARY BLOB BOTH BY CALL CASCADE CASE CHANGE CHAR
        \\CHARACTER CHECK COLLATE COLUMN CONDITION CONSTRAINT CONTINUE CONVERT CREATE CROSS CUBE CUME_DIST CURRENT_DATE CURRENT_TIME
        \\CURRENT_TIMESTAMP CURRENT_USER CURSOR DATABASE DATABASES DEC DECIMAL DECLARE DEFAULT DELAYED DELETE DENSE_RANK DESC DESCRIBE
        \\DETERMINISTIC DISTINCT DISTINCTROW DIV DOUBLE DROP DUAL EACH ELSE ELSEIF EMPTY ENCLOSED ESCAPED EXCEPT EXISTS EXIT EXPLAIN FALSE
        \\FETCH FIRST_VALUE FLOAT FOR FORCE FOREIGN FROM FULLTEXT FUNCTION GENERATED GET GRANT GROUP GROUPING GROUPS HAVING HIGH_PRIORITY IF
        \\IGNORE IN INDEX INFILE INNER INOUT INSENSITIVE INSERT INT INTEGER INTERSECT INTERVAL INTO IS ITERATE JOIN JSON_TABLE KEY KEYS
        \\KILL LAG LAST_VALUE LATERAL LEAD LEADING LEAVE LEFT LIKE LIMIT LINEAR LINES LOAD LOCALTIME LOCALTIMESTAMP LOCK LONG LONGBLOB
        \\LONGTEXT LOOP LOW_PRIORITY MATCH MAXVALUE MEDIUMBLOB MEDIUMINT MEDIUMTEXT MOD MODIFIES NATURAL NOT NTH_VALUE NTILE NULL NUMERIC OF
        \\ON OPTIMIZE OPTION OPTIONALLY OR ORDER OUT OUTER OUTFILE OVER PARTITION PERCENT_RANK PRECISION PRIMARY PROCEDURE PURGE RANGE RANK
        \\READ READS REAL RECURSIVE REFERENCES REGEXP RELEASE RENAME REPEAT REPLACE REQUIRE RESIGNAL RESTRICT RETURN REVOKE RIGHT RLIKE ROW
        \\ROWS ROW_NUMBER SCHEMA SCHEMAS SELECT SENSITIVE SEPARATOR SET SHOW SIGNAL SMALLINT SPATIAL SPECIFIC SQL SSL STARTING STORED
        \\STRAIGHT_JOIN SYSTEM TABLE TERMINATED THEN TINYBLOB TINYINT TINYTEXT TO TRAILING TRIGGER TRUE UNDO UNION UNIQUE UNLOCK UNSIGNED
        \\UPDATE USAGE USE USING UTC_DATE UTC_TIME UTC_TIMESTAMP VALUES VARBINARY VARCHAR VARYING VIRTUAL WHEN WHERE WHILE WINDOW WITH WRITE
        \\XOR ZEROFILL
    ),
    .sqlite = setOf(
        \\ADD ALL ALTER AND AS AUTOINCREMENT BETWEEN CASE CHECK COLLATE COMMIT CONSTRAINT CREATE DEFAULT
        \\DEFERRABLE DELETE DISTINCT DROP ELSE ESCAPE EXISTS FOREIGN FROM GROUP HAVING IN INDEX INSERT INTO IS
        \\ISNULL JOIN LIMIT NOT NOTNULL NULL ON OR ORDER PRIMARY REFERENCES RETURNING SELECT SET TABLE THEN TO
        \\TRANSACTION UNION INTERSECT EXCEPT UNIQUE UPDATE USING VALUES WHEN WHERE
    ),
    // ClickHouse accepts nearly any word as a name; these would only be mistakes.
    .clickhouse = setOf(
        \\AND AS BETWEEN FROM GROUP HAVING IN INTO IS JOIN LIMIT NOT NULL ON OR ORDER PREWHERE SELECT THEN UNION
        \\USING WHEN WHERE WITH ELSE
    ),
});

/// Words that are not an alias without AS, though they can be a name.
const not_alias: std.EnumArray(Dialect, std.EnumSet(Keyword)) = .init(.{
    .postgres = setOf("BETWEEN ESCAPE OVER PARTITION SET VALUES"),
    .mysql = setOf("ESCAPE FORCE FULL MEMBER OFFSET QUALIFY RETURNING SOUNDS"),
    .sqlite = setOf(
        \\CROSS END EXCEPT FULL GLOB INDEXED INNER INTERSECT LEFT LIKE MATCH NATURAL OFFSET REGEXP RETURNING RIGHT
        \\WINDOW
    ),
    .clickhouse = setOf(
        \\ALL ANTI ANY ARRAY ASC ASOF BY CROSS DESC DIV END EXCEPT FETCH FINAL FORMAT FULL GLOBAL ILIKE INNER INTERSECT LEFT LIKE
        \\MINUS MOD NATURAL OFFSET PASTE QUALIFY REGEXP RIGHT SAMPLE SEMI SET SETTINGS WINDOW XOR
    ),
});

/// Reserved words that are also the name of a function, or a value.
const callable = setOf(
    \\BINARY CHARACTER COLLATION CONVERT DATABASE DEFAULT FULL GLOB IF ILIKE INDEX INNER INSERT INTERVAL LEFT LIKE MATCH
    \\MOD OUTER OVERLAPS REPEAT REPLACE RIGHT ROW SCHEMA SET TRUNCATE USER VALUES CURRENT_USER CURRENT_TIMESTAMP
    \\CURRENT_TIME CURRENT_DATE LOCALTIME LOCALTIMESTAMP SIMILAR CROSS JOIN NATURAL VERBOSE FREEZE CURRENT_SCHEMA
    \\CHAR CUME_DIST DENSE_RANK FIRST_VALUE GROUPING LAG LAST_VALUE LEAD NTH_VALUE NTILE PERCENT_RANK RANK ROW_NUMBER
    \\UTC_DATE UTC_TIME UTC_TIMESTAMP CUBE
);

pub const constants = setOf(
    \\TRUE FALSE NULL CURRENT_CATALOG CURRENT_DATE CURRENT_ROLE CURRENT_SCHEMA CURRENT_TIME CURRENT_TIMESTAMP
    \\CURRENT_USER LOCALTIME LOCALTIMESTAMP SESSION_USER SYSTEM_USER USER UTC_DATE UTC_TIME UTC_TIMESTAMP
);

/// The types of CAST in MySQL and MariaDB.
const cast_types = setOf(
    \\BINARY CHAR CHARACTER DATE DATETIME DEC DECIMAL DOUBLE FLOAT GEOMETRY GEOMETRYCOLLECTION INET4 INET6 INT INTEGER JSON
    \\LINESTRING MULTILINESTRING MULTIPOINT MULTIPOLYGON NATIONAL NCHAR POINT POLYGON REAL SIGNED TIME UNSIGNED UUID VECTOR YEAR
);

const max_depth = 128;

pub const Token = struct {
    kind: Kind = .end,
    start: usize = 0,
    end: usize = 0,
    keyword: Keyword = .none,
    /// Counts the tokens before it.
    index: usize = 0,

    const Kind = enum {
        end,
        /// An unquoted word; see `keyword`.
        word,
        quoted,
        number,
        string,
        /// A placeholder or variable: $1, ?, :name, @name
        param,
        operator,
        /// `hole`, not glued to other text.
        hole,
        lparen,
        rparen,
        lbracket,
        rbracket,
        lbrace,
        rbrace,
        comma,
        dot,
        semicolon,
        /// `::`
        cast,
        colon,
        unknown,
        /// A string, quoted name or comment without its end.
        unclosed,
    };
};

pub const Error = error{Syntax};

/// Not for use outside of this library.
pub const Parser = struct {
    sql: []const u8,
    dialect: Dialect,
    /// All tokens, if known.
    tokens: []const Token = &.{},
    tok: Token = .{},
    depth: usize = 0,
    /// Whether {'a': 1} can be a value here. ClickHouse has it only in VALUES and SETTINGS.
    takes_maps: bool = false,
    failure: Failure = undefined,

    // --- Tokens --------------------------------------------------------------

    pub fn advance(p: *Parser) void {
        p.tok = p.after(p.tok);
    }

    pub fn after(p: *const Parser, tok: Token) Token {
        // The first token follows one that is empty.
        const index = if (tok.end == 0) 0 else tok.index + 1;
        if (p.tokens.len > 0) {
            var next: Token = if (index < p.tokens.len) p.tokens[index] else .{ .start = p.sql.len, .end = p.sql.len };
            next.index = index;
            return next;
        }
        var next = p.scan(tok.end);
        next.index = index;
        return next;
    }

    fn scan(p: *const Parser, from: usize) Token {
        var scanner: tokenizer.Scanner = .{ .sql = p.sql, .dialect = p.dialect, .pos = from };
        const raw = while (scanner.next()) |token| {
            if (!scanner.isClosed(token)) return .{ .kind = .unclosed, .start = token.start, .end = token.end };
            if (!token.isTrivia()) break token;
        } else return .{ .start = p.sql.len, .end = p.sql.len };
        var tok: Token = .{ .start = raw.start, .end = raw.end };
        const c = p.sql[raw.start];
        const next = p.byteAt(raw.start + 1);
        switch (raw.kind) {
            .whitespace, .comment => unreachable,
            .action => tok.kind = .unknown,
            .param => tok.kind = .param,
            .string => tok.kind = .string,
            .quoted_identifier => tok.kind = .quoted,
            .number => p.extendNumber(&tok),
            .word => {
                const word = p.sql[raw.start..raw.end];
                if (std.mem.allEqual(u8, word, hole)) {
                    tok.kind = .hole;
                } else if (c == '$') {
                    tok.kind = .param;
                } else if (p.byteAt(raw.end) == '\'' and p.isStringPrefix(word)) {
                    // E'', N'', X'' and the like
                    tok = p.scan(raw.end);
                    tok.start = raw.start;
                } else if (p.dialect == .postgres and word.len == 1 and c | 0x20 == 'u' and p.byteAt(raw.end) == '&' and
                    (p.byteAt(raw.end + 1) == '"' or p.byteAt(raw.end + 1) == '\''))
                {
                    // U&'\0061'
                    tok = p.scan(raw.end + 1);
                    tok.start = raw.start;
                } else {
                    tok.kind = .word;
                    tok.keyword = keywordOf(word);
                }
            },
            .punctuation => tok.kind = switch (c) {
                '(' => .lparen,
                ')' => .rparen,
                ',' => .comma,
                ';' => .semicolon,
                ':' => .cast,
                else => if (std.ascii.isDigit(next)) blk: {
                    const digits = p.scan(raw.start + 1);
                    // db.2024_orders
                    if (digits.kind == .word) break :blk .dot;
                    tok.end = digits.end;
                    break :blk .number;
                } else .dot,
            },
            .operator => p.extendOperator(&tok),
            .unknown => switch (c) {
                '[' => tok.kind = .lbracket,
                ']' => tok.kind = .rbracket,
                '{' => tok.kind = .lbrace,
                '}' => tok.kind = .rbrace,
                ':' => if (next == '=') {
                    tok.kind = .operator;
                    tok.end += 1;
                } else {
                    tok.kind = .colon;
                },
                '#' => if (p.dialect == .postgres) p.extendOperator(&tok) else {
                    tok.kind = .unknown;
                },
                else => tok.kind = .unknown,
            },
        }
        return tok;
    }

    /// The name of a variable, if one starts at `from`. Anything else is not
    /// scanned, since that could be another variable, and so on.
    fn scanName(p: *const Parser, from: usize) ?Token {
        return switch (p.byteAt(from)) {
            '\'', '"', '`', '[', '$', '_', hole, '0'...'9', 'a'...'z', 'A'...'Z', 0x80...0xff => p.scan(from),
            else => null,
        };
    }

    fn byteAt(p: *const Parser, i: usize) u8 {
        return if (i < p.sql.len) p.sql[i] else 0;
    }

    fn isStringPrefix(p: *const Parser, word: []const u8) bool {
        if (word[0] == '_') return p.dialect == .mysql;
        if (word.len > 1) return false;
        return switch (word[0] | 0x20) {
            'x' => true,
            'b' => p.dialect != .sqlite,
            'n' => p.is(&.{ .postgres, .mysql }),
            'e' => p.dialect == .postgres,
            else => false,
        };
    }

    /// `1e-5` is scanned as `1e`, and `1abc` as one token.
    fn extendNumber(p: *const Parser, tok: *Token) void {
        tok.kind = .number;
        const text = p.sql[tok.start..tok.end];
        const last = text[text.len - 1] | 0x20;
        const sign = p.byteAt(tok.end);
        const is_hex = text.len > 1 and text[1] | 0x20 == 'x';
        if (last == 'e' and !is_hex and (sign == '-' or sign == '+') and std.ascii.isDigit(p.byteAt(tok.end + 1))) {
            tok.end += 1;
            while (tokenizer.isIdentChar(p.byteAt(tok.end)) or p.byteAt(tok.end) == '.') tok.end += 1;
            return;
        }
        if (p.is(&.{ .mysql, .clickhouse }) and !is_hex) if (digitNameEnd(text)) |len| {
            tok.kind = .word;
            tok.end = tok.start + len;
            return;
        };
        if (p.dialect == .mysql or is_hex or (text.len > 1 and text[0] == '0')) return;
        for (text, 0..) |c, i| switch (c) {
            '0'...'9', '.', '_' => {},
            'e', 'E' => if (i + 1 == text.len) {
                tok.kind = .unknown;
            },
            else => tok.kind = .unknown,
        };
    }

    /// The length of a name such as `2024_orders`, up to a dot; null for a number.
    fn digitNameEnd(text: []const u8) ?usize {
        const end = std.mem.findScalar(u8, text, '.') orelse text.len;
        if (end > 1 and text[0] == '0' and (text[1] | 0x20 == 'b' or text[1] | 0x20 == 'o')) return null;
        var has_exponent = false;
        for (text[0..end]) |c| switch (c) {
            '0'...'9' => {},
            '_' => if (has_exponent) return end,
            'e', 'E' => if (has_exponent) return end else {
                has_exponent = true;
            },
            else => return end,
        };
        return null;
    }

    fn extendOperator(p: *const Parser, tok: *Token) void {
        const sql = p.sql;
        const start = tok.start;
        tok.kind = .operator;
        if (p.dialect != .postgres) {
            if (sql[start] == '?') {
                tok.kind = .param;
                tok.end = start + 1;
                while (std.ascii.isDigit(p.byteAt(tok.end))) tok.end += 1;
                return;
            }
            if (sql[start] == '@') {
                tok.end = start + 1;
                if (p.byteAt(tok.end) == '@') tok.end += 1;
                const name = p.scanName(tok.end) orelse Token{};
                const named = name.start == tok.end and (name.kind == .word or name.kind == .string or name.kind == .quoted);
                // In MySQL a lone @ is a variable without a name.
                tok.kind = if (named or p.dialect == .mysql) .param else .unknown;
                if (named) tok.end = name.end;
                // @@global.max_connections
                if (named and tok.end - start > name.end - name.start + 1 and p.byteAt(tok.end) == '.') {
                    if (p.scanName(tok.end + 1)) |part| tok.end = part.end;
                }
                return;
            }
            for ([_][]const u8{ "->>", "<=>", "->", "<=", ">=", "<>", "!=", "==", "||", "&&", "<<", ">>", "=>" }) |op| {
                if (std.mem.startsWith(u8, sql[start..], op)) {
                    tok.end = start + op.len;
                    return;
                }
            }
            tok.end = start + 1;
            return;
        }
        var end = start;
        var is_special = false;
        while (end < sql.len) : (end += 1) {
            switch (sql[end]) {
                '+', '-', '*', '/', '<', '>', '=' => {},
                '~', '!', '@', '#', '%', '^', '&', '|', '`', '?' => is_special = true,
                else => break,
            }
            if (end > start and (std.mem.startsWith(u8, sql[end..], "--") or std.mem.startsWith(u8, sql[end..], "/*"))) break;
        }
        // `a =-1` is two operators; only special ones may end in a sign.
        if (!is_special) while (end > start + 1 and (sql[end - 1] == '-' or sql[end - 1] == '+')) {
            end -= 1;
        };
        tok.end = end;
    }

    /// The token after the current one.
    pub fn peek(p: *const Parser) Token {
        return p.after(p.tok);
    }

    fn tokText(p: *const Parser) []const u8 {
        return p.sql[p.tok.start..p.tok.end];
    }

    pub fn fail(p: *Parser, expected: []const u8) Error {
        const what = if (p.tok.kind != .unclosed) expected else switch (p.sql[p.tok.start]) {
            '\'', '$' => "the end of this string",
            '/' => "the end of this comment",
            else => "the end of this name",
        };
        p.failure = .{ .start = p.tok.start, .end = p.tok.end, .expected = what };
        return error.Syntax;
    }

    /// Whether the next token is of this kind, apart from any holes before it.
    pub fn at(p: *Parser, kind: Token.Kind) bool {
        if (p.tok.kind != .hole) return p.tok.kind == kind;
        return p.find(kind, .none) != null;
    }

    pub fn atWord(p: *Parser, keyword: Keyword) bool {
        if (p.tok.kind != .hole) return p.tok.keyword == keyword;
        return p.find(.word, keyword) != null;
    }

    pub fn find(p: *Parser, kind: Token.Kind, keyword: Keyword) ?Token {
        var tok = p.tok;
        while (tok.kind == .hole and kind != .hole) tok = p.after(tok);
        return if (tok.kind == kind and (keyword == .none or tok.keyword == keyword)) tok else null;
    }

    pub fn skip(p: *Parser, kind: Token.Kind) bool {
        if (p.tok.kind != .hole and p.tok.kind != kind) return false;
        p.tok = p.find(kind, .none) orelse return false;
        p.advance();
        return true;
    }

    fn skipWord(p: *Parser, keyword: Keyword) bool {
        if (p.tok.kind != .hole and p.tok.keyword != keyword) return false;
        p.tok = p.find(.word, keyword) orelse return false;
        p.advance();
        return true;
    }

    /// Consumes both words, or none.
    fn skipWords(p: *Parser, first: Keyword, second: Keyword) bool {
        if (p.tok.kind != .hole and p.tok.keyword != first) return false;
        const tok = p.find(.word, first) orelse return false;
        if (p.after(tok).keyword != second) return false;
        p.tok = tok;
        p.advance();
        p.advance();
        return true;
    }

    fn skipAny(p: *Parser, options: []const Keyword) bool {
        if (p.tok.kind != .hole and p.tok.keyword == .none) return false;
        for (options) |keyword| if (p.skipWord(keyword)) return true;
        return false;
    }

    /// A word that is not one of the keywords.
    fn skipText(p: *Parser, word: []const u8) bool {
        if (!p.atText(p.tok, word)) return false;
        p.advance();
        return true;
    }

    fn atText(p: *const Parser, tok: Token, word: []const u8) bool {
        return tok.kind == .word and std.ascii.eqlIgnoreCase(p.sql[tok.start..tok.end], word);
    }

    pub fn skipOperator(p: *Parser, op: []const u8) bool {
        if (p.tok.kind != .operator) return false;
        if (!p.atOperator(op)) return false;
        p.advance();
        return true;
    }

    fn atOperator(p: *Parser, op: []const u8) bool {
        return p.tok.kind == .operator and std.mem.eql(u8, p.tokText(), op);
    }

    pub fn expect(p: *Parser, kind: Token.Kind, what: []const u8) Error!void {
        if (!p.skip(kind)) return p.fail(what);
    }

    fn expectWord(p: *Parser, keyword: Keyword) Error!void {
        if (!p.skipWord(keyword)) return p.fail(@tagName(keyword));
    }

    pub fn enter(p: *Parser) Error!void {
        p.depth += 1;
        if (p.depth > max_depth) return p.fail("less nesting");
    }

    fn is(p: *const Parser, dialects: []const Dialect) bool {
        for (dialects) |dialect| if (dialect == p.dialect) return true;
        return false;
    }

    // --- Names ---------------------------------------------------------------

    pub fn isReserved(p: *const Parser, keyword: Keyword) bool {
        return keyword != .none and reserved.get(p.dialect).contains(keyword);
    }

    fn isCallable(p: *const Parser, keyword: Keyword) bool {
        return p.dialect != .sqlite and callable.contains(keyword);
    }

    pub fn atName(p: *const Parser) bool {
        return switch (p.tok.kind) {
            .quoted, .hole => true,
            .word => !p.isReserved(p.tok.keyword),
            else => false,
        };
    }

    pub fn expectName(p: *Parser, what: []const u8) Error!void {
        if (!p.atName()) {
            // In MySQL a double-quoted name needs a mode, and SQLite takes 'name'.
            if (!(p.dialect == .sqlite and p.tok.kind == .string)) return p.fail(what);
        }
        p.advance();
    }

    /// After a dot or AS, where reserved words lose their meaning.
    fn expectLabel(p: *Parser) Error!void {
        const ok = switch (p.tok.kind) {
            .word => p.dialect != .sqlite and p.dialect != .mysql or !p.isReserved(p.tok.keyword),
            .quoted, .hole => true,
            .string => p.dialect == .sqlite or p.dialect == .mysql,
            else => false,
        };
        if (!ok) return p.fail("a name");
        p.advance();
        if (p.dialect == .postgres and p.skipWord(.UESCAPE)) try p.expect(.string, "a string");
    }

    pub fn parseDotted(p: *Parser) Error!void {
        return p.parseParts(if (p.dialect == .sqlite) 2 else 3);
    }

    /// The rest of a name that has at most `max` parts.
    fn parseParts(p: *Parser, max: usize) Error!void {
        var parts: usize = 1;
        while (p.tok.kind == .dot) : (parts += 1) {
            if (parts == max) return p.fail("a name with fewer parts");
            p.advance();
            switch (p.tok.kind) {
                .word => if (p.dialect == .sqlite and p.isReserved(p.tok.keyword)) return p.fail("a name") else p.advance(),
                .quoted, .hole => p.advance(),
                .lbrace => if (p.dialect == .clickhouse) try p.parseBalanced() else return p.fail("a name"),
                .number => if (p.dialect == .clickhouse) p.advance() else return p.fail("a name"),
                else => return p.fail("a name"),
            }
        }
    }

    /// `name` or `schema.name`
    pub fn parseTableName(p: *Parser) Error!void {
        // {database:Identifier}.name
        if (p.dialect == .clickhouse and p.tok.kind == .lbrace) try p.parseBalanced() else try p.expectName("a table name");
        try p.parseParts(switch (p.dialect) {
            .postgres, .clickhouse => 3,
            .mysql, .sqlite => 2,
        });
    }

    fn parseNames(p: *Parser) Error!void {
        try p.expect(.lparen, "(");
        while (true) {
            try p.expectName("a column name");
            try p.parseDotted();
            if (!p.skip(.comma)) break;
        }
        try p.expect(.rparen, ")");
    }

    fn atAlias(p: *const Parser) bool {
        return switch (p.tok.kind) {
            .quoted, .hole => true,
            .string => p.dialect == .mysql or p.dialect == .sqlite,
            .word => !p.isReserved(p.tok.keyword) and !not_alias.get(p.dialect).contains(p.tok.keyword),
            else => false,
        };
    }

    // --- Statements ----------------------------------------------------------

    fn parseStatements(p: *Parser) Error!void {
        while (true) {
            while (p.skip(.semicolon)) {}
            if (p.skip(.end)) return;
            try p.parseStatement();
            if (p.at(.end)) return;
            if (!p.skip(.semicolon)) return p.fail("the end of the statement");
        }
    }

    pub fn parseStatement(p: *Parser) Error!void {
        try p.enter();
        defer p.depth -= 1;
        // A fragment before the statement, such as a list of CTEs.
        while (p.tok.kind == .hole) p.advance();
        switch (p.tok.kind) {
            .lparen => return p.parseQuery(),
            .end => return,
            .word => {},
            // WITH a AS ({s})
            .rparen => return if (p.followsHole()) {} else p.fail("a statement"),
            else => return p.fail("a statement"),
        }
        switch (p.tok.keyword) {
            .SELECT, .VALUES, .TABLE => return p.parseQuery(),
            .FROM => if (p.dialect == .clickhouse) return p.parseQuery(),
            .WITH => {
                try p.parseWith();
                while (p.tok.kind == .hole) p.advance();
                return switch (p.tok.keyword) {
                    .INSERT, .REPLACE, .MERGE => if (p.dialect == .mysql) p.fail("SELECT, UPDATE or DELETE; WITH comes after the INSERT INTO table") else p.parseStatement(),
                    .UPDATE, .DELETE => p.parseStatement(),
                    else => p.parseQuery(),
                };
            },
            .INSERT => return p.parseInsert(),
            .REPLACE => if (p.is(&.{ .mysql, .sqlite })) return p.parseInsert(),
            .UPDATE => return p.parseUpdate(),
            .DELETE => return p.parseDelete(),
            .MERGE => if (p.dialect == .postgres) return p.parseMerge(),
            .EXPLAIN => return statements.parseExplain(p),
            else => {},
        }
        try statements.parse(p);
    }

    pub fn startsStatement(p: *const Parser) bool {
        return switch (p.tok.keyword) {
            .SELECT, .WITH, .INSERT, .UPDATE, .DELETE, .REPLACE, .VALUES, .CREATE, .MERGE, .TABLE, .EXECUTE, .DECLARE => true,
            else => p.tok.kind == .lparen,
        };
    }

    pub fn startsQuery(p: *const Parser, tok: Token) bool {
        return switch (tok.keyword) {
            .SELECT, .WITH => true,
            // In MySQL, VALUES(a) is a function of ON DUPLICATE KEY UPDATE.
            .VALUES => switch (p.dialect) {
                .mysql => p.after(tok).keyword == .ROW,
                // Also the name of a format and, in tests, of columns
                .clickhouse => p.after(tok).kind == .lparen,
                else => true,
            },
            .TABLE => p.is(&.{ .postgres, .mysql }),
            .EXPLAIN => p.dialect == .clickhouse and p.startsExplain(p.after(tok)),
            else => false,
        };
    }

    /// Whether `tok` can follow EXPLAIN, which is also the name of its column.
    fn startsExplain(p: *const Parser, tok: Token) bool {
        if (tok.keyword == .SELECT or tok.keyword == .WITH) return true;
        if (tok.kind != .word) return false;
        const next = p.after(tok);
        if (next.kind == .operator and p.sql[next.start] == '=') return true;
        for ([_][]const u8{ "AST", "SYNTAX", "PLAN", "PIPELINE", "ESTIMATE", "QUERY", "CURRENT" }) |word| {
            if (std.ascii.eqlIgnoreCase(word, p.sql[tok.start..tok.end])) return true;
        }
        return false;
    }

    /// The rest of a statement whose grammar is not checked.
    pub fn parseOutline(p: *Parser) Error!void {
        while (p.tok.kind != .end and p.tok.kind != .semicolon) try p.parseBalanced();
    }

    /// One token, or a parenthesised group whose commas separate something.
    pub fn parseBalanced(p: *Parser) Error!void {
        const close: Token.Kind = switch (p.tok.kind) {
            .lparen => .rparen,
            .lbracket => .rbracket,
            .lbrace => .rbrace,
            .rparen, .rbracket, .rbrace => return p.fail("an opening parenthesis before it"),
            .unknown, .unclosed => return p.fail("valid SQL"),
            .end, .semicolon => return p.fail("more SQL"),
            else => return p.advance(),
        };
        try p.enter();
        defer p.depth -= 1;
        p.advance();
        if (p.skipExactly(close)) return;
        while (true) {
            if (p.tok.kind == .comma or p.tok.kind == close) return p.fail("something between the commas");
            while (p.tok.kind != .comma and p.tok.kind != close) {
                if (p.tok.kind == .end or p.tok.kind == .semicolon) return p.fail("a closing parenthesis");
                try p.parseBalanced();
            }
            if (p.skipExactly(close)) return;
            p.advance();
            if (p.dialect == .clickhouse and p.skipExactly(close)) return;
        }
    }

    fn skipExactly(p: *Parser, kind: Token.Kind) bool {
        if (p.tok.kind != kind) return false;
        p.advance();
        return true;
    }

    fn parseInsert(p: *Parser) Error!void {
        const is_replace = p.tok.keyword == .REPLACE;
        p.advance();
        if (p.dialect == .sqlite and !is_replace and p.skipWord(.OR)) {
            if (!p.skipAny(&.{ .ABORT, .FAIL, .IGNORE, .REPLACE, .ROLLBACK })) return p.fail("IGNORE, REPLACE, ABORT, FAIL or ROLLBACK");
        }
        if (p.dialect == .mysql) {
            while (p.skipAny(&.{ .LOW_PRIORITY, .DELAYED, .HIGH_PRIORITY, .IGNORE })) {}
            _ = p.skipWord(.INTO);
        } else {
            try p.expectWord(.INTO);
        }
        if (p.dialect == .clickhouse) {
            if (p.skipWord(.TABLE)) {}
            if (p.skipWord(.FUNCTION)) {
                if (p.tok.keyword == .NULL) p.advance() else try p.expectName("a function name");
                try p.parseDotted();
                if (p.at(.lparen)) try p.parseBalanced();
                if (p.skipWords(.PARTITION, .BY)) try p.parseExpr();
                return p.parseInsertSource();
            }
        }
        const next = p.peek();
        if (p.dialect == .clickhouse and p.isReserved(p.tok.keyword) and (next.keyword == .VALUES or next.keyword == .SELECT or next.kind == .lparen)) {
            // A table can be called join.
            if (p.tok.keyword == .SELECT) return p.fail("a table name");
            p.advance();
        } else try p.parseTableName();
        if (p.dialect == .mysql and p.skipWord(.PARTITION)) try p.parseNames();
        if (p.is(&.{ .postgres, .sqlite }) and p.skipWord(.AS)) {
            try p.expectName("an alias");
        } else if (p.tok.kind == .hole) p.advance();
        return p.parseInsertSource();
    }

    fn parseInsertSource(p: *Parser) Error!void {
        var has_columns = false;
        if (p.at(.lparen)) {
            p.tok = p.find(.lparen, .none).?;
            has_columns = !p.startsQuery(p.peek()) and p.peek().kind != .lparen;
            if (has_columns) try p.parseInsertColumns();
        }
        if (p.dialect == .postgres and p.skipWord(.OVERRIDING)) {
            if (!p.skipAny(&.{ .SYSTEM, .USER })) return p.fail("SYSTEM or USER");
            try p.expectWord(.VALUE);
        }
        if (p.dialect == .clickhouse) {
            if (p.skipWord(.SETTINGS)) try p.parseSettings();
            if (p.skipWords(.FROM, .INFILE)) {
                if (p.tok.kind != .string) return p.fail("a file name");
                while (p.tok.kind != .end and p.tok.kind != .semicolon) p.advance();
                return;
            }
            // Rows in a format follow the statement itself.
            if (p.skipWord(.FORMAT)) {
                try p.expectName("a format");
                while (p.tok.kind != .end) p.advance();
                return;
            }
        }
        if ((!has_columns or p.dialect == .sqlite) and p.dialect != .mysql and p.skipWords(.DEFAULT, .VALUES)) {
            if (p.dialect == .sqlite) return p.parseReturning();
        } else if (!has_columns and p.dialect == .mysql and p.skipWord(.SET)) {
            try p.parseAssignments();
        } else if (p.atWord(.VALUES) or (p.dialect == .mysql and p.atWord(.VALUE))) {
            if (!p.skipWord(.VALUE)) try p.expectWord(.VALUES);
            try p.parseRows();
            if (p.dialect == .postgres) try p.parseQueryTail();
        } else if ((p.at(.end) or p.at(.semicolon)) and p.followsHole()) {
            if (p.tok.kind == .hole) p.advance();
        } else {
            if (!p.at(.lparen) and !p.atWord(.SELECT) and !p.atWord(.WITH) and !p.atWord(.TABLE) and
                !(p.dialect == .clickhouse and p.atWord(.FROM))) return p.fail("VALUES or SELECT");
            try p.parseQuery();
        }
        if (p.dialect == .mysql) {
            if (p.skipWord(.AS)) {
                try p.expectName("an alias");
                if (p.at(.lparen)) try p.parseNames();
            }
            if (p.skipWords(.ON, .DUPLICATE)) {
                try p.expectWord(.KEY);
                try p.expectWord(.UPDATE);
                try p.parseAssignments();
            }
        } else if (p.is(&.{ .postgres, .sqlite })) {
            while (p.skipWords(.ON, .CONFLICT)) {
                try p.parseConflict();
                if (p.dialect == .postgres) break;
            }
            // `FROM t ON CONFLICT (a)` was read as the condition of a join.
            if (p.dialect == .sqlite and p.tok.keyword == .DO) return p.fail("WHERE true before ON CONFLICT, which is otherwise a join condition");
        }
        try p.parseReturning();
    }

    /// A column to write to: a, a[1], a.b or a[1].b
    fn parseTargetColumn(p: *Parser) Error!void {
        try p.expectName("a column name");
        try p.parseDotted();
        try p.parseSubscripts();
        if (p.dialect == .postgres) while (p.tok.kind == .dot) {
            try p.parseDotted();
            try p.parseSubscripts();
        };
    }

    fn parseInsertColumns(p: *Parser) Error!void {
        p.advance();
        if (p.dialect == .mysql and p.skip(.rparen)) return;
        while (true) {
            // ClickHouse: (* EXCEPT (a)), (t.* EXCEPT (a)), (COLUMNS('x'))
            if (p.dialect == .clickhouse and !p.atOperator("*") and p.peek().kind != .lparen and p.after(p.peek()).kind != .operator) {
                try p.parseTargetColumn();
            } else if (p.dialect == .clickhouse) {
                if (!p.skipOperator("*")) try p.parsePrimary();
                try p.parseColumnModifiers();
            } else try p.parseTargetColumn();
            if (!p.skip(.comma)) break;
            if (p.dialect == .clickhouse and p.tok.kind == .rparen) break;
        }
        try p.expect(.rparen, ") after the columns");
    }

    /// The rows after VALUES.
    fn parseRows(p: *Parser) Error!void {
        const takes_maps = p.takes_maps;
        defer p.takes_maps = takes_maps;
        p.takes_maps = true;
        while (true) {
            if (p.dialect == .mysql) _ = p.skipWord(.ROW);
            try p.expect(.lparen, "a row in parentheses");
            if (!(p.dialect == .mysql and p.skip(.rparen))) {
                while (true) {
                    try p.parseValue();
                    if (!p.skip(.comma)) break;
                }
                try p.expect(.rparen, ", or )");
            }
            if (!p.skip(.comma)) {
                // ClickHouse also allows nothing between rows.
                if (p.dialect == .clickhouse and p.tok.kind == .lparen) continue;
                return;
            }
            if (p.dialect == .clickhouse and p.at(.end)) return;
        }
    }

    /// An expression or DEFAULT.
    fn parseValue(p: *Parser) Error!void {
        if (p.dialect != .sqlite and p.tok.keyword == .DEFAULT and p.peek().kind != .lparen) return p.advance();
        // MariaDB has IGNORE as a value.
        if (p.dialect == .mysql and p.tok.keyword == .IGNORE) return p.advance();
        return p.parseExpr();
    }

    fn parseConflict(p: *Parser) Error!void {
        if (p.skip(.lparen)) {
            try p.parseOrderItems();
            try p.expect(.rparen, ")");
            if (p.skipWord(.WHERE)) try p.parseExpr();
        } else if (p.dialect == .postgres and p.skipWords(.ON, .CONSTRAINT)) {
            try p.expectName("a constraint name");
        }
        try p.expectWord(.DO);
        if (p.skipWord(.NOTHING)) return;
        if (!p.skipWord(.UPDATE)) return p.fail("NOTHING or UPDATE");
        try p.expectWord(.SET);
        try p.parseAssignments();
        if (p.skipWord(.WHERE)) try p.parseExpr();
    }

    fn parseReturning(p: *Parser) Error!void {
        if (p.dialect == .clickhouse) return;
        if (!p.skipWord(.RETURNING)) return;
        // Postgres 18: RETURNING WITH (OLD AS o)
        if (p.dialect == .postgres and p.skipWord(.WITH)) {
            try p.expect(.lparen, "(");
            while (true) {
                if (!p.skipText("OLD") and !p.skipText("NEW")) try p.expect(.hole, "OLD or NEW");
                if (p.skipWord(.AS)) try p.expectName("a name");
                if (!p.skip(.comma)) break;
            }
            try p.expect(.rparen, ", or )");
        }
        try p.parseSelectItems();
    }

    pub fn parseAssignments(p: *Parser) Error!void {
        while (true) {
            if (p.is(&.{ .postgres, .sqlite }) and p.skip(.lparen)) {
                while (true) {
                    try p.parseTargetColumn();
                    if (!p.skip(.comma)) break;
                }
                try p.expect(.rparen, ")");
                try p.parseEquals();
                try p.parseRowValue();
            } else {
                const is_hole = p.tok.kind == .hole;
                try p.parseTargetColumn();
                // A hole may hold the whole assignment.
                if (!is_hole or p.tok.kind == .operator) {
                    try p.parseEquals();
                    try p.parseValue();
                }
            }
            if (!p.skip(.comma)) return;
        }
    }

    /// The values of (a, b) = (1, DEFAULT)
    fn parseRowValue(p: *Parser) Error!void {
        const first = p.tok;
        const open = if (first.keyword == .ROW) p.peek() else first;
        if (p.dialect != .postgres or open.kind != .lparen or p.startsQuery(p.after(open)) or p.after(open).kind == .lparen) return p.parseExpr();
        p.tok = open;
        p.advance();
        while (true) {
            try p.parseValue();
            if (!p.skip(.comma)) break;
        }
        try p.expect(.rparen, ", or )");
        try p.parsePostfix(first);
    }

    fn parseEquals(p: *Parser) Error!void {
        if (!p.skipOperator("=") and !(p.dialect == .mysql and p.skipOperator(":="))) return p.fail("=");
    }

    fn parseUpdate(p: *Parser) Error!void {
        p.advance();
        if (p.dialect == .sqlite and p.skipWord(.OR)) {
            if (!p.skipAny(&.{ .ABORT, .FAIL, .IGNORE, .REPLACE, .ROLLBACK })) return p.fail("IGNORE, REPLACE, ABORT, FAIL or ROLLBACK");
        }
        if (p.dialect == .mysql) {
            while (p.skipAny(&.{ .LOW_PRIORITY, .IGNORE })) {}
            try p.parseTables();
        } else {
            try p.parseTarget();
        }
        if (p.dialect == .clickhouse) try p.parseOnCluster();
        try p.expectWord(.SET);
        try p.parseAssignments();
        if (p.dialect == .clickhouse and p.skipWords(.IN, .PARTITION)) try p.parsePartition();
        if (p.is(&.{ .postgres, .sqlite }) and p.skipWord(.FROM)) try p.parseTables();
        try p.parseModifyTail();
    }

    /// The table of an UPDATE or DELETE.
    fn parseTarget(p: *Parser) Error!void {
        const is_only = p.dialect == .postgres and p.skipWord(.ONLY);
        try p.parseTableName();
        if (p.dialect == .postgres and !is_only) _ = p.skipOperator("*");
        if (p.skipWord(.AS)) {
            try p.expectName("an alias");
        } else if (p.tok.kind != .string and p.dialect != .sqlite and p.atAlias()) p.advance();
        if (p.tok.kind == .hole) p.advance();
        if (p.dialect == .sqlite) try p.parseIndexedBy();
    }

    fn parseIndexedBy(p: *Parser) Error!void {
        if (p.skipWords(.NOT, .INDEXED)) return;
        if (p.skipWords(.INDEXED, .BY)) try p.expectName("an index name");
    }

    fn parseModifyTail(p: *Parser) Error!void {
        if (p.skipWord(.WHERE)) {
            if (p.dialect == .postgres and p.skipWords(.CURRENT, .OF)) {
                try p.expectName("a cursor name");
            } else try p.parseExpr();
        }
        if (p.dialect == .sqlite) try p.parseReturning();
        if (p.is(&.{ .mysql, .sqlite })) {
            if (p.skipWords(.ORDER, .BY)) try p.parseOrderItems();
            if (p.skipWord(.LIMIT)) {
                try p.parseExpr();
                if (p.dialect == .sqlite and (p.skipWord(.OFFSET) or p.skip(.comma))) try p.parseExpr();
            }
        }
        if (p.dialect == .clickhouse and p.skipWord(.SETTINGS)) try p.parseSettings();
        // MySQL has no RETURNING, but MariaDB does.
        if (p.is(&.{ .postgres, .mysql })) try p.parseReturning();
    }

    /// ON CLUSTER name, in ClickHouse
    fn parseOnCluster(p: *Parser) Error!void {
        if (!p.skipWord(.ON)) return;
        if (!p.skipText("CLUSTER")) return p.fail("CLUSTER");
        try p.parseBalanced();
    }

    fn parseDelete(p: *Parser) Error!void {
        p.advance();
        if (p.dialect == .mysql) {
            // MariaDB: DELETE HISTORY FROM t BEFORE SYSTEM_TIME x
            if (p.atText(p.tok, "HISTORY") and p.peek().keyword == .FROM) {
                p.advance();
                p.advance();
                try p.parseDeletedTable();
                if (!p.skipWord(.BEFORE)) return;
                if (p.atText(p.tok, "SYSTEM_TIME")) p.advance();
                return p.parseTimePoint();
            }
            while (p.skipAny(&.{ .LOW_PRIORITY, .QUICK, .IGNORE })) {}
            if (!p.atWord(.FROM)) {
                // DELETE a, b FROM a JOIN b
                while (true) {
                    try p.parseDeletedTable();
                    if (!p.skip(.comma)) break;
                }
                try p.expectWord(.FROM);
                try p.parseTables();
                return p.parseModifyTail();
            }
            try p.expectWord(.FROM);
            try p.parseDeletedTable();
            if (p.skipWord(.PARTITION)) try p.parseNames();
            try p.parsePortion();
            if (p.at(.comma)) {
                while (p.skip(.comma)) try p.parseDeletedTable();
                try p.expectWord(.USING);
                try p.parseTables();
                return p.parseModifyTail();
            }
            if (p.skipWord(.AS)) {
                try p.expectName("an alias");
            } else if (p.tok.kind != .string and p.atAlias()) p.advance();
            if (p.skipWord(.USING)) try p.parseTables();
            return p.parseModifyTail();
        }
        try p.expectWord(.FROM);
        try p.parseTarget();
        if (p.dialect == .clickhouse) {
            try p.parseOnCluster();
            if (p.skipWords(.IN, .PARTITION)) try p.parsePartition();
        }
        if (p.dialect == .postgres and p.skipWord(.USING)) try p.parseTables();
        try p.parseModifyTail();
    }

    /// ClickHouse: `'2024'`, `ID 'x'`, `(1, 2)` or ALL
    pub fn parsePartition(p: *Parser) Error!void {
        if (p.skipWord(.ALL)) return;
        // ID is not a keyword.
        if (p.tok.kind == .word) switch (p.peek().kind) {
            .string, .param, .lbrace => p.advance(),
            else => {},
        };
        try p.parseOperands();
    }

    fn parseDeletedTable(p: *Parser) Error!void {
        try p.expectName("a table name");
        while (p.skip(.dot)) {
            if (!p.skipOperator("*")) try p.expectName("a name");
        }
    }

    fn parseMerge(p: *Parser) Error!void {
        p.advance();
        try p.expectWord(.INTO);
        try p.parseTarget();
        try p.expectWord(.USING);
        try p.parseJoined();
        try p.expectWord(.ON);
        try p.parseExpr();
        if (!p.atWord(.WHEN)) return p.fail("WHEN");
        while (p.skipWord(.WHEN)) {
            // Whether there is a row in the target table.
            var has_row = !p.skipWord(.NOT);
            try p.expectWord(.MATCHED);
            if (!has_row and p.skipWord(.BY)) {
                has_row = p.skipWord(.SOURCE);
                if (!has_row) try p.expectWord(.TARGET);
            }
            if (p.skipWord(.AND)) try p.parseExpr();
            try p.expectWord(.THEN);
            if (has_row and p.skipWord(.UPDATE)) {
                try p.expectWord(.SET);
                try p.parseAssignments();
            } else if (!has_row and p.skipWord(.INSERT)) {
                if (p.at(.lparen)) try p.parseNames();
                if (p.skipWord(.OVERRIDING)) {
                    if (!p.skipAny(&.{ .SYSTEM, .USER })) return p.fail("SYSTEM or USER");
                    try p.expectWord(.VALUE);
                }
                if (p.skipWords(.DEFAULT, .VALUES)) continue;
                try p.expectWord(.VALUES);
                try p.expect(.lparen, "(");
                while (true) {
                    try p.parseValue();
                    if (!p.skip(.comma)) break;
                }
                try p.expect(.rparen, ")");
            } else if (p.skipWord(.DO)) {
                try p.expectWord(.NOTHING);
            } else if (!has_row or !p.skipWord(.DELETE)) {
                return p.fail(if (has_row) "UPDATE, DELETE or DO NOTHING" else "INSERT or DO NOTHING");
            }
        }
        try p.parseReturning();
    }

    // --- Queries -------------------------------------------------------------

    fn parseWith(p: *Parser) Error!void {
        try p.expectWord(.WITH);
        // `recursive` can also be the name of a CTE.
        if (p.tok.keyword == .RECURSIVE and p.peek().keyword != .AS) p.advance();
        while (true) {
            if (p.dialect == .clickhouse) {
                try p.parseClickHouseCte();
            } else {
                const is_hole = p.tok.kind == .hole;
                try p.expectName("a name");
                if (p.at(.lparen)) try p.parseNames();
                if (!is_hole or p.atWord(.AS)) {
                    try p.expectWord(.AS);
                    if (p.dialect != .mysql) {
                        if (p.skipWord(.NOT)) {
                            try p.expectWord(.MATERIALIZED);
                        } else _ = p.skipWord(.MATERIALIZED);
                    }
                    try p.expect(.lparen, "(");
                    if (p.dialect == .postgres) try p.parseStatement() else try p.parseQuery();
                    try p.expect(.rparen, ")");
                    if (p.dialect == .postgres) try p.parseCteTail();
                    // MariaDB
                    if (p.dialect == .mysql and p.skipWord(.CYCLE)) {
                        try p.parseColumnNames();
                        try p.expectWord(.RESTRICT);
                    }
                }
            }
            if (!p.skip(.comma)) return;
        }
    }

    /// SEARCH and CYCLE
    fn parseCteTail(p: *Parser) Error!void {
        if (p.skipWord(.SEARCH)) {
            if (!p.skipText("DEPTH") and !p.skipText("BREADTH")) return p.fail("DEPTH or BREADTH");
            try p.expectWord(.FIRST);
            try p.expectWord(.BY);
            try p.parseColumnNames();
            try p.expectWord(.SET);
            try p.expectName("a column name");
        }
        if (!p.skipWord(.CYCLE)) return;
        try p.parseColumnNames();
        try p.expectWord(.SET);
        try p.expectName("a column name");
        if (p.skipWord(.TO)) {
            try p.parsePrimary();
            try p.expectWord(.DEFAULT);
            try p.parsePrimary();
        }
        try p.expectWord(.USING);
        try p.expectName("a column name");
    }

    fn parseColumnNames(p: *Parser) Error!void {
        while (true) {
            try p.expectName("a column name");
            if (!p.skip(.comma)) return;
        }
    }

    /// `name AS (query)`, or `expression AS name`.
    fn parseClickHouseCte(p: *Parser) Error!void {
        // name (a, b) AS (query)
        if (p.peek().kind == .lparen and p.atName()) {
            const after_columns = p.afterGroup(p.peek());
            if (after_columns.keyword == .AS and p.after(after_columns).kind == .lparen) {
                p.advance();
                try p.parseNames();
                p.advance();
                p.advance();
                try p.parseQuery();
                return p.expect(.rparen, ")");
            }
        }
        if (p.peek().keyword == .AS and p.atName()) {
            const third = p.after(p.peek());
            if (third.kind == .lparen) {
                p.advance();
                p.advance();
                if (p.startsQuery(p.peek()) or p.peek().kind == .lparen or p.peek().keyword == .FROM) {
                    p.advance();
                    try p.parseQuery();
                    return p.expect(.rparen, ")");
                }
                return p.parseBalanced();
            }
        }
        try p.parseExpr();
        if (p.skipWord(.AS)) try p.expectLabel();
    }

    /// A whole query: set operations, ORDER BY, LIMIT and so on.
    pub fn parseQuery(p: *Parser) Error!void {
        try p.enter();
        defer p.depth -= 1;
        if (p.dialect == .clickhouse and p.tok.keyword == .EXPLAIN) return statements.parseExplain(p);
        if (p.atWord(.WITH)) try p.parseWith();
        // SQLite: a VALUES list ends the query.
        const ends = p.dialect == .sqlite and p.atWord(.VALUES);
        try p.parseQueryTerm();
        if (ends and !p.atWord(.UNION) and !p.atWord(.INTERSECT) and !p.atWord(.EXCEPT)) return;
        try p.parseQueryTail();
    }

    /// What can follow the first SELECT of a query.
    fn parseQueryTail(p: *Parser) Error!void {
        while (try p.parseOneTail()) {}
    }

    /// Returns whether another part of a ClickHouse UNION follows.
    fn parseOneTail(p: *Parser) Error!bool {
        while (true) {
            const is_set_operation = p.skipWord(.UNION) or p.skipWord(.INTERSECT) or p.skipWord(.EXCEPT) or
                (p.dialect == .clickhouse and p.skipWord(.MINUS));
            if (!is_set_operation) break;
            if (!p.skipWord(.ALL) and p.dialect != .sqlite) _ = p.skipWord(.DISTINCT);
            if (p.dialect == .clickhouse and p.atWord(.WITH)) try p.parseWith();
            if (p.dialect == .sqlite and p.atWord(.VALUES)) {
                try p.parseQueryTerm();
                if (p.atWord(.ORDER) or p.atWord(.LIMIT)) return false;
                continue;
            }
            try p.parseQueryTerm();
        }
        if (p.skipWords(.ORDER, .BY)) try p.parseOrderItems();
        switch (p.dialect) {
            .postgres => try p.parsePostgresLimits(),
            .sqlite => if (p.skipWord(.LIMIT)) {
                try p.parseExpr();
                if (p.skipWord(.OFFSET) or p.skip(.comma)) try p.parseExpr();
            },
            .mysql => {
                if (p.skipWord(.LIMIT)) {
                    if (!p.atText(p.peek(), "EXAMINED")) try p.parseCount();
                    if (p.skipWord(.OFFSET) or p.skip(.comma)) try p.parseCount();
                    if (p.tok.keyword == .ROWS and p.atText(p.peek(), "EXAMINED")) {
                        p.advance();
                        p.advance();
                        try p.parseCount();
                    }
                } else try p.parseMariaDbLimits();
                if (p.skipWord(.INTO)) try p.parseInto();
                try p.parseLocking();
                if (p.skipWord(.INTO)) try p.parseInto();
            },
            .clickhouse => return p.parseClickHouseTail(),
        }
        return false;
    }

    /// The LIMIT of MySQL, which is not an expression.
    fn parseCount(p: *Parser) Error!void {
        switch (p.tok.kind) {
            .number, .param, .hole => p.advance(),
            else => return p.fail("a number or parameter"),
        }
    }

    /// OFFSET n ROWS FETCH FIRST n ROWS ONLY, which MySQL does not have.
    fn parseMariaDbLimits(p: *Parser) Error!void {
        if (p.skipWord(.OFFSET)) {
            try p.parseCount();
            if (!p.skipAny(&.{ .ROW, .ROWS })) return p.fail("ROWS");
        }
        if (p.skipWord(.FETCH)) try p.parseFetch();
    }

    /// From after FETCH
    fn parseFetch(p: *Parser) Error!void {
        if (!p.skipAny(&.{ .FIRST, .NEXT })) return p.fail("FIRST or NEXT");
        if (!p.atWord(.ROW) and !p.atWord(.ROWS)) try p.parseOperands();
        if (!p.skipAny(&.{ .ROW, .ROWS })) return p.fail("ROWS");
        if (!p.skipWord(.ONLY) and !p.skipWords(.WITH, .TIES)) return p.fail("ONLY or WITH TIES");
    }

    fn parsePostgresLimits(p: *Parser) Error!void {
        // Locking clauses may come before or after the others.
        try p.parseLocking();
        var limited = false;
        var skipped = false;
        while (true) {
            if (!limited and p.skipWord(.LIMIT)) {
                limited = true;
                if (!p.skipWord(.ALL)) try p.parseExpr();
            } else if (!skipped and p.skipWord(.OFFSET)) {
                skipped = true;
                try p.parseExpr();
                _ = p.skipAny(&.{ .ROW, .ROWS });
            } else if (!limited and p.skipWord(.FETCH)) {
                limited = true;
                try p.parseFetch();
            } else break;
        }
        try p.parseLocking();
    }

    /// FOR UPDATE and its variants.
    fn parseLocking(p: *Parser) Error!void {
        while (p.skipWord(.FOR)) {
            if (p.dialect == .postgres and p.skipWord(.NO)) {
                try p.expectWord(.KEY);
                try p.expectWord(.UPDATE);
            } else if (p.dialect == .postgres and p.skipWord(.KEY)) {
                try p.expectWord(.SHARE);
            } else if (p.dialect == .postgres and p.skipWords(.READ, .ONLY)) {
                return;
            } else if (!p.skipAny(&.{ .UPDATE, .SHARE })) return p.fail("UPDATE or SHARE");
            if (p.skipWord(.OF)) while (true) {
                try p.parseTableName();
                if (!p.skip(.comma)) break;
            };
            try p.parseLockWait();
        }
        if (p.dialect == .mysql and p.skipWords(.LOCK, .IN)) {
            try p.expectWord(.SHARE);
            try p.expectWord(.MODE);
            try p.parseLockWait();
        }
    }

    /// What to do with rows that are locked already
    fn parseLockWait(p: *Parser) Error!void {
        if (p.skipWord(.SKIP)) return p.expectWord(.LOCKED);
        if (p.skipWord(.NOWAIT)) return;
        // MariaDB
        if (p.dialect == .mysql and p.skipWord(.WAIT)) try p.parseCount();
    }

    fn parseClickHouseTail(p: *Parser) Error!bool {
        while (p.skipWord(.LIMIT)) {
            try p.parseExpr();
            if (p.skip(.comma) or p.skipWord(.OFFSET)) try p.parseExpr();
            if (p.skipWord(.BY)) try p.parseExprs();
            if (p.skipWords(.WITH, .TIES)) {}
        }
        if (p.skipWord(.OFFSET)) {
            try p.parseExpr();
            _ = p.skipAny(&.{ .ROW, .ROWS });
        }
        if (p.skipWord(.FETCH)) try p.parseFetch();
        if (p.skipWord(.SETTINGS)) try p.parseSettings();
        // The rest of UNION ALL, whose parts may have a tail of their own.
        if (p.atWord(.UNION) or p.atWord(.INTERSECT) or p.atWord(.EXCEPT)) return true;
        if (p.skipWord(.INTO)) {
            if (p.tok.kind != .hole) try p.expectWord(.OUTFILE) else p.advance();
            try p.parseText();
            if (!p.skipText("APPEND")) _ = p.skipWord(.TRUNCATE);
            if (p.skipWord(.AND) and !p.skipText("STDOUT")) return p.fail("STDOUT");
            if (p.skipText("COMPRESSION")) try p.parseText();
            if (p.skipText("LEVEL")) try p.parseOperands();
        }
        if (p.skipWord(.FORMAT)) {
            if (p.tok.kind != .word and !p.atName()) return p.fail("a format");
            p.advance();
        }
        if (p.skipWord(.SETTINGS)) try p.parseSettings();
        return false;
    }

    pub fn parseSettings(p: *Parser) Error!void {
        const takes_maps = p.takes_maps;
        defer p.takes_maps = takes_maps;
        p.takes_maps = true;
        while (true) {
            if (p.tok.kind == .word) p.advance() else try p.expectName("a setting");
            try p.parseDotted();
            try p.expectOperator("=");
            try p.parseOperands();
            if (!p.skip(.comma)) return;
        }
    }

    pub fn expectOperator(p: *Parser, op: []const u8) Error!void {
        if (!p.skipOperator(op)) return p.fail(op);
    }

    /// One side of a set operation.
    fn parseQueryTerm(p: *Parser) Error!void {
        if (p.skipWord(.SELECT)) return p.parseSelect();
        if (p.skipWord(.VALUES)) return p.parseRows();
        if (p.is(&.{ .postgres, .mysql }) and p.skipWord(.TABLE)) {
            _ = p.skipWord(.ONLY);
            return p.parseTableName();
        }
        if (p.dialect == .clickhouse and p.skipWord(.FROM)) {
            try p.parseTables();
            if (p.skipWord(.SELECT)) try p.parseSelect();
            return;
        }
        if (p.dialect != .sqlite and p.skip(.lparen)) {
            try p.parseQuery();
            return p.expect(.rparen, ")");
        }
        if (p.tok.kind == .hole) return p.advance();
        return p.fail("SELECT");
    }

    /// Whether there is text here that is not known, and was perhaps read as an alias.
    fn followsHole(p: *const Parser) bool {
        if (p.tok.kind == .hole) return true;
        const before = std.mem.trimEnd(u8, p.sql[0..p.tok.start], " \t\r\n");
        if (before.len < 2 or before[before.len - 1] != hole) return false;
        const previous = before[before.len - 2];
        return previous == '(' or tokenizer.isSpace(previous);
    }

    /// Reads from after SELECT up to ORDER BY.
    fn parseSelect(p: *Parser) Error!void {
        if (p.skipWord(.DISTINCT)) {
            if (p.is(&.{ .postgres, .clickhouse }) and p.skipWord(.ON)) try p.parseParens();
        } else _ = p.skipWord(.ALL);
        if (p.dialect == .mysql) while (p.skipAny(&.{
            .DISTINCTROW,    .HIGH_PRIORITY, .STRAIGHT_JOIN,       .SQL_SMALL_RESULT,
            .SQL_BIG_RESULT, .SQL_NO_CACHE,  .SQL_CALC_FOUND_ROWS, .SQL_BUFFER_RESULT,
            .ALL,            .DISTINCT,      .SQL_CACHE,
        })) {};
        if (p.dialect == .clickhouse and p.skipWord(.TOP)) {
            p.advance();
            _ = p.skipWords(.WITH, .TIES);
        }
        // Postgres allows a SELECT without columns.
        const is_empty = p.dialect == .postgres and (p.at(.end) or p.at(.rparen) or p.at(.semicolon) or
            p.atWord(.FROM) or p.atWord(.WHERE) or p.atWord(.UNION));
        if (!is_empty or p.tok.kind == .hole) try p.parseSelectItems();
        if (p.is(&.{ .postgres, .mysql }) and p.skipWord(.INTO)) try p.parseInto();
        if (p.skipWord(.FROM)) try p.parseTables();
        if (p.dialect == .clickhouse) {
            if (p.skipWord(.PREWHERE)) try p.parseAliased();
        }
        if (p.skipWord(.WHERE)) try p.parseAliased();
        if (p.skipWords(.GROUP, .BY)) try p.parseGroupBy() else if (p.dialect == .clickhouse) p.skipGroupModifiers();
        if (p.skipWord(.HAVING)) try p.parseExpr();
        if (p.skipWord(.WINDOW)) while (true) {
            try p.expectName("a window name");
            try p.expectWord(.AS);
            try p.parseWindow();
            if (!p.skip(.comma)) break;
        };
        if (p.is(&.{ .clickhouse, .mysql }) and p.skipWord(.QUALIFY)) try p.parseExpr();
    }

    fn parseInto(p: *Parser) Error!void {
        if (p.dialect == .mysql) {
            if (p.skipWord(.DUMPFILE)) return p.parseText();
            if (p.skipWord(.OUTFILE)) return p.parseOutfile();
            if (p.tok.kind == .param) while (true) {
                if (p.tok.kind != .param and !p.atName()) return p.fail("a variable");
                p.advance();
                if (!p.skip(.comma)) return;
            };
            if (p.tok.kind != .hole) return p.fail("OUTFILE or a variable");
            while (p.tok.kind != .end and p.tok.kind != .semicolon and p.tok.keyword != .FROM and p.tok.keyword != .FOR) {
                try p.parseBalanced();
            }
            return;
        }
        _ = p.skipAny(&.{ .TEMPORARY, .TEMP, .UNLOGGED });
        _ = p.skipWord(.TABLE);
        try p.parseTableName();
    }

    /// The name of the file of SELECT ... INTO OUTFILE, and its format
    fn parseOutfile(p: *Parser) Error!void {
        try p.parseText();
        if (p.skipWords(.CHARACTER, .SET) and !p.skipWord(.BINARY)) try p.expectName("a character set");
        for ([_][]const u8{ "FIELDS", "COLUMNS", "LINES" }) |word| {
            if (!p.skipText(word)) continue;
            while (true) {
                if (!p.skipAny(&.{ .TERMINATED, .ENCLOSED, .ESCAPED, .STARTING })) {
                    if (!p.skipWords(.OPTIONALLY, .ENCLOSED)) break;
                }
                try p.expectWord(.BY);
                try p.parseText();
            }
        }
    }

    /// A string
    fn parseText(p: *Parser) Error!void {
        const ok = p.tok.kind == .string or p.tok.kind == .param or p.tok.kind == .hole or p.atDoubleQuoted();
        if (!ok) return p.fail("a string");
        p.advance();
    }

    fn parseSelectItems(p: *Parser) Error!void {
        while (true) {
            const is_star = p.skipOperator("*");
            if (is_star) {
                if (p.dialect == .clickhouse) {
                    // * ILIKE 'a%'
                    if (p.startsNegatable()) |keyword| {
                        _ = p.skipWord(.NOT);
                        p.advance();
                        try p.parseComparison(keyword);
                    }
                    try p.parseColumnModifiers();
                }
            } else {
                try p.parseExpr();
                if (p.dialect == .clickhouse) try p.parseColumnModifiers();
            }
            if (is_star and p.dialect != .clickhouse and p.tok.kind != .hole) {
                // All columns together have no alias, but a hole may hold more columns.
            } else if (p.skipWord(.AS)) {
                try p.expectLabel();
            } else if (p.atAlias() or (p.dialect == .postgres and p.atBareLabel())) p.advance();
            if (!p.skip(.comma)) return;
            // ClickHouse allows a comma before FROM.
            if (p.dialect == .clickhouse and p.atWord(.FROM)) return;
        }
    }

    /// Postgres takes most reserved words as a column alias even without AS.
    fn atBareLabel(p: *const Parser) bool {
        return switch (p.tok.keyword) {
            .ASC, .DESC, .TRUE, .FALSE, .NULL, .USER, .CHECK, .DEFAULT, .PRIMARY, .UNIQUE, .REFERENCES, .BOTH, .CASE, .COLUMN => true,
            else => false,
        };
    }

    /// `* EXCEPT (a) REPLACE (b AS c) APPLY f`
    fn parseColumnModifiers(p: *Parser) Error!void {
        while (true) {
            const next = p.peek().keyword;
            const query = if (p.peek().kind == .lparen) p.after(p.peek()) else p.peek();
            if (p.tok.keyword == .EXCEPT and !p.startsQuery(query) and query.kind != .lparen and next != .ALL and next != .DISTINCT) {
                p.advance();
                _ = p.skipWord(.STRICT);
                if (p.at(.lparen)) try p.parseParens() else if (p.tok.kind == .string) p.advance() else try p.expectName("a column name");
            } else if (p.tok.keyword == .REPLACE or p.tok.keyword == .APPLY) {
                p.advance();
                _ = p.skipWord(.STRICT);
                if (p.at(.lparen)) try p.parseParens() else try p.parseExpr();
            } else return;
        }
    }

    fn parseGroupBy(p: *Parser) Error!void {
        if (p.dialect == .postgres) {
            if (p.skipWord(.ALL)) {
                if (!p.atExpr()) return;
            } else _ = p.skipWord(.DISTINCT);
        }
        if (p.dialect == .clickhouse and p.skipWord(.ALL)) {} else while (true) {
            const has_sets = p.is(&.{ .postgres, .clickhouse });
            if (has_sets and p.skipWords(.GROUPING, .SETS)) {
                try p.parseBalanced();
            } else if (has_sets and p.tok.kind == .lparen and p.peek().kind == .rparen) {
                p.advance();
                p.advance();
            } else {
                try p.parseAliased();
                if (p.dialect == .clickhouse) try p.parseColumnModifiers();
                if (p.dialect == .mysql) _ = p.skipAny(&.{ .ASC, .DESC });
            }
            if (!p.skip(.comma)) break;
        }
        if (p.dialect == .mysql) _ = p.skipWords(.WITH, .ROLLUP);
        if (p.dialect == .clickhouse) p.skipGroupModifiers();
    }

    fn skipGroupModifiers(p: *Parser) void {
        while (p.skipWords(.WITH, .ROLLUP) or p.skipWords(.WITH, .CUBE) or p.skipWords(.WITH, .TOTALS)) {}
    }

    pub fn parseOrderItems(p: *Parser) Error!void {
        while (true) {
            if (!(p.dialect == .clickhouse and p.skipWord(.ALL))) try p.parseAliased();
            if (p.dialect == .postgres and p.skipWord(.USING)) {
                if (p.tok.kind != .operator) return p.fail("an operator");
                p.advance();
            } else if (p.dialect == .postgres and p.tok.kind == .word and p.tok.keyword == .none) {
                // ON CONFLICT (a text_pattern_ops)
                p.advance();
            }
            if (!p.skipAny(&.{ .ASC, .DESC }) and p.dialect == .clickhouse) _ = p.skipAny(&.{ .ASCENDING, .DESCENDING });
            if (p.dialect != .mysql and p.skipWord(.NULLS)) {
                if (!p.skipAny(&.{ .FIRST, .LAST })) return p.fail("FIRST or LAST");
            }
            if (p.dialect == .clickhouse) {
                if (p.skipWord(.COLLATE)) p.advance();
                if (p.skipWords(.WITH, .FILL)) {
                    while (p.skipAny(&.{ .FROM, .TO, .STEP, .STALENESS })) try p.parseExpr();
                }
            }
            if (!p.skip(.comma)) break;
        }
        if (p.dialect == .clickhouse and p.skipWord(.INTERPOLATE)) {
            if (p.at(.lparen)) try p.parseBalanced();
        }
    }

    // --- Tables --------------------------------------------------------------

    fn parseTables(p: *Parser) Error!void {
        while (true) {
            try p.parseJoined();
            if (!p.skip(.comma)) return;
        }
    }

    /// A table and everything joined to it.
    fn parseJoined(p: *Parser) Error!void {
        try p.enter();
        defer p.depth -= 1;
        try p.parseTable();
        // SQLite takes a condition even here.
        if (p.dialect == .sqlite) _ = try p.parseJoinCondition();
        while (try p.parseJoin()) {}
    }

    fn parseJoin(p: *Parser) Error!bool {
        try p.enter();
        defer p.depth -= 1;
        if (p.dialect == .clickhouse) {
            if (p.skipWords(.ARRAY, .JOIN) or (p.atWord(.LEFT) and p.peek().keyword == .ARRAY)) {
                if (p.skipWord(.LEFT)) {
                    p.advance();
                    try p.expectWord(.JOIN);
                }
                try p.parseSelectItems();
                return true;
            }
            _ = p.skipAny(&.{ .GLOBAL, .LOCAL });
            while (p.skipAny(&.{ .ANY, .ALL, .ASOF, .SEMI, .ANTI, .PASTE })) {}
        }
        // What the join needs to say about its condition.
        var condition: enum { required, optional, none } = .required;
        if (p.dialect == .mysql and p.skipWord(.STRAIGHT_JOIN)) {
            condition = .optional;
        } else {
            const natural = p.skipWord(.NATURAL);
            if (p.skipWord(.CROSS)) {
                condition = if (p.dialect == .mysql or p.dialect == .sqlite) .optional else .none;
            } else if (p.skipWord(.INNER)) {
                if (p.dialect == .mysql) condition = .optional;
                if (p.dialect == .clickhouse) while (p.skipAny(&.{ .ANY, .ALL, .ASOF, .SEMI, .ANTI })) {};
            } else if (p.skipAny(&.{ .LEFT, .RIGHT }) or (p.dialect != .mysql and p.skipWord(.FULL))) {
                _ = p.skipWord(.OUTER);
                if (p.dialect == .clickhouse) while (p.skipAny(&.{ .ANY, .ALL, .ASOF, .SEMI, .ANTI, .OUTER })) {};
            } else if (p.dialect == .mysql and p.atWord(.FULL)) {
                return p.fail("LEFT or RIGHT, as MySQL has no FULL JOIN");
            } else if (!p.atWord(.JOIN)) {
                return if (natural) p.fail("JOIN") else false;
            } else if (p.dialect == .mysql) condition = .optional;
            if (natural) condition = .none;
            if (p.dialect == .sqlite and condition == .required) condition = .optional;
            if (p.dialect == .clickhouse) condition = .optional;
            try p.expectWord(.JOIN);
        }
        try p.parseTable();
        if (condition == .none) return true;
        if (try p.parseJoinCondition()) return true;
        // `a JOIN b JOIN c ON ... ON ...`
        if (p.is(&.{ .postgres, .mysql })) {
            while (try p.parseJoin()) if (try p.parseJoinCondition()) return true;
        }
        if (condition == .required) return p.fail("ON or USING");
        return true;
    }

    fn parseJoinCondition(p: *Parser) Error!bool {
        if (p.skipWord(.ON)) {
            try p.parseExpr();
            return true;
        }
        if (!p.skipWord(.USING)) return false;
        if (p.dialect == .clickhouse) {
            // USING a, b or USING (a, b AS c)
            if (p.at(.lparen)) try p.parseParens() else try p.parseExprs();
        } else try p.parseNames();
        if (p.dialect == .postgres and p.skipWord(.AS)) try p.expectName("an alias");
        return true;
    }

    fn parseTable(p: *Parser) Error!void {
        try p.enter();
        defer p.depth -= 1;
        const lateral = p.dialect != .sqlite and p.skipWord(.LATERAL);
        // MySQL does not name a join in parentheses.
        var takes_alias = true;
        var is_hole = false;
        if (p.tok.kind == .lparen) {
            p.advance();
            // MariaDB has VALUES without ROW.
            const is_values = p.dialect == .mysql and p.tok.keyword == .VALUES and p.peek().kind == .lparen;
            if (is_values or p.startsSubquery()) {
                try p.parseQuery();
            } else {
                takes_alias = p.dialect != .mysql or p.tok.kind == .hole;
                if (p.dialect == .postgres) {
                    const is_join = p.tok.kind == .hole or p.tok.kind == .lparen;
                    try p.parseTable();
                    if (!try p.parseJoin() and !is_join) return p.fail("JOIN");
                    while (try p.parseJoin()) {}
                } else try p.parseTables();
            }
            try p.expect(.rparen, ")");
        } else if (p.dialect == .mysql and p.tok.kind == .lbrace and p.atText(p.peek(), "OJ")) {
            // {OJ a LEFT JOIN b ON ...}
            p.advance();
            p.advance();
            try p.parseJoined();
            return p.expect(.rbrace, "}");
        } else if (lateral and p.dialect == .mysql) {
            return p.fail("a subquery");
        } else if (p.dialect == .postgres and p.skipWords(.ROWS, .FROM)) {
            try p.parseRowsFrom();
            if (p.skipWord(.WITH)) try p.expectWord(.ORDINALITY);
        } else {
            const is_only = p.dialect == .postgres and !lateral and p.skipWord(.ONLY);
            const keyword = p.tok.keyword;
            is_hole = p.tok.kind == .hole;
            // Names of functions that are otherwise reserved.
            const is_function = switch (p.dialect) {
                .postgres => constants.contains(keyword) and !(keyword == .NULL or keyword == .TRUE or keyword == .FALSE),
                .mysql => keyword == .DUAL or keyword == .JSON_TABLE,
                .clickhouse => p.peek().kind == .lparen and p.tok.kind == .word,
                .sqlite => false,
            };
            if (is_function) p.advance() else try p.parseTableName();
            if (p.tok.kind == .lparen) {
                if (keyword == .JSON_TABLE or keyword == .XMLTABLE) {
                    try p.parseBalanced();
                } else if (p.dialect == .mysql and !is_hole) {
                    return p.fail("no function in place of a table");
                } else try p.parseCallArgs(.none);
                if (p.dialect == .postgres and p.skipWord(.WITH)) try p.expectWord(.ORDINALITY);
            }
            if (p.dialect == .postgres and !is_only) _ = p.skipOperator("*");
            if (p.dialect == .mysql) {
                if (p.skipWord(.PARTITION)) try p.parseNames();
            }
        }
        if (p.dialect == .mysql) {
            if (p.tok.keyword == .FOR and p.atText(p.peek(), "SYSTEM_TIME")) try p.parseSystemTime();
            try p.parsePortion();
        }
        if (p.dialect == .clickhouse) _ = p.skipWord(.FINAL);
        if (!takes_alias) return;
        if (p.skipWord(.AS)) {
            if (p.tok.kind == .lparen and p.dialect == .postgres) return p.parseAliasColumns();
            try p.expectTableAlias();
            if (p.tok.kind == .lparen) try p.parseAliasColumns();
        } else if (p.atAlias()) {
            p.advance();
            if (p.tok.kind == .lparen) try p.parseAliasColumns();
        }
        switch (p.dialect) {
            .postgres => if (p.skipWord(.TABLESAMPLE)) {
                try p.expectName("a sampling method");
                try p.parseParens();
                if (p.skipWord(.REPEATABLE)) try p.parseParens();
            },
            .sqlite => try p.parseIndexedBy(),
            .mysql => while (p.skipAny(&.{ .USE, .FORCE, .IGNORE })) {
                if (!p.skipAny(&.{ .INDEX, .KEY })) return p.fail("INDEX");
                if (p.skipWord(.FOR)) {
                    if (!p.skipWord(.JOIN)) {
                        if (!p.skipWords(.ORDER, .BY) and !p.skipWords(.GROUP, .BY)) return p.fail("JOIN, ORDER BY or GROUP BY");
                    }
                }
                try p.parseBalanced();
            },
            .clickhouse => {
                _ = p.skipWord(.FINAL);
                if (p.skipWord(.SAMPLE)) {
                    try p.parseOperands();
                    if (p.skipWord(.OFFSET)) try p.parseOperands();
                }
            },
        }
    }

    /// `(a, b)` after an alias; Postgres also takes `(a int, b text)`.
    /// The functions of ROWS FROM (f(1) AS (a int), g(2))
    fn parseRowsFrom(p: *Parser) Error!void {
        try p.expect(.lparen, "(");
        while (true) {
            try p.expectName("a function");
            try p.parseDotted();
            if (p.tok.kind == .lparen) try p.parseCallArgs(.none);
            if (p.skipWord(.AS)) try p.parseAliasColumns();
            if (!p.skip(.comma)) break;
        }
        try p.expect(.rparen, ", or )");
    }

    /// The time of a versioned table in MariaDB: FOR SYSTEM_TIME AS OF x
    fn parseSystemTime(p: *Parser) Error!void {
        p.advance();
        p.advance();
        if (p.skipWord(.ALL)) return;
        if (p.skipWord(.AS)) {
            try p.expectWord(.OF);
            return p.parseTimePoint();
        }
        const ends_with: Keyword = if (p.skipWord(.BETWEEN)) .AND else if (p.skipWord(.FROM)) .TO else return p.fail("AS OF, BETWEEN, FROM or ALL");
        try p.parseTimePoint();
        try p.expectWord(ends_with);
        try p.parseTimePoint();
    }

    /// The period that UPDATE and DELETE are limited to in MariaDB
    fn parsePortion(p: *Parser) Error!void {
        if (p.tok.keyword != .FOR or !p.atText(p.peek(), "PORTION")) return;
        p.advance();
        p.advance();
        try p.expectWord(.OF);
        try p.expectName("a period");
        try p.expectWord(.FROM);
        try p.parseOperands();
        try p.expectWord(.TO);
        try p.parseOperands();
    }

    fn parseTimePoint(p: *Parser) Error!void {
        // TIMESTAMP '2026-01-01' is also a value of its own.
        if (p.tok.keyword == .TRANSACTION or p.tok.keyword == .TIMESTAMP and p.peek().kind != .lparen) p.advance();
        try p.parseOperands();
    }

    fn parseAliasColumns(p: *Parser) Error!void {
        if (p.dialect == .sqlite) return p.fail("no column names, which SQLite does not take here");
        try p.expect(.lparen, "(");
        while (true) {
            try p.expectName("a column name");
            if (p.dialect == .postgres and !p.at(.comma) and !p.at(.rparen)) {
                try p.parseType();
                if (p.skipWord(.COLLATE)) try p.parseTableName();
            }
            if (!p.skip(.comma)) break;
        }
        try p.expect(.rparen, ")");
    }

    fn expectTableAlias(p: *Parser) Error!void {
        if (p.dialect == .mysql or p.dialect == .sqlite) return p.expectLabel();
        return p.expectName("an alias");
    }

    /// Whether the parenthesis just opened holds a query, perhaps in more of them.
    fn startsSubquery(p: *Parser) bool {
        var tok = p.tok;
        while (tok.kind == .lparen) tok = p.after(tok);
        // SQLite has no parentheses around the parts of a query.
        if (tok.start == p.tok.start or p.dialect == .sqlite) return p.startsQuery(p.tok) or (p.dialect == .clickhouse and p.tok.keyword == .FROM);
        if (!p.startsQuery(tok)) return false;
        // `((SELECT 1) UNION SELECT 2)` or `((SELECT 1) AS a JOIN b)`
        const next = p.afterGroup(p.tok);
        return switch (next.keyword) {
            .UNION, .INTERSECT, .EXCEPT, .ORDER, .LIMIT, .OFFSET, .FETCH => true,
            else => next.kind == .rparen or next.kind == .end,
        };
    }

    /// Whether the parenthesis at `open` contains several items.
    fn isList(p: *const Parser, open: Token) bool {
        const end = p.afterGroup(open);
        var tok = p.after(open);
        while (tok.start < end.start) tok = switch (tok.kind) {
            .comma => return true,
            .lparen => p.afterGroup(tok),
            else => p.after(tok),
        };
        return false;
    }

    /// The token after the parenthesis that closes the one at `open`.
    pub fn afterGroup(p: *const Parser, open: Token) Token {
        var depth: usize = 0;
        var tok = open;
        while (tok.kind != .end and tok.kind != .unclosed) {
            if (tok.kind == .lparen) depth += 1;
            if (tok.kind == .rparen) depth -= 1;
            tok = p.after(tok);
            if (depth == 0) break;
        }
        return tok;
    }

    // --- Expressions ---------------------------------------------------------

    fn parseExprs(p: *Parser) Error!void {
        while (true) {
            try p.parseAliased();
            if (!p.skip(.comma)) return;
            // ClickHouse: (1,) is a tuple.
            if (p.dialect == .clickhouse and p.tok.kind == .rparen) return;
        }
    }

    /// An expression, which can have an alias anywhere in ClickHouse.
    fn parseAliased(p: *Parser) Error!void {
        try p.parseExpr();
        if (p.dialect == .clickhouse and p.skipWord(.AS)) try p.expectLabel();
    }

    pub fn parseParens(p: *Parser) Error!void {
        try p.expect(.lparen, "(");
        try p.parseExprs();
        try p.expect(.rparen, ")");
    }

    /// Precedence is not relevant here, except that the AND of a BETWEEN is
    /// not the logical one.
    pub fn parseExpr(p: *Parser) Error!void {
        try p.enter();
        defer p.depth -= 1;
        while (true) {
            while (p.skipWord(.NOT) or (p.dialect != .postgres and p.skipOperator("!"))) {}
            try p.parsePredicate();
            if (p.skipAny(&.{ .AND, .OR })) continue;
            if (p.is(&.{ .mysql, .clickhouse }) and p.skipWord(.XOR)) continue;
            // ClickHouse: condition ? a : b
            if (p.dialect == .clickhouse and p.tok.kind == .param and p.tokText()[0] == '?') {
                p.advance();
                try p.parseExpr();
                try p.expect(.colon, ":");
                continue;
            }
            return;
        }
    }

    /// An operand and everything that can follow one, except AND and OR.
    fn parsePredicate(p: *Parser) Error!void {
        try p.parseOperands();
        while (true) {
            if (p.skipWord(.IS)) {
                try p.parseIs();
            } else if (p.is(&.{ .postgres, .sqlite }) and p.skipAny(&.{ .ISNULL, .NOTNULL })) {
                // A complete test.
            } else if (p.dialect == .sqlite and p.skipWords(.NOT, .NULL)) {
                // The same as NOTNULL.
            } else if (p.startsNegatable()) |keyword| {
                _ = p.skipWord(.NOT);
                p.advance();
                try p.parseComparison(keyword);
            } else if (p.dialect == .clickhouse and (p.peek().keyword == .IN or p.peek().keyword == .NOT) and p.skipWord(.GLOBAL)) {
                _ = p.skipWord(.NOT);
                try p.expectWord(.IN);
                try p.parseIn();
            } else return;
            // `a IS NULL = b`
            if (p.atBinary()) try p.parseMoreOperands();
        }
    }

    /// BETWEEN, IN, LIKE and the like, which NOT may precede.
    fn startsNegatable(p: *Parser) ?Keyword {
        if (p.tok.kind != .hole and p.tok.keyword == .none) return null;
        const tok = if (p.find(.word, .NOT)) |not| p.after(not) else blk: {
            var tok = p.tok;
            while (tok.kind == .hole) tok = p.after(tok);
            break :blk tok;
        };
        const ok = switch (tok.keyword) {
            .BETWEEN, .LIKE => true,
            // ClickHouse: UPDATE a = 1 IN PARTITION 'p'
            .IN => p.dialect != .clickhouse or p.after(tok).keyword != .PARTITION,
            .ILIKE => p.is(&.{ .postgres, .clickhouse }),
            .REGEXP => p.dialect != .postgres,
            .RLIKE => p.dialect == .mysql,
            .GLOB, .MATCH => p.dialect == .sqlite,
            .SIMILAR => p.dialect == .postgres and p.after(tok).keyword == .TO,
            .OVERLAPS => p.dialect == .postgres,
            .MEMBER => p.dialect == .mysql,
            else => false,
        };
        if (!ok) return null;
        while (p.tok.kind == .hole) p.advance();
        return tok.keyword;
    }

    fn parseComparison(p: *Parser, keyword: Keyword) Error!void {
        switch (keyword) {
            .BETWEEN => {
                if (p.dialect == .postgres) _ = p.skipAny(&.{ .SYMMETRIC, .ASYMMETRIC });
                try p.parseOperands();
                try p.expectWord(.AND);
                try p.parseOperands();
            },
            .IN => try p.parseIn(),
            .SIMILAR => {
                try p.expectWord(.TO);
                try p.parseOperands();
                if (p.skipWord(.ESCAPE)) try p.parseOperands();
            },
            .MEMBER => {
                _ = p.skipWord(.OF);
                try p.parseParens();
            },
            else => {
                try p.parseOperands();
                if (p.skipWord(.ESCAPE)) try p.parseOperands();
            },
        }
    }

    fn parseIn(p: *Parser) Error!void {
        if (p.skip(.lparen)) {
            if (p.startsSubquery()) {
                try p.parseQuery();
            } else if (!(p.is(&.{ .sqlite, .clickhouse }) and p.at(.rparen))) {
                if (p.at(.rparen) and p.tok.kind != .hole) return p.fail("a value");
                try p.parseExprs();
            }
            return p.expect(.rparen, ", or )");
        }
        // SQLite takes a table, ClickHouse also an array.
        return switch (p.dialect) {
            .sqlite => {
                try p.parseTableName();
                if (p.tok.kind == .lparen) try p.parseCallArgs(.none);
            },
            .clickhouse => p.parseOperands(),
            .postgres, .mysql => p.fail("("),
        };
    }

    fn parseIs(p: *Parser) Error!void {
        _ = p.skipWord(.NOT);
        if (p.dialect != .mysql and p.skipWords(.DISTINCT, .FROM)) return p.parseOperands();
        if (p.dialect == .sqlite) return p.parseOperands();
        if (p.skipAny(&.{ .NULL, .TRUE, .FALSE, .UNKNOWN })) return;
        if (p.dialect == .postgres) {
            if (p.skipAny(&.{ .NFC, .NFD, .NFKC, .NFKD })) return p.expectWord(.NORMALIZED);
            if (p.skipAny(&.{ .DOCUMENT, .NORMALIZED })) return;
            if (p.skipWord(.JSON)) {
                _ = p.skipAny(&.{ .VALUE, .ARRAY, .OBJECT, .SCALAR });
                if (p.skipAny(&.{ .WITH, .WITHOUT })) {
                    _ = p.skipWord(.UNIQUE);
                    _ = p.skipAny(&.{ .KEYS, .KEY });
                }
                return;
            }
        }
        return p.fail(if (p.dialect == .mysql) "NULL, TRUE, FALSE or UNKNOWN" else "NULL, TRUE, FALSE or DISTINCT FROM");
    }

    pub fn parseOperands(p: *Parser) Error!void {
        try p.parseOperand();
        try p.parseMoreOperands();
    }

    fn parseMoreOperands(p: *Parser) Error!void {
        var compared = false;
        while (p.atBinary()) {
            if (p.dialect == .postgres and p.atComparison()) {
                if (compared) return p.fail("parentheses around one of the comparisons");
                compared = true;
            }
            if (p.dialect == .mysql and (p.atOperator("->") or p.atOperator("->>"))) {
                p.advance();
                if (p.tok.kind != .string and p.tok.kind != .param and p.tok.kind != .hole) return p.fail("a JSON path in a string");
                p.advance();
                continue;
            }
            p.advance();
            // `a = NOT b`
            if (p.is(&.{ .sqlite, .clickhouse })) _ = p.skipWord(.NOT);
            try p.parseOperand();
        }
    }

    fn atComparison(p: *const Parser) bool {
        if (p.tok.kind != .operator) return false;
        for ([_][]const u8{ "=", "<", ">", "<=", ">=", "<>", "!=" }) |op| {
            if (std.mem.eql(u8, p.tokText(), op)) return true;
        }
        return false;
    }

    fn atBinary(p: *Parser) bool {
        switch (p.tok.kind) {
            .operator => {
                const op = p.tokText();
                if (op.len == 1) return switch (op[0]) {
                    '!' => false,
                    '~' => p.dialect == .postgres,
                    '^' => p.is(&.{ .postgres, .mysql }),
                    '&', '|' => p.dialect != .clickhouse,
                    else => true,
                };
                // Only after the name of an argument.
                if (std.mem.eql(u8, op, "=>")) return false;
                if (std.mem.eql(u8, op, ":=") or std.mem.eql(u8, op, "&&")) return p.dialect == .mysql or (p.dialect == .postgres and op[0] == '&');
                if (std.mem.eql(u8, op, "==")) return p.dialect != .mysql;
                if (std.mem.eql(u8, op, "<=>")) return p.dialect != .sqlite;
                if (std.mem.eql(u8, op, "->>")) return p.dialect != .clickhouse;
                if (std.mem.eql(u8, op, "<<") or std.mem.eql(u8, op, ">>")) return p.dialect != .clickhouse;
                return true;
            },
            .word => return switch (p.tok.keyword) {
                .DIV, .MOD => p.is(&.{ .mysql, .clickhouse }),
                .SOUNDS => if (p.dialect == .mysql and p.peek().keyword == .LIKE) blk: {
                    p.advance();
                    break :blk true;
                } else false,
                .OPERATOR => if (p.dialect == .postgres and p.peek().kind == .lparen) blk: {
                    // a OPERATOR(pg_catalog.=) b
                    var tok = p.after(p.peek());
                    while (tok.kind == .word or tok.kind == .quoted or tok.kind == .hole) {
                        const dot = p.after(tok);
                        if (dot.kind != .dot) break;
                        tok = p.after(dot);
                    }
                    if (tok.kind != .operator and tok.kind != .hole or p.after(tok).kind != .rparen) break :blk false;
                    p.tok = p.after(tok);
                    break :blk true;
                } else false,
                else => false,
            },
            // A printed operator: a {{ op }} b
            .hole => {
                var next = p.peek();
                while (next.kind == .hole) next = p.after(next);
                return switch (next.kind) {
                    .number, .param, .quoted, .lparen => true,
                    .string => p.dialect == .postgres or p.dialect == .clickhouse,
                    .word => !p.isReserved(next.keyword) and !not_alias.get(p.dialect).contains(next.keyword) and next.keyword == .none or
                        constants.contains(next.keyword) or next.keyword == .CASE or next.keyword == .CAST or next.keyword == .COALESCE,
                    else => false,
                };
            },
            else => return false,
        }
    }

    /// Whether an expression could start here.
    fn atExpr(p: *const Parser) bool {
        return switch (p.tok.kind) {
            .quoted, .number, .string, .param, .hole, .lparen, .lbracket, .lbrace, .operator => true,
            .word => !p.isReserved(p.tok.keyword) or p.isCallable(p.tok.keyword) or constants.contains(p.tok.keyword) or
                switch (p.tok.keyword) {
                    .CASE, .CAST, .EXISTS, .NOT, .ARRAY, .INTERVAL => true,
                    else => false,
                },
            else => false,
        };
    }

    fn parseOperand(p: *Parser) Error!void {
        try p.enter();
        defer p.depth -= 1;
        // ClickHouse: GROUP BY *, tuple(*)
        if (p.dialect == .clickhouse and p.skipOperator("*")) return p.parseColumnModifiers();
        while (p.tok.kind == .operator) {
            const op = p.tokText();
            const is_prefix = switch (op[0]) {
                '-', '+', '~' => true,
                '!' => p.dialect != .sqlite,
                '@', '|', '#' => p.dialect == .postgres,
                '?' => p.dialect == .postgres and op.len > 1,
                else => false,
            };
            if (!is_prefix or (op.len > 1 and p.dialect != .postgres)) return p.fail("a value");
            p.advance();
        }
        const first = p.tok;
        try p.parsePrimary();
        try p.parsePostfix(first);
    }

    fn parsePostfix(p: *Parser, first: Token) Error!void {
        switch (p.tok.kind) {
            .cast, .lbracket, .dot, .number => {},
            .word => if (p.tok.keyword != .COLLATE and p.tok.keyword != .AT) return,
            else => return,
        }
        // In Postgres, f(x)[1] and f(x).a need parentheses: (f(x))[1].
        var takes_fields = p.dialect != .postgres or switch (first.kind) {
            .lparen, .param, .hole => true,
            .word, .quoted => first.keyword != .ARRAY and first.keyword != .CASE and p.lastKind(first) != .rparen,
            else => false,
        };
        while (true) switch (p.tok.kind) {
            .cast => {
                if (!p.is(&.{ .postgres, .clickhouse })) return p.fail("no :: cast, which this dialect does not have");
                p.advance();
                try p.parseType();
                takes_fields = p.dialect != .postgres;
            },
            .lbracket => {
                if (!p.is(&.{ .postgres, .clickhouse })) return;
                if (!takes_fields) return p.fail("parentheses around the value before [");
                try p.parseSubscripts();
            },
            .dot => {
                // @@global.component.name
                if (p.dialect == .mysql and first.kind == .param) {
                    p.advance();
                    try p.expectName("a name");
                    continue;
                }
                if (!p.is(&.{ .postgres, .clickhouse })) return p.fail("no field access on this value");
                if (!takes_fields) return p.fail("parentheses around the value before .");
                p.advance();
                if (p.skipJsonPath()) continue;
                if (p.skipOperator("*")) return;
                // From the end of a tuple: (1, 2).-1
                if (p.dialect == .clickhouse) _ = p.skipOperator("-");
                switch (p.tok.kind) {
                    .word, .quoted, .hole, .number => p.advance(),
                    else => return p.fail("a field name"),
                }
            },
            .number => {
                // ClickHouse: tuple.1 is scanned as a number.
                if (p.dialect != .clickhouse or p.sql[p.tok.start] != '.') return;
                p.advance();
            },
            .word => switch (p.tok.keyword) {
                .COLLATE => {
                    if (p.dialect == .clickhouse) return;
                    p.advance();
                    if (p.tok.keyword == .BINARY or (p.dialect == .mysql and p.tok.kind == .string)) {
                        p.advance();
                    } else try p.expectName("a collation");
                    try p.parseDotted();
                },
                .AT => {
                    if (p.dialect != .postgres) return;
                    if (p.skipWords(.AT, .LOCAL)) continue;
                    if (!p.skipWords(.AT, .TIME)) return;
                    try p.expectWord(.ZONE);
                    try p.parseOperand();
                },
                else => return,
            },
            else => return,
        };
    }

    /// The kind of the token before the current one, which `first` is not after.
    pub fn lastKind(p: *const Parser, first: Token) Token.Kind {
        var last = first;
        var tok = p.after(first);
        while (tok.start < p.tok.start) : (tok = p.after(tok)) last = tok;
        return last.kind;
    }

    /// ClickHouse, after a dot: json.^a and json.a.:Int64
    fn skipJsonPath(p: *Parser) bool {
        if (p.dialect != .clickhouse) return false;
        if (p.tok.kind == .param and p.sql[p.tok.start] == ':') {
            p.advance();
            return true;
        }
        if (p.tok.kind != .colon and !p.atOperator("^")) return false;
        const next = p.peek();
        if (next.kind != .word and next.kind != .quoted) return false;
        p.advance();
        p.advance();
        return true;
    }

    /// `[1]`, `[1:2]`
    fn parseSubscripts(p: *Parser) Error!void {
        while (p.tok.kind == .lbracket) {
            p.advance();
            // ClickHouse: json.a[] is an array inside of JSON.
            if (p.dialect == .clickhouse and p.skipExactly(.rbracket)) continue;
            if (p.at(.rbracket) and p.tok.kind != .hole) return p.fail("an index");
            if (!p.at(.colon) and !p.at(.rbracket)) try p.parseExpr();
            if (p.skip(.colon)) {
                if (!p.at(.rbracket)) try p.parseExpr();
            } else if (p.tok.kind == .param and p.sql[p.tok.start] == ':') {
                p.advance(); // a[1:n] is scanned as 1 and the param :n
            }
            try p.expect(.rbracket, "]");
        }
    }

    pub fn parsePrimary(p: *Parser) Error!void {
        switch (p.tok.kind) {
            .number, .param => return p.advance(),
            .string => {
                p.advance();
                // Adjacent strings are one; Postgres wants them on separate lines.
                while (p.is(&.{ .postgres, .mysql }) and (p.tok.kind == .string or p.atDoubleQuoted())) {
                    if (p.dialect == .postgres and !p.followsNewline()) return;
                    p.advance();
                }
                // U&'!0041' UESCAPE '!'
                if (p.dialect == .postgres and p.skipWord(.UESCAPE)) try p.expect(.string, "a string");
                return;
            },
            .lparen => {
                p.advance();
                if (p.startsSubquery()) {
                    try p.parseQuery();
                } else if (p.dialect == .clickhouse and p.at(.rparen)) {
                    // An empty tuple or the parameters of a lambda.
                } else {
                    try p.parseExprs();
                }
                return p.expect(.rparen, ", or )");
            },
            .lbracket, .lbrace => {
                if (p.dialect != .clickhouse) return p.fail("a value");
                return p.parseCollection();
            },
            .quoted, .hole => {
                // "a" 'b' is a name and its alias, or one string in MySQL.
                const is_text = p.atDoubleQuoted();
                p.advance();
                if (is_text and (p.atDoubleQuoted() or p.tok.kind == .string)) {
                    while (p.atDoubleQuoted() or p.tok.kind == .string) p.advance();
                    return;
                }
                return p.parseReference(.none);
            },
            .word => {},
            else => return p.fail("a value"),
        }
        const keyword = p.tok.keyword;
        if (keyword == .none) return p.parseNamed();
        const next = p.peek();
        const calls = next.kind == .lparen;
        switch (keyword) {
            .CASE => return p.parseCase(),
            .CAST => if (calls) return p.parseCast(),
            .TREAT => if (calls and p.dialect == .postgres) return p.parseCast(),
            .CONVERT => if (calls and p.dialect == .mysql) return p.parseConvert(),
            .EXISTS => if (calls) {
                p.advance();
                p.advance();
                try p.parseQuery();
                return p.expect(.rparen, ")");
            },
            .ARRAY => if (p.dialect == .postgres) {
                p.advance();
                if (p.skip(.lparen)) {
                    try p.parseQuery();
                    return p.expect(.rparen, ")");
                }
                return p.parseArray();
            },
            .INTERVAL => if (try p.parseInterval()) return,
            .EXTRACT, .SUBSTRING, .SUBSTR, .POSITION, .TRIM, .OVERLAY => if (calls and p.dialect != .sqlite) return p.parseSpecialCall(),
            // In ClickHouse, any(x) is an aggregate function.
            .ANY, .ALL, .SOME => if (calls and p.is(&.{ .postgres, .mysql })) {
                p.advance();
                p.advance();
                if (p.startsSubquery()) {
                    try p.parseQuery();
                } else if (p.dialect == .mysql and p.tok.kind != .hole) {
                    return p.fail("a subquery");
                } else try p.parseExpr();
                return p.expect(.rparen, ")");
            },
            .MATCH => if (p.dialect == .mysql) return p.parseMatch(),
            .BINARY => if (p.dialect == .mysql) {
                p.advance();
                return p.parseOperand();
            },
            // Their arguments have a grammar of their own.
            .JSON_ARRAY, .JSON_ARRAYAGG, .JSON_OBJECT, .JSON_OBJECTAGG, .JSON_QUERY, .JSON_TABLE, .JSON_VALUE, .JSON_EXISTS, .JSON_SERIALIZE, .XMLELEMENT, .XMLFOREST, .XMLATTRIBUTES, .XMLPARSE, .XMLPI, .XMLROOT, .XMLSERIALIZE, .XMLEXISTS, .XMLTABLE => if (calls and p.is(&.{ .postgres, .mysql })) {
                p.advance();
                try p.parseBalanced();
                return p.parseCallTail();
            },
            .JSON => if (calls and p.dialect == .postgres) return p.parseJson(),
            // COLLATION FOR (a)
            .COLLATION => if (p.dialect == .postgres and next.keyword == .FOR) {
                p.advance();
                p.advance();
                return p.parseParens();
            },
            .ROW => if (calls) {
                p.advance();
                p.advance();
                if (p.skip(.rparen)) return;
                try p.parseExprs();
                return p.expect(.rparen, ")");
            },
            else => {},
        }
        if (calls and p.is(&.{ .postgres, .sqlite }) and keyword != .CURRENT_SCHEMA and keyword != .USER and
            constants.contains(keyword) and p.after(p.peek()).kind == .rparen)
        {
            p.advance();
            return p.fail("no parentheses, which this constant does not take");
        }
        if (constants.contains(keyword) and !calls) return if (keyword == .USER and p.dialect != .postgres)
            p.parseNamed()
        else {
            p.advance();
            if (p.tok.kind == .dot) try p.parseReference(.none);
        };
        // ClickHouse has the functions and(a, b) and or(a, b). With a single
        // argument they are more likely to be a forgotten condition.
        const is_logic = p.dialect == .clickhouse and calls and (keyword == .AND or keyword == .OR or keyword == .IN) and p.isList(next);
        if (p.isReserved(keyword) and !(calls and p.isCallable(keyword)) and !is_logic) return p.fail("a value");
        return p.parseNamed();
    }

    /// A column, a function call, or a typed literal such as DATE '2020-01-01'.
    /// Arrays, maps and {name:Type} parameters of ClickHouse
    fn parseCollection(p: *Parser) Error!void {
        if (p.skip(.lbracket)) {
            if (p.skip(.rbracket)) return;
            while (true) {
                try p.parseAliased();
                try p.parseColumnModifiers();
                if (!p.skip(.comma)) break;
            }
            return p.expect(.rbracket, ", or ]");
        }
        // `:name` without a space is read as one parameter.
        const second = p.after(p.peek()).kind;
        if (p.peek().kind == .word and (second == .colon or second == .param)) return p.parseBalanced();
        p.advance();
        if (!p.takes_maps and p.tok.kind != .hole and p.tok.kind != .param) return p.fail("a name, as in {name:Type}");
        if (p.skip(.rbrace)) return;
        while (true) {
            const is_hole = p.tok.kind == .hole;
            try p.parseExpr();
            if (p.tok.kind == .param and p.tokText()[0] == ':') {
                while (p.tok.kind != .comma and p.tok.kind != .rbrace and p.tok.kind != .end) try p.parseBalanced();
            } else if (!is_hole or p.at(.colon)) {
                try p.expect(.colon, "a colon");
                try p.parseExpr();
            }
            if (!p.skip(.comma)) break;
        }
        try p.expect(.rbrace, ", or }");
    }

    /// In MySQL, "text" is a string unless the mode says otherwise.
    fn atDoubleQuoted(p: *const Parser) bool {
        return p.dialect == .mysql and p.tok.kind == .quoted and p.sql[p.tok.start] == '"';
    }

    /// JSON('{}' FORMAT JSON WITH UNIQUE KEYS)
    fn parseJson(p: *Parser) Error!void {
        p.advance();
        p.advance();
        try p.parseExpr();
        if (p.skipWords(.FORMAT, .JSON) and p.skipText("ENCODING")) try p.expectName("an encoding");
        if (p.skipWords(.WITH, .UNIQUE) or p.skipWords(.WITHOUT, .UNIQUE)) _ = p.skipWord(.KEYS);
        try p.expect(.rparen, ")");
    }

    fn parseNamed(p: *Parser) Error!void {
        const name = p.tok;
        const keyword = name.keyword;
        // NEXT VALUE FOR sequence, only in MariaDB
        if (p.dialect == .mysql and p.peek().keyword == .VALUE and p.after(p.peek()).keyword == .FOR and (keyword == .NEXT or p.atText(name, "PREVIOUS"))) {
            for (0..3) |_| p.advance();
            return p.parseTableName();
        }
        p.advance();
        if (p.tok.kind == .string or p.atDoubleQuoted()) {
            switch (p.dialect) {
                .postgres => return p.advance(),
                .mysql, .clickhouse => switch (keyword) {
                    .DATE, .TIME, .TIMESTAMP => return p.advance(),
                    else => {},
                },
                .sqlite => {},
            }
        }
        // _utf8mb4 0x41
        if (p.dialect == .mysql and keyword == .none and p.sql[name.start] == '_' and (p.tok.kind == .string or p.tok.kind == .number or p.atDoubleQuoted())) {
            return p.parsePrimary();
        }
        if (p.dialect == .postgres) switch (keyword) {
            // double precision '1', timestamp with time zone 'x', numeric(3) 'x'
            .TIMESTAMP, .TIME => {
                const has_precision = p.tok.kind == .lparen;
                if (has_precision) try p.parseBalanced();
                if (p.tok.keyword != .WITH and p.tok.keyword != .WITHOUT) {
                    if (p.tok.kind == .string) p.advance() else if (has_precision) return p.fail("a string");
                    return p.parseReference(.none);
                }
                p.advance();
                try p.expectWord(.TIME);
                try p.expectWord(.ZONE);
                if (p.tok.kind != .string) return p.fail("a string");
                return p.advance();
            },
            else => {},
        };
        try p.parseReference(keyword);
    }

    /// What follows the first name of a column or function.
    fn parseReference(p: *Parser, name: Keyword) Error!void {
        // What is called, for the few functions with their own syntax.
        var function = name;
        while (p.tok.kind == .dot or (p.dialect == .clickhouse and p.tok.kind == .number and p.sql[p.tok.start] == '.')) {
            function = .none;
            if (p.tok.kind == .number) {
                p.advance();
                continue;
            }
            p.advance();
            if (p.skipJsonPath()) continue;
            if (p.skipOperator("*")) {
                const is_list = p.tok.kind != .dot and (p.is(&.{ .postgres, .clickhouse }) or !p.atBinary() and p.startsNegatable() == null);
                return if (!is_list) p.fail("a comma after *");
            }
            switch (p.tok.kind) {
                .word => if (p.dialect == .sqlite and p.isReserved(p.tok.keyword)) return p.fail("a name") else p.advance(),
                .quoted, .hole => p.advance(),
                .string => if (p.dialect == .sqlite) p.advance() else return p.fail("a name"),
                else => return p.fail("a name"),
            }
        }
        if (p.tok.kind != .lparen) return;
        try p.parseCallArgs(function);
        // ClickHouse: quantile(0.9)(x)
        if (p.dialect == .clickhouse and p.tok.kind == .lparen) try p.parseCallArgs(.none);
        // (numeric(3) 'x')
        if (p.dialect == .postgres and p.tok.kind == .string) return p.advance();
        try p.parseCallTail();
    }

    fn parseCallTail(p: *Parser) Error!void {
        if (p.skipWords(.WITHIN, .GROUP)) {
            try p.expect(.lparen, "(");
            if (!p.skipWords(.ORDER, .BY)) return p.fail("ORDER BY");
            try p.parseOrderItems();
            try p.expect(.rparen, ")");
        }
        if (p.tok.keyword == .FILTER and p.peek().kind == .lparen and p.dialect != .mysql) {
            p.advance();
            p.advance();
            try p.expectWord(.WHERE);
            try p.parseExpr();
            try p.expect(.rparen, ")");
        }
        if (p.dialect == .mysql and (p.skipWords(.FROM, .FIRST) or p.skipWords(.FROM, .LAST))) {}
        if (p.skipWords(.IGNORE, .NULLS) or p.skipWords(.RESPECT, .NULLS)) {}
        if (!p.skipWord(.OVER)) return;
        if (p.tok.kind == .lparen) return p.parseWindow();
        return p.expectName("a window");
    }

    /// Reads from the opening parenthesis of a call.
    fn parseCallArgs(p: *Parser, function: Keyword) Error!void {
        try p.expect(.lparen, "(");
        if (p.skipExactly(.rparen)) return;
        if (p.tok.kind == .operator and p.tokText().len == 1 and p.tokText()[0] == '*' and p.peek().kind == .rparen) {
            p.advance();
            return p.advance();
        }
        if (!p.skipWord(.DISTINCT)) _ = p.tok.keyword == .ALL and p.peek().kind != .lparen and p.skipWord(.ALL);
        if (p.startsQuery(p.tok) and p.dialect == .clickhouse) {
            try p.parseQuery();
            return p.expect(.rparen, ")");
        }
        while (true) {
            if (p.dialect == .postgres) _ = p.skipWord(.VARIADIC);
            // url('x', SETTINGS a = 1)
            if (p.dialect == .clickhouse and p.tok.keyword == .SETTINGS and p.peek().kind == .word) {
                p.advance();
                try p.parseSettings();
                break;
            }
            if (p.dialect == .clickhouse and p.tok.keyword == .ALL and p.tok.end < p.sql.len and p.peek().kind != .lparen) p.advance() else try p.parseExpr();
            if (p.dialect == .clickhouse) try p.parseColumnModifiers();
            if (p.dialect == .postgres and (p.skipOperator("=>") or p.skipOperator(":="))) {
                try p.parseExpr();
            } else if (p.dialect == .clickhouse and p.skipWord(.AS)) {
                try p.expectLabel();
            } else if (p.dialect == .mysql and p.skipWord(.AS)) {
                // WEIGHT_STRING(a AS CHAR(5)), COLUMN_GET(a, 'b' AS INT) or, for
                // a loadable function, the name of the argument
                if (p.tok.kind == .word and !cast_types.contains(p.tok.keyword)) try p.expectLabel() else try p.parseType();
            }
            if (!p.skip(.comma)) break;
        }
        // MySQL has one such function, MariaDB two.
        const sorts = p.dialect != .mysql or function == .GROUP_CONCAT or function == .JSON_ARRAYAGG;
        if (sorts and p.skipWords(.ORDER, .BY)) try p.parseOrderItems();
        if (p.dialect == .mysql) {
            if (p.skipWord(.SEPARATOR)) try p.parseText();
            // MariaDB
            if (sorts and p.skipWord(.LIMIT)) {
                try p.parseCount();
                if (p.skipWord(.OFFSET) or p.skip(.comma)) try p.parseCount();
            }
            if (p.skipWord(.USING) and !p.skipWord(.BINARY)) try p.expectLabel();
        }
        try p.expect(.rparen, ", or )");
    }

    fn parseCase(p: *Parser) Error!void {
        p.advance();
        if (!p.atWord(.WHEN)) try p.parseExpr();
        if (!p.atWord(.WHEN)) return p.fail("WHEN");
        while (p.skipWord(.WHEN)) {
            try p.parseExpr();
            try p.expectWord(.THEN);
            try p.parseExpr();
        }
        if (p.skipWord(.ELSE)) try p.parseExpr();
        try p.expectWord(.END);
    }

    fn parseCast(p: *Parser) Error!void {
        p.advance();
        p.advance();
        try p.parseExpr();
        if (p.dialect == .clickhouse and p.tok.keyword == .AS) {
            // CAST(x AS alias AS type)
            const next = p.after(p.peek());
            if (next.keyword == .AS or next.kind == .comma) {
                p.advance();
                try p.expectLabel();
            }
        }
        const has_zone = p.dialect == .mysql and p.skipWords(.AT, .TIME);
        if (has_zone) {
            try p.expectWord(.ZONE);
            _ = p.skipWord(.INTERVAL);
            if (p.tok.kind != .string and p.tok.kind != .quoted and p.tok.kind != .hole) return p.fail("a time zone");
            p.advance();
        }
        if (p.dialect == .clickhouse and p.skip(.comma)) {
            try p.parseAliased();
        } else {
            try p.expectWord(.AS);
            if (has_zone and p.tok.keyword != .DATETIME and p.tok.kind != .hole) return p.fail("DATETIME, the only type after a time zone");
            try p.parseType();
        }
        try p.expect(.rparen, ")");
    }

    /// CONVERT(x, type) and CONVERT(x USING charset)
    fn parseConvert(p: *Parser) Error!void {
        p.advance();
        p.advance();
        try p.parseExpr();
        if (p.skipWord(.USING)) {
            p.advance();
        } else {
            try p.expect(.comma, ", or USING");
            try p.parseType();
        }
        try p.expect(.rparen, ")");
    }

    fn parseArray(p: *Parser) Error!void {
        try p.enter();
        defer p.depth -= 1;
        try p.expect(.lbracket, "[");
        if (p.skip(.rbracket)) return;
        while (true) {
            // ARRAY[[1, 2], [3, 4]]
            if (p.tok.kind == .lbracket) try p.parseArray() else try p.parseExpr();
            if (!p.skip(.comma)) break;
        }
        try p.expect(.rbracket, ", or ]");
    }

    /// Returns false when `interval` is just a name.
    fn parseInterval(p: *Parser) Error!bool {
        const next = p.peek();
        switch (p.dialect) {
            .sqlite => return false,
            .postgres => {
                if (next.kind == .lparen) {
                    // interval(3) '1 second', unless it is a function call
                    return false;
                }
                if (next.kind != .string) return false;
                p.advance();
                p.advance();
                try p.parseIntervalFields();
                return true;
            },
            .mysql, .clickhouse => {
                const is_interval = switch (next.kind) {
                    .number, .string, .param, .quoted, .hole => true,
                    .word => switch (next.keyword) {
                        .none, .CAST, .CASE, .NULL => true,
                        else => p.isCallable(next.keyword) and p.after(next).kind == .lparen,
                    },
                    // Otherwise a function call, or a name and a minus.
                    .lparen => blk: {
                        var end = p.*;
                        end.tok = p.afterGroup(next);
                        if (end.tok.kind == .operator) break :blk !p.isList(next);
                        break :blk end.skipUnit();
                    },
                    .operator => blk: {
                        var end = p.*;
                        end.tok = p.after(p.after(next));
                        break :blk (p.sql[next.start] == '-' or p.sql[next.start] == '+') and end.skipUnit();
                    },
                    else => false,
                };
                if (!is_interval) return false;
                p.advance();
                try p.parseExpr();
                // ClickHouse: INTERVAL '1 day'
                if (!p.skipUnit() and !(p.dialect == .clickhouse and next.kind == .string)) return p.fail("a unit, such as DAY");
                return true;
            },
        }
    }

    fn skipUnit(p: *Parser) bool {
        if (p.tok.kind != .word) return false;
        const units = [_][]const u8{
            "MICROSECOND",        "SECOND",             "MINUTE",        "HOUR",           "DAY",            "WEEK",
            "MONTH",              "QUARTER",            "YEAR",          "DAY_HOUR",       "DAY_MINUTE",     "DAY_SECOND",
            "HOUR_MINUTE",        "HOUR_SECOND",        "MINUTE_SECOND", "YEAR_MONTH",     "NANOSECOND",     "MILLISECOND",
            "SECOND_MICROSECOND", "MINUTE_MICROSECOND", "SQL_TSI_DAY",   "SQL_TSI_HOUR",   "SQL_TSI_WEEK",   "SQL_TSI_MONTH",
            "HOUR_MICROSECOND",   "DAY_MICROSECOND",    "SQL_TSI_YEAR",  "SQL_TSI_SECOND", "SQL_TSI_MINUTE", "SQL_TSI_QUARTER",
        };
        var text = p.tokText();
        // ClickHouse also takes the plural, and a few short forms.
        if (p.dialect == .clickhouse) for ([_][]const u8{ "ns", "us", "ms", "s", "m", "h", "d", "w", "q", "y", "ss", "mi", "hh", "dd", "wk", "ww", "mm", "qq", "yy", "yyyy" }) |unit| {
            if (std.ascii.eqlIgnoreCase(text, unit)) {
                p.advance();
                return true;
            }
        };
        if (p.dialect == .clickhouse and text.len > 1 and text[text.len - 1] | 0x20 == 's') text.len -= 1;
        for (units) |unit| if (std.ascii.eqlIgnoreCase(text, unit)) {
            p.advance();
            return true;
        };
        return false;
    }

    /// YEAR TO MONTH, SECOND(3)
    fn parseIntervalFields(p: *Parser) Error!void {
        const units = [_]Keyword{ .YEAR, .MONTH, .DAY, .HOUR, .MINUTE, .SECOND };
        if (!p.skipAny(&units)) return;
        if (p.skipWord(.TO) and !p.skipAny(&units)) return p.fail("a unit of time");
        if (p.tok.kind == .lparen) try p.parseBalanced();
    }

    /// Functions whose arguments are separated by words.
    fn parseSpecialCall(p: *Parser) Error!void {
        const keyword = p.tok.keyword;
        p.advance();
        p.advance();
        if (keyword == .EXTRACT) {
            if (p.peek().keyword == .FROM) {
                p.advance();
                p.advance();
            }
        }
        if (keyword == .TRIM) {
            _ = p.skipAny(&.{ .LEADING, .TRAILING, .BOTH });
            _ = p.skipWord(.FROM);
        }
        while (true) {
            if (keyword == .POSITION) try p.parseOperands() else try p.parseExpr();
            if (p.dialect == .clickhouse and p.skipWord(.AS)) try p.expectLabel();
            const more = p.skip(.comma) or p.skipAny(&.{ .FROM, .FOR, .IN, .PLACING, .SIMILAR, .ESCAPE });
            if (!more) break;
        }
        try p.expect(.rparen, ", or )");
        if (keyword != .TRIM) try p.parseCallTail();
    }

    /// MATCH (a, b) AGAINST ('x' IN BOOLEAN MODE)
    fn parseMatch(p: *Parser) Error!void {
        p.advance();
        if (p.at(.lparen)) try p.parseParens() else while (true) {
            try p.expectName("a column name");
            try p.parseDotted();
            if (!p.skip(.comma)) break;
        }
        try p.expectWord(.AGAINST);
        try p.expect(.lparen, "(");
        try p.parseOperands();
        if (p.skipWord(.IN)) {
            if (p.skipWord(.BOOLEAN)) {
                try p.expectWord(.MODE);
            } else if (p.skipWords(.NATURAL, .LANGUAGE)) {
                try p.expectWord(.MODE);
            } else return p.fail("BOOLEAN MODE or NATURAL LANGUAGE MODE");
        }
        if (p.skipWords(.WITH, .QUERY)) try p.expectWord(.EXPANSION);
        try p.expect(.rparen, ")");
    }

    /// The parentheses after OVER or WINDOW name AS.
    fn parseWindow(p: *Parser) Error!void {
        try p.expect(.lparen, "(");
        const starts_clause = switch (p.tok.keyword) {
            .PARTITION, .ORDER, .ROWS, .RANGE, .GROUPS => true,
            else => false,
        };
        if (!starts_clause and p.atName()) p.advance();
        if (p.skipWords(.PARTITION, .BY)) try p.parseExprs();
        if (p.skipWords(.ORDER, .BY)) try p.parseOrderItems();
        if (p.skipAny(&.{ .ROWS, .RANGE, .GROUPS })) {
            const has_end = p.skipWord(.BETWEEN);
            try p.parseFrameBound(.PRECEDING);
            if (has_end) {
                try p.expectWord(.AND);
                try p.parseFrameBound(.FOLLOWING);
            }
            if (p.skipWord(.EXCLUDE)) {
                if (!p.skipWords(.CURRENT, .ROW) and !p.skipWords(.NO, .OTHERS) and !p.skipAny(&.{ .GROUP, .TIES })) {
                    return p.fail("CURRENT ROW, GROUP, TIES or NO OTHERS");
                }
            }
        }
        try p.expect(.rparen, ")");
    }

    /// A frame can only be unbounded in the given direction.
    fn parseFrameBound(p: *Parser, direction: Keyword) Error!void {
        if (p.skipWords(.CURRENT, .ROW)) return;
        if (p.skipWord(.UNBOUNDED)) return p.expectWord(direction);
        try p.parseOperands();
        if (!p.skipAny(&.{ .PRECEDING, .FOLLOWING })) return p.fail("PRECEDING or FOLLOWING");
    }

    pub fn parseType(p: *Parser) Error!void {
        if (p.dialect == .postgres) _ = p.skipWord(.SETOF);
        const keyword = p.tok.keyword;
        if (p.dialect == .mysql and p.tok.kind == .word and !cast_types.contains(keyword)) {
            return p.fail("a type that MySQL can cast to, such as CHAR, SIGNED, DECIMAL or DATETIME");
        }
        const is_word = p.tok.kind == .word and (p.dialect == .mysql or !p.isReserved(keyword) or switch (keyword) {
            .BINARY, .CHARACTER, .INTERVAL, .UNSIGNED, .SET => true,
            else => false,
        });
        const is_name = p.tok.kind == .quoted or p.dialect == .sqlite and p.tok.kind == .string;
        if (!is_word and !is_name and p.tok.kind != .hole) return p.fail("a type");
        p.advance();
        try p.parseDotted();
        // SQLite takes any number of words.
        if (p.dialect == .sqlite) while (p.tok.kind == .word and !p.isReserved(p.tok.keyword)) p.advance();
        switch (keyword) {
            .DOUBLE => _ = p.skipWord(.PRECISION),
            .CHARACTER, .CHAR, .BIT, .VARCHAR, .NCHAR, .NATIONAL => {
                // CHAR CHARACTER SET utf8mb4
                while (p.peek().keyword != .SET and p.skipAny(&.{ .CHARACTER, .CHAR, .VARYING, .VARCHAR })) {}
            },
            .SIGNED, .UNSIGNED => if (p.dialect != .postgres and p.skipAny(&.{ .INTEGER, .INT })) {},
            .INTERVAL => if (p.dialect == .postgres) try p.parseIntervalFields(),
            else => {},
        }
        if (p.tok.kind == .lparen) {
            if (p.dialect == .clickhouse) try p.parseBalanced() else try p.parseTypeArgs();
        }
        if (p.dialect != .postgres and p.dialect != .mysql) return;
        if ((keyword == .TIMESTAMP or keyword == .TIME) and (p.atWord(.WITH) or p.atWord(.WITHOUT))) {
            if (p.skipWords(.WITH, .TIME) or p.skipWords(.WITHOUT, .TIME)) try p.expectWord(.ZONE);
        }
        if (p.dialect == .mysql) {
            _ = p.skipAny(&.{ .UNSIGNED, .SIGNED });
            while (true) {
                if (p.skipWords(.CHARACTER, .SET) or p.skipWords(.CHAR, .SET) or p.skipText("CHARSET") or p.skipWord(.COLLATE)) {
                    if (p.tok.kind != .word and p.tok.kind != .quoted and p.tok.kind != .string and p.tok.kind != .hole) return p.fail("a name");
                    p.advance();
                } else if (!p.skipWord(.BINARY) and !p.skipText("ASCII") and !p.skipText("UNICODE")) break;
            }
            _ = p.skipWord(.ARRAY);
        }
        if (p.dialect == .postgres) {
            if (p.skipWord(.ARRAY)) {}
            while (p.tok.kind == .lbracket) {
                p.advance();
                if (p.tok.kind == .number) p.advance();
                try p.expect(.rbracket, "]");
            }
        }
    }

    /// `(10, 2)`, where a scale can be negative in Postgres.
    pub fn parseTypeArgs(p: *Parser) Error!void {
        try p.expect(.lparen, "(");
        while (true) {
            if (p.is(&.{ .sqlite, .postgres }) and !p.skipOperator("-")) _ = p.skipOperator("+");
            switch (p.tok.kind) {
                .number, .param, .hole => {},
                // Extensions have their own: geometry(Point, 4326)
                .word, .string, .quoted => if (p.dialect != .postgres) return p.fail("a number"),
                else => return p.fail("a number"),
            }
            p.advance();
            if (!p.skip(.comma)) break;
        }
        try p.expect(.rparen, ")");
    }

    fn followsNewline(p: *const Parser) bool {
        var i = p.tok.start;
        while (i > 0 and tokenizer.isSpace(p.sql[i - 1])) : (i -= 1) if (p.sql[i - 1] == '\n') return true;
        return false;
    }
};

const testing = std.testing;

const every: []const Dialect = std.enums.values(Dialect);

fn expectValid(given: []const Dialect, cases: []const []const u8) !void {
    for (given) |dialect| for (cases) |sql| if (check(sql, dialect)) |failure| {
        std.debug.print("{t} rejects {s}\n at {d}, expected {s}\n", .{ dialect, sql, failure.start, failure.expected });
        return error.Rejected;
    };
}

/// Each case is the SQL and what is expected where, marked with `^`.
fn expectInvalid(given: []const Dialect, cases: []const [2][]const u8) !void {
    for (given) |dialect| for (cases) |case| {
        errdefer std.debug.print("case: {t} {s}\n", .{ dialect, case[0] });
        const at = std.mem.findScalar(u8, case[0], '^').?;
        var buf: [512]u8 = undefined;
        const sql = try std.fmt.bufPrint(&buf, "{s}{s}", .{ case[0][0..at], case[0][at + 1 ..] });
        const failure = check(sql, dialect) orelse return error.Accepted;
        try testing.expectEqualStrings(case[1], failure.expected);
        try testing.expectEqual(at, failure.start);
    };
}

test "statements every dialect accepts" {
    try expectValid(every, &.{
        "",
        " ; -- nothing\n",
        "SELECT 1; SELECT 2;",
        "SELECT * FROM t",
        "SELECT a.b, t.*, count(*) AS n, -1 + 2 * (3 - x) FROM s.t AS t WHERE NOT a = 'it''s' AND b <> 2 OR c IS NOT NULL",
        "SELECT DISTINCT a FROM t GROUP BY a, b HAVING count(*) > 1 ORDER BY a DESC, b LIMIT 10 OFFSET 5",
        "SELECT CASE WHEN a THEN 1 ELSE 2 END, CASE x WHEN 1 THEN 'a' END FROM t",
        "SELECT a FROM t WHERE b BETWEEN 1 AND 2 AND c NOT IN (1, 2) AND d LIKE 'x%' AND e NOT BETWEEN 3 AND 4",
        "SELECT a FROM t WHERE EXISTS (SELECT 1 FROM u WHERE u.id = t.id) AND b IN (SELECT id FROM v)",
        "SELECT * FROM a JOIN b ON a.id = b.id LEFT JOIN c USING (id) CROSS JOIN d",
        "SELECT * FROM (SELECT 1 AS x) AS s, t",
        "WITH a AS (SELECT 1), b AS (SELECT * FROM a) SELECT * FROM b",
        "SELECT 1 UNION ALL SELECT 2 UNION SELECT 3 ORDER BY 1",
        "SELECT sum(x) OVER (PARTITION BY a ORDER BY b ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW), rank() OVER w FROM t WINDOW w AS (ORDER BY c)",
        "SELECT CAST(a AS DATE) FROM t",
        "INSERT INTO t (a, b) VALUES (1, 'x'), (2, NULL)",
        "INSERT INTO t SELECT a FROM u",
        "UPDATE t SET a = 1, b = b + 1 WHERE id = 3",
        "DELETE FROM t WHERE id = 3",
        "CREATE TABLE t (id INT, name VARCHAR(20) NOT NULL)",
        "CREATE VIEW v AS SELECT 1",
        "DROP TABLE t",
    });
}

test "what dialects have of their own" {
    try expectValid(&.{.postgres}, &.{
        "SELECT a::int[], (b)[1], ARRAY[1, 2], data->>'x', x @> '{}'::jsonb, t ~* 'a', interval '1 day', E'\\'' FROM t",
        "SELECT DISTINCT ON (a) * FROM t WHERE x = ANY ($1) AND y IS DISTINCT FROM 2 FOR UPDATE SKIP LOCKED",
        "INSERT INTO t AS x (a) VALUES (DEFAULT) ON CONFLICT (a) WHERE b DO UPDATE SET a = excluded.a RETURNING id",
        "UPDATE t SET (a, b) = (1, 2) FROM u WHERE t.id = u.id RETURNING t.*",
        "DELETE FROM t USING u WHERE t.id = u.id",
        "WITH d AS (DELETE FROM t RETURNING *) SELECT count(*) FILTER (WHERE a) FROM d",
        "MERGE INTO t USING s ON t.id = s.id WHEN MATCHED THEN DELETE WHEN NOT MATCHED THEN INSERT (id) VALUES (s.id)",
        "SELECT * FROM generate_series(1, 3) WITH ORDINALITY AS g(n, i), LATERAL (SELECT 1) x",
        "SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY x), now() AT TIME ZONE 'utc', EXTRACT(year FROM d), SUBSTRING(a FROM 1 FOR 2) FROM t",
        "SELECT a FROM t GROUP BY GROUPING SETS ((a), ()) FETCH FIRST 3 ROWS ONLY",
        "SELECT WHERE TRUE",
    });
    try expectValid(&.{.mysql}, &.{
        "SELECT `a b`, data->'$.x', DATE_ADD(d, INTERVAL 1 DAY), @x := 1, \"text\" FROM t FORCE INDEX (i) LIMIT 5, ? FOR UPDATE",
        "INSERT IGNORE INTO t SET a = 1 ON DUPLICATE KEY UPDATE a = VALUES(a) + 1",
        "SELECT GROUP_CONCAT(DISTINCT a ORDER BY b SEPARATOR ', '), MATCH (a) AGAINST ('x' IN BOOLEAN MODE) FROM t # note",
        "DELETE a, b FROM a JOIN b ON a.id = b.id",
        "UPDATE a JOIN b ON a.id = b.id SET a.x = b.x",
        "SELECT CAST(a AT TIME ZONE '+00:00' AS DATETIME(3)), CAST(a AT TIME ZONE INTERVAL 'UTC' AS DATETIME) FROM t",
        "SELECT CAST(a AS UNSIGNED), CONVERT(a USING utf8mb4), a DIV 2, a <=> b FROM t",
        "SELECT @a, @1st, @'b c', @@global.max_connections FROM t WHERE a = @2nd AND b = 1",
    });
    try expectValid(&.{.sqlite}, &.{
        "SELECT [a b], `c`, x GLOB 'a*', a IS b, a == 1 FROM t INDEXED BY i LIMIT 1 + 1",
        "INSERT OR REPLACE INTO t DEFAULT VALUES",
        "INSERT INTO t SELECT * FROM u WHERE true ON CONFLICT (id) DO NOTHING",
        "SELECT * FROM json_each('[1]'), t WHERE a NOT NULL AND b IN u",
        "SELECT CAST(a AS unsigned big int)",
    });
    try expectValid(&.{.clickhouse}, &.{
        "SELECT a.1, [1, 2][1], {x:Int8}, quantile(0.9)(t), arrayMap(x -> x + 1, xs) FROM t FINAL PREWHERE a WHERE b LIMIT 1 BY c SETTINGS max_threads = 1 FORMAT JSON",
        "WITH 1 AS x SELECT * EXCEPT (a) FROM t GLOBAL ANY LEFT JOIN u USING id ARRAY JOIN xs AS y",
        "INSERT INTO t FORMAT JSONEachRow {\"a\": 1}",
        "SELECT (1,), (a AS b, b + 1), json.^a, json.a[].b, json.a.:Int64, and(x, y), any(x) OVER (ORDER BY y AS z) FROM 2024_t.a WHERE b WITH TOTALS",
        "SELECT explain FROM (EXPLAIN indexes = 1 SELECT 1) WHERE explain LIKE '%x%'",
        "INSERT INTO t (values, a,) VALUES (1, 2)",
        "SELECT $x$it's$x$, \"a\\\"b\", now() - INTERVAL 4 h FROM db.2024_orders",
        "WITH t (a, b) AS (SELECT 1, 2) SELECT * FROM url('x', SETTINGS a = 1) GROUP BY *",
    });
}

test "errors are reported where they are" {
    try expectInvalid(every, &.{
        .{ "^SELCT 1", "a statement" },
        .{ "SELECT * FROM^", "a table name" },
        .{ "SELECT * FROM t WHERE^", "a value" },
        .{ "SELECT * FROM t WHERE a = 1 AND^", "a value" },
        .{ "SELECT * FROM t WHERE ^AND a", "a value" },
        .{ "SELECT * FROM t ^AND a = 1", "the end of the statement" },
        .{ "SELECT a, ^, b FROM t", "a value" },
        .{ "SELECT (1 + 2^", ", or )" },
        .{ "SELECT 1^)", "the end of the statement" },
        .{ "SELECT * FROM t WHERE a BETWEEN 1 ^OR 2", "AND" },
        .{ "SELECT * FROM t ORDER BY ^LIMIT 1", "a value" },
        .{ "SELECT CASE WHEN a THEN 1^", "END" },
        .{ "SELECT 'abc' + ^'def", "the end of this string" },
        .{ "SELECT 1 ^/* abc", "the end of this comment" },
        .{ "INSERT INTO t (a) VALUES^", "a row in parentheses" },
        .{ "UPDATE t SET ^WHERE a = 1", "a column name" },
        .{ "UPDATE t SET a = 1, ^WHERE b", "a column name" },
        .{ "DELETE FROM^", "a table name" },
        .{ "SELECT * FROM t UNION^", "SELECT" },
    });
}

test "comments between tokens change nothing" {
    for ([_][]const u8{
        "SELECT a /* (b) */ [1], (f(a) /* c */)[1], timestamp(3) /* c */ '2020-01-01' FROM t",
        "SELECT timestamp -- (b)\n '2020-01-01', a -- (b)\n [1] FROM t",
    }) |sql| try testing.expectEqual(null, check(sql, .postgres));
    try testing.expect(check("SELECT f(a) /* c */ [1] FROM t", .postgres) != null);
    try testing.expect(check("SELECT timestamp(3) /* c */ FROM t", .postgres) != null);
}

test "a star has no alias" {
    try expectInvalid(&.{ .postgres, .mysql, .sqlite }, &.{
        .{ "SELECT * ^a FROM t", "the end of the statement" },
        .{ "SELECT * ^AS a FROM t", "the end of the statement" },
    });
    try expectValid(every, &.{ "SELECT * \x01 FROM t", "SELECT * \x01 AS a FROM t", "SELECT *, a b FROM t" });
}

test "what other dialects have" {
    try expectInvalid(&.{ .postgres, .mysql }, &.{
        .{ "SELECT * FROM t WHERE a IN (1, ^)", "a value" },
        .{ "INSERT INTO t (a, ^) VALUES (1)", "a column name" },
    });
    try expectInvalid(&.{.postgres}, &.{
        .{ "SELECT current_date^()", "no parentheses, which this constant does not take" },
        .{ "SELECT ^`a`", "a value" },
        .{ "SELECT a FROM t LIMIT 1^, 2", "the end of the statement" },
        .{ "SELECT f(x)^[1]", "parentheses around the value before [" },
        .{ "SELECT a = b ^= c", "parentheses around one of the comparisons" },
        .{ "SELECT * FROM a JOIN b^", "ON or USING" },
    });
    try expectInvalid(&.{.mysql}, &.{
        .{ "SELECT a^::int FROM t", "no :: cast, which this dialect does not have" },
        .{ "SELECT * FROM a ^FULL OUTER JOIN b ON a.id = b.id", "LEFT or RIGHT, as MySQL has no FULL JOIN" },
        .{ "SELECT 1 AS ^rank", "a name" },
        .{ "SELECT CAST(a AS ^TEXT)", "a type that MySQL can cast to, such as CHAR, SIGNED, DECIMAL or DATETIME" },
        .{ "SELECT CAST(a AT TIME ZONE 'UTC' AS ^CHAR)", "DATETIME, the only type after a time zone" },
        .{ "INSERT INTO t ^DEFAULT VALUES", "VALUES or SELECT" },
    });
    try expectInvalid(&.{.clickhouse}, &.{
        .{ "SELECT a FROM t WHERE ^and (b = 1)", "a value" },
        .{ "INSERT INTO ^SELECT 1", "a table name" },
        .{ "SELECT a, ^, b FROM t", "a value" },
    });
    try expectInvalid(&.{.sqlite}, &.{
        .{ "SELECT a^::int FROM t", "no :: cast, which this dialect does not have" },
        .{ "SELECT a FROM t FOR ^UPDATE", "the end of the statement" },
        .{ "INSERT INTO t SELECT * FROM u ON CONFLICT (id) ^DO NOTHING", "WHERE true before ON CONFLICT, which is otherwise a join condition" },
    });
}

test "queries of Postgres" {
    try expectValid(&.{.postgres}, &.{
        "SELECT a INTO TEMPORARY TABLE x FROM t",
        "SELECT a INTO x FROM t",
        "SELECT 1 FROM t WHERE a IS NFC NORMALIZED AND b IS NOT NORMALIZED",
        "SELECT 1 FROM t WHERE a IS JSON OBJECT WITH UNIQUE KEYS OR b IS NOT JSON",
        "SELECT 1 FROM t WHERE a IS DOCUMENT",
        "SELECT a OPERATOR(pg_catalog.+) b, a SIMILAR TO 'x' ESCAPE '\\', (a, b) OVERLAPS (c, d) FROM t",
        "SELECT 1 FROM t WHERE a NOT SIMILAR TO 'x' OR a NOT ILIKE ANY (ARRAY['x'])",
        "SELECT 'a'",
        "SELECT ROW(1, 2), ROW(), TREAT(a AS int), ARRAY(SELECT 1), a[1:2], a[:], b'01', x'1F', n'x' FROM t",
        "SELECT TRIM(LEADING 'x' FROM a), TRIM(BOTH FROM a), OVERLAY(a PLACING 'x' FROM 1 FOR 2), POSITION('x' IN a) FROM t",
        "SELECT TIMESTAMP WITH TIME ZONE '2020-01-01', INTERVAL(3) '1', INTERVAL '1' DAY TO SECOND (3), time without time zone '1:00'",
        "SELECT * FROM t TABLESAMPLE bernoulli (10) REPEATABLE (1)",
        "SELECT * FROM (a JOIN b ON true) AS x, LATERAL f(1) WITH ORDINALITY",
        "SELECT * FROM ROWS FROM (f(1) AS (a int), g(2)) AS x",
        "SELECT * FROM f(1) AS x (a int, b text)",
        "SELECT * FROM (VALUES (1, 2), (3, 4)) AS v (a, b)",
        "SELECT * FROM a NATURAL LEFT JOIN b JOIN c USING (x) AS j",
        "SELECT 1 FROM t FOR NO KEY UPDATE OF t, s.u NOWAIT FOR KEY SHARE",
        "SELECT 1 FROM t FOR SHARE",
        "SELECT a FROM t ORDER BY a USING <, b NULLS FIRST OFFSET 1 ROWS FETCH NEXT ROW WITH TIES",
        "SELECT sum(a) OVER (ROWS 1 PRECEDING EXCLUDE CURRENT ROW), sum(a) OVER (w GROUPS BETWEEN 1 FOLLOWING AND UNBOUNDED FOLLOWING EXCLUDE NO OTHERS) FROM t WINDOW w AS (PARTITION BY a)",
        "SELECT a FROM t GROUP BY DISTINCT ROLLUP (a, b), CUBE (c)",
        "SELECT a = ANY (SELECT 1), a <> ALL (ARRAY[1]), a IS NOT UNKNOWN FROM t",
        "WITH a AS NOT MATERIALIZED (SELECT 1), b AS MATERIALIZED (SELECT 2) SELECT 1",
        "WITH RECURSIVE a (x) AS (SELECT 1 UNION ALL SELECT x FROM a) SEARCH DEPTH FIRST BY x SET y CYCLE x SET c TO true DEFAULT false USING p SELECT * FROM a",
        "(SELECT 1) UNION (SELECT 2 LIMIT 1) ORDER BY 1",
        "SELECT 1 EXCEPT ALL SELECT 2 INTERSECT DISTINCT SELECT 3",
        "TABLE t",
        "INSERT INTO t AS x (a, b.c, d[1]) OVERRIDING SYSTEM VALUE SELECT 1, 2, 3",
        "INSERT INTO t VALUES (1) ON CONFLICT ON CONSTRAINT c DO UPDATE SET a = 1 WHERE b",
        "INSERT INTO t DEFAULT VALUES RETURNING WITH (OLD AS o, NEW AS n) o.a, n.a AS b",
        "DELETE FROM ONLY t AS x USING u, v WHERE x.a = u.a",
        "MERGE INTO t AS a USING (SELECT 1) AS b ON a.x = b.x WHEN NOT MATCHED BY SOURCE AND a.y THEN UPDATE SET c = 1 WHEN NOT MATCHED BY TARGET THEN INSERT (a) OVERRIDING USER VALUE VALUES (1) WHEN MATCHED THEN DO NOTHING RETURNING merge_action()",
        "MERGE INTO t USING s ON true WHEN NOT MATCHED THEN INSERT DEFAULT VALUES",
        "EXPLAIN (ANALYZE, FORMAT json) SELECT 1",
        "EXPLAIN ANALYZE VERBOSE SELECT 1",
        "SELECT json_object('a': 1, 'b' VALUE 2 ABSENT ON NULL RETURNING text), json_array(1, 2 NULL ON NULL)",
        "SELECT x.* , (y).z, (y).*, -a ^ 2, NOT a, a IS DISTINCT FROM b, a AT LOCAL, a COLLATE \"C\" FROM x",
        "SELECT a NOTNULL, b ISNULL, a || b || c, @ a, |/ 4, a # b, a & b FROM t",
        "SELECT E'a\\nb', U&'\\0061', 1_000, 0x1F, 1.5e-3, .5, 'a'",
        "SELECT count(DISTINCT a ORDER BY b), f(VARIADIC a), f(a => 1, b := 2), f() FILTER (WHERE true) FROM t",
        "SELECT JSON('{}' FORMAT JSON ENCODING UTF8 WITH UNIQUE KEYS), COLLATION FOR (a), U&'d!0061' UESCAPE '!' FROM t",
        "SELECT count(*) FILTER (WHERE a > 1) OVER (PARTITION BY b ORDER BY c ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW EXCLUDE TIES) FROM t",
        "WITH RECURSIVE r (a, b) AS (SELECT 1, 2 UNION ALL SELECT a + 1, b FROM r WHERE a < 3) SEARCH DEPTH FIRST BY a SET o CYCLE a, b SET c TO true DEFAULT false USING p SELECT * FROM r",
        "WITH RECURSIVE r (a) AS (SELECT 1 UNION ALL SELECT a + 1 FROM r WHERE a < 3) SEARCH BREADTH FIRST BY a SET o SELECT * FROM r",
        "UPDATE t SET (a, b) = (1, DEFAULT), (c, d) = ROW(1, 2), e[1].f = 3 WHERE g = 1 RETURNING WITH (OLD AS o, NEW AS n) o.a, n.a",
        "DELETE FROM ONLY t AS x USING u WHERE x.a = u.a RETURNING *",
        "MERGE INTO t USING (u JOIN v ON u.a = v.a) ON t.a = u.a WHEN MATCHED AND u.b THEN UPDATE SET a = 1 WHEN NOT MATCHED BY SOURCE THEN DELETE WHEN NOT MATCHED THEN INSERT (a) VALUES (1)",
        "SELECT a FROM t OFFSET 1 ROWS FETCH NEXT ROW ONLY",
        "SELECT a FROM t ORDER BY a FETCH FIRST (1 + 2) ROWS WITH TIES",
        "SELECT a IS DISTINCT FROM b, a IS NOT UNKNOWN, a BETWEEN SYMMETRIC 1 AND 2, @ -5, |/ 25, ~1, a @> b, a -> 'b' ->> 'c' FROM t",
        "SELECT (a).b.c, (a).*, (f(1)).x, a[1].b, $1::int FROM t",
        "SELECT ?- '((1,1),(2,2))'::lseg",
        "(SELECT 1 ORDER BY 1 LIMIT 1) UNION ALL (SELECT 2) INTERSECT SELECT 3 ORDER BY 1",
        "SELECT 1 EXCEPT DISTINCT SELECT 2",
        "SELECT a FROM t FOR NO KEY UPDATE OF t NOWAIT",
        "SELECT a FROM t GROUP BY ALL",
        "SELECT a FROM t GROUP BY ALL a, b",
        "SELECT a FROM t FOR UPDATE LIMIT 1 OFFSET 2",
        "SELECT * FROM current_date, XMLTABLE('/a' PASSING b COLUMNS c int PATH 'c') AS x",
        "SELECT xmlelement(NAME a, xmlattributes(b AS c), 'x'), xmlforest(a AS b), current_date, f(VARIADIC a), f(a => 1, b := 2) FROM t",
    });
    try expectInvalid(&.{.postgres}, &.{
        .{ "EXPLAIN ANALYZE^", "a statement to explain" },
        .{ "EXPLAIN ^EXPLAIN SELECT 1", "a statement to explain" },
        .{ "SELECT JSON('{}' FORMAT JSON ^ENCODIN UTF8)", ")" },
        .{ "SELECT U&'x' UESCAPE ^1", "a string" },
        .{ "SELECT a FROM t FETCH ^LAST 1 ROW ONLY", "FIRST or NEXT" },
        .{ "SELECT a FROM t FETCH FIRST 1 ^ROWZ ONLY", "ROWS" },
        .{ "SELECT a FROM t FETCH FIRST 1 ROWS^", "ONLY or WITH TIES" },
        .{ "WITH RECURSIVE r AS (SELECT 1) SEARCH ^WIDTH FIRST BY a SET o SELECT 1", "DEPTH or BREADTH" },
        .{ "WITH RECURSIVE r AS (SELECT 1) CYCLE a SET c ^SELECT 1", "USING" },
        .{ "SELECT * FROM ONLY t ^*", "the end of the statement" },
        .{ "SELECT * FROM ROWS FROM (^)", "a function" },
        .{ "SELECT * FROM t TABLESAMPLE bernoulli ^REPEATABLE (1)", "(" },
        .{ "UPDATE t SET (a, b) = (1, ^)", "a value" },
        .{ "UPDATE t SET (a, b ^= (1, 2)", ")" },
        .{ "UPDATE t SET a = 1 WHERE CURRENT OF ^", "a cursor name" },
        .{ "DELETE FROM t RETURNING WITH (^FOO AS o) a", "OLD or NEW" },
        .{ "SELECT a IS NOT ^5", "NULL, TRUE, FALSE or DISTINCT FROM" },
        .{ "SELECT a FROM t WHERE a = ^ANY 1", "a value" },
        .{ "SELECT (1, 2^", ", or )" },
        .{ "SELECT 1, 2^)", "the end of the statement" },
        .{ "SELECT CASE WHEN a THEN 1 ^FROM t", "END" },
        .{ "SELECT a ORDER BY a NULLS ^LATS", "FIRST or LAST" },
        .{ "MERGE INTO t USING u ON true WHEN MATCHED THEN ^SELECT 1", "UPDATE, DELETE or DO NOTHING" },
        .{ "MERGE INTO t USING u ON true^", "WHEN" },
        .{ "SELECT sum(a) OVER (ROWS 1^) FROM t", "PRECEDING or FOLLOWING" },
        .{ "SELECT 1 FROM t GROUP BY ROLLUP (a, ^)", "a value" },
        .{ "SELECT a[1^", "]" },
        .{ "SELECT f(VARIADIC^)", "a value" },
        .{ "SELECT 1 + ^)", "a value" },
        .{ "SELECT f(1, ^)", "a value" },
    });
}

test "queries of MySQL" {
    try expectValid(&.{.mysql}, &.{
        "SELECT a INTO OUTFILE '/x' FIELDS TERMINATED BY ',' FROM t",
        "SELECT a, b INTO @a, @b FROM t",
        "SELECT a FROM t INTO DUMPFILE '/x'",
        "SELECT 1 FROM t WHERE a SOUNDS LIKE b AND c MEMBER OF ('[1]') OR d RLIKE 'x' OR e NOT REGEXP 'x'",
        "SELECT ROW(1, 2) = ROW(a, b), b'01', N'x', 0x1F, _utf8mb4'x' COLLATE utf8mb4_bin, a XOR b, !a, a && b, a || b, ~a, a ^ b, a << 2 FROM t",
        "SELECT DATE '2020-01-01', TIME '1:00', TIMESTAMP '2020-01-01', INTERVAL 1 DAY + a, a + INTERVAL 1 DAY_HOUR FROM t",
        "SELECT CONVERT(a, CHAR(5)), CONVERT(a, SIGNED INTEGER), CAST(a AS CHAR CHARACTER SET utf8mb4), CAST(a AS JSON ARRAY) FROM t",
        "SELECT 'a' 'b', \"a\" 'b', a AS 'x', b AS \"y\", c 'z' FROM t",
        "SELECT STRAIGHT_JOIN 1 FROM a STRAIGHT_JOIN b ON a.x = b.x NATURAL LEFT JOIN c",
        "SELECT * FROM a INNER JOIN b RIGHT JOIN c ON true",
        "SELECT * FROM (a, b) LEFT JOIN c ON true",
        "SELECT * FROM {OJ a LEFT OUTER JOIN b ON true}",
        "SELECT * FROM JSON_TABLE('[]', '$[*]' COLUMNS (a INT PATH '$.a', n FOR ORDINALITY)) AS j",
        "SELECT MATCH (a, b) AGAINST ('x' IN NATURAL LANGUAGE MODE WITH QUERY EXPANSION), MATCH a AGAINST ('x' WITH QUERY EXPANSION) FROM t",
        "SELECT a FROM t GROUP BY a WITH ROLLUP LIMIT 1, 2 LOCK IN SHARE MODE",
        "SELECT 1 FROM t FOR SHARE OF t NOWAIT",
        "SELECT 1 FROM t FOR UPDATE OF t, u SKIP LOCKED",
        "SELECT EXTRACT(DAY_HOUR FROM a), TRIM(TRAILING 'x' FROM a), SUBSTRING(a, 1, 2), GROUP_CONCAT(a, b SEPARATOR '-'), COUNT(DISTINCT a, b), CHAR(65 USING utf8mb4) FROM t",
        "SELECT a->>'$.x', b->'$.y', @a := 1, @@session.x, ? FROM t",
        "SELECT 1 FROM DUAL WHERE EXISTS (TABLE t) OR a = ANY (SELECT 1)",
        "SELECT nth_value(a, 2) FROM FIRST RESPECT NULLS OVER w FROM t WINDOW w AS (ORDER BY a RANGE INTERVAL 1 DAY PRECEDING)",
        "VALUES ROW(1, 2), ROW(3, 4) ORDER BY 1",
        "TABLE t ORDER BY a LIMIT 1",
        "(SELECT 1 LIMIT 1) UNION DISTINCT (SELECT 2) LIMIT 1",
        "SELECT 1 INTERSECT SELECT 2 EXCEPT ALL SELECT 3",
        "INSERT LOW_PRIORITY INTO t PARTITION (p) VALUES (1, DEFAULT), () AS n (a, b) ON DUPLICATE KEY UPDATE a = n.a",
        "INSERT t (a) VALUE (1)",
        "INSERT INTO t () VALUES ()",
        "INSERT INTO t SET a = DEFAULT, b = 1 AS n",
        "REPLACE INTO t (a) SELECT 1",
        "REPLACE DELAYED t SET a = 1",
        "UPDATE LOW_PRIORITY IGNORE a, b SET a.x = 1, b.y = DEFAULT WHERE a.z = b.z",
        "UPDATE t SET a = 1 ORDER BY b LIMIT 1",
        "DELETE LOW_PRIORITY QUICK IGNORE FROM t PARTITION (p) WHERE a ORDER BY b LIMIT 1",
        "DELETE FROM a.*, b USING a JOIN b ON true WHERE a.x",
        "DELETE a.*, d.b.* FROM a, d.b",
        "WITH a AS (SELECT 1) UPDATE t SET b = 1",
        "WITH a AS (SELECT 1) DELETE FROM t",
        "EXPLAIN FORMAT = JSON SELECT 1",
        "EXPLAIN ANALYZE SELECT 1",
        "SELECT CASE WHEN a THEN b END, a IS NOT UNKNOWN, a NOT BETWEEN 1 AND 2, a NOT LIKE 'x' ESCAPE '|', a MOD 2, BINARY a, a DIV b FROM t",
        "EXPLAIN FORMAT = JSON INTO @x SELECT 1",
        "EXPLAIN FORMAT = TREE FOR SCHEMA d SELECT 1",
        "EXPLAIN FOR CONNECTION 5",
        "SELECT a INTO OUTFILE 'f' CHARACTER SET utf8mb4 FIELDS TERMINATED BY ',' OPTIONALLY ENCLOSED BY 'x' ESCAPED BY '\\\\' LINES STARTING BY 'y' TERMINATED BY '\\n' FROM t",
        "SELECT a INTO DUMPFILE 'f' FROM t",
        "SELECT a, b FROM t LIMIT 1 INTO @a, @b",
        "SELECT * FROM {OJ a LEFT JOIN b ON a.a = b.a} WHERE a.a = 1",
        "SELECT \"a\" \"b\" 'c', _latin1 'x', _utf8mb4 X'41', DATE '2020-01-01', INTERVAL 1 DAY + a FROM t",
        "SELECT MATCH (a, b) AGAINST ('x' IN BOOLEAN MODE), MATCH (a) AGAINST ('x' WITH QUERY EXPANSION) FROM t",
        "SELECT GROUP_CONCAT(DISTINCT a ORDER BY b DESC SEPARATOR ';'), CONVERT(a USING utf8mb4), CAST(a AS CHAR(5) CHARACTER SET utf8mb4), WEIGHT_STRING(a AS CHAR(5)) FROM t",
        "SELECT NTH_VALUE(a, 2) FROM FIRST RESPECT NULLS OVER (ORDER BY a) FROM t",
        "SELECT a FROM t FOR UPDATE OF t SKIP LOCKED",
        "SELECT a FROM t LOCK IN SHARE MODE",
        "SELECT @@global.a, @@session.b, @a := 1, a DIV 2, a MOD 2, a XOR b, !a, a <=> b, a REGEXP 'x', a SOUNDS LIKE b, a MEMBER OF ('[1]') FROM t",
        "SELECT * FROM t PARTITION (p, q) AS x FORCE INDEX FOR JOIN (i)",
        "SELECT * FROM JSON_TABLE('[1]', '$[*]' COLUMNS (a INT PATH '$' DEFAULT '1' ON EMPTY, NESTED PATH '$.b' COLUMNS (b INT PATH '$'))) AS x",
        "SELECT a FROM t GROUP BY a WITH ROLLUP HAVING a > 1",
        "INSERT INTO t (a, b) VALUES (1, DEFAULT) AS n ON DUPLICATE KEY UPDATE a = n.a, b = VALUES(b)",
        "INSERT INTO t SET a = 1, b = DEFAULT",
        "REPLACE LOW_PRIORITY INTO t VALUES (1), ()",
        "UPDATE LOW_PRIORITY IGNORE a JOIN b USING (a) SET a.b = 1, b.b = DEFAULT WHERE a.a = 1",
        "DELETE QUICK a.*, b FROM a JOIN b ON a.a = b.a WHERE a.b = 1",
        "DELETE FROM a, b USING a JOIN b ON a.a = b.a",
        "VALUES ROW(1, 2), ROW(3, 4) ORDER BY 1 LIMIT 1",
        "(TABLE t) UNION SELECT 1",
        "SELECT * FROM a, LATERAL (SELECT a.a) AS x, (SELECT 1) AS y (b)",
    });
    try expectInvalid(&.{.mysql}, &.{
        .{ "EXPLAIN FORMAT JSON ^SELECT 1", "the end of the statement" },
        .{ "EXPLAIN FOR CONNECTION^", "a value" },
        .{ "SELECT a INTO OUTFILE ^f FROM t", "a string" },
        .{ "SELECT a INTO @a,  ^FROM t", "a variable" },
        .{ "SELECT a INTO OUTFILE 'f' FIELDS TERMINATED ^',' FROM t", "BY" },
        .{ "SELECT * FROM {OJ a JOIN b ON 1 ^WHERE 1", "}" },
        .{ "SELECT MATCH (a) ^('x') FROM t", "AGAINST" },
        .{ "SELECT MATCH (a) AGAINST ('x' IN ^BOOL MODE) FROM t", "BOOLEAN MODE or NATURAL LANGUAGE MODE" },
        .{ "SELECT GROUP_CONCAT(a SEPARATOR ^5) FROM t", "a string" },
        .{ "SELECT CAST(a AS ^TEXT) FROM t", "a type that MySQL can cast to, such as CHAR, SIGNED, DECIMAL or DATETIME" },
        .{ "SELECT CONVERT(a ^utf8mb4) FROM t", ", or USING" },
        .{ "SELECT a IS ^5 FROM t", "NULL, TRUE, FALSE or UNKNOWN" },
        .{ "SELECT a FROM t LIMIT ^a + 1", "a number or parameter" },
        .{ "SELECT a FROM t LIMIT 1 ^OFFST 2", "the end of the statement" },
        .{ "SELECT a FROM t FOR ^DELETE", "UPDATE or SHARE" },
        .{ "SELECT a FROM t LOCK IN ^SHARED MODE", "SHARE" },
        .{ "SELECT a FROM (b.c JOIN^) x", "a table name" },
        .{ "SELECT a FROM t ^FULL OUTER JOIN u ON 1", "LEFT or RIGHT, as MySQL has no FULL JOIN" },
        .{ "INSERT INTO t (a, ^) VALUES (1)", "a column name" },
        .{ "INSERT INTO t VALUES (1) ON DUPLICATE ^KYE UPDATE a = 1", "KEY" },
        .{ "INSERT INTO t ^VALUE1 (1)", "VALUES or SELECT" },
        .{ "DELETE a, b ^WHERE a.a = 1", "FROM" },
        .{ "UPDATE t SET a ^1", "=" },
        .{ "INSERT INTO t VALUES (^, 1)", "a value" },
        .{ "SELECT * FROM LATERAL ^t", "a subquery" },
        .{ "SELECT a FROM t FOR UPDATE SKIP ^LOCK", "LOCKED" },
        .{ "SELECT * FROM f^(1)", "no function in place of a table" },
    });
}

test "queries of MariaDB" {
    try expectValid(&.{.mysql}, &.{
        "INSERT INTO t VALUES (1) RETURNING a",
        "DELETE FROM t WHERE a RETURNING b",
        "REPLACE INTO t VALUES (1) RETURNING a, b",
        "SELECT * FROM t FOR SYSTEM_TIME AS OF TIMESTAMP '2020-01-01' AS x",
        "SELECT * FROM t FOR SYSTEM_TIME ALL",
        "SELECT a FROM t OFFSET 1 ROW FETCH FIRST 2 ROWS ONLY",
        "SELECT a FROM t LIMIT 5 ROWS EXAMINED 10",
        "SELECT * FROM t FOR SYSTEM_TIME AS OF TIMESTAMP '2020-01-01'",
        "SELECT * FROM t FOR SYSTEM_TIME BETWEEN '2020-01-01' AND NOW() AS x",
        "SELECT * FROM t FOR SYSTEM_TIME FROM '2020-01-01' TO '2021-01-01'",
        "UPDATE t FOR PORTION OF p FROM '2020-01-01' TO '2021-01-01' SET a = 1",
        "DELETE FROM t FOR PORTION OF p FROM '2020-01-01' TO '2021-01-01'",
        "DELETE HISTORY FROM t BEFORE SYSTEM_TIME '2020-01-01'",
        "DELETE HISTORY FROM t",
        "INSERT INTO t VALUES (1) RETURNING a, b AS c",
        "DELETE FROM t WHERE a = 1 RETURNING *",
        "SELECT NEXT VALUE FOR s, PREVIOUS VALUE FOR d.s",
        "SELECT a FROM t LIMIT 10 ROWS EXAMINED 100",
        "SELECT a FROM t LIMIT ROWS EXAMINED 100",
        "SELECT a FROM t ORDER BY a OFFSET 1 ROW FETCH FIRST 2 ROWS WITH TIES",
        "SELECT a FROM t FOR UPDATE WAIT 5",
        "SELECT GROUP_CONCAT(a ORDER BY a SEPARATOR ',' LIMIT 1, 2) FROM t",
        "WITH RECURSIVE r AS (SELECT 1 AS a UNION SELECT a FROM r) CYCLE a RESTRICT SELECT * FROM r",
        "SELECT COLUMN_GET(a, 'b' AS INT) FROM t",
    });
    try expectInvalid(&.{.mysql}, &.{
        .{ "SELECT * FROM t FOR SYSTEM_TIME ^SINCE '2020-01-01'", "AS OF, BETWEEN, FROM or ALL" },
        .{ "SELECT * FROM t FOR SYSTEM_TIME AS ^'2020-01-01'", "OF" },
        .{ "SELECT * FROM t FOR SYSTEM_TIME BETWEEN 1 ^TO 2", "AND" },
        .{ "SELECT * FROM t FOR SYSTEM_TIME FROM 1 ^AND 2", "TO" },
        .{ "UPDATE t FOR PORTION ^p FROM 1 TO 2 SET a = 1", "OF" },
        .{ "DELETE FROM t FOR PORTION OF p FROM 1 ^AND 2", "TO" },
        .{ "DELETE HISTORY FROM t BEFORE^", "a value" },
        .{ "SELECT a FROM t OFFSET 1^", "ROWS" },
        .{ "SELECT a FROM t LIMIT 1 ^ROWS EXAMIND 5", "the end of the statement" },
        .{ "SELECT NEXT VALUE FOR^", "a table name" },
        .{ "WITH RECURSIVE r AS (SELECT 1) CYCLE a ^SELECT 1", "RESTRICT" },
        .{ "SELECT GROUP_CONCAT(a LIMIT^) FROM t", "a number or parameter" },
        .{ "SELECT a FROM t FOR UPDATE WAIT^", "a number or parameter" },
    });
}

test "queries of SQLite" {
    try expectValid(&.{.sqlite}, &.{
        "SELECT a IS NOT b, a IS DISTINCT FROM b, a NOT GLOB 'x', a REGEXP 'x', a NOT IN t, a IN (), a ISNULL, a NOTNULL, x'1F', 0x1F, :a, @a, $a, ?1, ? FROM t",
        "SELECT 'a' \"b\", a 'x', \"c\", [d], `e` FROM 't' NOT INDEXED",
        "SELECT CAST(a AS 'x'), a COLLATE NOCASE, a->'x', a->>'$.y', ~a, +a, a % b, a || b FROM t",
        "SELECT * FROM a NATURAL FULL OUTER JOIN b LEFT JOIN (c, d) USING (x) JOIN (SELECT 1)",
        "SELECT * FROM a, (b JOIN c), f(1) AS x",
        "SELECT a FROM t GROUP BY a HAVING b ORDER BY a COLLATE NOCASE ASC NULLS LAST LIMIT 1, 2",
        "VALUES (1, 2), (3, 4) UNION SELECT 5, 6",
        "WITH a (b) AS NOT MATERIALIZED (SELECT 1) SELECT 1",
        "WITH a AS (SELECT 1) INSERT INTO t SELECT * FROM a",
        "REPLACE INTO t VALUES (1)",
        "INSERT OR IGNORE INTO main.t AS x (a, b) VALUES (1, 2) ON CONFLICT (a) DO UPDATE SET (a, b) = (1, 2), c = 3 WHERE d ON CONFLICT DO NOTHING RETURNING *, a AS b",
        "UPDATE OR FAIL t AS x INDEXED BY i SET a = 1, (b, c) = (SELECT 1, 2) FROM u WHERE d RETURNING a",
        "DELETE FROM main.t AS x NOT INDEXED WHERE a RETURNING *",
        "UPDATE t SET a = 1 WHERE b ORDER BY c LIMIT 1",
        "EXPLAIN QUERY PLAN SELECT 1",
        "EXPLAIN SELECT 1",
        "SELECT sum(a) FILTER (WHERE b) OVER (w ROWS UNBOUNDED PRECEDING EXCLUDE TIES), group_concat(a, ',' ORDER BY b), count(*) OVER w FROM t WINDOW w AS (PARTITION BY a), x AS (ORDER BY b RANGE BETWEEN 1 PRECEDING AND 2 FOLLOWING)",
        "SELECT CASE a WHEN 1 THEN 2 END, EXISTS (SELECT 1), (1, 2) = (a, b), NOT a, a LIKE 'x' ESCAPE '|', a MATCH 'x', a BETWEEN 1 AND 2, RAISE(IGNORE) FROM t",
        "SELECT 1_000, 1e5, .5, 1., NULL, TRUE, CURRENT_TIMESTAMP",
        "INSERT OR REPLACE INTO t (a) VALUES (1) ON CONFLICT (a) WHERE a > 1 DO UPDATE SET b = excluded.b WHERE b < 1 ON CONFLICT DO NOTHING RETURNING a",
        "SELECT a FROM t INDEXED BY i WHERE b GLOB 'x*' AND c ISNULL OR d NOTNULL",
        "SELECT a IS NOT b, a IS 1, CAST(a AS \"my type\"), x'1F', ?1, :a, @b, $c FROM t",
        "SELECT json_group_array(a ORDER BY b) FILTER (WHERE a) FROM t",
        "SELECT 1e5, 1.5E-3, .5, 0xFF, 1_000",
        "WITH a AS MATERIALIZED (SELECT 1), b AS NOT MATERIALIZED (SELECT 2) SELECT * FROM a, b",
        "SELECT * FROM t LEFT JOIN u ON t.a = u.a NATURAL JOIN b CROSS JOIN a",
        "UPDATE OR IGNORE t AS x SET (a, b) = (1, 2) FROM u WHERE x.a = u.a RETURNING *",
        "SELECT sum(a) OVER (w ROWS 1 PRECEDING) FROM t WINDOW w AS (ORDER BY a), v AS (ORDER BY b)",
        "SELECT 1 UNION VALUES (1), (2)",
        "VALUES (1, 2), (3, 4)",
    });
    try expectInvalid(&.{.sqlite}, &.{
        .{ "INSERT INTO t (a) VALUES (1) ON CONFLICT (a) DO ^INSERT", "NOTHING or UPDATE" },
        .{ "INSERT INTO t ^SET a = 1", "VALUES or SELECT" },
        .{ "INSERT INTO t ^DEFAULT", "VALUES or SELECT" },
        .{ "SELECT a FROM t FETCH ^FIRST 1 ROWS ONLY", "the end of the statement" },
        .{ "SELECT a FROM t ^INDEXED i", "the end of the statement" },
        .{ "SELECT ^1e", "a value" },
        .{ "SELECT a^::int FROM t", "no :: cast, which this dialect does not have" },
        .{ "SELECT a FROM t ^GROUP a", "the end of the statement" },
        .{ "SELECT a FROM t WHERE a IS^", "a value" },
        .{ "SELECT a FROM t LEFT ^t", "JOIN" },
        .{ "SELECT a ^NOT 5 FROM t", "the end of the statement" },
        .{ "SELECT CASE END^", "WHEN" },
        .{ "SELECT CAST(a ^text)", "AS" },
        .{ "SELECT a FROM t ORDER BY a ^LIMT 1", "the end of the statement" },
        .{ "SELECT a FROM t UNION ^ORDER BY a", "SELECT" },
        .{ "UPDATE t ^a = 1", "SET" },
        .{ "DELETE ^t", "FROM" },
        .{ "EXPLAIN ^QUERY SELECT 1", "a statement" },
        .{ "SELECT a FROM t WHERE ^EXISTS a", "a value" },
    });
}

test "queries of ClickHouse" {
    try expectValid(&.{.clickhouse}, &.{
        "EXPLAIN AST SELECT 1",
        "EXPLAIN SYNTAX SELECT 1",
        "EXPLAIN PIPELINE graph = 1 SELECT 1",
        "EXPLAIN ESTIMATE SELECT 1",
        "FROM t SELECT a WHERE b",
        "SELECT * FROM t SAMPLE 1 / 10 OFFSET 1 / 2",
        "SELECT * FROM t FINAL SAMPLE 0.1",
        "SELECT * REPLACE (a + 1 AS a), * APPLY (sum), COLUMNS('x') EXCEPT b, t.* EXCEPT (a) FROM t",
        "SELECT * EXCEPT STRICT a FROM t",
        "SELECT * APPLY toString FROM t",
        "SELECT a ILIKE 'x', a NOT ILIKE 'x', a GLOBAL IN (1), a GLOBAL NOT IN (SELECT 1), a IS NOT DISTINCT FROM b, a ? b : c, a == b FROM t",
        "SELECT a GLOBAL NOT IN u FROM t",
        "SELECT a FROM t ORDER BY a WITH FILL FROM 1 TO 10 STEP 2 INTERPOLATE (b AS b + 1)",
        "SELECT a FROM t ORDER BY ALL",
        "SELECT a FROM t GROUP BY ALL",
        "SELECT a FROM t GROUP BY a WITH ROLLUP WITH TOTALS",
        "SELECT a FROM t GROUP BY GROUPING SETS ((a), (b))",
        "SELECT a FROM t LIMIT 1 OFFSET 2 BY a LIMIT 5, 10",
        "SELECT a FROM t QUALIFY row_number() OVER (ORDER BY a) = 1",
        "SELECT DISTINCT ON (a) b FROM t",
        "SELECT TOP 5 a FROM t",
        "SELECT a FROM t ASOF LEFT JOIN u ON a = b AND c > d",
        "SELECT a FROM t LEFT ANTI JOIN u USING (a, b)",
        "SELECT a FROM t PASTE JOIN u",
        "SELECT a FROM t LEFT ARRAY JOIN b AS c, d",
        "SELECT a FROM t, u CROSS JOIN v",
        "SELECT a FROM t INTO OUTFILE 'x' TRUNCATE COMPRESSION 'gzip' FORMAT CSV",
        "SELECT * FROM (SELECT 1) AS x FINAL",
        "SELECT * FROM numbers(5) AS n",
        "SELECT 1 INTERSECT SELECT 2 EXCEPT DISTINCT SELECT 3",
        "SELECT 1 UNION DISTINCT SELECT 2",
        "WITH a AS (SELECT 1) SELECT 1",
        "WITH RECURSIVE a AS (SELECT 1) SELECT 1",
        "WITH (SELECT 1) AS x, 2 AS y SELECT x",
        "SELECT CASE WHEN a THEN 1 ELSE 2 END, CAST(a, 'Int8'), CAST(a AS Int8), extract(day FROM a), substring(a FROM 1 FOR 2), trim(BOTH 'x' FROM a), position('x' IN a), dateAdd(day, 1, a), date_diff(day, a, b), NULL, inf, nan FROM t",
        "SELECT sum(a) FILTER (WHERE b) OVER (PARTITION BY c ROWS BETWEEN 1 PRECEDING AND CURRENT ROW), f(a) RESPECT NULLS, sumIf(DISTINCT a, b) FROM t WINDOW w AS (ORDER BY a)",
        "INSERT INTO t (* EXCEPT (a)) VALUES (1)",
        "INSERT INTO FUNCTION file('x', 'CSV') SELECT 1",
        "INSERT INTO FUNCTION file('x') PARTITION BY a SELECT 1",
        "INSERT INTO t FROM INFILE 'x' COMPRESSION 'gzip' FORMAT CSV",
        "INSERT INTO t SETTINGS async_insert = 1 VALUES (1, 'x')",
        "INSERT INTO TABLE t SELECT 1",
        "INSERT INTO t (a) WITH x AS (SELECT 1) SELECT * FROM x",
        "DELETE FROM t ON CLUSTER c IN PARTITION 'x' WHERE a = 1",
        "UPDATE t SET a = 1 WHERE b",
        "SELECT [1, 2, 3][1], (1, 2).1, x -> x, (x, y) -> x + y, DATE '2020-01-01', x::Int8, t.1.2 FROM t",
        "SELECT {a:Int8}, {b: Array(String)}, * EXCEPT (a), * REPLACE (1 AS a), COLUMNS('x') APPLY(sum), t.* EXCEPT a FROM {d:Identifier}.t",
        "SELECT a FROM t FINAL SAMPLE 1 / 10 OFFSET 1 / 2 ARRAY JOIN b AS c PREWHERE d WHERE e GROUP BY a WITH TOTALS LIMIT 1 BY a LIMIT 2 SETTINGS max_threads = 1 FORMAT JSON",
        "SELECT a FROM t ANY LEFT JOIN u USING (a) GLOBAL INNER JOIN v ON t.a = v.a",
        "SELECT a FROM t ASOF JOIN u ON t.a = u.a AND t.b >= u.b",
        "SELECT a ? b : c, a GLOBAL IN (SELECT 1), a GLOBAL NOT IN (1, 2), a[-1], a.b[1], 1e5, 0x1F, inf, NULL::Nullable(Int8) FROM t",
        "SELECT 1 INTO OUTFILE 'f' APPEND AND STDOUT COMPRESSION 'gzip' LEVEL 3 FORMAT CSV",
        "WITH 1 AS a, (SELECT 2) AS b, c AS (SELECT 3) SELECT a, b, * FROM c",
        "EXPLAIN SELECT 1",
        "INSERT INTO t (a, b) SETTINGS async_insert = 1 VALUES (1, 2), (3, 4)",
        "INSERT INTO t (* EXCEPT (a)) SELECT 1",
        "INSERT INTO FUNCTION file('x', 'CSV', 'a Int8') SELECT 1",
        "INSERT INTO t FORMAT JSONEachRow {\"a\": 1}",
        "DELETE FROM t ON CLUSTER c IN PARTITION '1' WHERE a = 1",
        "SELECT quantile(0.5)(a), count() FILTER (WHERE a > 1), sumIf(a, b) OVER w FROM t WINDOW w AS (PARTITION BY c)",
        "INSERT INTO t VALUES ({'a': 1, 'b': [{}]}, 2)",
        "SELECT 1 SETTINGS x = {'a': 'b'}",
        "SELECT * FROM (EXPLAIN SYNTAX SELECT 1)",
        "SELECT a FROM t LIMIT 1, 2 UNION ALL SELECT 1 LIMIT 3",
        "SELECT a FROM t ORDER BY a OFFSET 1 ROW FETCH FIRST 2 ROWS ONLY",
    });
    try expectInvalid(&.{.clickhouse}, &.{
        .{ "SELECT {^'a': 1}", "a name, as in {name:Type}" },
        .{ "SELECT {a:Int8^", "a closing parenthesis" },
        .{ "SELECT [1, 2^", ", or ]" },
        .{ "SELECT [1, ^]", "a value" },
        .{ "SELECT a ? b ^FROM t", ":" },
        .{ "SELECT a FROM t ^ARRAY b", "the end of the statement" },
        .{ "SELECT a FROM t SAMPLE ^WHERE a", "a value" },
        .{ "SELECT a FROM t LIMIT 1 BY^", "a value" },
        .{ "SELECT a FROM t GROUP BY a ^WITH TOTAL", "the end of the statement" },
        .{ "SELECT a FROM t ORDER BY a WITH FILL FROM^", "a value" },
        .{ "SELECT a FROM t SETTINGS a ^1", "=" },
        .{ "SELECT a FROM t FORMAT^", "a format" },
        .{ "SELECT 1 INTO ^FILE 'f'", "OUTFILE" },
        .{ "SELECT 1 INTO OUTFILE ^f", "a string" },
        .{ "SELECT 1 INTO OUTFILE 'f' AND ^APPEND", "STDOUT" },
        .{ "SELECT * EXCEPT ^FROM t", "a column name" },
        .{ "SELECT * REPLACE (1 ^a) FROM t", ")" },
        .{ "SELECT a ^GLOBAL = 1 FROM t", "the end of the statement" },
        .{ "DELETE FROM t ON ^CLUSTR c WHERE 1", "CLUSTER" },
    });
}

test "strings over several lines" {
    try expectValid(&.{.postgres}, &.{"SELECT 'a'\n  'b' FROM t"});
    try expectInvalid(&.{.postgres}, &.{.{ "SELECT 'a' ^'b' FROM t", "the end of the statement" }});
    try expectValid(&.{.mysql}, &.{"SELECT 'a' 'b' FROM t"});
}

test "holes stand for what is not known" {
    const sql = [_][]const u8{
        "SELECT \x01 FROM \x01 WHERE a = 1 \x01 ORDER BY \x01 \x01",
        "SELECT * FROM t \x01 LIMIT 1",
        "SELECT a, \x01 FROM s.\x01 \x01 WHERE \x01 \x01 \x01",
        "SELECT x_\x01 FROM t_\x01_y WHERE a \x01 b",
        "UPDATE t SET \x01, a = 1",
        "\x01 SELECT 1",
    };
    try expectValid(every, &sql);
    try expectInvalid(every, &.{
        .{ "SELECT \x01 FROM \x01 WHERE^", "a value" },
        .{ "SELECT \x01 FROM^", "a table name" },
    });
    try expectValid(&.{.postgres}, &.{
        "SELECT a FROM t FETCH FIRST \x01 ROWS ONLY",
        "UPDATE t SET (a, b) = (\x01, 1), \x01 = \x01 RETURNING \x01",
    });
    try expectValid(&.{.mysql}, &.{
        "SELECT a INTO \x01 FROM t; SELECT a INTO OUTFILE \x01 FROM t",
        "SELECT a FROM t LIMIT \x01 ROWS EXAMINED \x01",
    });
    try expectValid(&.{.clickhouse}, &.{
        "SELECT {\x01}, [\x01, 1], * EXCEPT (\x01) FROM t SETTINGS \x01 = \x01",
    });
    try expectValid(&.{.postgres}, &.{
        "SELECT a FROM t FETCH FIRST \x01 ROWS ONLY",
        "UPDATE t SET (a, b) = (\x01, 1), \x01 = \x01 RETURNING \x01",
    });
    try expectValid(&.{.mysql}, &.{
        "SELECT a INTO \x01 FROM t; SELECT a INTO OUTFILE \x01 FROM t",
        "SELECT a FROM t LIMIT \x01 ROWS EXAMINED \x01",
        "INSERT INTO t \x01; INSERT INTO t (a) \x01; WITH a AS (\x01) SELECT 1; SELECT * FROM (\x01) x; EXPLAIN \x01; SELECT 1 UNION \x01",
    });
    try expectValid(&.{.clickhouse}, &.{
        "SELECT {\x01}, [\x01, 1], * EXCEPT (\x01) FROM t SETTINGS \x01 = \x01",
        "INSERT INTO t \x01; INSERT INTO t (a) \x01; WITH a AS (\x01) SELECT 1; SELECT * FROM (\x01) x; EXPLAIN \x01; SELECT 1 UNION ALL \x01",
    });
    try expectValid(&.{.sqlite}, &.{
        "INSERT INTO t \x01; INSERT INTO t (a) \x01; WITH a AS (\x01) SELECT 1; SELECT * FROM (\x01) x; EXPLAIN \x01; SELECT 1 UNION \x01",
    });
}

test "checking works at compile time" {
    comptime {
        @setEvalBranchQuota(100_000);
        std.debug.assert(check("SELECT a FROM t WHERE b = $1", .postgres) == null);
        std.debug.assert(check("SELECT a FROM", .postgres).?.start == 13);
    }
}

test "deep nesting ends in an error, not a crash" {
    const sql = "SELECT ".* ++ @as([10_000]u8, @splat('('));
    for (every) |dialect| try testing.expectEqualStrings("less nesting", check(&sql, dialect).?.expected);

    // What is not nested in parentheses can be read by recursion too.
    const Case = struct { Dialect, []const u8, []const u8, ?[]const u8 };
    for ([_]Case{
        .{ .postgres, "SELECT ARRAY", "[", "less nesting" },
        .{ .postgres, "SELECT * FROM ", "(", "less nesting" },
        .{ .mysql, "SELECT * FROM a", " JOIN a", "less nesting" },
        .{ .mysql, "CREATE TABLE t (a INT) PARTITION BY RANGE COLUMNS (a) (PARTITION p VALUES LESS THAN ", "(", "less nesting" },
        .{ .clickhouse, "ALTER TABLE t ", "(", "less nesting" },
        .{ .clickhouse, "SELECT 1", " LIMIT 1 UNION ALL SELECT 1", null },
        .{ .postgres, "SELECT ", "1e-", "a value" },
        .{ .sqlite, "SELECT ", "@ ", "a value" },
        .{ .mysql, "SELECT ", "@", "the end of the statement" },
    }) |case| {
        const dialect, const start, const part, const expected = case;
        const long = try testing.allocator.alloc(u8, start.len + 20_000 * part.len);
        defer testing.allocator.free(long);
        @memcpy(long[0..start.len], start);
        for (0..20_000) |i| @memcpy(long[start.len + i * part.len ..][0..part.len], part);
        errdefer std.debug.print("case: {t} {s}{s}...\n", .{ dialect, start, part });
        const failure = check(long, dialect);
        if (expected) |e| try testing.expectEqualStrings(e, failure.?.expected) else try testing.expectEqual(null, failure);
    }
}

test "arbitrary bytes do not crash" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [256]u8 = undefined;
            const sql = buf[0..smith.slice(&buf)];
            for (every) |dialect| if (check(sql, dialect)) |failure| {
                try testing.expect(failure.start <= failure.end and failure.end <= sql.len);
            };
        }
    }.one, .{});
}
