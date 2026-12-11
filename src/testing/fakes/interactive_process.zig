//! Fake implementation of the `ports.InteractiveProcess` port.
//! Each expected session checks the argv, serves scripted stdout bytes (for
//! example a captured `zig build --listen=-` stream) to `readExact`, records
//! every write and progress report, and returns a scripted exit. `verify`
//! confirms every expected session started and was released with `deinit`.
const std = @import("std");

const ports = @import("../../app/ports.zig");

const Allocator = std.mem.Allocator;

/// Interactive process fake with ordered session scripts.
pub const FakeInteractiveProcess = struct {
    allocator: Allocator,
    scripts: std.ArrayList(Script) = .empty,
    sessions: std.ArrayList(*Session) = .empty,

    const Self = @This();

    /// One expected session. Slices are borrowed and must outlive the fake.
    pub const Script = struct {
        argv: []const []const u8,
        /// When set, the session must be started with this `timeout_ms`.
        timeout_ms: ?u64 = null,
        /// Bytes served to `readExact`, in order; reading past them is EOF.
        stdout: []const u8 = "",
        exit_code: i32 = 0,
        stderr: []const u8 = "",
        /// Returned by `start` instead of a session.
        start_error: ?ports.PortError = null,
        /// Returned by `readExact` once this many stdout bytes were served.
        read_error_at: ?usize = null,
        read_error: ports.PortError = error.Timeout,
    };

    /// A started session; the fake owns it.
    pub const Session = struct {
        allocator: Allocator,
        script: Script,
        offset: usize = 0,
        writes: std.ArrayList(u8) = .empty,
        progress: std.ArrayList(ports.StepProgress) = .empty,
        progress_names: std.ArrayList([]u8) = .empty,
        finished: bool = false,
        released: bool = false,
    };

    /// Creates an empty fake.
    pub fn init(allocator: Allocator) Self {
        return .{ .allocator = allocator };
    }

    /// Frees every session and script record.
    pub fn deinit(self: *Self) void {
        for (self.sessions.items) |started| {
            started.writes.deinit(self.allocator);
            for (started.progress_names.items) |name| self.allocator.free(name);
            started.progress_names.deinit(self.allocator);
            started.progress.deinit(self.allocator);
            self.allocator.destroy(started);
        }
        self.sessions.deinit(self.allocator);
        self.scripts.deinit(self.allocator);
        self.* = undefined;
    }

    /// Exposes the fake through the port vtable.
    pub fn port(self: *Self) ports.InteractiveProcess {
        return .{ .ptr = self, .vtable = &.{ .start = start } };
    }

    /// Queues the next expected session.
    pub fn expectSession(self: *Self, script: Script) !void {
        try self.scripts.append(self.allocator, script);
    }

    /// Fails unless every expected session started and was released.
    pub fn verify(self: *Self) !void {
        if (self.sessions.items.len != self.scripts.items.len) return error.MissingExpectedCall;
        for (self.sessions.items) |started| {
            if (!started.released) return error.MissingExpectedCall;
        }
    }

    /// Session `index` in start order.
    pub fn session(self: *Self, index: usize) *Session {
        return self.sessions.items[index];
    }

    fn start(ptr: *anyopaque, _: Allocator, request: ports.InteractiveRequest) ports.PortError!ports.InteractiveSession {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const index = self.sessions.items.len;
        if (index >= self.scripts.items.len) return error.UnexpectedCall;
        const script = self.scripts.items[index];
        if (script.argv.len != request.argv.len) return error.StaleArguments;
        for (script.argv, request.argv) |expected, actual| {
            if (!std.mem.eql(u8, expected, actual)) return error.StaleArguments;
        }
        if (script.timeout_ms) |expected| if (request.timeout_ms != expected) return error.StaleArguments;
        const started = try self.allocator.create(Session);
        started.* = .{ .allocator = self.allocator, .script = script };
        self.sessions.append(self.allocator, started) catch |err| {
            self.allocator.destroy(started);
            return err;
        };
        if (script.start_error) |err| {
            started.released = true;
            return err;
        }
        return .{ .ptr = started, .vtable = &.{
            .write = write,
            .read_exact = readExact,
            .report_progress = reportProgress,
            .finish = finish,
            .deinit = release,
        } };
    }

    fn write(ptr: *anyopaque, bytes: []const u8) ports.PortError!void {
        const s: *Session = @ptrCast(@alignCast(ptr));
        try s.writes.appendSlice(s.allocator, bytes);
    }

    fn readExact(ptr: *anyopaque, buffer: []u8) ports.PortError!void {
        const s: *Session = @ptrCast(@alignCast(ptr));
        if (s.script.read_error_at) |at| {
            if (s.offset + buffer.len > at) return s.script.read_error;
        }
        if (s.script.stdout.len - s.offset < buffer.len) return error.EndOfStream;
        @memcpy(buffer, s.script.stdout[s.offset..][0..buffer.len]);
        s.offset += buffer.len;
    }

    fn reportProgress(ptr: *anyopaque, step: ports.StepProgress) void {
        const s: *Session = @ptrCast(@alignCast(ptr));
        const name = s.allocator.dupe(u8, step.name) catch return;
        s.progress_names.append(s.allocator, name) catch {
            s.allocator.free(name);
            return;
        };
        var copy = step;
        copy.name = name;
        s.progress.append(s.allocator, copy) catch {};
    }

    fn finish(ptr: *anyopaque, allocator: Allocator) ports.PortError!ports.InteractiveResult {
        const s: *Session = @ptrCast(@alignCast(ptr));
        s.finished = true;
        return .{
            .term = .{ .exited = s.script.exit_code },
            .stderr = try allocator.dupe(u8, s.script.stderr),
            .owns_stderr = true,
        };
    }

    fn release(ptr: *anyopaque) void {
        const s: *Session = @ptrCast(@alignCast(ptr));
        s.released = true;
    }
};
