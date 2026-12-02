//! Zig builtin-function catalog bundled with zigars, keyed by Zig release.
//!
//! The name set of each bundled release is derived from that release's
//! `lib/std/zig/BuiltinFn.zig` (Zig 0.16.0 and Zig 0.17.1), not guessed:
//! 0.17 added `@backingInt`, `@fromBackingInt`, `@divCeil`, and `@SpirvType`
//! and removed `@cImport`, `@cInclude`, `@cDefine`, and `@cUndef`. It keeps
//! `@intFromEnum` and `@enumFromInt` only as deprecated aliases that Zig 0.17
//! `zig fmt` rewrites to `@backingInt(x)` and `@fromBackingInt(@intCast(x))`.
//! Signatures and summaries are curated by zigars, not copied from the
//! language reference. `builtin_catalog_tests.zig` pins both name sets.
//! Pure data and lookups: no IO, no allocation.
const std = @import("std");
const parser_toolchain = @import("../zig/parser_toolchain.zig");

/// A bundled Zig release (`0.16`, `0.17`).
pub const Release = parser_toolchain.Release;
/// The bundled releases a catalog entry exists in.
pub const ReleaseSpan = parser_toolchain.ReleaseSpan;

/// Where the bundled name set of each release came from.
pub fn nameSource(release: Release) []const u8 {
    return switch (release) {
        .@"0.16" => "Zig 0.16.0 lib/std/zig/BuiltinFn.zig",
        .@"0.17" => "Zig 0.17.1 lib/std/zig/BuiltinFn.zig",
    };
}

/// One builtin with its curated documentation.
pub const Entry = struct {
    name: []const u8,
    /// Signature in the Zig 0.16 spelling (and 0.17 unless `signature_0_17` is set).
    signature: []const u8,
    /// Zig 0.17 signature when the parameter types were renamed.
    signature_0_17: ?[]const u8 = null,
    summary: []const u8,
    /// Zig 0.17 summary when the behavior or recommended use changed.
    summary_0_17: ?[]const u8 = null,
    span: ReleaseSpan = .all,
    /// Set on a 0.16 builtin that Zig 0.17 renames: the 0.17 name. In 0.17
    /// the old name survives only as a deprecated alias of this builtin.
    renamed_in_0_17: ?[]const u8 = null,
    /// Set on a 0.17-only builtin that replaces a 0.16 name.
    previous_name: ?[]const u8 = null,
    /// Migration advice for a builtin Zig 0.17 removed.
    removal_note: ?[]const u8 = null,
};

/// Availability of an entry in one release.
pub const Status = enum {
    available,
    /// Still accepted, but `zig fmt` rewrites it to `replacement`.
    deprecated_alias,

    /// Serialized status token.
    pub fn text(self: Status) []const u8 {
        return @tagName(self);
    }
};

/// One entry as seen from a single release; strings borrow static data.
pub const ReleaseEntry = struct {
    name: []const u8,
    signature: []const u8,
    summary: []const u8,
    status: Status,
    /// Release that introduced the builtin, when newer than 0.16.
    introduced_in: ?[]const u8 = null,
    /// Release that removed the builtin.
    removed_in: ?[]const u8 = null,
    /// Builtin to use instead (deprecated aliases and renamed builtins).
    replacement: ?[]const u8 = null,
    /// Zig 0.16 name of a renamed builtin.
    previous_name: ?[]const u8 = null,
    note: ?[]const u8 = null,
};

/// Returns whether `entry` exists in `release`.
pub fn availableIn(entry: Entry, release: Release) bool {
    return entry.span.includes(release);
}

