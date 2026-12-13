//! Public-declaration snapshots for `zig_api_baseline_init` and `zig_api_check`
//! (mode=baseline), and the comparison of two snapshots.
//!
//! A snapshot records each `pub` declaration line with its file, line, kind,
//! name, signature text, and `qualified_name`: the name prefixed with the
//! named containers (`const X = struct {`, `fn X(...) {`) that enclose the
//! line, so `Config.init` and `Server.init` stay distinct. Container tracking
//! counts braces per line outside strings and comments; it is a text
//! heuristic, not a parse.
//!
//! Both halves are bounded so a hostile file (or baseline) cannot make the
//! server's work or its response grow faster than the input:
//! - The qualified prefix is built once per container change, not per
//!   declaration, and holds at most `max_qualified_depth` names and
//!   `max_qualified_prefix_bytes` bytes. A declaration inside a container
//!   whose name was not recorded carries `qualified_name_truncated: true`.
//! - A snapshot holds at most `max_snapshot_declarations` declarations; the
//!   caller reports when that cap cut it.
//! - Pairing indexes the baseline by identity, so a comparison costs time
//!   linear in the two snapshots instead of their product.
const std = @import("std");
const zig_analysis = @import("../../../domain/zig/analysis.zig");

/// Most enclosing container names recorded in one qualified name.
pub const max_qualified_depth: usize = 32;
/// Most bytes of enclosing container names (with their dots) recorded in one
/// qualified name.
pub const max_qualified_prefix_bytes: usize = 256;
/// Most declarations one snapshot holds, across all the files it covers.
pub const max_snapshot_declarations: usize = 50_000;

/// Declaration allowance shared by every file of one snapshot.
pub const Budget = struct {
    remaining: usize = max_snapshot_declarations,
    /// A declaration was left out because the allowance ran out.
    truncated: bool = false,
};

/// Snapshots the `pub` declaration lines of one source file with a fresh
/// budget; see `appendSnapshot`. Returns an allocator-owned JSON array.
pub fn publicDeclSnapshotValue(allocator: std.mem.Allocator, file: ?[]const u8, contents: []const u8) !std.json.Value {
    var decls = std.json.Array.init(allocator);
    var budget: Budget = .{};
    try appendSnapshot(allocator, &decls, file, contents, &budget);
    return .{ .array = decls };
}

/// Appends one entry per `pub` declaration line of `contents` to `decls`
/// while `budget` allows, setting `budget.truncated` when it cuts the list.
/// Entries are allocated with `allocator` (callers use an arena).
pub fn appendSnapshot(allocator: std.mem.Allocator, decls: *std.json.Array, file: ?[]const u8, contents: []const u8, budget: *Budget) !void {
    var containers: Containers = .{};
    defer containers.deinit(allocator);
    // Every entry of this file shares one copy of its path.
    const file_value: std.json.Value = if (file) |path| .{ .string = try allocator.dupe(u8, path) } else .null;
    var lines = std.mem.splitScalar(u8, contents, '\n');
    var line_no: usize = 1;
    while (lines.next()) |line| : (line_no += 1) {
        const trimmed = std.mem.trim(u8, line, " \t");
        const declared_name = sourceDeclName(trimmed);
        if (std.mem.startsWith(u8, trimmed, "pub ")) {
            if (zig_analysis.declKind(trimmed)) |kind| {
                if (budget.remaining == 0) {
                    budget.truncated = true;
                    return;
                }
                budget.remaining -= 1;
                const name = declared_name orelse declName(trimmed, kind);
                var obj = std.json.ObjectMap.empty;
                try obj.put(allocator, "file", file_value);
                try obj.put(allocator, "line", .{ .integer = @intCast(line_no) });
                try obj.put(allocator, "kind", .{ .string = kind });
                try obj.put(allocator, "name", if (name) |text| .{ .string = try allocator.dupe(u8, text) } else .null);
                try obj.put(allocator, "qualified_name", if (name) |text| .{ .string = try containers.qualify(allocator, text) } else .null);
                if (name != null and containers.dropped > 0) try obj.put(allocator, "qualified_name_truncated", .{ .bool = true });
                try obj.put(allocator, "signature", .{ .string = try allocator.dupe(u8, trimmed) });
                try decls.append(.{ .object = obj });
            }
        }
        try applyLineBraces(allocator, &containers, trimmed, declared_name);
    }
}

