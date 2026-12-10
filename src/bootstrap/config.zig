//! Parses process startup flags into an owned Config and exposes the CLI help text.
//! All string fields are heap-allocated; callers must release them via Config.deinit.
const std = @import("std");
const builtin = @import("builtin");
const audit = @import("../infra/observability/audit.zig");
const backend_paths = @import("../domain/backend_paths.zig");
const command_timeouts = @import("../domain/command_timeouts.zig");
const profiles = @import("../manifest/profiles.zig");

/// Tool-surface profile selected at startup; drives registration-time filtering.
pub const ToolProfile = profiles.ToolProfile;

/// Startup transport selected for the MCP server process.
pub const Transport = enum {
    stdio,
    http,
};

/// Parsed process configuration.
/// String fields are allocator-owned and must be released with deinit.
pub const Config = struct {
    workspace: []const u8,
    zig_path: []const u8 = "zig",
    zls_path: []const u8 = "zls",
    zlint_path: []const u8 = "zlint",
    zwanzig_path: []const u8 = "zwanzig",
    zflame_path: []const u8 = "zflame",
    diff_folded_path: []const u8 = "diff-folded",
    transport: Transport = .stdio,
    host: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    cache_dir: ?[]const u8 = null,
    audit_log_path: ?[]const u8 = null,
    audit_log_mode: audit.Mode = .metadata,
    /// Server default command timeout (`--timeout-ms`). Long-running tools
    /// default to the larger of this and their own default (300000 ms).
    timeout_ms: i64 = command_timeouts.default_timeout_ms,
    zls_timeout_ms: i64 = 30_000,
    /// Tool-surface profile; `core` (default) registers the everyday subset,
    /// `standard` adds source analysis and review, `full` registers every tool.
    /// Plain enum — no allocation, untouched by deinit.
    profile: ToolProfile = profiles.default_profile,
    /// When true (`--inherit-env`), zigars-managed commands inherit the full
    /// server environment instead of the allowlist in src/domain/process_env.zig.
    /// Agent-chosen commands (zig_profile_run, zig_bench_run, zig_coverage_run,
    /// zig_libfuzzer_run, ...) stay on the allowlist regardless.
    inherit_env: bool = false,
    /// When true (`--allow-broad-workspace`), the server serves a workspace
    /// that is the home directory or contains it instead of refusing to start
    /// (src/domain/workspace_scope.zig). Filesystem roots are always refused.
    allow_broad_workspace: bool = false,
    /// Optional backend executables from repeatable `--backend-path name=path`.
    /// Per-call path arguments must equal these (src/domain/backend_paths.zig).
    /// The slice and every name/path are allocator-owned.
    backend_paths: []const backend_paths.Entry = &.{},
    /// Additional Zig toolchains from repeatable `--extra-zig-path` that
    /// zig_matrix_check may run. The slice and every path are allocator-owned.
    extra_zig_paths: []const []const u8 = &.{},
    /// `--http-token-file`: a file whose contents are the HTTP bearer token
    /// (src/domain/http_auth.zig). Null: the server generates a token per
    /// launch. Allocator-owned.
    http_token_file: ?[]const u8 = null,
    /// `--http-no-auth`: serve HTTP without the bearer-token check, for local
    /// testing only.
    http_no_auth: bool = false,

    /// Frees every owned string captured by parse or ownedDefaults.
    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        // Only release owned state here to avoid invalidating borrowed data.
        allocator.free(self.workspace);
        allocator.free(self.zig_path);
        allocator.free(self.zls_path);
        allocator.free(self.zlint_path);
        allocator.free(self.zwanzig_path);
        allocator.free(self.zflame_path);
        allocator.free(self.diff_folded_path);
        allocator.free(self.host);
        if (self.cache_dir) |cache_dir| allocator.free(cache_dir);
        if (self.audit_log_path) |audit_log_path| allocator.free(audit_log_path);
        if (self.http_token_file) |token_file| allocator.free(token_file);
        freeBackendPaths(allocator, self.backend_paths);
        freeStrings(allocator, self.extra_zig_paths);
        self.* = undefined;
    }
};

