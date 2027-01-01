//! The syntax of statements that are not about rows: CREATE, ALTER, DROP,
//! transactions and so on. It continues the grammar of syntax.zig.
//!
//! Words are compared as text here, as making them keywords would also make
//! names such as `type` and `comment` special in queries.

const std = @import("std");
const syntax = @import("syntax.zig");
const Parser = syntax.Parser;
const Token = syntax.Token;
const Error = syntax.Error;
const Item = fn (*Parser) Error!void;

/// Reads a statement that starts with a word no query starts with.
pub fn parse(p: *Parser) Error!void {
    switch (p.dialect) {
        .postgres => try parsePostgres(p),
        .mysql => try parseMysql(p),
        .sqlite => try parseSqlite(p),
        .clickhouse => try parseClickHouse(p),
    }
    skipHoles(p);
}

// --- Words -------------------------------------------------------------------

fn skipHoles(p: *Parser) void {
    while (p.tok.kind == .hole) p.advance();
}

/// The token after these words, which may follow a hole, or null.
fn follow(p: *const Parser, phrase: []const u8) ?Token {
    var tok = p.tok;
    while (tok.kind == .hole) tok = p.after(tok);
    var start: usize = 0;
    while (true) {
        var end = start;
        while (end < phrase.len and phrase[end] != ' ') end += 1;
        if (tok.kind != .word or !equal(p.sql[tok.start..tok.end], phrase[start..end])) return null;
        tok = p.after(tok);
        if (end == phrase.len) return tok;
        start = end + 1;
    }
}

fn equal(text: []const u8, word: []const u8) bool {
    return text.len == word.len and text[0] | 0x20 == word[0] | 0x20 and std.ascii.eqlIgnoreCase(text, word);
}

fn sees(p: *const Parser, phrase: []const u8) bool {
    return follow(p, phrase) != null;
}

fn seesAny(p: *const Parser, phrases: []const []const u8) bool {
    for (phrases) |phrase| if (sees(p, phrase)) return true;
    return false;
}

/// Consumes all of these words, or none.
fn has(p: *Parser, phrase: []const u8) bool {
    p.tok = follow(p, phrase) orelse return false;
    return true;
}

fn hasAny(p: *Parser, phrases: []const []const u8) bool {
    for (phrases) |phrase| if (has(p, phrase)) return true;
    return false;
}

fn need(p: *Parser, phrase: []const u8) Error!void {
    if (has(p, phrase)) return;
    skipHoles(p);
    // Point at the first word that is not there.
    var words = std.mem.tokenizeScalar(u8, phrase, ' ');
    while (words.next()) |word| if (!has(p, word)) return p.fail(word);
}

fn needAny(p: *Parser, phrases: []const []const u8, expected: []const u8) Error!void {
    if (!hasAny(p, phrases)) return p.fail(expected);
}

// --- Parts that statements share ---------------------------------------------

fn atEnd(p: *Parser) bool {
    return p.at(.end) or p.at(.semicolon);
}

/// Whether an item of a list ends here.
fn atItemEnd(p: *Parser) bool {
    return p.at(.comma) or p.at(.rparen) or atEnd(p);
}

fn parseList(p: *Parser, comptime item: Item) Error!void {
    while (true) {
        try item(p);
        if (!p.skip(.comma)) return;
    }
}

fn parseGroup(p: *Parser, comptime item: Item) Error!void {
    try p.expect(.lparen, "(");
    try parseList(p, item);
    skipHoles(p);
    try p.expect(.rparen, ", or )");
}

fn parseCondition(p: *Parser) Error!void {
    try p.expect(.lparen, "(");
    try p.parseExpr();
    try p.expect(.rparen, ")");
}

fn parseName(p: *Parser) Error!void {
    try p.expectName("a name");
}

fn parseColumnName(p: *Parser) Error!void {
    try p.expectName("a column name");
}

fn parseDottedName(p: *Parser) Error!void {
    try p.expectName("a name");
    try p.parseDotted();
}

fn parseTableName(p: *Parser) Error!void {
    try p.parseTableName();
}

/// IF EXISTS
fn parseIfExists(p: *Parser) Error!void {
    if (p.atWord(.IF) and p.find(.word, .IF) != null and p.after(p.find(.word, .IF).?).kind == .word) try need(p, "IF EXISTS");
}

fn parseIfNotExists(p: *Parser) Error!void {
    if (has(p, "IF NOT")) try need(p, "EXISTS");
}

fn parseNumber(p: *Parser) Error!void {
    if (!p.skipOperator("-")) _ = p.skipOperator("+");
    switch (p.tok.kind) {
        .number, .param, .hole => p.advance(),
        else => return p.fail("a number"),
    }
}

fn parseString(p: *Parser) Error!void {
    const is_string = switch (p.tok.kind) {
        .string, .param, .hole => true,
        .quoted => p.dialect == .mysql and p.sql[p.tok.start] == '"',
        else => false,
    };
    if (!is_string) return p.fail("a string");
    p.advance();
}

/// The value of an option: a word, number or string.
fn parseOptionValue(p: *Parser) Error!void {
    switch (p.tok.kind) {
        .operator, .number => return parseNumber(p),
        .word, .quoted, .string, .param, .hole => p.advance(),
        else => return p.fail("a value"),
    }
}

/// The name of an object, and a rest that is not checked further.
fn parseNamedOutline(p: *Parser) Error!void {
    if (atEnd(p) and p.tok.kind != .hole) return p.fail("a name");
    try p.parseOutline();
}

/// After the last constraint of a column that is known.
fn endColumn(p: *Parser) Error!void {
    if (sees(p, "NOT")) try need(p, "NOT NULL");
    skipHoles(p);
}

/// What follows REFERENCES
fn parseReferences(p: *Parser) Error!void {
    if (p.dialect == .sqlite) try p.expectName("a table name") else try p.parseTableName();
    if (p.at(.lparen)) {
        switch (p.dialect) {
            .mysql => try parseGroup(p, parseMysqlKeyPart),
            .postgres => try parseGroup(p, parsePostgresKeyColumn),
            else => try parseGroup(p, parseColumnName),
        }
    }
    while (true) {
        if (has(p, "MATCH")) {
            if (p.dialect == .sqlite) try parseName(p) else try needAny(p, &.{ "FULL", "PARTIAL", "SIMPLE" }, "FULL, PARTIAL or SIMPLE");
        } else if (sees(p, "ON DELETE") or sees(p, "ON UPDATE") or (p.dialect != .mysql and sees(p, "ON"))) {
            try need(p, "ON");
            if (!hasAny(p, &.{ "DELETE", "UPDATE" }) and !(p.dialect == .sqlite and has(p, "INSERT"))) return p.fail("DELETE or UPDATE");
            const sets = hasAny(p, &.{ "SET NULL", "SET DEFAULT" });
            if (!sets) try needAny(p, &.{ "CASCADE", "RESTRICT", "NO ACTION" }, "CASCADE, RESTRICT, NO ACTION, SET NULL or SET DEFAULT");
            if (sets and p.dialect == .postgres and p.at(.lparen)) try parseGroup(p, parseColumnName);
        } else return;
    }
}

/// `WITH CHECK OPTION`, after the query of a view.
fn parseCheckOption(p: *Parser) Error!void {
    if (!has(p, "WITH")) return;
    _ = hasAny(p, &.{ "CASCADED", "LOCAL" });
    try need(p, "CHECK OPTION");
}

fn parseViewQuery(p: *Parser) Error!void {
    if (p.tok.kind == .hole and atEnd(p)) return;
    if (!has(p, "AS")) return p.fail("AS and a query");
    try p.parseQuery();
}

/// CASCADE or RESTRICT
fn parseBehavior(p: *Parser) void {
    _ = hasAny(p, &.{ "CASCADE", "RESTRICT" });
}

/// Statements up to, but not including, END; each ends in a semicolon.
fn parseBody(p: *Parser) Error!void {
    while (true) {
        if (p.at(.end)) return p.fail("END");
        try p.parseStatement();
        try p.expect(.semicolon, "a semicolon");
        if (sees(p, "END")) return;
    }
}

/// Statements in parentheses, separated by semicolons.
fn parseStatementGroup(p: *Parser) Error!void {
    try p.expect(.lparen, "(");
    while (!p.skip(.rparen)) {
        if (p.at(.end)) return p.fail("a closing parenthesis");
        try p.parseStatement();
        if (!p.skip(.semicolon) and !p.at(.rparen)) return p.fail("a semicolon or )");
    }
}

/// The rest of a statement that may contain whole other statements.
fn skipRest(p: *Parser) void {
    while (p.tok.kind != .end and p.tok.kind != .unclosed) p.advance();
}

// --- Postgres ----------------------------------------------------------------

fn parsePostgres(p: *Parser) Error!void {
    if (has(p, "CREATE")) return createPostgres(p);
    if (has(p, "ALTER")) return alterPostgres(p);
    if (has(p, "DROP")) return dropPostgres(p);
    if (has(p, "TRUNCATE")) {
        _ = has(p, "TABLE");
        try parseList(p, parsePostgresRelation);
        _ = hasAny(p, &.{ "RESTART IDENTITY", "CONTINUE IDENTITY" });
        return parseBehavior(p);
    }
    if (has(p, "COMMENT")) {
        try need(p, "ON");
        try needAny(p, postgres_kinds ++ &[_][]const u8{ "COLUMN", "CONSTRAINT", "LARGE OBJECT" }, "TABLE, COLUMN or another kind of object");
        while (!sees(p, "IS")) {
            if (atEnd(p)) return p.fail("IS");
            try p.parseBalanced();
        }
        try need(p, "IS");
        if (!has(p, "NULL")) try parseString(p);
        return;
    }
    if (has(p, "REINDEX")) {
        if (p.at(.lparen)) try p.parseBalanced();
        try needAny(p, &.{ "INDEX", "TABLE", "SCHEMA", "DATABASE", "SYSTEM" }, "INDEX, TABLE, SCHEMA, DATABASE or SYSTEM");
        _ = has(p, "CONCURRENTLY");
        if (!atEnd(p)) try p.parseTableName();
        return;
    }
    if (has(p, "REFRESH")) {
        try need(p, "MATERIALIZED VIEW");
        _ = has(p, "CONCURRENTLY");
        try p.parseTableName();
        return parseWithData(p);
    }
    if (has(p, "BEGIN") or sees(p, "START")) {
        if (has(p, "START")) try need(p, "TRANSACTION") else _ = hasAny(p, &.{ "WORK", "TRANSACTION" });
        return parseTransactionModes(p);
    }
    if (hasAny(p, &.{ "COMMIT PREPARED", "ROLLBACK PREPARED" })) return parseString(p);
    if (has(p, "ROLLBACK")) {
        _ = hasAny(p, &.{ "WORK", "TRANSACTION" });
        if (!has(p, "TO")) return parseChain(p);
        _ = has(p, "SAVEPOINT");
        return parseName(p);
    }
    if (hasAny(p, &.{ "COMMIT", "END", "ABORT" })) {
        _ = hasAny(p, &.{ "WORK", "TRANSACTION" });
        return parseChain(p);
    }
    if (has(p, "RELEASE")) {
        _ = has(p, "SAVEPOINT");
        return parseName(p);
    }
    if (has(p, "SAVEPOINT")) return parseName(p);
    if (has(p, "SET")) return parsePostgresSet(p);
    if (hasAny(p, &.{ "ANALYZE", "ANALYSE", "VACUUM" })) {
        if (p.at(.lparen)) try p.parseBalanced();
        while (hasAny(p, &.{ "FULL", "FREEZE", "VERBOSE", "ANALYZE", "ANALYSE" })) {}
        if (!atEnd(p)) try parseList(p, parseAnalyzed);
        return;
    }
    if (hasAny(p, &.{ "RESET", "SHOW" })) {
        if (hasAny(p, &.{ "ALL", "SESSION AUTHORIZATION", "TIME ZONE", "TRANSACTION ISOLATION LEVEL" })) return;
        return parseDottedName(p);
    }
    return parseOther(p, &.{
        "CALL",    "CHECKPOINT", "CLOSE",    "CLUSTER", "COPY",    "DEALLOCATE", "DECLARE",
        "DISCARD", "DO",         "EXECUTE",  "FETCH",   "GRANT",   "IMPORT",     "LISTEN",
        "LOAD",    "LOCK",       "MOVE",     "NOTIFY",  "PREPARE", "REASSIGN",   "REPACK",
        "REVOKE",  "SECURITY",   "UNLISTEN", "WAIT",
    });
}

/// A statement of which only the outline is checked.
fn parseOther(p: *Parser, words: []const []const u8) Error!void {
    if (sees(p, "GRANT") or sees(p, "REVOKE")) return parseGrant(p);
    if (!hasAny(p, words)) return p.fail("a statement");
    try p.parseOutline();
}

fn parseGrant(p: *Parser) Error!void {
    const word = if (has(p, "GRANT")) "TO" else "FROM";
    if (word.len == 4) try need(p, "REVOKE");
    if (atEnd(p) or has(p, word)) return p.fail("privileges or roles");
    while (!has(p, word)) {
        if (atEnd(p)) return p.fail(word);
        try p.parseBalanced();
    }
    if (p.dialect != .postgres) return parseNamedOutline(p);
    try parseList(p, parseGrantee);
    parseBehavior(p);
    if (has(p, "WITH")) return p.parseOutline();
    if (has(p, "GRANTED")) {
        try need(p, "BY");
        try parsePostgresRole(p);
        parseBehavior(p);
    }
}

fn parseGrantee(p: *Parser) Error!void {
    if (p.peek().kind == .word and p.peek().keyword != .WITH) _ = has(p, "GROUP");
    try parsePostgresRole(p);
}

/// `table` or `table (columns)`
fn parseAnalyzed(p: *Parser) Error!void {
    try parsePostgresRelation(p);
    if (p.at(.lparen)) try parseGroup(p, parseColumnName);
}

fn parseChain(p: *Parser) Error!void {
    if (!has(p, "AND")) return;
    _ = has(p, "NO");
    try need(p, "CHAIN");
}

fn parseTransactionModes(p: *Parser) Error!void {
    while (!atEnd(p)) {
        if (has(p, "ISOLATION")) {
            try need(p, "LEVEL");
            try needAny(p, &.{ "READ COMMITTED", "READ UNCOMMITTED", "REPEATABLE READ", "SERIALIZABLE" }, "READ COMMITTED, REPEATABLE READ or SERIALIZABLE");
        } else try needAny(p, &.{ "READ ONLY", "READ WRITE", "DEFERRABLE", "NOT DEFERRABLE" }, "ISOLATION LEVEL, READ ONLY or READ WRITE");
        if (p.skip(.comma) and atEnd(p)) return p.fail("a transaction mode");
    }
}

/// Kinds of objects in Postgres, longer ones before their prefixes.
const postgres_kinds: []const []const u8 = &.{
    "TABLESPACE",           "TABLE",                "MATERIALIZED VIEW",           "VIEW",                "INDEX",        "SEQUENCE",                  "FOREIGN TABLE",
    "TYPE",                 "DOMAIN",               "SCHEMA",                      "EXTENSION",           "TRIGGER",      "POLICY",                    "RULE",
    "FUNCTION",             "PROCEDURE",            "ROUTINE",                     "AGGREGATE",           "ROLE",         "USER MAPPING",              "USER",
    "GROUP",                "DATABASE",             "ACCESS METHOD",               "CAST",                "COLLATION",    "CONVERSION",                "EVENT TRIGGER",
    "FOREIGN DATA WRAPPER", "TRUSTED LANGUAGE",     "TRUSTED PROCEDURAL LANGUAGE", "PROCEDURAL LANGUAGE", "LANGUAGE",     "OPERATOR CLASS",            "OPERATOR FAMILY",
    "OPERATOR",             "PUBLICATION",          "SERVER",                      "STATISTICS",          "SUBSCRIPTION", "TEXT SEARCH CONFIGURATION", "TEXT SEARCH DICTIONARY",
    "TEXT SEARCH PARSER",   "TEXT SEARCH TEMPLATE", "TRANSFORM",                   "PROPERTY GRAPH",
};

const expected_kind = "TABLE, INDEX, VIEW or another kind of object";

fn createPostgres(p: *Parser) Error!void {
    skipHoles(p);
    const replaces = has(p, "OR");
    if (replaces) try need(p, "REPLACE");
    if (!replaces) {
        if (has(p, "UNIQUE")) {
            try need(p, "INDEX");
            return createPostgresIndex(p);
        }
        if (has(p, "INDEX")) return createPostgresIndex(p);
        if (has(p, "UNLOGGED")) {
            if (has(p, "TABLE")) return createPostgresTable(p);
            if (has(p, "SEQUENCE")) return createPostgresSequence(p);
            if (has(p, "MATERIALIZED")) return createPostgresMaterialized(p);
            return p.fail("TABLE");
        }
        if (has(p, "MATERIALIZED")) return createPostgresMaterialized(p);
    }
    const is_local = hasAny(p, &.{ "GLOBAL", "LOCAL" });
    const is_temporary = hasAny(p, &.{ "TEMPORARY", "TEMP" });
    if (is_local and !is_temporary) return p.fail("TEMPORARY");
    skipHoles(p);
    if (!replaces and has(p, "TABLE")) return createPostgresTable(p);
    const is_recursive = has(p, "RECURSIVE");
    if (has(p, "VIEW")) {
        try p.parseTableName();
        if (p.at(.lparen)) {
            try parseGroup(p, parseColumnName);
        } else if (is_recursive) return p.fail("( and the column names");
        if (has(p, "WITH")) try parseOptions(p);
        try parseViewQuery(p);
        return parseCheckOption(p);
    }
    if (is_recursive) return p.fail("VIEW");
    if (!replaces and has(p, "SEQUENCE")) return createPostgresSequence(p);
    if (is_temporary) return p.fail("TABLE, VIEW or SEQUENCE");
    if (hasAny(p, &.{ "FUNCTION", "PROCEDURE" })) return createPostgresFunction(p);
    if (hasAny(p, &.{ "TRIGGER", "CONSTRAINT TRIGGER" })) return createPostgresTrigger(p);
    if (has(p, "RULE")) return createPostgresRule(p);
    if (replaces) {
        try needAny(p, &.{ "AGGREGATE", "TRANSFORM", "TRUSTED LANGUAGE", "TRUSTED PROCEDURAL LANGUAGE", "PROCEDURAL LANGUAGE", "LANGUAGE" }, "VIEW, FUNCTION, PROCEDURE, TRIGGER or RULE");
        return parseNamedOutline(p);
    }
    if (has(p, "TYPE")) return createPostgresType(p);
    if (has(p, "DOMAIN")) {
        try parseDottedName(p);
        _ = has(p, "AS");
        try p.parseType();
        return parsePostgresColumnConstraints(p);
    }
    if (has(p, "SCHEMA")) {
        try parseIfNotExists(p);
        if (!sees(p, "AUTHORIZATION")) try parseName(p);
        if (has(p, "AUTHORIZATION")) try parsePostgresRole(p);
        while (sees(p, "CREATE") or sees(p, "GRANT")) try p.parseStatement();
        return;
    }
    if (has(p, "EXTENSION")) {
        try parseIfNotExists(p);
        try parseName(p);
        _ = has(p, "WITH");
        while (true) {
            if (has(p, "SCHEMA")) {
                try parseName(p);
            } else if (has(p, "VERSION")) {
                if (p.tok.kind != .string) try parseName(p) else p.advance();
            } else if (!has(p, "CASCADE")) return;
        }
    }
    if (has(p, "POLICY")) return createPostgresPolicy(p);
    if (has(p, "FOREIGN TABLE")) return createPostgresTable(p);
    if (!sees(p, "USER MAPPING") and hasAny(p, &.{ "ROLE", "USER", "GROUP" })) {
        try p.expectName("a role");
        return parseRoleOptions(p);
    }
    if (has(p, "DATABASE")) {
        try parseName(p);
        return parseDatabaseOptions(p);
    }
    for (postgres_kinds) |kind| if (has(p, kind)) return parseNamedOutline(p);
    return p.fail(expected_kind);
}

