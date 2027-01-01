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
    const is_loose = isLoose(p);
    parseOne(p) catch |err| {
        if (!is_loose or !nearHole(p)) return err;
        // The printed text can have what seems to be missing.
        return skipStatement(p);
    };
    skipHoles(p);
}

fn parseOne(p: *Parser) Error!void {
    switch (p.dialect) {
        .postgres => try parsePostgres(p),
        .mysql => try parseMysql(p),
        .sqlite => try parseSqlite(p),
        .clickhouse => try parseClickHouse(p),
    }
}

/// Whether this is one of the statements for administrators, of which any
/// part may come from a template.
fn isLoose(p: *const Parser) bool {
    var tok = p.tok;
    for (0..10) |i| {
        if (tok.kind == .end or tok.kind == .lparen) return false;
        if (tok.kind == .word) {
            const text = p.sql[tok.start..tok.end];
            for ([_][]const u8{ "TABLE", "TABLES", "VIEW", "INDEX", "TRIGGER", "AS", "ON" }) |word| if (equal(text, word)) return false;
            if (i == 0) for ([_][]const u8{ "GRANT", "REVOKE", "COMMENT", "PREPARE" }) |word| if (equal(text, word)) return true;
            for ([_][]const u8{
                "USER",     "ROLE",     "EVENT", "FUNCTION", "PROCEDURE", "DOMAIN",    "AGGREGATE",  "TRANSFORM", "LANGUAGE", "PRIVILEGES", "MAPPING",
                "SEQUENCE", "PASSWORD", "QUOTA", "PROFILE",  "POLICY",    "STATEMENT", "DICTIONARY",
            }) |word| if (equal(text, word)) return true;
        }
        tok = p.after(tok);
    }
    return false;
}

/// Whether the error is at text that is only known when the program runs.
fn nearHole(p: *const Parser) bool {
    const at = p.failure.start;
    if (at < p.sql.len and p.sql[at] == syntax.hole) return true;
    const before = std.mem.trimEnd(u8, p.sql[0..@min(at, p.sql.len)], " \t\r\n");
    return before.len > 0 and before[before.len - 1] == syntax.hole;
}