/// MCP `initialize` instructions for the registered profile. Each names what
/// the profile registers and, below `full`, how to reach the rest: the
/// meta-tools in every profile, or a restart with a larger `--profile`.
pub fn serverInstructions(profile: ToolProfile) []const u8 {
    return switch (profile) {
        .core => instructions_intro ++
            "Profile: this server registers the core tool profile (build, test, check, format and edit, ZLS code intelligence, docs, agent workflows). zigars_tool_search finds every zigars tool by keyword, including static analysis, linting, profiling, dependency, and release tools, with its input schema and the smallest profile that registers it; zigars_tool_call runs the read-only ones. Restart zigars with --profile standard or --profile full to register the rest. " ++
            instructions_rules,
        .standard => instructions_intro ++
            "Profile: this server registers the standard tool profile (core plus static analysis, linting, API review, CI reports, and trust checks). zigars_tool_search finds every zigars tool by keyword, including profiling, dependency, and release tools, and zigars_tool_call runs the read-only ones; restart zigars with --profile full to register the rest. " ++
            instructions_rules,
        .full => instructions_intro ++
            "Profile: this server registers every zigars tool (--profile full), including profiling, flamegraph, dependency, and release tools; zigars_tool_search searches them by keyword when the list is too long to scan. " ++
            instructions_rules,
    };
}

/// Opening shared by every profile: what zigars is and which calls to make first.
const instructions_intro =
    "zigars runs deterministic Zig development tools against one workspace. " ++
    "First calls: zigars_workspace_info shows the workspace, cache, Zig, and ZLS paths; zigars_doctor {\"probe_backends\":false} checks setup; then zig_check, zig_build, zig_test, or zig_format give compiler-backed results. ";

/// Rules shared by every profile: write gating, evidence labels, toolchains.
const instructions_rules =
    "Writes: tools that change files return a preview unless called with apply=true; zig_build and zig_test run build.zig and project code. " ++
    "Evidence: results are labeled command-backed, ZLS-backed, parser-backed, source-scan, or heuristic; confirm a fix with command-backed or ZLS-backed evidence and treat heuristic results as hints. " ++
    "Toolchains: projects on Zig 0.16.x and 0.17.x are supported (0.17.1 recommended), each with the ZLS release that matches the project's Zig. " ++
    "zigars://trust/manifest describes the path, write, and process policy.";

/// Server icon that MCP clients show next to the server name: an orange tile
/// with a white "Z", served as a data URI so clients never fetch it.
pub const server_icon_svg =
    "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 64 64\">" ++
    "<rect width=\"64\" height=\"64\" rx=\"12\" fill=\"#f7a41d\"/>" ++
    "<path d=\"M16 14h32v9L28 41h20v9H16v-9l20-18H16z\" fill=\"#fff\"/></svg>";

/// `server_icon_svg` as a base64 `data:` URI for `serverInfo.icons[].src`.
pub const server_icon_data_uri = "data:image/svg+xml;base64," ++ base64Comptime(server_icon_svg);

/// Base64-encodes a comptime-known string into a static array.
fn base64Comptime(comptime text: []const u8) *const [std.base64.standard.Encoder.calcSize(text.len)]u8 {
    comptime {
        @setEvalBranchQuota(20_000);
        var buffer: [std.base64.standard.Encoder.calcSize(text.len)]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&buffer, text);
        const encoded = buffer;
        return &encoded;
    }
}

/// User-facing startup errors that map to process exits rather than tool results.
pub const ParseError = error{
    HelpRequested,
    VersionRequested,
    MissingValue,
    UnknownArgument,
    /// A flag that takes no value (`--inherit-env`, `--allow-broad-workspace`,
    /// `--http-no-auth`, `--help`, `--version`) was spelled `--flag=value`.
    UnexpectedFlagValue,
    InvalidPort,
    InvalidTimeout,
    InvalidTransport,
    InvalidAuditLogMode,
    InvalidAuditLogPath,
    /// `--audit-log-mode` without `--audit-log`: nothing would be recorded.
    AuditLogModeWithoutLog,
    InvalidProfile,
    EmptyFlagValue,
    UnsafeHttpHost,
    /// `--http-no-auth` together with `--http-token-file`.
    ConflictingHttpAuth,
    /// `--backend-path` value is not `<name>=<path>` with both parts non-empty.
    InvalidBackendPath,
    /// `--backend-path` names a backend zigars does not run per call.
    UnknownBackend,
    /// A flag value still holds a launcher placeholder such as
    /// `${user_config.zig_path}`: the client (for example an MCPB host) did
    /// not substitute it because the setting was left unset or empty.
    UnexpandedPlaceholder,
};