/// `name`, `name *` or `ONLY name`
fn parsePostgresRelation(p: *Parser) Error!void {
    _ = has(p, "ONLY");
    try p.parseTableName();
    _ = p.skipOperator("*");
}

fn parsePostgresRole(p: *Parser) Error!void {
    if (!hasAny(p, &.{ "CURRENT_USER", "SESSION_USER", "CURRENT_ROLE" })) try p.expectName("a role");
}

/// `(name = value, ...)`
fn parseOptions(p: *Parser) Error!void {
    try parseGroup(p, parseOption);
}

fn parseOption(p: *Parser) Error!void {
    const is_hole = p.tok.kind == .hole;
    if (p.tok.kind != .word and !p.atName()) return p.fail("an option");
    p.advance();
    try p.parseDotted();
    if (p.skipOperator("=")) try parseOptionValue(p);
    if (is_hole) skipHoles(p);
}

/// An option of a foreign object: `name 'value'`
fn parseGenericOption(p: *Parser) Error!void {
    const drops = has(p, "DROP");
    if (!drops) _ = hasAny(p, &.{ "ADD", "SET" });
    if (p.tok.kind != .word) try p.expectName("an option") else p.advance();
    if (!drops) try parseString(p);
}

/// The options of a role
fn parseRoleOptions(p: *Parser) Error!void {
    _ = has(p, "WITH");
    while (true) {
        if (has(p, "PASSWORD") or has(p, "ENCRYPTED PASSWORD")) {
            if (!has(p, "NULL")) try parseString(p);
        } else if (has(p, "CONNECTION")) {
            try need(p, "LIMIT");
            try parseNumber(p);
        } else if (has(p, "VALID")) {
            try need(p, "UNTIL");
            try parseString(p);
        } else if (has(p, "SYSID")) {
            try parseNumber(p);
        } else if (hasAny(p, &.{ "IN ROLE", "IN GROUP", "ROLE", "ADMIN", "USER" })) {
            try parseList(p, parsePostgresRole);
        } else if (!hasAny(p, &.{
            "SUPERUSER", "NOSUPERUSER", "CREATEDB", "NOCREATEDB",  "CREATEROLE",    "NOCREATEROLE", "INHERIT",
            "NOINHERIT", "LOGIN",       "NOLOGIN",  "REPLICATION", "NOREPLICATION", "BYPASSRLS",    "NOBYPASSRLS",
        })) return skipHoles(p);
    }
}

/// The options of a database, whose names the server checks.
fn parseDatabaseOptions(p: *Parser) Error!void {
    _ = has(p, "WITH");
    while (!atEnd(p)) {
        if (!has(p, "CONNECTION LIMIT")) try p.expectName("an option");
        _ = p.skipOperator("=");
        try parseOptionValue(p);
    }
    skipHoles(p);
}

/// `name = value`, `name TO value` and the other forms of SET
fn parseSetting(p: *Parser) Error!void {
    if (has(p, "TIME ZONE")) {
        if (has(p, "INTERVAL")) try parseString(p) else try parseOptionValue(p);
        return skipHoles(p);
    }
    try p.expectName("a parameter");
    try p.parseDotted();
    if (has(p, "FROM")) return need(p, "CURRENT");
    if (!has(p, "TO") and !p.skipOperator("=")) return p.fail("TO or =");
    if (sees(p, "NULL")) return p.fail("a value, or DEFAULT to reset it");
    try parseList(p, parseOptionValue);
}

/// SET and RESET in an ALTER; false for anything else.
fn parseAlteredSetting(p: *Parser) Error!bool {
    if (has(p, "SET")) {
        try parseSetting(p);
    } else if (has(p, "RESET")) {
        if (!has(p, "ALL")) try parseDottedName(p);
    } else return false;
    return true;
}

fn parsePostgresSet(p: *Parser) Error!void {
    if (has(p, "SESSION CHARACTERISTICS")) {
        try need(p, "AS TRANSACTION");
        return parseTransactionModes(p);
    }
    // SESSION can also be the prefix of a parameter.
    if (p.peek().kind == .word and !sees(p, "SESSION TO") and !sees(p, "LOCAL TO")) _ = hasAny(p, &.{ "SESSION", "LOCAL" });
    if (has(p, "CONSTRAINTS")) {
        if (!has(p, "ALL")) try parseList(p, parseTableName);
        return needAny(p, &.{ "DEFERRED", "IMMEDIATE" }, "DEFERRED or IMMEDIATE");
    }
    if (sees(p, "TRANSACTION") and p.peek().kind == .word and !sees(p, "TRANSACTION TO")) {
        try need(p, "TRANSACTION");
        if (has(p, "SNAPSHOT")) return parseString(p);
        return parseTransactionModes(p);
    }
    if (hasAny(p, &.{ "AUTHORIZATION", "ROLE", "NAMES", "SCHEMA", "CATALOG", "XML OPTION" })) {
        if (!atEnd(p)) try parseOptionValue(p);
        return;
    }
    return parseSetting(p);
}

/// WITH DATA and WITH NO DATA
fn parseWithData(p: *Parser) Error!void {
    if (!has(p, "WITH")) return;
    _ = has(p, "NO");
    try need(p, "DATA");
}

/// The table, from after TABLE.
fn createPostgresTable(p: *Parser) Error!void {
    try parseIfNotExists(p);
    try p.parseTableName();
    const is_hole = p.tok.kind == .hole;
    // A column without a type, which is only right before AS.
    var bare: ?Token = null;
    var has_types = false;
    if (has(p, "PARTITION")) {
        try need(p, "OF");
        try p.parseTableName();
        if (p.at(.lparen)) try parseGroup(p, parsePostgresTypedElement);
        try parsePartitionBound(p);
        has_types = true;
    } else if (has(p, "OF")) {
        try parseDottedName(p);
        if (p.at(.lparen)) try parseGroup(p, parsePostgresTypedElement);
        has_types = true;
    } else if (p.skip(.lparen)) {
        has_types = p.at(.rparen);
        if (!has_types) while (true) {
            const start = p.tok;
            if (try parsePostgresElement(p)) has_types = true else if (start.kind != .hole and bare == null) bare = p.tok;
            if (!p.skip(.comma)) break;
        };
        skipHoles(p);
        try p.expect(.rparen, if (has_types) "a column constraint, a comma or )" else "a type, a comma or )");
    } else if (!is_hole and !seesAny(p, &.{ "AS", "USING", "WITH", "ON COMMIT", "TABLESPACE" })) return p.fail("( or AS");

    if (has(p, "INHERITS")) try parseGroup(p, parseTableName);
    if (has(p, "PARTITION")) {
        try need(p, "BY");
        try needAny(p, &.{ "RANGE", "LIST", "HASH" }, "RANGE, LIST or HASH");
        try parseGroup(p, parsePostgresIndexElement);
    }
    if (has(p, "USING")) try parseName(p);
    if (has(p, "WITH")) {
        try parseOptions(p);
    } else _ = has(p, "WITHOUT OIDS");
    if (has(p, "ON COMMIT")) try needAny(p, &.{ "DROP", "DELETE ROWS", "PRESERVE ROWS" }, "DROP, DELETE ROWS or PRESERVE ROWS");
    if (has(p, "TABLESPACE")) try parseName(p);
    if (has(p, "SERVER")) {
        try parseName(p);
        if (has(p, "OPTIONS")) try parseGroup(p, parseGenericOption);
        return;
    }
    if (sees(p, "AS") and !has_types) {
        try need(p, "AS");
        if (has(p, "EXECUTE")) {
            try parseName(p);
            if (p.at(.lparen)) try p.parseParens();
        } else try p.parseQuery();
        return parseWithData(p);
    }
    if (bare) |tok| {
        p.tok = tok;
        return p.fail("a type");
    }
}

/// A column, constraint or LIKE in the parentheses of CREATE TABLE. Returns
/// false for a column without a type.
fn parsePostgresElement(p: *Parser) Error!bool {
    if (try parsePostgresTableConstraint(p)) return true;
    if (has(p, "LIKE")) {
        try p.parseTableName();
        while (hasAny(p, &.{ "INCLUDING", "EXCLUDING" })) {
            try needAny(p, &.{ "ALL", "COMMENTS", "COMPRESSION", "CONSTRAINTS", "DEFAULTS", "GENERATED", "IDENTITY", "INDEXES", "STATISTICS", "STORAGE" }, "ALL, DEFAULTS, CONSTRAINTS, INDEXES or another property");
        }
        return true;
    }
    try p.expectName("a column or constraint");
    if (atItemEnd(p)) return false;
    try parsePostgresColumnRest(p);
    return true;
}

/// A column of a table whose types are known already.
fn parsePostgresTypedElement(p: *Parser) Error!void {
    if (try parsePostgresTableConstraint(p)) return;
    try parseColumnName(p);
    _ = has(p, "WITH OPTIONS");
    try parsePostgresColumnConstraints(p);
}

fn parsePostgresColumn(p: *Parser) Error!void {
    const is_hole = p.tok.kind == .hole;
    try parseColumnName(p);
    if (is_hole and atItemEnd(p)) return;
    try parsePostgresColumnRest(p);
}

/// The type and constraints of a column.
fn parsePostgresColumnRest(p: *Parser) Error!void {
    try p.parseType();
    for ([_][]const u8{ "STORAGE", "COMPRESSION" }) |word| if (has(p, word) and !has(p, "DEFAULT")) try parseName(p);
    if (has(p, "OPTIONS")) try parseGroup(p, parseGenericOption);
    try parsePostgresColumnConstraints(p);
}

fn parsePostgresColumnConstraints(p: *Parser) Error!void {
    while (true) {
        const is_named = has(p, "CONSTRAINT");
        if (is_named) try p.expectName("a constraint name");
        if (hasAny(p, &.{ "NOT NULL", "CHECK" })) {
            if (p.at(.lparen)) try parseCondition(p);
            _ = has(p, "NO INHERIT");
        } else if (has(p, "NULL")) {
            // Nothing more.
        } else if (has(p, "PRIMARY")) {
            try parsePostgresKey(p, .primary, .column);
        } else if (has(p, "UNIQUE")) {
            try parsePostgresKey(p, .unique, .column);
        } else if (has(p, "DEFAULT")) {
            try p.parseOperands();
        } else if (has(p, "GENERATED")) {
            try parseGenerated(p);
        } else if (has(p, "REFERENCES")) {
            try parseReferences(p);
        } else if (is_named) {
            return p.fail("a constraint");
        } else if (has(p, "COLLATE")) {
            try p.expectName("a collation");
            try p.parseDotted();
        } else if (!try parseConstraintAttribute(p)) return endColumn(p);
    }
}

/// DEFERRABLE and the like
fn parseConstraintAttribute(p: *Parser) Error!bool {
    if (has(p, "INITIALLY")) {
        try needAny(p, &.{ "DEFERRED", "IMMEDIATE" }, "DEFERRED or IMMEDIATE");
        return true;
    }
    return hasAny(p, &.{ "DEFERRABLE", "NOT DEFERRABLE", "ENFORCED", "NOT ENFORCED" });
}

/// What follows PRIMARY or UNIQUE
fn parsePostgresKey(p: *Parser, kind: enum { primary, unique }, of: enum { column, table }) Error!void {
    if (kind == .primary) {
        try need(p, "KEY");
    } else if (has(p, "NULLS")) {
        _ = has(p, "NOT");
        try need(p, "DISTINCT");
    }
    if (of == .table) {
        if (has(p, "USING INDEX")) return parseName(p);
        try p.expect(.lparen, "(");
        try parseList(p, parseColumnName);
        _ = has(p, "WITHOUT OVERLAPS");
        try p.expect(.rparen, ", or )");
        if (has(p, "INCLUDE")) try parseGroup(p, parseColumnName);
    }
    try parseIndexStorage(p);
}

fn parseIndexStorage(p: *Parser) Error!void {
    if (has(p, "WITH")) try parseOptions(p);
    if (has(p, "USING INDEX TABLESPACE")) try parseName(p);
}

/// What follows GENERATED
fn parseGenerated(p: *Parser) Error!void {
    const is_always = has(p, "ALWAYS");
    if (!is_always) try need(p, "BY DEFAULT");
    try need(p, "AS");
    if (has(p, "IDENTITY")) {
        if (p.skip(.lparen)) {
            while (try parseSequenceOption(p)) {}
            skipHoles(p);
            try p.expect(.rparen, "a sequence option or )");
        }
        return;
    }
    if (!is_always) return p.fail("IDENTITY");
    try parseCondition(p);
    _ = hasAny(p, &.{ "STORED", "VIRTUAL" });
}

fn parsePostgresTableConstraint(p: *Parser) Error!bool {
    const is_named = has(p, "CONSTRAINT");
    if (is_named) try p.expectName("a constraint name");
    if (has(p, "CHECK")) {
        try parseCondition(p);
    } else if (has(p, "NOT NULL")) {
        try parseColumnName(p);
    } else if (has(p, "PRIMARY")) {
        try parsePostgresKey(p, .primary, .table);
    } else if (has(p, "UNIQUE")) {
        try parsePostgresKey(p, .unique, .table);
    } else if (has(p, "FOREIGN")) {
        try need(p, "KEY");
        try parseGroup(p, parsePostgresKeyColumn);
        try need(p, "REFERENCES");
        try parseReferences(p);
    } else if (has(p, "EXCLUDE")) {
        if (has(p, "USING")) try parseName(p);
        try parseGroup(p, parseExclusion);
        if (has(p, "INCLUDE")) try parseGroup(p, parseColumnName);
        try parseIndexStorage(p);
        if (has(p, "WHERE")) try parseCondition(p);
    } else if (is_named) {
        return p.fail("PRIMARY KEY, UNIQUE, CHECK, FOREIGN KEY or EXCLUDE");
    } else return false;
    while (hasAny(p, &.{ "NOT VALID", "NO INHERIT" }) or try parseConstraintAttribute(p)) {}
    skipHoles(p);
    return true;
}

/// A column of a foreign key: `name` or `PERIOD name`
fn parsePostgresKeyColumn(p: *Parser) Error!void {
    if (sees(p, "PERIOD") and p.peek().kind != .comma and p.peek().kind != .rparen) try need(p, "PERIOD");
    try parseColumnName(p);
}

fn parseExclusion(p: *Parser) Error!void {
    try parsePostgresIndexElement(p);
    try need(p, "WITH");
    if (has(p, "OPERATOR")) return p.parseBalanced();
    if (p.tok.kind != .operator and p.tok.kind != .hole) return p.fail("an operator");
    p.advance();
}

/// What follows PARTITION OF parent
fn parsePartitionBound(p: *Parser) Error!void {
    if (has(p, "DEFAULT")) return;
    if (!has(p, "FOR")) return p.fail("FOR VALUES or DEFAULT");
    try need(p, "VALUES");
    if (has(p, "IN")) return p.parseParens();
    if (has(p, "WITH")) return p.parseBalanced();
    if (!has(p, "FROM")) return p.fail("IN, FROM or WITH");
    try p.parseParens();
    try need(p, "TO");
    try p.parseParens();
}

/// From after INDEX.
fn createPostgresIndex(p: *Parser) Error!void {
    _ = has(p, "CONCURRENTLY");
    try parseIfNotExists(p);
    if (!sees(p, "ON")) try p.expectName("an index name or ON");
    try need(p, "ON");
    try parsePostgresRelation(p);
    if (has(p, "USING")) try parseName(p);
    try parseGroup(p, parsePostgresIndexElement);
    if (has(p, "INCLUDE")) try parseGroup(p, parsePostgresIndexElement);
    if (has(p, "NULLS")) {
        _ = has(p, "NOT");
        try need(p, "DISTINCT");
    }
    if (has(p, "WITH")) try parseOptions(p);
    if (has(p, "TABLESPACE")) try parseName(p);
    if (has(p, "WHERE")) try p.parseExpr();
}

/// A column or expression with its order, in an index or a partition key.
fn parsePostgresIndexElement(p: *Parser) Error!void {
    if (p.tok.kind == .lparen) {
        try parseCondition(p);
    } else if (p.peek().kind == .lparen or p.peek().kind == .dot) {
        const first = p.tok;
        try p.parsePrimary();
        if (p.lastKind(first) != .rparen) return p.fail("parentheses around the expression");
    } else try p.expectName("a column, or an expression in parentheses");
    if (has(p, "COLLATE")) try parseDottedName(p);
    // The operator class
    if (p.atName() and !(sees(p, "NULLS") and p.peek().kind == .word) and p.tok.kind != .hole) {
        try parseDottedName(p);
        if (p.at(.lparen)) try parseOptions(p);
    }
    _ = hasAny(p, &.{ "ASC", "DESC" });
    if (has(p, "NULLS")) try needAny(p, &.{ "FIRST", "LAST" }, "FIRST or LAST");
    skipHoles(p);
}

/// From after MATERIALIZED.
fn createPostgresMaterialized(p: *Parser) Error!void {
    try need(p, "VIEW");
    try parseIfNotExists(p);
    try p.parseTableName();
    if (p.at(.lparen)) try parseGroup(p, parseColumnName);
    if (has(p, "USING")) try parseName(p);
    if (has(p, "WITH")) try parseOptions(p);
    if (has(p, "TABLESPACE")) try parseName(p);
    try parseViewQuery(p);
    try parseWithData(p);
}

fn createPostgresSequence(p: *Parser) Error!void {
    try parseIfNotExists(p);
    try p.parseTableName();
    while (try parseSequenceOption(p)) {}
}

