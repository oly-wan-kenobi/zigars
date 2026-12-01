//! Tests for the version-keyed builtin catalog: the bundled name set of each
//! release must equal the set read from that release's toolchain sources.
const std = @import("std");
const builtin_catalog = @import("builtin_catalog.zig");

/// Builtin names in Zig 0.16.0 lib/std/zig/BuiltinFn.zig, sorted.
const zig_0_16_names = [_][]const u8{
    "@Enum",              "@EnumLiteral",      "@FieldType",     "@Fn",             "@Frame",          "@Int",                "@Pointer",         "@Struct",
    "@This",              "@Tuple",            "@TypeOf",        "@Union",          "@Vector",         "@abs",                "@addWithOverflow", "@addrSpaceCast",
    "@alignCast",         "@alignOf",          "@as",            "@atomicLoad",     "@atomicRmw",      "@atomicStore",        "@bitCast",         "@bitOffsetOf",
    "@bitReverse",        "@bitSizeOf",        "@branchHint",    "@breakpoint",     "@byteSwap",       "@cDefine",            "@cImport",         "@cInclude",
    "@cUndef",            "@cVaArg",           "@cVaCopy",       "@cVaEnd",         "@cVaStart",       "@call",               "@ceil",            "@clz",
    "@cmpxchgStrong",     "@cmpxchgWeak",      "@compileError",  "@compileLog",     "@constCast",      "@cos",                "@ctz",             "@disableInstrumentation",
    "@disableIntrinsics", "@divExact",         "@divFloor",      "@divTrunc",       "@embedFile",      "@enumFromInt",        "@errorCast",       "@errorFromInt",
    "@errorName",         "@errorReturnTrace", "@exp",           "@exp2",           "@export",         "@extern",             "@field",           "@fieldParentPtr",
    "@floatCast",         "@floatFromInt",     "@floor",         "@frame",          "@frameAddress",   "@hasDecl",            "@hasField",        "@import",
    "@inComptime",        "@intCast",          "@intFromBool",   "@intFromEnum",    "@intFromError",   "@intFromFloat",       "@intFromPtr",      "@log",
    "@log10",             "@log2",             "@max",           "@memcpy",         "@memmove",        "@memset",             "@min",             "@mod",
    "@mulAdd",            "@mulWithOverflow",  "@offsetOf",      "@panic",          "@popCount",       "@prefetch",           "@ptrCast",         "@ptrFromInt",
    "@reduce",            "@rem",              "@returnAddress", "@round",          "@select",         "@setEvalBranchQuota", "@setFloatMode",    "@setRuntimeSafety",
    "@shlExact",          "@shlWithOverflow",  "@shrExact",      "@shuffle",        "@sin",            "@sizeOf",             "@splat",           "@sqrt",
    "@src",               "@subWithOverflow",  "@tagName",       "@tan",            "@trap",           "@trunc",              "@truncate",        "@typeInfo",
    "@typeName",          "@unionInit",        "@volatileCast",  "@wasmMemoryGrow", "@wasmMemorySize", "@workGroupId",        "@workGroupSize",   "@workItemId",
};

/// Builtin names in Zig 0.17.1 lib/std/zig/BuiltinFn.zig, sorted.
const zig_0_17_names = [_][]const u8{
    "@Enum",             "@EnumLiteral",     "@FieldType",     "@Fn",             "@Frame",          "@Int",                    "@Pointer",           "@SpirvType",
    "@Struct",           "@This",            "@Tuple",         "@TypeOf",         "@Union",          "@Vector",                 "@abs",               "@addWithOverflow",
    "@addrSpaceCast",    "@alignCast",       "@alignOf",       "@as",             "@atomicLoad",     "@atomicRmw",              "@atomicStore",       "@backingInt",
    "@bitCast",          "@bitOffsetOf",     "@bitReverse",    "@bitSizeOf",      "@branchHint",     "@breakpoint",             "@byteSwap",          "@cVaArg",
    "@cVaCopy",          "@cVaEnd",          "@cVaStart",      "@call",           "@ceil",           "@clz",                    "@cmpxchgStrong",     "@cmpxchgWeak",
    "@compileError",     "@compileLog",      "@constCast",     "@cos",            "@ctz",            "@disableInstrumentation", "@disableIntrinsics", "@divCeil",
    "@divExact",         "@divFloor",        "@divTrunc",      "@embedFile",      "@enumFromInt",    "@errorCast",              "@errorFromInt",      "@errorName",
    "@errorReturnTrace", "@exp",             "@exp2",          "@export",         "@extern",         "@field",                  "@fieldParentPtr",    "@floatCast",
    "@floatFromInt",     "@floor",           "@frame",         "@frameAddress",   "@fromBackingInt", "@hasDecl",                "@hasField",          "@import",
    "@inComptime",       "@intCast",         "@intFromBool",   "@intFromEnum",    "@intFromError",   "@intFromFloat",           "@intFromPtr",        "@log",
    "@log10",            "@log2",            "@max",           "@memcpy",         "@memmove",        "@memset",                 "@min",               "@mod",
    "@mulAdd",           "@mulWithOverflow", "@offsetOf",      "@panic",          "@popCount",       "@prefetch",               "@ptrCast",           "@ptrFromInt",
    "@reduce",           "@rem",             "@returnAddress", "@round",          "@select",         "@setEvalBranchQuota",     "@setFloatMode",      "@setRuntimeSafety",
    "@shlExact",         "@shlWithOverflow", "@shrExact",      "@shuffle",        "@sin",            "@sizeOf",                 "@splat",             "@sqrt",
    "@src",              "@subWithOverflow", "@tagName",       "@tan",            "@trap",           "@trunc",                  "@truncate",          "@typeInfo",
    "@typeName",         "@unionInit",       "@volatileCast",  "@wasmMemoryGrow", "@wasmMemorySize", "@workGroupId",            "@workGroupSize",     "@workItemId",
};

