//! Release readiness domain: evidence-check plans, semver suggestion, release-note
//! drafting, and evidence pack assembly. No I/O occurs here; callers supply all
//! text evidence and receive owned result structs that they must deinit.

const std = @import("std");

/// Caller-provided evidence check and command used to verify it.
/// `text` is nil when the evidence was not supplied; an empty or blank string is treated as missing.
pub const EvidenceCheckInput = struct {
    name: []const u8,
    text: ?[]const u8,
    verify_with: []const u8,
    /// True when the evidence is the outcome of a gate (tests, CI, a scan), so
    /// text that reports a failure blocks the release. False for descriptive
    /// evidence such as an API diff or a changelog, where words like "error"
    /// describe the change rather than a failed check.
    reports_outcome: bool = false,
};

/// One release-readiness check with an owned optional summary.
/// `summary` is allocator-owned when non-nil and must be freed via deinit.
pub const EvidenceCheck = struct {
    name: []const u8,
    observed: bool,
    status: []const u8,
    verify_with: []const u8,
    summary: ?[]u8,

    /// Frees the owned summary and invalidates the check.
    pub fn deinit(self: *EvidenceCheck, allocator: std.mem.Allocator) void {
        if (self.summary) |summary| allocator.free(summary);
        self.* = undefined;
    }
};

/// Owned release plan summarizing evidence checks and block status.
/// `release_blocked` is true when any check is missing (observed=false) or
/// reports a failure (status "failing"); callers should treat a blocked plan
/// as a hard gate, not a suggestion.
pub const ReleasePlan = struct {
    checks: std.ArrayList(EvidenceCheck) = .empty,
    release_blocked: bool = true,

    /// Frees nested checks and backing storage.
    pub fn deinit(self: *ReleasePlan, allocator: std.mem.Allocator) void {
        for (self.checks.items) |*check| check.deinit(allocator);
        self.checks.deinit(allocator);
        self.* = undefined;
    }
};

/// Suggested semantic-version bump class derived from keyword evidence.
pub const SemverBump = enum {
    major,
    minor,
    patch,

    /// Returns the serialized bump token.
    pub fn text(self: SemverBump) []const u8 {
        return switch (self) {
            .major => "major",
            .minor => "minor",
            .patch => "patch",
        };
    }
};

/// How the `api_diff` evidence of a semver suggestion was read.
pub const ApiDiffEvidence = enum {
    /// No API diff was supplied.
    absent,
    /// A JSON object with `breaking_change_risk`, `removed`, `changed`, or
    /// `added`; its fields decided, not its wording.
    structured,
    /// Free text, read like a changelog.
    text,
    /// Looked like JSON but did not parse, or carried none of the API-diff
    /// fields; ignored rather than guessed at.
    unreadable,

    /// Stable snake_case code for structured results.
    pub fn code(self: ApiDiffEvidence) []const u8 {
        return @tagName(self);
    }
};

/// Semver recommendation plus human-readable rationale.
pub const SemverSuggestion = struct {
    bump: SemverBump,
    reason: []const u8,
    api_diff: ApiDiffEvidence = .absent,
};

/// Named release-note source text supplied by callers.
pub const ReleaseNoteInput = struct {
    title: []const u8,
    text: ?[]const u8,
};

/// Release-note section with allocator-owned body text.
pub const ReleaseNoteSection = struct {
    title: []const u8,
    body: []u8,

    /// Frees the owned section body.
    pub fn deinit(self: *ReleaseNoteSection, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
        self.* = undefined;
    }
};

/// Owned release-note draft with rendered markdown.
pub const ReleaseNotesDraft = struct {
    version: ?[]const u8,
    sections: std.ArrayList(ReleaseNoteSection) = .empty,
    markdown: []u8,
    requires_review: bool = true,

    /// Frees section bodies, backing storage, and rendered markdown.
    pub fn deinit(self: *ReleaseNotesDraft, allocator: std.mem.Allocator) void {
        for (self.sections.items) |*section| section.deinit(allocator);
        self.sections.deinit(allocator);
        allocator.free(self.markdown);
        self.* = undefined;
    }
};

/// Caller-provided evidence pointer for release review packs.
pub const EvidencePointerInput = struct {
    name: []const u8,
    text: ?[]const u8,
};

/// Evidence pointer with an owned optional summary.
pub const EvidencePointer = struct {
    name: []const u8,
    provided: bool,
    summary: ?[]u8,

    /// Frees the owned summary and invalidates the pointer.
    pub fn deinit(self: *EvidencePointer, allocator: std.mem.Allocator) void {
        if (self.summary) |summary| allocator.free(summary);
        self.* = undefined;
    }
};