/// The braces open at the current line, with the qualified prefix of the
/// named ones (`A.B.`) kept up to date as braces open and close.
const Containers = struct {
    levels: std.ArrayList(Level) = .empty,
    /// Recorded container names, each followed by a dot.
    prefix: std.ArrayList(u8) = .empty,
    /// Open levels whose names are in `prefix`.
    recorded: usize = 0,
    /// Open named levels whose names are not in `prefix` (past a cap).
    dropped: usize = 0,

    const Kind = enum(u8) { unnamed, recorded, dropped };
    const Level = struct {
        kind: Kind,
        /// `prefix.len` before this level opened.
        prefix_len: u16,
    };

    fn deinit(self: *Containers, allocator: std.mem.Allocator) void {
        self.levels.deinit(allocator);
        self.prefix.deinit(allocator);
    }

    /// Opens a brace, named by the declaration that opened it or unnamed.
    /// Once a name is dropped no inner name is recorded, so the prefix always
    /// names the outermost containers in order.
    fn open(self: *Containers, allocator: std.mem.Allocator, name: ?[]const u8) !void {
        const prefix_len: u16 = @intCast(self.prefix.items.len);
        const kind: Kind = if (name) |text| kind: {
            const fits = self.dropped == 0 and self.recorded < max_qualified_depth and
                self.prefix.items.len + text.len + 1 <= max_qualified_prefix_bytes;
            if (!fits) break :kind .dropped;
            try self.prefix.ensureUnusedCapacity(allocator, text.len + 1);
            self.prefix.appendSliceAssumeCapacity(text);
            self.prefix.appendAssumeCapacity('.');
            break :kind .recorded;
        } else .unnamed;
        errdefer self.prefix.shrinkRetainingCapacity(prefix_len);
        try self.levels.append(allocator, .{ .kind = kind, .prefix_len = prefix_len });
        switch (kind) {
            .recorded => self.recorded += 1,
            .dropped => self.dropped += 1,
            .unnamed => {},
        }
    }

    /// Closes the innermost open brace; a stray `}` closes nothing.
    fn close(self: *Containers) void {
        const level = self.levels.pop() orelse return;
        switch (level.kind) {
            .recorded => {
                self.prefix.shrinkRetainingCapacity(level.prefix_len);
                self.recorded -= 1;
            },
            .dropped => self.dropped -= 1,
            .unnamed => {},
        }
    }

    /// The recorded prefix followed by `name`, allocator-owned.
    fn qualify(self: *const Containers, allocator: std.mem.Allocator, name: []const u8) ![]u8 {
        return std.mem.concat(allocator, u8, &.{ self.prefix.items, name });
    }
};

/// Applies the braces a source line opens and closes, outside string
/// literals, character literals, and comments, to the open-container stack.
/// The first brace the line opens belongs to `declared_name`.
fn applyLineBraces(allocator: std.mem.Allocator, containers: *Containers, line: []const u8, declared_name: ?[]const u8) !void {
    var pending = declared_name;
    var index: usize = 0;
    while (index < line.len) : (index += 1) {
        switch (line[index]) {
            '"', '\'' => |quote| {
                index += 1;
                while (index < line.len and line[index] != quote) : (index += 1) {
                    if (line[index] == '\\') index += 1;
                }
            },
            // A line comment or a multiline string literal runs to the end of the line.
            '/' => if (index + 1 < line.len and line[index + 1] == '/') return,
            '\\' => if (index + 1 < line.len and line[index + 1] == '\\') return,
            '{' => {
                try containers.open(allocator, pending);
                pending = null;
            },
            '}' => containers.close(),
            else => {},
        }
    }
}

/// Returns the name a source line declares with `fn`, `const`, or `var`, after
/// any leading `pub`, `export`, `extern "lib"`, `inline`, `noinline`,
/// `threadlocal`, or `comptime`; null when the line declares nothing by name.
fn sourceDeclName(line: []const u8) ?[]const u8 {
    const modifiers = [_][]const u8{ "pub ", "export ", "extern ", "inline ", "noinline ", "threadlocal ", "comptime " };
    var rest = line;
    strip: while (true) {
        for (modifiers) |modifier| {
            if (!std.mem.startsWith(u8, rest, modifier)) continue;
            rest = std.mem.trimStart(u8, rest[modifier.len..], " \t");
            if (rest.len > 0 and rest[0] == '"') {
                // `extern "c"`: skip the library name.
                const close = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return null;
                rest = std.mem.trimStart(u8, rest[close + 1 ..], " \t");
            }
            continue :strip;
        }
        break;
    }
    for ([_][]const u8{ "fn ", "const ", "var " }) |keyword| {
        if (!std.mem.startsWith(u8, rest, keyword)) continue;
        const after = std.mem.trimStart(u8, rest[keyword.len..], " \t");
        var end: usize = 0;
        while (end < after.len and (std.ascii.isAlphanumeric(after[end]) or after[end] == '_')) : (end += 1) {}
        return if (end == 0) null else after[0..end];
    }
    return null;
}

