//! Tests for ZLS session lifecycle: start, restart, ensureReady, stop, and clear.
//! Integrates with real OS processes (cat/false, and sh scripts that hang) for
//! spawn, reconnect, and bounded-teardown coverage.
const std = @import("std");
const session = @import("session.zig");
const observability = @import("../observability/state.zig");
const DocumentState = @import("documents.zig").DocumentState;
const LspClient = @import("client.zig").LspClient;
const ZlsProcess = @import("process.zig").ZlsProcess;

const Allocator = std.mem.Allocator;
const fs = std.fs;
const heap = std.heap;
const Io = std.Io;
const mem = std.mem;
const testing = std.testing;
const Config = session.Config;
const State = session.State;
const clear = session.clear;
const restart = session.restart;
const ensureReady = session.ensureReady;
const start = session.start;

/// Creates a minimal ZLS session configuration for tests.
fn testConfig() Config {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return .{
        .allocator = testing.allocator,
        .io = testing.io,
        .workspace_root = "/tmp/zigars-zls-session-test",
        .zls_path = "zls",
        .zls_timeout_ms = 30_000,
    };
}

/// Finds an executable in the test PATH fixture.
fn findExecutable(io: Io, candidates: []const []const u8) ![]const u8 {
    for (candidates) |candidate| {
        Io.Dir.accessAbsolute(io, candidate, .{}) catch continue;
        return candidate;
    }
    return error.SkipZigTest;
}

/// Creates a temporary workspace root for tests.
fn tmpRoot(allocator: Allocator, io: Io, tmp_sub_path: []const u8) ![]u8 {
    const rel_base = try fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp_sub_path });
    defer allocator.free(rel_base);
    const base_z = try Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base_z);
    return try fs.path.join(allocator, &.{ base_z[0..], "root" });
}

test "clear drops ZLS pointers" {
    var fake_proc: ZlsProcess = undefined;
    var fake_client: LspClient = undefined;
    var fake_docs: DocumentState = undefined;
    var state = State{
        .process = &fake_proc,
        .client = &fake_client,
        .documents = &fake_docs,
    };

    clear(&state);
    try testing.expect(state.process == null);
    try testing.expect(state.client == null);
    try testing.expect(state.documents == null);
}

test "restart and ensureReady report missing slots" {
    var state = State{};
    const config = testConfig();
    try testing.expectError(error.NotConnected, restart(&state, .{}, config));
    try testing.expectError(error.NotConnected, ensureReady(&state, .{}, config));
}

test "ensureReady returns when the existing client is running" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var threaded: Io.Threaded = .init(heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const pipes = try @import("client_test_support.zig").testPipe();
    defer pipes.read_end.close(io);
    defer pipes.write_end.close(io);

    var client = LspClient.init(testing.allocator, io);
    defer {
        client.zls_stdin = null;
        client.zls_stdout = null;
        client.deinit();
    }
    client.zls_stdin = pipes.write_end;
    client.zls_stdout = pipes.read_end;
    client.running.store(true, .release);

    var state = State{ .client = &client };
    try ensureReady(&state, .{}, testConfig());
    try testing.expect(state.client == &client);
}

test "start initializes through echoing LSP process and records observability" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const allocator = testing.allocator;
    var threaded: Io.Threaded = .init(heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cat_path = try findExecutable(io, &.{ "/bin/cat", "/usr/bin/cat" });

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    const root = try tmpRoot(allocator, io, tmp.sub_path[0..]);
    defer allocator.free(root);

    var proc_slot: ?ZlsProcess = null;
    var client_slot: ?LspClient = null;
    var docs_slot: ?DocumentState = null;
    defer {
        if (docs_slot) |*docs| docs.deinit();
        if (client_slot) |*client| client.deinit();
        if (proc_slot) |*proc| proc.deinit();
    }

    var observed = observability.State{};
    var state = State{ .initialize_response = try allocator.dupe(u8, "old response") };
    defer state.deinit(allocator);
    try start(&state, .{ .process = &proc_slot, .client = &client_slot, .documents = &docs_slot }, .{
        .allocator = allocator,
        .io = io,
        .workspace_root = root,
        .zls_path = cat_path,
        .zls_timeout_ms = 1000,
        .observability = &observed,
    });

    try testing.expectEqualStrings("connected", state.status);
    try testing.expect(state.initialize_response != null);
    // `cat` echoes every message. The echoed `initialize` carries a `method`,
    // so it is a request from the peer, not the answer to ours: the client
    // replies MethodNotFound, and the echo of that reply (same id, no
    // `method`) is what completes the handshake.
    try testing.expect(mem.indexOf(u8, state.initialize_response.?, "\"method\":\"initialize\"") == null);
    try testing.expect(mem.indexOf(u8, state.initialize_response.?, "-32601") != null);
    try testing.expect(docs_slot != null);
    try testing.expectEqual(@as(u64, 1), observed.zls_event_count);
}

