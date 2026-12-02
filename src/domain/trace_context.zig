//! W3C Trace Context and W3C Baggage value rules for the reserved request
//! `_meta` keys `traceparent`, `tracestate`, and `baggage` (MCP 2026-07-28,
//! "General fields: `_meta`"), and the `TRACEPARENT`/`TRACESTATE` values a
//! spawned command receives so its spans join the caller's trace.
//!
//! Parsing follows the receiving rules of the specifications: a value that
//! does not match its grammar is ignored rather than repaired, `tracestate`
//! is only meaningful next to a valid `traceparent`, and `baggage` stands on
//! its own. This module is pure: callers supply random span ids.
const std = @import("std");

/// Length of a version-00 `traceparent`: `00-<32 hex>-<16 hex>-<2 hex>`.
pub const traceparent_len: usize = 55;
/// Hex digits of a trace id.
pub const trace_id_len: usize = 32;
/// Hex digits of a span (parent) id.
pub const span_id_len: usize = 16;

/// Most `tracestate` list members a valid header may carry.
pub const max_tracestate_members: usize = 32;
/// Longest `tracestate` handed to a spawned command. W3C Trace Context asks
/// participants to propagate at least 512 characters; longer values are
/// dropped from the child environment instead of being cut mid-member.
pub const max_propagated_tracestate: usize = 512;

/// Most `baggage` list members a valid value may carry.
pub const max_baggage_members: usize = 64;
/// Longest valid `baggage` value, in bytes.
pub const max_baggage_bytes: usize = 8192;

/// A parsed `traceparent`. Ids and flags are lowercase hex text.
pub const TraceParent = struct {
    trace_id: [trace_id_len]u8,
    parent_id: [span_id_len]u8,
    flags: [2]u8,
};

/// Parses a `traceparent` value (W3C Trace Context, version 00 and the
/// forward-compatible prefix of later versions). Returns null when the value
/// is malformed: wrong length or separators, uppercase or non-hex digits, the
/// invalid version `ff`, or an all-zero trace or parent id. Surrounding
/// spaces and tabs are ignored.
pub fn parseTraceparent(raw: []const u8) ?TraceParent {
    const text = std.mem.trim(u8, raw, " \t");
    if (text.len < traceparent_len) return null;
    const version = text[0..2];
    if (!isLowerHex(version) or std.mem.eql(u8, version, "ff")) return null;
    if (std.mem.eql(u8, version, "00")) {
        if (text.len != traceparent_len) return null;
    } else if (text.len > traceparent_len and text[traceparent_len] != '-') {
        // A later version may append fields, always after another dash.
        return null;
    }
    if (text[2] != '-' or text[35] != '-' or text[52] != '-') return null;
    const trace_id = text[3..35];
    const parent_id = text[36..52];
    const flags = text[53..55];
    if (!isLowerHex(trace_id) or !isLowerHex(parent_id) or !isLowerHex(flags)) return null;
    if (allZero(trace_id) or allZero(parent_id)) return null;
    return .{ .trace_id = trace_id[0..trace_id_len].*, .parent_id = parent_id[0..span_id_len].*, .flags = flags[0..2].* };
}

/// Formats the version-00 `traceparent` a child span sends: the trace id, the
/// span that becomes the child's parent, and the trace flags.
pub fn formatTraceparent(trace_id: [trace_id_len]u8, span_id: [span_id_len]u8, flags: [2]u8) [traceparent_len]u8 {
    var out: [traceparent_len]u8 = undefined;
    @memcpy(out[0..3], "00-");
    @memcpy(out[3..35], &trace_id);
    out[35] = '-';
    @memcpy(out[36..52], &span_id);
    out[52] = '-';
    @memcpy(out[53..55], &flags);
    return out;
}

/// Lowercase hex text of 8 random bytes, rejecting the all-zero id W3C Trace
/// Context forbids. Returns null for all-zero input so the caller draws again.
pub fn spanIdFromBytes(bytes: [span_id_len / 2]u8) ?[span_id_len]u8 {
    if (std.mem.allEqual(u8, &bytes, 0)) return null;
    return std.fmt.bytesToHex(bytes, .lower);
}

