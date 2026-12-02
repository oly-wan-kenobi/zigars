//! W3C Trace Context and Baggage grammar tests for the reserved `_meta` keys.
const std = @import("std");
const trace_context = @import("trace_context.zig");

const valid_traceparent = "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01";

test "traceparent parses version 00 into trace id, parent id, and flags" {
    const parsed = trace_context.parseTraceparent(valid_traceparent).?;
    try std.testing.expectEqualStrings("0af7651916cd43dd8448eb211c80319c", &parsed.trace_id);
    try std.testing.expectEqualStrings("b7ad6b7169203331", &parsed.parent_id);
    try std.testing.expectEqualStrings("01", &parsed.flags);
    // Surrounding whitespace is optional whitespace, not part of the value.
    try std.testing.expect(trace_context.parseTraceparent(" \t" ++ valid_traceparent ++ " ") != null);
}

test "traceparent accepts the prefix of a later version" {
    try std.testing.expect(trace_context.parseTraceparent("01-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01") != null);
    try std.testing.expect(trace_context.parseTraceparent("cc-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01-extra") != null);
    // A later version still needs a dash before anything appended.
    try std.testing.expect(trace_context.parseTraceparent("cc-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01x") == null);
}

test "traceparent rejects malformed values" {
    const rejected = [_][]const u8{
        "",
        "00",
        // Version ff is invalid; version 00 has exactly 55 characters.
        "ff-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01",
        "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01-",
        // Uppercase and non-hex digits.
        "00-0AF7651916CD43DD8448EB211C80319C-b7ad6b7169203331-01",
        "00-0af7651916cd43dd8448eb211c80319g-b7ad6b7169203331-01",
        "0x-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01",
        // All-zero trace and parent ids.
        "00-00000000000000000000000000000000-b7ad6b7169203331-01",
        "00-0af7651916cd43dd8448eb211c80319c-0000000000000000-01",
        // Wrong separators and field widths.
        "00_0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01",
        "00-0af7651916cd43dd8448eb211c80319-cb7ad6b7169203331-01",
    };
    for (rejected) |value| {
        if (trace_context.parseTraceparent(value) != null) {
            std.debug.print("accepted malformed traceparent {s}\n", .{value});
            return error.TestUnexpectedResult;
        }
    }
}

test "traceparent formatting round-trips through the parser" {
    const parsed = trace_context.parseTraceparent(valid_traceparent).?;
    const span = trace_context.spanIdFromBytes(.{ 1, 2, 3, 4, 5, 6, 7, 8 }).?;
    try std.testing.expectEqualStrings("0102030405060708", &span);
    const child = trace_context.formatTraceparent(parsed.trace_id, span, parsed.flags);
    try std.testing.expectEqualStrings("00-0af7651916cd43dd8448eb211c80319c-0102030405060708-01", &child);
    const reparsed = trace_context.parseTraceparent(&child).?;
    try std.testing.expectEqualStrings(&parsed.trace_id, &reparsed.trace_id);
    // An all-zero span id is not a valid parent id.
    try std.testing.expect(trace_context.spanIdFromBytes(@splat(0)) == null);
}

test "tracestate accepts simple and multi-tenant keys" {
    try std.testing.expect(trace_context.isValidTracestate("congo=t61rcWkgMzE"));
    try std.testing.expect(trace_context.isValidTracestate("rojo=00f067aa0ba902b7,congo=t61rcWkgMzE"));
    try std.testing.expect(trace_context.isValidTracestate("rojo=00f067aa0ba902b7 , \tcongo=t61rcWkgMzE"));
    try std.testing.expect(trace_context.isValidTracestate("fw529a3039@dt=d0X1,1a2b@zigars=v a l"));
    // Spaces around members are optional whitespace; inside a value they stay.
    try std.testing.expect(trace_context.isValidTracestate("congo=ends with space "));
    // Empty members are allowed and do not count.
    try std.testing.expect(trace_context.isValidTracestate("a=1,,b=2,"));
    try std.testing.expect(trace_context.isValidTracestate(""));
}

test "tracestate rejects bad keys, values, duplicates, and too many members" {
    const rejected = [_][]const u8{
        "Congo=t61rcWkgMzE",
        "1congo=x",
        "congo",
        "congo=",
        "congo=has,comma",
        "congo=del\x7f",
        "congo=tab\there",
        "congo=a=b",
        "@sys=x",
        "tenant@=x",
        "tenant@1sys=x",
        "rojo=1,rojo=2",
    };
    for (rejected) |value| {
        if (trace_context.isValidTracestate(value)) {
            std.debug.print("accepted malformed tracestate {s}\n", .{value});
            return error.TestUnexpectedResult;
        }
    }
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(std.testing.allocator);
    for (0..33) |index| {
        if (index > 0) try many.append(std.testing.allocator, ',');
        try many.print(std.testing.allocator, "k{d}=v", .{index});
    }
    try std.testing.expect(!trace_context.isValidTracestate(many.items));
    // Thirty-two members are still fine.
    const thirty_two = many.items[0..std.mem.lastIndexOfScalar(u8, many.items, ',').?];
    try std.testing.expect(trace_context.isValidTracestate(thirty_two));
}

test "baggage accepts members with properties and optional whitespace" {
    try std.testing.expect(trace_context.isValidBaggage("userId=alice"));
    try std.testing.expect(trace_context.isValidBaggage("userId=alice,serverNode=DF%2028,isProduction=false"));
    try std.testing.expect(trace_context.isValidBaggage("key1 = value1 ; property1 ; property2=x , key2=value2"));
    try std.testing.expect(trace_context.isValidBaggage("empty="));
}

test "baggage rejects malformed members and oversized values" {
    const rejected = [_][]const u8{
        "",
        "noequals",
        "=value",
        "key=has space",
        "key=\"quoted\"",
        "key=back\\slash",
        "ke y=value",
        "key=value,",
        "key=value;=bad",
    };
    for (rejected) |value| {
        if (trace_context.isValidBaggage(value)) {
            std.debug.print("accepted malformed baggage {s}\n", .{value});
            return error.TestUnexpectedResult;
        }
    }
    const huge = try std.testing.allocator.alloc(u8, trace_context.max_baggage_bytes + 1);
    defer std.testing.allocator.free(huge);
    @memcpy(huge[0..2], "k=");
    @memset(huge[2..], 'v');
    try std.testing.expect(!trace_context.isValidBaggage(huge));
    try std.testing.expect(trace_context.isValidBaggage(huge[0..trace_context.max_baggage_bytes]));
}
