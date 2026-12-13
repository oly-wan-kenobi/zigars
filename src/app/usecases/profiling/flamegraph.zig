//! Profiling adapter that executes zflame and maps command/workspace failures to typed results.
const std = @import("std");

const app_context = @import("../../context.zig");
const app_errors = @import("../../errors.zig");
const ports = @import("../../ports.zig");
const artifact_paths = @import("../../../domain/artifact_paths.zig");
const flamegraph_model = @import("../../../domain/profiling/flamegraph.zig");

/// Per-stream cap (bytes) on captured zflame stdout/stderr; the rendered SVG is
/// the stdout body, so this also bounds the largest flamegraph this tool emits.
pub const command_output_limit: usize = 1024 * 1024;
/// Shared zflame format type used by this workflow module.
pub const ZflameFormat = flamegraph_model.ZflameFormat;
/// Shared zflame render options type used by this workflow module.
pub const ZflameRenderOptions = flamegraph_model.ZflameRenderOptions;

/// Carries request data across use case and port boundaries.
pub const Request = struct {
    tool_name: []const u8 = "zig_flamegraph",
    operation: []const u8 = "render_flamegraph",
    input: []const u8,
    input_abs: []const u8,
    output: []const u8,
    output_abs: []const u8,
    format: ZflameFormat,
    options: ZflameRenderOptions = .{},
};

/// An artifact output that needs apply=true: outside `.zigars-cache/` and
/// `zig-out/`, or without the expected extension. Nothing ran.
pub const OutputPolicyFailure = struct {
    /// Caller-supplied argument name (`output` or `intermediate`).
    field: []const u8,
    path: []const u8,
    expected_extension: []const u8,
};

/// Applies the artifact output policy (domain/artifact_paths.zig) to a
/// resolved, canonical output path. Returns null when the write may proceed,
/// error.ProtectedSourcePath when the target is source (refused even with
/// apply=true), or the apply-required failure. `path` and `field` are
/// borrowed into the failure.
pub fn checkOutputPolicy(root: []const u8, field: []const u8, path: []const u8, output_abs: []const u8, expected_extension: []const u8, apply: bool) ports.PortError!?OutputPolicyFailure {
    return switch (artifact_paths.checkResolvedOutput(root, output_abs, expected_extension, apply)) {
        .allowed => null,
        .protected_source => error.ProtectedSourcePath,
        .requires_apply => .{ .field = field, .path = path, .expected_extension = expected_extension },
    };
}

/// An output argument that resolves to the same canonical file as an input
/// or as another output: writing it would replace that file. Nothing ran.
pub const OutputCollision = struct {
    /// Caller-supplied argument name of the refused output.
    field: []const u8,
    path: []const u8,
    /// The argument it collides with, and that argument's path.
    other_field: []const u8,
    other_path: []const u8,
};

/// One named path argument with its resolved, canonical absolute path.
pub const NamedPath = struct {
    field: []const u8,
    path: []const u8,
    abs: []const u8,
};

/// Returns the first output that is the same canonical file as an input or
/// as an earlier output, or null when every output has a file of its own.
/// The slices in the result are borrowed from the arguments.
pub fn findOutputCollision(inputs: []const NamedPath, outputs: []const NamedPath) ?OutputCollision {
    for (outputs, 0..) |output, index| {
        for (inputs) |input| {
            if (sameCanonicalPath(output.abs, input.abs)) return .{ .field = output.field, .path = output.path, .other_field = input.field, .other_path = input.path };
        }
        for (outputs[0..index]) |earlier| {
            if (sameCanonicalPath(output.abs, earlier.abs)) return .{ .field = output.field, .path = output.path, .other_field = earlier.field, .other_path = earlier.path };
        }
    }
    return null;
}

/// Compares two resolved paths, ignoring trailing separators.
fn sameCanonicalPath(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, left, "/\\"), std.mem.trimEnd(u8, right, "/\\"));
}

/// Carries owned argv data across use case and port boundaries.
pub const OwnedArgv = struct {
    items: [][]const u8,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *OwnedArgv, allocator: std.mem.Allocator) void {
        for (self.items) |arg| allocator.free(arg);
        allocator.free(self.items);
        self.* = undefined;
    }
};

/// Carries artifact data across use case and port boundaries.
pub const Artifact = struct {
    backend: []const u8 = "zflame",
    backend_executable_path: []const u8,
    compatibility_status: []const u8 = "rendered_ok",
    bytes: usize,
    sha256: []const u8,
    argv: OwnedArgv,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *Artifact, allocator: std.mem.Allocator) void {
        allocator.free(self.sha256);
        self.argv.deinit(allocator);
        self.* = undefined;
    }
};

/// Carries workspace failure data across use case and port boundaries.
pub const WorkspaceFailure = struct {
    error_info: app_errors.AppError,
    err: ports.PortError,
    path: []const u8,
    abs_path: []const u8,
};