test "start replays an existing document state and restart records startup failures" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const allocator = testing.allocator;
    var threaded: Io.Threaded = .init(heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cat_path = try findExecutable(io, &.{ "/bin/cat", "/usr/bin/cat" });
    const false_path = try findExecutable(io, &.{ "/bin/false", "/usr/bin/false" });

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    const root = try tmpRoot(allocator, io, tmp.sub_path[0..]);
    defer allocator.free(root);

    var proc_slot: ?ZlsProcess = null;
    var client_slot: ?LspClient = null;
    var docs_slot: ?DocumentState = DocumentState.initWithIo(allocator, root, io);
    defer {
        if (docs_slot) |*slot_docs| slot_docs.deinit();
        if (client_slot) |*client| client.deinit();
        if (proc_slot) |*proc| proc.deinit();
    }

    var state = State{};
    defer state.deinit(allocator);
    try start(&state, .{ .process = &proc_slot, .client = &client_slot, .documents = &docs_slot }, .{
        .allocator = allocator,
        .io = io,
        .workspace_root = root,
        .zls_path = cat_path,
        .zls_timeout_ms = 1000,
    });
    try testing.expect(state.documents != null);

    var observed = observability.State{};
    // `/bin/false` exits immediately, so the restart failure is a race: the
    // initialize write can hit the dead pipe (BrokenPipe/NotConnected) or the
    // 1ms response wait can expire first (NoResponse/RequestTimeout).
    if (restart(&state, .{ .process = &proc_slot, .client = &client_slot, .documents = &docs_slot }, .{
        .allocator = allocator,
        .io = io,
        .workspace_root = root,
        .zls_path = false_path,
        .zls_timeout_ms = 1,
        .observability = &observed,
    })) {
        return error.TestExpectedError;
    } else |err| switch (err) {
        error.NoResponse, error.BrokenPipe, error.RequestTimeout, error.NotConnected => {},
        else => return err,
    }
    try testing.expect(state.last_failure != null);
}

test "findExecutable reports SkipZigTest when no candidate exists" {
    try testing.expectError(error.SkipZigTest, findExecutable(testing.io, &.{"/definitely/not/a/zigars-test-binary"}));
}

test "restart stops respawning after the consecutive-failure budget is exhausted" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const allocator = testing.allocator;
    var threaded: Io.Threaded = .init(heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const false_path = try findExecutable(io, &.{ "/bin/false", "/usr/bin/false" });

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    const root = try tmpRoot(allocator, io, tmp.sub_path[0..]);
    defer allocator.free(root);

    var proc_slot: ?ZlsProcess = null;
    var client_slot: ?LspClient = null;
    var docs_slot: ?DocumentState = null;
    defer {
        if (docs_slot) |*slot_docs| slot_docs.deinit();
        if (client_slot) |*client| client.deinit();
        if (proc_slot) |*proc| proc.deinit();
    }

    var state = State{};
    defer state.deinit(allocator);
    const config = Config{
        .allocator = allocator,
        .io = io,
        .workspace_root = root,
        .zls_path = false_path,
        .zls_timeout_ms = 1,
        .max_consecutive_failures = 2,
    };
    const slots = session.Slots{ .process = &proc_slot, .client = &client_slot, .documents = &docs_slot };

    // `/bin/false` exits immediately, so each restart fails and burns one unit of
    // the failure budget; two failures exhaust the configured cap of 2.
    var attempts: usize = 0;
    while (attempts < 2) : (attempts += 1) {
        restart(&state, slots, config) catch {};
    }
    try testing.expectEqual(@as(usize, 2), state.consecutive_failures);

    // The next restart must refuse to respawn and return the deterministic
    // terminal error instead of thrashing the child process again.
    try testing.expectError(error.ZlsRestartLimitReached, restart(&state, slots, config));
    try testing.expectEqualStrings("restart limit reached", state.status);
}

