//! Pure keyword matching for `zigars_tool_search`: scores one tool's metadata
//! against a free-text query. Every query keyword must match somewhere in the
//! tool (name, group, group keywords, or description), so adding keywords only
//! narrows the result; stronger fields (the name) outrank weaker ones (the
//! description). No allocation, no I/O.
const std = @import("std");

/// `limit` used when the caller omits it.
pub const default_limit: i64 = 10;
/// Largest accepted `limit`.
pub const max_limit: i64 = 100;
/// Query keywords beyond this count are ignored, bounding the work per tool.
pub const max_keywords: usize = 16;

/// The searchable metadata of one tool. Every slice is borrowed.
pub const Candidate = struct {
    name: []const u8,
    description: []const u8,
    group: []const u8,
    group_keywords: []const []const u8 = &.{},
};

/// Points per keyword by the strongest field it matches.
const exact_name_points: u32 = 100;
const name_points: u32 = 20;
const group_points: u32 = 8;
const keyword_points: u32 = 5;
const description_points: u32 = 2;

/// Returns the match score of `candidate` for `query`, or null when some
/// keyword matches none of its fields. An empty query (no keywords) matches
/// every candidate with score 0, so callers list tools in their own order.
/// Keywords are separated by whitespace or commas and compared
/// case-insensitively as substrings; a query equal to the tool name scores
/// highest.
pub fn score(query: []const u8, candidate: Candidate) ?u32 {
    const trimmed = std.mem.trim(u8, query, " \t\r\n,");
    var total: u32 = 0;
    if (trimmed.len > 0 and std.ascii.eqlIgnoreCase(trimmed, candidate.name)) total += exact_name_points;
    var keywords = std.mem.tokenizeAny(u8, trimmed, " \t\r\n,");
    var seen: usize = 0;
    while (keywords.next()) |keyword| {
        if (seen == max_keywords) break;
        seen += 1;
        total += keywordPoints(keyword, candidate) orelse return null;
    }
    return total;
}

/// Points for the strongest field `keyword` matches, or null when none does.
fn keywordPoints(keyword: []const u8, candidate: Candidate) ?u32 {
    if (contains(candidate.name, keyword)) return name_points;
    if (contains(candidate.group, keyword)) return group_points;
    for (candidate.group_keywords) |group_keyword| {
        if (contains(group_keyword, keyword)) return keyword_points;
    }
    if (contains(candidate.description, keyword)) return description_points;
    return null;
}

/// Case-insensitive substring test.
fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}
