//! Path and source-text classification for the hexagonal architecture
//! guard: logical path normalization, `zigars` root member names, layer and
//! test-file classification, retired and root-file paths, the comment,
//! string, brace, and test-region scanners the per-line walls rely on, and
//! the import-target predicates that define each layer's wall.
const std = @import("std");

const Allocator = std.mem.Allocator;

const import_prefix = "@import(\"";

// Rule, layer, and token policy extracted to architecture_guard/policy.zig.
const policy = @import("policy.zig");
const Layer = policy.Layer;
const FileScan = policy.FileScan;
const allowed_root_zig_files = policy.allowed_root_zig_files;
const allowed_root_public_aliases = policy.allowed_root_public_aliases;
const retired_source_paths = policy.retired_source_paths;
const retired_source_prefixes = policy.retired_source_prefixes;

/// Collapses `.` and `..` path segments into a `/`-separated logical path.
/// Accepts both separators so Windows-walked source paths normalize the same.
pub fn normalizePath(allocator: Allocator, path: []const u8) ![]u8 {
    // Normalize and constrain path handling here before any downstream filesystem action.
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);

    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len > 0) _ = parts.pop();
            continue;
        }
        try parts.append(allocator, part);
    }
    return std.mem.join(allocator, "/", parts.items);
}

/// Resolves an approved `zigars.<member>` alias to its source file.
pub fn zigarsMemberPath(suffix: []const u8) ?[]const u8 {
    // Normalize and constrain path handling here before any downstream filesystem action.
    const member = zigarsRootMemberName(suffix) orelse return null;
    if (std.mem.eql(u8, member, "adapters")) return "src/adapters/root.zig";
    if (std.mem.eql(u8, member, "app")) return "src/app/root.zig";
    if (std.mem.eql(u8, member, "bootstrap")) return "src/bootstrap/root.zig";
    if (std.mem.eql(u8, member, "domain")) return "src/domain/root.zig";
    if (std.mem.eql(u8, member, "infra")) return "src/infra/root.zig";
    if (std.mem.eql(u8, member, "manifest")) return "src/manifest/mod.zig";
    return null;
}

/// Extracts the first member identifier from text following `@import("zigars")`.
pub fn zigarsRootMemberName(suffix: []const u8) ?[]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    if (!std.mem.startsWith(u8, suffix, ".")) return null;
    var end: usize = 1;
    while (end < suffix.len) : (end += 1) {
        const byte = suffix[end];
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') break;
    }
    if (end == 1) return null;
    return suffix[1..end];
}

/// Reports whether `src/root.zig` may expose `name`.
pub fn rootPublicAliasAllowed(name: []const u8) bool {
    return containsPath(&allowed_root_public_aliases, name);
}

/// Tracks whether a production file imports both adapters and infra.
pub fn updateCompositionScan(scan: *FileScan, normalized: []const u8) void {
    if (std.mem.startsWith(u8, normalized, "src/adapters/")) scan.imports_adapter = true;
    if (std.mem.startsWith(u8, normalized, "src/infra/")) scan.imports_infra = true;
}

/// Classifies a repository path into an architecture layer.
pub fn layerForPath(path: []const u8) Layer {
    // Normalize and constrain path handling here before any downstream filesystem action.
    if (std.mem.startsWith(u8, path, "src/domain/")) return .domain;
    if (std.mem.startsWith(u8, path, "src/app/")) return .app;
    if (std.mem.startsWith(u8, path, "src/adapters/mcp/")) return .adapter_mcp;
    if (std.mem.startsWith(u8, path, "src/adapters/")) return .adapter_other;
    if (std.mem.startsWith(u8, path, "src/infra/")) return .infra;
    if (std.mem.startsWith(u8, path, "src/bootstrap/")) return .bootstrap;
    if (std.mem.startsWith(u8, path, "src/manifest/")) return .manifest;
    if (std.mem.startsWith(u8, path, "src/testing/fakes/")) return .testing_fakes;
    if (std.mem.startsWith(u8, path, "src/testing/")) return .testing;
    return .other;
}

