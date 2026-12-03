//! Pins HTTP bearer-token startup: --http-no-auth, the generated token file
//! (written owner-only after bind, never echoed, removed at shutdown only while
//! it still holds this run's token), and --http-token-file validation.
const std = @import("std");
const config_mod = @import("config.zig");
const subject = @import("http_auth.zig");
const token_cleanup = @import("../infra/http/token_cleanup.zig");

const Io = std.Io;

fn tmpRoot(allocator: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir) ![:0]u8 {
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(base);
    return Io.Dir.cwd().realPathFileAlloc(io, base, allocator);
}

fn httpConfig(port: u16) config_mod.Config {
    return .{ .workspace = "/unused", .transport = .http, .port = port };
}

test "--http-no-auth disables the check with a warning" {
    var cfg = httpConfig(8123);
    cfg.http_no_auth = true;
    var diagnostics: Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    var auth = try subject.prepare(std.testing.allocator, std.testing.io, &cfg, "/unused/.zigars-cache", &diagnostics.writer);
    defer auth.deinit();
    try std.testing.expect(auth.auth == .disabled);
    try std.testing.expectEqualStrings("none", auth.view().mode);
    try std.testing.expect(auth.view().token_file == null);
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.written(), "WARNING: --http-no-auth") != null);
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.written(), "127.0.0.1:8123") != null);
}

test "a generated token is published after bind, never echoed, and removed at shutdown" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try tmpRoot(allocator, io, &tmp);
    defer allocator.free(root);
    const cache = try std.fs.path.join(allocator, &.{ root, ".zigars-cache" });
    defer allocator.free(cache);

    const cfg = httpConfig(8124);
    var diagnostics: Io.Writer.Allocating = .init(allocator);
    defer diagnostics.deinit();
    var auth = try subject.prepare(allocator, io, &cfg, cache, &diagnostics.writer);
    var auth_live = true;
    defer if (auth_live) auth.deinit();

    const expected_path = try std.fs.path.join(allocator, &.{ cache, "http-8124.token" });
    defer allocator.free(expected_path);
    try std.testing.expectEqualStrings(expected_path, auth.path.?);
    try std.testing.expectEqualStrings("bearer", auth.view().mode);
    try std.testing.expectEqualStrings("generated", auth.view().token_source.?);
    try std.testing.expectEqualStrings(expected_path, auth.view().token_file.?);
    // Nothing is written before the listener binds.
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, expected_path, .{}));

    try auth.publish(&diagnostics.writer);
    try std.testing.expect(auth.pending == null);
    // Ctrl-C and SIGTERM now remove the published file too.
    try std.testing.expect(auth.cleanup_armed and token_cleanup.isArmed());
    const contents = try tmp.dir.readFileAlloc(io, ".zigars-cache/http-8124.token", allocator, .limited(256));
    defer allocator.free(contents);
    try std.testing.expectEqual(@as(usize, 65), contents.len);
    const token = contents[0..64];
    try std.testing.expect(auth.auth.bearer.matches(token));
    try std.testing.expect(!auth.auth.bearer.matches(&@as([64]u8, @splat('0'))));
    // stderr names the file but never the token.
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.written(), expected_path) != null);
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.written(), token) == null);
    if (comptime @hasDecl(Io.File.Permissions, "toMode")) {
        const stat = try Io.Dir.cwd().statFile(io, expected_path, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    }

    auth_live = false;
    auth.deinit();
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, expected_path, .{}));
    try std.testing.expect(!token_cleanup.isArmed());
}

test "shutdown keeps a token file that another server replaced" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try tmpRoot(allocator, io, &tmp);
    defer allocator.free(root);

    const cfg = httpConfig(8125);
    var diagnostics: Io.Writer.Allocating = .init(allocator);
    defer diagnostics.deinit();
    var auth = try subject.prepare(allocator, io, &cfg, root, &diagnostics.writer);
    try auth.publish(&diagnostics.writer);
    const other = @as([64]u8, @splat('f')) ++ "\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "http-8125.token", .data = other });
    auth.deinit();
    const kept = try tmp.dir.readFileAlloc(io, "http-8125.token", allocator, .limited(256));
    defer allocator.free(kept);
    try std.testing.expectEqualStrings(other, kept);
}

