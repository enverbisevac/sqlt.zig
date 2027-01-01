# sqlt.zig

SQL templates for Zig, in Zig syntax, checked and compiled at compile time.

```zig
const sqlt = @import("sqlt_zig");

const ListUsers = struct {
    table: []const u8,
    min_age: i64,
    ids: []const i64,
};

const list_users = sqlt.parse(ListUsers,
    \\SELECT * FROM {{ table }}
    \\WHERE age > :min_age
    \\{%- if (ids.len > 0) %} AND id IN (:ids){% end %}
, .{ .dialect = .postgres });

const query = try list_users.process(gpa, .{
    .table = "users",
    .min_age = 18,
    .ids = &.{ 1, 2, 3 },
});
defer query.deinit();
// query.sql:  SELECT * FROM users
//             WHERE age > $1 AND id IN ($2, $3, $4)
// query.args: 18, 1, 2, 3
```

| Syntax      | Meaning                                                                       |
| ----------- | ----------------------------------------------------------------------------- |
| `:name`     | A **value**. Becomes a placeholder (`$1`, `?`) and an argument to bind.        |
| `{{ x }}`   | Writes an **identifier** or other piece of SQL: table, column, direction.      |
| `{% ... %}` | A statement: `if`, `for`, `switch`, ...                                        |
| `{# ... #}` | A comment that does not reach the SQL.                                         |

These are compile errors: a name or type that does not fit, a `{{ x }}` where SQL
expects a value, a `:name` where it expects an identifier, and a list that may be
empty inside `IN (...)`. Nothing is parsed or looked up at run time. For example,
without the `if` above:

```
error: sqlt: template:2:33: list :ids may be empty here; wrap it with {% if (ids.len > 0) %}...{% end %},
or set the db option .array (bind the list as one argument) or .allow_empty (accept IN (NULL))
```