fn parseSequenceOption(p: *Parser) Error!bool {
    if (has(p, "AS")) {
        try p.parseType();
    } else if (hasAny(p, &.{ "NO MINVALUE", "NO MAXVALUE", "NO CYCLE", "CYCLE", "LOGGED", "UNLOGGED" })) {
        // Nothing more.
    } else if (has(p, "INCREMENT")) {
        _ = has(p, "BY");
        try parseNumber(p);
    } else if (has(p, "START")) {
        _ = has(p, "WITH");
        try parseNumber(p);
    } else if (hasAny(p, &.{ "MINVALUE", "MAXVALUE", "CACHE" })) {
        try parseNumber(p);
    } else if (has(p, "RESTART")) {
        if (has(p, "WITH") or p.tok.kind == .number or p.tok.kind == .operator or p.tok.kind == .param) try parseNumber(p);
    } else if (hasAny(p, &.{ "OWNED BY", "SEQUENCE NAME" })) {
        try parseDottedName(p);
    } else return false;
    return true;
}

fn createPostgresType(p: *Parser) Error!void {
    try parseDottedName(p);
    if (p.at(.lparen)) return p.parseBalanced();
    if (!has(p, "AS")) return;
    if (has(p, "ENUM")) {
        try p.expect(.lparen, "(");
        if (p.skip(.rparen)) return;
        try parseList(p, parseString);
        skipHoles(p);
        return p.expect(.rparen, ", or )");
    }
    if (has(p, "RANGE")) return p.parseBalanced();
    if (!p.at(.lparen)) return p.fail("ENUM, RANGE or (");
    try p.expect(.lparen, "(");
    if (p.skip(.rparen)) return;
    try parseList(p, parseAttribute);
    try p.expect(.rparen, ", or )");
}

/// A field of a composite type.
fn parseAttribute(p: *Parser) Error!void {
    const is_hole = p.tok.kind == .hole;
    try p.expectName("a field name");
    if (is_hole and atItemEnd(p)) return;
    try p.parseType();
    if (has(p, "COLLATE")) try parseDottedName(p);
    skipHoles(p);
}

fn createPostgresTrigger(p: *Parser) Error!void {
    try parseName(p);
    try needAny(p, &.{ "BEFORE", "AFTER", "INSTEAD OF" }, "BEFORE, AFTER or INSTEAD OF");
    while (true) {
        if (has(p, "UPDATE")) {
            if (has(p, "OF")) try parseList(p, parseColumnName);
        } else try needAny(p, &.{ "INSERT", "DELETE", "TRUNCATE" }, "INSERT, UPDATE, DELETE or TRUNCATE");
        if (!has(p, "OR")) break;
    }
    try need(p, "ON");
    try p.parseTableName();
    if (has(p, "FROM")) try p.parseTableName();
    while (try parseConstraintAttribute(p)) {}
    if (has(p, "REFERENCING")) while (hasAny(p, &.{ "OLD", "NEW" })) {
        try needAny(p, &.{ "TABLE", "ROW" }, "TABLE");
        _ = has(p, "AS");
        try parseName(p);
    };
    if (has(p, "FOR")) {
        _ = has(p, "EACH");
        try needAny(p, &.{ "ROW", "STATEMENT" }, "ROW or STATEMENT");
    }
    if (has(p, "WHEN")) try parseCondition(p);
    try need(p, "EXECUTE");
    try needAny(p, &.{ "FUNCTION", "PROCEDURE" }, "FUNCTION");
    try parseDottedName(p);
    try p.expect(.lparen, "(");
    if (p.skip(.rparen)) return;
    try parseList(p, parseOptionValue);
    try p.expect(.rparen, ", or )");
}

fn createPostgresRule(p: *Parser) Error!void {
    try parseName(p);
    try need(p, "AS ON");
    try needAny(p, &.{ "SELECT", "INSERT", "UPDATE", "DELETE" }, "SELECT, INSERT, UPDATE or DELETE");
    try need(p, "TO");
    try p.parseTableName();
    if (has(p, "WHERE")) try p.parseExpr();
    try need(p, "DO");
    _ = hasAny(p, &.{ "ALSO", "INSTEAD" });
    if (has(p, "NOTHING")) return;
    if (p.tok.kind == .lparen) return parseStatementGroup(p);
    if (atEnd(p)) return p.fail("NOTHING or a statement");
    try p.parseStatement();
}

fn createPostgresPolicy(p: *Parser) Error!void {
    try parseName(p);
    try need(p, "ON");
    try p.parseTableName();
    if (has(p, "AS")) try needAny(p, &.{ "PERMISSIVE", "RESTRICTIVE" }, "PERMISSIVE or RESTRICTIVE");
    if (has(p, "FOR")) try needAny(p, &.{ "ALL", "SELECT", "INSERT", "UPDATE", "DELETE" }, "ALL, SELECT, INSERT, UPDATE or DELETE");
    try parsePolicyRest(p);
}

fn parsePolicyRest(p: *Parser) Error!void {
    if (has(p, "TO")) try parseList(p, parsePostgresRole);
    if (has(p, "USING")) try parseCondition(p);
    if (has(p, "WITH")) {
        try need(p, "CHECK");
        try parseCondition(p);
    }
}

/// From after FUNCTION or PROCEDURE.
fn createPostgresFunction(p: *Parser) Error!void {
    try parseDottedName(p);
    try p.expect(.lparen, "(");
    if (!p.skip(.rparen)) {
        try parseList(p, parseParameter);
        try p.expect(.rparen, ", or )");
    }
    if (has(p, "RETURNS TABLE")) {
        try parseGroup(p, parseParameter);
    } else if (sees(p, "RETURNS") and !sees(p, "RETURNS NULL")) {
        try need(p, "RETURNS");
        try parseParameterType(p);
    }
    while (true) {
        if (has(p, "LANGUAGE")) {
            if (p.tok.kind == .string) p.advance() else try parseName(p);
        } else if (has(p, "AS")) {
            try parseString(p);
            if (p.skip(.comma)) try parseString(p);
        } else if (hasAny(p, &.{ "COST", "ROWS" })) {
            try parseNumber(p);
        } else if (hasAny(p, &.{ "PARALLEL", "SUPPORT" })) {
            try parseDottedName(p);
        } else if (has(p, "TRANSFORM")) {
            while (true) {
                try need(p, "FOR TYPE");
                try p.parseType();
                if (!p.skip(.comma)) break;
            }
        } else if (has(p, "SET")) {
            try parseSetting(p);
        } else if (has(p, "RETURN")) {
            return p.parseExpr();
        } else if (has(p, "BEGIN")) {
            try need(p, "ATOMIC");
            while (!has(p, "END")) {
                if (p.at(.end)) return p.fail("END");
                if (has(p, "RETURN")) try p.parseExpr() else try p.parseStatement();
                try p.expect(.semicolon, "a semicolon");
            }
            return;
        } else if (!hasAny(p, &.{
            "IMMUTABLE",                  "STABLE",           "VOLATILE",         "STRICT",                    "CALLED ON NULL INPUT",
            "RETURNS NULL ON NULL INPUT", "SECURITY DEFINER", "SECURITY INVOKER", "EXTERNAL SECURITY DEFINER", "EXTERNAL SECURITY INVOKER",
            "LEAKPROOF",                  "NOT LEAKPROOF",    "WINDOW",
        })) return;
    }
}

/// `[mode] [name] type [DEFAULT value]`
fn parseParameter(p: *Parser) Error!void {
    _ = hasAny(p, &.{ "IN OUT", "INOUT", "IN", "OUT", "VARIADIC" });
    const next = p.peek();
    const is_name = (p.tok.kind == .word or p.tok.kind == .quoted or p.tok.kind == .hole) and switch (next.kind) {
        .word => !seesAny(p, &.{
            "DOUBLE PRECISION",  "CHARACTER VARYING", "CHAR VARYING", "BIT VARYING",        "TIMESTAMP WITH",
            "TIMESTAMP WITHOUT", "TIME WITH",         "TIME WITHOUT", "NATIONAL CHARACTER", "NATIONAL CHAR",
        }) and next.keyword != .DEFAULT and !(next.keyword == .ARRAY),
        .quoted, .hole => true,
        else => false,
    };
    if (is_name) {
        p.advance();
        _ = hasAny(p, &.{ "INOUT", "IN", "OUT", "VARIADIC" });
    }
    try parseParameterType(p);
    if (has(p, "DEFAULT") or p.skipOperator("=")) try p.parseExpr();
    skipHoles(p);
}

/// A type, or `table.column%TYPE`
fn parseParameterType(p: *Parser) Error!void {
    try p.parseType();
    if (p.skipOperator("%")) try need(p, "TYPE");
}

fn alterPostgres(p: *Parser) Error!void {
    skipHoles(p);
    if (hasAny(p, &.{ "TABLE ALL", "INDEX ALL", "MATERIALIZED VIEW ALL" })) {
        try need(p, "IN TABLESPACE");
        return parseNamedOutline(p);
    }
    if (hasAny(p, &.{ "TABLE", "MATERIALIZED VIEW", "VIEW", "INDEX", "FOREIGN TABLE" })) {
        try parseIfExists(p);
        try parsePostgresRelation(p);
        if (p.tok.kind == .hole and atEnd(p)) return;
        if (try alterPostgresObject(p)) return;
        if (has(p, "ATTACH PARTITION")) {
            try p.parseTableName();
            if (!atEnd(p)) try parsePartitionBound(p);
            return;
        }
        if (has(p, "DETACH PARTITION")) {
            try p.parseTableName();
            _ = hasAny(p, &.{ "CONCURRENTLY", "FINALIZE" });
            return;
        }
        return parseList(p, alterPostgresTable);
    }
    if (has(p, "SEQUENCE")) {
        try parseIfExists(p);
        try p.parseTableName();
        if (try alterPostgresObject(p)) return;
        if (has(p, "OWNER")) {
            try need(p, "TO");
            return parsePostgresRole(p);
        }
        if (sees(p, "SET LOGGED") or sees(p, "SET UNLOGGED")) try need(p, "SET");
        if (!try parseSequenceOption(p)) return p.fail("a sequence option, RENAME TO, OWNER TO or SET SCHEMA");
        while (try parseSequenceOption(p)) {}
        return;
    }
    if (has(p, "TYPE")) {
        try parseDottedName(p);
        if (has(p, "ADD VALUE")) {
            try parseIfNotExists(p);
            try parseString(p);
            if (hasAny(p, &.{ "BEFORE", "AFTER" })) try parseString(p);
            return;
        }
        if (has(p, "RENAME VALUE")) {
            try parseString(p);
            try need(p, "TO");
            return parseString(p);
        }
        if (try alterPostgresObject(p)) return;
        if (has(p, "SET")) return p.parseBalanced();
        return parseList(p, alterPostgresAttribute);
    }
    if (has(p, "POLICY")) {
        try parseIfExists(p);
        try parseName(p);
        try need(p, "ON");
        try p.parseTableName();
        if (has(p, "RENAME TO")) return parseName(p);
        return parsePolicyRest(p);
    }
    if (!sees(p, "USER MAPPING") and hasAny(p, &.{ "ROLE", "USER", "GROUP" })) {
        if (!has(p, "ALL")) try parsePostgresRole(p);
        if (has(p, "RENAME TO")) return parseName(p);
        if (has(p, "IN DATABASE")) try parseName(p);
        if (try parseAlteredSetting(p)) return;
        if (hasAny(p, &.{ "ADD USER", "DROP USER" })) return parseList(p, parsePostgresRole);
        return parseRoleOptions(p);
    }
    if (has(p, "DATABASE")) {
        try parseName(p);
        if (has(p, "RENAME TO") or has(p, "SET TABLESPACE")) return parseName(p);
        if (has(p, "OWNER TO")) return parsePostgresRole(p);
        if (try parseAlteredSetting(p) or has(p, "REFRESH COLLATION VERSION")) return;
        return parseDatabaseOptions(p);
    }
    if (has(p, "SYSTEM")) {
        if (!try parseAlteredSetting(p)) return p.fail("SET or RESET");
        return;
    }
    for (postgres_kinds) |kind| if (has(p, kind)) return parseNamedOutline(p);
    if (hasAny(p, &.{ "DEFAULT PRIVILEGES", "CONSTRAINT", "LARGE OBJECT" })) return parseNamedOutline(p);
    return p.fail("TABLE or another kind of object");
}

/// The changes that most objects share, which come alone.
fn alterPostgresObject(p: *Parser) Error!bool {
    if (has(p, "RENAME")) {
        if (!has(p, "TO")) {
            // Each of these can also be the name of a column.
            if (p.peek().keyword != .TO) _ = hasAny(p, &.{ "COLUMN", "CONSTRAINT", "ATTRIBUTE" });
            try p.expectName("a column name or TO");
            try need(p, "TO");
        }
        try parseName(p);
        parseBehavior(p);
        return true;
    }
    if (has(p, "SET SCHEMA")) {
        try parseName(p);
        return true;
    }
    return false;
}

fn alterPostgresAttribute(p: *Parser) Error!void {
    if (has(p, "ADD")) {
        try need(p, "ATTRIBUTE");
        try parseAttribute(p);
    } else if (has(p, "DROP")) {
        try need(p, "ATTRIBUTE");
        try parseIfExists(p);
        try parseName(p);
    } else if (has(p, "ALTER")) {
        try need(p, "ATTRIBUTE");
        try parseName(p);
        _ = has(p, "SET DATA");
        try need(p, "TYPE");
        try p.parseType();
        if (has(p, "COLLATE")) try parseDottedName(p);
    } else if (has(p, "OWNER")) {
        try need(p, "TO");
        try parsePostgresRole(p);
    } else return p.fail("ADD VALUE, ADD ATTRIBUTE, RENAME TO or another change");
    parseBehavior(p);
}

/// One of the changes of ALTER TABLE.
fn alterPostgresTable(p: *Parser) Error!void {
    if (p.tok.kind == .hole and atItemEnd(p)) return skipHoles(p);
    if (has(p, "ADD")) {
        if (has(p, "COLUMN")) {
            try parseIfNotExists(p);
            return parsePostgresColumn(p);
        }
        if (try parsePostgresTableConstraint(p)) return;
        try parseIfNotExists(p);
        return parsePostgresColumn(p);
    }
    if (has(p, "ALTER CONSTRAINT")) {
        try parseName(p);
        while (hasAny(p, &.{ "NO INHERIT", "INHERIT" }) or try parseConstraintAttribute(p)) {}
        return;
    }
    if (has(p, "ALTER")) {
        _ = has(p, "COLUMN");
        // A column of an index goes by its number.
        if (p.tok.kind == .number) p.advance() else try parseColumnName(p);
        return alterPostgresColumn(p);
    }
    if (has(p, "VALIDATE")) {
        try need(p, "CONSTRAINT");
        return parseName(p);
    }
    if (has(p, "DROP")) {
        if (!has(p, "CONSTRAINT")) _ = has(p, "COLUMN");
        try parseIfExists(p);
        try parseName(p);
        return parseBehavior(p);
    }
    if (has(p, "OWNER")) {
        try need(p, "TO");
        return parsePostgresRole(p);
    }
    if (has(p, "SET")) {
        if (p.at(.lparen)) return parseOptions(p);
        if (hasAny(p, &.{ "TABLESPACE", "ACCESS METHOD" })) {
            if (!has(p, "DEFAULT")) try parseName(p);
            return;
        }
        return needAny(p, &.{ "LOGGED", "UNLOGGED", "WITHOUT CLUSTER", "WITHOUT OIDS" }, "SCHEMA, TABLESPACE, LOGGED, UNLOGGED or (");
    }
    if (has(p, "RESET")) return parseOptions(p);
    if (has(p, "CLUSTER")) {
        try need(p, "ON");
        return parseName(p);
    }
    if (hasAny(p, &.{ "ENABLE ROW", "DISABLE ROW" })) return need(p, "LEVEL SECURITY");
    if (hasAny(p, &.{ "FORCE", "NO FORCE" })) return need(p, "ROW LEVEL SECURITY");
    if (hasAny(p, &.{ "ENABLE", "DISABLE" })) {
        _ = hasAny(p, &.{ "ALWAYS", "REPLICA" });
        try needAny(p, &.{ "TRIGGER", "RULE" }, "TRIGGER, RULE or ROW LEVEL SECURITY");
        if (!hasAny(p, &.{ "ALL", "USER" })) try parseName(p);
        return;
    }
    if (hasAny(p, &.{ "NO INHERIT", "INHERIT" })) return p.parseTableName();
    if (has(p, "NOT OF")) return;
    if (has(p, "OF")) return parseDottedName(p);
    if (has(p, "REPLICA")) {
        try need(p, "IDENTITY");
        if (has(p, "USING")) {
            try need(p, "INDEX");
            return parseName(p);
        }
        return needAny(p, &.{ "NOTHING", "FULL", "DEFAULT" }, "NOTHING, FULL, DEFAULT or USING INDEX");
    }
    if (has(p, "OPTIONS")) return parseGroup(p, parseGenericOption);
    if (hasAny(p, &.{ "DEPENDS", "NO DEPENDS" })) {
        try need(p, "ON EXTENSION");
        return parseName(p);
    }
    return p.fail("ADD, DROP, ALTER, RENAME or another change");
}

/// What follows ALTER COLUMN name
fn alterPostgresColumn(p: *Parser) Error!void {
    if (p.tok.kind == .hole and atItemEnd(p)) return skipHoles(p);
    if (has(p, "SET DATA")) {
        try need(p, "TYPE");
        return alterPostgresColumnType(p);
    }
    if (has(p, "TYPE")) return alterPostgresColumnType(p);
    if (has(p, "DROP IDENTITY") or has(p, "DROP EXPRESSION")) return parseIfExists(p);
    if (has(p, "DROP")) return needAny(p, &.{ "DEFAULT", "NOT NULL" }, "DEFAULT, NOT NULL, IDENTITY or EXPRESSION");
    if (has(p, "ADD")) {
        try need(p, "GENERATED");
        return parseGenerated(p);
    }
    if (has(p, "RESET")) return parseOptions(p);
    if (has(p, "OPTIONS")) return parseGroup(p, parseGenericOption);
    if (has(p, "SET")) {
        if (has(p, "DEFAULT")) return p.parseExpr();
        if (has(p, "NOT")) return need(p, "NULL");
        if (has(p, "STATISTICS")) {
            if (!has(p, "DEFAULT")) try parseNumber(p);
            return;
        }
        if (hasAny(p, &.{ "STORAGE", "COMPRESSION" })) {
            if (!has(p, "DEFAULT")) try parseName(p);
            return;
        }
        if (has(p, "EXPRESSION")) {
            try need(p, "AS");
            return parseCondition(p);
        }
        if (p.at(.lparen)) return parseOptions(p);
        if (has(p, "GENERATED")) {
            try needAny(p, &.{ "ALWAYS", "BY DEFAULT" }, "ALWAYS or BY DEFAULT");
        } else if (!try parseSequenceOption(p)) return p.fail("DEFAULT, NOT NULL, DATA TYPE or another property");
    } else if (!sees(p, "RESTART")) return p.fail("TYPE, SET, DROP or ADD GENERATED");
    // The options of an identity column
    while (true) {
        if (has(p, "SET")) {
            if (has(p, "GENERATED")) {
                try needAny(p, &.{ "ALWAYS", "BY DEFAULT" }, "ALWAYS or BY DEFAULT");
            } else if (!try parseSequenceOption(p)) return p.fail("a sequence option");
        } else if (!sees(p, "RESTART") or !try parseSequenceOption(p)) return;
    }
}

