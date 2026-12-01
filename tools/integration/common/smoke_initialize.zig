//! Assertions on the MCP `initialize` result shared by the stdio and HTTP smoke suites.
const std = @import("std");

const JsonValue = std.json.Value;

/// Returns the trust manifest URI that an `initialize` result links under
/// `_meta["dev.zigars/trustManifest"]` (the key holds a dot, so dot paths
/// cannot reach it). Fails when the link is missing or when the result still
/// carries the retired top-level `zigars` vendor field.
pub fn trustManifestUri(init_result: JsonValue) ![]const u8 {
    if (init_result != .object) return error.AssertionFailed;
    if (init_result.object.get("zigars") != null) return error.AssertionFailed;
    const meta = init_result.object.get("_meta") orelse return error.AssertionFailed;
    if (meta != .object) return error.AssertionFailed;
    const link = meta.object.get("dev.zigars/trustManifest") orelse return error.AssertionFailed;
    if (link != .object) return error.AssertionFailed;
    const uri = link.object.get("uri") orelse return error.AssertionFailed;
    if (uri != .string) return error.AssertionFailed;
    return uri.string;
}

test "trustManifestUri reads the _meta link and rejects a top-level vendor field" {
    const parsed = try std.json.parseFromSlice(JsonValue, std.testing.allocator,
        \\{"_meta":{"dev.zigars/trustManifest":{"uri":"zigars://trust/manifest"}}}
    , .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("zigars://trust/manifest", try trustManifestUri(parsed.value));

    const legacy = try std.json.parseFromSlice(JsonValue, std.testing.allocator,
        \\{"zigars":{"trust_manifest":{"uri":"x"}},"_meta":{"dev.zigars/trustManifest":{"uri":"x"}}}
    , .{});
    defer legacy.deinit();
    try std.testing.expectError(error.AssertionFailed, trustManifestUri(legacy.value));
}