/// Carries backend run failure data across use case and port boundaries.
pub const BackendRunFailure = struct {
    error_info: app_errors.AppError,
    err: ports.PortError,
    argv: OwnedArgv,
    cwd: []const u8,
    timeout_ms: i64,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *BackendRunFailure, allocator: std.mem.Allocator) void {
        self.argv.deinit(allocator);
        self.* = undefined;
    }
};

/// Carries command failure data across use case and port boundaries.
pub const CommandFailure = struct {
    error_info: app_errors.AppError,
    argv: OwnedArgv,
    cwd: []const u8,
    timeout_ms: i64,
    exit_code: i32,
    term: ports.CommandTerm,
    stdout: []const u8,
    stderr: []const u8,
    stdout_truncated: bool,
    stderr_truncated: bool,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *CommandFailure, allocator: std.mem.Allocator) void {
        self.argv.deinit(allocator);
        allocator.free(self.stdout);
        allocator.free(self.stderr);
        self.* = undefined;
    }
};

/// Carries malformed output failure data across use case and port boundaries.
pub const MalformedOutputFailure = struct {
    error_info: app_errors.AppError,
    backend: []const u8,
    format: ZflameFormat,
    input: []const u8,
};

/// Represents failure alternatives carried across the workflow boundary.
pub const Failure = union(enum) {
    workspace_input_read_failed: WorkspaceFailure,
    backend_run_failed: BackendRunFailure,
    command_failed: CommandFailure,
    backend_output_malformed: MalformedOutputFailure,
    workspace_artifact_write_failed: WorkspaceFailure,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *Failure, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .backend_run_failed => |*failure| failure.deinit(allocator),
            .command_failed => |*failure| failure.deinit(allocator),
            else => {},
        }
        self.* = undefined;
    }
};

/// Represents result alternatives carried across the workflow boundary.
pub const Result = union(enum) {
    ok: Artifact,
    err: Failure,

    /// Releases allocations owned by this value; callers must not use owned slices after this returns.
    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |*artifact| artifact.deinit(allocator),
            .err => |*failure| failure.deinit(allocator),
        }
        self.* = undefined;
    }
};