fn alterPostgresColumnType(p: *Parser) Error!void {
    try p.parseType();
    if (has(p, "COLLATE")) try parseDottedName(p);
    if (has(p, "USING")) try p.parseExpr();
    skipHoles(p);
}

fn dropPostgres(p: *Parser) Error!void {
    skipHoles(p);
    if (has(p, "INDEX")) {
        _ = has(p, "CONCURRENTLY");
        try parseIfExists(p);
        try parseList(p, parseTableName);
        return parseBehavior(p);
    }
    if (hasAny(p, &.{ "TABLE", "MATERIALIZED VIEW", "VIEW", "SEQUENCE", "FOREIGN TABLE", "SCHEMA", "EXTENSION", "DOMAIN", "COLLATION", "STATISTICS" })) {
        try parseIfExists(p);
        try parseList(p, parseTableName);
        return parseBehavior(p);
    }
    if (has(p, "TYPE")) {
        try parseIfExists(p);
        try parseList(p, syntax.Parser.parseType);
        return parseBehavior(p);
    }
    if (hasAny(p, &.{ "TRIGGER", "POLICY", "RULE" })) {
        try parseIfExists(p);
        try parseName(p);
        try need(p, "ON");
        try p.parseTableName();
        return parseBehavior(p);
    }
    if (hasAny(p, &.{ "FUNCTION", "PROCEDURE", "ROUTINE" })) {
        try parseIfExists(p);
        try parseList(p, parseSignature);
        return parseBehavior(p);
    }
    if (has(p, "USER MAPPING")) return parseNamedOutline(p);
    if (hasAny(p, &.{ "ROLE", "USER", "GROUP" })) {
        try parseIfExists(p);
        return parseList(p, parsePostgresRole);
    }
    if (has(p, "DATABASE")) {
        try parseIfExists(p);
        try parseName(p);
        const has_with = has(p, "WITH");
        if (has_with or p.at(.lparen)) try p.parseBalanced();
        return;
    }
    if (has(p, "OWNED")) {
        try need(p, "BY");
        try parseList(p, parsePostgresRole);
        return parseBehavior(p);
    }
    for (postgres_kinds) |kind| if (has(p, kind)) return parseNamedOutline(p);
    return p.fail(expected_kind);
}

/// `name` or `name(types)`
fn parseSignature(p: *Parser) Error!void {
    try parseDottedName(p);
    if (!p.skip(.lparen) or p.skip(.rparen)) return;
    try parseList(p, parseParameter);
    try p.expect(.rparen, ", or )");
}

// --- SQLite ------------------------------------------------------------------

fn parseSqlite(p: *Parser) Error!void {
    if (has(p, "CREATE")) return createSqlite(p);
    if (has(p, "ALTER")) return alterSqlite(p);
    if (has(p, "DROP")) {
        skipHoles(p);
        try needAny(p, &.{ "TABLE", "INDEX", "VIEW", "TRIGGER" }, "TABLE, INDEX, VIEW or TRIGGER");
        try parseIfExists(p);
        return p.parseTableName();
    }
    if (has(p, "BEGIN")) {
        _ = hasAny(p, &.{ "DEFERRED", "IMMEDIATE", "EXCLUSIVE" });
        return parseSqliteTransaction(p);
    }
    if (hasAny(p, &.{ "COMMIT", "END" })) return parseSqliteTransaction(p);
    if (has(p, "ROLLBACK")) {
        try parseSqliteTransaction(p);
        if (!has(p, "TO")) return;
        _ = has(p, "SAVEPOINT");
        return parseName(p);
    }
    if (has(p, "SAVEPOINT")) return parseName(p);
    if (has(p, "RELEASE")) {
        _ = has(p, "SAVEPOINT");
        return parseName(p);
    }
    if (has(p, "PRAGMA")) {
        try p.parseTableName();
        if (p.skipOperator("=")) return parseOptionValue(p);
        if (p.skip(.lparen)) {
            try parseOptionValue(p);
            try p.expect(.rparen, ")");
        }
        return;
    }
    if (has(p, "ATTACH")) {
        _ = has(p, "DATABASE");
        try p.parseExpr();
        try need(p, "AS");
        try p.parseExpr();
        if (has(p, "KEY")) try p.parseExpr();
        return;
    }
    if (has(p, "DETACH")) {
        _ = has(p, "DATABASE");
        return p.parseExpr();
    }
    if (has(p, "VACUUM")) {
        if (!atEnd(p) and !sees(p, "INTO")) try parseName(p);
        if (has(p, "INTO")) try p.parseExpr();
        return;
    }
    if (hasAny(p, &.{ "ANALYZE", "REINDEX" })) {
        if (!atEnd(p)) try p.parseTableName();
        return;
    }
    return p.fail("a statement");
}

fn parseSqliteTransaction(p: *Parser) Error!void {
    if (has(p, "TRANSACTION") and !atEnd(p) and !sees(p, "TO")) try parseName(p);
}

fn createSqlite(p: *Parser) Error!void {
    skipHoles(p);
    const is_unique = has(p, "UNIQUE");
    if (has(p, "INDEX")) {
        try parseIfNotExists(p);
        try p.parseTableName();
        try need(p, "ON");
        try p.expectName("a table name");
        try p.expect(.lparen, "(");
        try p.parseOrderItems();
        skipHoles(p);
        try p.expect(.rparen, ", or )");
        if (has(p, "WHERE")) try p.parseExpr();
        return;
    }
    if (is_unique) return p.fail("INDEX");
    if (has(p, "VIRTUAL")) {
        try need(p, "TABLE");
        try parseIfNotExists(p);
        try p.parseTableName();
        try need(p, "USING");
        try p.expectName("a module");
        // The arguments mean something to the module only.
        if (p.at(.lparen)) try skipGroup(p);
        return;
    }
    _ = hasAny(p, &.{ "TEMPORARY", "TEMP" });
    skipHoles(p);
    if (has(p, "TABLE")) return createSqliteTable(p);
    if (has(p, "VIEW")) {
        try parseIfNotExists(p);
        try p.parseTableName();
        if (p.at(.lparen)) try parseGroup(p, parseColumnName);
        return parseViewQuery(p);
    }
    if (has(p, "TRIGGER")) return createSqliteTrigger(p);
    return p.fail("TABLE, INDEX, VIEW or TRIGGER");
}

/// A parenthesised group of any tokens.
fn skipGroup(p: *Parser) Error!void {
    const end = p.afterGroup(p.find(.lparen, .none).?);
    const open = p.tok;
    while (p.tok.start < end.start) p.advance();
    if (p.lastKind(open) != .rparen) return p.fail("a closing parenthesis");
}

fn createSqliteTable(p: *Parser) Error!void {
    try parseIfNotExists(p);
    try p.parseTableName();
    if (p.tok.kind == .hole and atEnd(p)) return;
    if (has(p, "AS")) return p.parseQuery();
    try p.expect(.lparen, "( or AS");
    var has_constraints = false;
    while (true) {
        if (try parseSqliteTableConstraint(p)) {
            has_constraints = true;
            // Between constraints the comma is optional.
            while (try parseSqliteTableConstraint(p)) {}
        } else if (has_constraints and p.tok.kind != .hole) {
            return p.fail("a table constraint, as columns come before them");
        } else try parseSqliteColumn(p);
        if (!p.skip(.comma)) break;
    }
    skipHoles(p);
    try p.expect(.rparen, if (has_constraints) "a table constraint, a comma or )" else "a column constraint, a comma or )");
    if (atEnd(p)) return;
    while (true) {
        try needAny(p, &.{ "WITHOUT ROWID", "STRICT" }, "WITHOUT ROWID or STRICT");
        if (!p.skip(.comma)) return;
    }
}

fn parseSqliteColumn(p: *Parser) Error!void {
    try p.expectName("a column or constraint");
    // Any words make a type here, also none.
    if (p.tok.kind == .string or p.tok.kind == .quoted or p.tok.kind == .hole or (p.tok.kind == .word and !p.isReserved(p.tok.keyword))) {
        while (true) {
            switch (p.tok.kind) {
                .string, .quoted, .hole => {},
                .word => if (p.isReserved(p.tok.keyword)) break,
                else => break,
            }
            p.advance();
        }
        if (p.tok.kind == .lparen) try p.parseTypeArgs();
    }
    while (true) {
        if (has(p, "CONSTRAINT")) {
            try p.expectName("a constraint name");
        } else if (has(p, "NOT NULL") or has(p, "NULL") or has(p, "UNIQUE")) {
            try parseSqliteConflict(p);
        } else if (has(p, "PRIMARY")) {
            try need(p, "KEY");
            _ = hasAny(p, &.{ "ASC", "DESC" });
            try parseSqliteConflict(p);
            _ = has(p, "AUTOINCREMENT");
        } else if (has(p, "CHECK")) {
            try parseCondition(p);
        } else if (has(p, "DEFAULT")) {
            try parseSqliteDefault(p);
        } else if (has(p, "REFERENCES")) {
            try parseReferences(p);
        } else if (try parseDeferrable(p)) {
            // Nothing more.
        } else if (has(p, "COLLATE")) {
            try p.expectName("a collation");
        } else if (has(p, "GENERATED ALWAYS AS") or has(p, "AS")) {
            try parseCondition(p);
            // STORED or VIRTUAL
            if (p.tok.kind == .word and !p.isReserved(p.tok.keyword)) p.advance();
        } else return endColumn(p);
    }
}

fn parseSqliteDefault(p: *Parser) Error!void {
    switch (p.tok.kind) {
        .lparen => return parseCondition(p),
        .operator, .number => return parseNumber(p),
        .string, .quoted, .hole => p.advance(),
        .word => {
            if (p.isReserved(p.tok.keyword) and p.tok.keyword != .NULL) return p.fail("a literal, or an expression in parentheses");
            p.advance();
            if (p.tok.kind == .lparen) return p.fail("parentheses around the whole expression");
        },
        else => return p.fail("a literal, or an expression in parentheses"),
    }
}

/// ON CONFLICT action
fn parseSqliteConflict(p: *Parser) Error!void {
    if (!has(p, "ON")) return;
    try need(p, "CONFLICT");
    try needAny(p, &.{ "ROLLBACK", "ABORT", "FAIL", "IGNORE", "REPLACE" }, "ROLLBACK, ABORT, FAIL, IGNORE or REPLACE");
}

fn parseDeferrable(p: *Parser) Error!bool {
    if (!hasAny(p, &.{ "DEFERRABLE", "NOT DEFERRABLE" })) return false;
    if (has(p, "INITIALLY")) try needAny(p, &.{ "DEFERRED", "IMMEDIATE" }, "DEFERRED or IMMEDIATE");
    return true;
}

fn parseSqliteTableConstraint(p: *Parser) Error!bool {
    if (has(p, "CONSTRAINT")) {
        try p.expectName("a constraint name");
    } else if (has(p, "PRIMARY") or sees(p, "UNIQUE")) {
        if (!has(p, "UNIQUE")) try need(p, "KEY");
        try p.expect(.lparen, "(");
        try p.parseOrderItems();
        _ = has(p, "AUTOINCREMENT");
        try p.expect(.rparen, ", or )");
        try parseSqliteConflict(p);
    } else if (has(p, "CHECK")) {
        try parseCondition(p);
        try parseSqliteConflict(p);
    } else if (has(p, "FOREIGN")) {
        try need(p, "KEY");
        try parseGroup(p, parseColumnName);
        try need(p, "REFERENCES");
        try parseReferences(p);
        _ = try parseDeferrable(p);
    } else return false;
    return true;
}

fn createSqliteTrigger(p: *Parser) Error!void {
    try parseIfNotExists(p);
    try p.parseTableName();
    _ = hasAny(p, &.{ "BEFORE", "AFTER", "INSTEAD OF" });
    if (has(p, "UPDATE")) {
        if (has(p, "OF")) try parseList(p, parseColumnName);
    } else try needAny(p, &.{ "INSERT", "DELETE" }, "INSERT, UPDATE or DELETE");
    try need(p, "ON");
    try p.parseTableName();
    if (has(p, "FOR")) try need(p, "EACH ROW");
    if (has(p, "WHEN")) try p.parseExpr();
    try need(p, "BEGIN");
    try parseBody(p);
    try need(p, "END");
}

fn alterSqlite(p: *Parser) Error!void {
    try need(p, "TABLE");
    try p.parseTableName();
    if (p.tok.kind == .hole and atEnd(p)) return;
    if (has(p, "RENAME")) {
        if (!has(p, "TO")) {
            _ = has(p, "COLUMN");
            try p.expectName("a column name or TO");
            try need(p, "TO");
        }
        return parseName(p);
    }
    // Constraints can be changed since SQLite 3.53.
    if (has(p, "ADD")) {
        if (has(p, "CONSTRAINT")) {
            try p.expectName("a constraint name");
            if (!sees(p, "CHECK")) return p.fail("CHECK");
        }
        if (sees(p, "CHECK")) {
            _ = try parseSqliteTableConstraint(p);
            return;
        }
        _ = has(p, "COLUMN");
        return parseSqliteColumn(p);
    }
    if (has(p, "DROP")) {
        if (!has(p, "COLUMN")) _ = has(p, "CONSTRAINT");
        return parseName(p);
    }
    if (has(p, "ALTER")) {
        _ = has(p, "COLUMN");
        try parseColumnName(p);
        if (has(p, "DROP")) return need(p, "NOT NULL");
        try need(p, "SET NOT NULL");
        return parseSqliteConflict(p);
    }
    return p.fail("ADD, DROP, ALTER or RENAME");
}

// --- MySQL and MariaDB -------------------------------------------------------

fn parseMysql(p: *Parser) Error!void {
    if (has(p, "CREATE")) return createMysql(p);
    if (has(p, "ALTER")) return alterMysql(p);
    if (has(p, "DROP")) return dropMysql(p);
    if (has(p, "TRUNCATE")) {
        _ = has(p, "TABLE");
        return p.parseTableName();
    }
    if (has(p, "RENAME")) {
        if (!has(p, "USER")) try needAny(p, &.{ "TABLE", "TABLES" }, "TABLE or USER") else return parseNamedOutline(p);
        return parseList(p, parseRenaming);
    }
    if (has(p, "START TRANSACTION")) {
        if (atEnd(p)) return;
        while (true) {
            try needAny(p, &.{ "WITH CONSISTENT SNAPSHOT", "READ WRITE", "READ ONLY" }, "READ ONLY, READ WRITE or WITH CONSISTENT SNAPSHOT");
            if (!p.skip(.comma)) return;
        }
    }
    if (has(p, "ROLLBACK")) {
        _ = has(p, "WORK");
        if (!has(p, "TO")) return parseMysqlChain(p);
        _ = has(p, "SAVEPOINT");
        return parseName(p);
    }
    if (has(p, "COMMIT")) {
        _ = has(p, "WORK");
        return parseMysqlChain(p);
    }
    if (has(p, "SAVEPOINT")) return parseName(p);
    if (has(p, "RELEASE")) {
        try need(p, "SAVEPOINT");
        return parseName(p);
    }
    if (has(p, "SET")) return parseMysqlSet(p);
    if (hasAny(p, &.{ "START", "STOP" })) {
        try needAny(p, &.{ "REPLICA", "SLAVE", "ALL", "GROUP_REPLICATION" }, "TRANSACTION, REPLICA or GROUP_REPLICATION");
        return p.parseOutline();
    }
    if (has(p, "BEGIN")) {
        // MariaDB: BEGIN NOT ATOMIC and statements
        if (has(p, "NOT ATOMIC")) return skipRest(p);
        _ = has(p, "WORK");
        return;
    }
    return parseOther(p, &.{
        "ANALYZE", "BINLOG",   "CACHE",  "CALL",      "CHANGE",  "CHECK", "CHECKSUM", "CLONE", "DEALLOCATE", "DELIMITER",
        "DESC",    "DESCRIBE", "DO",     "EXECUTE",   "FLUSH",   "GRANT", "HANDLER",  "HELP",  "IMPORT",     "INSTALL",
        "KILL",    "LOAD",     "LOCK",   "OPTIMIZE",  "PREPARE", "PURGE", "REPAIR",   "RESET", "RESTART",    "REVOKE",
        "SHOW",    "SHUTDOWN", "SIGNAL", "UNINSTALL", "UNLOCK",  "USE",   "XA",
    });
}

/// `NAMES utf8mb4` and `CHARACTER SET utf8mb4`, which can be among variables.
fn parseMysqlNames(p: *Parser) Error!bool {
    const is_names = p.peek().kind != .operator and has(p, "NAMES");
    if (!is_names and !hasAny(p, &.{ "CHARACTER SET", "CHAR SET", "CHARSET" })) return false;
    if (p.tok.kind == .string) p.advance() else if (!hasAny(p, &.{ "DEFAULT", "BINARY" })) try p.expectName("a character set");
    if (is_names and has(p, "COLLATE")) try parseOptionValue(p);
    return true;
}

fn parseMysqlSet(p: *Parser) Error!void {
    if (sees(p, "PASSWORD") or seesAny(p, &.{ "ROLE", "DEFAULT ROLE", "RESOURCE GROUP", "STATEMENT" })) return parseNamedOutline(p);
    const scopes: []const []const u8 = &.{ "GLOBAL", "SESSION", "LOCAL", "PERSIST", "PERSIST_ONLY" };
    while (true) {
        if (try parseMysqlNames(p)) {
            if (p.skip(.comma)) continue;
            return skipHoles(p);
        }
        if (p.peek().kind != .operator) _ = hasAny(p, scopes);
        if (has(p, "TRANSACTION")) {
            while (true) {
                if (has(p, "ISOLATION")) {
                    try need(p, "LEVEL");
                    try needAny(p, &.{ "READ COMMITTED", "READ UNCOMMITTED", "REPEATABLE READ", "SERIALIZABLE" }, "READ COMMITTED, REPEATABLE READ or SERIALIZABLE");
                } else try needAny(p, &.{ "READ ONLY", "READ WRITE" }, "ISOLATION LEVEL, READ ONLY or READ WRITE");
                if (!p.skip(.comma)) return;
            }
        }
        const is_hole = p.tok.kind == .hole;
        if (p.tok.kind == .param) p.advance() else try p.expectName("a variable");
        try p.parseDotted();
        // A hole may hold the whole assignment.
        if (!is_hole or p.tok.kind == .operator) {
            if (!p.skipOperator("=") and !p.skipOperator(":=")) return p.fail("=");
            // These words are values on their own only: BINARY 'x' is an expression.
            const is_last = switch (p.peek().kind) {
                .comma, .semicolon, .end, .hole => true,
                else => false,
            };
            if (!is_last or !hasAny(p, &.{ "ON", "ALL", "BINARY", "DEFAULT", "ROW", "SYSTEM" })) try p.parseExpr();
        }
        if (!p.skip(.comma)) return skipHoles(p);
    }
}