fn expectNameSet(release: builtin_catalog.Release, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, builtin_catalog.countIn(release));
    for (expected) |name| {
        const entry = builtin_catalog.find(name) orelse {
            std.debug.print("catalog is missing {s}\n", .{name});
            return error.TestExpectedEqual;
        };
        try std.testing.expect(builtin_catalog.availableIn(entry, release));
    }
    for (builtin_catalog.entries) |entry| {
        if (!builtin_catalog.availableIn(entry, release)) continue;
        var found = false;
        for (expected) |name| found = found or std.mem.eql(u8, name, entry.name);
        if (!found) std.debug.print("{s} is not a Zig {s} builtin\n", .{ entry.name, release.text() });
        try std.testing.expect(found);
    }
}

test "bundled builtin name sets equal the toolchain BuiltinFn.zig sets" {
    try expectNameSet(.@"0.16", &zig_0_16_names);
    try expectNameSet(.@"0.17", &zig_0_17_names);
    try std.testing.expectEqual(@as(usize, 128), builtin_catalog.countIn(.@"0.16"));
    try std.testing.expectEqual(@as(usize, 128), builtin_catalog.countIn(.@"0.17"));
    try std.testing.expectEqual(@as(usize, 132), builtin_catalog.entries.len);
    try std.testing.expectEqualStrings("Zig 0.17.1 lib/std/zig/BuiltinFn.zig", builtin_catalog.nameSource(.@"0.17"));
}

test "catalog entries are unique, sorted, and documented" {
    for (builtin_catalog.entries, 0..) |entry, index| {
        try std.testing.expect(entry.name.len > 1 and entry.name[0] == '@');
        try std.testing.expect(std.mem.startsWith(u8, entry.signature, entry.name));
        if (entry.signature_0_17) |signature| try std.testing.expect(std.mem.startsWith(u8, signature, entry.name));
        try std.testing.expect(entry.summary.len > 0);
        if (index > 0) {
            const previous = builtin_catalog.entries[index - 1].name;
            if (!builtin_catalog.nameLessThan(previous, entry.name)) {
                std.debug.print("catalog order: {s} must sort before {s}\n", .{ entry.name, previous });
                return error.TestUnexpectedResult;
            }
        }
        if (entry.renamed_in_0_17) |new_name| {
            const replacement = builtin_catalog.find(new_name).?;
            try std.testing.expectEqual(builtin_catalog.ReleaseSpan.since_0_17, replacement.span);
            try std.testing.expectEqualStrings(entry.name, replacement.previous_name.?);
        }
        if (entry.span == .only_0_16) try std.testing.expect(entry.removal_note != null);
    }
}

test "release views report renames, deprecated aliases, and removals" {
    const backing = builtin_catalog.view(builtin_catalog.find("@backingInt").?, .@"0.17");
    try std.testing.expectEqual(builtin_catalog.Status.available, backing.status);
    try std.testing.expectEqualStrings("0.17", backing.introduced_in.?);
    try std.testing.expectEqualStrings("@intFromEnum", backing.previous_name.?);
    try std.testing.expect(!builtin_catalog.availableIn(builtin_catalog.find("@backingInt").?, .@"0.16"));

    const old_name_016 = builtin_catalog.view(builtin_catalog.find("@intFromEnum").?, .@"0.16");
    try std.testing.expectEqual(builtin_catalog.Status.available, old_name_016.status);
    try std.testing.expectEqualStrings("@backingInt", old_name_016.replacement.?);

    const old_name_017 = builtin_catalog.view(builtin_catalog.find("@enumFromInt").?, .@"0.17");
    try std.testing.expectEqualStrings("deprecated_alias", old_name_017.status.text());
    try std.testing.expectEqualStrings("@fromBackingInt", old_name_017.replacement.?);

    const c_import = builtin_catalog.view(builtin_catalog.find("@cImport").?, .@"0.16");
    try std.testing.expectEqualStrings("0.17", c_import.removed_in.?);
    try std.testing.expect(std.mem.indexOf(u8, c_import.note.?, "addTranslateC") != null);
    try std.testing.expect(!builtin_catalog.availableIn(builtin_catalog.find("@cImport").?, .@"0.17"));

    const struct_016 = builtin_catalog.view(builtin_catalog.find("@Struct").?, .@"0.16");
    const struct_017 = builtin_catalog.view(builtin_catalog.find("@Struct").?, .@"0.17");
    try std.testing.expect(std.mem.indexOf(u8, struct_016.signature, "StructField.Attributes") != null);
    try std.testing.expect(std.mem.indexOf(u8, struct_017.signature, "Struct.FieldAttributes") != null);
    try std.testing.expect(builtin_catalog.find("@missing") == null);
}

test "name ordering ignores the at sign and case" {
    try std.testing.expect(builtin_catalog.nameLessThan("@abs", "@addrSpaceCast"));
    try std.testing.expect(builtin_catalog.nameLessThan("@Frame", "@frame"));
    try std.testing.expect(!builtin_catalog.nameLessThan("@frame", "@Frame"));
    try std.testing.expect(builtin_catalog.nameLessThan("@log10", "@log2"));
}