/// Extracts the identifier following the `pub <kind>` keyword on a source line
/// (fn/const/type/var/extern/export); null when the kind has no name marker or
/// no identifier follows. Heuristic text scan, not a parse.
pub fn declName(line: []const u8, kind: []const u8) ?[]const u8 {
    const marker = if (std.mem.eql(u8, kind, "fn") or std.mem.eql(u8, kind, "function"))
        "fn "
    else if (std.mem.eql(u8, kind, "const") or std.mem.eql(u8, kind, "type"))
        "const "
    else if (std.mem.eql(u8, kind, "var"))
        "var "
    else if (std.mem.eql(u8, kind, "extern"))
        "extern "
    else if (std.mem.eql(u8, kind, "export"))
        "export "
    else
        return null;
    const start = (std.mem.indexOf(u8, line, marker) orelse return null) + marker.len;
    var end = start;
    while (end < line.len and (std.ascii.isAlphanumeric(line[end]) or line[end] == '_')) : (end += 1) {}
    if (end == start) return null;
    return line[start..end];
}

/// Reads the "signature" string from a snapshot declaration JSON object; a
/// difference here (for a matched name) is what a comparison flags as a change.
pub fn declSignature(value: std.json.Value) ?[]const u8 {
    const obj = switch (value) {
        .object => |o| o,
        else => return null,
    };
    return switch (obj.get("signature") orelse .null) {
        .string => |s| s,
        else => null,
    };
}

/// How a snapshot declaration is recognised across two snapshots.
const DeclIdentity = struct {
    file: ?[]const u8,
    qualified_name: ?[]const u8,
    name: ?[]const u8,
    signature: ?[]const u8,

    /// Reads the identity fields of a snapshot declaration; null when the value
    /// is not an object or has neither a name nor a signature to go by.
    fn of(value: std.json.Value) ?DeclIdentity {
        const obj = switch (value) {
            .object => |o| o,
            else => return null,
        };
        const identity: DeclIdentity = .{
            .file = stringField(obj, "file"),
            .qualified_name = stringField(obj, "qualified_name"),
            .name = stringField(obj, "name"),
            .signature = stringField(obj, "signature"),
        };
        if (identity.name == null and identity.qualified_name == null and identity.signature == null) return null;
        return identity;
    }

    /// True when both describe the same declaration: the same file, when both
    /// record one, and the same qualified name. A side written before
    /// qualified names existed is paired by plain name, and unnamed
    /// declarations are paired by their signature text.
    fn matches(self: DeclIdentity, other: DeclIdentity) bool {
        if (self.file) |self_file| {
            if (other.file) |other_file| {
                if (!std.mem.eql(u8, self_file, other_file)) return false;
            }
        }
        if (self.qualified_name) |self_qualified| {
            if (other.qualified_name) |other_qualified| return std.mem.eql(u8, self_qualified, other_qualified);
        }
        const self_name = self.name orelse self.qualified_name;
        const other_name = other.name orelse other.qualified_name;
        if (self_name) |a_name| {
            const b_name = other_name orelse return false;
            return std.mem.eql(u8, a_name, b_name);
        }
        if (other_name != null) return false;
        return std.mem.eql(u8, self.signature orelse return false, other.signature orelse return false);
    }

    fn sameSignature(self: DeclIdentity, other: DeclIdentity) bool {
        return std.mem.eql(u8, self.signature orelse "", other.signature orelse "");
    }
};

fn stringField(obj: std.json.ObjectMap, field: []const u8) ?[]const u8 {
    return switch (obj.get(field) orelse .null) {
        .string => |value| value,
        else => null,
    };
}

