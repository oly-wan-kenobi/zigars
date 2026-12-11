//! Tests for the ZLS Gateway port facade.
//! Pins capability probing from the cached initialize response, sync
//! routing (dirty vs disk-open), raw request forwarding, the restart a
//! call makes when ZLS is not running, document status and close, the
//! Unavailable error path when ZLS cannot be started, diagnostics that skip a
//! notification for an older document version, and non-regular files
//! reported as the caller's error.
const std = @import("std");
const Gateway = @import("gateway.zig").Gateway;
const zls_session = @import("session.zig");
const Workspace = @import("../workspace/workspace.zig").Workspace;
const LspTransport = @import("transport.zig").LspTransport;

/// Creates a temporary workspace and seed document for ZLS gateway tests.
fn testWorkspace() Workspace {
    return .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .root = "/workspace",
        .cache_root = "/workspace/.zigars-cache",
    };
}

/// Creates a minimal ZLS session configuration for tests.
fn testConfig() zls_session.Config {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .workspace_root = "/workspace",
        .zls_path = "zls",
        .zls_timeout_ms = 30_000,
    };
}

/// Creates a temporary workspace root for tests.
fn tmpRoot(allocator: std.mem.Allocator, io: std.Io, tmp_sub_path: []const u8) ![]u8 {
    const rel_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp_sub_path });
    defer allocator.free(rel_base);
    const base = try std.Io.Dir.cwd().realPathFileAlloc(io, rel_base, allocator);
    defer allocator.free(base);
    return try std.fs.path.join(allocator, &.{ base, "root" });
}

test "gateway capability reads initialized ZLS capability state" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const lsp_client_mod = @import("client.zig");
    // The gateway asks a running session only; a session that is not running
    // is restarted first (see the restart tests below).
    const pipes = try @import("client_test_support.zig").testPipe();
    defer pipes.read_end.close(std.testing.io);
    defer pipes.write_end.close(std.testing.io);
    var client = lsp_client_mod.LspClient.init(std.testing.allocator, std.testing.io);
    defer {
        client.zls_stdin = null;
        client.zls_stdout = null;
        client.deinit();
    }
    client.zls_stdin = pipes.write_end;
    client.zls_stdout = pipes.read_end;
    client.running.store(true, .release);

    var workspace = testWorkspace();
    var state = zls_session.State{
        .client = &client,
        .initialize_response = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{\"hoverProvider\":{},\"definitionProvider\":false}}}",
    };
    var gateway = Gateway.init(.{
        .allocator = std.testing.allocator,
        .workspace = &workspace,
        .state = &state,
        .config = testConfig(),
    });

    const hover = try gateway.port().capability(.{ .capability = "hoverProvider" });
    try std.testing.expect(hover.supported);
    try std.testing.expectEqualStrings("initialize_response", hover.basis);

    const definition = try gateway.port().capability(.{ .capability = "definitionProvider" });
    try std.testing.expect(!definition.supported);
    try std.testing.expectEqualStrings("definitionProvider", definition.capability);

    const missing = try gateway.port().capability(.{ .capability = "referencesProvider" });
    try std.testing.expect(!missing.supported);
}