/// Marker an MCPB host leaves in an argument when it has no value to
/// substitute for `${user_config.<key>}`.
const launcher_placeholder_marker = "${user_config.";

/// One-line explanation printed after a startup parse error, when the error
/// name alone does not say what to change.
pub fn parseErrorHint(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.UnexpandedPlaceholder => "a flag value is an unsubstituted launcher placeholder such as ${user_config.zig_path}; set that option in the client's extension settings (or drop the flag) so it receives a real value",
        error.EmptyFlagValue => "a flag that takes a path or name was given an empty value; drop the flag to use its default",
        error.UnexpectedFlagValue => "--inherit-env, --allow-broad-workspace, --http-no-auth, --help, and --version take no value; pass the flag alone (for example --inherit-env, not --inherit-env=true)",
        error.InvalidProfile => "--profile accepts core (the default), standard, or full",
        error.ConflictingHttpAuth => "--http-no-auth turns the HTTP bearer-token check off, so it cannot be combined with --http-token-file",
        error.AuditLogModeWithoutLog => "--audit-log-mode only selects how much an audit log records; add --audit-log <workspace-path> to write one, or drop --audit-log-mode",
        error.UnsafeHttpHost => "--host must be a loopback address for the HTTP transport: 127.0.0.1, ::1, or localhost",
        error.InvalidAuditLogMode => "--audit-log-mode accepts metadata (the default), redacted, or full",
        else => null,
    };
}