/// Reports whether a layer is production code guarded by target-layer rules.
pub fn isTargetLayer(layer: Layer) bool {
    return switch (layer) {
        .domain, .app, .adapter_mcp, .adapter_other, .infra, .bootstrap, .manifest, .testing_fakes => true,
        // `.testing` is test scaffolding and `.other` is fail-closed elsewhere;
        // neither is a production target layer.
        .testing, .other => false,
    };
}

/// Reports whether a path is test scaffolding for architecture-wall purposes.
pub fn isTestFile(path: []const u8) bool {
    // `src/testing/**` (outside the effect-checked `fakes/` port doubles) is
    // test scaffolding: treat the whole subtree as test context so it is exempt
    // from production import/effect walls without relying on a `_tests.zig`
    // suffix.
    if (layerForPath(path) == .testing) return true;
    return std.mem.endsWith(u8, path, "_tests.zig") or std.mem.endsWith(u8, path, "_test.zig");
}

/// Reports whether a path is a Zig file directly under `src/`.
pub fn isRootZigFile(path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, "src/")) return false;
    const rest = path["src/".len..];
    return std.mem.endsWith(u8, rest, ".zig") and std.mem.indexOfScalar(u8, rest, '/') == null;
}

/// Checks the direct-`src/` file allowlist.
pub fn rootFileAllowed(path: []const u8) bool {
    return containsPath(&allowed_root_zig_files, path);
}

/// Reports whether a path belongs to a retired source surface.
pub fn isRetiredSourcePath(path: []const u8) bool {
    // Normalize and constrain path handling here before any downstream filesystem action.
    for (retired_source_paths) |retired_path| {
        if (std.mem.eql(u8, path, retired_path)) return true;
    }
    for (retired_source_prefixes) |retired_prefix| {
        if (std.mem.startsWith(u8, path, retired_prefix)) return true;
    }
    return false;
}

/// Strip a trailing line comment, but only at a `//` that sits in code context.
/// A `//` inside a string literal (e.g. a URL or a path in a `"…"` argument) is
/// not a comment and must not truncate the line, or token/import checks would
/// see a misleading prefix (LOW-7).
pub fn withoutLineComment(line: []const u8) []const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var in_string = false;
    var escaped = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (escaped) {
            escaped = false;
            continue;
        }
        if (in_string) {
            if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        if (c == '"') {
            in_string = true;
            continue;
        }
        if (c == '/' and i + 1 < line.len and line[i + 1] == '/') {
            return line[0..i];
        }
    }
    return line;
}

/// Reports whether a line opens a top-level Zig `test` block.
pub fn testBlockStarts(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t");
    return std.mem.startsWith(u8, trimmed, "test ") or std.mem.startsWith(u8, trimmed, "test{") or std.mem.startsWith(u8, trimmed, "test {");
}

/// The last line (1-based) of a file's *leading* import block — the contiguous
/// run of module-scope `@import` declarations, blank lines, and comments at the
/// top of the file, before any production construct. Returns 0 when the very
/// first non-blank/comment line is already production.
///
/// This is the abuse boundary for test-support imports (HIGH-2): a
/// `@import("…/testing/…")` declared inside the leading block is treated as a
/// production dependency (a real smell / the accident of "moving a testing
/// import to the top"), while one declared *after* production code — in the
/// trailing test region, next to the file's `test { … }` blocks — is recognized
/// as test support. The leading block can never unguard production code that
/// follows it, because the exemption is per-declaration and never latches.
pub fn leadingImportBlockEnd(bytes: []const u8) usize {
    var depth: isize = 0;
    var end: usize = 0;
    var line_no: usize = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw_line| {
        line_no += 1;
        const line = withoutLineComment(raw_line);
        if (depth == 0) {
            const trimmed = std.mem.trim(u8, line, " \t");
            if (trimmed.len == 0 or isModuleScopeImportDecl(trimmed)) {
                end = line_no;
            } else {
                // First production construct ends the leading block.
                return end;
            }
        }
        depth += braceDelta(line);
        if (depth < 0) depth = 0;
    }
    return end;
}

/// True when the source contains at least one depth-0 `test { … }` block.
pub fn fileHasTestBlock(bytes: []const u8) bool {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var depth: isize = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw_line| {
        const line = withoutLineComment(raw_line);
        if (depth == 0 and testBlockStarts(line)) return true;
        depth += braceDelta(line);
        if (depth < 0) depth = 0;
    }
    return false;
}