fn parseMysqlChain(p: *Parser) Error!void {
    const chains = has(p, "AND CHAIN");
    if (!chains) try parseChain(p);
    if (!has(p, "NO RELEASE") and !chains) _ = has(p, "RELEASE");
}

fn parseRenaming(p: *Parser) Error!void {
    try p.parseTableName();
    try need(p, "TO");
    try p.parseTableName();
}

fn createMysql(p: *Parser) Error!void {
    skipHoles(p);
    if (has(p, "OR")) try need(p, "REPLACE");
    if (has(p, "TEMPORARY")) {
        try need(p, "TABLE");
        return createMysqlTable(p);
    }
    if (has(p, "TABLE")) return createMysqlTable(p);
    _ = hasAny(p, &.{ "ONLINE", "OFFLINE" });
    const is_special = hasAny(p, &.{ "UNIQUE", "FULLTEXT", "SPATIAL", "VECTOR" });
    if (has(p, "INDEX")) {
        try parseIfNotExists(p);
        try p.expectName("an index name");
        if (has(p, "USING")) try parseName(p);
        try need(p, "ON");
        try p.parseTableName();
        try parseGroup(p, parseMysqlKeyPart);
        while (try parseMysqlIndexOption(p) or try parseMysqlAlgorithm(p)) {}
        return;
    }
    if (is_special) {
        if (!has(p, "REFERENCE SYSTEM")) return p.fail("INDEX");
        return parseNamedOutline(p);
    }
    if (hasAny(p, &.{ "DATABASE", "SCHEMA" })) {
        try parseIfNotExists(p);
        try parseName(p);
        while (try parseMysqlDatabaseOption(p)) {}
        return;
    }
    try parseMysqlViewOptions(p);
    if (has(p, "VIEW")) return createMysqlView(p);
    if (has(p, "TRIGGER")) {
        try parseIfNotExists(p);
        try parseDottedName(p);
        try needAny(p, &.{ "BEFORE", "AFTER" }, "BEFORE or AFTER");
        try needAny(p, &.{ "INSERT", "UPDATE", "DELETE" }, "INSERT, UPDATE or DELETE");
        try need(p, "ON");
        try p.parseTableName();
        try need(p, "FOR EACH ROW");
        if (atEnd(p)) return p.fail("a statement");
        return skipRest(p);
    }
    _ = has(p, "AGGREGATE");
    // Their bodies contain whole statements.
    if (hasAny(p, &.{ "PROCEDURE", "FUNCTION" })) {
        try parseIfNotExists(p);
        try parseDottedName(p);
        if (!p.at(.lparen) and !sees(p, "RETURNS")) return p.fail("(");
        return skipRest(p);
    }
    if (hasAny(p, &.{ "EVENT", "PACKAGE" })) {
        try parseIfNotExists(p);
        _ = has(p, "BODY");
        try parseDottedName(p);
        return skipRest(p);
    }
    if (has(p, "SEQUENCE")) {
        try parseIfNotExists(p);
        try p.parseTableName();
        return parseMysqlSequence(p);
    }
    try needAny(p, &.{ "USER", "ROLE", "SERVER", "TABLESPACE", "UNDO TABLESPACE", "LOGFILE GROUP", "RESOURCE GROUP" }, expected_kind);
    return parseNamedOutline(p);
}

/// The options of a sequence, which only MariaDB has.
fn parseMysqlSequence(p: *Parser) Error!void {
    while (true) {
        if (hasAny(p, &.{ "NO MINVALUE", "NOMINVALUE", "NO MAXVALUE", "NOMAXVALUE", "NO CACHE", "NOCACHE", "NO CYCLE", "NOCYCLE", "CYCLE" })) {
            // Nothing more.
        } else if (hasAny(p, &.{ "START", "INCREMENT", "MINVALUE", "MAXVALUE", "CACHE" })) {
            if (!hasAny(p, &.{ "WITH", "BY" })) _ = p.skipOperator("=");
            try parseNumber(p);
        } else if (has(p, "RESTART")) {
            const has_value = has(p, "WITH") or p.skipOperator("=");
            if (has_value or p.tok.kind == .number) try parseNumber(p);
        } else if (has(p, "AS")) {
            try parseMysqlType(p);
        } else if (!try parseMysqlTableOption(p)) return skipHoles(p);
    }
}

/// ALGORITHM, DEFINER and SQL SECURITY
fn parseMysqlViewOptions(p: *Parser) Error!void {
    while (true) {
        if (has(p, "ALGORITHM")) {
            try p.expectOperator("=");
            try needAny(p, &.{ "UNDEFINED", "MERGE", "TEMPTABLE" }, "UNDEFINED, MERGE or TEMPTABLE");
        } else if (has(p, "DEFINER")) {
            try p.expectOperator("=");
            switch (p.tok.kind) {
                .word, .quoted, .string, .param, .hole => p.advance(),
                else => return p.fail("a user"),
            }
            if (p.skip(.lparen)) try p.expect(.rparen, ")");
            // 'name'@'host'
            if (p.tok.kind == .param) p.advance();
        } else if (has(p, "SQL")) {
            try need(p, "SECURITY");
            try needAny(p, &.{ "DEFINER", "INVOKER" }, "DEFINER or INVOKER");
        } else return;
    }
}

fn createMysqlView(p: *Parser) Error!void {
    try parseIfNotExists(p);
    try p.parseTableName();
    if (p.at(.lparen)) try parseGroup(p, parseColumnName);
    try parseViewQuery(p);
    try parseCheckOption(p);
}

fn parseMysqlDatabaseOption(p: *Parser) Error!bool {
    _ = has(p, "DEFAULT");
    if (try parseMysqlCharset(p, true)) return true;
    if (hasAny(p, &.{ "ENCRYPTION", "COMMENT", "READ ONLY" })) {
        _ = p.skipOperator("=");
        try parseOptionValue(p);
        return true;
    }
    return false;
}

/// CHARACTER SET and COLLATE
fn parseMysqlCharset(p: *Parser, takes_equals: bool) Error!bool {
    if (!hasAny(p, &.{ "CHARACTER SET", "CHAR SET", "CHARSET", "COLLATE" })) return false;
    if (takes_equals) _ = p.skipOperator("=");
    if (p.tok.kind != .string and !hasAny(p, &.{ "BINARY", "DEFAULT" })) {
        try p.expectName("the name of a character set or collation");
    } else if (p.tok.kind == .string) p.advance();
    return true;
}

fn createMysqlTable(p: *Parser) Error!void {
    try parseIfNotExists(p);
    try p.parseTableName();
    const is_hole = p.tok.kind == .hole;
    if (has(p, "LIKE")) return p.parseTableName();
    var has_columns = is_hole;
    if (p.at(.lparen) and !p.startsQuery(p.after(p.find(.lparen, .none).?))) {
        try p.expect(.lparen, "(");
        if (has(p, "LIKE")) {
            try p.parseTableName();
            return p.expect(.rparen, ")");
        }
        try parseList(p, parseMysqlElement);
        try p.expect(.rparen, "a column attribute, a comma or )");
        has_columns = true;
    }
    while (try parseMysqlTableOption(p)) _ = p.skip(.comma);
    try parseMysqlPartitioning(p);
    _ = hasAny(p, &.{ "IGNORE", "REPLACE" });
    if (has(p, "AS") or p.at(.lparen) or seesAny(p, &.{ "SELECT", "WITH", "VALUES", "TABLE" })) {
        if (p.at(.end)) return p.fail("a query");
        return p.parseQuery();
    }
    if (!has_columns) return p.fail("( and the columns, LIKE or a query");
}

/// A column, index or constraint in CREATE TABLE.
fn parseMysqlElement(p: *Parser) Error!void {
    if (try parseMysqlConstraint(p)) return;
    const is_hole = p.tok.kind == .hole;
    try p.expectName("a column, index or constraint");
    if (is_hole and atItemEnd(p)) return skipHoles(p);
    try parseMysqlColumnRest(p);
}

fn parseMysqlColumn(p: *Parser) Error!void {
    const is_hole = p.tok.kind == .hole;
    try parseColumnName(p);
    if (is_hole and atItemEnd(p)) return skipHoles(p);
    try parseMysqlColumnRest(p);
}

/// An index or constraint; false if there is none.
fn parseMysqlConstraint(p: *Parser) Error!bool {
    const is_constraint = has(p, "CONSTRAINT");
    if (is_constraint) {
        try parseIfNotExists(p);
        if (!seesAny(p, &.{ "PRIMARY", "UNIQUE", "FOREIGN", "CHECK" })) try p.expectName("a constraint name");
    }
    if (has(p, "PRIMARY")) {
        try need(p, "KEY");
        try parseIfNotExists(p);
        if (p.atName() and !sees(p, "USING") and p.tok.kind != .hole) try parseName(p);
        try parseMysqlIndexRest(p);
    } else if (has(p, "UNIQUE")) {
        _ = hasAny(p, &.{ "INDEX", "KEY" });
        try parseMysqlIndexName(p);
    } else if (has(p, "FOREIGN")) {
        try need(p, "KEY");
        try parseIfNotExists(p);
        if (!p.at(.lparen)) try p.expectName("an index name or (");
        try parseGroup(p, parseMysqlKeyPart);
        try need(p, "REFERENCES");
        try parseReferences(p);
    } else if (has(p, "CHECK")) {
        try parseMysqlCheck(p);
    } else if (is_constraint) {
        return p.fail("PRIMARY KEY, UNIQUE, FOREIGN KEY or CHECK");
    } else if (hasAny(p, &.{ "INDEX", "KEY" })) {
        try parseMysqlIndexName(p);
    } else if (hasAny(p, &.{ "FULLTEXT", "SPATIAL", "VECTOR INDEX", "VECTOR KEY" })) {
        _ = hasAny(p, &.{ "INDEX", "KEY" });
        try parseMysqlIndexName(p);
    } else if (has(p, "PERIOD FOR")) {
        // MariaDB
        try parseName(p);
        try parseGroup(p, parseColumnName);
    } else return false;
    skipHoles(p);
    return true;
}

fn parseMysqlCheck(p: *Parser) Error!void {
    try parseCondition(p);
    _ = hasAny(p, &.{ "ENFORCED", "NOT ENFORCED" });
}

fn parseMysqlIndexName(p: *Parser) Error!void {
    try parseIfNotExists(p);
    if (!p.at(.lparen) and !sees(p, "USING")) try p.expectName("an index name or (");
    try parseMysqlIndexRest(p);
}

fn parseMysqlIndexRest(p: *Parser) Error!void {
    if (hasAny(p, &.{ "USING", "TYPE" })) try needAny(p, &.{ "BTREE", "HASH", "RTREE" }, "BTREE or HASH");
    try parseGroup(p, parseMysqlKeyPart);
    while (try parseMysqlIndexOption(p)) {}
}

/// `column`, `column(10) DESC` or `(expression)`
fn parseMysqlKeyPart(p: *Parser) Error!void {
    if (p.tok.kind == .lparen) {
        try parseCondition(p);
    } else {
        try p.expectName("a column, or an expression in parentheses");
        if (p.skip(.lparen)) {
            try parseNumber(p);
            try p.expect(.rparen, ")");
        }
    }
    _ = hasAny(p, &.{ "ASC", "DESC" });
    // MariaDB
    _ = has(p, "WITHOUT OVERLAPS");
    skipHoles(p);
}

fn parseMysqlIndexOption(p: *Parser) Error!bool {
    if (hasAny(p, &.{ "USING", "TYPE" })) {
        try needAny(p, &.{ "BTREE", "HASH", "RTREE" }, "BTREE or HASH");
    } else if (has(p, "WITH PARSER")) {
        try parseName(p);
    } else if (hasAny(p, &.{ "KEY_BLOCK_SIZE", "ENGINE_ATTRIBUTE", "SECONDARY_ENGINE_ATTRIBUTE", "CLUSTERING", "DISTANCE", "M" })) {
        _ = p.skipOperator("=");
        try parseOptionValue(p);
    } else if (has(p, "COMMENT")) {
        try parseString(p);
    } else return hasAny(p, &.{ "VISIBLE", "INVISIBLE", "IGNORED", "NOT IGNORED" });
    return true;
}

/// ALGORITHM and LOCK
fn parseMysqlAlgorithm(p: *Parser) Error!bool {
    if (has(p, "ALGORITHM")) {
        _ = p.skipOperator("=");
        try needAny(p, &.{ "DEFAULT", "INSTANT", "INPLACE", "COPY", "NOCOPY" }, "DEFAULT, INSTANT, INPLACE or COPY");
    } else if (has(p, "LOCK")) {
        _ = p.skipOperator("=");
        try needAny(p, &.{ "DEFAULT", "NONE", "SHARED", "EXCLUSIVE" }, "DEFAULT, NONE, SHARED or EXCLUSIVE");
    } else return false;
    return true;
}

/// The type and attributes of a column.
fn parseMysqlColumnRest(p: *Parser) Error!void {
    try parseMysqlType(p);
    while (true) {
        if (hasAny(p, &.{
            "NOT NULL", "NULL",    "AUTO_INCREMENT", "UNIQUE KEY", "UNIQUE",       "KEY",                  "VISIBLE",                "INVISIBLE",
            "STORED",   "VIRTUAL", "PERSISTENT",     "ENFORCED",   "NOT ENFORCED", "SERIAL DEFAULT VALUE", "WITH SYSTEM VERSIONING", "WITHOUT SYSTEM VERSIONING",
        })) {
            // Nothing more.
        } else if (has(p, "PRIMARY")) {
            try need(p, "KEY");
        } else if (has(p, "DEFAULT")) {
            try parseMysqlDefault(p);
        } else if (has(p, "COMMENT")) {
            try parseString(p);
        } else if (has(p, "ON UPDATE")) {
            try needAny(p, &.{ "CURRENT_TIMESTAMP", "NOW", "LOCALTIME", "LOCALTIMESTAMP" }, "CURRENT_TIMESTAMP");
            if (p.at(.lparen)) try p.parseBalanced();
        } else if (has(p, "GENERATED ALWAYS")) {
            try need(p, "AS");
            try parseMysqlGenerated(p);
        } else if (has(p, "AS")) {
            try parseMysqlGenerated(p);
        } else if (has(p, "REFERENCES")) {
            try parseReferences(p);
        } else if (has(p, "CONSTRAINT")) {
            if (!sees(p, "CHECK")) try p.expectName("a constraint name");
            try need(p, "CHECK");
            try parseMysqlCheck(p);
        } else if (has(p, "CHECK")) {
            try parseMysqlCheck(p);
        } else if (hasAny(p, &.{ "COLUMN_FORMAT", "STORAGE" })) {
            try needAny(p, &.{ "FIXED", "DYNAMIC", "DEFAULT", "DISK", "MEMORY" }, "a format");
        } else if (hasAny(p, &.{ "ENGINE_ATTRIBUTE", "SECONDARY_ENGINE_ATTRIBUTE", "COMPRESSED" })) {
            if (p.skipOperator("=") or p.tok.kind == .string) try parseOptionValue(p);
        } else if (has(p, "SRID")) {
            try parseNumber(p);
        } else if (!try parseMysqlCharset(p, false)) return endColumn(p);
    }
}

fn parseMysqlGenerated(p: *Parser) Error!void {
    // MariaDB: GENERATED ALWAYS AS ROW START
    if (!hasAny(p, &.{ "ROW START", "ROW END" })) try parseCondition(p);
}

fn parseMysqlDefault(p: *Parser) Error!void {
    const next = p.peek().kind;
    switch (p.tok.kind) {
        .hole => return p.advance(),
        .lparen => return parseCondition(p),
        // MariaDB also takes expressions such as uuid().
        .word => if (has(p, "NEXT VALUE FOR")) {
            return p.parseTableName();
        } else if (next != .lparen and next != .string and !syntax.constants.contains(p.tok.keyword)) {
            return p.fail("a literal, or an expression in parentheses");
        },
        .number, .string, .quoted, .operator, .param => {},
        else => return p.fail("a literal, or an expression in parentheses"),
    }
    try p.parseOperands();
}

const mysql_integers: []const []const u8 = &.{
    "INT",     "INTEGER", "BIGINT", "TINYINT", "SMALLINT", "MEDIUMINT",        "INT1",   "INT2", "INT3",   "INT4",   "INT8", "MIDDLEINT",
    "DECIMAL", "NUMERIC", "DEC",    "FIXED",   "FLOAT",    "DOUBLE PRECISION", "DOUBLE", "REAL", "FLOAT4", "FLOAT8", "YEAR",
};

/// A value of an ENUM or SET: 'x' or 0x78
fn parseMysqlMember(p: *Parser) Error!void {
    if (p.tok.kind == .number and p.tok.end - p.tok.start > 2 and p.sql[p.tok.start] == '0') return p.advance();
    try parseString(p);
}

fn parseMysqlType(p: *Parser) Error!void {
    if (p.tok.kind == .hole) return p.advance();
    if (hasAny(p, mysql_integers)) {
        if (p.at(.lparen)) try p.parseTypeArgs();
        while (hasAny(p, &.{ "UNSIGNED", "SIGNED", "ZEROFILL" })) {}
        return;
    }
    if (hasAny(p, &.{
        "DATETIME",           "DATE",           "TIMESTAMP",  "TIME",    "BOOLEAN",    "BOOL",            "BIT",          "JSON",    "BLOB",           "TINYBLOB",
        "MEDIUMBLOB",         "LONGBLOB",       "BINARY",     "SERIAL",  "UUID",       "INET4",           "INET6",        "VECTOR",  "POINT",          "GEOMETRY",
        "GEOMETRYCOLLECTION", "GEOMCOLLECTION", "LINESTRING", "POLYGON", "MULTIPOINT", "MULTILINESTRING", "MULTIPOLYGON", "XMLTYPE", "LONG VARBINARY",
    })) {
        if (p.at(.lparen)) try p.parseTypeArgs();
        return;
    }
    if (hasAny(p, &.{ "VARCHAR", "VARCHARACTER", "VARBINARY", "NVARCHAR", "NATIONAL VARCHAR", "CHAR VARYING", "CHARACTER VARYING", "NCHAR VARCHAR", "NCHAR VARYING", "NATIONAL CHAR VARYING", "NATIONAL CHARACTER VARYING", "NATIONAL VARCHARACTER", "NCHAR VARCHARACTER" })) {
        if (!p.at(.lparen)) return p.fail("a length in parentheses");
        try p.parseTypeArgs();
    } else if (hasAny(p, &.{ "ENUM", "SET" })) {
        try parseGroup(p, parseMysqlMember);
    } else {
        // CHAR CHARACTER SET utf8mb4
        try needAny(p, &.{ "CHAR", "CHARACTER", "TEXT", "TINYTEXT", "MEDIUMTEXT", "LONGTEXT", "NCHAR", "NATIONAL CHARACTER", "NATIONAL CHAR", "LONG VARCHARACTER", "LONG VARCHAR", "LONG CHARACTER VARYING", "LONG CHAR VARYING", "LONG" }, "a type");
        if (p.at(.lparen)) try p.parseTypeArgs();
    }
    while (hasAny(p, &.{ "BINARY", "ASCII", "UNICODE", "BYTE" }) or try parseMysqlCharset(p, false)) {}
}