/// Parses argv-style startup flags into an owned Config.
/// The returned config owns duplicated strings and must be deinitialized by the caller.
pub fn parse(allocator: std.mem.Allocator, io: std.Io, raw_args: []const []const u8) !Config {
    // Normalize input here so downstream paths can rely on validated shape.
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const cwd = cwd_buf[0..cwd_len];
    var result = try ownedDefaults(allocator, cwd);
    errdefer result.deinit(allocator);
    // Repeatable flags accumulate here and move into `result` once parsing succeeds.
    var backends: std.ArrayList(backend_paths.Entry) = .empty;
    errdefer {
        for (backends.items) |entry| freeEntry(allocator, entry);
        backends.deinit(allocator);
    }
    var extra_zig: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (extra_zig.items) |value| allocator.free(value);
        extra_zig.deinit(allocator);
    }
    var audit_log_mode_given = false;

    var i: usize = 1;
    while (i < raw_args.len) : (i += 1) {
        // `arg` is the flag name: the whole argument, or the part before the
        // first `=` of `--name=value`. `values` yields that inline value or
        // the next argv entry, so both spellings take the same path below.
        const flag = splitFlagArg(raw_args[i]);
        const arg = flag.name;
        const values: FlagValues = .{ .args = raw_args, .index = &i, .inline_value = flag.inline_value };
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try flag.rejectValue();
            return ParseError.HelpRequested;
        }
        if (std.mem.eql(u8, arg, "--version")) {
            try flag.rejectValue();
            return ParseError.VersionRequested;
        }

        if (std.mem.eql(u8, arg, "--workspace")) {
            try replaceOwned(allocator, &result.workspace, values);
        } else if (std.mem.eql(u8, arg, "--zig-path")) {
            try replaceOwned(allocator, &result.zig_path, values);
        } else if (std.mem.eql(u8, arg, "--zls-path")) {
            try replaceOwned(allocator, &result.zls_path, values);
        } else if (std.mem.eql(u8, arg, "--zlint-path")) {
            try replaceOwned(allocator, &result.zlint_path, values);
        } else if (std.mem.eql(u8, arg, "--zwanzig-path")) {
            try replaceOwned(allocator, &result.zwanzig_path, values);
        } else if (std.mem.eql(u8, arg, "--zflame-path")) {
            try replaceOwned(allocator, &result.zflame_path, values);
        } else if (std.mem.eql(u8, arg, "--diff-folded-path")) {
            try replaceOwned(allocator, &result.diff_folded_path, values);
        } else if (std.mem.eql(u8, arg, "--host")) {
            try replaceOwned(allocator, &result.host, values);
        } else if (std.mem.eql(u8, arg, "--cache-dir")) {
            const value = try dupeNext(allocator, values);
            if (value.len == 0) {
                allocator.free(value);
                return ParseError.EmptyFlagValue;
            }
            if (result.cache_dir) |old| allocator.free(old);
            result.cache_dir = value;
        } else if (std.mem.eql(u8, arg, "--audit-log")) {
            const value = try dupeNext(allocator, values);
            if (value.len == 0) {
                allocator.free(value);
                return ParseError.InvalidAuditLogPath;
            }
            if (result.audit_log_path) |old| allocator.free(old);
            result.audit_log_path = value;
        } else if (std.mem.eql(u8, arg, "--audit-log-mode")) {
            const value = try values.next();
            result.audit_log_mode = audit.parseMode(value) orelse return ParseError.InvalidAuditLogMode;
            audit_log_mode_given = true;
        } else if (std.mem.eql(u8, arg, "--http-token-file")) {
            const value = try dupeNext(allocator, values);
            if (value.len == 0) {
                allocator.free(value);
                return ParseError.EmptyFlagValue;
            }
            if (result.http_token_file) |old| allocator.free(old);
            result.http_token_file = value;
        } else if (std.mem.eql(u8, arg, "--http-no-auth")) {
            try flag.rejectValue();
            result.http_no_auth = true;
        } else if (std.mem.eql(u8, arg, "--inherit-env")) {
            try flag.rejectValue();
            result.inherit_env = true;
        } else if (std.mem.eql(u8, arg, "--allow-broad-workspace")) {
            try flag.rejectValue();
            result.allow_broad_workspace = true;
        } else if (std.mem.eql(u8, arg, backend_paths.flag)) {
            try appendBackendPath(allocator, &backends, values);
        } else if (std.mem.eql(u8, arg, backend_paths.extra_zig_flag)) {
            const value = try dupeNext(allocator, values);
            errdefer allocator.free(value);
            if (value.len == 0) return ParseError.EmptyFlagValue;
            try extra_zig.append(allocator, value);
        } else if (std.mem.eql(u8, arg, "--profile")) {
            const value = try values.next();
            result.profile = profiles.parseProfile(value) orelse return ParseError.InvalidProfile;
        } else if (std.mem.eql(u8, arg, "--transport")) {
            const value = try values.next();
            if (std.mem.eql(u8, value, "stdio")) {
                result.transport = .stdio;
            } else if (std.mem.eql(u8, value, "http")) {
                result.transport = .http;
            } else {
                return ParseError.InvalidTransport;
            }
        } else if (std.mem.eql(u8, arg, "--port")) {
            const value = try values.next();
            result.port = std.fmt.parseInt(u16, value, 10) catch return ParseError.InvalidPort;
            // Port 0 asks the OS for an ephemeral port, which is non-deterministic
            // and breaks any client that needs to reconnect to a fixed port.
            if (result.port == 0) return ParseError.InvalidPort;
        } else if (std.mem.eql(u8, arg, "--timeout-ms")) {
            const value = try values.next();
            result.timeout_ms = std.fmt.parseInt(i64, value, 10) catch return ParseError.InvalidTimeout;
            if (result.timeout_ms <= 0) return ParseError.InvalidTimeout;
        } else if (std.mem.eql(u8, arg, "--zls-timeout-ms")) {
            const value = try values.next();
            result.zls_timeout_ms = std.fmt.parseInt(i64, value, 10) catch return ParseError.InvalidTimeout;
            if (result.zls_timeout_ms <= 0) return ParseError.InvalidTimeout;
        } else {
            return ParseError.UnknownArgument;
        }
    }

    // One spelling per host from here on: the loopback check, the bind
    // address, and the Host/Origin allowlist all see the same lower-case,
    // bracket-free value (`LOCALHOST` -> `localhost`, `[::1]` -> `::1`).
    try normalizeHost(allocator, &result.host);
    if (result.transport == .http and !isLoopbackHttpHost(result.host)) return ParseError.UnsafeHttpHost;
    if (result.http_no_auth and result.http_token_file != null) return ParseError.ConflictingHttpAuth;
    // A mode without a log would be accepted and then record nothing.
    if (audit_log_mode_given and result.audit_log_path == null) return ParseError.AuditLogModeWithoutLog;

    // Every command runs with the workspace as its working directory, so a
    // relative executable path would be looked up inside the workspace (where
    // an agent can write) instead of where the operator pointed. Pin each one
    // to the directory the server was started in, once, here.
    for ([_]*[]const u8{
        &result.zig_path,
        &result.zls_path,
        &result.zlint_path,
        &result.zwanzig_path,
        &result.zflame_path,
        &result.diff_folded_path,
    }) |field| try absolutizeExecutable(allocator, cwd, field);
    for (backends.items) |*entry| try absolutizeExecutable(allocator, cwd, &entry.path);
    for (extra_zig.items) |*value| try absolutizeExecutable(allocator, cwd, value);

    result.backend_paths = try backends.toOwnedSlice(allocator);
    result.extra_zig_paths = try extra_zig.toOwnedSlice(allocator);
    return result;
}