test "gateway capability reports unavailable before a client is connected" {
    var workspace = testWorkspace();
    var state = zls_session.State{
        .initialize_response = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{\"hoverProvider\":true}}}",
    };
    var gateway = Gateway.init(.{
        .allocator = std.testing.allocator,
        .workspace = &workspace,
        .state = &state,
        .config = testConfig(),
    });

    try std.testing.expectError(error.Unavailable, gateway.port().capability(.{ .capability = "hoverProvider" }));
}

test "gateway syncs documents and forwards raw ZLS requests" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const lsp_client_mod = @import("client.zig");
    const documents_mod = @import("documents.zig");
    const support = @import("client_test_support.zig");
    const allocator = std.testing.allocator;
    var client_threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer client_threaded.deinit();
    var fake_threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer fake_threaded.deinit();
    const client_io = client_threaded.io();
    const fake_io = fake_threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(client_io, "root/src");
    try tmp.dir.writeFile(client_io, .{ .sub_path = "root/src/disk.zig", .data = "const disk = true;\n" });
    const root = try tmpRoot(allocator, client_io, tmp.sub_path[0..]);
    defer allocator.free(root);

    const to_server = try support.testPipe();
    const from_server = try support.testPipe();
    var fake = support.FakeZls{
        .allocator = std.heap.smp_allocator,
        .io = fake_io,
        .read_end = to_server.read_end,
        .write_end = from_server.write_end,
    };
    const fake_thread = try std.Thread.spawn(.{}, support.FakeZls.run, .{&fake});

    var client = lsp_client_mod.LspClient.init(allocator, client_io);
    defer client.deinit();
    try client.connect(to_server.write_end, from_server.read_end, null);
    defer {
        client.shutdown() catch {};
        fake_thread.join();
    }

    const init_response = try client.initialize(allocator, "file:///workspace");
    defer allocator.free(init_response);
    var docs = documents_mod.DocumentState.initWithIo(allocator, root, client_io);
    defer docs.deinit();
    var workspace = Workspace{
        .allocator = allocator,
        .io = client_io,
        .root = root,
        .cache_root = root,
    };
    var counter: usize = 0;
    var state = zls_session.State{
        .client = &client,
        .documents = &docs,
        .initialize_response = init_response,
    };
    var gateway = Gateway.init(.{
        .allocator = allocator,
        .workspace = &workspace,
        .state = &state,
        .config = testConfig(),
        .request_counter = &counter,
    });

    const synced = try gateway.port().sync(allocator, .{ .file = "src/live.zig", .content = "const live = true;\n" });
    defer synced.deinit(allocator);
    try std.testing.expectEqualStrings("sync_text", synced.basis);

    const opened = try gateway.port().sync(allocator, .{ .file = "src/disk.zig" });
    defer opened.deinit(allocator);
    try std.testing.expectEqualStrings("ensure_open", opened.basis);

    const response = try gateway.port().request(allocator, .{
        .method = "textDocument/hover",
        .payload = "{\"textDocument\":{\"uri\":\"file:///workspace/src/live.zig\"},\"position\":{\"line\":0,\"character\":6}}",
    });
    defer response.deinit(allocator);
    try std.testing.expectEqualStrings("textDocument/hover", response.method);
    try std.testing.expect(std.mem.indexOf(u8, response.payload, "fake hover") != null);
    try std.testing.expectEqual(@as(usize, 1), counter);
}

test "gateway returns the diagnostics ZLS publishes for a synced document" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const lsp_client_mod = @import("client.zig");
    const documents_mod = @import("documents.zig");
    const support = @import("client_test_support.zig");
    const allocator = std.testing.allocator;
    var client_threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer client_threaded.deinit();
    var fake_threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer fake_threaded.deinit();
    const client_io = client_threaded.io();
    const fake_io = fake_threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(client_io, "root/src");
    try tmp.dir.writeFile(client_io, .{ .sub_path = "root/src/disk.zig", .data = "const disk = true;\n" });
    const root = try tmpRoot(allocator, client_io, tmp.sub_path[0..]);
    defer allocator.free(root);

    const to_server = try support.testPipe();
    const from_server = try support.testPipe();
    var fake = support.FakeZls{
        .allocator = std.heap.smp_allocator,
        .io = fake_io,
        .read_end = to_server.read_end,
        .write_end = from_server.write_end,
    };
    const fake_thread = try std.Thread.spawn(.{}, support.FakeZls.run, .{&fake});

    // A short request timeout keeps the no-publication case below quick; the
    // fake publishes within milliseconds of each sync.
    var client = lsp_client_mod.LspClient.initWithTimeout(allocator, client_io, 2_000);
    defer client.deinit();
    try client.connect(to_server.write_end, from_server.read_end, null);
    defer {
        client.shutdown() catch {};
        fake_thread.join();
    }

    const init_response = try client.initialize(allocator, "file:///workspace");
    defer allocator.free(init_response);
    var docs = documents_mod.DocumentState.initWithIo(allocator, root, client_io);
    defer docs.deinit();
    var workspace = Workspace{ .allocator = allocator, .io = client_io, .root = root, .cache_root = root };
    var state = zls_session.State{ .client = &client, .documents = &docs, .initialize_response = init_response };
    var gateway = Gateway.init(.{ .allocator = allocator, .workspace = &workspace, .state = &state, .config = testConfig() });

    // Opening the document sends didOpen (version 1): the answer is the
    // notification published after it.
    const opened = try gateway.port().publishedDiagnostics(allocator, .{ .file = "src/disk.zig" });
    defer opened.deinit(allocator);
    try std.testing.expectEqualStrings("textDocument/publishDiagnostics", opened.method);
    try std.testing.expect(std.mem.indexOf(u8, opened.payload, "fake warning v1") != null);

    // Already open and unchanged: nothing is sent, and the cached notification is the answer.
    const cached = try gateway.port().publishedDiagnostics(allocator, .{ .file = "src/disk.zig" });
    defer cached.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, cached.payload, "fake warning v1") != null);

    // New content sends didChange (version 2); only the newer notification counts.
    const changed = try gateway.port().publishedDiagnostics(allocator, .{ .file = "src/disk.zig", .content = "const disk = false;\n" });
    defer changed.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, changed.payload, "fake warning v2") != null);

    // Paths still resolve through the workspace sandbox.
    try std.testing.expectError(error.PathOutsideWorkspace, gateway.port().publishedDiagnostics(allocator, .{ .file = "../escape.zig" }));

    // A document ZLS never published for times out.
    try std.testing.expectError(error.RequestTimeout, client.waitForDiagnostics(allocator, "file:///nowhere.zig", null, null, null));
}