test "two launches generate different tokens" {
    const cfg = httpConfig(8126);
    var sink: Io.Writer.Discarding = .init(&.{});
    var first = try subject.prepare(std.testing.allocator, std.testing.io, &cfg, "/unused", &sink.writer);
    defer first.deinit();
    var second = try subject.prepare(std.testing.allocator, std.testing.io, &cfg, "/unused", &sink.writer);
    defer second.deinit();
    try std.testing.expect(!std.mem.eql(u8, &first.pending.?, &second.pending.?));
    try std.testing.expect(!second.auth.bearer.matches(&first.pending.?));
}

test "--http-token-file supplies the token and must hold a usable one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try tmpRoot(allocator, io, &tmp);
    defer allocator.free(root);
    const private: Io.File.Permissions = if (@hasDecl(Io.File.Permissions, "fromMode")) .fromMode(0o600) else .default_file;

    const token = "operator-chosen-token-0123456789abcdef";
    try tmp.dir.writeFile(io, .{ .sub_path = "good.token", .data = token ++ "\n", .flags = .{ .permissions = private } });
    const good = try std.fs.path.join(allocator, &.{ root, "good.token" });
    defer allocator.free(good);
    var cfg = httpConfig(8127);
    cfg.http_token_file = good;
    var diagnostics: Io.Writer.Allocating = .init(allocator);
    defer diagnostics.deinit();
    var auth = try subject.prepare(allocator, io, &cfg, root, &diagnostics.writer);
    defer auth.deinit();
    try std.testing.expect(auth.auth.bearer.matches(token));
    try std.testing.expect(auth.pending == null);
    try std.testing.expectEqualStrings("file", auth.view().token_source.?);
    try std.testing.expectEqualStrings(good, auth.view().token_file.?);
    try std.testing.expectEqualStrings("", diagnostics.written());
    try auth.publish(&diagnostics.writer);
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.written(), "--http-token-file " ++ "") != null);
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.written(), token) == null);
    try std.testing.expect(!auth.published);
    // The operator's token file is never armed for signal-time removal.
    try std.testing.expect(!auth.cleanup_armed and !token_cleanup.isArmed());

    const bad_cases = [_]struct { name: []const u8, data: []const u8 }{
        .{ .name = "short.token", .data = "short\n" },
        .{ .name = "empty.token", .data = "\n" },
        .{ .name = "two-lines.token", .data = token ++ "\n" ++ token ++ "\n" },
    };
    for (bad_cases) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = case.name, .data = case.data, .flags = .{ .permissions = private } });
        const path = try std.fs.path.join(allocator, &.{ root, case.name });
        defer allocator.free(path);
        cfg.http_token_file = path;
        var bad_diagnostics: Io.Writer.Allocating = .init(allocator);
        defer bad_diagnostics.deinit();
        try std.testing.expectError(error.InvalidHttpTokenFile, subject.prepare(allocator, io, &cfg, root, &bad_diagnostics.writer));
        try std.testing.expect(std.mem.indexOf(u8, bad_diagnostics.written(), "holds no usable bearer token") != null);
    }

    const missing = try std.fs.path.join(allocator, &.{ root, "missing.token" });
    defer allocator.free(missing);
    cfg.http_token_file = missing;
    var missing_diagnostics: Io.Writer.Allocating = .init(allocator);
    defer missing_diagnostics.deinit();
    try std.testing.expectError(error.InvalidHttpTokenFile, subject.prepare(allocator, io, &cfg, root, &missing_diagnostics.writer));
    try std.testing.expect(std.mem.indexOf(u8, missing_diagnostics.written(), "cannot read --http-token-file") != null);

    if (comptime !@hasDecl(Io.File.Permissions, "fromMode")) return;
    try tmp.dir.writeFile(io, .{ .sub_path = "shared.token", .data = token, .flags = .{ .permissions = .fromMode(0o644) } });
    const shared = try std.fs.path.join(allocator, &.{ root, "shared.token" });
    defer allocator.free(shared);
    cfg.http_token_file = shared;
    var shared_diagnostics: Io.Writer.Allocating = .init(allocator);
    defer shared_diagnostics.deinit();
    var shared_auth = try subject.prepare(allocator, io, &cfg, root, &shared_diagnostics.writer);
    defer shared_auth.deinit();
    try std.testing.expect(std.mem.indexOf(u8, shared_diagnostics.written(), "WARNING") != null);
}
