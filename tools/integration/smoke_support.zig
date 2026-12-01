//! Slim shared entrypoint for the integration smoke suite. Re-exports the
//! focused helpers from `common/` so fixture files use a single `smoke.*`
//! import surface. The actual logic lives in the sibling modules; only add
//! policy here when it applies uniformly across HTTP and stdio fixtures.

const json_query = @import("../common/json_query.zig");
const smoke_assert = @import("common/smoke_assert.zig");
const smoke_http = @import("common/smoke_http.zig");
const smoke_initialize = @import("common/smoke_initialize.zig");
const smoke_port = @import("common/smoke_port.zig");
const smoke_stderr = @import("common/smoke_stderr.zig");

/// JSON path lookup shared with the contract fixtures.
pub const valueAt = json_query.valueAt;

/// Base port used by deterministic loopback-port selection.
pub const port_base = smoke_port.port_base;
/// Search window used by deterministic loopback-port selection.
pub const port_window = smoke_port.port_window;
/// Real-clock nanosecond timestamp helper for temporary workspace names.
pub const nowNs = smoke_port.nowNs;
/// Deterministic port candidate helper for retry loops.
pub const candidatePort = smoke_port.candidatePort;
/// Live bind-probe helper that returns a currently-free loopback port.
pub const reserveLoopbackPort = smoke_port.reserveLoopbackPort;
/// Best-effort deterministic port picker retained for callers without retry logic.
pub const pickPort = smoke_port.pickPort;

/// Parsed HTTP `tools/call` envelope returned by smoke helpers.
pub const ToolCallResult = smoke_http.ToolCallResult;
/// Calls an HTTP MCP tool and returns the parsed tool envelope.
pub const callHttpTool = smoke_http.callHttpTool;
/// Calls an HTTP MCP tool and returns the structured content object.
pub const callHttpToolJson = smoke_http.callHttpToolJson;
/// Asserts whether the parsed tool envelope was marked as an MCP tool error.
pub const expectToolIsError = smoke_http.expectToolIsError;
/// Sends a JSON-RPC request (with the recorded session) over HTTP and returns the response bytes.
pub const rpc = smoke_http.rpc;
/// Opens an HTTP MCP session with `initialize` and records its id for `rpc`.
pub const initializeHttpSession = smoke_http.initializeSession;
/// The session id recorded by `initializeHttpSession`, if any.
pub const httpSession = smoke_http.session;
/// Extracts the `Mcp-Session-Id` header from a raw HTTP response.
pub const sessionHeader = smoke_http.sessionHeader;
/// Records the HTTP bearer token that `rpc` sends.
pub const setHttpBearerToken = smoke_http.setBearerToken;
/// The HTTP bearer token recorded by `setHttpBearerToken`, if any.
pub const httpBearerToken = smoke_http.bearerToken;
/// Sends a raw HTTP request to the smoke server and returns the response bytes.
pub const rawHttp = smoke_http.rawHttp;
/// Asserts that a raw HTTP response contains an expected byte sequence.
pub const assertRawHttpContains = smoke_http.assertRawHttpContains;
/// Asserts that an HTTP JSON-RPC response contains an expected byte sequence.
pub const assertHttpRpcContains = smoke_http.assertHttpRpcContains;

/// Converts fixture-relative paths into absolute paths for smoke requests.
pub const absolutePath = smoke_assert.absolutePath;
/// Finds a named tool in a `tools/list` response.
pub const findTool = smoke_assert.findTool;
/// Recursively compares JSON values and reports the failing path.
pub const expectJsonEq = smoke_assert.expectJsonEq;
/// Asserts that a fixture path was not created by a negative scenario.
pub const expectFileAbsent = smoke_assert.expectFileAbsent;
/// Compares strings with a labeled diagnostic on mismatch.
pub const expectStringEq = smoke_assert.expectStringEq;
/// Reads the trust manifest link from an `initialize` result's `_meta`.
pub const trustManifestUri = smoke_initialize.trustManifestUri;
/// Asserts an RFC 3339 UTC millisecond timestamp (MCP task times).
pub const expectRfc3339Utc = smoke_assert.expectRfc3339Utc;
/// Enforces scenario-count floors for broad smoke coverage.
pub const assertMinimumCount = smoke_assert.assertMinimumCount;
/// Shared stderr diagnostic helper for fixture assertions.
pub const stderrPrint = smoke_assert.stderrPrint;

/// File-backed capture of a spawned server's stderr, scanned for leak reports.
pub const StderrCapture = smoke_stderr.StderrCapture;
/// Counts DebugAllocator leak report lines in captured stderr text.
pub const leakReportCount = smoke_stderr.leakReportCount;

test {
    _ = smoke_assert;
    _ = smoke_initialize;
    _ = smoke_http;
    _ = smoke_port;
    _ = smoke_stderr;
}