/// Renders a profiler input through zflame, writes the SVG artifact, and returns render metadata.
///
/// Both `request.input` and `request.output` are workspace-relative and reach the
/// backend only as their already-resolved `*_abs` forms, keeping the run inside the
/// sandbox. Failure arms keep argv/cwd/stdout evidence so a caller can reproduce a
/// bad render. On success the returned `Result.ok` owns the cloned argv and SHA-256
/// digest; the caller must `deinit` it. Only Zig errors (e.g. OOM) escape as `!`.
pub fn run(allocator: std.mem.Allocator, context: app_context.ProfilingContext, request: Request) !Result {
    if (request.input.len == 0) return .{ .err = .{ .workspace_input_read_failed = .{
        .error_info = app_errors.missingArgument("input", "workspace-relative profiler input path"),
        .err = error.InvalidRequest,
        .path = request.input,
        .abs_path = request.input_abs,
    } } };
    if (request.output.len == 0) return .{ .err = .{ .workspace_artifact_write_failed = .{
        .error_info = app_errors.missingArgument("output", "workspace-relative SVG output path"),
        .err = error.InvalidRequest,
        .path = request.output,
        .abs_path = request.output_abs,
    } } };

    // Validate workspace readability before invoking the backend so path errors stay distinct.
    const input_probe = context.workspace_store.read(allocator, .{
        .path = request.input,
        .max_bytes = 0,
        .provenance = "zig_flamegraph input readability",
    }) catch |err| return .{ .err = .{ .workspace_input_read_failed = .{
        .error_info = app_errors.toolFailure(
            request.operation,
            "read_workspace_input",
            "workspace_input_read_failed",
            @errorName(err),
            "Pass an existing readable profiler input file inside the configured workspace.",
        ),
        .err = err,
        .path = request.input,
        .abs_path = request.input_abs,
    } } };
    input_probe.deinit(allocator);

    // Backend failures retain argv/cwd evidence; successful stdout becomes the artifact body.
    var argv = try flamegraph_model.buildZflameArgv(allocator, .{
        .executable = context.tool_paths.zflame,
        .format = request.format,
        .input = request.input_abs,
        .options = request.options,
    });
    defer argv.deinit(allocator);

    const timeout_ms = normalizedTimeout(context.timeouts.command_ms);
    var command_result = context.command_runner.run(allocator, .{
        .argv = argv.argv.items,
        .cwd = context.workspace.root,
        .timeout_ms = timeout_ms,
        .max_stdout_bytes = command_output_limit,
        .max_stderr_bytes = command_output_limit,
        .provenance = "zig_flamegraph zflame render",
    }) catch |err| {
        var owned_argv = try cloneArgv(allocator, argv.argv.items);
        var argv_owned = true;
        defer if (argv_owned) owned_argv.deinit(allocator);
        argv_owned = false;
        return .{ .err = .{ .backend_run_failed = .{
            .error_info = app_errors.AppError{
                .category = .backend,
                .operation = "render",
                .phase = "run_zflame",
                .code = "zflame_backend_failed",
                .retryable = true,
                .backend = "zflame",
                .cause = @errorName(err),
                .resolution = "confirm --zflame-path points to an executable zflame binary and that profiler input is readable",
            },
            .err = err,
            .argv = owned_argv,
            .cwd = context.workspace.root,
            .timeout_ms = @intCast(timeout_ms),
        } } };
    };
    defer command_result.deinit(allocator);

    const command_term = command_result.effectiveTerm();
    if (command_term.failed() or command_result.timed_out) {
        var owned_argv = try cloneArgv(allocator, argv.argv.items);
        var argv_owned = true;
        defer if (argv_owned) owned_argv.deinit(allocator);
        const stdout = try allocator.dupe(u8, command_result.stdout);
        var stdout_owned = true;
        defer if (stdout_owned) allocator.free(stdout);
        const stderr = try allocator.dupe(u8, command_result.stderr);
        var stderr_owned = true;
        defer if (stderr_owned) allocator.free(stderr);
        argv_owned = false;
        stdout_owned = false;
        stderr_owned = false;
        return .{ .err = .{ .command_failed = .{
            .error_info = app_errors.AppError{
                .category = .backend,
                .operation = request.operation,
                .phase = "run_zflame",
                .code = "zflame_command_failed",
                .backend = "zflame",
                .resolution = "Inspect stdout/stderr, confirm the profiler input format is correct, and retry with a supported zflame invocation.",
            },
            .argv = owned_argv,
            .cwd = context.workspace.root,
            .timeout_ms = @intCast(timeout_ms),
            .exit_code = command_result.exit_code,
            .term = command_term,
            .stdout = stdout,
            .stderr = stderr,
            .stdout_truncated = command_result.stdout_truncated,
            .stderr_truncated = command_result.stderr_truncated,
        } } };
    }

    // Treat non-SVG stdout as malformed output even when the backend exits cleanly.
    if (!flamegraph_model.looksLikeSvg(command_result.stdout)) return .{ .err = .{ .backend_output_malformed = .{
        .error_info = app_errors.toolFailure(
            request.operation,
            "validate_svg",
            "backend_output_malformed",
            "zflame stdout was not SVG",
            "The zflame command completed but stdout did not look like an SVG document. Run zflame directly with the same input and options.",
        ),
        .backend = "zflame",
        .format = request.format,
        .input = request.input,
    } } };

    _ = context.workspace_store.write(.{
        .path = request.output,
        .bytes = command_result.stdout,
        .create_parent_dirs = true,
        .replace_existing = true,
        .provenance = "zig_flamegraph SVG artifact",
    }) catch |err| return .{ .err = .{ .workspace_artifact_write_failed = .{
        .error_info = app_errors.toolFailure(
            request.operation,
            "workspace_write",
            "workspace_artifact_write_failed",
            @errorName(err),
            "Choose an output path inside the workspace that zigars can create or overwrite.",
        ),
        .err = err,
        .path = request.output,
        .abs_path = request.output_abs,
    } } };

    // Ownership transfers from local clones into the returned artifact on success.
    var owned_argv = try cloneArgv(allocator, argv.argv.items);
    var argv_owned = true;
    defer if (argv_owned) owned_argv.deinit(allocator);
    const hash = try sha256Hex(allocator, command_result.stdout);
    var hash_owned = true;
    defer if (hash_owned) allocator.free(hash);
    argv_owned = false;
    hash_owned = false;

    return .{ .ok = .{
        .backend_executable_path = context.tool_paths.zflame,
        .bytes = command_result.stdout.len,
        .sha256 = hash,
        .argv = owned_argv,
    } };
}

/// Normalizes numeric input into the bounded value used by this workflow.
fn normalizedTimeout(timeout_ms: i64) u64 {
    if (timeout_ms <= 0) return 0;
    return @intCast(timeout_ms);
}

/// Clones argv data into allocator-owned storage.
fn cloneArgv(allocator: std.mem.Allocator, argv: []const []const u8) !OwnedArgv {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const items = try allocator.alloc([]const u8, argv.len);
    var filled: usize = 0;
    errdefer {
        for (items[0..filled]) |arg| allocator.free(arg);
        allocator.free(items);
    }
    for (argv, 0..) |arg, index| {
        items[index] = try allocator.dupe(u8, arg);
        filled += 1;
    }
    return .{ .items = items };
}

/// Computes a lowercase SHA-256 hex digest in allocator-owned storage.
fn sha256Hex(allocator: std.mem.Allocator, data: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return allocator.dupe(u8, &hex);
}

test "flamegraph cloneArgv cleans partial allocations on failure" {
    const argv = &.{ "zflame", "recursive", "stacks.folded" };
    var saw_success = false;
    var saw_oom = false;
    for (0..8) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        if (cloneArgv(failing.allocator(), argv)) |owned| {
            var mutable = owned;
            mutable.deinit(failing.allocator());
            saw_success = true;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
    }
    try std.testing.expect(saw_success);
    try std.testing.expect(saw_oom);
}
