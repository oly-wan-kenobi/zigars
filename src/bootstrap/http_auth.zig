//! Startup composition of the HTTP transport's bearer token
//! (src/domain/http_auth.zig): resolves the token before the server starts,
//! publishes the generated token file once the listener is bound, reports on
//! stderr, and removes the file when the server stops: on a `shutdown`
//! request through `deinit`, and on Ctrl-C or SIGTERM (on Windows also
//! Ctrl-Break and closing the console) through the handlers in
//! infra/http/token_cleanup.zig. A killed server leaves the file until the
//! next launch on that port replaces it.
//!
//! The token never reaches stdout or a log line: stderr names only the file
//! that holds it. The server keeps a SHA-256 digest (adapters/mcp/server/
//! http_auth.zig); the plain token is wiped from memory once it is written.
const std = @import("std");

const app_context = @import("../app/context.zig");
const config_mod = @import("config.zig");
const http_token = @import("../domain/http_auth.zig");
const mcp_server = @import("../adapters/mcp/server.zig");
const token_cleanup = @import("../infra/http/token_cleanup.zig");
const token_file = @import("../infra/http/token_file.zig");

const Io = std.Io;
const Server = mcp_server.Server;
const BearerToken = @import("../adapters/mcp/server/http_auth.zig").BearerToken;

/// Startup failures that stop the server with a stderr diagnostic.
pub const PrepareError = error{
    /// `--http-token-file` could not be read or holds no usable token.
    InvalidHttpTokenFile,
    /// The platform could not supply secure randomness for a token.
    EntropyUnavailable,
    OutOfMemory,
};

/// HTTP authentication resolved for one server run.
pub const HttpAuth = struct {
    allocator: std.mem.Allocator,
    io: Io,
    /// What the transport enforces.
    auth: Server.HttpAuth,
    source: ?http_token.TokenSource = null,
    /// The token file (allocator-owned): the generated file, or the
    /// `--http-token-file` path. Null with `--http-no-auth`.
    path: ?[]const u8 = null,
    /// A generated token waiting to be written once the listener is bound;
    /// wiped right after.
    pending: ?[http_token.generated_token_len]u8 = null,
    /// The generated file was written and is removed again by `deinit`.
    published: bool = false,
    /// `publish` installed the Ctrl-C/SIGTERM cleanup; `deinit` restores the
    /// previous signal dispositions.
    cleanup_armed: bool = false,

    /// Removes a published token file that still holds this run's token,
    /// restores the signal dispositions `publish` replaced, wipes any
    /// unwritten token, and frees the path.
    pub fn deinit(self: *HttpAuth) void {
        self.wipePending();
        if (self.published) self.removePublished();
        // After the removal: a signal in between finds no file and only exits.
        if (self.cleanup_armed) token_cleanup.disarm();
        if (self.path) |path| self.allocator.free(path);
        self.* = undefined;
    }

    /// The hook `RunConfig.on_bound` runs once the port is bound.
    pub fn boundHook(self: *HttpAuth) Server.HttpBoundHook {
        return .{ .context = self, .call = onBound };
    }

    fn onBound(context: *anyopaque, _: u16) anyerror!void {
        const self: *HttpAuth = @ptrCast(@alignCast(context));
        var buffer: [1024]u8 = undefined;
        var writer = Io.File.stderr().writerStreaming(self.io, &buffer);
        defer writer.interface.flush() catch {};
        try self.publish(&writer.interface);
    }

    /// Writes the generated token file, if one is pending, and tells the
    /// operator on `diagnostics` where clients find the token.
    pub fn publish(self: *HttpAuth, diagnostics: *Io.Writer) !void {
        const path = self.path orelse return;
        if (self.pending) |*token| {
            defer self.wipePending();
            const dir = std.fs.path.dirname(path) orelse return error.InvalidHttpTokenFile;
            token_file.publish(self.io, dir, std.fs.path.basename(path), token) catch |err| {
                diagnostics.print("zigars: cannot write the HTTP bearer token file `{s}`: {s}\n", .{ path, @errorName(err) }) catch {};
                return err;
            };
            self.published = true;
            self.armSignalCleanup(diagnostics);
            diagnostics.print("zigars: HTTP bearer token written to {s} (owner-only, removed when zigars stops on a shutdown request, Ctrl-C, or SIGTERM); clients must send `Authorization: Bearer <file contents>`\n", .{path}) catch {};
            return;
        }
        diagnostics.print("zigars: HTTP requests must send `Authorization: Bearer <token>` with the token from --http-token-file {s}\n", .{path}) catch {};
    }

    /// The posture projected into app context (trust manifest, HTTP status).
    pub fn view(self: *const HttpAuth) app_context.HttpAuthView {
        return switch (self.auth) {
            .disabled => .{ .mode = "none" },
            .bearer => .{
                .mode = "bearer",
                .token_source = if (self.source) |source| source.text() else null,
                .token_file = self.path,
            },
        };
    }

    /// Installs the Ctrl-C/SIGTERM handlers that remove the generated file.
    /// Only the generated file `publish` just wrote is armed: a
    /// `--http-token-file` belongs to the operator and is never deleted.
    fn armSignalCleanup(self: *HttpAuth, diagnostics: *Io.Writer) void {
        const path = self.path orelse return;
        const bearer = switch (self.auth) {
            .bearer => |token| token,
            .disabled => return,
        };
        token_cleanup.arm(path, bearer.digest) catch |err| {
            diagnostics.print("zigars: Ctrl-C or SIGTERM will leave the HTTP bearer token file `{s}` behind ({s}); a shutdown request still removes it\n", .{ path, @errorName(err) }) catch {};
            return;
        };
        self.cleanup_armed = true;
    }

    fn wipePending(self: *HttpAuth) void {
        if (self.pending) |*token| std.crypto.secureZero(u8, token);
        self.pending = null;
    }

    /// Deletes the published file only while it still holds this run's
    /// token, so a server never removes a file a later server published.
    fn removePublished(self: *HttpAuth) void {
        const path = self.path orelse return;
        const bearer = switch (self.auth) {
            .bearer => |*token| token,
            .disabled => return,
        };
        const contents = token_file.read(self.io, self.allocator, path, http_token.max_token_file_bytes) catch return;
        defer {
            std.crypto.secureZero(u8, contents);
            self.allocator.free(contents);
        }
        const token = http_token.tokenFromFileContents(contents) catch return;
        if (!bearer.matches(token)) return;
        token_file.remove(self.io, path) catch {};
        self.published = false;
    }
};