/// Diffs two public-declaration snapshots. Each `after` declaration is paired
/// with one not yet paired `before` declaration of the same identity (file and
/// qualified name), preferring an identical signature and then the earliest
/// one; a pair whose signatures differ is changed, an unpaired `after`
/// declaration is added, and every `before` declaration left unpaired is
/// removed. Results are appended to the caller's arrays. Time is linear in
/// the two snapshots.
pub fn comparePublicDecls(allocator: std.mem.Allocator, before: std.json.Array, after: std.json.Array, added: *std.json.Array, removed: *std.json.Array, changed: *std.json.Array) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var index = try PairingIndex.init(arena.allocator(), before.items);
    for (after.items) |after_decl| {
        const identity = DeclIdentity.of(after_decl) orelse continue;
        const paired_index = index.take(identity) orelse {
            try added.append(after_decl);
            continue;
        };
        const before_decl = before.items[paired_index];
        if (!std.mem.eql(u8, declSignature(before_decl) orelse "", declSignature(after_decl) orelse "")) {
            var item = std.json.ObjectMap.empty;
            try item.put(allocator, "before", before_decl);
            try item.put(allocator, "after", after_decl);
            try changed.append(.{ .object = item });
        }
    }
    for (before.items, index.paired, index.identities) |before_decl, was_paired, identity| {
        if (was_paired or identity == null) continue;
        try removed.append(before_decl);
    }
}

/// Which `before` declarations a bucket may hold, by their file.
const Family = union(enum) {
    /// Declarations recorded in this file.
    file: []const u8,
    /// Declarations that record no file.
    no_file,
    /// Every declaration, whatever its file.
    all,
};

/// The identity text a bucket groups `before` declarations by.
const Dim = enum(u8) {
    /// Qualified name, of declarations that have one.
    qualified = 'Q',
    /// Name (or qualified name when unnamed), of declarations that have a qualified name.
    qualified_by_name = 'q',
    /// Name, of declarations without a qualified name.
    name = 'n',
    /// Signature, of declarations with neither.
    signature = 'S',
};

const Slot = struct {
    family: Family,
    dim: Dim,
    text: []const u8,
};

/// Unpaired `before` declarations indexed so that each lookup touches only
/// declarations it pairs with. `matches` is not an equivalence (a side
/// without a file or qualified name pairs more loosely), so every `before`
/// declaration is filed under each bucket some identity could look it up by:
/// its file and every file (`Family`), by the identity texts of `Dim`, once
/// for any signature and once for its own signature.
const PairingIndex = struct {
    identities: []?DeclIdentity,
    paired: []bool,
    buckets: std.AutoHashMapUnmanaged(u64, Bucket) = .empty,

    const Bucket = struct {
        /// Indices into `before`, ascending.
        members: std.ArrayList(usize) = .empty,
        /// Members before this position are all paired.
        cursor: usize = 0,
    };

    fn init(arena: std.mem.Allocator, before: []const std.json.Value) !PairingIndex {
        var self: PairingIndex = .{
            .identities = try arena.alloc(?DeclIdentity, before.len),
            .paired = try arena.alloc(bool, before.len),
        };
        @memset(self.paired, false);
        for (before, 0..) |decl, index| {
            const identity = DeclIdentity.of(decl);
            self.identities[index] = identity;
            const member = identity orelse continue;
            var slots_buf: [4]Slot = undefined;
            for (memberSlots(member, &slots_buf)) |slot| {
                try self.addMember(arena, bucketKey(slot, null), index);
                try self.addMember(arena, bucketKey(slot, member.signature orelse ""), index);
            }
        }
        return self;
    }

    fn addMember(self: *PairingIndex, arena: std.mem.Allocator, key: u64, index: usize) !void {
        const entry = try self.buckets.getOrPut(arena, key);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        const members = &entry.value_ptr.members;
        // A declaration reaches one bucket twice only through a hash collision.
        if (members.items.len > 0 and members.items[members.items.len - 1] == index) return;
        try members.append(arena, index);
    }

    /// Pairs `identity` with the earliest unpaired `before` declaration it
    /// matches, preferring one with the identical signature; marks it paired.
    fn take(self: *PairingIndex, identity: DeclIdentity) ?usize {
        var slots_buf: [4]Slot = undefined;
        const slots = querySlots(identity, &slots_buf);
        const found = self.earliest(slots, identity, true) orelse self.earliest(slots, identity, false) orelse return null;
        self.paired[found] = true;
        return found;
    }

    fn earliest(self: *PairingIndex, slots: []const Slot, identity: DeclIdentity, exact: bool) ?usize {
        var best: ?usize = null;
        for (slots) |slot| {
            const key = bucketKey(slot, if (exact) identity.signature orelse "" else null);
            const candidate = self.firstUnpaired(key, identity, exact) orelse continue;
            if (best == null or candidate < best.?) best = candidate;
        }
        return best;
    }

    fn firstUnpaired(self: *PairingIndex, key: u64, identity: DeclIdentity, exact: bool) ?usize {
        const bucket = self.buckets.getPtr(key) orelse return null;
        const members = bucket.members.items;
        while (bucket.cursor < members.len and self.paired[members[bucket.cursor]]) bucket.cursor += 1;
        for (members[bucket.cursor..]) |index| {
            if (self.paired[index]) continue;
            // Every member matches unless its key collided with this one.
            const candidate = self.identities[index].?;
            if (!candidate.matches(identity)) continue;
            if (exact and !candidate.sameSignature(identity)) continue;
            return index;
        }
        return null;
    }
};