With `.validate_sql = true` the SQL itself is checked too, for everything the template can
render; see [SQL syntax](#sql-syntax).

The output is plain text; nothing is escaped.

> [!IMPORTANT]
> `{{ x }}` inserts raw SQL, because databases cannot bind identifiers. Prefer an
> `enum` field, which can only produce its own tag names. Never print a string that
> comes from a request.

## Install

Requires Zig 0.17.1. Add the package to your project:

```sh
zig fetch --save "git+https://github.com/enverbisevac/sqlt.zig#v0.1.1"
```

Then in `build.zig`:

```zig
const sqlt = b.dependency("sqlt_zig", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("sqlt_zig", sqlt.module("sqlt_zig"));
```

To keep a query in its own file, use `sqlt.parse(T, @embedFile("list_users.sql"), .{})`.

## Template language

Code in a template is Zig, with Zig's types and precedence. The fields of the data
struct are in scope by name.

### Statements

Every block is closed with `{% end %}`.

```
{% if (age > 18 and active) %} ... {% else if (name) |n| %} ... {% else %} ... {% end %}

{% for (columns, 0..) |column, i| %}{% if (i > 0) %}, {% end %}{{ column }}{% end %}

{% switch (filter) %}
  {% .name => |v| %} AND name = :v
  {% .min_age, .max_age => |v| %} AND age {{ if (filter == .min_age) ">=" else "<=" }} :v
  {% else => %}
{% end %}

{% const pattern = "%" ++ name ++ "%" %} ... name LIKE :pattern

{% var first = true %} ... {% first = false %}

{% if (rows.len == 0) %}{% return error.NoRows %}{% end %}
```

- Conditions must be `bool`. Unwrap an optional with a capture, `orelse` or `.?`.
- `for` takes lists and ranges, several at once. `while (x) |v| : (i += 1)` works too.
- `break` and `continue` apply to the innermost loop; there are no labels. As in Zig,
  the `else` of a loop runs unless it was left by `break`.
- `return error.Name` makes `process` fail with that error.
- `switch` takes enums, tagged unions, integers and `bool`, and must be exhaustive.
- A new name may not hide another one.
- `-` next to a delimiter, as in `{%-` or `-}}`, removes the whitespace on that side.

### Values

`:name` binds a field, a local or a field of either (`:row.age`). That makes a bulk
insert:

```
{% if (rows.len == 0) %}{% return error.NoRows %}{% end -%}
INSERT INTO users (name, age) VALUES
{%- for (rows, 0..) |row, i| %}{% if (i > 0) %},{% end %} (:row.name, :row.age){% end %}
```

| Type                                      | Bound as                         |
| ----------------------------------------- | -------------------------------- |
| integers and floats up to 64 bits, `bool` | themselves                       |
| `[]const u8`                              | `text`                           |
| `sqlt.Blob`                               | `blob`                           |
| `enum`                                    | `text`, the tag name             |
| `?T`                                      | `null` or `T`                    |
| `[]const T`, `[N]T`                       | one argument per element         |
| a type with `toSqlValue(self, arena)`     | whatever `Value` it returns      |
| `sqlt.Value`                              | itself                           |

How a list is bound can be changed on its field:

```zig
const Filter = struct {
    ids: []const i64,
    skip: []const i64,

    pub const db = .{
        .ids = .{ .array = true }, // ANY(:ids) -> ANY($1), one argument
        .skip = .{ .allow_empty = true }, // renders IN (NULL) when empty
    };
};
```

### Expressions

Arithmetic, comparisons, `and` / `or` / `!`, `orelse`, `try`, `catch`, `if` and
`switch` expressions, fields, `.len`, `.?`, indexing and slicing. Four things differ
from Zig:

- `==` and `!=` also compare strings, and `++` joins them at run time.
- `/` and `%` on signed integers truncate, like `@divTrunc` and `@rem`.
- Overflow, division by zero, `.?` on null and a bad index are errors returned by
  `process`, not panics.
- There are no builtins such as `@min`; call a function instead.

### Your own functions

Public functions and constants of the data struct can be used directly, and those of
another struct with the `.functions` option. `arena` is an allocator that lives as long
as the query. Errors come out of `process`.

```zig
const helpers = struct {
    pub fn quoted(arena: std.mem.Allocator, name: []const u8) ![]const u8 { ... }
};

sqlt.parse(T, "SELECT * FROM {{ try quoted(arena, table) }}", .{ .functions = helpers });
```

Methods work too: `{{ sort.column() }}`.

### Reusable SQL

```
{% fn in_list(column, list) -%}
  {% if (list.len > 0) %} AND {{ column }} IN (:list){% end %}
{%- end %}
SELECT * FROM users WHERE active {% in_list("id", ids) %} {% in_list("team_id", teams) %}
```

A template `fn` sees the data struct and its parameters, and is type-checked for each
call. To share some between queries, concatenate: `sqlt.parse(T, common ++ "SELECT ...", .{})`.

## Processing

| Method                                 | Memory                               |
| -------------------------------------- | ------------------------------------ |
| `process(gpa, data)`                   | Owned by the result; call `deinit`.  |
| `processLeaky(arena, data)`            | Left to your arena.                  |
| `processWithLogger(gpa, data, logger)` | Like `process`, with another logger. |

Text and blob arguments may borrow from `data`; keep it alive until they are bound.
`query.args` is a `[]const sqlt.Value`, a tagged union to switch on when binding:
`null`, `bool`, `int`, `uint` (only above `maxInt(i64)`), `float`, `text`, `blob` and
`array`. See `tests/sqlite.zig` for a complete binding to SQLite.

## What is checked

- **Positions.** Every path through the template is followed, so
  `a = {% if (x) %}:a{% else %}:b{% end %}` is fine, and a bad branch is caught even if
  it is rarely taken. Loop indexes starting at `0` and `bool` variables are tracked, so
  separators such as `{% if (i > 0) %}, {% end %}` work.
- **Empty lists.** The condition must prove that the list is not empty. `ids.len > 0`
  does, `ids.len > 0 or all` does not. Leaving early also counts:
  `{% if (ids.len == 0) %}{% return error.NoIds %}{% end %}`.
- `SELECT :x` is rejected because it is nearly always a mistaken column name; write
  `SELECT CAST(:x AS ...)` if you mean it.

To test that a template is rejected, `sqlt.check(T, sql, options)` returns the error message
`parse` would fail with, or null.

### SQL syntax

With `.validate_sql = true`, the template is also rendered at compile time, once for each
way its conditions, loops and switches can turn out, and the syntax of the result is
checked for the dialect:

```zig
const list = sqlt.parse(Filter,
    \\SELECT * FROM users
    \\{% if (name) |n| %} WHERE name = :n{% end %}
    \\{% if (active) %} AND active{% end %}
, .{ .dialect = .postgres, .validate_sql = true });
```

```
error: sqlt: template:3:19: invalid SQL at "AND", expected the end of the statement; this can be rendered:
SELECT * FROM users

 AND active
```

A condition has the same outcome wherever it is repeated, so a `WHERE` under
`{% if (active or name != null) %}` is fine. What it does not do:

- Queries, changes of rows, `CREATE`, `ALTER`, `DROP`, `GRANT`, `REVOKE` and transactions
  are checked in full. Of rarer statements, such as `SHOW`, `COPY` and `CREATE SERVER`,
  only how they start, their parentheses and their commas are. The bodies of procedures,
  and of triggers in MySQL, are skipped.
- SQLite takes any words as a type, so `id INT PRIMRY KEY` is valid there.
- Whether tables, columns, functions and types exist is not checked, so still run your
  queries against a real database.
- A printed string is unknown, and taken to be whatever fits. An `enum` is checked with its
  tags.
- Lists are rendered with up to three elements, and at most 64 variants are tried. In a
  template with more, those closest to "everything set" and "nothing set" are.
- Functions are not called; two calls with the same arguments count as equal.

It is off by default because it takes time to compile: about 5 ms per variant of a
300-character query.

The checker can be used by itself, at compile time or run time. It does not allocate:

```zig
if (sqlt.syntax.check("SELECT * FORM users", .postgres)) |failure| {
    // failure.start, failure.end: where; failure.expected: "the end of the statement"
}
```

## Dialects

`.sqlite` (default) and `.postgres` use `$N`; `.mysql` and `.clickhouse` use `?`. The
dialect also decides which strings, comments and quoted identifiers are skipped when
looking for params.

## Logging

Pass `.logger` in the options, for example `sqlt.Logger.stdLog(.sqlt, .queries)`, or your
own `logFn`. Argument values are never logged.

## Development

```sh
zig build test              # unit tests
zig build test-integration  # against a real SQLite; needs libsqlite3
zig build example
zig build bench
zig build coverage          # needs Docker; the report is zig-out/coverage/index.html
```

Coverage is measured for what runs in your program: rendering, binding and the SQL syntax
check. The template parser and the other checks run in the compiler, where no tool can see
them.

The project started as a port of the Go library
[sqlt](https://github.com/enverbisevac/sqlt); the template syntax is no longer the same.

## License

MIT