/// Replaces a relative executable path that has a directory part
/// (`./tools/zig`, `bin/zls`, `../zig/zig`) with the absolute path it names
/// from `cwd`, the server's startup directory. A bare name (`zig`) is left for
/// the PATH lookup and an absolute path is left as it is. `field` is
/// allocator-owned before and after.
fn absolutizeExecutable(allocator: std.mem.Allocator, cwd: []const u8, field: *[]const u8) !void {
    const value = field.*;
    if (std.fs.path.isAbsolute(value)) return;
    const has_directory = std.mem.indexOfScalar(u8, value, '/') != null or
        (builtin.os.tag == .windows and std.mem.indexOfScalar(u8, value, '\\') != null);
    if (!has_directory) return;
    const absolute = try std.fs.path.resolve(allocator, &.{ cwd, value });
    allocator.free(value);
    field.* = absolute;
}

/// Lower-cases an owned host value in place and drops the brackets of an IPv6
/// literal (`[::1]`), so one host has one spelling everywhere it is used.
fn normalizeHost(allocator: std.mem.Allocator, host: *[]const u8) !void {
    const value = host.*;
    const bare = if (value.len >= 2 and value[0] == '[' and value[value.len - 1] == ']') value[1 .. value.len - 1] else value;
    const normalized = try std.ascii.allocLowerString(allocator, bare);
    allocator.free(value);
    host.* = normalized;
}

/// Parses the flag value as `<name>=<path>` and appends an owned entry.
fn appendBackendPath(allocator: std.mem.Allocator, backends: *std.ArrayList(backend_paths.Entry), values: FlagValues) !void {
    const spec = backend_paths.parseSpec(try values.next()) catch |err| return switch (err) {
        error.InvalidBackendPath => ParseError.InvalidBackendPath,
        error.UnknownBackend => ParseError.UnknownBackend,
    };
    const name = try allocator.dupe(u8, spec.name);
    errdefer allocator.free(name);
    const path = try allocator.dupe(u8, spec.path);
    errdefer allocator.free(path);
    try backends.append(allocator, .{ .name = name, .path = path });
}

/// Frees one owned backend entry's name and path.
fn freeEntry(allocator: std.mem.Allocator, entry: backend_paths.Entry) void {
    allocator.free(entry.name);
    allocator.free(entry.path);
}

/// Frees an owned backend slice from `toOwnedSlice` and its entries. The empty
/// default (`&.{}`) is static and is not freed.
fn freeBackendPaths(allocator: std.mem.Allocator, entries: []const backend_paths.Entry) void {
    for (entries) |entry| freeEntry(allocator, entry);
    if (entries.len > 0) allocator.free(entries);
}

/// Frees an owned string slice from `toOwnedSlice` and its strings. The empty
/// default (`&.{}`) is static and is not freed.
fn freeStrings(allocator: std.mem.Allocator, values: []const []const u8) void {
    for (values) |value| allocator.free(value);
    if (values.len > 0) allocator.free(values);
}

/// Returns true only for hosts that keep the HTTP transport bound to loopback.
pub fn isLoopbackHttpHost(host: []const u8) bool {
    return std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "::1") or
        std.mem.eql(u8, host, "[::1]") or
        std.ascii.eqlIgnoreCase(host, "localhost");
}

