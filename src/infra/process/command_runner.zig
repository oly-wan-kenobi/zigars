//! CommandRunner port implementation: adapts real child-process execution to
//! the app port surface, mapping process/filesystem errors to stable port
//! errors and optionally recording execution telemetry via observability state.
const std = @import("std");

const ports = @import("../../app/ports.zig");
const child_env_mod = @import("child_env.zig");
const command = @import("command.zig");
const observability_mod = @import("../observability/state.zig");

/// Runtime options for adapting subprocess execution to the CommandRunner port.
/// counter and state pointers are borrowed; the caller keeps them alive for
/// the lifetime of the Runner.
pub const Options = struct {
    io: std.Io,
    default_cwd: []const u8,
    default_timeout_ms: i64,
    command_calls: ?*usize = null,
    tool_errors: ?*usize = null,
    observability: ?*observability_mod.State = null,
    cancellation_token: ?ports.CancellationToken = null,
    count_command_calls: bool = true,
    non_exited_exit_code: i32 = -1,
    record_observability: bool = false,
    /// Borrowed child environments built by bootstrap from the parent
    /// environment and the shared allowlist. Null (tests without a bootstrap
    /// environment): `.managed` commands inherit the test process environment
    /// and `.untrusted` commands get an empty environment (fail-closed).
    child_env: ?*const child_env_mod.ChildEnv = null,
    /// Trace context of the MCP request this runner serves; spawned commands
    /// get it as `TRACEPARENT`/`TRACESTATE` (see `child_env.withTrace`).
    trace: ?ports.TraceEnvironment = null,
};

/// CommandRunner port implementation backed by real child processes.
/// Returned stdout/stderr buffers are owned by the caller via the port result.
pub const Runner = struct {
    io: std.Io,
    default_cwd: []const u8,
    default_timeout_ms: i64,
    command_calls: ?*usize = null,
    tool_errors: ?*usize = null,
    observability: ?*observability_mod.State = null,
    cancellation_token: ?ports.CancellationToken = null,
    count_command_calls: bool = true,
    non_exited_exit_code: i32 = -1,
    record_observability: bool = false,
    child_env: ?*const child_env_mod.ChildEnv = null,
    trace: ?ports.TraceEnvironment = null,

    const Self = @This();

    /// Captures defaults and counter pointers; the caller keeps all referenced storage alive.
    pub fn init(options: Options) Self {
        // Capture all required dependencies up front so later calls can stay predictable.
        return .{
            .io = options.io,
            .default_cwd = options.default_cwd,
            .default_timeout_ms = options.default_timeout_ms,
            .command_calls = options.command_calls,
            .tool_errors = options.tool_errors,
            .observability = options.observability,
            .cancellation_token = options.cancellation_token,
            .count_command_calls = options.count_command_calls,
            .non_exited_exit_code = options.non_exited_exit_code,
            .record_observability = options.record_observability,
            .child_env = options.child_env,
            .trace = options.trace,
        };
    }

    /// Exposes this runner through the app port vtable.
    pub fn port(self: *Self) ports.CommandRunner {
        return .{
            .ptr = self,
            .vtable = &.{
                .run = run,
            },
        };
    }

    /// Spawns the requested argv, captures bounded stdout/stderr, and returns
    /// an allocator-owned CommandResult. stdout and stderr slices are owned by
    /// the caller; call result.deinit(allocator) to free them.
    fn run(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.CommandRequest) ports.PortError!ports.CommandResult {
        // Keep this logic centralized so callers observe one consistent behavior path.
        const self: *Self = @ptrCast(@alignCast(ptr));
        const cwd = request.cwd orelse self.default_cwd;
        const timeout_ms = if (request.timeout_ms) |value| saturatingI64(value) else self.default_timeout_ms;
        const stdout_limit = request.max_stdout_bytes orelse command.output_limit;
        const stderr_limit = request.max_stderr_bytes orelse command.output_limit;
        const title = if (request.provenance.len > 0) request.provenance else "zig command";
        // The OS reads each argument up to its first NUL byte, so an argument
        // with an embedded NUL would run as something other than what every
        // check above this port saw. Refuse it before anything is spawned.
        if (argvHasNul(request.argv)) return error.InvalidRequest;
        if (self.count_command_calls) {
            if (self.command_calls) |counter| counter.* += 1;
        }
        const started_ns = std.Io.Clock.now(.real, self.io).nanoseconds;
        // Resolve the child environment for this request's policy.
        var fallback_env: ?child_env_mod.Map = null;
        defer if (fallback_env) |*map| map.deinit();
        const environ_map = self.environFor(request.env, allocator, &fallback_env) catch return error.OutOfMemory;
        // The subprocess run touches only this call's locals (argv, pipes,
        // output buffers), so the token owner may release shared runtime state
        // while it waits; observability is recorded after the section ends.
        if (self.cancellation_token) |token| token.beginBlocking();
        const run_result = command.runWithOutputLimitCancellableEnv(allocator, self.io, cwd, request.argv, timeout_ms, stdout_limit, stderr_limit, self.cancellation_token, environ_map);
        if (self.cancellation_token) |token| token.endBlocking();
        const result = run_result catch |err| {
            self.recordCommand(title, request.argv, elapsedMs(self.io, started_ns), false, @errorName(err));
            if (self.record_observability) {
                if (self.tool_errors) |counter| counter.* += 1;
            }
            return mapPortError(err);
        };
        self.recordCommand(title, request.argv, result.duration_ms, result.succeeded(), null);
        return .{
            .exit_code = commandExitCode(result, self.non_exited_exit_code),
            .term = commandTerm(result.term),
            .stdout = result.stdout,
            .stderr = result.stderr,
            .duration_ms = if (result.duration_ms <= 0) 0 else @intCast(result.duration_ms),
            .timed_out = false,
            .stdout_truncated = result.stdout_truncated,
            .stderr_truncated = result.stderr_truncated,
            .provenance = request.provenance,
            .owns_stdout = true,
            .owns_stderr = true,
        };
    }

    /// Returns the environment for a request's policy: null means "inherit the
    /// parent environment". With a request trace, the chosen environment is
    /// copied into `fallback` with that trace's `TRACEPARENT`/`TRACESTATE`.
    /// When bootstrap supplied no child environments, an `.untrusted` request
    /// gets an empty map allocated into `fallback` (fail-closed rather than
    /// inheriting secrets). The caller must deinit `fallback`.
    fn environFor(self: *Self, policy: ports.EnvPolicy, allocator: std.mem.Allocator, fallback: *?child_env_mod.Map) !?*const child_env_mod.Map {
        return resolveEnviron(self.child_env, if (self.trace) |*value| value else null, policy, allocator, fallback);
    }

    /// Records a command execution event from captured process output.
    fn recordCommand(self: *Self, title: []const u8, argv: []const []const u8, duration_ms: i64, ok: bool, error_name: ?[]const u8) void {
        if (!self.record_observability) return;
        if (self.observability) |state| state.recordCommand(title, argv, duration_ms, ok, error_name);
    }
};