/// The buckets a `before` declaration is filed under.
fn memberSlots(identity: DeclIdentity, out: *[4]Slot) []const Slot {
    var count: usize = 0;
    const families = [2]Family{ if (identity.file) |path| .{ .file = path } else .no_file, .all };
    for (families) |family| {
        if (identity.qualified_name) |qualified| {
            out[count] = .{ .family = family, .dim = .qualified, .text = qualified };
            out[count + 1] = .{ .family = family, .dim = .qualified_by_name, .text = identity.name orelse qualified };
            count += 2;
        } else {
            out[count] = if (identity.name) |name|
                .{ .family = family, .dim = .name, .text = name }
            else
                .{ .family = family, .dim = .signature, .text = identity.signature.? };
            count += 1;
        }
    }
    return out[0..count];
}

/// The buckets that hold every `before` declaration `identity` matches
/// (see `DeclIdentity.matches`).
fn querySlots(identity: DeclIdentity, out: *[4]Slot) []const Slot {
    var count: usize = 0;
    var families_buf: [2]Family = undefined;
    const families: []const Family = if (identity.file) |path| families: {
        families_buf = .{ .{ .file = path }, .no_file };
        break :families &families_buf;
    } else &.{.all};
    for (families) |family| {
        if (identity.qualified_name) |qualified| {
            out[count] = .{ .family = family, .dim = .qualified, .text = qualified };
            out[count + 1] = .{ .family = family, .dim = .name, .text = identity.name orelse qualified };
            count += 2;
        } else if (identity.name) |name| {
            out[count] = .{ .family = family, .dim = .qualified_by_name, .text = name };
            out[count + 1] = .{ .family = family, .dim = .name, .text = name };
            count += 2;
        } else {
            out[count] = .{ .family = family, .dim = .signature, .text = identity.signature.? };
            count += 1;
        }
    }
    return out[0..count];
}

/// Hash of a bucket: the slot, and for an exact-signature bucket the signature.
fn bucketKey(slot: Slot, exact_signature: ?[]const u8) u64 {
    var hasher = std.hash.Wyhash.init(0);
    switch (slot.family) {
        .file => |path| {
            hasher.update("F");
            hashText(&hasher, path);
        },
        .no_file => hasher.update("N"),
        .all => hasher.update("A"),
    }
    hasher.update(&.{@backingInt(slot.dim)});
    hashText(&hasher, slot.text);
    if (exact_signature) |signature| {
        hasher.update("E");
        hashText(&hasher, signature);
    } else hasher.update("I");
    return hasher.final();
}

/// Hashes `text` behind its length, so adjacent texts cannot run together.
fn hashText(hasher: *std.hash.Wyhash, text: []const u8) void {
    const len: u64 = text.len;
    hasher.update(std.mem.asBytes(&len));
    hasher.update(text);
}