/// Allocates default config string values so every field is always allocator-owned.
/// Uniform ownership allows Config.deinit to free all fields unconditionally.
fn ownedDefaults(allocator: std.mem.Allocator, cwd: []const u8) !Config {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const workspace = try allocator.dupe(u8, cwd);
    errdefer allocator.free(workspace);
    const zig_path = try allocator.dupe(u8, "zig");
    errdefer allocator.free(zig_path);
    const zls_path = try allocator.dupe(u8, "zls");
    errdefer allocator.free(zls_path);
    const zlint_path = try allocator.dupe(u8, "zlint");
    errdefer allocator.free(zlint_path);
    const zwanzig_path = try allocator.dupe(u8, "zwanzig");
    errdefer allocator.free(zwanzig_path);
    const zflame_path = try allocator.dupe(u8, "zflame");
    errdefer allocator.free(zflame_path);
    const diff_folded_path = try allocator.dupe(u8, "diff-folded");
    errdefer allocator.free(diff_folded_path);
    const host = try allocator.dupe(u8, "127.0.0.1");
    errdefer allocator.free(host);

    return .{
        .workspace = workspace,
        .zig_path = zig_path,
        .zls_path = zls_path,
        .zlint_path = zlint_path,
        .zwanzig_path = zwanzig_path,
        .zflame_path = zflame_path,
        .diff_folded_path = diff_folded_path,
        .host = host,
    };
}

/// Replaces an owned string field with the flag value, freeing the old value.
/// Empty values are rejected so path-like flags fail at startup rather than at first use.
fn replaceOwned(allocator: std.mem.Allocator, field: *[]const u8, values: FlagValues) !void {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const value = try dupeNext(allocator, values);
    if (value.len == 0) {
        allocator.free(value);
        return ParseError.EmptyFlagValue;
    }
    allocator.free(field.*);
    field.* = value;
}

/// Duplicates the flag value (see FlagValues.next).
fn dupeNext(allocator: std.mem.Allocator, values: FlagValues) ![]const u8 {
    return allocator.dupe(u8, try values.next());
}

/// One command-line argument split into a flag name and an optional inline
/// value. `--name=value` splits at the first `=`, so the value may itself
/// contain `=` (`--backend-path=zvm=/opt/zvm`) and may be empty (`--name=`).
/// Any other argument, including the separate-value form, is all name.
pub const FlagArg = struct {
    name: []const u8,
    /// The text after the first `=`, or null when the argument had none.
    inline_value: ?[]const u8 = null,

    /// Fails with UnexpectedFlagValue when a flag that takes no value was
    /// spelled `--flag=value`, for example `--inherit-env=true`.
    fn rejectValue(self: FlagArg) ParseError!void {
        if (self.inline_value != null) return ParseError.UnexpectedFlagValue;
    }
};

/// Splits `raw` into a flag name and inline value; see FlagArg.
pub fn splitFlagArg(raw: []const u8) FlagArg {
    if (std.mem.startsWith(u8, raw, "--")) {
        if (std.mem.indexOfScalar(u8, raw, '=')) |eq| return .{ .name = raw[0..eq], .inline_value = raw[eq + 1 ..] };
    }
    return .{ .name = raw };
}

/// Source of one flag's value: the inline `--name=value` text when present,
/// otherwise the next argv entry (advancing the caller's index past it).
const FlagValues = struct {
    args: []const []const u8,
    index: *usize,
    inline_value: ?[]const u8,

    /// Returns the value, borrowed from argv. Rejects a missing separate
    /// value and a value that still carries an unsubstituted launcher
    /// placeholder. Empty values pass through so each flag keeps the
    /// empty-value error it reports for `--flag ""`.
    fn next(self: FlagValues) ParseError![]const u8 {
        const value = self.inline_value orelse blk: {
            self.index.* += 1;
            if (self.index.* >= self.args.len) return ParseError.MissingValue;
            break :blk self.args[self.index.*];
        };
        if (isLauncherPlaceholder(value)) return ParseError.UnexpandedPlaceholder;
        return value;
    }
};

