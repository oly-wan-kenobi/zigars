//! Pins the editing write contract against the real filesystem store: a
//! patch session or refactor cancelled after its first source write still
//! finishes or rolls back every file, source writes keep each file's
//! permission bits across apply and revert, preimage archives are created
//! readable by their owner only, and a format apply whose result the file
//! already holds leaves the file untouched.
const std = @import("std");
const builtin = @import("builtin");

const app_context = @import("../../app/context.zig");
const ports = @import("../../app/ports.zig");
const patch_sessions = @import("../../app/usecases/editing/patch_sessions.zig");
const editing_workflows = @import("../../app/usecases/editing/workflows.zig");
const core_commands = @import("../../app/usecases/core/zig_commands.zig");
const session_domain = @import("../../domain/editing/patch_session.zig");
const cancellation = @import("cancellation");
const filesystem = @import("../../infra/workspace/filesystem.zig");
const workspace_mod = @import("../../infra/workspace/workspace.zig");
const fakes = @import("../fakes/root.zig");

/// A temporary workspace root on the real filesystem.
const TempWorkspace = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    workspace: workspace_mod.Workspace,

    fn init(self: *TempWorkspace) !void {
        const io = std.testing.io;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try self.tmp.dir.createDirPath(io, "root/src");
        const base = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", self.tmp.sub_path[0..], "root" });
        defer std.testing.allocator.free(base);
        self.root = try std.Io.Dir.cwd().realPathFileAlloc(io, base, std.testing.allocator);
        errdefer std.testing.allocator.free(self.root);
        self.workspace = try workspace_mod.Workspace.init(std.testing.allocator, io, self.root, null);
    }

    fn deinit(self: *TempWorkspace) void {
        self.workspace.deinit();
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Writes `bytes` to `rel` below the root and sets its mode.
    fn put(self: *TempWorkspace, rel: []const u8, bytes: []const u8, file_mode: std.posix.mode_t) !void {
        const io = std.testing.io;
        const path = try std.fs.path.join(std.testing.allocator, &.{ "root", rel });
        defer std.testing.allocator.free(path);
        try self.tmp.dir.writeFile(io, .{ .sub_path = path, .data = bytes });
        try self.tmp.dir.setFilePermissions(io, path, .fromMode(file_mode), .{});
    }

    fn stat(self: *TempWorkspace, rel: []const u8) !std.Io.File.Stat {
        const path = try std.fs.path.join(std.testing.allocator, &.{ "root", rel });
        defer std.testing.allocator.free(path);
        return self.tmp.dir.statFile(std.testing.io, path, .{});
    }

    fn mode(self: *TempWorkspace, rel: []const u8) !std.posix.mode_t {
        return (try self.stat(rel)).permissions.toMode() & 0o777;
    }

    fn expectContent(self: *TempWorkspace, rel: []const u8, expected: []const u8) !void {
        const path = try std.fs.path.join(std.testing.allocator, &.{ "root", rel });
        defer std.testing.allocator.free(path);
        const bytes = try self.tmp.dir.readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(1 << 20));
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqualStrings(expected, bytes);
    }
};