/// 1-based line of the file's *first* top-level `test { … }` block, or 0 when
/// the file has none. Everything after this line is the trailing test region:
/// the test blocks, their helpers, and the test-support doubles they construct.
/// Anchoring the trailing-region exemption on a real test block (never on a
/// heuristic import line) keeps it from latching production code that merely
/// follows a tail testing import (HIGH-2).
pub fn firstTopLevelTestBlockLine(bytes: []const u8) usize {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var depth: isize = 0;
    var line_no: usize = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw_line| {
        line_no += 1;
        const line = withoutLineComment(raw_line);
        if (depth == 0 and testBlockStarts(line)) return line_no;
        depth += braceDelta(line);
        if (depth < 0) depth = 0;
    }
    return 0;
}

/// True when `line_no` sits strictly after the start of the trailing test
/// region (`region_start != 0`). The `test { … }` opener line itself is handled
/// by the existing `enters_test_block` path, so the region for *declarations*
/// begins on the following line.
pub fn inTrailingTestRegion(line_no: usize, region_start: usize) bool {
    return region_start != 0 and line_no > region_start;
}

/// True when `line` opens a module-scope declaration (`const`/`fn`, optionally
/// `pub`) whose declared identifier is marked as test support — its name
/// contains `Test`/`test`, e.g. `ResourceTestProvider` or `resourceTestContext`.
/// Used only inside the trailing test region and only at depth 0, so it
/// recognizes test-support doubles/builders while leaving production
/// declarations (`artifactResource`, a plain `sneaky`) guarded. Gating on the
/// declared *name* — not mere position — is what prevents a HIGH-2 latch.
pub fn isTestSupportNamedDeclStart(line: []const u8) bool {
    const name = moduleScopeDeclName(line) orelse return false;
    return identifierIsTestSupport(name);
}

/// The declared identifier of a module-scope `const`/`fn` declaration line
/// (`const Foo = …` → "Foo", `pub fn bar(` → "bar"), or null when the line is
/// not such a declaration. Only depth-0 declaration openers are passed in.
pub fn moduleScopeDeclName(line: []const u8) ?[]const u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var trimmed = std.mem.trim(u8, line, " \t");
    if (std.mem.startsWith(u8, trimmed, "pub ")) trimmed = std.mem.trimStart(u8, trimmed["pub ".len..], " \t");
    const keyword: []const u8 = if (std.mem.startsWith(u8, trimmed, "const "))
        "const "
    else if (std.mem.startsWith(u8, trimmed, "fn "))
        "fn "
    else
        return null;
    const rest = std.mem.trimStart(u8, trimmed[keyword.len..], " \t");
    var end: usize = 0;
    while (end < rest.len) : (end += 1) {
        const c = rest[end];
        if (!std.ascii.isAlphanumeric(c) and c != '_') break;
    }
    if (end == 0) return null;
    return rest[0..end];
}

/// True when an identifier names test support — it contains the substring
/// `test` case-insensitively (covers `Test`, `test`, `TestProvider`,
/// `testContext`). Deliberately narrow: it keys on the conventional test
/// naming a production identifier would not carry.
fn identifierIsTestSupport(name: []const u8) bool {
    if (name.len < 4) return false;
    var i: usize = 0;
    while (i + 4 <= name.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(name[i .. i + 4], "test")) return true;
    }
    return false;
}

/// Reports whether a trimmed line declares a module-scope import binding.
fn isModuleScopeImportDecl(trimmed: []const u8) bool {
    const is_const = std.mem.startsWith(u8, trimmed, "const ") or std.mem.startsWith(u8, trimmed, "pub const ");
    if (!is_const) return false;
    return std.mem.indexOf(u8, trimmed, import_prefix) != null;
}

/// A module-scope test-support import declaration: a `const … = @import("…")`
/// at depth 0, after the leading import block, in a file that has tests. These
/// sit in the trailing test region next to the `test { … }` blocks and are
/// consumed by them; importing them is test support, not a production
/// dependency. Position-gating on the leading block keeps a misplaced/abusive
/// top-of-file testing import out of this exemption (HIGH-2).
pub fn isTrailingTestSupportImport(line: []const u8, line_no: usize, leading_end: usize, has_tests: bool) bool {
    if (!has_tests) return false;
    if (line_no <= leading_end) return false;
    return isModuleScopeImportDecl(std.mem.trim(u8, line, " \t"));
}