/// True when `value` contains an MCPB `${user_config.<key>}` placeholder the
/// host left unsubstituted. No real path, name, or number contains one.
pub fn isLauncherPlaceholder(value: []const u8) bool {
    return std.mem.indexOf(u8, value, launcher_placeholder_marker) != null;
}

/// Static CLI help text; stdout remains reserved for MCP JSON-RPC.
pub fn usage() []const u8 {
    // Keep CLI help text in one place so option contracts stay aligned with tests.
    return
    \\zigars - deterministic Zig development MCP server
    \\
    \\Usage:
    \\  zigars [--workspace <path>] [--zig-path <path>] [--zls-path <path>]
    \\        [--zlint-path <path>] [--zwanzig-path <path>] [--zflame-path <path>]
    \\        [--diff-folded-path <path>]
    \\        [--transport stdio|http] [--host 127.0.0.1|localhost|::1] [--port 8080]
    \\        [--http-token-file <path>] [--http-no-auth]
    \\        [--cache-dir <path>] [--timeout-ms <n>] [--zls-timeout-ms <n>]
    \\        [--audit-log <workspace-path>] [--audit-log-mode metadata|redacted|full]
    \\        [--profile core|standard|full] [--inherit-env] [--allow-broad-workspace]
    \\        [--backend-path <name>=<path>]... [--extra-zig-path <path>]...
    \\  zigars cli workspace-info --workspace <path> --json
    \\  zigars cli doctor --workspace <path> --probe-backends=false --json
    \\
    \\A flag that takes a value accepts it as the next argument or after `=`:
    \\--workspace <path> and --workspace=<path> are the same. Flags without a value
    \\(--inherit-env, --allow-broad-workspace, --http-no-auth) take no `=value`.
    \\stdio is the safest default for Codex. http is local-only and must bind loopback.
    \\Every HTTP request must send Authorization: Bearer <token>. The token is
    \\generated per launch and written to <cache-dir>/http-<port>.token (mode 0600,
    \\removed at exit); its path is printed on stderr. --http-token-file reads the
    \\token from a file instead (32-512 characters: letters, digits, -._~+/ and
    \\trailing =). --http-no-auth turns the check off, for local testing only.
    \\--profile picks the registered tools: core (default) is the everyday build, test,
    \\format, ZLS, docs, and agent workflow loop; standard adds static analysis, lint,
    \\API, CI-report, and trust tools; full registers every tool. In any profile
    \\zigars_tool_search finds every tool and zigars_tool_call runs read-only ones.
    \\--timeout-ms (default 30000) is the default command timeout; long-running tools
    \\(build, test, translate-c, validation runs, dependency fetches, tools that run
    \\project code) default to 300000 or --timeout-ms when larger. A per-call
    \\timeout_ms argument overrides both, up to 3600000.
    \\Spawned commands get an allowlisted environment (PATH, HOME, locale, temp and
    \\cache dirs, ZIG_*, ...); --inherit-env passes the full environment to
    \\zigars-managed commands. Commands the caller chooses (zig_profile_run,
    \\zig_bench_run, zig_coverage_run, zig_libfuzzer_run, ...) always use the allowlist.
    \\zigars runs only executables configured here. A relative executable path with
    \\a directory part (./tools/zig) is resolved against the directory zigars was
    \\started in, not the workspace. --backend-path sets an optional
    \\backend (zvm, samply, tracy-capture, lldb, heaptrack, valgrind, afl-fuzz,
    \\llvm-objdump, llvm-dwarfdump, llvm-symbolizer, qemu-<arch>, probe-rs, openocd,
    \\pyocd, picotool); unset backends run by name from PATH. Per-call path
    \\arguments such as lldb_path must equal the configured path. --extra-zig-path
    \\adds a Zig toolchain that zig_matrix_check may run.
    \\The server refuses to start when the workspace is a filesystem root, the home
    \\directory, or a directory containing it; --allow-broad-workspace lifts the
    \\home-directory refusal. Filesystem roots are always refused.
    \\Audit logging is off by default. Full audit mode records raw MCP payloads and should
    \\only be used intentionally for local forensic debugging. --audit-log-mode
    \\requires --audit-log.
    \\stdout is reserved for MCP JSON-RPC in server mode. In explicit cli mode,
    \\successful command output is JSON on stdout and diagnostics go to stderr.
    \\
    ;
}