/// Fake ZLS for restart tests: waits for the first request line, answers
/// `initialize` (always id 1 on a fresh client) with a hover capability, then
/// swallows its input until stdin closes. The shell stays alive around `cat`
/// so the stdout pipe the client reads stays open.
const answering_zls_script =
    \\#!/bin/sh
    \\IFS= read -r first_header
    \\body='{"jsonrpc":"2.0","id":1,"result":{"capabilities":{"hoverProvider":true}}}'
    \\printf 'Content-Length: %d\r\n\r\n%s' "${#body}" "$body"
    \\cat >/dev/null
    \\
;

/// First existing path among `candidates`, else SkipZigTest.
fn requireExecutable(io: std.Io, candidates: []const []const u8) ![]const u8 {
    for (candidates) |candidate| {
        std.Io.Dir.accessAbsolute(io, candidate, .{}) catch continue;
        return candidate;
    }
    return error.SkipZigTest;
}

test "gateway starts or restarts ZLS before it reports a capability" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const LspClient = @import("client.zig").LspClient;
    const DocumentState = @import("documents.zig").DocumentState;
    const ZlsProcess = @import("process.zig").ZlsProcess;
    const allocator = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    _ = try requireExecutable(io, &.{ "/bin/sh", "/usr/bin/sh" });
    _ = try requireExecutable(io, &.{ "/bin/cat", "/usr/bin/cat" });

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.writeFile(io, .{ .sub_path = "fake-zls", .data = answering_zls_script, .flags = .{ .permissions = .executable_file } });
    const root = try tmpRoot(allocator, io, tmp.sub_path[0..]);
    defer allocator.free(root);
    const zls_path = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(root).?, "fake-zls" });
    defer allocator.free(zls_path);

    var proc_slot: ?ZlsProcess = null;
    var client_slot: ?LspClient = null;
    var docs_slot: ?DocumentState = null;
    defer {
        if (docs_slot) |*docs| docs.deinit();
        if (client_slot) |*client| client.deinit();
        if (proc_slot) |*proc| proc.deinit();
    }
    var state = zls_session.State{};
    defer state.deinit(allocator);
    var workspace = Workspace{ .allocator = allocator, .io = io, .root = root, .cache_root = root };
    var gateway = Gateway.init(.{
        .allocator = allocator,
        .workspace = &workspace,
        .state = &state,
        .slots = .{ .process = &proc_slot, .client = &client_slot, .documents = &docs_slot },
        .config = .{
            .allocator = allocator,
            .io = io,
            .workspace_root = root,
            .zls_path = zls_path,
            .zls_timeout_ms = 5_000,
        },
    });

    // Nothing runs yet: the capability check starts ZLS instead of reporting
    // it unavailable.
    const first = try gateway.port().capability(.{ .capability = "hoverProvider" });
    try std.testing.expect(first.supported);
    try std.testing.expectEqual(@as(usize, 1), state.restart_attempts);
    try std.testing.expect(state.running());

    // ZLS dies between calls; once the client has noticed, the next
    // capability check brings it back.
    proc_slot.?.kill();
    var waited_ms: usize = 0;
    while (state.running() and waited_ms < 5_000) : (waited_ms += 5) {
        try io.sleep(std.Io.Duration.fromMilliseconds(5), .awake);
    }
    try std.testing.expect(!state.running());

    const second = try gateway.port().capability(.{ .capability = "hoverProvider" });
    try std.testing.expect(second.supported);
    try std.testing.expectEqual(@as(usize, 2), state.restart_attempts);
    const status = gateway.port().sessionStatus().?;
    try std.testing.expect(status.running);
    try std.testing.expectEqualStrings("connected", status.status);
    try std.testing.expectEqual(@as(usize, 2), status.restart_attempts);
}