test "zlsZigExePath forwards only absolute configured Zig paths to ZLS" {
    const absolute = if (@import("builtin").os.tag == .windows) "C:\\zig\\0.16.0\\zig.exe" else "/opt/zig/0.16.0/zig";
    try testing.expectEqualStrings(absolute, session.zlsZigExePath(absolute).?);
    try testing.expect(session.zlsZigExePath(null) == null);
    try testing.expect(session.zlsZigExePath("") == null);
    try testing.expect(session.zlsZigExePath("zig") == null);
    try testing.expect(session.zlsZigExePath("tools/zig/zig") == null);
}

/// Fake ZLS that never answers: records its pid, then sleeps on, ignoring
/// its stdin.
const hanging_zls_script =
    \\#!/bin/sh
    \\echo $$ > "$0.pid"
    \\exec sleep 30
    \\
;

/// Fake ZLS that completes the handshake by echoing (see the echoing-process
/// test above) but ignores `shutdown`, and after its stdin closes keeps
/// running with its stdout open.
const lingering_zls_script =
    \\#!/bin/sh
    \\echo $$ > "$0.pid"
    \\cat
    \\exec sleep 30
    \\
;

/// Temp workspace root plus an executable fake ZLS script beside it.
const ScriptedZls = struct {
    tmp: testing.TmpDir,
    root: []u8,
    zls_path: []u8,

    fn init(allocator: Allocator, io: Io, script: []const u8) !ScriptedZls {
        _ = try findExecutable(io, &.{ "/bin/sh", "/usr/bin/sh" });
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "root");
        try tmp.dir.writeFile(io, .{ .sub_path = "fake-zls", .data = script, .flags = .{ .permissions = .executable_file } });
        const root = try tmpRoot(allocator, io, tmp.sub_path[0..]);
        errdefer allocator.free(root);
        const zls_path = try fs.path.join(allocator, &.{ fs.path.dirname(root).?, "fake-zls" });
        return .{ .tmp = tmp, .root = root, .zls_path = zls_path };
    }

    fn deinit(self: *ScriptedZls, allocator: Allocator) void {
        allocator.free(self.zls_path);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// The pid the script recorded, or null when it had not started yet.
    fn recordedPid(self: *ScriptedZls, allocator: Allocator, io: Io) !?std.posix.pid_t {
        const text = self.tmp.dir.readFileAlloc(io, "fake-zls.pid", allocator, .limited(64)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => |e| return e,
        };
        defer allocator.free(text);
        return std.fmt.parseInt(std.posix.pid_t, mem.trim(u8, text, " \r\n"), 10) catch null;
    }
};

/// True while `pid` names a process that is running or not yet reaped.
fn processExists(pid: std.posix.pid_t) bool {
    const probe: std.posix.SIG = @fromBackingInt(0);
    std.posix.kill(pid, probe) catch |err| return err != error.ProcessNotFound;
    return true;
}

/// Milliseconds since `started_ns` on the awake clock.
fn elapsedMs(io: Io, started_ns: i96) i64 {
    return @intCast(@divTrunc(Io.Clock.now(.awake, io).nanoseconds - started_ns, std.time.ns_per_ms));
}

test "start gives up on a ZLS that never answers initialize and ends its process" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const allocator = testing.allocator;
    var threaded: Io.Threaded = .init(heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var fake = try ScriptedZls.init(allocator, io, hanging_zls_script);
    defer fake.deinit(allocator);

    var proc_slot: ?ZlsProcess = null;
    var client_slot: ?LspClient = null;
    var docs_slot: ?DocumentState = null;
    defer {
        if (docs_slot) |*docs| docs.deinit();
        if (client_slot) |*client| client.deinit();
        if (proc_slot) |*proc| proc.deinit();
    }

    var state = State{};
    defer state.deinit(allocator);
    const started_ns = Io.Clock.now(.awake, io).nanoseconds;
    try testing.expectError(error.RequestTimeout, start(&state, .{ .process = &proc_slot, .client = &client_slot, .documents = &docs_slot }, .{
        .allocator = allocator,
        .io = io,
        .workspace_root = fake.root,
        .zls_path = fake.zls_path,
        .zls_timeout_ms = 300,
    }));
    // The fake would run for 30 s; the handshake timeout plus a bounded
    // teardown must not wait for it.
    try testing.expect(elapsedMs(io, started_ns) < 10_000);
    try testing.expect(proc_slot == null);
    try testing.expect(client_slot == null);
    try testing.expect(state.client == null);
    if (try fake.recordedPid(allocator, io)) |pid| try testing.expect(!processExists(pid));
}