/// Owned set of evidence pointers for release review.
pub const EvidencePack = struct {
    evidence: std.ArrayList(EvidencePointer) = .empty,
    ready_for_release_review: bool = false,

    /// Frees nested pointers and backing storage.
    pub fn deinit(self: *EvidencePack, allocator: std.mem.Allocator) void {
        for (self.evidence.items) |*pointer| pointer.deinit(allocator);
        self.evidence.deinit(allocator);
        self.* = undefined;
    }
};

/// Builds a release plan and blocks it when any required evidence is missing.
pub fn buildReleasePlan(allocator: std.mem.Allocator, inputs: []const EvidenceCheckInput) !ReleasePlan {
    var plan = ReleasePlan{};
    errdefer plan.deinit(allocator);
    for (inputs) |input| try appendEvidenceCheck(allocator, &plan.checks, input);
    plan.release_blocked = hasBlockingEvidence(plan.checks.items);
    return plan;
}

/// What one piece of semver evidence says about the change.
const ChangeSignal = struct {
    breaking: bool = false,
    additive: bool = false,
};

/// Suggests a semver bump; the highest applicable bump wins.
///
/// `api_diff` is read structurally when it is a JSON object such as a
/// `zig_api_check` result: `breaking_change_risk` true or a non-empty
/// `removed`/`changed` list is breaking, a non-empty `added` list is additive,
/// and its key names are never mistaken for findings. Free text (changelog,
/// release notes, a prose API diff) is matched on whole words, and a negated
/// statement such as "No breaking changes" or "nothing was removed" does not
/// count. `allocator` only backs the temporary JSON parse of `api_diff`; the
/// suggestion borrows string literals and owns nothing.
pub fn suggestSemver(allocator: std.mem.Allocator, api_diff: []const u8, changelog: []const u8, release_notes: []const u8) error{OutOfMemory}!SemverSuggestion {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var signal = ChangeSignal{};
    var api_evidence: ApiDiffEvidence = .absent;
    const api_trimmed = std.mem.trim(u8, api_diff, " \t\r\n");
    if (api_trimmed.len > 0) {
        if (api_trimmed[0] == '{' or api_trimmed[0] == '[') {
            if (try structuredApiSignal(allocator, api_trimmed)) |structured| {
                api_evidence = .structured;
                signal = structured;
            } else {
                api_evidence = .unreadable;
            }
        } else {
            api_evidence = .text;
            mergeSignal(&signal, textChangeSignal(api_trimmed));
        }
    }
    mergeSignal(&signal, textChangeSignal(changelog));
    mergeSignal(&signal, textChangeSignal(release_notes));

    const bump: SemverBump = if (signal.breaking) .major else if (signal.additive) .minor else .patch;
    return .{
        .bump = bump,
        .api_diff = api_evidence,
        .reason = switch (bump) {
            .major => "Observed API/removal/breaking-change evidence.",
            .minor => "Observed additive feature evidence without explicit breaking-change evidence.",
            .patch => if (api_evidence == .unreadable)
                "The API diff could not be read as JSON and was ignored; no other breaking or additive evidence was provided."
            else
                "No explicit breaking or additive API evidence was provided.",
        },
    };
}

fn mergeSignal(into: *ChangeSignal, from: ChangeSignal) void {
    into.breaking = into.breaking or from.breaking;
    into.additive = into.additive or from.additive;
}