test "gateway reports unavailable only after its restart attempts fail" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const LspClient = @import("client.zig").LspClient;
    const DocumentState = @import("documents.zig").DocumentState;
    const ZlsProcess = @import("process.zig").ZlsProcess;
    const allocator = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const false_path = try requireExecutable(io, &.{ "/bin/false", "/usr/bin/false" });

    var tmp = std.testing.tmpDir(.{});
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
    var state = zls_session.State{};
    defer state.deinit(allocator);
    var workspace = Workspace{ .allocator = allocator, .io = io, .root = root, .cache_root = root };
    var gateway = Gateway.init(.{
        .allocator = allocator,
        .workspace = &workspace,
        .state = &state,
        .slots = .{ .process = &proc_slot, .client = &client_slot, .documents = &docs_slot },
        .config = .{
            .allocator = allocator,
            .io = io,
            .workspace_root = root,
            .zls_path = false_path,
            .zls_timeout_ms = 200,
            .max_consecutive_failures = 2,
        },
    });

    // `/bin/false` exits at once, so every start fails; each call still tries.
    try std.testing.expectError(error.Unavailable, gateway.port().capability(.{ .capability = "hoverProvider" }));
    try std.testing.expectEqual(@as(usize, 1), state.restart_attempts);
    try std.testing.expectError(error.Unavailable, gateway.port().request(allocator, .{ .method = "workspace/symbol", .payload = "{\"query\":\"main\"}" }));
    try std.testing.expectEqual(@as(usize, 2), state.restart_attempts);

    // The failure budget is spent: no further respawn, and the session says why.
    try std.testing.expectError(error.Unavailable, gateway.port().capability(.{ .capability = "hoverProvider" }));
    try std.testing.expectEqual(@as(usize, 2), state.restart_attempts);
    const status = gateway.port().sessionStatus().?;
    try std.testing.expect(!status.running);
    try std.testing.expectEqualStrings("restart limit reached", status.status);
    try std.testing.expect(status.last_failure != null);
}