/// Projects `entry` onto `release`; the entry must be available there.
pub fn view(entry: Entry, release: Release) ReleaseEntry {
    std.debug.assert(availableIn(entry, release));
    var result: ReleaseEntry = .{
        .name = entry.name,
        .signature = entry.signature,
        .summary = entry.summary,
        .status = .available,
        .previous_name = entry.previous_name,
    };
    switch (release) {
        .@"0.16" => {
            if (entry.renamed_in_0_17) |new_name| {
                result.replacement = new_name;
                result.note = "Zig 0.17 renames this builtin; its 0.17 `zig fmt` rewrites calls automatically.";
            }
            if (entry.span == .only_0_16) {
                result.removed_in = Release.@"0.17".text();
                result.note = entry.removal_note;
            }
        },
        .@"0.17" => {
            if (entry.signature_0_17) |signature| result.signature = signature;
            if (entry.summary_0_17) |summary| result.summary = summary;
            if (entry.span == .since_0_17) result.introduced_in = Release.@"0.17".text();
            if (entry.renamed_in_0_17) |new_name| {
                result.status = .deprecated_alias;
                result.replacement = new_name;
                result.note = "Deprecated alias in Zig 0.17 (to be removed before 0.18); Zig 0.17 `zig fmt` rewrites it.";
            }
        },
    }
    return result;
}

/// Finds a catalog entry by exact builtin name (including the `@`).
pub fn find(name: []const u8) ?Entry {
    for (entries) |entry| if (std.mem.eql(u8, entry.name, name)) return entry;
    return null;
}

/// Number of catalog entries available in `release`.
pub fn countIn(release: Release) usize {
    var count: usize = 0;
    for (entries) |entry| {
        if (availableIn(entry, release)) count += 1;
    }
    return count;
}

const removed_c_import_note = "Zig 0.17 removed @cImport, @cInclude, @cDefine, and @cUndef: translate C headers in build.zig with b.addTranslateC(...) and import the module it creates.";