/// The real store behind a wrapper that requests cancellation of the call
/// right after its first committed source write, and fails the writes of
/// `fail_path`, as a client cancelling mid-apply on a flaky disk would.
const TrippingStore = struct {
    inner: ports.WorkspaceStore,
    state: *cancellation.State,
    fail_path: ?[]const u8 = null,
    trip: bool = true,

    const vtable = ports.WorkspaceStore.VTable{
        .resolve = resolve,
        .read = read,
        .write = write,
        .delete = delete,
        .exists = exists,
        .write_committed = writeCommitted,
        .delete_committed = deleteCommitted,
        .check_cancelled = checkCancelled,
    };

    fn port(self: *TrippingStore) ports.WorkspaceStore {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn of(ptr: *anyopaque) *TrippingStore {
        return @ptrCast(@alignCast(ptr));
    }

    fn resolve(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceResolveRequest) ports.PortError!ports.WorkspaceResolveResult {
        return of(ptr).inner.resolve(allocator, request);
    }

    fn read(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceReadRequest) ports.PortError!ports.WorkspaceReadResult {
        return of(ptr).inner.read(allocator, request);
    }

    fn exists(ptr: *anyopaque, allocator: std.mem.Allocator, request: ports.WorkspaceExistsRequest) ports.PortError!ports.WorkspaceExistsResult {
        return of(ptr).inner.exists(allocator, request);
    }

    fn write(ptr: *anyopaque, request: ports.WorkspaceWriteRequest) ports.PortError!ports.WorkspaceWriteResult {
        return of(ptr).inner.write(request);
    }

    fn delete(ptr: *anyopaque, request: ports.WorkspaceDeleteRequest) ports.PortError!ports.WorkspaceDeleteResult {
        return of(ptr).inner.delete(request);
    }

    fn writeCommitted(ptr: *anyopaque, request: ports.WorkspaceWriteRequest) ports.PortError!ports.WorkspaceWriteResult {
        const self = of(ptr);
        if (self.fail_path) |path| if (std.mem.eql(u8, path, request.path)) return error.AccessDenied;
        const result = try self.inner.writeCommitted(request);
        if (self.trip and request.intent == .source_mutation) {
            self.trip = false;
            self.state.request("client cancelled");
        }
        return result;
    }

    fn deleteCommitted(ptr: *anyopaque, request: ports.WorkspaceDeleteRequest) ports.PortError!ports.WorkspaceDeleteResult {
        return of(ptr).inner.deleteCommitted(request);
    }

    fn checkCancelled(ptr: *anyopaque) ports.PortError!void {
        return of(ptr).inner.checkCancelled();
    }
};

/// Clock whose every reading is one millisecond after the previous one.
const TestClock = struct {
    unix_ms: i64 = 1_700_000_000_000,

    const vtable = ports.ClockAndIds.VTable{ .now = now, .nextId = nextId };

    fn port(self: *TestClock) ports.ClockAndIds {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn now(ptr: *anyopaque) ports.PortError!ports.Instant {
        const self: *TestClock = @ptrCast(@alignCast(ptr));
        self.unix_ms += 1;
        return .{ .unix_ms = self.unix_ms, .monotonic_ms = @intCast(self.unix_ms) };
    }

    fn nextId(_: *anyopaque, _: std.mem.Allocator, _: ports.IdRequest) ports.PortError![]const u8 {
        return error.UnexpectedCall;
    }
};

/// Previews then applies `edits` under `session_id` the way a client does.
fn applySession(context: app_context.EditingContext, session_id: []const u8, edits: []const patch_sessions.Replacement) !patch_sessions.ReplacementResult {
    const allocator = std.testing.allocator;
    var preview = try patch_sessions.replacementSession(allocator, context, .{ .operation = .preview, .session_id = session_id, .replacements = edits, .apply = false });
    defer preview.deinit(allocator);
    return patch_sessions.replacementSession(allocator, context, .{
        .operation = .apply,
        .session_id = session_id,
        .replacements = edits,
        .expected_preimages = preview.expected_preimages,
        .apply = true,
    });
}

test "patch session cancelled mid-apply restores every file and keeps file modes on disk" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var temp: TempWorkspace = undefined;
    try temp.init();
    defer temp.deinit();
    try temp.put("src/a.zig", "const a = 1;\n", 0o600);
    try temp.put("src/b.zig", "const b = 1;\n", 0o755);
    try temp.put("src/c.zig", "const c = 1;\n", 0o640);
    const edits = [_]patch_sessions.Replacement{
        .{ .file = "src/a.zig", .content = "const a = 2;\n" },
        .{ .file = "src/b.zig", .content = "const b = 2;\n" },
        .{ .file = "src/c.zig", .content = "const c = 2;\n" },
    };

    // The token trips after the first source write and the last write fails:
    // with every store call honouring the token, the rollback used to be
    // refused too and left a.zig and b.zig modified.
    {
        var state: cancellation.State = .{};
        var store = filesystem.Store.init(&temp.workspace, std.testing.io, .{ .cancellation_token = state.token() });
        var tripping: TrippingStore = .{ .inner = store.port(), .state = &state, .fail_path = "src/c.zig" };
        var clock: TestClock = .{};
        const context: app_context.EditingContext = .{
            .workspace = .{ .root = temp.root, .cache_root = temp.root },
            .workspace_store = tripping.port(),
            .clock_and_ids = clock.port(),
        };
        try std.testing.expectError(error.AccessDenied, applySession(context, "cancel-fs", &edits));
        try std.testing.expect(state.token().isCancelled());
        try temp.expectContent("src/a.zig", "const a = 1;\n");
        try temp.expectContent("src/b.zig", "const b = 1;\n");
        try temp.expectContent("src/c.zig", "const c = 1;\n");
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), try temp.mode("src/a.zig"));
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), try temp.mode("src/b.zig"));
        // The preimage archives are copies of source: owner-only.
        const archive = try session_domain.preimageArchivePath(std.testing.allocator, "cancel-fs", 1, 1, "src/b.zig");
        defer std.testing.allocator.free(archive);
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), try temp.mode(archive));
    }

    // Tripped after the first source write with nothing failing, the apply
    // runs to the end; a later revert restores the bytes, and both keep modes.
    {
        var state: cancellation.State = .{};
        var store = filesystem.Store.init(&temp.workspace, std.testing.io, .{ .cancellation_token = state.token() });
        var tripping: TrippingStore = .{ .inner = store.port(), .state = &state };
        var clock: TestClock = .{};
        const context: app_context.EditingContext = .{
            .workspace = .{ .root = temp.root, .cache_root = temp.root },
            .workspace_store = tripping.port(),
            .clock_and_ids = clock.port(),
        };
        var applied = try applySession(context, "finish-fs", &edits);
        defer applied.deinit(std.testing.allocator);
        try std.testing.expect(applied.applied);
        try temp.expectContent("src/a.zig", "const a = 2;\n");
        try temp.expectContent("src/b.zig", "const b = 2;\n");
        try temp.expectContent("src/c.zig", "const c = 2;\n");
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), try temp.mode("src/a.zig"));
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), try temp.mode("src/b.zig"));
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o640), try temp.mode("src/c.zig"));
    }
    {
        var store = filesystem.Store.init(&temp.workspace, std.testing.io, .{});
        var clock: TestClock = .{};
        const context: app_context.EditingContext = .{
            .workspace = .{ .root = temp.root, .cache_root = temp.root },
            .workspace_store = store.port(),
            .clock_and_ids = clock.port(),
        };
        var reverted = try patch_sessions.revert(std.testing.allocator, context, .{ .session_id = "finish-fs", .apply = true });
        defer reverted.deinit(std.testing.allocator);
        try std.testing.expect(reverted.ok.applied);
        try temp.expectContent("src/a.zig", "const a = 1;\n");
        try temp.expectContent("src/b.zig", "const b = 1;\n");
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), try temp.mode("src/a.zig"));
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), try temp.mode("src/b.zig"));
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o640), try temp.mode("src/c.zig"));
    }
}

