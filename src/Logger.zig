//! An optional sink for what a template does at run time. Argument values are
//! never passed to it, since they may be sensitive.

const std = @import("std");
const Logger = @This();

context: ?*anyopaque = null,
verbosity: Verbosity = .queries,
logFn: *const fn (context: ?*anyopaque, event: Event) void,

/// Each level includes the ones before it.
pub const Verbosity = enum { errors, queries, params };

pub const Event = union(enum) {
    /// Rendering failed.
    failure: anyerror,
    /// A query was rendered.
    query: struct { sql: []const u8, args: usize },
    /// A `:param` was replaced.
    param: ParamEvent,
};

pub const ParamEvent = struct {
    name: []const u8,
    kind: enum { scalar, array, list, empty_list },
    /// 1-based index of the first placeholder, and how many were written.
    first: usize,
    count: usize,
};

/// Logs through `std.log.scoped(scope)`: failures as errors, the rest as debug.
pub fn stdLog(comptime scope: @EnumLiteral(), verbosity: Verbosity) Logger {
    const log = std.log.scoped(scope);
    return .{ .verbosity = verbosity, .logFn = struct {
        fn write(_: ?*anyopaque, event: Event) void {
            switch (event) {
                .failure => |err| log.err("rendering failed: {t}", .{err}),
                .query => |q| log.debug("query args={d} sql={s}", .{ q.args, q.sql }),
                .param => |p| log.debug("param :{s} kind={t} first={d} count={d}", .{ p.name, p.kind, p.first, p.count }),
            }
        }
    }.write };
}

pub fn emit(logger: Logger, event: Event) void {
    const level: Verbosity = switch (event) {
        .failure => .errors,
        .query => .queries,
        .param => .params,
    };
    if (@backingInt(level) <= @backingInt(logger.verbosity)) logger.logFn(logger.context, event);
}
