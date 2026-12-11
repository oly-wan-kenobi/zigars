//! Tests for Logger level filtering and correlation-prefix formatting.

const std = @import("std");
const logging = @import("logging.zig");

const Logger = logging.Logger;

test "disabled logger accepts messages without an IO sink" {
    const logger = Logger.disabled();
    logger.info("test", "ignored {s}", .{"message"});
}

test "correlation prefix includes request and optional tool fields" {
    var buffer: [128]u8 = undefined;
    const request = logging.formatCorrelationPrefix(&buffer, .{
        .trace_id = "00000001",
        .request_id = "42",
        .method = "tools/call",
        .tool_name = "zig_check",
    });
    try std.testing.expectEqualStrings("trace=00000001 req=42 method=tools/call tool=zig_check", request);

    const notification = logging.formatCorrelationPrefix(&buffer, .{
        .trace_id = "00000002",
        .request_id = "null",
        .method = "notifications/initialized",
    });
    try std.testing.expectEqualStrings("trace=00000002 req=null method=notifications/initialized", notification);
}

test "correlation prefix escapes control bytes and caps each field (G3)" {
    var buffer: [320]u8 = undefined;
    // An id that ends its line and forges another, a tool name that clears
    // the screen: both used to reach stderr byte for byte.
    const forged = logging.formatCorrelationPrefix(&buffer, .{
        .trace_id = "00000003",
        .request_id = "abc\n[zigars/main] error: FAKE-ID",
        .method = "ping\r",
        .tool_name = "zig_nope\x1b[2J\x00\xff",
    });
    try std.testing.expectEqualStrings(
        "trace=00000003 req=abc\\x0a[zigars/main] error: FAKE-ID method=ping\\x0d tool=zig_nope\\x1b[2J\\x00\\xff",
        forged,
    );

    const long: [500]u8 = @splat('m');
    const capped = logging.formatCorrelationPrefix(&buffer, .{
        .trace_id = "00000004",
        .request_id = &long,
        .method = &long,
        .tool_name = &long,
    });
    const field = @as([logging.max_prefix_field_len - 3]u8, @splat('m')) ++ "...";
    try std.testing.expectEqualStrings("trace=00000004 req=" ++ field ++ " method=" ++ field ++ " tool=" ++ field, capped);
}