test "deep container nesting keeps snapshots linear and marks truncated names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const levels = 10_000;
    const line = "pub const A = struct {\n";
    const source = try allocator.alloc(u8, levels * line.len);
    for (0..levels) |index| @memcpy(source[index * line.len ..][0..line.len], line);

    const snapshot = (try publicDeclSnapshotValue(allocator, "src/deep.zig", source)).array;
    try std.testing.expectEqual(@as(usize, levels), snapshot.items.len);
    var qualified_bytes: usize = 0;
    for (snapshot.items, 0..) |decl, depth| {
        const qualified = decl.object.get("qualified_name").?.string;
        try std.testing.expect(qualified.len <= max_qualified_prefix_bytes + "A".len);
        qualified_bytes += qualified.len;
        // The first `max_qualified_depth` containers are named in full.
        const truncated = decl.object.get("qualified_name_truncated") != null;
        try std.testing.expectEqual(depth > max_qualified_depth, truncated);
    }
    try std.testing.expectEqualStrings("A.A.A", snapshot.items[2].object.get("qualified_name").?.string);
    // Quadratic growth would be about levels^2 bytes (10^8); the cap keeps it
    // within a constant per declaration.
    try std.testing.expect(qualified_bytes <= levels * (2 * max_qualified_depth + 1));

    // Unnamed braces cost nothing per declaration either.
    const open_braces = try allocator.alloc(u8, 100_000);
    @memset(open_braces, '{');
    const flat = try std.mem.concat(allocator, u8, &.{ open_braces, "\npub const a = 1;\npub const b = 2;\n" });
    const flat_snapshot = (try publicDeclSnapshotValue(allocator, null, flat)).array;
    try std.testing.expectEqualStrings("a", flat_snapshot.items[0].object.get("qualified_name").?.string);
    try std.testing.expect(flat_snapshot.items[0].object.get("qualified_name_truncated") == null);

    // A container whose name does not fit the byte cap is dropped, and with
    // it every inner name, so the prefix stays a true prefix.
    const long_name = try allocator.alloc(u8, max_qualified_prefix_bytes);
    @memset(long_name, 'L');
    const wide = try std.mem.concat(allocator, u8, &.{ "pub const Outer = struct {\npub const ", long_name, " = struct {\npub const Inner = struct {\npub fn f() void {}\n};\n};\npub fn g() void {}\n};\n" });
    const wide_snapshot = (try publicDeclSnapshotValue(allocator, null, wide)).array;
    const names = [_][]const u8{ "Outer", "", "Outer.Inner", "Outer.f", "Outer.g" };
    try std.testing.expectEqual(names.len, wide_snapshot.items.len);
    try std.testing.expectEqualStrings("Outer.Inner", wide_snapshot.items[2].object.get("qualified_name").?.string);
    try std.testing.expectEqualStrings("Outer.f", wide_snapshot.items[3].object.get("qualified_name").?.string);
    try std.testing.expect(wide_snapshot.items[3].object.get("qualified_name_truncated") != null);
    try std.testing.expectEqualStrings("Outer.g", wide_snapshot.items[4].object.get("qualified_name").?.string);
    try std.testing.expect(wide_snapshot.items[4].object.get("qualified_name_truncated") == null);
}

test "a snapshot stops at the declaration cap and says so" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var decls = std.json.Array.init(allocator);
    var budget: Budget = .{ .remaining = 3 };
    try appendSnapshot(allocator, &decls, "src/a.zig", "pub const a = 1;\npub const b = 2;\n", &budget);
    try std.testing.expect(!budget.truncated);
    try appendSnapshot(allocator, &decls, "src/b.zig", "pub const c = 3;\npub const d = 4;\n", &budget);
    try std.testing.expect(budget.truncated);
    try std.testing.expectEqual(@as(usize, 3), decls.items.len);
    try std.testing.expectEqualStrings("c", decls.items[2].object.get("name").?.string);
}

test "comparing large same-named snapshots stays linear and pairs exactly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // 20,000 declarations that share one qualified name: a scan per lookup
    // would compare about 2 * 10^8 pairs.
    const count = 20_000;
    var before = std.json.Array.init(allocator);
    var after = std.json.Array.init(allocator);
    for (0..count) |index| {
        for ([_]*std.json.Array{ &before, &after }, 0..) |side, which| {
            var obj = std.json.ObjectMap.empty;
            try obj.put(allocator, "file", .{ .string = "src/x.zig" });
            try obj.put(allocator, "name", .{ .string = "x" });
            try obj.put(allocator, "qualified_name", .{ .string = "x" });
            // `after` lists the same signatures in reverse order.
            const ordinal = if (which == 0) index else count - 1 - index;
            try obj.put(allocator, "signature", .{ .string = try std.fmt.allocPrint(allocator, "pub const x = {d};", .{ordinal}) });
            try side.append(.{ .object = obj });
        }
    }
    var added = std.json.Array.init(allocator);
    var removed = std.json.Array.init(allocator);
    var changed = std.json.Array.init(allocator);
    try comparePublicDecls(allocator, before, after, &added, &removed, &changed);
    try std.testing.expectEqual(@as(usize, 0), added.items.len);
    try std.testing.expectEqual(@as(usize, 0), removed.items.len);
    try std.testing.expectEqual(@as(usize, 0), changed.items.len);
}