test "stop ends a ZLS that ignores shutdown and a closed stdin, in bounded time" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const allocator = testing.allocator;
    var threaded: Io.Threaded = .init(heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    _ = try findExecutable(io, &.{ "/bin/cat", "/usr/bin/cat" });
    var fake = try ScriptedZls.init(allocator, io, lingering_zls_script);
    defer fake.deinit(allocator);

    var proc_slot: ?ZlsProcess = null;
    var client_slot: ?LspClient = null;
    var docs_slot: ?DocumentState = null;
    defer {
        if (docs_slot) |*docs| docs.deinit();
        if (client_slot) |*client| client.deinit();
        if (proc_slot) |*proc| proc.deinit();
    }

    var state = State{};
    defer state.deinit(allocator);
    const slots = session.Slots{ .process = &proc_slot, .client = &client_slot, .documents = &docs_slot };
    try start(&state, slots, .{
        .allocator = allocator,
        .io = io,
        .workspace_root = fake.root,
        .zls_path = fake.zls_path,
        .zls_timeout_ms = 5_000,
    });
    try testing.expect(state.running());
    const pid = (try fake.recordedPid(allocator, io)) orelse return error.TestUnexpectedResult;
    try testing.expect(processExists(pid));

    const started_ns = Io.Clock.now(.awake, io).nanoseconds;
    session.stop(&state, slots);
    try testing.expect(elapsedMs(io, started_ns) < 10_000);
    try testing.expectEqualStrings("stopped", state.status);
    try testing.expect(!state.running());
    try testing.expect(state.client == null);
    try testing.expect(proc_slot == null);
    try testing.expect(client_slot == null);
    // Tracked documents stay for a later session; only ZLS is gone.
    try testing.expect(docs_slot != null);
    try testing.expect(!processExists(pid));

    // Stopping again, or without slots, changes nothing.
    session.stop(&state, slots);
    session.stop(&state, .{});
    try testing.expectEqualStrings("stopped", state.status);
}

test "start closes the ZLS pipes once when the client cannot start its threads" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const allocator = testing.allocator;
    var threaded: Io.Threaded = .init(heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cat_path = try findExecutable(io, &.{ "/bin/cat", "/usr/bin/cat" });

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    const root = try tmpRoot(allocator, io, tmp.sub_path[0..]);
    defer allocator.free(root);

    var proc_slot: ?ZlsProcess = null;
    var client_slot: ?LspClient = null;
    var docs_slot: ?DocumentState = null;
    defer {
        if (docs_slot) |*docs| docs.deinit();
        if (client_slot) |*client| client.deinit();
        if (proc_slot) |*proc| proc.deinit();
    }

    var state = State{};
    defer state.deinit(allocator);
    const slots = session.Slots{ .process = &proc_slot, .client = &client_slot, .documents = &docs_slot };
    const config: Config = .{
        .allocator = allocator,
        .io = io,
        .workspace_root = root,
        .zls_path = cat_path,
        .zls_timeout_ms = 1000,
    };
    // `connect` fails after it took the pipes and started the reader thread.
    // The client closes the pipes on the way out; before the fix the process
    // still held them too and closed each one a second time (a debug build
    // stops on the EBADF, a release build could close a reused descriptor).
    const client_mod = @import("client.zig");
    client_mod.fail_next_connect_for_test = true;
    defer client_mod.fail_next_connect_for_test = false;
    try testing.expectError(error.SystemResources, start(&state, slots, config));
    try testing.expect(proc_slot == null);
    try testing.expect(client_slot == null);
    try testing.expect(state.client == null);

    // The session still starts afterwards.
    try start(&state, slots, config);
    try testing.expectEqualStrings("connected", state.status);
}
