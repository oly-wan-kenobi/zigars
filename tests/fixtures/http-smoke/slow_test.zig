//! HTTP smoke fixture: a test that runs long enough (about 3 s) for the
//! streamed `zig_test` call in tools/integration/http/http_stream_smoke.zig to
//! receive `notifications/progress` before its response.
const std = @import("std");

test "runs long enough to report progress" {
    try std.testing.io.sleep(.fromSeconds(3), .awake);
}