fn parseMysqlTableOption(p: *Parser) Error!bool {
    _ = has(p, "DEFAULT");
    if (try parseMysqlCharset(p, true)) return true;
    if (hasAny(p, &.{ "START TRANSACTION", "WITH SYSTEM VERSIONING" })) return true;
    if (has(p, "TABLESPACE")) {
        _ = p.skipOperator("=");
        try parseName(p);
        if (has(p, "STORAGE")) try needAny(p, &.{ "DISK", "MEMORY" }, "DISK or MEMORY");
        return true;
    }
    if (has(p, "UNION")) {
        _ = p.skipOperator("=");
        try p.expect(.lparen, "(");
        if (p.skip(.rparen)) return true;
        try parseList(p, parseTableName);
        try p.expect(.rparen, ", or )");
        return true;
    }
    if (!hasAny(p, &.{
        "ENGINE",                 "AUTO_INCREMENT",   "COMMENT",          "ROW_FORMAT",                 "AUTOEXTEND_SIZE",   "AVG_ROW_LENGTH",
        "CHECKSUM",               "COMPRESSION",      "CONNECTION",       "DATA DIRECTORY",             "INDEX DIRECTORY",   "DELAY_KEY_WRITE",
        "ENCRYPTION",             "ENGINE_ATTRIBUTE", "INSERT_METHOD",    "KEY_BLOCK_SIZE",             "MAX_ROWS",          "MIN_ROWS",
        "PACK_KEYS",              "PASSWORD",         "SECONDARY_ENGINE", "SECONDARY_ENGINE_ATTRIBUTE", "STATS_AUTO_RECALC", "STATS_PERSISTENT",
        "STATS_SAMPLE_PAGES",     "STORAGE",          "ENCRYPTED",        "ENCRYPTION_KEY_ID",          "PAGE_CHECKSUM",     "PAGE_COMPRESSED",
        "PAGE_COMPRESSION_LEVEL", "TRANSACTIONAL",    "SEQUENCE",         "TABLE_CHECKSUM",             "IETF_QUOTES",       "NODEGROUP",
    })) return false;
    _ = p.skipOperator("=");
    try parseOptionValue(p);
    return true;
}

/// PARTITION BY and everything after it
fn parseMysqlPartitioning(p: *Parser) Error!void {
    if (!has(p, "PARTITION")) return;
    try need(p, "BY");
    try parseMysqlPartitionKey(p);
    if (has(p, "PARTITIONS")) try parseNumber(p);
    if (has(p, "SUBPARTITION")) {
        try need(p, "BY");
        try parseMysqlPartitionKey(p);
        if (has(p, "SUBPARTITIONS")) try parseNumber(p);
    }
    if (p.at(.lparen)) try parseGroup(p, parseMysqlPartition);
}

fn parseMysqlPartitionKey(p: *Parser) Error!void {
    _ = has(p, "LINEAR");
    if (has(p, "HASH")) return parseCondition(p);
    if (has(p, "KEY")) {
        if (has(p, "ALGORITHM")) {
            try p.expectOperator("=");
            try parseNumber(p);
        }
        try p.expect(.lparen, "(");
        if (p.skip(.rparen)) return;
        try parseList(p, parseColumnName);
        return p.expect(.rparen, ", or )");
    }
    // MariaDB
    if (has(p, "SYSTEM_TIME")) {
        while (!atEnd(p) and !p.at(.lparen) and !sees(p, "PARTITIONS")) try p.parseBalanced();
        return;
    }
    try needAny(p, &.{ "RANGE", "LIST" }, "HASH, KEY, RANGE or LIST");
    if (has(p, "COLUMNS")) return parseGroup(p, parseColumnName);
    try parseCondition(p);
}

fn parseMysqlPartition(p: *Parser) Error!void {
    if (p.tok.kind == .hole and atItemEnd(p)) return skipHoles(p);
    try need(p, "PARTITION");
    try p.expectName("a partition name");
    if (has(p, "VALUES LESS")) {
        try need(p, "THAN");
        if (!has(p, "MAXVALUE")) try parseGroup(p, parseBound);
    } else if (has(p, "VALUES")) {
        if (!has(p, "IN")) return p.fail("LESS THAN or IN");
        try parseGroup(p, parseBound);
    } else _ = hasAny(p, &.{ "HISTORY", "CURRENT", "DEFAULT" });
    while (try parseMysqlTableOption(p)) {}
    if (p.at(.lparen)) try parseGroup(p, parseMysqlSubpartition);
    skipHoles(p);
}

fn parseMysqlSubpartition(p: *Parser) Error!void {
    try need(p, "SUBPARTITION");
    if (p.tok.kind == .string) p.advance() else try p.expectName("a partition name");
    while (try parseMysqlTableOption(p)) {}
}

fn parseBound(p: *Parser) Error!void {
    try p.enter();
    defer p.depth -= 1;
    if (has(p, "MAXVALUE")) return;
    if (p.tok.kind == .lparen) return parseGroup(p, parseBound);
    try p.parseExpr();
}

fn alterMysql(p: *Parser) Error!void {
    skipHoles(p);
    _ = has(p, "ONLINE");
    _ = has(p, "IGNORE");
    if (has(p, "TABLE")) {
        try parseIfExists(p);
        try p.parseTableName();
        // MariaDB
        if (has(p, "WAIT")) try parseNumber(p) else _ = has(p, "NOWAIT");
        if (atEnd(p)) return skipHoles(p);
        if (!seesAny(p, &.{ "PARTITION BY", "REMOVE PARTITIONING" })) try parseList(p, alterMysqlTable);
        try parseMysqlPartitioning(p);
        _ = has(p, "REMOVE PARTITIONING");
        return;
    }
    if (hasAny(p, &.{ "DATABASE", "SCHEMA" })) {
        if (!seesAny(p, &.{ "DEFAULT", "CHARACTER SET", "CHAR SET", "CHARSET", "COLLATE", "ENCRYPTION" })) try parseName(p);
        if (!try parseMysqlDatabaseOption(p)) return p.fail("CHARACTER SET, COLLATE or another option");
        while (try parseMysqlDatabaseOption(p)) {}
        return;
    }
    try parseMysqlViewOptions(p);
    if (has(p, "VIEW")) return createMysqlView(p);
    if (has(p, "EVENT")) return skipRest(p);
    if (has(p, "SEQUENCE")) {
        try parseIfExists(p);
        try p.parseTableName();
        return parseMysqlSequence(p);
    }
    try needAny(p, &.{ "USER", "ROLE", "SERVER", "TABLESPACE", "UNDO TABLESPACE", "LOGFILE GROUP", "RESOURCE GROUP", "PROCEDURE", "FUNCTION", "INSTANCE" }, "TABLE or another kind of object");
    return parseNamedOutline(p);
}

/// One of the changes of ALTER TABLE.
fn alterMysqlTable(p: *Parser) Error!void {
    if (p.tok.kind == .hole and atItemEnd(p)) return skipHoles(p);
    if (has(p, "ADD PARTITION")) {
        try parseIfNotExists(p);
        skipBinlogOption(p);
        if (has(p, "PARTITIONS")) return parseNumber(p);
        return parseGroup(p, parseMysqlPartition);
    }
    if (has(p, "ADD")) {
        if (!has(p, "COLUMN") and try parseMysqlConstraint(p)) return;
        // MariaDB
        if (hasAny(p, &.{ "SYSTEM VERSIONING", "PERIOD FOR SYSTEM_TIME" })) return p.parseOutline();
        try parseIfNotExists(p);
        if (p.at(.lparen)) return parseGroup(p, parseMysqlElement);
        try parseMysqlColumn(p);
        return parseMysqlPosition(p);
    }
    if (has(p, "MODIFY")) {
        _ = has(p, "COLUMN");
        try parseIfExists(p);
        try parseMysqlColumn(p);
        return parseMysqlPosition(p);
    }
    if (has(p, "CHANGE")) {
        _ = has(p, "COLUMN");
        try parseIfExists(p);
        try parseColumnName(p);
        try parseMysqlColumn(p);
        return parseMysqlPosition(p);
    }
    if (has(p, "DROP PRIMARY")) return need(p, "KEY");
    if (has(p, "DROP PARTITION")) {
        try parseIfExists(p);
        return parseList(p, parseName);
    }
    if (has(p, "DROP SYSTEM VERSIONING")) return;
    if (has(p, "DROP")) {
        const is_other = hasAny(p, &.{ "INDEX", "KEY", "CONSTRAINT", "CHECK", "FOREIGN KEY" });
        if (!is_other) _ = has(p, "COLUMN");
        try parseIfExists(p);
        try parseName(p);
        if (!is_other) parseBehavior(p);
        return;
    }
    if (has(p, "ALTER")) {
        if (hasAny(p, &.{ "CHECK", "CONSTRAINT" })) {
            try parseName(p);
            return needAny(p, &.{ "ENFORCED", "NOT ENFORCED" }, "ENFORCED or NOT ENFORCED");
        }
        if (hasAny(p, &.{ "INDEX", "KEY" })) {
            try parseIfExists(p);
            try parseName(p);
            return needAny(p, &.{ "VISIBLE", "INVISIBLE", "IGNORED", "NOT IGNORED" }, "VISIBLE or INVISIBLE");
        }
        _ = has(p, "COLUMN");
        try parseIfExists(p);
        try parseColumnName(p);
        if (has(p, "DROP")) return need(p, "DEFAULT");
        if (!has(p, "SET")) return p.fail("SET DEFAULT or DROP DEFAULT");
        if (has(p, "DEFAULT")) return parseMysqlDefault(p);
        return needAny(p, &.{ "VISIBLE", "INVISIBLE" }, "DEFAULT, VISIBLE or INVISIBLE");
    }
    if (has(p, "RENAME")) {
        if (hasAny(p, &.{ "COLUMN", "INDEX", "KEY" })) {
            try parseIfExists(p);
            try parseName(p);
            try need(p, "TO");
            return parseName(p);
        }
        if (!hasAny(p, &.{ "TO", "AS" })) _ = p.skipOperator("=");
        return p.parseTableName();
    }
    if (has(p, "CONVERT")) {
        try need(p, "TO");
        if (!sees(p, "CHARACTER SET") and !sees(p, "CHARSET") and !sees(p, "CHAR SET")) return p.fail("CHARACTER SET");
        while (try parseMysqlCharset(p, false)) {}
        return;
    }
    if (has(p, "ORDER")) {
        try need(p, "BY");
        while (true) {
            try parseColumnName(p);
            try p.parseDotted();
            _ = hasAny(p, &.{ "ASC", "DESC" });
            if (p.tok.kind != .comma or p.peek().kind != .word and p.peek().kind != .quoted) return;
            p.advance();
        }
    }
    if (hasAny(p, &.{ "ENABLE KEYS", "DISABLE KEYS", "DISCARD TABLESPACE", "IMPORT TABLESPACE", "FORCE", "WITH VALIDATION", "WITHOUT VALIDATION", "SECONDARY_LOAD", "SECONDARY_UNLOAD" })) return;
    if (hasAny(p, &.{ "DISCARD PARTITION", "IMPORT PARTITION" })) {
        if (!has(p, "ALL")) try parseList(p, parseName);
        return need(p, "TABLESPACE");
    }
    if (has(p, "COALESCE PARTITION")) {
        skipBinlogOption(p);
        return parseNumber(p);
    }
    if (has(p, "EXCHANGE PARTITION")) {
        try parseName(p);
        try need(p, "WITH TABLE");
        try p.parseTableName();
        _ = hasAny(p, &.{ "WITH VALIDATION", "WITHOUT VALIDATION" });
        return;
    }
    if (has(p, "REORGANIZE PARTITION")) {
        skipBinlogOption(p);
        if (atEnd(p)) return;
        try parseList(p, parseName);
        try need(p, "INTO");
        return parseGroup(p, parseMysqlPartition);
    }
    if (hasAny(p, &.{ "TRUNCATE PARTITION", "ANALYZE PARTITION", "CHECK PARTITION", "OPTIMIZE PARTITION", "REBUILD PARTITION", "REPAIR PARTITION" })) {
        skipBinlogOption(p);
        if (!has(p, "ALL")) try parseList(p, parseName);
        _ = hasAny(p, &.{ "FOR UPGRADE", "QUICK", "FAST", "MEDIUM", "EXTENDED", "CHANGED" });
        return;
    }
    if (try parseMysqlAlgorithm(p)) return;
    if (!try parseMysqlTableOption(p)) return p.fail("ADD, DROP, MODIFY, CHANGE, RENAME or another change");
    while (try parseMysqlTableOption(p)) {}
}

fn skipBinlogOption(p: *Parser) void {
    _ = hasAny(p, &.{ "NO_WRITE_TO_BINLOG", "LOCAL" });
}

/// FIRST or AFTER column
fn parseMysqlPosition(p: *Parser) Error!void {
    if (has(p, "FIRST")) return;
    if (has(p, "AFTER")) try parseColumnName(p);
}

fn dropMysql(p: *Parser) Error!void {
    skipHoles(p);
    if (has(p, "TEMPORARY")) {
        if (!sees(p, "TABLE") and !sees(p, "TABLES")) return p.fail("TABLE");
    }
    if (hasAny(p, &.{ "TABLES", "TABLE", "VIEW", "SEQUENCE" })) {
        try parseIfExists(p);
        try parseList(p, parseTableName);
        return parseBehavior(p);
    }
    if (has(p, "INDEX")) {
        try parseIfExists(p);
        try p.expectName("an index name");
        try need(p, "ON");
        try p.parseTableName();
        while (try parseMysqlAlgorithm(p)) {}
        return;
    }
    if (has(p, "PREPARE")) return parseName(p);
    if (hasAny(p, &.{ "DATABASE", "SCHEMA", "TRIGGER", "PROCEDURE", "FUNCTION", "EVENT", "PACKAGE BODY", "PACKAGE", "RESOURCE GROUP" })) {
        try parseIfExists(p);
        return p.parseTableName();
    }
    try needAny(p, &.{ "USER", "ROLE", "SERVER", "TABLESPACE", "UNDO TABLESPACE", "LOGFILE GROUP", "SPATIAL REFERENCE SYSTEM" }, expected_kind);
    return parseNamedOutline(p);
}

// --- ClickHouse --------------------------------------------------------------

fn parseClickHouse(p: *Parser) Error!void {
    while (true) {
        try parseClickHouseOne(p);
        while (true) {
            if (has(p, "FORMAT")) try parseAnyName(p) else if (has(p, "SETTINGS")) try p.parseSettings() else break;
        }
        if (!has(p, "PARALLEL")) return;
        try need(p, "WITH");
    }
}

fn parseClickHouseOne(p: *Parser) Error!void {
    if (has(p, "CREATE")) return createClickHouse(p);
    if (has(p, "REPLACE")) {
        _ = has(p, "TEMPORARY");
        try need(p, "TABLE");
        return createClickHouseTable(p);
    }
    if (has(p, "ALTER")) {
        skipHoles(p);
        _ = has(p, "TEMPORARY");
        if (has(p, "TABLE")) return alterClickHouse(p);
        try needAny(p, clickhouse_kinds, "TABLE or another kind of object");
        return parseNamedOutline(p);
    }
    if (has(p, "DROP")) {
        skipHoles(p);
        _ = has(p, "TEMPORARY");
        if (hasAny(p, &.{ "TABLE", "VIEW", "DATABASE", "DICTIONARY", "FUNCTION" })) {
            while (true) {
                if (has(p, "IF EMPTY")) continue;
                const before = p.tok.start;
                try parseIfExists(p);
                if (p.tok.start == before) break;
            }
            try parseList(p, parseAnyTable);
            try parseCluster(p);
            while (hasAny(p, &.{ "SYNC", "NO DELAY", "PERMANENTLY" })) {}
            return;
        }
        try needAny(p, clickhouse_kinds, expected_kind);
        return parseNamedOutline(p);
    }
    if (has(p, "RENAME")) {
        _ = hasAny(p, &.{ "TABLE", "DATABASE", "DICTIONARY" });
        try parseIfExists(p);
        try parseList(p, parseAnyRenaming);
        return parseCluster(p);
    }
    return parseOther(p, &.{
        "ATTACH", "BACKUP", "BEGIN",    "CHECK",   "COMMIT", "DESC",     "DESCRIBE", "DETACH", "EXCHANGE", "EXECUTE", "EXISTS",   "GRANT",
        "KILL",   "MOVE",   "OPTIMIZE", "RESTORE", "REVOKE", "ROLLBACK", "SET",      "SHOW",   "START",    "SYSTEM",  "TRUNCATE", "UNDROP",
        "USE",    "WATCH",
    });
}

/// ClickHouse takes any word as a name, also JOIN and ORDER.
fn parseAnyName(p: *Parser) Error!void {
    if (p.tok.kind == .word) p.advance() else try p.expectName("a name");
}

fn parseAnyTable(p: *Parser) Error!void {
    if (p.tok.kind == .lbrace) return p.parseBalanced();
    if (p.tok.kind == .word) p.advance() else try p.expectName("a table name");
    while (p.skip(.dot)) {
        if (p.tok.kind == .lbrace) try p.parseBalanced() else if (p.tok.kind == .number) p.advance() else try parseAnyName(p);
    }
}

fn parseAnyRenaming(p: *Parser) Error!void {
    try parseAnyTable(p);
    try need(p, "TO");
    try parseAnyTable(p);
}

const clickhouse_kinds: []const []const u8 = &.{
    "DATABASE",       "DICTIONARY",       "FUNCTION", "USER",             "ROLE",     "ROW POLICY", "POLICY",
    "QUOTA",          "SETTINGS PROFILE", "PROFILE",  "NAMED COLLECTION", "RESOURCE", "WORKLOAD",   "INDEX",
    "MASKING POLICY",
};

/// ON CLUSTER name
fn parseCluster(p: *Parser) Error!void {
    if (!has(p, "ON")) return;
    try need(p, "CLUSTER");
    if (p.tok.kind == .string or p.tok.kind == .lbrace) return p.parseBalanced();
    try parseAnyName(p);
}

fn createClickHouse(p: *Parser) Error!void {
    skipHoles(p);
    if (has(p, "OR")) try need(p, "REPLACE");
    _ = hasAny(p, &.{ "TEMPORARY", "TEMP" });
    skipHoles(p);
    if (has(p, "TABLE")) return createClickHouseTable(p);
    if (has(p, "MATERIALIZED")) {
        try need(p, "VIEW");
        return createClickHouseView(p);
    }
    if (hasAny(p, &.{ "VIEW", "LIVE VIEW", "WINDOW VIEW" })) return createClickHouseView(p);
    if (has(p, "FUNCTION")) {
        try parseIfNotExists(p);
        try parseAnyName(p);
        try parseCluster(p);
        try need(p, "AS");
        return p.parseExpr();
    }
    if (has(p, "DATABASE")) {
        try parseIfNotExists(p);
        try parseAnyTable(p);
        try parseCluster(p);
        try parseClickHouseClauses(p);
        return;
    }
    if (hasAny(p, &.{ "UNIQUE INDEX", "INDEX" })) {
        try parseIfNotExists(p);
        try parseAnyName(p);
        try need(p, "ON");
        try parseAnyTable(p);
        return p.parseOutline();
    }
    try needAny(p, clickhouse_kinds, expected_kind);
    return parseNamedOutline(p);
}