test "gateway reports tracked document state and closes documents" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    const lsp_client_mod = @import("client.zig");
    const documents_mod = @import("documents.zig");
    const support = @import("client_test_support.zig");
    const allocator = std.testing.allocator;
    var client_threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer client_threaded.deinit();
    var fake_threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer fake_threaded.deinit();
    const client_io = client_threaded.io();
    const fake_io = fake_threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(client_io, "root/src");
    try tmp.dir.writeFile(client_io, .{ .sub_path = "root/src/disk.zig", .data = "const disk = true;\n" });
    const root = try tmpRoot(allocator, client_io, tmp.sub_path[0..]);
    defer allocator.free(root);

    const to_server = try support.testPipe();
    const from_server = try support.testPipe();
    var fake = support.FakeZls{
        .allocator = std.heap.smp_allocator,
        .io = fake_io,
        .read_end = to_server.read_end,
        .write_end = from_server.write_end,
    };
    const fake_thread = try std.Thread.spawn(.{}, support.FakeZls.run, .{&fake});

    var client = lsp_client_mod.LspClient.init(allocator, client_io);
    defer client.deinit();
    try client.connect(to_server.write_end, from_server.read_end, null);
    var fake_joined = false;
    defer if (!fake_joined) {
        client.shutdown() catch {};
        fake_thread.join();
    };

    const init_response = try client.initialize(allocator, "file:///workspace");
    defer allocator.free(init_response);
    var docs = documents_mod.DocumentState.initWithIo(allocator, root, client_io);
    defer docs.deinit();
    var workspace = Workspace{ .allocator = allocator, .io = client_io, .root = root, .cache_root = root };
    var state = zls_session.State{ .client = &client, .documents = &docs, .initialize_response = init_response };
    var gateway = Gateway.init(.{ .allocator = allocator, .workspace = &workspace, .state = &state, .config = testConfig() });

    // Asking about a file opens nothing.
    const before = try gateway.port().documentStatus(allocator, .{ .file = "src/disk.zig" });
    defer before.deinit(allocator);
    try std.testing.expect(!before.open);
    try std.testing.expect(before.session_running);
    try std.testing.expectEqual(@as(i64, 0), before.version);
    try std.testing.expectEqual(@as(usize, 0), before.open_documents);
    try std.testing.expectEqual(documents_mod.DocumentState.default_max_open_documents, before.max_open_documents);
    try std.testing.expectEqual(@as(usize, 0), docs.summary().open_documents);

    // Opened from disk: version 1, clean, nothing retained.
    const opened = try gateway.port().sync(allocator, .{ .file = "src/disk.zig" });
    defer opened.deinit(allocator);
    try std.testing.expectEqual(@as(i64, 1), opened.version);
    const clean = try gateway.port().documentStatus(allocator, .{ .file = "src/disk.zig" });
    defer clean.deinit(allocator);
    try std.testing.expectEqualStrings(opened.uri, clean.uri);
    try std.testing.expect(clean.open);
    try std.testing.expect(!clean.dirty);
    try std.testing.expectEqual(@as(i64, 1), clean.version);
    try std.testing.expectEqual(@as(usize, 0), clean.retained_bytes);
    try std.testing.expectEqual(@as(usize, 1), clean.open_documents);

    // Unsaved text: next version, dirty, bytes retained.
    const unsaved = "const live = true;\n";
    const changed = try gateway.port().sync(allocator, .{ .file = "src/disk.zig", .content = unsaved });
    defer changed.deinit(allocator);
    try std.testing.expectEqual(@as(i64, 2), changed.version);
    const dirty = try gateway.port().documentStatus(allocator, .{ .file = "src/disk.zig" });
    defer dirty.deinit(allocator);
    try std.testing.expect(dirty.open);
    try std.testing.expect(dirty.dirty);
    try std.testing.expectEqual(@as(i64, 2), dirty.version);
    try std.testing.expectEqual(unsaved.len, dirty.retained_bytes);
    try std.testing.expectEqual(std.hash.Wyhash.hash(0, unsaved), dirty.content_hash);

    // Close drops the document and tells ZLS; a second close is a no-op.
    const closed = try gateway.port().close(allocator, .{ .file = "src/disk.zig" });
    defer closed.deinit(allocator);
    try std.testing.expectEqualStrings(opened.uri, closed.uri);
    try std.testing.expect(closed.was_open);
    try std.testing.expect(closed.notified);
    const closed_again = try gateway.port().close(allocator, .{ .file = "src/disk.zig" });
    defer closed_again.deinit(allocator);
    try std.testing.expect(!closed_again.was_open);
    try std.testing.expect(!closed_again.notified);
    const after = try gateway.port().documentStatus(allocator, .{ .file = "src/disk.zig" });
    defer after.deinit(allocator);
    try std.testing.expect(!after.open);
    try std.testing.expectEqual(@as(usize, 0), after.open_documents);
    try std.testing.expectEqual(@as(usize, 0), docs.retained_content_bytes);

    // Both operations resolve the file through the workspace sandbox.
    try std.testing.expectError(error.PathOutsideWorkspace, gateway.port().documentStatus(allocator, .{ .file = "../escape.zig" }));
    try std.testing.expectError(error.PathOutsideWorkspace, gateway.port().close(allocator, .{ .file = "../escape.zig" }));
    // An over-long path is reported as such, not as ZLS being unavailable.
    var long_path: std.ArrayList(u8) = .empty;
    defer long_path.deinit(allocator);
    for (0..2100) |_| try long_path.appendSlice(allocator, "d/");
    try long_path.appendSlice(allocator, "x.zig");
    try std.testing.expectError(error.PathTooLong, gateway.port().documentStatus(allocator, .{ .file = long_path.items }));

    // With ZLS gone, close still drops the document but cannot tell ZLS.
    const reopened = try gateway.port().sync(allocator, .{ .file = "src/disk.zig", .content = unsaved });
    defer reopened.deinit(allocator);
    client.shutdown() catch {};
    fake_thread.join();
    fake_joined = true;
    try std.testing.expect(!client.isRunning());
    const offline = try gateway.port().close(allocator, .{ .file = "src/disk.zig" });
    defer offline.deinit(allocator);
    try std.testing.expect(offline.was_open);
    try std.testing.expect(!offline.notified);
    const offline_status = try gateway.port().documentStatus(allocator, .{ .file = "src/disk.zig" });
    defer offline_status.deinit(allocator);
    try std.testing.expect(!offline_status.open);
    try std.testing.expect(!offline_status.session_running);
}