test "format apply leaves an already formatted file untouched on disk" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var temp: TempWorkspace = undefined;
    try temp.init();
    defer temp.deinit();
    const tidy = "const x = 1;\n";
    try temp.put("src/main.zig", tidy, 0o644);
    const before = try temp.stat("src/main.zig");

    var store = filesystem.Store.init(&temp.workspace, std.testing.io, .{});
    var runner = fakes.FakeCommandRunner.init(std.testing.allocator);
    defer runner.deinit();
    // `zig fmt` leaves the preview copy as it is: the file is already formatted.
    const preview_name = try std.fmt.allocPrint(std.testing.allocator, "{x:0>16}.zig", .{std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, "src/main.zig"), tidy)});
    defer std.testing.allocator.free(preview_name);
    const preview_abs = try std.fs.path.join(std.testing.allocator, &.{ temp.root, ".zigars-cache", "format-preview", preview_name });
    defer std.testing.allocator.free(preview_abs);
    try runner.expectRun(.{
        .argv = &.{ "zig", "fmt", preview_abs },
        .cwd = temp.root,
        .timeout_ms = 1000,
        .max_stdout_bytes = core_commands.command_output_limit,
        .max_stderr_bytes = core_commands.command_output_limit,
        .provenance = "editing.format.preview.run",
    }, .{ .exit_code = 0 });
    const context: app_context.CoreCommandContext = .{
        .workspace = .{ .root = temp.root, .cache_root = temp.root },
        .tool_paths = .{ .zig = "zig" },
        .timeouts = .{ .command_ms = 1000 },
        .zls_state = .{},
        .command_runner = runner.port(),
        .workspace_store = store.port(),
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try editing_workflows.formatValue(arena.allocator(), context, "src/main.zig", null, true, 1000);
    try std.testing.expect(value.object.get("applied").?.bool);
    try std.testing.expect(!value.object.get("changed").?.bool);
    const after = try temp.stat("src/main.zig");
    try std.testing.expectEqual(before.inode, after.inode);
    try std.testing.expectEqual(before.mtime.nanoseconds, after.mtime.nanoseconds);
    try runner.verify();
}