/// Reads an API diff object by its fields. Returns null when the text is not
/// valid JSON or has none of the API-diff fields.
fn structuredApiSignal(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?ChangeSignal {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const root = parsed.value.object;
    const risk = root.get("breaking_change_risk");
    const removed = root.get("removed");
    const changed = root.get("changed");
    const added = root.get("added");
    if (risk == null and removed == null and changed == null and added == null) return null;
    return .{
        .breaking = (if (risk) |value| value == .bool and value.bool else false) or reportsEntries(removed) or reportsEntries(changed),
        .additive = reportsEntries(added),
    };
}

/// True for a non-empty list, a positive count, or `true`.
fn reportsEntries(value: ?std.json.Value) bool {
    return switch (value orelse return false) {
        .array => |items| items.items.len > 0,
        .integer => |count| count > 0,
        .float => |count| count > 0,
        .bool => |flag| flag,
        else => false,
    };
}

const breaking_words = [_][]const u8{ "breaking", "incompatible", "removed", "removes", "removal" };
const additive_words = [_][]const u8{ "added", "adds", "feature", "features", "capability", "capabilities" };
const additive_phrases = [_][2][]const u8{ .{ "new", "tool" }, .{ "new", "tools" } };
/// Words that turn the statement they open into its opposite.
const negation_words = [_][]const u8{ "no", "not", "non", "without", "zero", "0", "never", "none", "nothing", "isn't", "aren't", "wasn't", "weren't", "doesn't", "don't", "didn't" };
/// A negation reaches this many words ahead ("nothing was removed", "not a
/// breaking change") and never past the end of its sentence.
const negation_reach = 3;

/// Classifies free text by whole words, skipping negated statements.
fn textChangeSignal(text: []const u8) ChangeSignal {
    var signal = ChangeSignal{};
    var words = WordIterator{ .text = text };
    var since_negation: usize = negation_reach + 1;
    var previous: []const u8 = "";
    while (words.next()) |word| {
        if (word.starts_sentence) since_negation = negation_reach + 1;
        const negated = since_negation <= negation_reach;
        if (wordIn(word.text, &negation_words)) {
            since_negation = 0;
        } else {
            if (!negated) {
                if (wordIn(word.text, &breaking_words)) signal.breaking = true;
                if (wordIn(word.text, &additive_words)) signal.additive = true;
                for (additive_phrases) |phrase| {
                    if (std.ascii.eqlIgnoreCase(previous, phrase[0]) and std.ascii.eqlIgnoreCase(word.text, phrase[1])) signal.additive = true;
                }
            }
            since_negation +|= 1;
        }
        previous = word.text;
    }
    return signal;
}

const Word = struct {
    text: []const u8,
    /// True for the first word after sentence-ending punctuation or a line break.
    starts_sentence: bool,
};

/// Splits text into words of letters, digits, and apostrophes, noting sentence starts.
const WordIterator = struct {
    text: []const u8,
    index: usize = 0,

    fn next(self: *WordIterator) ?Word {
        var starts_sentence = self.index == 0;
        while (self.index < self.text.len and !isWordByte(self.text[self.index])) : (self.index += 1) {
            switch (self.text[self.index]) {
                '.', '!', '?', ';', '\n' => starts_sentence = true,
                else => {},
            }
        }
        if (self.index >= self.text.len) return null;
        const start = self.index;
        while (self.index < self.text.len and isWordByte(self.text[self.index])) self.index += 1;
        return .{ .text = self.text[start..self.index], .starts_sentence = starts_sentence };
    }
};

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '\'';
}

fn wordIn(word: []const u8, list: []const []const u8) bool {
    for (list) |candidate| if (std.ascii.eqlIgnoreCase(word, candidate)) return true;
    return false;
}

/// Builds an owned markdown release-note draft from non-empty sections.
/// Sections whose text is nil or entirely whitespace are silently skipped.
/// Body text is capped at 1200 bytes with a trailing ellipsis on truncation.
/// `requires_review` is always true; the draft must not be published without human review.
pub fn draftReleaseNotes(allocator: std.mem.Allocator, version: ?[]const u8, inputs: []const ReleaseNoteInput) !ReleaseNotesDraft {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var sections: std.ArrayList(ReleaseNoteSection) = .empty;
    errdefer {
        for (sections.items) |*section| section.deinit(allocator);
        sections.deinit(allocator);
    }

    for (inputs) |input| {
        const body = input.text orelse continue;
        if (std.mem.trim(u8, body, " \t\r\n").len == 0) continue;
        const section_body = try shortString(allocator, body, 1200);
        errdefer allocator.free(section_body);
        try sections.append(allocator, .{
            .title = input.title,
            .body = section_body,
        });
    }

    const markdown = try releaseNotesMarkdown(allocator, version orelse "next", sections.items);
    return .{
        .version = version,
        .sections = sections,
        .markdown = markdown,
        .requires_review = true,
    };
}

/// Builds an owned evidence pack and marks it reviewable when it holds evidence.
/// `ready_for_release_review` is true only when at least one input carries
/// non-blank text; a pack of empty slots is not ready. Blank inputs are
/// recorded as not-provided but still appear in the evidence list.
pub fn buildEvidencePack(allocator: std.mem.Allocator, inputs: []const EvidencePointerInput) !EvidencePack {
    var pack = EvidencePack{};
    errdefer pack.deinit(allocator);
    for (inputs) |input| try appendEvidencePointer(allocator, &pack.evidence, input);
    pack.ready_for_release_review = providedCount(pack) > 0;
    return pack;
}

/// Number of evidence slots the caller actually filled.
pub fn providedCount(pack: EvidencePack) usize {
    var count: usize = 0;
    for (pack.evidence.items) |pointer| {
        if (pointer.provided) count += 1;
    }
    return count;
}

/// True when the caller supplied text that is not just whitespace.
fn isProvided(text: ?[]const u8) bool {
    return if (text) |value| std.mem.trim(u8, value, " \t\r\n").len > 0 else false;
}