fn createClickHouseTable(p: *Parser) Error!void {
    try parseIfNotExists(p);
    try parseAnyTable(p);
    if (has(p, "UUID")) try parseString(p);
    try parseCluster(p);
    if (p.tok.kind == .hole and atEnd(p)) return;
    if (p.at(.lparen)) try parseClickHouseColumns(p);
    try parseClickHouseClauses(p);
    _ = hasAny(p, &.{ "EMPTY", "CLONE" });
    if (!has(p, "AS")) return;
    if (p.startsQuery(p.tok) or p.tok.kind == .lparen) {
        try p.parseQuery();
    } else {
        // Another table, or a table function.
        try parseAnyTable(p);
        if (p.at(.lparen)) try p.parseBalanced();
        try parseClickHouseClauses(p);
    }
    if (has(p, "COMMENT")) try parseString(p);
}

/// Names of columns, or whole definitions
fn parseClickHouseViewColumns(p: *Parser) Error!void {
    const open = p.find(.lparen, .none).?;
    const second = p.after(p.after(open));
    if (second.kind == .comma or second.kind == .rparen) return parseGroup(p, parseAnyName);
    try parseClickHouseColumns(p);
}

fn createClickHouseView(p: *Parser) Error!void {
    try parseIfNotExists(p);
    try parseAnyTable(p);
    if (has(p, "UUID")) try parseString(p);
    try parseCluster(p);
    if (p.at(.lparen)) try parseClickHouseViewColumns(p);
    while (!sees(p, "AS")) {
        if (has(p, "TO")) {
            try parseAnyTable(p);
            if (p.at(.lparen)) try parseClickHouseViewColumns(p);
        } else if (hasAny(p, &.{ "POPULATE", "EMPTY" })) {
            // Nothing more.
        } else if (try parseClickHouseClause(p)) {
            // Nothing more.
        } else if (seesAny(p, &.{ "REFRESH", "DEFINER", "SQL SECURITY", "WITH", "INNER", "WATERMARK" })) {
            // The rest of these ends where another clause starts.
            p.advance();
            while (!atEnd(p) and !atClickHouseClause(p) and !seesAny(p, &.{ "TO", "AS", "EMPTY", "POPULATE" })) try p.parseBalanced();
        } else if (p.at(.lparen)) {
            try parseClickHouseViewColumns(p);
        } else if (atEnd(p) and p.tok.kind == .hole) {
            return;
        } else return p.fail("AS and a query");
    }
    try need(p, "AS");
    try p.parseQuery();
    if (has(p, "COMMENT")) try parseString(p);
}

fn parseClickHouseColumns(p: *Parser) Error!void {
    try p.expect(.lparen, "(");
    while (true) {
        try parseClickHouseElement(p);
        if (!p.skip(.comma) or p.at(.rparen)) break;
    }
    skipHoles(p);
    try p.expect(.rparen, "a column property, a comma or )");
}

/// A column, index, projection or constraint.
fn parseClickHouseElement(p: *Parser) Error!void {
    const next = p.peek().kind;
    const is_element = next == .word or next == .quoted or next == .hole;
    if (has(p, "PRIMARY KEY")) return p.parseExpr();
    if (has(p, "FOREIGN KEY")) {
        // Accepted, but without an effect.
        try parseGroup(p, parseAnyName);
        try need(p, "REFERENCES");
        return parseReferences(p);
    }
    if (is_element and has(p, "INDEX")) return parseClickHouseIndex(p);
    if (is_element and has(p, "CONSTRAINT")) return parseClickHouseConstraint(p);
    if (is_element and has(p, "PROJECTION")) {
        try parseAnyName(p);
        return p.parseBalanced();
    }
    try parseClickHouseColumn(p);
}

fn parseClickHouseIndex(p: *Parser) Error!void {
    try p.expectName("an index name");
    try p.parseExpr();
    try need(p, "TYPE");
    try p.parseType();
    if (has(p, "GRANULARITY")) try parseNumber(p);
}

fn parseClickHouseConstraint(p: *Parser) Error!void {
    try p.expectName("a constraint name");
    try needAny(p, &.{ "CHECK", "ASSUME" }, "CHECK or ASSUME");
    try p.parseExpr();
}

fn parseClickHouseColumn(p: *Parser) Error!void {
    const is_hole = p.tok.kind == .hole;
    if (p.tok.kind == .word) p.advance() else try p.expectName("a column, index or constraint");
    while (p.skip(.dot)) try parseAnyName(p);
    if (is_hole and atItemEnd(p)) return skipHoles(p);
    if (!seesAny(p, &.{ "NULL", "NOT NULL", "DEFAULT", "MATERIALIZED", "ALIAS", "EPHEMERAL", "CODEC", "COMMENT", "TTL" })) {
        try p.parseType();
        _ = hasAny(p, &.{ "PRECISION", "VARYING", "LARGE OBJECT", "UNSIGNED", "SIGNED" });
    }
    while (true) {
        if (hasAny(p, &.{ "NOT NULL", "NULL", "PRIMARY KEY", "AUTO_INCREMENT" })) {
            // Nothing more.
        } else if (hasAny(p, &.{ "DEFAULT", "MATERIALIZED", "ALIAS" })) {
            try p.parseExpr();
        } else if (has(p, "EPHEMERAL")) {
            if (!atItemEnd(p) and !seesAny(p, &.{ "COMMENT", "CODEC", "TTL" })) try p.parseExpr();
        } else if (has(p, "COMMENT")) {
            try parseString(p);
        } else if (sees(p, "SETTINGS") and p.peek().kind != .lparen) {
            return; // of the whole ALTER
        } else if (hasAny(p, &.{ "CODEC", "STATISTICS", "SETTINGS" })) {
            if (!p.at(.lparen)) return p.fail("(");
            try p.parseBalanced();
        } else if (has(p, "COLLATE")) {
            try parseAnyName(p);
        } else if (has(p, "TTL")) {
            try p.parseExpr();
        } else return endColumn(p);
    }
}

fn atClickHouseClause(p: *const Parser) bool {
    return seesAny(p, &.{ "ENGINE", "ORDER BY", "PARTITION BY", "PRIMARY KEY", "SAMPLE BY", "TTL", "SETTINGS", "COMMENT" });
}

fn parseClickHouseClauses(p: *Parser) Error!void {
    while (try parseClickHouseClause(p)) {}
}

/// ENGINE, ORDER BY and the other clauses of a table, in any order.
fn parseClickHouseClause(p: *Parser) Error!bool {
    if (has(p, "ENGINE")) {
        _ = p.skipOperator("=");
        // An engine can be called Join or Set.
        if (p.tok.kind == .word) p.advance() else try p.expectName("an engine");
        if (p.at(.lparen)) try p.parseBalanced();
    } else if (has(p, "ORDER BY")) {
        try parseClickHouseKey(p);
    } else if (hasAny(p, &.{ "PARTITION BY", "PRIMARY KEY", "SAMPLE BY" })) {
        try p.parseExpr();
    } else if (has(p, "TTL")) {
        try parseList(p, parseTtl);
    } else if (has(p, "SETTINGS")) {
        try p.parseSettings();
    } else if (has(p, "COMMENT")) {
        try parseString(p);
    } else return false;
    return true;
}

/// An ORDER BY, whose columns may be in parentheses with a direction each.
fn parseClickHouseKey(p: *Parser) Error!void {
    if (p.tok.kind == .lparen) {
        const end = p.afterGroup(p.tok);
        var tok = p.tok;
        while (tok.start < end.start) : (tok = p.after(tok)) {
            if (tok.keyword == .ASC or tok.keyword == .DESC) return p.parseBalanced();
        }
    }
    try p.parseExpr();
    _ = hasAny(p, &.{ "ASC", "DESC" });
}

/// An expiry time and what happens then
fn parseTtl(p: *Parser) Error!void {
    try p.parseExpr();
    try parseTtlAction(p);
}

fn parseTtlAction(p: *Parser) Error!void {
    while (!atItemEnd(p) and !atClickHouseClause(p) and !seesAny(p, &.{ "AS", "POPULATE", "EMPTY" })) try p.parseBalanced();
}

/// From after ALTER TABLE.
fn alterClickHouse(p: *Parser) Error!void {
    try parseIfExists(p);
    try parseAnyTable(p);
    try parseCluster(p);
    if (p.tok.kind == .hole and atEnd(p)) return;
    try parseList(p, alterClickHouseTable);
    if (has(p, "SETTINGS")) try p.parseSettings();
}

/// One of the changes of ALTER TABLE, perhaps in parentheses.
fn alterClickHouseTable(p: *Parser) Error!void {
    try p.enter();
    defer p.depth -= 1;
    if (p.tok.kind == .hole and atItemEnd(p)) return skipHoles(p);
    if (p.skip(.lparen)) {
        try alterClickHouseTable(p);
        return p.expect(.rparen, ")");
    }
    if (has(p, "ADD COLUMN")) {
        try parseIfNotExists(p);
        try parseClickHouseColumn(p);
        return parseClickHousePosition(p);
    }
    if (hasAny(p, &.{ "MODIFY COLUMN", "ALTER COLUMN" })) {
        try parseIfExists(p);
        const name = p.tok;
        try parseAnyTable(p);
        if (has(p, "REMOVE")) return needAny(p, &.{ "DEFAULT", "MATERIALIZED", "ALIAS", "COMMENT", "CODEC", "TTL", "SETTINGS" }, "a property");
        if (has(p, "MODIFY SETTING")) return p.parseSettings();
        if (has(p, "RESET SETTING")) return parseList(p, parseAnyName);
        _ = has(p, "TYPE");
        p.tok = name;
        if (p.after(name).kind == .word and equal(p.sql[p.after(name).start..p.after(name).end], "TYPE")) {
            p.advance();
            try need(p, "TYPE");
            try p.parseType();
        } else try parseClickHouseColumn(p);
        return parseClickHousePosition(p);
    }
    if (has(p, "RENAME COLUMN")) {
        try parseIfExists(p);
        try parseAnyTable(p);
        try need(p, "TO");
        return parseAnyTable(p);
    }
    if (has(p, "COMMENT COLUMN")) {
        try parseIfExists(p);
        try parseAnyTable(p);
        return parseString(p);
    }
    if (has(p, "ADD INDEX")) {
        try parseIfNotExists(p);
        try parseClickHouseIndex(p);
        return parseClickHousePosition(p);
    }
    if (has(p, "ADD CONSTRAINT")) {
        try parseIfNotExists(p);
        return parseClickHouseConstraint(p);
    }
    if (has(p, "ADD PROJECTION")) {
        try parseIfNotExists(p);
        try parseAnyName(p);
        try p.parseBalanced();
        return parseClickHousePosition(p);
    }
    if (hasAny(p, &.{
        "DROP COLUMN",     "CLEAR COLUMN",     "MATERIALIZE COLUMN",     "DROP INDEX",      "CLEAR INDEX", "MATERIALIZE INDEX",
        "DROP PROJECTION", "CLEAR PROJECTION", "MATERIALIZE PROJECTION", "DROP CONSTRAINT",
    })) {
        try parseIfExists(p);
        try parseAnyTable(p);
        if (has(p, "IN PARTITION")) try p.parsePartition();
        return;
    }
    if (has(p, "MODIFY SETTING")) {
        while (true) {
            try parseAnyName(p);
            try p.expectOperator("=");
            try p.parseOperands();
            // The comma may also be before another change.
            if (p.tok.kind != .comma or p.after(p.peek()).kind != .operator) return;
            p.advance();
        }
    }
    if (has(p, "RESET SETTING")) {
        while (true) {
            try parseAnyName(p);
            const next = p.after(p.peek()).kind;
            if (p.tok.kind != .comma or next != .comma and next != .end and next != .semicolon and next != .rparen) return;
            p.advance();
        }
    }
    if (hasAny(p, &.{ "ADD STATISTICS", "MODIFY STATISTICS", "DROP STATISTICS", "CLEAR STATISTICS", "MATERIALIZE STATISTICS" })) {
        try parseIfNotExists(p);
        try parseIfExists(p);
        try parseList(p, parseAnyName);
        if (has(p, "TYPE")) try parseList(p, Parser.parseType);
        return;
    }
    if (has(p, "MODIFY ORDER BY")) return parseClickHouseKey(p);
    if (has(p, "MODIFY SAMPLE BY")) return p.parseExpr();
    if (has(p, "MODIFY COMMENT")) return parseString(p);
    if (has(p, "MODIFY QUERY")) return p.parseQuery();
    if (has(p, "MODIFY TTL")) {
        while (true) {
            try p.parseExpr();
            // Otherwise a misspelled change would pass for another time.
            if (p.tok.kind != .hole and !atItemEnd(p) and !seesAny(p, &.{
                "DELETE", "TO", "RECOMPRESS", "WHERE", "GROUP BY", "SET", "SETTINGS", "FORMAT", "INTO OUTFILE",
            })) return p.fail("DELETE, TO DISK or another action, or a change such as DROP COLUMN");
            try parseTtlAction(p);
            // The comma may also be before another change.
            if (p.tok.kind != .comma or startsClickHouseChange(p, p.peek())) return;
            p.advance();
        }
    }
    if (hasAny(p, &.{ "REMOVE TTL", "REMOVE SAMPLE BY" })) return;
    if (has(p, "DELETE")) {
        if (has(p, "IN PARTITION")) try p.parsePartition();
        try need(p, "WHERE");
        return p.parseExpr();
    }
    if (has(p, "UPDATE")) {
        try p.parseAssignments();
        if (has(p, "IN PARTITION")) try p.parsePartition();
        try need(p, "WHERE");
        return p.parseExpr();
    }
    // Partitions and the like
    try needAny(p, &.{
        "DROP",   "DETACH", "ATTACH", "REPLACE", "FREEZE", "UNFREEZE", "FETCH", "MOVE", "MATERIALIZE", "APPLY", "FORGET", "REWRITE",
        "MODIFY",
    }, "ADD, DROP, MODIFY, RENAME or another change");
    while (!atItemEnd(p)) try p.parseBalanced();
}

/// Whether a change such as DROP COLUMN starts at `first`, perhaps in parentheses.
fn startsClickHouseChange(p: *const Parser, first: Token) bool {
    var tok = first;
    while (tok.kind == .lparen) tok = p.after(tok);
    if (tok.kind != .word) return false;
    switch (p.after(tok).kind) {
        .word, .quoted, .hole => {},
        else => return false,
    }
    for ([_][]const u8{
        "ADD",    "DROP",   "MODIFY",  "ALTER",  "RENAME",   "COMMENT", "CLEAR", "MATERIALIZE", "RESET",  "REMOVE",  "DELETE", "UPDATE",
        "DETACH", "ATTACH", "REPLACE", "FREEZE", "UNFREEZE", "FETCH",   "MOVE",  "APPLY",       "FORGET", "REWRITE",
    }) |word| if (equal(p.sql[tok.start..tok.end], word)) return true;
    return false;
}

/// FIRST or AFTER name
fn parseClickHousePosition(p: *Parser) Error!void {
    if (has(p, "FIRST")) return;
    if (has(p, "AFTER")) try parseAnyTable(p);
}

// --- Tests -------------------------------------------------------------------

const testing = std.testing;

const every: []const syntax.Dialect = std.enums.values(syntax.Dialect);

fn expectValid(given: []const syntax.Dialect, cases: []const []const u8) !void {
    for (given) |dialect| for (cases) |sql| if (syntax.check(sql, dialect)) |failure| {
        std.debug.print("{t} rejects {s}\n at {d}, expected {s}\n", .{ dialect, sql, failure.start, failure.expected });
        return error.Rejected;
    };
}

/// The position of each error is marked with `^`.
fn expectInvalid(given: []const syntax.Dialect, cases: []const []const u8) !void {
    for (given) |dialect| for (cases) |case| {
        errdefer std.debug.print("case: {t} {s}\n", .{ dialect, case });
        const at = std.mem.findScalar(u8, case, '^').?;
        var buf: [512]u8 = undefined;
        const sql = try std.fmt.bufPrint(&buf, "{s}{s}", .{ case[0..at], case[at + 1 ..] });
        const failure = syntax.check(sql, dialect) orelse return error.Accepted;
        try testing.expectEqual(at, failure.start);
    };
}

test "definitions every dialect has" {
    try expectValid(&.{ .postgres, .mysql, .sqlite }, &.{
        "CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY, a VARCHAR(20) NOT NULL DEFAULT 'x', b DECIMAL(10, 2) UNIQUE, CHECK (b > 0))",
        "CREATE TABLE t (a INT, b INT REFERENCES u (id) ON DELETE CASCADE, CONSTRAINT f FOREIGN KEY (a, b) REFERENCES v (a, b) ON UPDATE SET NULL)",
        "CREATE TABLE t (a INT, PRIMARY KEY (a), UNIQUE (a, b))",
        "CREATE TABLE t AS SELECT 1 AS a",
        "CREATE UNIQUE INDEX i ON t (a, b DESC)",
        "CREATE VIEW v (a) AS SELECT 1",
        "ALTER TABLE t ADD COLUMN a INT NOT NULL DEFAULT 0",
        "ALTER TABLE t RENAME COLUMN a TO b",
        "ALTER TABLE t RENAME TO u",
        "ALTER TABLE t DROP COLUMN a",
        "DROP TABLE IF EXISTS t",
        "COMMIT",
        "ROLLBACK TO SAVEPOINT a",
        "RELEASE SAVEPOINT a",
    });
    try expectInvalid(every, &.{
        "CREATE ^TABEL t (a INT)",
        "CREATE TABLE ^(a INT)",
        "CREATE TABLE t (a INT^",
        "CREATE TABLE t (a INT, ^, b INT)",
        "CREATE TABLE t (a INT NOT ^NUL)",
        "CREATE VIEW v AS SELECT * FROM t WHERE ^AND",
        "CREATE VIEW v^",
        "ALTER ^TABEL t ADD a INT",
        "ALTER TABLE t ^AD COLUMN a INT",
        "DROP ^TABEL t",
    });
    try expectInvalid(&.{ .postgres, .mysql, .sqlite }, &.{
        "CREATE TABLE t (a INT, ^)",
        "CREATE TABLE t (a INT PRIMARY ^KEZ)",
        "CREATE TABLE t (a INT DEFAULT ^)",
        "CREATE TABLE t (a INT REFERENCES u (id) ON DELETE ^CASCAD)",
        "CREATE TABLE t (FOREIGN KEY (a) ^REFERENCE u (id))",
        "CREATE TABLE t (a INT, CHECK (a >^))",
        "CREATE UNIQUE ^TABLE t (a INT)",
        "CREATE INDEX i ^t (a)",
        "CREATE INDEX i ON t (^)",
        "CREATE INDEX i ON t (a,^)",
        "ALTER TABLE t RENAME COLUMN a ^b",
        "DROP TABLE IF ^EXIST t",
    });
    try expectInvalid(&.{ .postgres, .mysql }, &.{
        "CREATE TABLE t (id INT ^PRIMRY KEY)",
        "CREATE TABLE t (id INT) ^ENGIN = x",
    });
}