test "pairing follows the identity rules for legacy and file-less sides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const Decl = struct { file: ?[]const u8 = null, name: ?[]const u8 = null, qualified: ?[]const u8 = null, signature: ?[]const u8 = null };
    const build = struct {
        fn value(a: std.mem.Allocator, decl: Decl) !std.json.Value {
            var obj = std.json.ObjectMap.empty;
            if (decl.file) |text| try obj.put(a, "file", .{ .string = text });
            if (decl.name) |text| try obj.put(a, "name", .{ .string = text });
            if (decl.qualified) |text| try obj.put(a, "qualified_name", .{ .string = text });
            if (decl.signature) |text| try obj.put(a, "signature", .{ .string = text });
            return .{ .object = obj };
        }
    }.value;
    const Case = struct { before: []const Decl, after: Decl, paired: ?usize };
    const cases = [_]Case{
        // A legacy baseline (no file, no qualified name) pairs by name.
        .{ .before = &.{.{ .name = "init", .signature = "pub fn init() void {}" }}, .after = .{ .file = "src/a.zig", .name = "init", .qualified = "Config.init", .signature = "pub fn init() u8 {}" }, .paired = 0 },
        // Different files never pair.
        .{ .before = &.{.{ .file = "src/b.zig", .name = "init", .qualified = "init" }}, .after = .{ .file = "src/a.zig", .name = "init", .qualified = "init" }, .paired = null },
        // A file-less current side pairs with any file.
        .{ .before = &.{.{ .file = "src/b.zig", .name = "init", .qualified = "Config.init" }}, .after = .{ .name = "init", .qualified = "Config.init" }, .paired = 0 },
        // Qualified names decide when both sides have them.
        .{ .before = &.{ .{ .file = "src/a.zig", .name = "init", .qualified = "Server.init" }, .{ .file = "src/a.zig", .name = "init", .qualified = "Config.init" } }, .after = .{ .file = "src/a.zig", .name = "init", .qualified = "Config.init" }, .paired = 1 },
        // A side without a qualified name pairs with a qualified one by name.
        .{ .before = &.{.{ .file = "src/a.zig", .name = "init", .qualified = "Config.init" }}, .after = .{ .file = "src/a.zig", .name = "init" }, .paired = 0 },
        // An identical signature wins over an earlier namesake.
        .{ .before = &.{ .{ .name = "x", .signature = "pub const x = 1;" }, .{ .name = "x", .signature = "pub const x = 2;" } }, .after = .{ .name = "x", .signature = "pub const x = 2;" }, .paired = 1 },
        // Unnamed declarations pair by signature only.
        .{ .before = &.{ .{ .signature = "pub usingnamespace A;" }, .{ .signature = "pub usingnamespace B;" } }, .after = .{ .signature = "pub usingnamespace B;" }, .paired = 1 },
        .{ .before = &.{.{ .name = "B", .signature = "pub usingnamespace B;" }}, .after = .{ .signature = "pub usingnamespace B;" }, .paired = null },
    };
    for (cases) |case| {
        var before = std.json.Array.init(allocator);
        for (case.before) |decl| try before.append(try build(allocator, decl));
        var index = try PairingIndex.init(allocator, before.items);
        try std.testing.expectEqual(case.paired, index.take(DeclIdentity.of(try build(allocator, case.after)).?));
        // The index agrees with the reference rule.
        var reference: ?usize = null;
        const after_identity = DeclIdentity.of(try build(allocator, case.after)).?;
        for (before.items, 0..) |decl, position| {
            const identity = DeclIdentity.of(decl) orelse continue;
            if (!identity.matches(after_identity)) continue;
            if (identity.sameSignature(after_identity)) {
                reference = position;
                break;
            }
            if (reference == null) reference = position;
        }
        try std.testing.expectEqual(reference, case.paired);
    }
}