/// Resolves HTTP authentication for `cfg`: `--http-no-auth` disables it with
/// a warning, `--http-token-file` supplies the token, and otherwise a token is
/// generated for `<cache_root>/http-<port>.token`. Problems are reported on
/// `diagnostics`.
pub fn prepare(allocator: std.mem.Allocator, io: Io, cfg: *const config_mod.Config, cache_root: []const u8, diagnostics: *Io.Writer) PrepareError!HttpAuth {
    if (cfg.http_no_auth) {
        diagnostics.print("zigars: WARNING: --http-no-auth is set: any local process or user that can reach {s}:{d} can call every tool, including apply=true writes. Use it only for local testing.\n", .{ cfg.host, cfg.port }) catch {};
        return .{ .allocator = allocator, .io = io, .auth = .disabled };
    }
    if (cfg.http_token_file) |path| return fromTokenFile(allocator, io, path, diagnostics);

    var random: [http_token.generated_token_bytes]u8 = undefined;
    io.randomSecure(&random) catch return error.EntropyUnavailable;
    defer std.crypto.secureZero(u8, &random);
    var token = http_token.tokenFromRandom(random);
    defer std.crypto.secureZero(u8, &token);

    var name_buffer: [http_token.max_token_file_name_len]u8 = undefined;
    const path = try std.fs.path.join(allocator, &.{ cache_root, http_token.tokenFileName(&name_buffer, cfg.port) });
    return .{
        .allocator = allocator,
        .io = io,
        .auth = .{ .bearer = .fromToken(&token) },
        .source = .generated,
        .path = path,
        .pending = token,
    };
}

fn fromTokenFile(allocator: std.mem.Allocator, io: Io, path: []const u8, diagnostics: *Io.Writer) PrepareError!HttpAuth {
    const contents = token_file.read(io, allocator, path, http_token.max_token_file_bytes) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const reason: []const u8 = if (err == error.StreamTooLong) "larger than 4096 bytes" else @errorName(err);
        diagnostics.print("zigars: cannot read --http-token-file `{s}`: {s}\n", .{ path, reason }) catch {};
        return error.InvalidHttpTokenFile;
    };
    defer {
        std.crypto.secureZero(u8, contents);
        allocator.free(contents);
    }
    const token = http_token.tokenFromFileContents(contents) catch |err| {
        diagnostics.print("zigars: --http-token-file `{s}` holds no usable bearer token ({s}): it must be one line of {d}-{d} characters from A-Z a-z 0-9 - . _ ~ + / with optional trailing =\n", .{ path, @errorName(err), http_token.min_token_len, http_token.max_token_len }) catch {};
        return error.InvalidHttpTokenFile;
    };
    if (token_file.accessibleToOthers(io, path)) {
        diagnostics.print("zigars: WARNING: --http-token-file `{s}` can be read or written by other users; restrict it with chmod 600\n", .{path}) catch {};
    }
    return .{
        .allocator = allocator,
        .io = io,
        .auth = .{ .bearer = BearerToken.fromToken(token) },
        .source = .file,
        .path = try allocator.dupe(u8, path),
    };
}