test "definitions of Postgres" {
    try expectValid(&.{.postgres}, &.{
        \\CREATE UNLOGGED TABLE s.t (
        \\    id bigint GENERATED BY DEFAULT AS IDENTITY (START WITH 10 INCREMENT BY 2) PRIMARY KEY,
        \\    a text[] COLLATE "C" DEFAULT '{}'::text[] NOT NULL,
        \\    b timestamp(3) with time zone DEFAULT now() CHECK (b > '2020-01-01') NO INHERIT,
        \\    c double precision GENERATED ALWAYS AS (x * 2) STORED,
        \\    d int CONSTRAINT r REFERENCES u ON DELETE SET NULL DEFERRABLE INITIALLY DEFERRED,
        \\    LIKE other INCLUDING ALL EXCLUDING INDEXES,
        \\    UNIQUE NULLS NOT DISTINCT (a) INCLUDE (b) WITH (fillfactor = 70),
        \\    EXCLUDE USING gist (room WITH =, tstzrange(a, b) WITH &&) WHERE (b IS NOT NULL)
        \\) PARTITION BY RANGE (a, lower(b)) WITH (autovacuum_enabled = false) TABLESPACE x
        ,
        "CREATE TABLE p PARTITION OF t FOR VALUES FROM ('a', MINVALUE) TO ('b', 10)",
        "CREATE TABLE p PARTITION OF t DEFAULT",
        "CREATE TEMP TABLE t (a, b) ON COMMIT DROP AS SELECT 1, 2 WITH NO DATA",
        "CREATE INDEX CONCURRENTLY IF NOT EXISTS i ON ONLY t USING gin (lower(a) COLLATE \"C\" gin_trgm_ops DESC NULLS LAST, (a || b)) INCLUDE (c) WITH (fillfactor = 70) WHERE a > 1",
        "CREATE INDEX ON t (a)",
        "CREATE OR REPLACE VIEW v WITH (security_barrier) AS SELECT 1 WITH LOCAL CHECK OPTION",
        "CREATE MATERIALIZED VIEW IF NOT EXISTS v AS SELECT 1 WITH NO DATA",
        "CREATE TYPE mood AS ENUM ('sad', 'ok'); CREATE TYPE p AS (x int, y text COLLATE \"C\"); CREATE DOMAIN d AS text CHECK (VALUE ~ 'x')",
        "CREATE SEQUENCE s AS bigint INCREMENT BY -1 NO MAXVALUE START 5 CACHE 1 OWNED BY t.a",
        "CREATE SCHEMA IF NOT EXISTS s AUTHORIZATION CURRENT_USER; CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA s",
        "CREATE TRIGGER g BEFORE INSERT OR UPDATE OF a, b ON t FOR EACH ROW WHEN (NEW.a IS DISTINCT FROM OLD.a) EXECUTE FUNCTION f('x')",
        "CREATE OR REPLACE FUNCTION f(a int, IN b text DEFAULT 'x', VARIADIC c int[]) RETURNS TABLE (x int) LANGUAGE plpgsql STABLE PARALLEL SAFE SET search_path = a, b AS $$ BEGIN; END $$",
        "CREATE FUNCTION f() RETURNS void LANGUAGE sql BEGIN ATOMIC DELETE FROM t; SELECT 1; END; SELECT 1",
        "CREATE POLICY p ON t AS PERMISSIVE FOR SELECT TO a, CURRENT_USER USING (x = 1) WITH CHECK (true)",
        "CREATE RULE r AS ON DELETE TO t DO INSTEAD (UPDATE t SET a = 1; SELECT 1)",
        "CREATE ROLE r WITH LOGIN PASSWORD 'x' CONNECTION LIMIT 5; CREATE DATABASE d OWNER = r ENCODING 'UTF8'",
        "ALTER TABLE ONLY t ADD CONSTRAINT c CHECK (a > 0) NOT VALID, ALTER a TYPE int USING a::int, ALTER COLUMN b SET DEFAULT 1, DROP COLUMN IF EXISTS c CASCADE",
        "ALTER TABLE t ENABLE ROW LEVEL SECURITY, NO FORCE ROW LEVEL SECURITY, DISABLE TRIGGER ALL, OWNER TO r, REPLICA IDENTITY FULL",
        "ALTER TABLE t ALTER a DROP NOT NULL, ALTER a ADD GENERATED ALWAYS AS IDENTITY, ALTER a RESTART WITH 5, VALIDATE CONSTRAINT c",
        "ALTER TABLE t ATTACH PARTITION p FOR VALUES IN (1, 2); ALTER TABLE t DETACH PARTITION p CONCURRENTLY",
        "ALTER TYPE mood ADD VALUE IF NOT EXISTS 'x' BEFORE 'ok'; ALTER TYPE mood RENAME VALUE 'a' TO 'b'; ALTER INDEX i RENAME TO j",
        "DROP INDEX CONCURRENTLY IF EXISTS a, s.b CASCADE; DROP FUNCTION f(int, text), g; DROP TRIGGER g ON t",
        "CREATE TABLE t (id int PRIMARY /* c */ KEY, a int UNIQUE -- c\n NULLS DISTINCT, PRIMARY /* c */ KEY (id), UNIQUE /* primary */ (a))",
        "ALTER TABLE t ENABLE ROW /* c */ LEVEL SECURITY, FORCE /* c */ ROW LEVEL SECURITY; CREATE INDEX i ON t (lower(a) /* c */, s.f(b) /* c */ DESC)",
        "ALTER SEQUENCE s OWNER TO CURRENT_USER; ALTER SEQUENCE s OWNED BY NONE",
        "CREATE TABLE t (a int, p daterange, FOREIGN KEY (a, PERIOD p) REFERENCES u (a, PERIOD p), FOREIGN KEY (period) REFERENCES u (period))",
        "TRUNCATE a, b RESTART IDENTITY CASCADE; COMMENT ON COLUMN t.a IS 'x'; REFRESH MATERIALIZED VIEW CONCURRENTLY v",
        "BEGIN ISOLATION LEVEL SERIALIZABLE, READ ONLY; SET LOCAL statement_timeout = '5s'; SET TIME ZONE 'UTC'; COMMIT AND NO CHAIN",
    });
    try expectInvalid(&.{.postgres}, &.{
        "CREATE TABLE t (a^, b INT)",
        "CREATE TABLE t (a INT ^AUTO_INCREMENT)",
        "ALTER TABLE t ADD COLUM age ^int",
        "CREATE TABLE t (a INT ^UNSIGNED)",
        "CREATE TABLE t (a INT GENERATED ALWAYS AS ^x)",
        "CREATE TABLE t (EXCLUDE (a ^=))",
        "CREATE TABLE p PARTITION OF t FOR VALUES ^TO (1)",
        "CREATE INDEX i ON t (a ^+ 1)",
        "CREATE INDEX i ON t (s.a /* () */^)",
        "ALTER TABLE t FORCE ^LEVEL SECURITY",
        "ALTER SEQUENCE s OWNER ^bob",
        "CREATE INDEX i ON t (a NULLS ^LST)",
        "CREATE TYPE mood AS ENUM (^a)",
        "CREATE TRIGGER g BEFORE INSERT ON t FOR EACH ROW ^SET a = 1",
        "CREATE FUNCTION f(a int ^RETURNS int",
        "ALTER TABLE t ALTER COLUMN a ^INT",
        "ALTER TABLE t ^MODIFY a INT",
        "ALTER TABLE t ADD CONSTRAINT c ^(a)",
        "TRUNCATE t ^RESTART",
        "BEGIN ISOLATION ^SERIALIZABLE",
        "SET a ^1",
        "^PRAGMA a",
    });
}

test "definitions of MySQL" {
    try expectValid(&.{.mysql}, &.{
        \\CREATE TABLE `t` (
        \\    `id` bigint(20) unsigned NOT NULL AUTO_INCREMENT,
        \\    a varchar(20) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin DEFAULT NULL COMMENT 'x',
        \\    b enum('x', 'y') NOT NULL DEFAULT 'x', c timestamp NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
        \\    d json DEFAULT (json_array()), e int GENERATED ALWAYS AS (id * 2) STORED, f double precision unsigned,
        \\    PRIMARY KEY (`id`) USING BTREE, UNIQUE KEY k (a(10), b DESC), KEY (c) COMMENT 'x', FULLTEXT INDEX g (a) WITH PARSER ngram,
        \\    INDEX h ((lower(a))), CONSTRAINT f FOREIGN KEY (e) REFERENCES u (id) ON DELETE SET NULL ON UPDATE NO ACTION
        \\) ENGINE=InnoDB AUTO_INCREMENT=5 DEFAULT CHARSET=utf8mb4, COLLATE utf8mb4_bin COMMENT='x'
        ,
        "CREATE TEMPORARY TABLE t LIKE u; CREATE TABLE t (a INT) SELECT 1 AS a",
        "CREATE TABLE t (a INT) PARTITION BY RANGE (a) PARTITIONS 2 (PARTITION p VALUES LESS THAN (10) ENGINE = InnoDB, PARTITION q VALUES LESS THAN MAXVALUE)",
        "CREATE TABLE t (a INT) PARTITION BY LINEAR KEY (a) PARTITIONS 4",
        "CREATE FULLTEXT INDEX i ON t (a) WITH PARSER ngram ALGORITHM = INPLACE LOCK = NONE",
        "CREATE OR REPLACE ALGORITHM = MERGE DEFINER = 'a'@'%' SQL SECURITY INVOKER VIEW v AS SELECT 1 WITH CHECK OPTION",
        "CREATE DATABASE IF NOT EXISTS d DEFAULT CHARACTER SET = utf8mb4 COLLATE utf8mb4_bin",
        "CREATE TRIGGER g BEFORE INSERT ON t FOR EACH ROW BEGIN SET NEW.a = 1; END",
        "ALTER TABLE t ADD a INT FIRST, ADD COLUMN (b INT, c INT), MODIFY a BIGINT AFTER b, CHANGE a b INT NULL, DROP PRIMARY KEY, DROP FOREIGN KEY f, ADD INDEX i (a), ALGORITHM = INSTANT",
        "ALTER TABLE t CONVERT TO CHARACTER SET utf8mb4 COLLATE utf8mb4_bin, ENGINE = InnoDB, ALTER a SET DEFAULT 5, RENAME INDEX i TO j, ORDER BY a",
        "ALTER TABLE t REORGANIZE PARTITION p INTO (PARTITION q VALUES LESS THAN (5)); ALTER TABLE t REMOVE PARTITIONING",
        "DROP INDEX i ON t; RENAME TABLE a TO b, c TO d; TRUNCATE t; START TRANSACTION READ ONLY",
        "SET binlog_format = ROW, time_zone = SYSTEM; SET x = ON, @a = BINARY 'x', y = DEFAULT",
    });
    try expectInvalid(&.{.mysql}, &.{
        "CREATE TABLE t (a ^STRING)",
        "CREATE TABLE t (a VARCHAR^)",
        "ALTER TABLE t ADD COLUM ^age int",
        "CREATE TABLE t (a INT DEFAULT ^x)",
        "CREATE TABLE t (a INT, INDEX i^)",
        "CREATE TABLE t (a ENUM(^x))",
        "CREATE TABLE t (a INT) ENGINE = ^",
        "CREATE TABLE t (a INT) PARTITION BY ^a",
        "CREATE INDEX ^ON t (a)",
        "ALTER TABLE t MODIFY a^",
        "ALTER TABLE t ALTER a ^TYPE INT",
        "ALTER TABLE t DROP PRIMARY^",
        "DROP INDEX i^",
    });
}

test "definitions of SQLite" {
    try expectValid(&.{.sqlite}, &.{
        "CREATE TABLE t (a, b TEXT NOT NULL ON CONFLICT IGNORE, c INTEGER PRIMARY KEY DESC AUTOINCREMENT, d AS (a || b) STORED, e REFERENCES u) STRICT, WITHOUT ROWID",
        "CREATE TABLE t (a INT DEFAULT -1, b DEFAULT CURRENT_TIMESTAMP, c DEFAULT (1 + 2), d unsigned big int COLLATE NOCASE, CHECK (a) UNIQUE (b) ON CONFLICT REPLACE)",
        "CREATE VIRTUAL TABLE t USING fts5(a, b UNINDEXED, tokenize = 'porter ascii')",
        "CREATE VIRTUAL TABLE t USING fts5(a) -- c",
        "CREATE INDEX i ON t (lower(a) COLLATE NOCASE DESC) WHERE b IS NOT NULL",
        "CREATE TEMP TRIGGER g AFTER UPDATE OF a ON t FOR EACH ROW WHEN new.a > 1 BEGIN UPDATE u SET b = new.a; SELECT RAISE(ABORT, 'x'); END; SELECT 1",
        "ALTER TABLE t ADD a; ALTER TABLE t ALTER COLUMN a SET NOT NULL; ALTER TABLE t ADD CONSTRAINT c CHECK (a > 0)",
        "PRAGMA main.journal_mode = WAL; PRAGMA table_info('t'); ATTACH DATABASE ? AS x; VACUUM INTO 'f'; BEGIN IMMEDIATE; END TRANSACTION",
    });
    try expectInvalid(&.{.sqlite}, &.{
        "CREATE TABLE t (a INT DEFAULT now^())",
        "CREATE TABLE t (PRIMARY KEY (a), ^b INT)",
        "CREATE TABLE t (a INT) ^ENGINE = x",
        "CREATE TABLE t (a INT REFERENCES s^.u)",
        "CREATE TRIGGER g AFTER INSERT ON t BEGIN SELECT 1 ^END",
        "ALTER TABLE t ADD ^UNIQUE (a)",
        "ALTER TABLE t ADD a INT^, ADD b INT",
        "^TRUNCATE t",
        "^SET a = 1",
    });
}

test "definitions of ClickHouse" {
    try expectValid(&.{.clickhouse}, &.{
        \\CREATE TABLE IF NOT EXISTS d.t ON CLUSTER '{cluster}' (
        \\    id UInt64 CODEC(Delta, ZSTD(1)), a LowCardinality(Nullable(String)) DEFAULT 'x' COMMENT 'y', b DateTime64(3, 'UTC') TTL b + INTERVAL 1 DAY,
        \\    c MATERIALIZED id + 1, n Nested(x Int8, y String), INDEX i a TYPE bloom_filter(0.01) GRANULARITY 4, PROJECTION p (SELECT a ORDER BY a), CONSTRAINT c CHECK id > 0
        \\) ENGINE = ReplicatedMergeTree('/x', '{replica}') PARTITION BY toYYYYMM(b) PRIMARY KEY id ORDER BY (id, a DESC) SAMPLE BY id
        \\TTL b + INTERVAL 1 MONTH DELETE, b + INTERVAL 1 WEEK TO VOLUME 'x' SETTINGS index_granularity = 8192 COMMENT 'z'
        ,
        "CREATE TABLE t AS u; CREATE TABLE t ENGINE = Memory AS SELECT 1; CREATE TABLE j (k Int8) ENGINE = Join(ANY, LEFT, k)",
        "CREATE MATERIALIZED VIEW v TO d.t AS SELECT 1; CREATE MATERIALIZED VIEW v ENGINE = MergeTree ORDER BY a POPULATE AS SELECT a FROM t",
        "CREATE FUNCTION f AS (x, y) -> x + y; CREATE DATABASE d ENGINE = Atomic",
        "ALTER TABLE t ON CLUSTER c ADD COLUMN IF NOT EXISTS a String DEFAULT '' AFTER b, MODIFY COLUMN a Int8, DROP INDEX i, MODIFY TTL b + INTERVAL 1 DAY",
        "ALTER TABLE t UPDATE a = 1, b = 'x' IN PARTITION '2024' WHERE c = 2; ALTER TABLE t DELETE WHERE a = 1; ALTER TABLE t DROP PARTITION ID '1'",
        "ALTER TABLE t MODIFY TTL a + INTERVAL 1 DAY DELETE, b + INTERVAL 2 DAY TO DISK 'x', MODIFY COLUMN c Int8",
        "ALTER TABLE t MODIFY TTL a, (b + INTERVAL 2 DAY), (DROP COLUMN c); ALTER TABLE t MODIFY TTL a, UPDATE `b` = 1 WHERE c",
        "DROP TABLE IF EMPTY t; DROP TABLE IF EXISTS IF EMPTY t; DROP TABLE IF EMPTY IF EXISTS t",
        "DROP TABLE IF EXISTS t ON CLUSTER c SYNC; RENAME TABLE a TO b, c TO d; SYSTEM RELOAD DICTIONARY d",
    });
    try expectInvalid(&.{.clickhouse}, &.{
        "CREATE TABLE t (a Int8) ENGINE = ^",
        "CREATE TABLE t (a Int8) ENGINE = Memory ^ODER BY a",
        "CREATE TABLE t (a Int8, INDEX i a ^bloom_filter)",
        "CREATE MATERIALIZED VIEW v TO t ^SELECT 1",
        "ALTER TABLE t DELETE ^a = 1",
        "ALTER TABLE t UPDATE a = 1^",
        "ALTER TABLE t MODIFY TTL a, UPDATE `b` = 1^",
        "ALTER TABLE t MODIFY TTL a, UPDATE \x01 = 1^",
        "ALTER TABLE t MODIFY TTL a, DORP ^COLUMN c",
        "DROP TABLE \x01 ^IF",
    });
}

test "holes in definitions" {
    try expectValid(every, &.{
        "CREATE TABLE \x01 (\x01)",
        "CREATE TABLE t_\x01 (a INT \x01, \x01, \x01 \x01)",
        "CREATE TABLE IF NOT EXISTS \x01.\x01 (\x01 INT)",
        "CREATE \x01 VIEW \x01 AS SELECT \x01",
        "ALTER TABLE \x01 ADD COLUMN \x01 \x01",
        "ALTER TABLE t \x01",
        "DROP TABLE \x01",
    });
    try expectValid(&.{ .postgres, .mysql, .sqlite }, &.{
        "CREATE \x01 INDEX \x01 ON \x01 (\x01, a \x01) \x01",
        "CREATE TABLE t (a \x01 NOT NULL DEFAULT \x01)",
    });
}

test "definitions are checked at compile time" {
    comptime {
        @setEvalBranchQuota(1_000_000);
        std.debug.assert(syntax.check("CREATE TABLE t (id int PRIMARY KEY, a text NOT NULL)", .postgres) == null);
        std.debug.assert(syntax.check("CREATE TABLE t (id int PRIMRY KEY)", .postgres).?.start == 23);
    }
}