/// Reports whether a line is content from a Zig multiline string literal.
pub fn isMultilineStringLiteralLine(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t");
    return std.mem.startsWith(u8, trimmed, "\\\\");
}

/// Computes brace-depth delta for code outside strings and char literals.
pub fn braceDelta(line: []const u8) isize {
    // Multiline-string content (`\\…`) is not code; its braces never nest.
    if (isMultilineStringLiteralLine(line)) return 0;
    var delta: isize = 0;
    var in_string = false;
    var in_char = false;
    var escaped = false;
    for (line) |byte| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if ((in_string or in_char) and byte == '\\') {
            escaped = true;
            continue;
        }
        if (in_string) {
            if (byte == '"') in_string = false;
            continue;
        }
        if (in_char) {
            // Char literals (`'{'`, `'}'`, `'\''`) must not move brace depth.
            if (byte == '\'') in_char = false;
            continue;
        }
        if (byte == '"') {
            in_string = true;
            continue;
        }
        if (byte == '\'') {
            in_char = true;
            continue;
        }
        if (byte == '{') delta += 1;
        if (byte == '}') delta -= 1;
    }
    return delta;
}

/// Reports whether an import resolves to Zig's standard library.
pub fn isStdImport(path: []const u8) bool {
    return std.mem.eql(u8, path, "std");
}

/// Reports whether an import resolves under `src/domain/`.
pub fn isDomainImport(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "src/domain/");
}

/// Reports whether an import resolves under `src/app/`.
pub fn isAppImport(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "src/app/");
}

/// Reports whether an import resolves under `src/testing/fakes/`.
pub fn isTestingFakesImport(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "src/testing/fakes/");
}

/// Reports whether an import resolves under `src/testing/`.
pub fn isTestingImport(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "src/testing/");
}

/// Reports whether a source path belongs to test scaffolding.
pub fn isTestingPath(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "src/testing/");
}

/// Reports whether an app import is exactly the port contract file.
pub fn isAppPortsImport(path: []const u8) bool {
    return std.mem.eql(u8, path, "src/app/ports.zig");
}

/// Reports whether an import is the bare `mcp` module name. With build.zig
/// wiring available, `mcp` resolves to the vendored protocol module under
/// `src/adapters/mcp/protocol/` and the `src/adapters/` walls apply instead;
/// this covers the unresolved name (e.g. when build.zig cannot be parsed).
fn isMcpImport(path: []const u8) bool {
    return std.mem.eql(u8, path, "mcp");
}

/// Reports whether an import reaches runtime composition state.
pub fn isRuntimeImport(path: []const u8) bool {
    return std.mem.eql(u8, path, "src/runtime.zig") or
        std.mem.eql(u8, path, "src/bootstrap/runtime_state.zig");
}

/// Reports whether an import targets retired shared helper modules.
pub fn isRetiredCommonImport(path: []const u8) bool {
    return std.mem.eql(u8, path, "src/tools/common.zig") or std.mem.eql(u8, path, "src/tools/shared_core.zig");
}

/// Reports whether an import targets retired public handler modules.
pub fn isRetiredHandlerImport(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "src/tools/");
}

/// Reports whether an import targets a retired public handler implementation.
pub fn isPublicHandlerImport(path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, "src/tools/")) return false;
    if (isRetiredCommonImport(path)) return false;
    if (std.mem.endsWith(u8, path, "_tests.zig")) return false;
    return true;
}

/// Reports whether an import targets retired manifest or dispatch surfaces.
pub fn isRetiredManifestOrDispatchImport(path: []const u8) bool {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return std.mem.eql(u8, path, "src/tool_manifest.zig") or
        std.mem.startsWith(u8, path, "src/tool_manifest/") or
        std.mem.eql(u8, path, "src/tool_handlers.zig") or
        std.mem.eql(u8, path, "src/tool_registry.zig") or
        std.mem.eql(u8, path, "src/tool_metadata.zig") or
        std.mem.eql(u8, path, "src/server.zig") or
        std.mem.startsWith(u8, path, "src/mcp_server");
}