/// The environment for a request's policy (see `Runner.environFor`), shared
/// with the interactive runner. The caller must deinit `fallback`.
pub fn resolveEnviron(
    child_env: ?*const child_env_mod.ChildEnv,
    trace: ?*const ports.TraceEnvironment,
    policy: ports.EnvPolicy,
    allocator: std.mem.Allocator,
    fallback: *?child_env_mod.Map,
) !?*const child_env_mod.Map {
    if (child_env) |env| {
        const base: ?*const child_env_mod.Map = switch (policy) {
            .managed => env.forManagedCommands(),
            .untrusted => env.forUntrustedCommands(),
        };
        const request_trace = trace orelse return base;
        // A request trace overrides the inherited one; inheriting the full
        // parent environment then needs an explicit copy of it.
        const source = base orelse env.parent orelse return null;
        fallback.* = try child_env_mod.withTrace(allocator, source, request_trace);
        return &fallback.*.?;
    }
    return switch (policy) {
        .managed => null,
        .untrusted => blk: {
            fallback.* = try child_env_mod.allowlisted(allocator, null);
            break :blk &fallback.*.?;
        },
    };
}

/// Normalizes process/filesystem failures into the app port error surface.
/// True when any argument contains a NUL byte.
pub fn argvHasNul(argv: []const []const u8) bool {
    for (argv) |arg| {
        if (std.mem.indexOfScalar(u8, arg, 0) != null) return true;
    }
    return false;
}

pub fn mapPortError(err: anyerror) ports.PortError {
    // Preserve a single error-shaping path so callers receive consistent metadata.
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => error.FileNotFound,
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.Timeout => error.Timeout,
        error.RequestTimeout => error.RequestTimeout,
        error.EndOfStream => error.EndOfStream,
        error.BrokenPipe => error.BrokenPipe,
        error.Cancelled => error.Cancelled,
        error.PathOutsideWorkspace => error.PathOutsideWorkspace,
        error.PathTooLong => error.PathTooLong,
        error.EmptyPath => error.EmptyPath,
        error.UnsafeWindowsPath => error.UnsafeWindowsPath,
        error.StreamTooLong => error.StreamTooLong,
        error.InvalidArguments => error.InvalidRequest,
        else => error.Unavailable,
    };
}

/// Maps child-process termination into the domain command status.
fn commandTerm(term: std.process.Child.Term) ports.CommandTerm {
    return switch (term) {
        .exited => |code| .{ .exited = @intCast(code) },
        .signal => .signal,
        .stopped => .stopped,
        .unknown => .unknown,
    };
}

/// Extracts the numeric exit code from a termination status when present.
fn commandExitCode(result: command.RunResult, non_exited_exit_code: i32) i32 {
    return switch (result.term) {
        .exited => |code| @intCast(code),
        else => non_exited_exit_code,
    };
}

/// Converts unsigned counters to i64 without overflow.
fn saturatingI64(value: u64) i64 {
    const max_i64: u64 = @intCast(std.math.maxInt(i64));
    if (value > max_i64) return std.math.maxInt(i64);
    return @intCast(value);
}