/// Fake ZLS that answers every request (`initialize` with no capabilities,
/// anything else with null) and, after each didOpen or didChange, publishes
/// diagnostics carrying the LSP `version` field: for a change, first a late
/// notification for the previous version ("stale"), then, a moment later, the
/// one for the synced version ("fresh").
const StaleFirstZls = struct {
    io: std.Io,
    read_end: std.Io.File,
    write_end: std.Io.File,

    fn run(self: *StaleFirstZls) void {
        const allocator = std.heap.smp_allocator;
        defer self.read_end.close(self.io);
        defer self.write_end.close(self.io);
        var reader = LspTransport.Reader.init(self.read_end, self.io);
        while (true) {
            const msg = (reader.readMessage(allocator) catch return) orelse return;
            defer allocator.free(msg);
            const parsed = std.json.parseFromSlice(std.json.Value, allocator, msg, .{}) catch return;
            defer parsed.deinit();
            const obj = parsed.value.object;
            const method = if (obj.get("method")) |value| value.string else "";
            if (obj.get("id")) |id| {
                const result = if (std.mem.eql(u8, method, "initialize")) "{\"capabilities\":{}}" else "null";
                self.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ id.integer, result }) catch return;
            } else if (std.mem.eql(u8, method, "textDocument/didOpen") or std.mem.eql(u8, method, "textDocument/didChange")) {
                const doc = obj.get("params").?.object.get("textDocument").?.object;
                const uri = doc.get("uri").?.string;
                const version = doc.get("version").?.integer;
                if (version > 1) {
                    self.publish(uri, version - 1, "stale") catch return;
                    self.io.sleep(std.Io.Duration.fromMilliseconds(200), .awake) catch return;
                }
                self.publish(uri, version, "fresh") catch return;
            } else if (std.mem.eql(u8, method, "exit")) return;
        }
    }

    fn publish(self: *StaleFirstZls, uri: []const u8, version: i64, label: []const u8) !void {
        try self.send(
            \\{{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{{"uri":"{s}","version":{d},"diagnostics":[{{"severity":2,"message":"{s} v{d}"}}]}}}}
        , .{ uri, version, label, version });
    }

    fn send(self: *StaleFirstZls, comptime fmt: []const u8, args: anytype) !void {
        var buf: [2048]u8 = undefined;
        try LspTransport.writeMessage(self.write_end, self.io, try std.fmt.bufPrint(&buf, fmt, args));
    }
};