/// Reports whether an import targets a concrete effect implementation.
fn isConcreteEffectImport(path: []const u8) bool {
    return std.mem.eql(u8, path, "src/command.zig") or
        std.mem.eql(u8, path, "src/workspace.zig") or
        std.mem.eql(u8, path, "src/artifacts.zig") or
        std.mem.eql(u8, path, "src/doctor.zig") or
        std.mem.eql(u8, path, "src/observability.zig") or
        std.mem.startsWith(u8, path, "src/infra/zls/");
}

/// Reports whether an import targets public MCP result rendering helpers.
pub fn isPublicMcpResultRenderer(path: []const u8) bool {
    return std.mem.eql(u8, path, "src/json_result.zig") or
        std.mem.eql(u8, path, "src/tool_errors.zig") or
        std.mem.eql(u8, path, "src/resource_errors.zig");
}

/// Reports imports forbidden from the MCP adapter layer.
pub fn mcpAdapterForbiddenImport(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "src/infra/") or
        std.mem.startsWith(u8, path, "src/bootstrap/") or
        isConcreteEffectImport(path) or
        isRetiredHandlerImport(path) or
        isRuntimeImport(path);
}

/// Reports MCP-facing imports forbidden from infra.
pub fn infraMcpForbiddenImport(path: []const u8) bool {
    return isMcpImport(path) or
        std.mem.startsWith(u8, path, "src/adapters/") or
        (std.mem.startsWith(u8, path, "src/bootstrap/") and !isRuntimeImport(path)) or
        isRetiredManifestOrDispatchImport(path) or
        isPublicMcpResultRenderer(path);
}

/// Reports whether a path belongs to the MCP adapter package.
fn isMcpAdapterPath(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "src/adapters/mcp/");
}

/// The adapters package aggregator re-exports each adapter sub-root (cli, mcp);
/// it is wiring, not a cross-adapter dependency, so the cross-adapter wall does
/// not apply to it (mirrors how `src/root.zig` aggregates the layer roots).
pub fn isAdaptersAggregatorRoot(path: []const u8) bool {
    return std.mem.eql(u8, path, "src/adapters/root.zig");
}

/// Non-MCP adapters (e.g. a CLI adapter) must stay isolated from sibling
/// adapters and from infra/bootstrap/effect modules; they compose only app use
/// cases and domain types. Cross-adapter coupling and direct effect/transport
/// imports erode the hexagonal boundary just as they do for the MCP adapter.
pub fn adapterOtherForbiddenImport(path: []const u8) bool {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return isMcpImport(path) or
        isMcpAdapterPath(path) or
        std.mem.startsWith(u8, path, "src/infra/") or
        std.mem.startsWith(u8, path, "src/bootstrap/") or
        isConcreteEffectImport(path) or
        isRetiredHandlerImport(path) or
        isRetiredManifestOrDispatchImport(path) or
        isRuntimeImport(path) or
        isPublicMcpResultRenderer(path);
}

/// Reports imports forbidden from manifest metadata modules.
pub fn manifestForbiddenImport(path: []const u8) bool {
    // Keep this logic centralized so callers observe one consistent behavior path.
    return isMcpImport(path) or
        isRuntimeImport(path) or
        isRetiredHandlerImport(path) or
        isRetiredManifestOrDispatchImport(path) or
        std.mem.startsWith(u8, path, "src/app/") or
        std.mem.startsWith(u8, path, "src/adapters/") or
        std.mem.startsWith(u8, path, "src/infra/") or
        std.mem.startsWith(u8, path, "src/bootstrap/") or
        isPublicMcpResultRenderer(path);
}

/// Reports whether a file may compose adapters with infra implementations.
pub fn compositionAllowedPath(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "src/bootstrap/") or
        std.mem.eql(u8, path, "src/main.zig") or
        std.mem.eql(u8, path, "src/root.zig");
}

/// Checks whether `path` exactly matches one entry in a static path list.
fn containsPath(comptime paths: []const []const u8, path: []const u8) bool {
    for (paths) |candidate| {
        if (std.mem.eql(u8, candidate, path)) return true;
    }
    return false;
}