/// Appends one evidence check, truncating supplied text for display.
fn appendEvidenceCheck(allocator: std.mem.Allocator, checks: *std.ArrayList(EvidenceCheck), input: EvidenceCheckInput) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    const observed = isProvided(input.text);
    const failing = observed and input.reports_outcome and try reportsFailure(allocator, input.text.?);
    const summary = if (input.text) |text| try shortString(allocator, text, 240) else null;
    errdefer if (summary) |text| allocator.free(text);
    try checks.append(allocator, .{
        .name = input.name,
        .observed = observed,
        .status = if (!observed) "missing" else if (failing) "failing" else "observed",
        .verify_with = input.verify_with,
        .summary = summary,
    });
}

/// Appends one evidence pointer, preserving whether text was provided.
fn appendEvidencePointer(allocator: std.mem.Allocator, evidence: *std.ArrayList(EvidencePointer), input: EvidencePointerInput) !void {
    // Append in deterministic order so completion and snapshot output remain stable.
    const summary = if (input.text) |text| try shortString(allocator, text, 400) else null;
    errdefer if (summary) |text| allocator.free(text);
    try evidence.append(allocator, .{
        .name = input.name,
        .provided = isProvided(input.text),
        .summary = summary,
    });
}

/// Returns whether any check is missing or reports a failure.
fn hasBlockingEvidence(checks: []const EvidenceCheck) bool {
    for (checks) |check| {
        if (!check.observed or std.mem.eql(u8, check.status, "failing")) return true;
    }
    return false;
}

const failure_words = [_][]const u8{ "fail", "fails", "failed", "failing", "failure", "failures", "error", "errors", "errored", "broken", "red", "panicked", "crashed" };
const failure_count_fields = [_][]const u8{ "failure_count", "failures", "failed", "failed_count", "error_count", "errors" };
const failure_states = [_][]const u8{ "fail", "failed", "failure", "failing", "error", "errored", "cancelled", "canceled", "timed_out", "blocked" };

/// True when gate evidence says the gate did not pass.
///
/// A JSON object is read by its fields (`ok`/`passed`/`success` false, a
/// positive failure or error count, a failed `status`/`conclusion`). Anything
/// else is scanned for whole failure words; a zero count or a negation next to
/// the word ("0 failed", "no errors", "failures: 0") is not a failure.
fn reportsFailure(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}!bool {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len > 0 and trimmed[0] == '{') {
        if (try structuredFailure(allocator, trimmed)) |failed| return failed;
    }
    var words = WordIterator{ .text = trimmed };
    var previous: []const u8 = "";
    var pending_failure = false;
    while (words.next()) |word| {
        // A failure word followed by a zero count ("failures: 0") is a clean report.
        if (pending_failure) {
            if (!std.mem.eql(u8, word.text, "0")) return true;
            pending_failure = false;
        }
        if (wordIn(word.text, &failure_words) and !wordIn(previous, &negation_words)) pending_failure = true;
        previous = word.text;
    }
    return pending_failure;
}

/// Reads a JSON gate report by its fields; null when the text is not a JSON object.
fn structuredFailure(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const root = parsed.value.object;
    for ([_][]const u8{ "ok", "passed", "success" }) |name| {
        if (root.get(name)) |value| if (value == .bool and !value.bool) return true;
    }
    for (failure_count_fields) |name| {
        if (reportsEntries(root.get(name))) return true;
    }
    for ([_][]const u8{ "status", "conclusion", "result" }) |name| {
        if (root.get(name)) |value| if (value == .string and wordIn(value.string, &failure_states)) return true;
    }
    return false;
}

/// Builds allocator-owned release notes markdown from release evidence.
fn releaseNotesMarkdown(allocator: std.mem.Allocator, version: []const u8, sections: []const ReleaseNoteSection) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    out.writer.print("# {s}\n\n", .{version}) catch return error.OutOfMemory;
    if (sections.len == 0) out.writer.writeAll("_No release evidence was supplied._\n") catch return error.OutOfMemory;
    for (sections) |section| {
        out.writer.print("## {s}\n\n{s}\n\n", .{ section.title, section.body }) catch return error.OutOfMemory;
    }
    return try out.toOwnedSlice();
}

/// Returns an owned trimmed string, truncating with an ellipsis past limit bytes.
fn shortString(allocator: std.mem.Allocator, input: []const u8, limit: usize) ![]u8 {
    // Keep this logic centralized so callers observe one consistent behavior path.
    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    if (trimmed.len <= limit) return allocator.dupe(u8, trimmed);
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, trimmed[0..limit]);
    try out.appendSlice(allocator, "...");
    return out.toOwnedSlice(allocator);
}

test "release short string truncation cleans partial allocations" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, truncateWithAllocator, .{});
}

/// Returns an owned trimmed string capped to a byte limit.
fn truncateWithAllocator(allocator: std.mem.Allocator) !void {
    const value = try shortString(allocator, "abcdef", 3);
    defer allocator.free(value);
    try std.testing.expectEqualStrings("abc...", value);
}