/// A gateway over a live client connected to `StaleFirstZls`, on a temporary
/// workspace with `src/`. Initialised in place: the gateway points into it.
const FakeSession = struct {
    const DocumentState = @import("documents.zig").DocumentState;
    const LspClient = @import("client.zig").LspClient;

    client_threaded: std.Io.Threaded,
    fake_threaded: std.Io.Threaded,
    tmp: std.testing.TmpDir,
    root: []u8,
    fake: StaleFirstZls,
    fake_thread: std.Thread,
    client: LspClient,
    docs: DocumentState,
    workspace: Workspace,
    state: zls_session.State,
    gateway: Gateway,

    fn init(self: *FakeSession, allocator: std.mem.Allocator) !void {
        const support = @import("client_test_support.zig");
        self.client_threaded = .init(std.heap.smp_allocator, .{});
        self.fake_threaded = .init(std.heap.smp_allocator, .{});
        const io = self.client_threaded.io();
        self.tmp = std.testing.tmpDir(.{});
        try self.tmp.dir.createDirPath(io, "root/src");
        self.root = try tmpRoot(allocator, io, self.tmp.sub_path[0..]);
        const to_server = try support.testPipe();
        const from_server = try support.testPipe();
        self.fake = .{ .io = self.fake_threaded.io(), .read_end = to_server.read_end, .write_end = from_server.write_end };
        self.fake_thread = try std.Thread.spawn(.{}, StaleFirstZls.run, .{&self.fake});
        self.client = LspClient.initWithTimeout(allocator, io, 5_000);
        try self.client.connect(to_server.write_end, from_server.read_end, null);
        const init_response = try self.client.initialize(allocator, "file:///workspace");
        self.docs = DocumentState.initWithIo(allocator, self.root, io);
        self.workspace = .{ .allocator = allocator, .io = io, .root = self.root, .cache_root = self.root };
        self.state = .{ .client = &self.client, .documents = &self.docs, .initialize_response = init_response };
        self.gateway = Gateway.init(.{ .allocator = allocator, .workspace = &self.workspace, .state = &self.state, .config = testConfig() });
    }

    fn deinit(self: *FakeSession, allocator: std.mem.Allocator) void {
        self.client.shutdown() catch |err| std.log.warn("fake ZLS shutdown failed: {}", .{err});
        self.client.deinit();
        self.fake_thread.join();
        self.docs.deinit();
        self.state.deinit(allocator);
        allocator.free(self.root);
        self.tmp.cleanup();
        self.fake_threaded.deinit();
        self.client_threaded.deinit();
    }
};

test "gateway diagnostics skip a late notification for an older document version" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var session: FakeSession = undefined;
    try session.init(allocator);
    defer session.deinit(allocator);
    const port = session.gateway.port();

    const opened = try port.publishedDiagnostics(allocator, .{ .file = "src/live.zig", .content = "const a = 1;\n" });
    defer opened.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, opened.payload, "fresh v1") != null);

    // ZLS first publishes late for version 1, then for version 2. Before the
    // fix the version-1 notification was returned as the answer for version 2.
    const changed = try port.publishedDiagnostics(allocator, .{ .file = "src/live.zig", .content = "const a = 2;\n" });
    defer changed.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, changed.payload, "fresh v2") != null);
    try std.testing.expect(std.mem.indexOf(u8, changed.payload, "stale") == null);
}

test "gateway reports a FIFO or directory named like a Zig file as the caller's error" {
    // Linux only: the FIFO is made with mknodat.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var session: FakeSession = undefined;
    try session.init(allocator);
    defer session.deinit(allocator);
    const port = session.gateway.port();
    const linux = std.os.linux;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(session.tmp.dir.handle, "root/src/pipe.zig", linux.S.IFIFO | 0o644, 0)));
    try session.tmp.dir.createDirPath(std.testing.io, "root/src/dir.zig");

    // Not Unavailable (which tells the user to check --zls-path), and no
    // blocking open of the FIFO under the runtime lock.
    try std.testing.expectError(error.InvalidRequest, port.sync(allocator, .{ .file = "src/pipe.zig" }));
    try std.testing.expectError(error.InvalidRequest, port.publishedDiagnostics(allocator, .{ .file = "src/pipe.zig" }));
    try std.testing.expectError(error.InvalidRequest, port.sync(allocator, .{ .file = "src/dir.zig" }));
    // ZLS itself is fine.
    try std.testing.expect(session.client.isRunning());
}
