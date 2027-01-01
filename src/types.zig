//! Compile-time questions about types, and how the template sees them.
//!
//! Every value has a *logical* type, in which strings are `[]const u8`, lists
//! are `[]const E` or `[N]E`, and single-item pointers are looked through.
//! Structs, unions and arrays are passed around by pointer (see `Repr`), so
//! reading a field never copies what surrounds it.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// True for `[]const u8` and pointers to `[N]u8` (string literals).
pub fn isString(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .slice => p.child == u8,
            .one => switch (@typeInfo(p.child)) {
                .array => |a| a.child == u8,
                else => false,
            },
            else => false,
        },
        else => false,
    };
}

/// The element type of a slice, array or pointer to array, looking through
/// optionals. Strings are scalars, so `u8` elements give null.
pub fn Element(comptime T: type) ?type {
    const Child = switch (@typeInfo(T)) {
        .optional => |o| return Element(o.child),
        .array => |a| a.child,
        .pointer => |p| switch (p.size) {
            .slice => p.child,
            .one => switch (@typeInfo(p.child)) {
                .array => |a| a.child,
                else => return null,
            },
            else => return null,
        },
        else => return null,
    };
    return if (Child == u8) null else Child;
}

/// True for lists whose type already guarantees an element, like `[3]i64`.
pub fn isNeverEmpty(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .array => |a| a.len > 0,
        .pointer => |p| p.size == .one and isNeverEmpty(p.child),
        else => false,
    };
}

/// Views a list as a slice; a null optional is empty. Takes a pointer so that
/// arrays held by value are not copied into a dead stack frame.
pub fn items(list: anytype) []const Element(@TypeOf(list.*)).? {
    return switch (@typeInfo(@TypeOf(list.*))) {
        .optional => if (list.*) |*inner| items(inner) else &.{},
        .array => list,
        else => list.*,
    };
}

pub fn isExhaustiveEnum(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"enum" => |e| e.mode == .exhaustive,
        else => false,
    };
}

pub fn isOptional(comptime T: type) bool {
    return @typeInfo(T) == .optional;
}

pub fn isNumber(comptime T: type) bool {
    return @typeInfo(T) == .int or @typeInfo(T) == .float;
}

/// `T` without one level of optional.
pub fn NonOptional(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
}

/// The type that values of type `T` have in a template.
pub fn Logical(comptime T: type) type {
    if (isString(T)) return []const u8;
    return switch (@typeInfo(T)) {
        .comptime_int => i64,
        .comptime_float => f64,
        .pointer => |p| switch (p.size) {
            .one => switch (@typeInfo(p.child)) {
                .@"fn", .@"opaque" => T,
                else => Logical(p.child),
            },
            .slice => []const p.child,
            else => T,
        },
        else => T,
    };
}

/// Whether values of the logical type `T` are handled by pointer.
pub fn isAggregate(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .array => true,
        .optional => |o| isAggregate(o.child),
        else => false,
    };
}

/// How a value of the logical type `T` is passed around.
pub fn Repr(comptime T: type) type {
    return if (isAggregate(T)) *const T else T;
}

fn Loaded(comptime Pointer: type) type {
    return Repr(Logical(@typeInfo(Pointer).pointer.child));
}

/// Reads what `ptr` points at.
pub fn load(ptr: anytype) Loaded(@TypeOf(ptr)) {
    const T = @typeInfo(@TypeOf(ptr)).pointer.child;
    if (comptime isString(T)) return ptr.*;
    if (comptime @typeInfo(T) == .pointer and Logical(T) != T and @typeInfo(T).pointer.size == .one) return load(ptr.*);
    return if (comptime isAggregate(T)) ptr else ptr.*;
}

/// Like `load` for a value that is not stored anywhere yet.
pub fn hold(arena: Allocator, v: anytype) Allocator.Error!Repr(Logical(@TypeOf(v))) {
    if (comptime !isAggregate(@TypeOf(v))) return load(&v);
    const copy = try arena.create(@TypeOf(v));
    copy.* = v;
    return copy;
}

/// The content of an optional of the logical type `T`.
pub fn unwrap(comptime T: type, v: Repr(T)) ?Repr(Logical(NonOptional(T))) {
    if (comptime isAggregate(T)) return if (v.*) |*inner| load(inner) else null;
    return if (v) |inner| load(&inner) else null;
}

/// Whether `give` can turn a value of the logical type `From` into a `To`.
pub fn isAssignable(comptime From: type, comptime To: type) bool {
    if (From == To) return true;
    const from = @typeInfo(From);
    return switch (@typeInfo(To)) {
        .optional => |o| from != .optional and isAssignable(From, o.child),
        .int => from == .int and
            std.math.minInt(To) <= std.math.minInt(From) and std.math.maxInt(From) <= std.math.maxInt(To),
        .float => |f| from == .float and from.float.bits <= f.bits,
        .pointer => |p| p.attrs.@"const" and p.sentinel() == null and switch (p.size) {
            .one => isAggregate(From) and p.child == From,
            .slice => From == []const p.child or (from == .array and from.array.child == p.child),
            else => false,
        },
        else => false,
    };
}

pub fn give(comptime To: type, comptime From: type, v: Repr(From)) To {
    if (From == To) return if (comptime isAggregate(From)) v.* else v;
    return switch (@typeInfo(To)) {
        .optional => |o| give(o.child, From, v),
        else => v,
    };
}

const testing = std.testing;

test "logical types" {
    const S = struct { a: i64 };
    try testing.expect(Logical(*const [3:0]u8) == []const u8);
    try testing.expect(Logical([:0]const u8) == []const u8);
    try testing.expect(Logical([]S) == []const S);
    try testing.expect(Logical(*const *S) == S);
    try testing.expect(Logical(*const [2]i64) == [2]i64);
    try testing.expect(Repr(?S) == *const ?S);
    try testing.expect(Repr(?*const S) == ?*const S);

    const s: S = .{ .a = 1 };
    const pointer: *const S = &s;
    try testing.expectEqual(&s, load(&pointer));
    try testing.expectEqual(&s, unwrap(?*const S, pointer).?);
    const optional: ?S = s;
    try testing.expectEqual(&optional.?, unwrap(?S, &optional).?);
}

test "assignability" {
    const S = struct {};
    try testing.expect(isAssignable(u8, ?i64));
    try testing.expect(!isAssignable(u64, i64));
    try testing.expect(!isAssignable(?u8, u8));
    try testing.expect(isAssignable(S, *const S));
    try testing.expect(!isAssignable(S, *S));
    try testing.expect(isAssignable([2]u32, []const u32));
    try testing.expect(!isAssignable([]const u8, [:0]const u8));
    try testing.expectEqual(@as(?i64, 3), give(?i64, u8, 3));
}