/// Converts elapsed nanoseconds to saturated milliseconds.
/// Uses wall-clock (.real) so the duration reflects calendar time for
/// observability records, matching user-visible timeout semantics.
fn elapsedMs(io: std.Io, started_ns: anytype) i64 {
    const duration_ns = std.Io.Clock.now(.real, io).nanoseconds - started_ns;
    if (duration_ns <= 0) return 0;
    return @intCast(@divTrunc(duration_ns, std.time.ns_per_ms));
}

test "environFor applies the bootstrap child environments by policy" {
    // Tests the environment selection directly, without spawning a child: a
    // subprocess with a scrubbed (near-empty) environment under ptrace-based
    // coverage (kcov) corrupts child tracking on Linux and loses coverage for
    // later tests. The live scrub-and-spawn path is covered by the smoke runs.
    const allocator = std.testing.allocator;

    var parent = child_env_mod.Map.init(allocator);
    defer parent.deinit();
    try parent.put("SECRET", "leak-me");
    try parent.put("PATH", "/usr/bin");

    var allowlist_env = try child_env_mod.ChildEnv.init(allocator, &parent, .allowlist);
    defer allowlist_env.deinit();
    var runner = Runner.init(.{ .io = std.testing.io, .default_cwd = ".", .default_timeout_ms = 1000, .child_env = &allowlist_env });
    var fallback: ?child_env_mod.Map = null;
    const managed = (try runner.environFor(.managed, allocator, &fallback)).?;
    try std.testing.expect(managed.get("SECRET") == null);
    try std.testing.expectEqualStrings("/usr/bin", managed.get("PATH").?);
    const untrusted = (try runner.environFor(.untrusted, allocator, &fallback)).?;
    try std.testing.expect(untrusted.get("SECRET") == null);
    try std.testing.expect(fallback == null);

    // --inherit-env: managed commands inherit, untrusted ones stay scrubbed.
    var inherit_env = try child_env_mod.ChildEnv.init(allocator, &parent, .inherit);
    defer inherit_env.deinit();
    var inherit_runner = Runner.init(.{ .io = std.testing.io, .default_cwd = ".", .default_timeout_ms = 1000, .child_env = &inherit_env });
    try std.testing.expect((try inherit_runner.environFor(.managed, allocator, &fallback)) == null);
    try std.testing.expect((try inherit_runner.environFor(.untrusted, allocator, &fallback)).?.get("SECRET") == null);

    // A request trace replaces the inherited trace context for both policies;
    // under --inherit-env the managed command gets the full parent plus the trace.
    try parent.put("TRACEPARENT", "00-11111111111111111111111111111111-2222222222222222-01");
    try parent.put("TRACESTATE", "server=inherited");
    const traceparent = "00-0af7651916cd43dd8448eb211c80319c-0102030405060708-01".*;
    var traced_allowlist = try child_env_mod.ChildEnv.init(allocator, &parent, .allowlist);
    defer traced_allowlist.deinit();
    var traced = Runner.init(.{ .io = std.testing.io, .default_cwd = ".", .default_timeout_ms = 1000, .child_env = &traced_allowlist, .trace = .init(traceparent, null) });
    {
        var traced_fallback: ?child_env_mod.Map = null;
        defer if (traced_fallback) |*map| map.deinit();
        const traced_env = (try traced.environFor(.untrusted, allocator, &traced_fallback)).?;
        try std.testing.expectEqualStrings(&traceparent, traced_env.get("TRACEPARENT").?);
        try std.testing.expect(traced_env.get("TRACESTATE") == null);
        try std.testing.expect(traced_env.get("SECRET") == null);
        try std.testing.expectEqualStrings("/usr/bin", traced_env.get("PATH").?);
    }
    var traced_inherit = Runner.init(.{ .io = std.testing.io, .default_cwd = ".", .default_timeout_ms = 1000, .child_env = &inherit_env, .trace = .init(traceparent, "congo=t61rcWkgMzE") });
    {
        var traced_fallback: ?child_env_mod.Map = null;
        defer if (traced_fallback) |*map| map.deinit();
        const traced_env = (try traced_inherit.environFor(.managed, allocator, &traced_fallback)).?;
        try std.testing.expectEqualStrings("leak-me", traced_env.get("SECRET").?);
        try std.testing.expectEqualStrings(&traceparent, traced_env.get("TRACEPARENT").?);
        try std.testing.expectEqualStrings("congo=t61rcWkgMzE", traced_env.get("TRACESTATE").?);
    }

    // No bootstrap environments: managed inherits, untrusted fails closed to empty.
    var bare = Runner.init(.{ .io = std.testing.io, .default_cwd = ".", .default_timeout_ms = 1000 });
    try std.testing.expect((try bare.environFor(.managed, allocator, &fallback)) == null);
    const empty = (try bare.environFor(.untrusted, allocator, &fallback)).?;
    defer if (fallback) |*map| map.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.count());
}