fn skipStatement(p: *Parser) void {
    while (p.tok.kind != .end and p.tok.kind != .semicolon) p.advance();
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
    if (p.dialect == .clickhouse and p.tok.kind == .lbrace) return p.parseBalanced();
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

/// Words that an object can be called without quotes, so they only name its kind
/// when a name follows: `GRANT a ON type TO b`.
fn hasKind(p: *Parser, kinds: []const []const u8) bool {
    for (kinds) |kind| if (follow(p, kind)) |next| {
        if (next.keyword == .TO or next.keyword == .FROM) continue;
        switch (next.kind) {
            .word, .quoted, .string, .hole, .number, .param => {},
            else => continue,
        }
        p.tok = next;
        return true;
    };
    return false;
}

/// `name`, `name value` or `name = value` in the parentheses of EXPLAIN and VACUUM
fn parseUtilityOption(p: *Parser) Error!void {
    if (p.tok.kind != .word and p.tok.kind != .hole) return p.fail("an option");
    p.advance();
    if (!atItemEnd(p)) try parseOptionValue(p);
}

/// EXPLAIN and the statement to explain
pub fn parseExplain(p: *Parser) Error!void {
    p.advance();
    switch (p.dialect) {
        .postgres => {
            if (p.at(.lparen) and !p.startsQuery(p.after(p.find(.lparen, .none).?))) {
                try parseGroup(p, parseUtilityOption);
            } else {
                _ = hasAny(p, &.{ "ANALYZE", "ANALYSE" });
                _ = has(p, "VERBOSE");
            }
        },
        .sqlite => _ = has(p, "QUERY PLAN"),
        .clickhouse => {
            if (has(p, "CURRENT TRANSACTION")) return;
            if (has(p, "TABLE OVERRIDE")) return p.parseOutline();
            _ = hasAny(p, &.{ "AST", "SYNTAX", "QUERY TREE", "PLAN", "PIPELINE", "ESTIMATE" });
            const next = p.peek();
            if (p.tok.kind == .word and next.kind == .operator and p.sql[next.start] == '=') try p.parseSettings();
        },
        .mysql => {
            var has_options = hasAny(p, &.{ "EXTENDED", "PARTITIONS", "ANALYZE" });
            if (p.peek().kind == .operator and has(p, "FORMAT")) {
                try p.expectOperator("=");
                try parseOptionValue(p);
                has_options = true;
            }
            if (has(p, "INTO")) try parseOptionValue(p);
            if (has(p, "FOR")) {
                if (!hasAny(p, &.{ "SCHEMA", "DATABASE" })) {
                    _ = has(p, "CONNECTION");
                    return p.parseExpr();
                }
                try parseName(p);
            }
            // DESCRIBE table column
            if (!has_options and !p.startsStatement() and p.tok.kind != .hole) {
                try p.parseTableName();
                if (!atEnd(p)) try parseOptionValue(p);
                return;
            }
        },
    }
    const is_hole = p.tok.kind == .hole;
    skipHoles(p);
    if (is_hole and atEnd(p)) return;
    if (!p.startsStatement() and p.dialect == .postgres and !sees(p, "REFRESH")) return p.fail("a statement to explain");
    if (atEnd(p) or sees(p, "EXPLAIN")) return p.fail("a statement to explain");
    try p.parseStatement();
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
        try parseCommented(p);
        try need(p, "IS");
        if (!has(p, "NULL")) try parseString(p);
        return;
    }
    if (has(p, "REINDEX")) {
        if (p.at(.lparen)) try parseGroup(p, parseUtilityOption);
        const is_whole = hasAny(p, &.{ "DATABASE", "SYSTEM" });
        if (!is_whole) try needAny(p, &.{ "INDEX", "TABLE", "SCHEMA" }, "INDEX, TABLE, SCHEMA, DATABASE or SYSTEM");
        _ = has(p, "CONCURRENTLY");
        if (!is_whole or !atEnd(p)) try p.parseTableName();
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
    const vacuums = has(p, "VACUUM");
    if (vacuums or hasAny(p, &.{ "ANALYZE", "ANALYSE" })) {
        if (p.at(.lparen)) {
            try parseGroup(p, parseUtilityOption);
        } else {
            if (vacuums) _ = has(p, "FULL");
            if (vacuums) _ = has(p, "FREEZE");
            _ = has(p, "VERBOSE");
            if (vacuums) _ = hasAny(p, &.{ "ANALYZE", "ANALYSE" });
        }
        if (!atEnd(p)) try parseList(p, parseAnalyzed);
        return;
    }
    if (hasAny(p, &.{ "RESET", "SHOW" })) {
        if (hasAny(p, &.{ "ALL", "SESSION AUTHORIZATION", "TIME ZONE", "TRANSACTION ISOLATION LEVEL" })) return;
        return parseParameterName(p);
    }
    if (sees(p, "GRANT") or sees(p, "REVOKE")) return parsePostgresGrant(p);
    if (has(p, "NOTIFY")) {
        try parseName(p);
        if (p.skip(.comma)) try parseString(p);
        return;
    }
    return parseOther(p, &.{
        "CALL",    "CHECKPOINT", "CLOSE",   "CLUSTER",  "COPY",   "DEALLOCATE", "DECLARE",
        "DISCARD", "DO",         "EXECUTE", "FETCH",    "IMPORT", "LISTEN",     "LOAD",
        "LOCK",    "MOVE",       "PREPARE", "REASSIGN", "REPACK", "SECURITY",   "UNLISTEN",
        "WAIT",
    });
}

/// A statement of which only the outline is checked.
fn parseOther(p: *Parser, words: []const []const u8) Error!void {
    if (!hasAny(p, words)) return p.fail("a statement");
    try p.parseOutline();
}

/// GRANT and REVOKE, for privileges on an object and for roles.
fn parsePostgresGrant(p: *Parser) Error!void {
    const grants = has(p, "GRANT");
    if (!grants) {
        try need(p, "REVOKE");
        _ = hasAny(p, &.{ "GRANT OPTION FOR", "ADMIN OPTION FOR", "INHERIT OPTION FOR", "SET OPTION FOR" });
    }
    try parsePostgresPrivileges(p);
    const has_object = has(p, "ON");
    if (has_object) try parsePrivilegeTarget(p);
    try need(p, if (grants) "TO" else "FROM");
    try parseList(p, parseGrantee);
    if (grants and has(p, "WITH")) {
        if (has_object) try need(p, "GRANT OPTION") else try parseList(p, parseMembershipOption);
    }
    if (has(p, "GRANTED")) {
        try need(p, "BY");
        try parsePostgresRole(p);
    }
    if (!grants) parseBehavior(p);
}

/// Privileges or the names of roles
fn parsePostgresPrivileges(p: *Parser) Error!void {
    if (has(p, "ALL")) {
        _ = has(p, "PRIVILEGES");
        if (p.at(.lparen)) try parseGroup(p, parseColumnName);
        return;
    }
    try parseList(p, parsePostgresPrivilege);
}

fn parsePostgresPrivilege(p: *Parser) Error!void {
    if (!hasAny(p, &.{ "SELECT", "REFERENCES", "CREATE", "ALTER SYSTEM" })) try p.expectName("a privilege or role");
    if (p.at(.lparen)) try parseGroup(p, parseColumnName);
    skipHoles(p);
}

/// What privileges are granted on
fn parsePrivilegeTarget(p: *Parser) Error!void {
    if (hasAny(p, &.{ "ALL TABLES", "ALL SEQUENCES", "ALL FUNCTIONS", "ALL PROCEDURES", "ALL ROUTINES" })) {
        try need(p, "IN SCHEMA");
        return parseList(p, parseName);
    }
    if (hasKind(p, &.{ "FUNCTION", "PROCEDURE", "ROUTINE" })) return parseList(p, parseSignature);
    if (hasKind(p, &.{"LARGE OBJECT"})) return parseList(p, parseNumber);
    _ = hasKind(p, &.{
        "TABLESPACE", "TABLE", "SEQUENCE", "FOREIGN DATA WRAPPER", "FOREIGN SERVER", "DATABASE", "DOMAIN", "LANGUAGE", "SCHEMA", "TYPE", "PARAMETER", "PROPERTY GRAPH",
    });
    try parseList(p, parseTableName);
}

/// `ADMIN OPTION`, `INHERIT TRUE`
fn parseMembershipOption(p: *Parser) Error!void {
    try needAny(p, &.{ "ADMIN", "INHERIT", "SET" }, "ADMIN OPTION, INHERIT or SET");
    try needAny(p, &.{ "OPTION", "TRUE", "FALSE" }, "OPTION, TRUE or FALSE");
}

fn parseGrantee(p: *Parser) Error!void {
    if (p.peek().kind == .word and p.peek().keyword != .WITH) _ = has(p, "GROUP");
    try parsePostgresRole(p);
}

/// The object of COMMENT ON, up to IS
fn parseCommented(p: *Parser) Error!void {
    if (hasAny(p, &.{ "FUNCTION", "PROCEDURE", "ROUTINE" })) return parseSignature(p);
    if (has(p, "AGGREGATE")) return parseAggregate(p);
    if (hasAny(p, &.{ "CONSTRAINT", "TRIGGER", "POLICY", "RULE" })) {
        try parseName(p);
        try need(p, "ON");
        _ = hasKind(p, &.{"DOMAIN"});
        return p.parseTableName();
    }
    if (has(p, "COLUMN")) return parseDottedName(p);
    if (hasAny(p, &.{ "TABLESPACE", "TABLE", "MATERIALIZED VIEW", "VIEW", "INDEX", "SEQUENCE", "FOREIGN TABLE", "SCHEMA", "EXTENSION", "DATABASE", "ROLE" })) return p.parseTableName();
    try needAny(p, postgres_kinds ++ &[_][]const u8{"LARGE OBJECT"}, "TABLE, COLUMN or another kind of object");
    while (!sees(p, "IS")) {
        if (atEnd(p)) return p.fail("IS");
        try p.parseBalanced();
    }
}

/// `name(*)` or `name(types ORDER BY types)`
fn parseAggregate(p: *Parser) Error!void {
    try parseDottedName(p);
    try parseAggregateArgs(p);
}

fn parseAggregateArgs(p: *Parser) Error!void {
    try p.expect(.lparen, "(");
    if (!p.skipOperator("*")) {
        if (!sees(p, "ORDER BY")) try parseList(p, parseParameter);
        if (has(p, "ORDER BY")) try parseList(p, parseParameter);
    }
    try p.expect(.rparen, ", or )");
}

/// FOR role SERVER name
fn parseUserMapping(p: *Parser) Error!void {
    try need(p, "FOR");
    if (!has(p, "USER")) try parsePostgresRole(p);
    try need(p, "SERVER");
    try parseName(p);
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
    if (has(p, "TRIGGER")) return createPostgresTrigger(p, false);
    if (has(p, "CONSTRAINT TRIGGER")) return createPostgresTrigger(p, true);
    if (has(p, "RULE")) return createPostgresRule(p);
    if (has(p, "DEFAULT CONVERSION")) return parseNamedOutline(p);
    if (try createPostgresLanguage(p)) return;
    if (has(p, "AGGREGATE")) {
        try parseDottedName(p);
        // The older form has all in one pair of parentheses.
        if (p.tok.kind != .lparen or p.afterGroup(p.tok).kind == .lparen) try parseAggregateArgs(p);
        return parseGroup(p, parseDefinition);
    }
    if (has(p, "TRANSFORM")) {
        try need(p, "FOR");
        try p.parseType();
        try need(p, "LANGUAGE");
        try parseName(p);
        return parseGroup(p, parseTransform);
    }
    if (replaces) return p.fail("VIEW, FUNCTION, PROCEDURE, TRIGGER or RULE");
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
    if (has(p, "FOREIGN TABLE")) {
        try createPostgresTable(p);
        try need(p, "SERVER");
        try parseName(p);
        if (has(p, "OPTIONS")) try parseGroup(p, parseGenericOption);
        return;
    }
    if (has(p, "USER MAPPING")) {
        try parseIfNotExists(p);
        try parseUserMapping(p);
        if (has(p, "OPTIONS")) try parseGroup(p, parseGenericOption);
        return;
    }
    if (!sees(p, "USER MAPPING") and hasAny(p, &.{ "ROLE", "USER", "GROUP" })) {
        try p.expectName("a role");
        return parseRoleOptions(p);
    }
    if (has(p, "DATABASE")) {
        try parseName(p);
        return parseDatabaseOptions(p);
    }
    if (sees(p, "OPERATOR") and !sees(p, "OPERATOR CLASS") and !sees(p, "OPERATOR FAMILY")) return createPostgresOperator(p);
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

/// A property of a type: `name` or `name = value`, where the value can be a type.
fn parseDefinition(p: *Parser) Error!void {
    if (p.tok.kind != .word and !p.atName()) return p.fail("a property");
    p.advance();
    if (!p.skipOperator("=")) return skipHoles(p);
    // COMMUTATOR = OPERATOR(s.=)
    if (has(p, "OPERATOR")) return p.parseBalanced();
    if (p.tok.kind == .word and !p.isReserved(p.tok.keyword)) return p.parseType();
    // SORTOP = <
    if (p.tok.kind == .operator and p.peek().kind != .number) return p.advance();
    try parseOptionValue(p);
    try p.parseDotted();
}

/// OPERATOR s.=== (LEFTARG = int, FUNCTION = f)
fn createPostgresOperator(p: *Parser) Error!void {
    try need(p, "OPERATOR");
    while (p.peek().kind == .dot) {
        try parseName(p);
        p.advance();
    }
    if (p.tok.kind == .hole) return p.parseOutline();
    if (p.tok.kind != .operator) return p.fail("an operator");
    p.advance();
    skipHoles(p);
    try parseGroup(p, parseDefinition);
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
        if (has(p, "ENCRYPTED PASSWORD")) {
            try parseString(p);
        } else if (has(p, "PASSWORD")) {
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
        if (sees(p, "INTERVAL")) try p.parseExpr() else try parseOptionValue(p);
        return skipHoles(p);
    }
    try parseParameterName(p);
    if (has(p, "FROM")) return need(p, "CURRENT");
    if (!has(p, "TO") and !p.skipOperator("=")) return p.fail("TO or =");
    if (sees(p, "NULL")) return p.fail("a value, or DEFAULT to reset it");
    try parseList(p, parseOptionValue);
}

/// The name of a parameter, which extensions can give any number of parts
fn parseParameterName(p: *Parser) Error!void {
    try p.expectName("a parameter");
    while (p.skip(.dot)) try p.expectName("a name");
}

/// SET and RESET in an ALTER; false for anything else.
fn parseAlteredSetting(p: *Parser) Error!bool {
    if (has(p, "SET")) {
        try parseSetting(p);
    } else if (has(p, "RESET")) {
        if (!has(p, "ALL")) try parseParameterName(p);
    } else return false;
    return true;
}

fn parsePostgresSet(p: *Parser) Error!void {
    // SESSION and LOCAL can also stand before these.
    if (hasAny(p, &.{ "SESSION CHARACTERISTICS", "SESSION SESSION CHARACTERISTICS", "LOCAL SESSION CHARACTERISTICS" })) {
        try need(p, "AS TRANSACTION");
        return parseTransactionModes(p);
    }
    if (hasAny(p, &.{ "SESSION AUTHORIZATION", "SESSION SESSION AUTHORIZATION", "LOCAL SESSION AUTHORIZATION" })) return parseOptionValue(p);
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
    if (has(p, "XML OPTION")) return needAny(p, &.{ "DOCUMENT", "CONTENT" }, "DOCUMENT or CONTENT");
    // Without a value, SET NAMES takes the default.
    if (has(p, "NAMES")) return if (!atEnd(p)) parseOptionValue(p);
    // Each of these can also be a parameter.
    for ([_][]const u8{ "ROLE", "SCHEMA", "CATALOG" }) |word| {
        if (!sees(p, word) or p.peek().keyword == .TO or p.peek().kind == .operator) continue;
        try need(p, word);
        return parseOptionValue(p);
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
    if (has(p, "WITH")) return parseGroup(p, parseHashBound);
    if (!has(p, "FROM")) return p.fail("IN, FROM or WITH");
    try p.parseParens();
    try need(p, "TO");
    try p.parseParens();
}

fn parseHashBound(p: *Parser) Error!void {
    try needAny(p, &.{ "MODULUS", "REMAINDER" }, "MODULUS or REMAINDER");
    try parseNumber(p);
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
    if (p.at(.lparen)) return parseGroup(p, parseDefinition);
    if (!has(p, "AS")) return;
    if (has(p, "ENUM")) {
        try p.expect(.lparen, "(");
        if (p.skip(.rparen)) return;
        try parseList(p, parseString);
        skipHoles(p);
        return p.expect(.rparen, ", or )");
    }
    if (has(p, "RANGE")) return parseGroup(p, parseDefinition);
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

fn createPostgresTrigger(p: *Parser, is_constraint: bool) Error!void {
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
    if (is_constraint) {
        if (has(p, "FROM")) try p.parseTableName();
        while (try parseConstraintAttribute(p)) {}
    }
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

/// [TRUSTED] [PROCEDURAL] LANGUAGE; false for anything else.
fn createPostgresLanguage(p: *Parser) Error!bool {
    if (!hasAny(p, &.{ "TRUSTED LANGUAGE", "TRUSTED PROCEDURAL LANGUAGE", "PROCEDURAL LANGUAGE", "LANGUAGE" })) return false;
    try parseName(p);
    if (!has(p, "HANDLER")) return true;
    try parseDottedName(p);
    if (has(p, "INLINE")) try parseDottedName(p);
    if (has(p, "VALIDATOR")) try parseDottedName(p) else _ = has(p, "NO VALIDATOR");
    return true;
}

fn parseTransform(p: *Parser) Error!void {
    try needAny(p, &.{ "FROM", "TO" }, "FROM SQL or TO SQL");
    try need(p, "SQL WITH FUNCTION");
    try parseSignature(p);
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
                if (p.skip(.semicolon)) continue;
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
        }) and next.keyword != .DEFAULT and next.keyword != .ARRAY and next.keyword != .ORDER,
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
        try parseName(p);
        if (has(p, "OWNED BY")) try parseList(p, parsePostgresRole);
        try need(p, "SET TABLESPACE");
        try parseName(p);
        _ = has(p, "NOWAIT");
        return;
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
        if (has(p, "SET")) return parseOptions(p);
        return parseList(p, alterPostgresAttribute);
    }
    if (has(p, "DOMAIN")) return alterPostgresDomain(p);
    if (has(p, "USER MAPPING")) {
        try parseUserMapping(p);
        try need(p, "OPTIONS");
        return parseGroup(p, parseGenericOption);
    }
    if (has(p, "DEFAULT PRIVILEGES")) return alterDefaultPrivileges(p);
    if (has(p, "POLICY")) {
        try parseIfExists(p);
        try parseName(p);
        try need(p, "ON");
        try p.parseTableName();
        if (has(p, "RENAME TO")) return parseName(p);
        return parsePolicyRest(p);
    }
    if (has(p, "GROUP")) {
        // ALTER GROUP ADD USER a would otherwise be a group called add.
        if (sees(p, "ADD USER") or sees(p, "DROP USER")) return p.fail("a role");
        try parsePostgresRole(p);
        if (p.tok.kind == .hole and atEnd(p)) return;
        if (has(p, "RENAME TO")) return parseName(p);
        try needAny(p, &.{ "ADD USER", "DROP USER" }, "ADD USER, DROP USER or RENAME TO");
        return parseList(p, parsePostgresRole);
    }
    if (hasAny(p, &.{ "ROLE", "USER" })) {
        if (!has(p, "ALL")) try parsePostgresRole(p);
        if (has(p, "RENAME TO")) return parseName(p);
        if (has(p, "IN DATABASE")) try parseName(p);
        if (try parseAlteredSetting(p)) return;
        return parseRoleOptions(p);
    }
    if (has(p, "DATABASE")) {
        try parseName(p);
        if (has(p, "RENAME TO") or has(p, "SET TABLESPACE")) return parseName(p);
        if (has(p, "OWNER TO")) return parsePostgresRole(p);
        if (try parseAlteredSetting(p)) return;
        if (sees(p, "REFRESH")) return need(p, "REFRESH COLLATION VERSION");
        if (sees(p, "RENAME")) return need(p, "RENAME TO");
        return parseDatabaseOptions(p);
    }
    if (has(p, "SYSTEM")) {
        if (!try parseAlteredSetting(p)) return p.fail("SET or RESET");
        return;
    }
    for (postgres_kinds) |kind| if (has(p, kind)) return parseNamedOutline(p);
    if (hasAny(p, &.{ "CONSTRAINT", "LARGE OBJECT" })) return parseNamedOutline(p);
    return p.fail("TABLE or another kind of object");
}

/// ALTER DOMAIN, from after DOMAIN
fn alterPostgresDomain(p: *Parser) Error!void {
    try parseDottedName(p);
    if (p.tok.kind == .hole and atEnd(p)) return;
    if (try alterPostgresObject(p)) return;
    if (has(p, "ADD")) {
        if (has(p, "CONSTRAINT")) try parseName(p);
        if (!has(p, "NOT NULL")) {
            try need(p, "CHECK");
            try parseCondition(p);
        }
        _ = has(p, "NOT VALID");
        return;
    }
    if (has(p, "DROP CONSTRAINT")) {
        try parseIfExists(p);
        try parseName(p);
        return parseBehavior(p);
    }
    if (hasAny(p, &.{ "DROP DEFAULT", "DROP NOT NULL", "SET NOT NULL" })) return;
    if (has(p, "SET DEFAULT")) return p.parseExpr();
    if (has(p, "VALIDATE CONSTRAINT")) return parseName(p);
    if (has(p, "OWNER TO")) return parsePostgresRole(p);
    return p.fail("ADD, DROP, SET, RENAME or another change");
}

/// From after ALTER DEFAULT PRIVILEGES
fn alterDefaultPrivileges(p: *Parser) Error!void {
    while (true) {
        if (has(p, "FOR")) {
            try needAny(p, &.{ "ROLE", "USER" }, "ROLE");
            try parseList(p, parsePostgresRole);
        } else if (has(p, "IN")) {
            try need(p, "SCHEMA");
            try parseList(p, parseName);
        } else break;
    }
    const grants = has(p, "GRANT");
    if (!grants) {
        if (!has(p, "REVOKE")) return p.fail("GRANT or REVOKE");
        _ = has(p, "GRANT OPTION FOR");
    }
    try parsePostgresPrivileges(p);
    try need(p, "ON");
    try needAny(p, &.{ "TABLES", "SEQUENCES", "FUNCTIONS", "ROUTINES", "TYPES", "SCHEMAS", "LARGE OBJECTS" }, "TABLES, SEQUENCES, FUNCTIONS, ROUTINES, TYPES or SCHEMAS");
    try need(p, if (grants) "TO" else "FROM");
    try parseList(p, parseGrantee);
    if (!grants) parseBehavior(p) else if (has(p, "WITH")) try need(p, "GRANT OPTION");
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
    if (has(p, "AGGREGATE")) {
        try parseIfExists(p);
        try parseList(p, parseAggregate);
        return parseBehavior(p);
    }
    if (has(p, "USER MAPPING")) {
        try parseIfExists(p);
        return parseUserMapping(p);
    }
    if (hasAny(p, &.{ "ROLE", "USER", "GROUP" })) {
        try parseIfExists(p);
        return parseList(p, parsePostgresRole);
    }
    if (has(p, "DATABASE")) {
        try parseIfExists(p);
        try parseName(p);
        const has_with = has(p, "WITH");
        if (has_with or p.at(.lparen)) try parseGroup(p, parseForce);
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

fn parseForce(p: *Parser) Error!void {
    try need(p, "FORCE");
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
        try p.parseTableName();
        return parseMysqlWait(p);
    }
    if (has(p, "RENAME")) {
        if (has(p, "USER")) return parseList(p, parseMysqlUserRenaming);
        try needAny(p, &.{ "TABLE", "TABLES" }, "TABLE or USER");
        try parseIfExists(p);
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
    if (sees(p, "DESCRIBE") or sees(p, "DESC")) {
        skipHoles(p);
        return parseExplain(p);
    }
    if (sees(p, "GRANT") or sees(p, "REVOKE")) return parseMysqlGrant(p);
    if (has(p, "PREPARE")) {
        try parseName(p);
        try need(p, "FROM");
        return p.parseExpr();
    }
    return parseOther(p, &.{
        "ANALYZE", "BACKUP",  "BINLOG", "CACHE",   "CALL", "CHANGE",   "CHECK",   "CHECKSUM",  "CLONE",  "DEALLOCATE", "DELIMITER",
        "DO",      "EXECUTE", "FLUSH",  "HANDLER", "HELP", "IMPORT",   "INSTALL", "KILL",      "LOAD",   "LOCK",       "OPTIMIZE",
        "PURGE",   "REPAIR",  "RESET",  "RESTART", "SHOW", "SHUTDOWN", "SIGNAL",  "UNINSTALL", "UNLOCK", "USE",        "XA",
    });
}

/// 'name'@'host' or the name of a role
fn parseMysqlUser(p: *Parser) Error!void {
    const is_user = sees(p, "USER") and p.peek().kind == .lparen;
    if (has(p, "CURRENT_USER") or is_user) {
        if (is_user) p.advance();
        if (p.skip(.lparen)) try p.expect(.rparen, ")");
        return;
    }
    if (p.tok.kind == .string or p.tok.kind == .param) p.advance() else try p.expectName("a user or role");
    skipHost(p);
}

/// The host of a user, which is read as a variable, perhaps followed by parts: @a.b, @127.0.0.1
fn skipHost(p: *Parser) void {
    if (p.tok.kind != .param) return;
    while (true) {
        const end = p.tok.end;
        p.advance();
        // @'%'IDENTIFIED BY 'x'
        if (p.tok.start != end or p.sql[end - 1] == '\'' or p.sql[end - 1] == '"' or p.sql[end - 1] == '`') return;
        if (p.tok.kind != .dot and p.tok.kind != .word and p.tok.kind != .number and p.tok.kind != .param) return;
    }
}

fn parseMysqlUserRenaming(p: *Parser) Error!void {
    try parseMysqlUser(p);
    try need(p, "TO");
    try parseMysqlUser(p);
}

/// A user of CREATE USER and ALTER USER, and how it is known
fn parseMysqlAccount(p: *Parser) Error!void {
    try parseMysqlUser(p);
    if (p.tok.kind == .hole) return skipHoles(p);
    if (has(p, "IDENTIFIED")) {
        try needAny(p, &.{ "BY", "WITH", "VIA" }, "BY or WITH");
        if (atEnd(p)) return p.fail("a value");
        while (!p.at(.comma) and !atEnd(p) and !seesAny(p, mysql_account_options)) try p.parseBalanced();
    } else if (!atItemEnd(p) and !seesAny(p, mysql_account_options)) return p.fail("IDENTIFIED BY or another option");
}

const mysql_account_options: []const []const u8 = &.{
    "DEFAULT ROLE", "REQUIRE", "WITH", "PASSWORD", "ACCOUNT", "COMMENT", "ATTRIBUTE", "FAILED_LOGIN_ATTEMPTS", "PASSWORD_LOCK_TIME",
    "ADD",          "MODIFY",  "DROP", "DISCARD",  "REPLACE", "RETAIN",  "INITIATE",  "FINISH",
};

fn parseMysqlGrant(p: *Parser) Error!void {
    const grants = has(p, "GRANT");
    if (!grants) {
        try need(p, "REVOKE");
        try parseIfExists(p);
    }
    if (has(p, "PROXY")) {
        try need(p, "ON");
        try parseMysqlUser(p);
    } else {
        try parseList(p, parseMysqlPrivilege);
        if (has(p, "ON")) {
            _ = hasKind(p, &.{ "TABLE", "FUNCTION", "PROCEDURE", "PACKAGE BODY", "PACKAGE" });
            // *, *.*, d.* or d.t
            if (!p.skipOperator("*")) try p.expectName("a table, d.* or *.*");
            if (p.skip(.dot) and !p.skipOperator("*")) try p.expectName("a table or *");
        }
    }
    try need(p, if (grants) "TO" else "FROM");
    try parseList(p, parseMysqlGrantee);
    skipHoles(p);
    if (!grants) {
        _ = has(p, "IGNORE UNKNOWN USER");
        return;
    }
    if (atEnd(p)) return;
    if (!seesAny(p, &.{ "WITH", "REQUIRE", "AS" })) return p.fail("WITH, or the end of the statement");
    try p.parseOutline();
}

/// A user, in MariaDB with its password
fn parseMysqlGrantee(p: *Parser) Error!void {
    try parseMysqlUser(p);
    if (!has(p, "IDENTIFIED")) return;
    try needAny(p, &.{ "BY", "WITH", "VIA" }, "BY or WITH");
    while (!p.at(.comma) and !atEnd(p) and !seesAny(p, &.{ "WITH", "REQUIRE" })) try p.parseBalanced();
}

/// A privilege or a role
fn parseMysqlPrivilege(p: *Parser) Error!void {
    if (has(p, "ALL")) {
        _ = has(p, "PRIVILEGES");
        return;
    }
    if (!hasAny(p, &.{
        "ALTER ROUTINE",             "ALTER",               "CREATE ROUTINE",           "CREATE TABLESPACE",      "CREATE TEMPORARY TABLES", "CREATE USER",   "CREATE VIEW",         "CREATE ROLE",             "CREATE",
        "DROP ROLE",                 "DROP",                "DELETE HISTORY",           "DELETE VERSIONING ROWS", "DELETE",                  "EVENT",         "EXECUTE",             "FILE",                    "GRANT OPTION",
        "INDEX",                     "INSERT",              "LOCK TABLES",              "PROCESS",                "REFERENCES",              "RELOAD",        "REPLICATION CLIENT",  "REPLICATION SLAVE ADMIN", "REPLICATION SLAVE",
        "REPLICATION REPLICA ADMIN", "REPLICATION REPLICA", "REPLICATION MASTER ADMIN", "SELECT",                 "SHOW DATABASES",          "SHOW VIEW",     "SHOW CREATE ROUTINE", "SHUTDOWN",                "SUPER",
        "TRIGGER",                   "UPDATE",              "USAGE",                    "BINLOG ADMIN",           "BINLOG MONITOR",          "BINLOG REPLAY", "CONNECTION ADMIN",    "READ ONLY ADMIN",         "FEDERATED ADMIN",
        "READ_ONLY ADMIN",           "SET USER",            "SLAVE MONITOR",            "REPLICA MONITOR",
    })) try parseMysqlUser(p);
    if (p.at(.lparen)) try parseGroup(p, parseColumnName);
    skipHoles(p);
}

/// SET ROLE, SET PASSWORD and others that do not set a variable; false for a variable.
fn parseMysqlSpecialSet(p: *Parser) Error!bool {
    if (p.peek().kind != .operator and has(p, "ROLE")) {
        if (hasAny(p, &.{ "DEFAULT", "NONE" })) return true;
        if (!has(p, "ALL")) {
            try parseList(p, parseMysqlUser);
        } else if (has(p, "EXCEPT")) try parseList(p, parseMysqlUser);
        return true;
    }
    if (has(p, "DEFAULT ROLE")) {
        if (!hasAny(p, &.{ "NONE", "ALL" })) try parseList(p, parseMysqlUser);
        // MySQL has TO, MariaDB an optional FOR.
        if (hasAny(p, &.{ "TO", "FOR" })) try parseList(p, parseMysqlUser);
        return true;
    }
    if (has(p, "RESOURCE GROUP")) {
        try parseName(p);
        if (has(p, "FOR")) try parseList(p, parseNumber);
        return true;
    }
    if (has(p, "STATEMENT")) {
        while (true) {
            try p.expectName("a variable");
            try p.parseDotted();
            try p.expectOperator("=");
            try parseMysqlSetting(p);
            if (!p.skip(.comma)) break;
        }
        try need(p, "FOR");
        try p.parseStatement();
        return true;
    }
    if (!has(p, "PASSWORD")) return false;
    if (has(p, "FOR")) try parseMysqlUser(p);
    if (!has(p, "TO RANDOM")) {
        try p.expectOperator("=");
        try p.parseExpr();
    }
    if (has(p, "REPLACE")) try parseString(p);
    _ = has(p, "RETAIN CURRENT PASSWORD");
    return true;
}

/// The value of a variable
fn parseMysqlSetting(p: *Parser) Error!void {
    // These words are values on their own only: BINARY 'x' is an expression.
    const next = p.peek();
    const is_last = switch (next.kind) {
        .comma, .semicolon, .end, .hole => true,
        else => next.keyword == .FOR,
    };
    if (!is_last or !hasAny(p, &.{ "ON", "ALL", "BINARY", "DEFAULT", "ROW", "SYSTEM" })) try p.parseExpr();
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
    if (try parseMysqlSpecialSet(p)) return;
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
            try parseMysqlSetting(p);
        }
        if (!p.skip(.comma)) return skipHoles(p);
    }
}

/// How long MariaDB waits for a lock
fn parseMysqlWait(p: *Parser) Error!void {
    if (has(p, "WAIT")) try parseNumber(p) else _ = has(p, "NOWAIT");
}

fn parseMysqlChain(p: *Parser) Error!void {
    const chains = has(p, "AND CHAIN");
    if (!chains) try parseChain(p);
    if (!has(p, "NO RELEASE") and !chains) _ = has(p, "RELEASE");
}

fn parseRenaming(p: *Parser) Error!void {
    try p.parseTableName();
    if (p.dialect == .mysql) try parseMysqlWait(p);
    try need(p, "TO");
    try p.parseTableName();
}

fn createMysql(p: *Parser) Error!void {
    skipHoles(p);
    if (has(p, "OR")) try need(p, "REPLACE");
    if (has(p, "TEMPORARY")) {
        // Only MariaDB has sequences.
        if (sees(p, "SEQUENCE")) return createMysqlSequence(p);
        try need(p, "TABLE");
        return createMysqlTable(p);
    }
    if (has(p, "TABLE")) return createMysqlTable(p);
    _ = hasAny(p, &.{ "ONLINE", "OFFLINE" });
    const is_special = hasAny(p, &.{ "UNIQUE", "FULLTEXT", "SPATIAL", "VECTOR" });
    if (has(p, "INDEX")) {
        try parseIfNotExists(p);
        try p.expectName("an index name");
        if (hasAny(p, &.{ "USING", "TYPE" })) try parseName(p);
        try need(p, "ON");
        try p.parseTableName();
        try parseGroup(p, parseMysqlKeyPart);
        while (try parseMysqlIndexOption(p) or try parseMysqlAlgorithm(p)) {}
        try parseMysqlWait(p);
        return;
    }
    if (is_special) {
        if (!has(p, "REFERENCE SYSTEM")) return p.fail("INDEX");
        try parseIfNotExists(p);
        try parseNumber(p);
        if (!seesAny(p, &.{ "NAME", "DEFINITION", "ORGANIZATION", "DESCRIPTION" }) and p.tok.kind != .hole) return p.fail("NAME or DEFINITION");
        return p.parseOutline();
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
        // MariaDB
        if (has(p, "OF")) try parseList(p, parseColumnName);
        try need(p, "ON");
        try p.parseTableName();
        try need(p, "FOR EACH ROW");
        if (atEnd(p)) return p.fail("a statement");
        return skipRest(p);
    }
    _ = has(p, "AGGREGATE");
    // Their bodies contain whole statements.
    const is_function = has(p, "FUNCTION");
    if (is_function or has(p, "PROCEDURE")) {
        try parseIfNotExists(p);
        try parseDottedName(p);
        // CREATE FUNCTION f RETURNS STRING SONAME 'x'
        if (!p.at(.lparen) and !(is_function and sees(p, "RETURNS"))) return p.fail("(");
        if (p.skip(.lparen) and !p.skip(.rparen)) {
            try parseList(p, parseMysqlParameter);
            try p.expect(.rparen, ", or )");
        }
        return parseMysqlRoutineRest(p, is_function);
    }
    if (has(p, "EVENT")) {
        try parseIfNotExists(p);
        try parseDottedName(p);
        try need(p, "ON SCHEDULE");
        try parseMysqlSchedule(p);
        while (try parseMysqlEventOption(p)) {}
        try need(p, "DO");
        if (atEnd(p)) return p.fail("a statement");
        return skipRest(p);
    }
    if (has(p, "PACKAGE")) {
        _ = has(p, "BODY");
        try parseIfNotExists(p);
        try parseDottedName(p);
        return skipRest(p);
    }
    if (sees(p, "SEQUENCE")) return createMysqlSequence(p);
    if (has(p, "USER")) {
        try parseIfNotExists(p);
        try parseList(p, parseMysqlAccount);
        return p.parseOutline();
    }
    if (has(p, "ROLE")) {
        try parseIfNotExists(p);
        try parseList(p, parseMysqlUser);
        if (has(p, "WITH")) {
            try need(p, "ADMIN");
            try parseMysqlUser(p);
        }
        return;
    }
    try needAny(p, &.{ "SERVER", "TABLESPACE", "UNDO TABLESPACE", "LOGFILE GROUP", "RESOURCE GROUP" }, expected_kind);
    return parseNamedOutline(p);
}

/// What a function returns, the characteristics of a routine, and its body
fn parseMysqlRoutineRest(p: *Parser, is_function: bool) Error!void {
    // RETURN is for the Oracle mode of MariaDB.
    if (is_function and p.tok.kind != .hole and !has(p, "RETURN")) {
        try need(p, "RETURNS");
        if (!has(p, "STRING")) try parseMysqlRoutineType(p);
        if (has(p, "SONAME")) return parseString(p);
    }
    while (true) {
        if (has(p, "COMMENT")) {
            try parseString(p);
        } else if (has(p, "LANGUAGE")) {
            if (!has(p, "SQL")) try parseName(p);
        } else if (!hasAny(p, &.{
            "DETERMINISTIC", "NOT DETERMINISTIC", "CONTAINS SQL", "NO SQL", "READS SQL DATA", "MODIFIES SQL DATA", "SQL SECURITY DEFINER", "SQL SECURITY INVOKER",
        })) break;
    }
    // Also a label: `a`: BEGIN
    if (p.tok.kind != .word and p.tok.kind != .hole and p.tok.kind != .lparen and p.tok.kind != .quoted) return p.fail("a statement");
    return skipRest(p);
}

/// `IN a INT`, `a INT`, or `a IN INT` in the Oracle mode of MariaDB
fn parseMysqlParameter(p: *Parser) Error!void {
    if (p.tok.kind == .hole and atItemEnd(p)) return skipHoles(p);
    _ = hasAny(p, &.{ "INOUT", "IN", "OUT" });
    try p.expectName("the name of a parameter");
    try parseMysqlRoutineType(p);
    // MariaDB
    if (has(p, "DEFAULT")) try p.parseExpr();
    skipHoles(p);
}

/// A type, in MariaDB also TYPE OF t.a and ROW (a INT)
fn parseMysqlRoutineType(p: *Parser) Error!void {
    if (has(p, "TYPE OF") or has(p, "ROW TYPE OF")) return parseDottedName(p);
    if (has(p, "ROW")) return p.parseBalanced();
    // The type of a cursor
    if (has(p, "SYS_REFCURSOR")) return;
    try parseMysqlType(p);
}

/// AT time or EVERY n DAY, from after ON SCHEDULE
fn parseMysqlSchedule(p: *Parser) Error!void {
    if (p.tok.kind == .hole and p.peek().kind == .word and !seesAny(p, &.{ "AT", "EVERY" })) return skipHoles(p);
    if (has(p, "AT")) return p.parseExpr();
    try need(p, "EVERY");
    try p.parseExpr();
    try parseName(p);
    for ([_][]const u8{ "STARTS", "ENDS" }) |word| if (has(p, word)) try p.parseExpr();
}

fn parseMysqlEventOption(p: *Parser) Error!bool {
    if (has(p, "COMMENT")) {
        try parseString(p);
        return true;
    }
    return hasAny(p, &.{
        "ON COMPLETION PRESERVE", "ON COMPLETION NOT PRESERVE", "ENABLE", "DISABLE ON SLAVE", "DISABLE ON REPLICA", "DISABLE",
    });
}

/// Only MariaDB has sequences.
fn createMysqlSequence(p: *Parser) Error!void {
    try need(p, "SEQUENCE");
    try parseIfNotExists(p);
    try p.parseTableName();
    return parseMysqlSequence(p);
}

/// The options of a sequence, which only MariaDB has.
fn parseMysqlSequence(p: *Parser) Error!void {
    while (true) {
        if (hasAny(p, &.{ "NO MINVALUE", "NOMINVALUE", "NO MAXVALUE", "NOMAXVALUE", "NOCACHE", "NO CYCLE", "NOCYCLE", "CYCLE" })) {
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
            skipHost(p);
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
        if (p.at(.end) and p.tok.kind != .hole) return p.fail("a query");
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
        try parseMysqlWait(p);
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
    if (has(p, "EVENT")) {
        try parseDottedName(p);
        if (p.tok.kind == .hole) return skipRest(p);
        const start = p.tok.start;
        if (has(p, "ON SCHEDULE")) try parseMysqlSchedule(p);
        while (try parseMysqlEventOption(p)) {}
        if (has(p, "RENAME TO")) try parseDottedName(p);
        while (try parseMysqlEventOption(p)) {}
        if (has(p, "DO")) return skipRest(p);
        if (p.tok.start == start) return p.fail("ON SCHEDULE, RENAME TO, ENABLE, DISABLE or DO");
        return;
    }
    if (has(p, "SEQUENCE")) {
        try parseIfExists(p);
        try p.parseTableName();
        if (p.at(.end)) return p.fail("RESTART, INCREMENT or another option");
        return parseMysqlSequence(p);
    }
    if (has(p, "USER")) {
        try parseIfExists(p);
        try parseList(p, parseMysqlAccount);
        return p.parseOutline();
    }
    try needAny(p, &.{ "SERVER", "TABLESPACE", "UNDO TABLESPACE", "LOGFILE GROUP", "RESOURCE GROUP", "PROCEDURE", "FUNCTION", "INSTANCE" }, "TABLE or another kind of object");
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
    if (hasAny(p, &.{ "DROP SYSTEM VERSIONING", "DROP PERIOD FOR SYSTEM_TIME" })) return;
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
    if (has(p, "CONVERT PARTITION")) {
        // This and the next are from MariaDB.
        try parseName(p);
        try need(p, "TO TABLE");
        return p.parseTableName();
    }
    if (has(p, "CONVERT TABLE")) {
        try p.parseTableName();
        try need(p, "TO");
        return parseMysqlPartition(p);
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
        if (!seesAny(p, &.{ "TABLE", "TABLES", "SEQUENCE" })) return p.fail("TABLE");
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
        return parseMysqlWait(p);
    }
    if (has(p, "PREPARE")) return parseName(p);
    if (hasAny(p, &.{ "DATABASE", "SCHEMA", "TRIGGER", "PROCEDURE", "FUNCTION", "EVENT", "PACKAGE BODY", "PACKAGE", "RESOURCE GROUP" })) {
        try parseIfExists(p);
        return p.parseTableName();
    }
    if (hasAny(p, &.{ "USER", "ROLE" })) {
        try parseIfExists(p);
        return parseList(p, parseMysqlUser);
    }
    if (has(p, "SPATIAL REFERENCE SYSTEM")) {
        try parseIfExists(p);
        return parseNumber(p);
    }
    try needAny(p, &.{ "SERVER", "TABLESPACE", "UNDO TABLESPACE", "LOGFILE GROUP" }, expected_kind);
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
        if (has(p, "DICTIONARY")) return createClickHouseDictionary(p);
        _ = has(p, "TEMPORARY");
        try need(p, "TABLE");
        return createClickHouseTable(p);
    }
    if (has(p, "ALTER")) {
        skipHoles(p);
        _ = has(p, "TEMPORARY");
        if (has(p, "TABLE")) return alterClickHouse(p);
        if (hasAny(p, clickhouse_access_kinds)) return parseAccess(p, true);
        if (hasAny(p, &.{ "ROW POLICY", "POLICY" })) {
            try parseIfExists(p);
            try parsePolicyNames(p);
            return p.parseOutline();
        }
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
        if (hasAny(p, clickhouse_access_kinds)) {
            try parseIfExists(p);
            try parseList(p, parseAccessName);
            try parseCluster(p);
            if (has(p, "FROM")) try parseAnyName(p);
            return;
        }
        if (hasAny(p, &.{ "ROW POLICY", "POLICY" })) {
            try parseIfExists(p);
            try parsePolicyNames(p);
            try parseCluster(p);
            if (has(p, "FROM")) try parseAnyName(p);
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
    if (sees(p, "GRANT") or sees(p, "REVOKE")) return parseClickHouseGrant(p);
    return parseOther(p, &.{
        "ATTACH", "BACKUP", "BEGIN",    "CHECK",   "COMMIT",   "DESC", "DESCRIBE", "DETACH", "EXCHANGE", "EXECUTE",  "EXISTS",
        "KILL",   "MOVE",   "OPTIMIZE", "RESTORE", "ROLLBACK", "SET",  "SHOW",     "START",  "SYSTEM",   "TRUNCATE", "UNDROP",
        "USE",    "WATCH",
    });
}

/// The name of a user, role or profile
fn parseAccessName(p: *Parser) Error!void {
    if (p.tok.kind == .string) p.advance() else if (p.tok.kind == .lbrace) try p.parseBalanced() else try parseAnyName(p);
    // name@'host'
    if (p.tok.kind == .param) p.advance();
}

/// p, q ON t, u
fn parsePolicyNames(p: *Parser) Error!void {
    var has_table = false;
    while (true) {
        try parseClickHouseTarget(p);
        // p ON CLUSTER c ON t
        if (sees(p, "ON CLUSTER")) try parseCluster(p);
        if (has(p, "ON")) {
            has_table = true;
            try parseClickHouseTarget(p);
        }
        if (!p.skip(.comma)) break;
    }
    if (!has_table) return p.fail("ON");
}

const clickhouse_access_kinds: []const []const u8 = &.{ "USER", "ROLE", "QUOTA", "SETTINGS PROFILE", "PROFILE" };

/// CREATE and ALTER of users, roles and the like: their names, and then
/// options of which only the first word is checked
fn parseAccess(p: *Parser, alters: bool) Error!void {
    if (alters) try parseIfExists(p) else if (!has(p, "OR REPLACE")) try parseIfNotExists(p);
    try parseList(p, parseAccessName);
    if (sees(p, "ON CLUSTER")) try parseCluster(p);
    if (alters and has(p, "RENAME TO")) try parseAccessName(p);
    if (p.tok.kind != .hole and !atEnd(p) and !seesAny(p, &.{
        "NOT IDENTIFIED", "IDENTIFIED", "HOST",   "VALID UNTIL", "DEFAULT",    "GRANTEES", "SETTINGS", "IN", "KEYED BY", "KEY BY", "NOT KEYED", "FOR", "TO",
        "ADD",            "DROP",       "MODIFY", "RESET",       "ON CLUSTER",
    })) return p.fail("IDENTIFIED, SETTINGS or another option");
    try p.parseOutline();
}

fn parseClickHouseGrant(p: *Parser) Error!void {
    const grants = has(p, "GRANT");
    if (!grants) try need(p, "REVOKE");
    if (sees(p, "ON CLUSTER")) try parseCluster(p);
    if (!grants) _ = hasAny(p, &.{ "GRANT OPTION FOR", "ADMIN OPTION FOR" });
    try parseList(p, parseClickHousePrivilege);
    try need(p, if (grants) "TO" else "FROM");
    if (!grants and has(p, "ALL")) {
        if (has(p, "EXCEPT")) try parseList(p, parseAccessName);
    } else try parseList(p, parseAccessName);
    while (grants and has(p, "WITH")) try needAny(p, &.{ "GRANT OPTION", "ADMIN OPTION", "REPLACE OPTION" }, "GRANT OPTION, ADMIN OPTION or REPLACE OPTION");
}

/// A role, or a privilege of several words: SELECT (a, b) ON d.*
fn parseClickHousePrivilege(p: *Parser) Error!void {
    if (p.tok.kind != .word) return parseAccessNameAndHoles(p);
    while (p.tok.kind == .word and !seesAny(p, &.{ "ON", "TO", "FROM" })) p.advance();
    if (p.at(.lparen)) try parseGroup(p, parsePrivilegeColumn);
    if (has(p, "ON")) try parseClickHouseTarget(p);
}

fn parseAccessNameAndHoles(p: *Parser) Error!void {
    try parseAccessName(p);
    skipHoles(p);
    if (has(p, "ON")) try parseClickHouseTarget(p);
}

/// The column of a privilege, or for CURRENT GRANTS a whole privilege
fn parsePrivilegeColumn(p: *Parser) Error!void {
    while (!atItemEnd(p) and !sees(p, "ON")) try p.parseBalanced();
    if (has(p, "ON")) try parseClickHouseTarget(p);
}

/// A table, `d.*`, `*.*` or a prefix: d.a*
fn parseClickHouseTarget(p: *Parser) Error!void {
    while (true) {
        if (!p.skipOperator("*")) {
            if (p.tok.kind == .lbrace) try p.parseBalanced() else try parseAnyName(p);
            _ = p.skipOperator("*");
        }
        if (!p.skip(.dot)) return;
    }
}

/// ClickHouse takes any word as a name, also JOIN and ORDER.
fn parseAnyName(p: *Parser) Error!void {
    if (p.tok.kind == .word) p.advance() else try p.expectName("a name");
}

fn parseAnyTable(p: *Parser) Error!void {
    if (p.tok.kind == .lbrace) try p.parseBalanced() else if (p.tok.kind == .word) p.advance() else try p.expectName("a table name");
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
        return createClickHouseView(p, true);
    }
    if (hasAny(p, &.{ "LIVE VIEW", "WINDOW VIEW" })) return createClickHouseView(p, true);
    if (has(p, "VIEW")) return createClickHouseView(p, false);
    if (has(p, "DICTIONARY")) return createClickHouseDictionary(p);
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
        try parseClickHouseKey(p);
        if (has(p, "TYPE")) try p.parseType();
        if (has(p, "GRANULARITY")) try parseNumber(p);
        return;
    }
    if (hasAny(p, clickhouse_access_kinds)) return parseAccess(p, false);
    if (hasAny(p, &.{ "ROW POLICY", "POLICY" })) {
        if (!has(p, "OR REPLACE")) try parseIfNotExists(p);
        try parsePolicyNames(p);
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

/// A view that stores its rows, or reads them from a stream, takes more clauses.
fn createClickHouseView(p: *Parser, stores: bool) Error!void {
    try parseIfNotExists(p);
    try parseAnyTable(p);
    if (has(p, "UUID")) try parseString(p);
    try parseCluster(p);
    if (p.at(.lparen)) try parseClickHouseViewColumns(p);
    while (!sees(p, "AS")) {
        if (stores and has(p, "TO")) {
            try parseAnyTable(p);
            if (p.at(.lparen)) try parseClickHouseViewColumns(p);
        } else if (stores and hasAny(p, &.{ "POPULATE", "EMPTY", "APPEND" })) {
            // Nothing more.
        } else if (!stores and has(p, "COMMENT")) {
            try parseString(p);
        } else if (stores and try parseClickHouseClause(p)) {
            // Nothing more.
        } else if (stores and has(p, "REFRESH")) {
            try needAny(p, &.{ "EVERY", "AFTER" }, "EVERY or AFTER");
            try parseNumber(p);
            while (!atEnd(p) and !atClickHouseClause(p) and !seesAny(p, &.{ "TO", "AS", "EMPTY", "POPULATE" })) try p.parseBalanced();
        } else if (seesAny(p, if (stores) &.{ "DEFINER", "SQL SECURITY", "WITH", "INNER", "WATERMARK", "ALLOWED_LATENESS" } else &.{ "DEFINER", "SQL SECURITY" })) {
            // The rest of these ends where another clause starts.
            p.advance();
            while (!atEnd(p) and !atClickHouseClause(p) and !seesAny(p, &.{ "TO", "AS", "EMPTY", "POPULATE" })) try p.parseBalanced();
        } else if (stores and p.at(.lparen)) {
            try parseClickHouseViewColumns(p);
        } else if (p.tok.kind == .hole and !atEnd(p)) {
            p.advance();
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

/// CREATE DICTIONARY, from after DICTIONARY
fn createClickHouseDictionary(p: *Parser) Error!void {
    try parseIfNotExists(p);
    try parseAnyTable(p);
    if (has(p, "UUID")) try parseString(p);
    try parseCluster(p);
    if (p.tok.kind == .hole and atEnd(p)) return;
    if (p.skip(.lparen)) {
        while (true) {
            try parseDictionaryAttribute(p);
            if (!p.skip(.comma) or p.at(.rparen)) break;
        }
        try p.expect(.rparen, "an attribute property, a comma or )");
    }
    while (true) {
        if (has(p, "PRIMARY KEY")) {
            try p.parseExpr();
            while (p.skip(.comma)) try p.parseExpr();
        } else if (hasAny(p, &.{ "SOURCE", "LAYOUT" })) {
            // SOURCE(FILE(path 'x')), LAYOUT(FLAT())
            try p.expect(.lparen, "(");
            try parseAnyName(p);
            if (p.at(.lparen)) try p.parseBalanced();
            try p.expect(.rparen, ")");
        } else if (has(p, "LIFETIME")) {
            try p.expect(.lparen, "(");
            while (hasAny(p, &.{ "MIN", "MAX" })) {
                if (p.tok.kind == .number and p.peek().kind != .rparen) p.advance();
            }
            try parseNumber(p);
            try p.expect(.rparen, ")");
        } else if (has(p, "RANGE")) {
            try p.expect(.lparen, "(");
            while (hasAny(p, &.{ "MIN", "MAX" })) try parseAnyName(p);
            try p.expect(.rparen, ")");
        } else if (has(p, "SETTINGS")) {
            try p.expect(.lparen, "(");
            try p.parseSettings();
            try p.expect(.rparen, ")");
        } else if (has(p, "COMMENT")) {
            try parseString(p);
        } else return skipHoles(p);
    }
}

fn parseDictionaryAttribute(p: *Parser) Error!void {
    if (p.tok.kind == .hole and atItemEnd(p)) return skipHoles(p);
    try parseAnyName(p);
    try p.parseType();
    while (true) {
        if (hasAny(p, &.{ "DEFAULT", "EXPRESSION" })) {
            try p.parseExpr();
        } else if (!hasAny(p, &.{ "IS_OBJECT_ID", "HIERARCHICAL", "INJECTIVE", "BIDIRECTIONAL" })) return skipHoles(p);
    }
}

/// The query of a projection: (SELECT a ORDER BY b)
fn parseProjection(p: *Parser) Error!void {
    try parseAnyName(p);
    // PROJECTION p INDEX a TYPE basic
    if (has(p, "INDEX")) {
        try p.parseExpr();
        try need(p, "TYPE");
        return p.parseType();
    }
    try p.expect(.lparen, "(");
    try p.parseQuery();
    try p.expect(.rparen, ")");
    if (has(p, "WITH SETTINGS")) try p.parseBalanced();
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
    if (is_element and has(p, "PROJECTION")) return parseProjection(p);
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
    if (has(p, "TO")) {
        try needAny(p, &.{ "DISK", "VOLUME" }, "DISK or VOLUME");
        try parseIfExists(p);
        try parseString(p);
    } else if (has(p, "RECOMPRESS")) {
        try need(p, "CODEC");
        try p.parseParens();
    } else if (has(p, "GROUP BY")) {
        while (true) {
            try p.parseExpr();
            if (!atListComma(p)) break;
            p.advance();
        }
        if (has(p, "SET")) while (true) {
            try p.parsePrimary();
            try p.expectOperator("=");
            try p.parseExpr();
            // The comma may also be before another time.
            if (!atListComma(p) or p.after(p.peek()).kind != .operator or p.sql[p.after(p.peek()).start] != '=') break;
            p.advance();
        };
    } else _ = has(p, "DELETE");
    if (has(p, "WHERE")) try p.parseExpr();
    skipHoles(p);
}

/// Whether a comma follows that is not before another change of ALTER TABLE.
fn atListComma(p: *Parser) bool {
    return p.at(.comma) and !startsClickHouseChange(p, p.peek());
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
        try parseProjection(p);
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
        if (has(p, "IN PARTITION")) try p.parsePartition();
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
    return alterClickHousePartition(p) catch |err| {
        if (!nearHole(p)) return err;
        while (!atItemEnd(p)) try p.parseBalanced();
    };
}

/// The changes of ALTER TABLE that are about whole partitions
fn alterClickHousePartition(p: *Parser) Error!void {
    if (hasAny(p, &.{ "MATERIALIZE TTL", "APPLY DELETED MASK", "APPLY PATCHES", "REWRITE PARTS" })) {
        if (has(p, "IN PARTITION")) try p.parsePartition();
        return;
    }
    if (hasAny(p, &.{ "DROP DETACHED", "DROP", "DETACH", "FORGET" })) return parsePartitionOrPart(p);
    if (has(p, "ATTACH")) {
        try parsePartitionOrPart(p);
        if (has(p, "FROM")) try parseAnyTable(p);
        return;
    }
    if (has(p, "REPLACE")) {
        try parsePartitionOrPart(p);
        try need(p, "FROM");
        return parseAnyTable(p);
    }
    if (has(p, "FETCH")) {
        try parsePartitionOrPart(p);
        try need(p, "FROM");
        return parseString(p);
    }
    if (has(p, "MOVE")) {
        try parsePartitionOrPart(p);
        try need(p, "TO");
        if (has(p, "TABLE")) return parseAnyTable(p);
        try needAny(p, &.{ "DISK", "VOLUME", "SHARD" }, "DISK, VOLUME or TABLE");
        return parseString(p);
    }
    const unfreezes = has(p, "UNFREEZE");
    if (unfreezes or has(p, "FREEZE")) {
        if (has(p, "PARTITION")) try p.parsePartition();
        if (has(p, "WITH")) {
            try need(p, "NAME");
            try parseString(p);
        } else if (unfreezes) return p.fail("WITH NAME");
        return;
    }
    // Of views and databases
    if (!has(p, "MODIFY") or !seesAny(p, &.{ "REFRESH", "DEFINER", "SQL SECURITY" })) {
        return p.fail("ADD, DROP, MODIFY, RENAME or another change");
    }
    while (!atItemEnd(p)) try p.parseBalanced();
}

/// PARTITION value, PARTITION ID 'x', PARTITION ALL or PART 'x'
fn parsePartitionOrPart(p: *Parser) Error!void {
    if (has(p, "PART")) return parseString(p);
    if (!has(p, "PARTITION")) return p.fail("COLUMN, PARTITION or another part of a table");
    try p.parsePartition();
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

test "rarer statements of Postgres" {
    try expectValid(&.{.postgres}, &.{
        "GRANT SELECT, INSERT (a, b), UPDATE ON t TO alice, GROUP bob WITH GRANT OPTION",
        "GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA s TO PUBLIC",
        "GRANT admin TO alice, CURRENT_USER WITH ADMIN OPTION GRANTED BY bob",
        "GRANT admin TO alice WITH INHERIT TRUE, SET FALSE",
        "GRANT USAGE ON SCHEMA s TO alice GRANTED BY CURRENT_USER",
        "GRANT EXECUTE ON FUNCTION f(int, text) TO alice",
        "REVOKE GRANT OPTION FOR SELECT ON t FROM alice CASCADE",
        "REVOKE ALL ON t FROM alice, bob GRANTED BY carol RESTRICT",
        "REVOKE ADMIN OPTION FOR admin FROM alice",
        "REINDEX (VERBOSE) TABLE CONCURRENTLY s.t",
        "REINDEX INDEX i",
        "REINDEX SCHEMA s",
        "REINDEX DATABASE",
        "REINDEX SYSTEM CONCURRENTLY d",
        "VACUUM FULL FREEZE VERBOSE ANALYZE t (a, b), u",
        "VACUUM (ANALYZE, PARALLEL 2) ONLY t",
        "VACUUM",
        "ANALYZE VERBOSE t",
        "ANALYZE",
        "SHOW TIME ZONE",
        "SHOW ALL",
        "SHOW search_path",
        "RESET SESSION AUTHORIZATION",
        "RESET a.b",
        "CREATE UNLOGGED SEQUENCE s",
        "CREATE UNLOGGED MATERIALIZED VIEW v AS SELECT 1",
        "CREATE OR REPLACE TRUSTED LANGUAGE l HANDLER h",
        "CREATE OR REPLACE AGGREGATE a (int) (SFUNC = f, STYPE = int)",
        "CREATE OR REPLACE TRANSFORM FOR int LANGUAGE l (FROM SQL WITH FUNCTION f(internal), TO SQL WITH FUNCTION g(internal))",
        "CREATE EXTENSION e WITH SCHEMA s VERSION v CASCADE",
        "CREATE EXTENSION e VERSION '1.0'",
        "CREATE ROLE r VALID UNTIL '2020-01-01' SYSID 5 IN ROLE a, b ADMIN c",
        "CREATE GROUP g USER a, b",
        "CREATE FOREIGN TABLE t (a int OPTIONS (column_name 'x') NOT NULL) SERVER s OPTIONS (schema_name 'y', table_name 'z')",
        "CREATE TABLE t (a text STORAGE EXTERNAL COMPRESSION lz4)",
        "CREATE TABLE p PARTITION OF t (a WITH OPTIONS NOT NULL DEFAULT 1, b UNIQUE, PRIMARY KEY (a)) FOR VALUES WITH (MODULUS 4, REMAINDER 1)",
        "CREATE TABLE t OF s.ty (a WITH OPTIONS PRIMARY KEY, CHECK (b > 1))",
        "CREATE TABLE t AS EXECUTE q (1, 'x') WITH NO DATA",
        "CREATE TABLE t (a int REFERENCES u (b) MATCH FULL ON DELETE SET NULL)",
        "CREATE TABLE t (a int, FOREIGN KEY (a, b) REFERENCES u MATCH SIMPLE ON DELETE SET DEFAULT (a) NOT VALID)",
        "CREATE TABLE t (a int, CONSTRAINT c UNIQUE (a) NOT DEFERRABLE INITIALLY IMMEDIATE)",
        "CREATE TABLE t (a int, NOT NULL a NO INHERIT)",
        "CREATE TABLE t (a int, CONSTRAINT c NOT NULL a)",
        "CREATE TABLE t (a int) INHERITS (b, c) USING heap WITHOUT OIDS ON COMMIT PRESERVE ROWS",
        "CREATE TABLE t (a int GENERATED ALWAYS AS (b + 1) VIRTUAL)",
        "CREATE TRIGGER g AFTER UPDATE ON t REFERENCING OLD TABLE AS o NEW TABLE n FOR EACH STATEMENT EXECUTE PROCEDURE f()",
        "CREATE CONSTRAINT TRIGGER g AFTER INSERT ON t FROM u DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION f()",
        "CREATE TRIGGER g INSTEAD OF INSERT OR DELETE OR TRUNCATE ON v FOR EACH ROW EXECUTE FUNCTION f(1, a)",
        "CREATE RULE r AS ON INSERT TO t WHERE a > 1 DO ALSO NOTIFY x",
        "CREATE RULE r AS ON INSERT TO t DO INSTEAD NOTHING",
        "CREATE FUNCTION f(a int = 1, OUT b text, INOUT c s.t.a%TYPE) LANGUAGE sql COST 5 ROWS 10 AS 'a', 'b'",
        "CREATE FUNCTION f() RETURNS SETOF int LANGUAGE sql WINDOW IMMUTABLE STRICT SECURITY DEFINER LEAKPROOF TRANSFORM FOR TYPE int, FOR TYPE text SUPPORT g RETURN 1 + 1",
        "CREATE PROCEDURE p(IN a int) LANGUAGE sql AS $$SELECT 1$$",
        "ALTER TABLE ALL IN TABLESPACE a OWNED BY b, c SET TABLESPACE d NOWAIT",
        "ALTER TYPE t ADD ATTRIBUTE a int COLLATE \"C\" CASCADE, DROP ATTRIBUTE IF EXISTS b RESTRICT, ALTER ATTRIBUTE c SET DATA TYPE text COLLATE \"C\" CASCADE",
        "ALTER TYPE t OWNER TO CURRENT_USER",
        "ALTER TYPE t SET (RECEIVE = f, STORAGE = plain)",
        "ALTER TYPE t RENAME ATTRIBUTE a TO b CASCADE",
        "ALTER TYPE t SET SCHEMA s",
        "ALTER POLICY p ON t RENAME TO q",
        "ALTER POLICY p ON t TO alice, PUBLIC USING (a > 1) WITH CHECK (b)",
        "ALTER ROLE ALL IN DATABASE d SET a.b = 1, 'x'",
        "ALTER ROLE r RESET ALL",
        "ALTER USER r RENAME TO s",
        "ALTER GROUP g ADD USER a, b",
        "ALTER GROUP g DROP USER a",
        "ALTER ROLE r WITH NOLOGIN CONNECTION LIMIT -1",
        "ALTER ROLE r SET search_path FROM CURRENT",
        "ALTER DATABASE d RENAME TO e",
        "ALTER DATABASE d SET TABLESPACE x",
        "ALTER DATABASE d OWNER TO SESSION_USER",
        "ALTER DATABASE d REFRESH COLLATION VERSION",
        "ALTER DATABASE d SET TIME ZONE 'UTC'",
        "ALTER DATABASE d WITH CONNECTION LIMIT 5 IS_TEMPLATE true ALLOW_CONNECTIONS = false",
        "ALTER SYSTEM SET a = 1",
        "ALTER SYSTEM RESET ALL",
        "ALTER VIEW v RENAME COLUMN a TO b",
        "ALTER VIEW v SET (security_barrier = true)",
        "ALTER VIEW v ALTER COLUMN a SET DEFAULT 1",
        "ALTER TABLE t ALTER CONSTRAINT c DEFERRABLE INITIALLY DEFERRED",
        "ALTER TABLE t ALTER CONSTRAINT c NO INHERIT",
        "ALTER TABLE t ALTER CONSTRAINT c NOT ENFORCED",
        "ALTER TABLE t SET (fillfactor = 70, toast.autovacuum_enabled = false), RESET (fillfactor)",
        "ALTER TABLE t SET TABLESPACE x",
        "ALTER TABLE t SET ACCESS METHOD DEFAULT",
        "ALTER TABLE t SET UNLOGGED, SET WITHOUT CLUSTER, CLUSTER ON i",
        "ALTER TABLE t REPLICA IDENTITY USING INDEX i",
        "ALTER TABLE t ENABLE ALWAYS TRIGGER g, ENABLE REPLICA RULE r, DISABLE TRIGGER USER",
        "ALTER TABLE t INHERIT u, NO INHERIT v",
        "ALTER TABLE t OF s.ty",
        "ALTER TABLE t NOT OF",
        "ALTER FOREIGN TABLE t OPTIONS (ADD a 'x', SET b 'y', DROP c)",
        "ALTER FOREIGN TABLE t ALTER COLUMN a OPTIONS (SET b 'y')",
        "ALTER INDEX i DEPENDS ON EXTENSION e",
        "ALTER INDEX i NO DEPENDS ON EXTENSION e",
        "ALTER INDEX i ALTER COLUMN 1 SET STATISTICS 100",
        "ALTER INDEX i ATTACH PARTITION j",
        "ALTER MATERIALIZED VIEW v SET TABLESPACE x",
        "ALTER TABLE t ALTER a SET DATA TYPE text COLLATE \"C\" USING a::text",
        "ALTER TABLE t ALTER a SET NOT NULL, ALTER a SET STATISTICS DEFAULT, ALTER b SET STORAGE DEFAULT, ALTER c SET COMPRESSION pglz",
        "ALTER TABLE t ALTER a SET EXPRESSION AS (b + 1), ALTER a DROP EXPRESSION IF EXISTS",
        "ALTER TABLE t ALTER a SET (n_distinct = 5), ALTER a RESET (n_distinct)",
        "ALTER TABLE t ALTER a SET GENERATED ALWAYS SET START WITH 5 RESTART WITH 7 SET CYCLE",
        "ALTER TABLE t ALTER a SET INCREMENT BY 2 SET GENERATED BY DEFAULT RESTART",
        "ALTER TABLE t ALTER a DROP IDENTITY IF EXISTS",
        "ALTER TABLE t ADD CONSTRAINT c UNIQUE USING INDEX i DEFERRABLE",
        "ALTER TABLE t ADD CONSTRAINT c PRIMARY KEY (a, b WITHOUT OVERLAPS)",
        "ALTER TABLE t DETACH PARTITION p FINALIZE",
        "ALTER TABLE t ADD IF NOT EXISTS a int",
        "ALTER TABLE t RENAME CONSTRAINT a TO b",
        "ALTER TABLE t RENAME a TO b",
        "ALTER SEQUENCE s SET LOGGED",
        "ALTER SEQUENCE s AS int MINVALUE 1 NO CYCLE RESTART WITH 5 OWNED BY t.a",
        "ALTER SEQUENCE IF EXISTS s SET SCHEMA x",
        "ALTER SEQUENCE s RENAME TO x",
        "ALTER DEFAULT PRIVILEGES IN SCHEMA s GRANT SELECT ON TABLES TO a",
        "ALTER DOMAIN d ADD CHECK (VALUE > 1)",
        "DROP TYPE IF EXISTS s.a, b CASCADE",
        "DROP ROLE IF EXISTS a, b",
        "DROP USER MAPPING FOR a SERVER s",
        "DROP DATABASE IF EXISTS d WITH (FORCE)",
        "DROP DATABASE d (FORCE)",
        "DROP OWNED BY a, CURRENT_USER CASCADE",
        "DROP AGGREGATE a(int)",
        "DROP RULE r ON t CASCADE",
        "DROP ROUTINE IF EXISTS f(a int, OUT b text), g",
        "DROP STATISTICS s",
        "SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY, ISOLATION LEVEL REPEATABLE READ",
        "SET CONSTRAINTS a, s.b DEFERRED",
        "SET CONSTRAINTS ALL IMMEDIATE",
        "SET TRANSACTION SNAPSHOT 'x'",
        "SET TRANSACTION ISOLATION LEVEL READ COMMITTED, NOT DEFERRABLE",
        "SET ROLE NONE",
        "SET SESSION AUTHORIZATION DEFAULT",
        "SET NAMES 'utf8'",
        "SET LOCAL TIME ZONE INTERVAL '1' HOUR TO MINUTE",
        "SET TIME ZONE LOCAL",
        "SET TIME ZONE -7",
        "SET a.b TO DEFAULT",
        "SET SCHEMA 's'",
        "SET XML OPTION DOCUMENT",
        "COMMENT ON CONSTRAINT c ON DOMAIN d IS NULL",
        "COMMENT ON FUNCTION f(int) IS 'x'",
        "CREATE POLICY p ON t AS RESTRICTIVE FOR UPDATE USING (a)",
        "CREATE INDEX i ON t USING btree (a int4_ops (x = 1) ASC NULLS FIRST, lower(b)) NULLS NOT DISTINCT TABLESPACE x",
        "CREATE SCHEMA s CREATE TABLE t (a int) GRANT SELECT ON t TO a",
        "CREATE SCHEMA AUTHORIZATION a",
        "CREATE DOMAIN d int CONSTRAINT c CHECK (VALUE > 1) NOT NULL DEFAULT 5",
        "CREATE TYPE t AS RANGE (subtype = float8, subtype_diff = f)",
        "CREATE TYPE t (INPUT = f, OUTPUT = g, LIKE = int)",
        "CREATE TYPE t",
        "CREATE TYPE t AS ENUM ()",
        "CREATE RECURSIVE VIEW v (a, b) AS SELECT 1, 2",
        "CREATE TEMPORARY VIEW v AS VALUES (1)",
        "CREATE LOCAL TEMPORARY SEQUENCE IF NOT EXISTS s",
        "CREATE MATERIALIZED VIEW v (a) USING heap WITH (fillfactor = 70) TABLESPACE x AS SELECT 1 WITH DATA",
        "GRANT CREATE ON FOREIGN DATA WRAPPER w TO a; GRANT SET ON PARAMETER a.b TO c",
        "CREATE USER MAPPING IF NOT EXISTS FOR CURRENT_USER SERVER s OPTIONS (user 'a', password 'b')",
        "ALTER USER MAPPING FOR a SERVER s OPTIONS (SET password 'b')",
        "ALTER DOMAIN d SET DEFAULT 1 + 2",
        "ALTER DOMAIN d DROP CONSTRAINT IF EXISTS c CASCADE",
        "ALTER DOMAIN d VALIDATE CONSTRAINT c",
        "ALTER DOMAIN d OWNER TO CURRENT_USER",
        "ALTER DOMAIN d DROP NOT NULL",
        "ALTER DEFAULT PRIVILEGES FOR ROLE a, b IN SCHEMA s REVOKE GRANT OPTION FOR ALL ON TABLES FROM c CASCADE",
        "COMMENT ON CONSTRAINT c ON t IS NULL",
        "COMMENT ON FUNCTION f(int, text) IS 'x'",
        "COMMENT ON AGGREGATE a(*) IS 'x'",
        "CREATE AGGREGATE a (int) (SFUNC = f, STYPE = int[], SORTOP = <, INITCOND = '{}')",
        "CREATE OPERATOR === (LEFTARG = int, RIGHTARG = int, FUNCTION = f, COMMUTATOR = OPERATOR(s.===), HASHES)",
        "CREATE TRIGGER g AFTER INSERT ON t REFERENCING NEW TABLE AS n FOR EACH STATEMENT EXECUTE FUNCTION f()",
        "CREATE TABLE p PARTITION OF t FOR VALUES WITH (MODULUS 4, REMAINDER 0)",
        "ALTER TABLE t ALTER COLUMN a SET STATISTICS 100, ALTER COLUMN b SET STORAGE EXTERNAL, CLUSTER ON i, SET (fillfactor = 70)",
        "ALTER TYPE t ADD ATTRIBUTE a int CASCADE, DROP ATTRIBUTE IF EXISTS b, ALTER ATTRIBUTE c TYPE text",
        "ALTER TABLE s.t SET SCHEMA u; ALTER VIEW v RENAME TO w",
        "CREATE OPERATOR s.=== (LEFTARG = int, RIGHTARG = int, FUNCTION = s.f)",
        "COMMENT ON OPERATOR === (int, int) IS 'x'",
        "ALTER ROLE a VALID UNTIL 'infinity' PASSWORD NULL",
    });
    try expectInvalid(&.{.postgres}, &.{
        "GRANT SELECT ON t ^a",
        "GRANT SELECT ON ^TABLE TO a",
        "GRANT admin TO a WITH ADMIN ^MAYBE",
        "REVOKE SELECT ON t ^TO a",
        "CREATE USER MAPPING FOR a ^OPTIONS (x 'y')",
        "CREATE USER MAPPING FOR a SERVER s OPTIONS (^)",
        "ALTER USER MAPPING FOR a SERVER s^",
        "ALTER DOMAIN d ^TYPE int",
        "ALTER DOMAIN d ADD CONSTRAINT c ^UNIQUE",
        "ALTER DEFAULT PRIVILEGES ^SELECT ON TABLES TO a",
        "ALTER DEFAULT PRIVILEGES GRANT SELECT ON ^TABLE TO a",
        "ALTER DEFAULT PRIVILEGES IN ^SCHEME s GRANT SELECT ON TABLES TO a",
        "ALTER GROUP ^ADD USER a",
        "ALTER GROUP g ^ADD a",
        "ALTER SYSTEM ^a = 1",
        "COMMENT ON ^TABEL t IS 'x'",
        "COMMENT ON TABLE t ^'x'",
        "COMMENT ON FUNCTION f(int)^",
        "COMMENT ON COLUMN t.a IS ^5",
        "CREATE TABLE p PARTITION OF t FOR VALUES WITH (^FOO 4)",
        "CREATE TABLE t (a int, CONSTRAINT c ^)",
        "CREATE FOREIGN TABLE t (a int)^",
        "CREATE AGGREGATE ^(int) (SFUNC = f)",
        "CREATE OPERATOR === ^LEFTARG",
        "CREATE TRIGGER g AFTER INSERT ON t ^DEFERRABLE FOR EACH ROW EXECUTE FUNCTION f()",
        "CREATE TRANSFORM FOR int LANGUAGE ^(FROM SQL WITH FUNCTION f(internal))",
        "CREATE ROLE a PASSWORD ^b",
        "SET TIME ^ZON 'UTC'",
        "SET SESSION CHARACTERISTICS ^TRANSACTION READ ONLY",
        "VACUUM (FULL^",
        "NOTIFY^",
        "COMMENT ON FUNCTION f(int) ^AS 'x'",
        "ALTER TABLE t ADD CONSTRAINT c ^a",
        "CREATE OPERATOR ^a (LEFTARG = int)",
        "COMMENT ON TABLE t^",
    });
}

test "rarer statements of MySQL" {
    try expectValid(&.{.mysql}, &.{
        "GRANT SELECT, INSERT (a, b) ON d.* TO 'a'@'%', b WITH GRANT OPTION",
        "GRANT r1, r2 TO a, b WITH ADMIN OPTION",
        "REVOKE ALL PRIVILEGES, GRANT OPTION FROM a",
        "RENAME USER a TO b",
        "CREATE USER IF NOT EXISTS 'a'@'%' IDENTIFIED BY 'x' DEFAULT ROLE r",
        "DROP USER IF EXISTS a, b",
        "START REPLICA",
        "STOP REPLICA",
        "SET PASSWORD FOR a = 'x'",
        "SET ROLE ALL EXCEPT a",
        "SET NAMES utf8mb4 COLLATE utf8mb4_bin, @a = 1",
        "SET NAMES DEFAULT",
        "SET CHARACTER SET 'utf8mb4'",
        "SET SESSION TRANSACTION ISOLATION LEVEL READ UNCOMMITTED, READ ONLY",
        "SET TRANSACTION READ WRITE",
        "SET GLOBAL a = 1, @@session.b = 2, @c := 3, PERSIST d = ON",
        "CREATE PROCEDURE p(IN a INT) BEGIN SELECT 1; END",
        "CREATE FUNCTION f(a INT) RETURNS INT DETERMINISTIC RETURN a + 1",
        "CREATE EVENT e ON SCHEDULE EVERY 1 DAY DO SELECT 1",
        "CREATE DATABASE d DEFAULT COLLATE = utf8mb4_bin ENCRYPTION = 'Y'",
        "ALTER DATABASE d READ ONLY = 1",
        "ALTER SCHEMA CHARACTER SET utf8mb4 COLLATE utf8mb4_bin",
        "ALTER VIEW v (a, b) AS SELECT 1, 2 WITH LOCAL CHECK OPTION",
        "ALTER DEFINER = CURRENT_USER() SQL SECURITY DEFINER VIEW v AS SELECT 1",
        "ALTER USER a IDENTIFIED BY 'x'",
        "ALTER EVENT e DISABLE",
        "ALTER TABLE t",
        "CREATE TABLE t (a INT, CONSTRAINT c CHECK (a > 1) NOT ENFORCED, CONSTRAINT PRIMARY KEY (a), CONSTRAINT u UNIQUE KEY k USING BTREE (a) KEY_BLOCK_SIZE = 8 INVISIBLE)",
        "CREATE TABLE t (a INT COLUMN_FORMAT FIXED STORAGE DISK, b INT ENGINE_ATTRIBUTE = '{}', c GEOMETRY NOT NULL SRID 4326)",
        "CREATE TABLE t (a INT CONSTRAINT c CHECK (a > 1) ENFORCED, b INT CHECK (b), c INT AS (a + 1) VIRTUAL NOT NULL)",
        "CREATE TABLE t (a VARCHAR(10) CHARSET utf8mb4 BINARY, b CHAR BYTE, c NATIONAL VARCHAR(5), d LONG, e SET('a', 'b') CHARACTER SET latin1, f BIT(3) DEFAULT b'101')",
        "CREATE TABLE t (a DATETIME(6) DEFAULT CURRENT_TIMESTAMP(6) ON UPDATE CURRENT_TIMESTAMP(6), b DATE DEFAULT (curdate()), c INT DEFAULT -1, d BOOL DEFAULT TRUE)",
        "CREATE TABLE t (a INT) TABLESPACE x STORAGE DISK ENGINE InnoDB UNION = (a, b)",
        "CREATE TABLE t (a INT) TABLESPACE = x, ROW_FORMAT = DYNAMIC, STATS_PERSISTENT = 1, DATA DIRECTORY = '/x'",
        "CREATE TABLE t (a INT) UNION = ()",
        "CREATE TABLE t (a INT) PARTITION BY RANGE (a) SUBPARTITION BY HASH (a) SUBPARTITIONS 2 (PARTITION p VALUES LESS THAN (1) (SUBPARTITION s0, SUBPARTITION s1 ENGINE = InnoDB))",
        "CREATE TABLE t (a INT) PARTITION BY KEY ALGORITHM = 2 (a) PARTITIONS 3",
        "CREATE TABLE t (a INT) PARTITION BY KEY () PARTITIONS 3",
        "CREATE TABLE t (a INT) IGNORE SELECT 1 AS a",
        "CREATE TABLE t (LIKE u)",
        "CREATE TABLE t (SPATIAL INDEX (g), FULLTEXT KEY f (a, b), UNIQUE (a DESC), FOREIGN KEY k (a) REFERENCES u (a) MATCH FULL ON DELETE RESTRICT)",
        "CREATE SPATIAL INDEX i ON t (g) COMMENT 'x' VISIBLE",
        "CREATE INDEX i USING HASH ON t (a, (b + 1) DESC) LOCK = SHARED",
        "CREATE SPATIAL REFERENCE SYSTEM 4120 NAME 'x'",
        "ALTER TABLE t ADD PARTITION PARTITIONS 2",
        "ALTER TABLE t ADD PARTITION (PARTITION p VALUES LESS THAN MAXVALUE)",
        "ALTER TABLE t DROP PARTITION p, q",
        "ALTER TABLE t ALTER CHECK c NOT ENFORCED, ALTER INDEX i INVISIBLE, ALTER COLUMN a SET INVISIBLE, ALTER b DROP DEFAULT",
        "ALTER TABLE t DROP CHECK c, DROP CONSTRAINT d, DROP KEY i, DROP COLUMN a, DROP b",
        "ALTER TABLE t ALTER CONSTRAINT c ENFORCED",
        "ALTER TABLE t RENAME COLUMN a TO b, RENAME KEY c TO d, RENAME AS u",
        "ALTER TABLE t DISCARD PARTITION p, q TABLESPACE",
        "ALTER TABLE t IMPORT PARTITION ALL TABLESPACE",
        "ALTER TABLE t COALESCE PARTITION 2",
        "ALTER TABLE t COALESCE PARTITION LOCAL 2",
        "ALTER TABLE t EXCHANGE PARTITION p WITH TABLE u WITHOUT VALIDATION",
        "ALTER TABLE t TRUNCATE PARTITION ALL",
        "ALTER TABLE t CHECK PARTITION p, q QUICK",
        "ALTER TABLE t REBUILD PARTITION NO_WRITE_TO_BINLOG p",
        "ALTER TABLE t REORGANIZE PARTITION",
        "ALTER TABLE t ENABLE KEYS, FORCE, LOCK = NONE, ALGORITHM INPLACE",
        "ALTER TABLE t DISCARD TABLESPACE",
        "ALTER TABLE t ORDER BY a DESC, b",
        "ALTER TABLE t ADD a INT FIRST, ADD UNIQUE INDEX i (a), ADD CONSTRAINT FOREIGN KEY (a) REFERENCES u (b)",
        "ALTER TABLE t ADD INDEX i (a) PARTITION BY HASH (a) PARTITIONS 2",
        "ALTER TABLE t WITH VALIDATION",
        "DROP TABLES a, b RESTRICT",
        "DROP TEMPORARY TABLE IF EXISTS a",
        "DROP INDEX i ON t ALGORITHM = INPLACE LOCK = NONE",
        "DROP PREPARE s",
        "DROP DATABASE IF EXISTS d",
        "DROP PROCEDURE IF EXISTS d.p",
        "COMMIT WORK AND NO CHAIN NO RELEASE",
        "ROLLBACK AND CHAIN",
        "ROLLBACK RELEASE",
        "BEGIN WORK",
        "START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY",
        "DESCRIBE t a",
        "SET DEFAULT ROLE ALL TO 'a'@'localhost', b",
        "SET ROLE ALL EXCEPT a, b",
        "SET RESOURCE GROUP g FOR 1, 2",
        "SET PASSWORD FOR 'a'@'%' = 'x' REPLACE 'y' RETAIN CURRENT PASSWORD",
        "ALTER USER USER() IDENTIFIED BY 'x'",
        "ALTER USER CURRENT_USER() IDENTIFIED BY 'x'",
        "GRANT PROXY ON 'a'@'%' TO 'b'@'%' WITH GRANT OPTION",
        "CREATE USER 'a'@127.0.0.1 IDENTIFIED BY 'x', b@my.example REQUIRE SSL",
        "CREATE FUNCTION f () RETURNS INT COMMENT 'x' LANGUAGE SQL DETERMINISTIC RETURN 1",
        "CREATE FUNCTION f RETURNS STRING SONAME 'x.so'",
        "CREATE PROCEDURE p (IN a INT, OUT b VARCHAR(10) CHARACTER SET utf8mb4, INOUT c DECIMAL(10, 2)) SELECT 1",
        "CREATE EVENT IF NOT EXISTS e ON SCHEDULE EVERY 1 DAY STARTS '2030-01-01' ENDS '2031-01-01' ON COMPLETION PRESERVE DISABLE COMMENT 'x' DO SELECT 1",
        "CREATE EVENT e ON SCHEDULE AT CURRENT_TIMESTAMP + INTERVAL 1 HOUR DO SELECT 1",
        "CREATE DEFINER = CURRENT_USER() SQL SECURITY DEFINER VIEW v AS SELECT 1",
        "CREATE TABLE t (a INT) PARTITION BY RANGE (a) SUBPARTITION BY HASH (a) SUBPARTITIONS 2 (PARTITION p VALUES LESS THAN (10) (SUBPARTITION x, SUBPARTITION y))",
        "CREATE TABLE t (a INT) PARTITION BY LIST (a) (PARTITION p VALUES IN (1, 2), PARTITION q VALUES IN (NULL))",
        "ALTER TABLE t ADD CONSTRAINT c CHECK (a > 1) NOT ENFORCED, ALTER CHECK c ENFORCED, DROP CHECK c",
        "PREPARE s FROM 'SELECT 1'",
        "DROP SPATIAL REFERENCE SYSTEM IF EXISTS 4120",
        "SET @a = 1, @@session.b = 2, GLOBAL c = 3, PERSIST d = 4",
    });
    try expectInvalid(&.{.mysql}, &.{
        "CREATE USER IDENTIFIED ^BY 'x'",
        "CREATE USER a IDENTIFIED ^'x'",
        "CREATE USER a IDENTIFIED BY^",
        "CREATE USER a ^IDENTIFED BY 'x'",
        "ALTER USER a IDENTIFIED ^AS 'x'",
        "GRANT SELECT ON t ^FROM a",
        "GRANT SELECT ON d. ^TO a",
        "GRANT SELECT ON t TO a ^WHIT GRANT OPTION",
        "GRANT PROXY ^TO a",
        "REVOKE SELECT ON t ^TO a",
        "RENAME USER a ^b",
        "SET ROLE^",
        "SET DEFAULT ROLE ^TO a",
        "SET PASSWORD FOR a ^'x'",
        "PREPARE s ^'SELECT 1'",
        "PREPARE s FROM^",
        "CREATE EVENT e ^DO SELECT 1",
        "CREATE EVENT e ON SCHEDULE ^DAILY DO SELECT 1",
        "CREATE EVENT e ON SCHEDULE EVERY 1 DAY^",
        "CREATE EVENT e ON SCHEDULE EVERY 1 DAY DO^",
        "ALTER EVENT e^",
        "CREATE FUNCTION f () RETURN ^1",
        "CREATE FUNCTION f (a^) RETURNS INT RETURN 1",
        "CREATE FUNCTION f () RETURNS INT^",
        "CREATE PROCEDURE p (IN a INT ^SELECT 1",
        "CREATE PROCEDURE p () COMMENT ^x SELECT 1",
        "CREATE DEFINER = ^1 VIEW v AS SELECT 1",
        "CREATE ALGORITHM = ^FAST VIEW v AS SELECT 1",
        "CREATE SQL SECURITY ^OWNER VIEW v AS SELECT 1",
        "CREATE SERVER^",
        "CREATE TABLE t (a INT) PARTITION BY LIST (a) (PARTITION p VALUES ^(1))",
        "CREATE TABLE t (a INT) PARTITION BY LIST (a) (PARTITION p VALUES IN (1)^",
        "CREATE SPATIAL REFERENCE SYSTEM ^x NAME 'y'",
        "DROP USER^",
        "DROP SERVER^",
        "ALTER TABLE t ADD CONSTRAINT c ^a",
        "CREATE TABLE t (a DECIMAL(^x))",
    });
}

test "rarer statements of MariaDB" {
    try expectValid(&.{.mysql}, &.{
        "CREATE SEQUENCE IF NOT EXISTS s START WITH 1 INCREMENT BY 2 MINVALUE = 1 NOMAXVALUE CACHE 10 NOCYCLE ENGINE = InnoDB",
        "CREATE TEMPORARY SEQUENCE s",
        "ALTER SEQUENCE IF EXISTS s RESTART WITH 5 MAXVALUE 10",
        "ALTER SEQUENCE s RESTART 50",
        "ALTER SEQUENCE s RESTART",
        "ALTER SEQUENCE s INCREMENT 2 NO MAXVALUE",
        "DROP SEQUENCE IF EXISTS s, u",
        "CREATE TABLE t (a INT DEFAULT NEXT VALUE FOR s, b INT DEFAULT nextval(s), c UUID DEFAULT uuid(), d INT CHECK (d > 1))",
        "CREATE TABLE t (a INT, s TIMESTAMP(6) GENERATED ALWAYS AS ROW START, e TIMESTAMP(6) GENERATED ALWAYS AS ROW END, PERIOD FOR SYSTEM_TIME (s, e)) WITH SYSTEM VERSIONING",
        "CREATE TABLE t (a INT, PERIOD FOR p (s, e), UNIQUE (a, p WITHOUT OVERLAPS))",
        "CREATE TABLE t (a VARCHAR(50) COMPRESSED, b INT INVISIBLE, INDEX i (a) IGNORED, VECTOR INDEX (v) M = 8 DISTANCE = cosine)",
        "CREATE TABLE t (a INT) PARTITION BY SYSTEM_TIME INTERVAL 1 MONTH (PARTITION p HISTORY, PARTITION q CURRENT)",
        "CREATE TABLE t (a INT) PARTITION BY SYSTEM_TIME LIMIT 1000 PARTITIONS 3",
        "ALTER TABLE t ADD SYSTEM VERSIONING, DROP SYSTEM VERSIONING",
        "ALTER TABLE t ADD PERIOD FOR p (s, e)",
        "ALTER TABLE IF EXISTS t WAIT 5 ADD COLUMN IF NOT EXISTS a INT",
        "ALTER ONLINE TABLE t NOWAIT DROP COLUMN IF EXISTS a",
        "ALTER IGNORE TABLE t ADD INDEX IF NOT EXISTS i (a)",
        "ALTER TABLE t ALTER INDEX i NOT IGNORED",
        "ALTER TABLE t RENAME INDEX IF EXISTS i TO j",
        "ALTER TABLE t CONVERT PARTITION p TO TABLE u",
        "ALTER TABLE t CONVERT TABLE u TO PARTITION p VALUES LESS THAN (5)",
        "BEGIN NOT ATOMIC SELECT 1; END",
        "SET STATEMENT max_statement_time = 1 FOR SELECT 1",
        "SET ROLE r",
        "CREATE TABLE IF NOT EXISTS t (a INT) REPLACE SELECT 1 AS a",
        "CREATE DATABASE d COMMENT 'x'",
        "CREATE AGGREGATE FUNCTION f(a INT) RETURNS INT BEGIN RETURN 1; END",
        "CREATE UNIQUE INDEX IF NOT EXISTS i ON t (a)",
        "DROP INDEX IF EXISTS i ON t",
        "TRUNCATE TABLE t",
        "CREATE ROLE r WITH ADMIN CURRENT_USER",
        "CREATE PACKAGE BODY IF NOT EXISTS d.p AS a INT; END",
        "SET STATEMENT max_statement_time = 1, a.b = 2 FOR SELECT 1",
        "SET DEFAULT ROLE r FOR 'a'@'%'",
        "CREATE TABLE t (a INT) WITH SYSTEM VERSIONING PARTITION BY SYSTEM_TIME INTERVAL 1 MONTH (PARTITION p HISTORY, PARTITION q CURRENT)",
        "CREATE FUNCTION f (a INT DEFAULT 1) RETURNS INT RETURN a",
        "GRANT SELECT ON t TO a IDENTIFIED BY 'x', b WITH MAX_USER_CONNECTIONS 5",
    });
    try expectInvalid(&.{.mysql}, &.{
        "CREATE SEQUENCE START ^1",
        "CREATE SEQUENCE s START ^x",
        "ALTER SEQUENCE s^",
        "CREATE ROLE r WITH ^ADMN u",
        "SET STATEMENT a ^1 FOR SELECT 1",
    });
}

test "rarer statements of SQLite" {
    try expectValid(&.{.sqlite}, &.{
        "CREATE TABLE t (a INT REFERENCES u (b) MATCH FULL ON DELETE SET NULL ON INSERT CASCADE NOT DEFERRABLE INITIALLY IMMEDIATE)",
        "CREATE TABLE t (a, FOREIGN KEY (a) REFERENCES u DEFERRABLE INITIALLY DEFERRED)",
        "CREATE TABLE t (a CONSTRAINT c CHECK (a > 1) CONSTRAINT d UNIQUE ON CONFLICT ROLLBACK, b GENERATED ALWAYS AS (a) VIRTUAL)",
        "CREATE TABLE IF NOT EXISTS main.t AS SELECT 1",
        "CREATE TEMP VIEW IF NOT EXISTS v (a, b) AS SELECT 1, 2",
        "ANALYZE main.t",
        "REINDEX t",
        "DETACH DATABASE x",
        "DETACH x",
        "VACUUM main",
        "SAVEPOINT 'x'",
        "ROLLBACK TRANSACTION TO x",
        "RELEASE x",
        "BEGIN DEFERRED TRANSACTION",
        "PRAGMA a(1)",
        "PRAGMA main.a = -1",
        "ALTER TABLE main.t RENAME a TO b",
        "ALTER TABLE t DROP a",
        "ALTER TABLE t ADD COLUMN a INT NOT NULL DEFAULT 1 REFERENCES u",
        "DROP VIEW IF EXISTS main.v",
        "DROP TRIGGER g",
        "CREATE TRIGGER IF NOT EXISTS main.g INSTEAD OF DELETE ON v BEGIN DELETE FROM t WHERE a = old.a; INSERT INTO t VALUES (1); END",
        "CREATE UNIQUE INDEX IF NOT EXISTS main.i ON t (a, b COLLATE NOCASE DESC)",
        "ATTACH 'x' AS y",
        "COMMIT TRANSACTION",
        "END",
    });
}

test "rarer statements of ClickHouse" {
    try expectValid(&.{.clickhouse}, &.{
        "REPLACE TABLE t (a Int8) ENGINE = Memory",
        "CREATE OR REPLACE TABLE t (a Int8) ENGINE = Memory",
        "CREATE TEMPORARY TABLE t (a Int8)",
        "ALTER USER u RENAME TO v",
        "ALTER ROLE r SETTINGS a = 1",
        "DROP USER IF EXISTS u",
        "DROP ROW POLICY p ON t",
        "GRANT r TO u",
        "REVOKE INSERT ON t FROM u",
        "CREATE USER u IDENTIFIED WITH plaintext_password BY 'x' DEFAULT ROLE r",
        "CREATE UNIQUE INDEX IF NOT EXISTS i ON t (a) TYPE minmax GRANULARITY 2",
        "CREATE INDEX i ON d.t a TYPE minmax",
        "CREATE VIEW v (a Int8, b String) AS SELECT 1, 'x'",
        "CREATE MATERIALIZED VIEW v REFRESH EVERY 1 HOUR OFFSET 5 MINUTE DEPENDS ON u APPEND TO t (a Int8) AS SELECT 1",
        "CREATE MATERIALIZED VIEW v TO t DEFINER = u SQL SECURITY DEFINER AS SELECT 1",
        "CREATE MATERIALIZED VIEW v (a Int8) ENGINE = Memory POPULATE AS SELECT 1",
        "CREATE WINDOW VIEW v TO t INNER ENGINE = Memory WATERMARK = ASCENDING AS SELECT 1 GROUP BY tumble(a, INTERVAL 1 DAY)",
        "CREATE TABLE t (a Int8, FOREIGN KEY (a) REFERENCES u (b)) ENGINE = Memory",
        "CREATE TABLE t UUID '61f0c404-5cb3-11e7-907b-a6006ad3dba0' (a Int8, CONSTRAINT c ASSUME a > 1) ENGINE = MergeTree ORDER BY a",
        "CREATE TABLE t CLONE AS u",
        "CREATE TABLE t EMPTY AS SELECT 1",
        "CREATE TABLE t AS numbers(5)",
        "CREATE TABLE t (a Int8) ENGINE = MergeTree ORDER BY a TTL b + INTERVAL 1 DAY GROUP BY a SET c = max(c), d + INTERVAL 1 DAY RECOMPRESS CODEC(ZSTD(1))",
        "CREATE TABLE t (a Int8) ENGINE = MergeTree ORDER BY a TTL b + INTERVAL 1 DAY DELETE WHERE a = 1",
        "CREATE DATABASE IF NOT EXISTS d ON CLUSTER c ENGINE = Memory COMMENT 'x'",
        "CREATE DICTIONARY d (a UInt64 DEFAULT 0) PRIMARY KEY a SOURCE(CLICKHOUSE(TABLE 't')) LAYOUT(FLAT()) LIFETIME(MIN 0 MAX 1)",
        "ALTER TABLE t MODIFY COLUMN a REMOVE TTL",
        "ALTER TABLE t MODIFY COLUMN a MODIFY SETTING x = 1",
        "ALTER TABLE t MODIFY COLUMN a RESET SETTING x, y",
        "ALTER TABLE t ALTER COLUMN a TYPE Int8 AFTER b",
        "ALTER TABLE t MODIFY COLUMN IF EXISTS a Int8 DEFAULT 1 FIRST",
        "ALTER TABLE t RENAME COLUMN IF EXISTS a TO b",
        "ALTER TABLE t COMMENT COLUMN IF EXISTS a 'x'",
        "ALTER TABLE t ADD INDEX IF NOT EXISTS i a TYPE minmax GRANULARITY 1 AFTER j",
        "ALTER TABLE t ADD CONSTRAINT IF NOT EXISTS c CHECK a > 1",
        "ALTER TABLE t ADD PROJECTION IF NOT EXISTS p (SELECT a ORDER BY b) FIRST",
        "ALTER TABLE t CLEAR COLUMN a IN PARTITION 'x'",
        "ALTER TABLE t MATERIALIZE INDEX i IN PARTITION ID 'x'",
        "ALTER TABLE t RESET SETTING a, b",
        "ALTER TABLE t ADD STATISTICS IF NOT EXISTS a, b TYPE tdigest, uniq",
        "ALTER TABLE t MODIFY STATISTICS a TYPE tdigest",
        "ALTER TABLE t DROP STATISTICS IF EXISTS a",
        "ALTER TABLE t MATERIALIZE STATISTICS a",
        "ALTER TABLE t MODIFY ORDER BY (a, b)",
        "ALTER TABLE t MODIFY SAMPLE BY a",
        "ALTER TABLE t REMOVE SAMPLE BY",
        "ALTER TABLE t REMOVE TTL",
        "ALTER TABLE t MODIFY COMMENT 'x'",
        "ALTER TABLE t MODIFY QUERY SELECT 1",
        "ALTER TABLE t DELETE IN PARTITION 'x' WHERE a = 1",
        "ALTER TABLE t DETACH PARTITION ALL",
        "ALTER TABLE t DROP DETACHED PARTITION 'x'",
        "ALTER TABLE t ATTACH PARTITION 'x' FROM u",
        "ALTER TABLE t REPLACE PARTITION 'x' FROM u",
        "ALTER TABLE t MOVE PARTITION 'x' TO TABLE u",
        "ALTER TABLE t MOVE PART 'x' TO DISK 'y'",
        "ALTER TABLE t FREEZE PARTITION 'x' WITH NAME 'y'",
        "ALTER TABLE t FREEZE",
        "ALTER TABLE t UNFREEZE WITH NAME 'y'",
        "ALTER TABLE t FETCH PARTITION 'x' FROM '/y'",
        "ALTER TABLE t MATERIALIZE TTL",
        "ALTER TABLE t APPLY DELETED MASK",
        "ALTER TABLE t FORGET PARTITION 'x'",
        "ALTER TABLE t ADD COLUMN a Int8, DROP COLUMN b SETTINGS mutations_sync = 1",
        "ALTER TABLE t (ADD COLUMN a Int8), (DROP COLUMN b)",
        "DROP TABLE a, b NO DELAY",
        "DROP VIEW v SYNC",
        "DROP TEMPORARY TABLE t",
        "DROP DATABASE d",
        "GRANT CURRENT GRANTS(SELECT ON d.*, INSERT ON d.t) TO u",
        "REVOKE ALL FROM ALL EXCEPT a, b",
        "GRANT ON CLUSTER c r1, r2 TO u WITH ADMIN OPTION",
        "GRANT SELECT(a, b) ON d.t TO 'u' WITH GRANT OPTION WITH REPLACE OPTION",
        "CREATE ROW POLICY p ON d.t, q ON d.u FOR SELECT USING a = 1 TO ALL",
        "DROP ROW POLICY IF EXISTS p ON d.t, q ON d.u",
        "CREATE VIEW v (a Int8) COMMENT 'x' AS SELECT 1",
        "CREATE MATERIALIZED VIEW v TO t (a Int8) DEFINER = u SQL SECURITY DEFINER AS SELECT 1 AS a",
        "CREATE MATERIALIZED VIEW v REFRESH EVERY 1 HOUR OFFSET 5 MINUTE APPEND TO t EMPTY AS SELECT 1 AS a",
        "CREATE DICTIONARY d (a UInt64 DEFAULT 0 HIERARCHICAL, b String DEFAULT '' EXPRESSION upper(c), s Date, e Date) PRIMARY KEY a SOURCE(CLICKHOUSE(TABLE 't')) LAYOUT(RANGE_HASHED(range_lookup_strategy 'max')) LIFETIME(MIN 1 MAX 10) RANGE(MIN s MAX e) SETTINGS(format_csv_allow_single_quotes = 1) COMMENT 'x'",
        "CREATE TABLE t (a Int8 EPHEMERAL COMMENT 'x', b String COLLATE binary, c DOUBLE PRECISION, d Int8 STATISTICS(tdigest), PRIMARY KEY (a)) ENGINE = Memory",
        "CREATE TABLE t (a Date, b Int8) ENGINE = MergeTree ORDER BY a TTL a + INTERVAL 1 DAY RECOMPRESS CODEC(ZSTD(3)), a + INTERVAL 1 MONTH GROUP BY a SET b = max(b), a + INTERVAL 1 YEAR DELETE WHERE b = 1",
        "ALTER TABLE t MODIFY SETTING a = 1, b = 'x'",
        "ALTER TABLE t REPLACE PARTITION '1' FROM u",
        "ALTER TABLE t ATTACH PARTITION ID '1' FROM u",
        "ALTER TABLE t MOVE PARTITION '1' TO TABLE d.u",
        "ALTER TABLE t FREEZE PARTITION '1' WITH NAME 'x'",
        "ALTER TABLE t FETCH PARTITION '1' FROM '/x'",
        "ALTER TABLE t MATERIALIZE COLUMN a IN PARTITION '1'",
        "CREATE ROW POLICY OR REPLACE p ON CLUSTER c ON d.t USING 1 TO ALL",
        "DROP TABLE a PARALLEL WITH DROP TABLE b",
        "ALTER ROW POLICY IF EXISTS p ON t USING a = 1 TO ALL",
        "CREATE TABLE t (a Date, b Int8, c Int8) ENGINE = MergeTree ORDER BY (a, b) TTL a + INTERVAL 1 DAY GROUP BY a, b SET c = max(c), b = 1",
        "ALTER TABLE t DETACH PART 'x', DROP DETACHED PARTITION '1'",
        "ALTER TABLE t UNFREEZE PARTITION '1' WITH NAME 'x'",
        "ALTER TABLE t ADD STATISTICS a, b TYPE tdigest, uniq",
        "CREATE WINDOW VIEW v TO t WATERMARK = ASCENDING AS SELECT 1 GROUP BY tumble(a, INTERVAL 1 DAY)",
    });
    try expectInvalid(&.{.clickhouse}, &.{
        "CREATE USER u ^IDENTIFED BY 'x'",
        "GRANT SELECT ON d.* ^FROM u",
        "GRANT SELECT ON d.* TO u WITH ^GRANTS OPTION",
        "CREATE ROW POLICY p ^FOR SELECT USING 1",
        "DROP ROW POLICY p^",
        "CREATE DICTIONARY d (a UInt64 ^DEFALT 1) PRIMARY KEY a",
        "CREATE DICTIONARY d (a UInt64) PRIMARY KEY a SOURCE^",
        "CREATE DICTIONARY d (a UInt64) PRIMARY KEY a SOURCE(^)",
        "CREATE DICTIONARY d (a UInt64) PRIMARY KEY a LIFETIME(MIN^)",
        "CREATE DICTIONARY d (a UInt64) PRIMARY KEY a LAYOUT(FLAT()^",
        "CREATE VIEW v ^TO t AS SELECT 1",
        "CREATE MATERIALIZED VIEW v REFRESH ^SOMETIMES AS SELECT 1",
        "CREATE MATERIALIZED VIEW v TO t^",
        "CREATE TABLE t (a Int8 CODEC^) ENGINE = Memory",
        "CREATE TABLE t (a Int8, CONSTRAINT c ^a > 1) ENGINE = Memory",
        "CREATE TABLE t (a Int8, INDEX i a TYPE^) ENGINE = Memory",
        "CREATE TABLE t (a Int8, PROJECTION p ^SELECT a) ENGINE = Memory",
        "CREATE TABLE t (a Int8) ENGINE = MergeTree ORDER BY a TTL a TO ^TAPE 'x'",
        "CREATE TABLE t (a Int8) ENGINE = MergeTree ORDER BY a TTL a RECOMPRESS ^ZSTD",
        "ALTER TABLE t MODIFY SETTING a ^1",
        "ALTER TABLE t DROP PARTITION^",
        "ALTER TABLE t MOVE PARTITION '1' ^DISK 'x'",
        "ALTER TABLE t REPLACE PARTITION '1' ^u",
        "ALTER TABLE t ADD INDEX i a ^minmax",
        "ALTER TABLE t RENAME COLUMN a ^b",
        "ALTER USER u ^FOO",
        "RENAME TABLE a ^b",
        "DROP TABLE a PARALLEL ^DROP TABLE b",
        "ALTER ROW POLICY p ^USING 1",
        "CREATE WINDOW VIEW v^",
        "CREATE DICTIONARY d (a ^) PRIMARY KEY a",
        "ALTER TABLE t ADD COLUMN a Int8 ^FOO",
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
    try expectValid(&.{.postgres}, &.{
        "GRANT \x01 ON t TO \x01; GRANT SELECT ON \x01 TO a \x01; REVOKE \x01 FROM \x01",
        "CREATE USER MAPPING FOR \x01 SERVER \x01 OPTIONS (\x01, a \x01)",
        "CREATE ROLE \x01 WITH \x01 PASSWORD \x01; ALTER ROLE \x01 \x01",
        "CREATE AGGREGATE \x01 (\x01) (\x01, SFUNC = \x01); CREATE OPERATOR \x01 (LEFTARG = \x01)",
        "ALTER DOMAIN \x01 \x01; ALTER DEFAULT PRIVILEGES \x01 GRANT SELECT ON TABLES TO a",
        "COMMENT ON \x01 t IS \x01; SET \x01 = \x01; SET LOCAL a TO \x01",
    });
    try expectValid(&.{.mysql}, &.{
        "CREATE USER \x01 IDENTIFIED BY \x01 \x01; GRANT \x01 ON \x01.\x01 TO \x01@'%'",
        "GRANT SELECT ON d.* TO \x01; REVOKE \x01 ON t FROM \x01; DROP USER \x01",
        "CREATE EVENT \x01 ON SCHEDULE \x01 DO SELECT 1; CREATE EVENT e ON SCHEDULE EVERY \x01 DAY \x01 DO \x01",
        "CREATE FUNCTION \x01 (\x01) RETURNS \x01 RETURN \x01; CREATE PROCEDURE p (\x01) \x01",
        "CREATE SEQUENCE s \x01 START \x01; SET \x01 = \x01; PREPARE s FROM \x01",
    });
    try expectValid(&.{.clickhouse}, &.{
        "CREATE USER \x01 \x01; GRANT \x01 ON \x01.* TO \x01; REVOKE \x01 FROM \x01",
        "CREATE ROW POLICY \x01 ON \x01 \x01; DROP ROLE \x01",
        "CREATE DICTIONARY \x01 (\x01, a \x01) PRIMARY KEY \x01 SOURCE(\x01) LAYOUT(\x01()) LIFETIME(\x01)",
        "CREATE \x01 VIEW v \x01 AS SELECT \x01; CREATE MATERIALIZED VIEW v \x01 TO \x01 \x01 AS SELECT 1",
        "ALTER TABLE t \x01 PARTITION \x01; ALTER TABLE t MODIFY TTL \x01 \x01; ALTER TABLE t MODIFY SETTING a = \x01",
    });
    try expectValid(&.{.sqlite}, &.{
        "PRAGMA \x01 = \x01; ATTACH \x01 AS \x01; INSERT INTO t (\x01) VALUES (\x01) ON CONFLICT \x01 DO UPDATE SET \x01",
    });
    try expectValid(&.{.postgres}, &.{
        "GRANT \x01 ON t TO \x01; GRANT SELECT ON \x01 TO a \x01; REVOKE \x01 FROM \x01",
        "CREATE USER MAPPING FOR \x01 SERVER \x01 OPTIONS (\x01, a \x01)",
        "CREATE ROLE \x01 WITH \x01 PASSWORD \x01; ALTER ROLE \x01 \x01",
        "CREATE AGGREGATE \x01 (\x01) (\x01, SFUNC = \x01); CREATE OPERATOR \x01 (LEFTARG = \x01)",
        "ALTER DOMAIN \x01 \x01; ALTER DEFAULT PRIVILEGES \x01 GRANT SELECT ON TABLES TO a",
        "COMMENT ON \x01 t IS \x01; SET \x01 = \x01; SET LOCAL a TO \x01",
        "CREATE VIEW v AS \x01; INSERT INTO t \x01; INSERT INTO t (a) \x01; WITH a AS (\x01) SELECT 1; SELECT * FROM (\x01) x; EXPLAIN \x01; SELECT 1 UNION \x01; CREATE TABLE t AS \x01",
    });
    try expectValid(&.{.mysql}, &.{
        "CREATE USER \x01 IDENTIFIED BY \x01 \x01; GRANT \x01 ON \x01.\x01 TO \x01@'%'",
        "GRANT SELECT ON d.* TO \x01; REVOKE \x01 ON t FROM \x01; DROP USER \x01",
        "CREATE EVENT \x01 ON SCHEDULE \x01 DO SELECT 1; CREATE EVENT e ON SCHEDULE EVERY \x01 DAY \x01 DO \x01",
        "CREATE FUNCTION \x01 (\x01) RETURNS \x01 RETURN \x01; CREATE PROCEDURE p (\x01) \x01",
        "CREATE SEQUENCE s \x01 START \x01; SET \x01 = \x01; PREPARE s FROM \x01",
        "CREATE VIEW v AS \x01; CREATE TABLE t AS \x01; CREATE TABLE t \x01",
    });
    try expectValid(&.{.clickhouse}, &.{
        "CREATE USER \x01 \x01; GRANT \x01 ON \x01.* TO \x01; REVOKE \x01 FROM \x01",
        "CREATE ROW POLICY \x01 ON \x01 \x01; DROP ROLE \x01",
        "CREATE DICTIONARY \x01 (\x01, a \x01) PRIMARY KEY \x01 SOURCE(\x01) LAYOUT(\x01()) LIFETIME(\x01)",
        "CREATE \x01 VIEW v \x01 AS SELECT \x01; CREATE MATERIALIZED VIEW v \x01 TO \x01 \x01 AS SELECT 1",
        "ALTER TABLE t \x01 PARTITION \x01; ALTER TABLE t MODIFY TTL \x01 \x01; ALTER TABLE t MODIFY SETTING a = \x01",
        "CREATE VIEW v AS \x01; CREATE TABLE t ENGINE = Memory AS \x01; CREATE MATERIALIZED VIEW v ENGINE = Memory AS \x01",
    });
    try expectValid(&.{.sqlite}, &.{
        "PRAGMA \x01 = \x01; ATTACH \x01 AS \x01; INSERT INTO t (\x01) VALUES (\x01) ON CONFLICT \x01 DO UPDATE SET \x01",
    });
}

test "definitions are checked at compile time" {
    comptime {
        @setEvalBranchQuota(1_000_000);
        std.debug.assert(syntax.check("CREATE TABLE t (id int PRIMARY KEY, a text NOT NULL)", .postgres) == null);
        std.debug.assert(syntax.check("CREATE TABLE t (id int PRIMRY KEY)", .postgres).?.start == 23);
    }
}