/// Whether `text` is a valid `tracestate` value: at most 32 comma-separated
/// `key=value` members (empty members allowed), each key a simple or
/// multi-tenant key, each value 1-256 printable characters without `,` or `=`
/// and not ending in a space, and no key repeated.
pub fn isValidTracestate(text: []const u8) bool {
    var keys: [max_tracestate_members][]const u8 = undefined;
    var count: usize = 0;
    var members = std.mem.splitScalar(u8, text, ',');
    while (members.next()) |raw_member| {
        const member = std.mem.trim(u8, raw_member, " \t");
        if (member.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, member, '=') orelse return false;
        const key = member[0..eq];
        const value = member[eq + 1 ..];
        if (!isTracestateKey(key) or !isTracestateValue(value)) return false;
        if (count == max_tracestate_members) return false;
        for (keys[0..count]) |seen| {
            if (std.mem.eql(u8, seen, key)) return false;
        }
        keys[count] = key;
        count += 1;
    }
    return true;
}

/// Whether `text` is a valid `baggage` value (W3C Baggage): 1 to 64
/// comma-separated `key=value` members with optional `;`-separated
/// properties, keys HTTP tokens, values baggage octets (no spaces, quotes,
/// commas, semicolons, or backslashes), at most 8192 bytes.
pub fn isValidBaggage(text: []const u8) bool {
    if (text.len == 0 or text.len > max_baggage_bytes) return false;
    var count: usize = 0;
    var members = std.mem.splitScalar(u8, text, ',');
    while (members.next()) |raw_member| {
        count += 1;
        if (count > max_baggage_members) return false;
        var parts = std.mem.splitScalar(u8, raw_member, ';');
        const pair = parts.first();
        if (!isBaggagePair(pair, true)) return false;
        while (parts.next()) |property| {
            if (!isBaggagePair(property, false)) return false;
        }
    }
    return true;
}

/// `key OWS "=" OWS value`; a property may also be a bare `key`.
fn isBaggagePair(raw: []const u8, value_required: bool) bool {
    const pair = std.mem.trim(u8, raw, " \t");
    const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return !value_required and isToken(pair);
    const key = std.mem.trimEnd(u8, pair[0..eq], " \t");
    const value = std.mem.trimStart(u8, pair[eq + 1 ..], " \t");
    if (!isToken(key)) return false;
    for (value) |c| {
        if (!isBaggageOctet(c)) return false;
    }
    return true;
}

fn isTracestateKey(key: []const u8) bool {
    if (std.mem.indexOfScalar(u8, key, '@')) |at| {
        const tenant = key[0..at];
        const system = key[at + 1 ..];
        if (tenant.len == 0 or tenant.len > 241 or system.len == 0 or system.len > 14) return false;
        if (!isLowerAlpha(tenant[0]) and !std.ascii.isDigit(tenant[0])) return false;
        if (!isLowerAlpha(system[0])) return false;
        return allKeyChars(tenant[1..]) and allKeyChars(system[1..]);
    }
    if (key.len == 0 or key.len > 256 or !isLowerAlpha(key[0])) return false;
    return allKeyChars(key[1..]);
}

fn isTracestateValue(value: []const u8) bool {
    if (value.len == 0 or value.len > 256) return false;
    for (value) |c| {
        if (c != ' ' and !isTracestateNonBlank(c)) return false;
    }
    return value[value.len - 1] != ' ';
}

/// `nblk-chr`: printable ASCII except `,` and `=`.
fn isTracestateNonBlank(c: u8) bool {
    return c >= 0x21 and c <= 0x7E and c != ',' and c != '=';
}

fn allKeyChars(text: []const u8) bool {
    for (text) |c| {
        if (!(isLowerAlpha(c) or std.ascii.isDigit(c) or c == '_' or c == '-' or c == '*' or c == '/')) return false;
    }
    return true;
}

/// RFC 9110 `token`: one or more `tchar`.
fn isToken(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c)) continue;
        if (std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
    }
    return true;
}

/// `baggage-octet`: printable ASCII except `"`, `,`, `;`, and `\`.
fn isBaggageOctet(c: u8) bool {
    return c >= 0x21 and c <= 0x7E and c != '"' and c != ',' and c != ';' and c != '\\';
}

fn isLowerAlpha(c: u8) bool {
    return c >= 'a' and c <= 'z';
}

fn isLowerHex(text: []const u8) bool {
    for (text) |c| {
        if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    }
    return true;
}

fn allZero(text: []const u8) bool {
    return std.mem.allEqual(u8, text, '0');
}
