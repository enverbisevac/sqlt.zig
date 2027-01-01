//! Type-safe SQL templates, checked at compile time.
//!
//! `{{ name }}` writes an identifier and `{% if (...) %}` controls what is
//! rendered, in Zig syntax. `:name` is for values, which are replaced with
//! placeholders and returned as arguments to bind.

const template = @import("template.zig");
const value = @import("value.zig");

/// Checks SQL from any source, at compile time or run time.
pub const syntax = @import("syntax.zig");

pub const Dialect = @import("dialect.zig").Dialect;
pub const Logger = @import("Logger.zig");
pub const Error = @import("eval.zig").Error;
pub const Options = template.Options;
pub const Query = template.Query;
pub const Statement = template.Statement;
pub const Template = template.Template;
pub const parse = template.parse;
pub const check = template.check;
pub const Value = value.Value;
pub const Blob = value.Blob;

test {
    _ = @import("tokenizer.zig");
    _ = @import("position.zig");
    _ = @import("parser.zig");
    _ = @import("syntax.zig");
    _ = @import("options.zig");
    _ = @import("types.zig");
    _ = @import("value.zig");
    _ = @import("dialect.zig");
    _ = @import("tests.zig");
}