/// Every bundled builtin, sorted case-insensitively by name without `@`.
pub const entries = [_]Entry{
    .{ .name = "@abs", .signature = "@abs(value: anytype) anytype", .summary = "Returns the absolute value of an integer, float, or vector; signed integers yield the unsigned type of the same width." },
    .{ .name = "@addrSpaceCast", .signature = "@addrSpaceCast(ptr: anytype) anytype", .summary = "Casts a pointer to the inferred result pointer type in a different address space." },
    .{ .name = "@addWithOverflow", .signature = "@addWithOverflow(a: anytype, b: anytype) struct { @TypeOf(a, b), u1 }", .summary = "Adds two integers and returns the wrapped result with an overflow bit." },
    .{ .name = "@alignCast", .signature = "@alignCast(ptr: anytype) anytype", .summary = "Changes pointer alignment to the inferred result alignment, with a safety check when enabled." },
    .{ .name = "@alignOf", .signature = "@alignOf(comptime T: type) comptime_int", .summary = "Returns the ABI alignment of a type in bytes." },
    .{ .name = "@as", .signature = "@as(comptime T: type, expression) T", .summary = "Performs an explicit type coercion." },
    .{ .name = "@atomicLoad", .signature = "@atomicLoad(comptime T: type, ptr: *const T, comptime ordering: std.builtin.AtomicOrder) T", .summary = "Atomically loads a value through a pointer." },
    .{ .name = "@atomicRmw", .signature = "@atomicRmw(comptime T: type, ptr: *T, comptime op: std.builtin.AtomicRmwOp, operand: T, comptime ordering: std.builtin.AtomicOrder) T", .summary = "Atomically applies a read-modify-write operation and returns the previous value." },
    .{ .name = "@atomicStore", .signature = "@atomicStore(comptime T: type, ptr: *T, value: T, comptime ordering: std.builtin.AtomicOrder) void", .summary = "Atomically stores a value through a pointer." },
    .{ .name = "@backingInt", .signature = "@backingInt(value: anytype) anytype", .summary = "Returns the backing integer of an enum or packed struct value; replaces @intFromEnum.", .span = .since_0_17, .previous_name = "@intFromEnum" },
    .{ .name = "@bitCast", .signature = "@bitCast(value: anytype) anytype", .summary = "Reinterprets the bits of a value as the inferred result type of the same size." },
    .{ .name = "@bitOffsetOf", .signature = "@bitOffsetOf(comptime T: type, comptime field_name: []const u8) comptime_int", .summary = "Returns the bit offset of a field from the start of its containing struct." },
    .{ .name = "@bitReverse", .signature = "@bitReverse(integer: anytype) T", .summary = "Reverses the bit order of an integer or integer vector." },
    .{ .name = "@bitSizeOf", .signature = "@bitSizeOf(comptime T: type) comptime_int", .summary = "Returns the number of bits needed to store a type in a packed layout." },
    .{ .name = "@branchHint", .signature = "@branchHint(hint: std.builtin.BranchHint) void", .summary = "Hints how likely the enclosing branch is to execute; must be the first statement of the block." },
    .{ .name = "@breakpoint", .signature = "@breakpoint() void", .summary = "Inserts a platform-specific debug trap instruction." },
    .{ .name = "@byteSwap", .signature = "@byteSwap(operand: anytype) T", .summary = "Swaps the byte order of an integer or integer vector whose bit width is a multiple of 8." },
    .{ .name = "@call", .signature = "@call(modifier: std.builtin.CallModifier, function: anytype, args: anytype) anytype", .summary = "Calls a function with an argument tuple and an explicit call modifier." },
    .{ .name = "@cDefine", .signature = "@cDefine(comptime name: []const u8, value) void", .summary = "Defines a C preprocessor macro inside a @cImport block.", .span = .only_0_16, .removal_note = removed_c_import_note },
    .{ .name = "@ceil", .signature = "@ceil(value: anytype) @TypeOf(value)", .summary = "Rounds a float or float vector toward positive infinity." },
    .{ .name = "@cImport", .signature = "@cImport(expression) type", .summary = "Translates C code at compile time and returns a struct of the translated declarations.", .span = .only_0_16, .removal_note = removed_c_import_note },
    .{ .name = "@cInclude", .signature = "@cInclude(comptime path: []const u8) void", .summary = "Adds a #include directive inside a @cImport block.", .span = .only_0_16, .removal_note = removed_c_import_note },
    .{ .name = "@clz", .signature = "@clz(operand: anytype) anytype", .summary = "Counts leading zero bits of an integer or integer vector." },
    .{ .name = "@cmpxchgStrong", .signature = "@cmpxchgStrong(comptime T: type, ptr: *T, expected_value: T, new_value: T, success_order: std.builtin.AtomicOrder, fail_order: std.builtin.AtomicOrder) ?T", .summary = "Atomic compare-and-exchange without spurious failure; returns null on success, else the current value." },
    .{ .name = "@cmpxchgWeak", .signature = "@cmpxchgWeak(comptime T: type, ptr: *T, expected_value: T, new_value: T, success_order: std.builtin.AtomicOrder, fail_order: std.builtin.AtomicOrder) ?T", .summary = "Atomic compare-and-exchange that may fail spuriously; use in retry loops." },
    .{ .name = "@compileError", .signature = "@compileError(comptime msg: []const u8) noreturn", .summary = "Emits a compile error when semantic analysis reaches the call." },
    .{ .name = "@compileLog", .signature = "@compileLog(...) void", .summary = "Prints its arguments at compile time and makes the build fail; for comptime debugging." },
    .{ .name = "@constCast", .signature = "@constCast(value: anytype) DestType", .summary = "Removes the const qualifier from a pointer." },
    .{ .name = "@cos", .signature = "@cos(value: anytype) @TypeOf(value)", .summary = "Cosine of a float or float vector in radians." },
    .{ .name = "@ctz", .signature = "@ctz(operand: anytype) anytype", .summary = "Counts trailing zero bits of an integer or integer vector." },
    .{ .name = "@cUndef", .signature = "@cUndef(comptime name: []const u8) void", .summary = "Undefines a C preprocessor macro inside a @cImport block.", .span = .only_0_16, .removal_note = removed_c_import_note },
    .{ .name = "@cVaArg", .signature = "@cVaArg(operand: *std.builtin.VaList, comptime T: type) T", .summary = "Reads the next C variadic argument as type T." },
    .{ .name = "@cVaCopy", .signature = "@cVaCopy(src: *std.builtin.VaList) std.builtin.VaList", .summary = "Copies a C variadic argument list." },
    .{ .name = "@cVaEnd", .signature = "@cVaEnd(src: *std.builtin.VaList) void", .summary = "Ends traversal of a C variadic argument list." },
    .{ .name = "@cVaStart", .signature = "@cVaStart() std.builtin.VaList", .summary = "Starts traversal of the C variadic arguments of the enclosing function." },
    .{ .name = "@disableInstrumentation", .signature = "@disableInstrumentation() void", .summary = "Disables instrumentation such as fuzzing coverage for the enclosing function." },
    .{ .name = "@disableIntrinsics", .signature = "@disableIntrinsics() void", .summary = "Stops the compiler from lowering code in the enclosing function to calls such as memcpy." },
    .{ .name = "@divCeil", .signature = "@divCeil(numerator: T, denominator: T) T", .summary = "Integer division rounded toward positive infinity.", .span = .since_0_17 },
    .{ .name = "@divExact", .signature = "@divExact(numerator: T, denominator: T) T", .summary = "Integer division that asserts the remainder is zero." },
    .{ .name = "@divFloor", .signature = "@divFloor(numerator: T, denominator: T) T", .summary = "Integer division rounded toward negative infinity." },
    .{ .name = "@divTrunc", .signature = "@divTrunc(numerator: T, denominator: T) T", .summary = "Integer division rounded toward zero." },
    .{ .name = "@embedFile", .signature = "@embedFile(comptime path: []const u8) *const [N:0]u8", .summary = "Embeds a file's bytes in the binary at compile time." },
    .{ .name = "@Enum", .signature = "@Enum(comptime TagInt: type, comptime mode: std.builtin.Type.Enum.Mode, comptime field_names: []const []const u8, comptime field_values: *const [field_names.len]TagInt) type", .summary = "Creates an enum type from a tag integer type, an exhaustiveness mode, and parallel name and value arrays." },
    .{ .name = "@enumFromInt", .signature = "@enumFromInt(integer: anytype) anytype", .summary = "Converts an integer to the inferred enum type, with a safety check for invalid tags.", .renamed_in_0_17 = "@fromBackingInt" },
    .{ .name = "@EnumLiteral", .signature = "@EnumLiteral() type", .summary = "Returns the type of enum literals such as .foo." },
    .{ .name = "@errorCast", .signature = "@errorCast(value: anytype) anytype", .summary = "Converts an error or error union to the inferred error set, with a safety check." },
    .{ .name = "@errorFromInt", .signature = "@errorFromInt(value: std.meta.Int(.unsigned, @bitSizeOf(anyerror))) anyerror", .summary = "Converts an integer to the error value with that code." },
    .{ .name = "@errorName", .signature = "@errorName(err: anyerror) [:0]const u8", .summary = "Returns the name of an error value." },
    .{ .name = "@errorReturnTrace", .signature = "@errorReturnTrace() ?*std.builtin.StackTrace", .summary = "Returns the current error return trace when error return tracing is enabled." },
    .{ .name = "@exp", .signature = "@exp(value: anytype) @TypeOf(value)", .summary = "Base-e exponential of a float or float vector." },
    .{ .name = "@exp2", .signature = "@exp2(value: anytype) @TypeOf(value)", .summary = "Base-2 exponential of a float or float vector." },
    .{ .name = "@export", .signature = "@export(comptime ptr: *const anyopaque, comptime options: std.builtin.ExportOptions) void", .summary = "Exports a symbol with the given name, linkage, and section options." },
    .{ .name = "@extern", .signature = "@extern(T: type, comptime options: std.builtin.ExternOptions) T", .summary = "Creates a reference to an external symbol of pointer type T." },
    .{ .name = "@field", .signature = "@field(lhs: anytype, comptime field_name: []const u8) (field)", .summary = "Accesses a field or declaration by a comptime-known name." },
    .{ .name = "@fieldParentPtr", .signature = "@fieldParentPtr(comptime field_name: []const u8, field_ptr: *T) anytype", .summary = "Returns a pointer to the containing struct given a pointer to one of its fields." },
    .{ .name = "@FieldType", .signature = "@FieldType(comptime Type: type, comptime field_name: []const u8) type", .summary = "Returns the type of a named field of a struct or union." },
    .{ .name = "@floatCast", .signature = "@floatCast(value: anytype) anytype", .summary = "Converts between float types; may lose precision." },
    .{ .name = "@floatFromInt", .signature = "@floatFromInt(int: anytype) anytype", .summary = "Converts an integer to the inferred float type." },
    .{ .name = "@floor", .signature = "@floor(value: anytype) @TypeOf(value)", .summary = "Rounds a float or float vector toward negative infinity." },
    .{
        .name = "@Fn",
        .signature = "@Fn(comptime param_types: []const type, comptime param_attrs: *const [param_types.len]std.builtin.Type.Fn.Param.Attributes, comptime ReturnType: type, comptime attrs: std.builtin.Type.Fn.Attributes) type",
        .signature_0_17 = "@Fn(comptime param_types: []const type, comptime param_attrs: *const [param_types.len]std.lang.Type.Fn.ParamAttributes, comptime ReturnType: type, comptime attrs: std.lang.Type.Fn.Attributes) type",
        .summary = "Creates a function type from parameter types, parameter attributes, a return type, and function attributes.",
    },
    .{ .name = "@Frame", .signature = "@Frame(func: anytype) type", .summary = "Returns the frame type of an async function." },
    .{ .name = "@frame", .signature = "@frame() *@Frame(func)", .summary = "Returns a pointer to the frame of the enclosing async function." },
    .{ .name = "@frameAddress", .signature = "@frameAddress() usize", .summary = "Returns the base pointer of the current stack frame." },
    .{ .name = "@fromBackingInt", .signature = "@fromBackingInt(value: anytype) anytype", .summary = "Converts a backing integer to the inferred enum or packed struct type; replaces @enumFromInt. The operand must have the backing integer type, so wrap wider integers in @intCast.", .span = .since_0_17, .previous_name = "@enumFromInt" },
    .{ .name = "@hasDecl", .signature = "@hasDecl(comptime Container: type, comptime name: []const u8) bool", .summary = "Returns whether a container type has a declaration with the given name." },
    .{ .name = "@hasField", .signature = "@hasField(comptime Container: type, comptime name: []const u8) bool", .summary = "Returns whether a struct, union, or enum type has a field with the given name." },
    .{ .name = "@import", .signature = "@import(comptime target: []const u8) anytype", .summary = "Imports a Zig source file, a module, or a ZON file at comptime." },
    .{ .name = "@inComptime", .signature = "@inComptime() bool", .summary = "Returns whether the call is being evaluated at compile time." },
    .{ .name = "@Int", .signature = "@Int(comptime signedness: std.builtin.Signedness, comptime bits: u16) type", .summary = "Creates an integer type with the given signedness and bit width." },
    .{ .name = "@intCast", .signature = "@intCast(int: anytype) anytype", .summary = "Converts an integer to the inferred integer type, with a safety check that the value fits." },
    .{ .name = "@intFromBool", .signature = "@intFromBool(value: bool) u1", .summary = "Converts true to 1 and false to 0." },
    .{ .name = "@intFromEnum", .signature = "@intFromEnum(enum_or_tagged_union: anytype) anytype", .summary = "Converts an enum value or tagged-union tag to its integer tag value.", .renamed_in_0_17 = "@backingInt" },
    .{ .name = "@intFromError", .signature = "@intFromError(err: anytype) std.meta.Int(.unsigned, @bitSizeOf(anyerror))", .summary = "Converts an error value to its integer error code." },
    .{ .name = "@intFromFloat", .signature = "@intFromFloat(float: anytype) anytype", .summary = "Converts a float to the inferred integer type, truncating toward zero, with a safety check." },
    .{ .name = "@intFromPtr", .signature = "@intFromPtr(value: anytype) usize", .summary = "Converts a pointer to its address." },
    .{ .name = "@log", .signature = "@log(value: anytype) @TypeOf(value)", .summary = "Natural logarithm of a float or float vector." },
    .{ .name = "@log10", .signature = "@log10(value: anytype) @TypeOf(value)", .summary = "Base-10 logarithm of a float or float vector." },
    .{ .name = "@log2", .signature = "@log2(value: anytype) @TypeOf(value)", .summary = "Base-2 logarithm of a float or float vector." },
    .{ .name = "@max", .signature = "@max(...) T", .summary = "Returns the largest of its numeric or vector arguments." },
    .{ .name = "@memcpy", .signature = "@memcpy(noalias dest, noalias source) void", .summary = "Copies elements from a source to a non-overlapping destination of the same length." },
    .{ .name = "@memmove", .signature = "@memmove(dest, source) void", .summary = "Copies elements between possibly overlapping regions of the same length." },
    .{ .name = "@memset", .signature = "@memset(dest, elem) void", .summary = "Sets every element of a destination slice or array to a value." },
    .{ .name = "@min", .signature = "@min(...) T", .summary = "Returns the smallest of its numeric or vector arguments." },
    .{ .name = "@mod", .signature = "@mod(numerator: T, denominator: T) T", .summary = "Modulus with a result that has the sign of the denominator." },
    .{ .name = "@mulAdd", .signature = "@mulAdd(comptime T: type, a: T, b: T, c: T) T", .summary = "Fused multiply-add (a * b) + c with a single rounding." },
    .{ .name = "@mulWithOverflow", .signature = "@mulWithOverflow(a: anytype, b: anytype) struct { @TypeOf(a, b), u1 }", .summary = "Multiplies two integers and returns the wrapped result with an overflow bit." },
    .{ .name = "@offsetOf", .signature = "@offsetOf(comptime T: type, comptime field_name: []const u8) comptime_int", .summary = "Returns the byte offset of a field from the start of its containing struct." },
    .{ .name = "@panic", .signature = "@panic(message: []const u8) noreturn", .summary = "Invokes the panic handler with a message." },
    .{ .name = "@Pointer", .signature = "@Pointer(comptime size: std.builtin.Type.Pointer.Size, comptime attrs: std.builtin.Type.Pointer.Attributes, comptime Element: type, comptime sentinel: ?Element) type", .summary = "Creates a pointer type from a size, attributes, element type, and optional sentinel." },
    .{ .name = "@popCount", .signature = "@popCount(operand: anytype) anytype", .summary = "Counts the set bits of an integer or integer vector." },
    .{ .name = "@prefetch", .signature = "@prefetch(ptr: anytype, comptime options: std.builtin.PrefetchOptions) void", .summary = "Hints the CPU to prefetch the memory at a pointer." },
    .{ .name = "@ptrCast", .signature = "@ptrCast(value: anytype) anytype", .summary = "Converts a pointer to the inferred pointer type without changing the address." },
    .{ .name = "@ptrFromInt", .signature = "@ptrFromInt(address: usize) anytype", .summary = "Converts an address to the inferred pointer type." },
    .{ .name = "@reduce", .signature = "@reduce(comptime op: std.builtin.ReduceOp, value: anytype) E", .summary = "Reduces a vector to a scalar with an operation such as .Add or .Max." },
    .{ .name = "@rem", .signature = "@rem(numerator: T, denominator: T) T", .summary = "Remainder with a result that has the sign of the numerator." },
    .{ .name = "@returnAddress", .signature = "@returnAddress() usize", .summary = "Returns the address the current function will return to." },
    .{ .name = "@round", .signature = "@round(value: anytype) @TypeOf(value)", .summary = "Rounds a float or float vector to the nearest integer, halfway cases away from zero." },
    .{ .name = "@select", .signature = "@select(comptime T: type, pred: @Vector(len, bool), a: @Vector(len, T), b: @Vector(len, T)) @Vector(len, T)", .summary = "Selects vector elements from a or b by a boolean vector." },
    .{ .name = "@setEvalBranchQuota", .signature = "@setEvalBranchQuota(comptime new_quota: u32) void", .summary = "Raises the backward-branch limit for comptime evaluation in the current scope." },
    .{ .name = "@setFloatMode", .signature = "@setFloatMode(comptime mode: std.builtin.FloatMode) void", .summary = "Sets strict or optimized float semantics for the current scope." },
    .{ .name = "@setRuntimeSafety", .signature = "@setRuntimeSafety(comptime safety_on: bool) void", .summary = "Enables or disables runtime safety checks for the current scope." },
    .{ .name = "@shlExact", .signature = "@shlExact(value: T, shift_amt: Log2T) T", .summary = "Left shift that asserts no set bits are shifted out." },
    .{ .name = "@shlWithOverflow", .signature = "@shlWithOverflow(a: anytype, shift_amt: Log2T) struct { @TypeOf(a), u1 }", .summary = "Left shift that returns the shifted value with an overflow bit." },
    .{ .name = "@shrExact", .signature = "@shrExact(value: T, shift_amt: Log2T) T", .summary = "Right shift that asserts no set bits are shifted out." },
    .{ .name = "@shuffle", .signature = "@shuffle(comptime E: type, a: @Vector(a_len, E), b: @Vector(b_len, E), comptime mask: @Vector(mask_len, i32)) @Vector(mask_len, E)", .summary = "Builds a vector by selecting elements of a and b with a comptime mask." },
    .{ .name = "@sin", .signature = "@sin(value: anytype) @TypeOf(value)", .summary = "Sine of a float or float vector in radians." },
    .{ .name = "@sizeOf", .signature = "@sizeOf(comptime T: type) comptime_int", .summary = "Returns the ABI size of a type in bytes." },
    .{ .name = "@SpirvType", .signature = "@SpirvType(comptime options: std.lang.Type.Spirv) type", .summary = "Creates a SPIR-V sampler, image, sampled-image, or runtime-array type.", .span = .since_0_17 },
    .{ .name = "@splat", .signature = "@splat(scalar: anytype) anytype", .summary = "Creates a vector or array of the inferred result type with every element set to a scalar.", .summary_0_17 = "Creates a vector or array of the inferred result type with every element set to a scalar; use it where Zig 0.16 code repeated a one-element array with the removed ** operator." },
    .{ .name = "@sqrt", .signature = "@sqrt(value: anytype) @TypeOf(value)", .summary = "Square root of a float or float vector." },
    .{ .name = "@src", .signature = "@src() std.builtin.SourceLocation", .summary = "Returns the file, function, line, and column of the call site." },
    .{
        .name = "@Struct",
        .signature = "@Struct(comptime layout: std.builtin.Type.ContainerLayout, comptime BackingInt: ?type, comptime field_names: []const []const u8, comptime field_types: *const [field_names.len]type, comptime field_attrs: *const [field_names.len]std.builtin.Type.StructField.Attributes) type",
        .signature_0_17 = "@Struct(comptime layout: std.lang.Type.ContainerLayout, comptime BackingInt: ?type, comptime field_names: []const []const u8, comptime field_types: *const [field_names.len]type, comptime field_attrs: *const [field_names.len]std.lang.Type.Struct.FieldAttributes) type",
        .summary = "Creates a struct type from a layout, optional backing integer, and parallel field name, type, and attribute arrays.",
    },
    .{ .name = "@subWithOverflow", .signature = "@subWithOverflow(a: anytype, b: anytype) struct { @TypeOf(a, b), u1 }", .summary = "Subtracts two integers and returns the wrapped result with an overflow bit." },
    .{ .name = "@tagName", .signature = "@tagName(value: anytype) [:0]const u8", .summary = "Returns the tag name of an enum value or tagged-union value." },
    .{ .name = "@tan", .signature = "@tan(value: anytype) @TypeOf(value)", .summary = "Tangent of a float or float vector in radians." },
    .{ .name = "@This", .signature = "@This() type", .summary = "Returns the innermost struct, enum, union, or opaque type." },
    .{ .name = "@trap", .signature = "@trap() noreturn", .summary = "Emits an instruction that crashes the program." },
    .{ .name = "@trunc", .signature = "@trunc(value: anytype) @TypeOf(value)", .summary = "Rounds a float or float vector toward zero." },
    .{ .name = "@truncate", .signature = "@truncate(integer: anytype) anytype", .summary = "Truncates an integer to the inferred smaller integer type by discarding high bits." },
    .{ .name = "@Tuple", .signature = "@Tuple(comptime field_types: []const type) type", .summary = "Creates a tuple type from a list of field types." },
    .{
        .name = "@typeInfo",
        .signature = "@typeInfo(comptime T: type) std.builtin.Type",
        .signature_0_17 = "@typeInfo(comptime T: type) std.lang.Type",
        .summary = "Returns reflection information about a type; container info holds fields and decls slices, and function info holds params.",
        .summary_0_17 = "Returns reflection information about a type; container info holds parallel arrays (field_names, field_types, field_attrs, decl_names), and function info holds param_types and param_attrs.",
    },
    .{ .name = "@typeName", .signature = "@typeName(T: type) *const [N:0]u8", .summary = "Returns the fully qualified name of a type." },
    .{ .name = "@TypeOf", .signature = "@TypeOf(...) type", .summary = "Returns the peer-resolved type of one or more expressions without evaluating them at runtime." },
    .{
        .name = "@Union",
        .signature = "@Union(comptime layout: std.builtin.Type.ContainerLayout, comptime ArgType: ?type, comptime field_names: []const []const u8, comptime field_types: *const [field_names.len]type, comptime field_attrs: *const [field_names.len]std.builtin.Type.UnionField.Attributes) type",
        .signature_0_17 = "@Union(comptime layout: std.lang.Type.ContainerLayout, comptime ArgType: ?type, comptime field_names: []const []const u8, comptime field_types: *const [field_names.len]type, comptime field_attrs: *const [field_names.len]std.lang.Type.Union.FieldAttributes) type",
        .summary = "Creates a union type from a layout, optional tag or backing type, and parallel field name, type, and attribute arrays.",
    },
    .{ .name = "@unionInit", .signature = "@unionInit(comptime Union: type, comptime active_field_name: []const u8, init_expr) Union", .summary = "Initializes a union with a comptime-known active field name." },
    .{ .name = "@Vector", .signature = "@Vector(len: comptime_int, Element: type) type", .summary = "Creates a SIMD vector type." },
    .{ .name = "@volatileCast", .signature = "@volatileCast(value: anytype) DestType", .summary = "Removes the volatile qualifier from a pointer." },
    .{ .name = "@wasmMemoryGrow", .signature = "@wasmMemoryGrow(index: u32, delta: usize) isize", .summary = "Grows a WebAssembly memory by delta pages and returns the previous size, or -1." },
    .{ .name = "@wasmMemorySize", .signature = "@wasmMemorySize(index: u32) usize", .summary = "Returns the size of a WebAssembly memory in pages." },
    .{ .name = "@workGroupId", .signature = "@workGroupId(comptime dimension: u32) u32", .summary = "Returns the GPU work-group index in a dimension." },
    .{ .name = "@workGroupSize", .signature = "@workGroupSize(comptime dimension: u32) u32", .summary = "Returns the GPU work-group size in a dimension." },
    .{ .name = "@workItemId", .signature = "@workItemId(comptime dimension: u32) u32", .summary = "Returns the GPU work-item index within its work group in a dimension." },
};

/// Case-insensitive sort key comparison on names without the leading `@`.
pub fn nameLessThan(lhs: []const u8, rhs: []const u8) bool {
    const left = if (lhs.len > 0 and lhs[0] == '@') lhs[1..] else lhs;
    const right = if (rhs.len > 0 and rhs[0] == '@') rhs[1..] else rhs;
    return switch (std.ascii.orderIgnoreCase(left, right)) {
        .lt => true,
        .gt => false,
        // Ties (`@Frame`/`@frame`) fall back to byte order: uppercase first.
        .eq => std.mem.order(u8, left, right) == .lt,
    };
}
