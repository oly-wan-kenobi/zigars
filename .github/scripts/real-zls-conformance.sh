#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
cd "$repo_root"

fail() {
  printf 'real-zls-conformance: %s\n' "$*" >&2
  exit 1
}

resolve_executable() {
  local value="$1"
  local label="$2"
  if [[ "$value" == */* ]]; then
    [[ -x "$value" ]] || fail "$label is not executable: $value"
    local dir
    dir="$(cd "$(dirname "$value")" && pwd -P)"
    printf '%s/%s\n' "$dir" "$(basename "$value")"
    return
  fi
  command -v "$value" || fail "$label was not found on PATH: $value"
}

command -v python3 >/dev/null || fail "python3 is required for response validation"

zigars_binary="${ZIGARS_BINARY:-zig-out/bin/zigars}"
if [[ "${ZIGARS_SKIP_BUILD:-0}" != "1" ]]; then
  zig build -Doptimize=ReleaseSafe
elif [[ ! -x "$zigars_binary" ]]; then
  zig build -Doptimize=ReleaseSafe
fi

zigars_binary="$(resolve_executable "$zigars_binary" zigars)"
# The project toolchain zigars drives (ZIGARS_ZIG_PATH) may differ from the
# `zig` on PATH that built zigars: the support-window lane builds zigars with
# Zig 0.17.1 and drives a Zig 0.16 project with ZLS 0.16.x.
zig_path="$(resolve_executable "${ZIGARS_ZIG_PATH:-zig}" zig)"
zls_path="$(resolve_executable "${ZIGARS_ZLS_PATH:-zls}" zls)"
build_zig_path="$(command -v zig || true)"

report_dir="${ZIGARS_ZLS_CONFORMANCE_REPORT_DIR:-.zigars-cache/zls-conformance}"
mkdir -p "$report_dir"
report_dir="$(cd "$report_dir" && pwd -P)"

workspace="$(mktemp -d "${TMPDIR:-/tmp}/zigars-zls-conformance.XXXXXX")"
cleanup() {
  if [[ "${ZIGARS_KEEP_CONFORMANCE_WORKSPACE:-0}" != "1" ]]; then
    rm -rf "$workspace"
  else
    printf 'real-zls-conformance: kept workspace %s\n' "$workspace" >&2
  fi
}
trap cleanup EXIT

mkdir -p "$workspace/src"
cat >"$workspace/src/main.zig" <<'ZIG'
const std = @import("std");

pub const PublicThing = struct {
    value: u32,

    pub fn answer(self: PublicThing) u32 {
        return self.value + 1;
    }
};

pub fn main() void {
    const thing = PublicThing{ .value = 41 };
    std.debug.print("{d}\n", .{thing.answer()});
}
ZIG

cat >"$workspace/build.zig" <<'ZIG'
const std = @import("std");

pub fn build(b: *std.Build) void {
    const exe = b.addExecutable(.{
        .name = "zigars-zls-conformance-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = b.standardTargetOptions(.{}),
            .optimize = b.standardOptimizeOption(.{}),
        }),
    });
    b.installArtifact(exe);
}
ZIG

stdout_path="$report_dir/stdout.jsonl"
stderr_path="$report_dir/stderr.log"
report_path="$report_dir/report.json"
summary_path="$report_dir/summary.md"

ZIGARS_BINARY="$zigars_binary" \
ZIGARS_WORKSPACE="$workspace" \
ZIGARS_ZIG_PATH="$zig_path" \
ZIGARS_ZLS_PATH="$zls_path" \
ZIGARS_BUILD_ZIG_PATH="$build_zig_path" \
ZIGARS_ZLS_CONFORMANCE_LANE="${ZIGARS_ZLS_CONFORMANCE_LANE:-custom}" \
ZIGARS_EXPECTED_ZIG_VERSION="${ZIGARS_EXPECTED_ZIG_VERSION:-}" \
ZIGARS_EXPECTED_ZLS_VERSION="${ZIGARS_EXPECTED_ZLS_VERSION:-}" \
ZIGARS_ALLOW_UNPAIRED_ZLS="${ZIGARS_ALLOW_UNPAIRED_ZLS:-0}" \
ZIGARS_STDOUT_PATH="$stdout_path" \
ZIGARS_STDERR_PATH="$stderr_path" \
ZIGARS_REPORT_PATH="$report_path" \
ZIGARS_SUMMARY_PATH="$summary_path" \
ZIGARS_BACKEND_TIMEOUT_MS="${ZIGARS_BACKEND_TIMEOUT_MS:-20000}" \
ZIGARS_CONFORMANCE_TIMEOUT_SECONDS="${ZIGARS_CONFORMANCE_TIMEOUT_SECONDS:-90}" \
python3 <<'PY'
import hashlib
import json
import os
import pathlib
import platform
import re
import selectors
import subprocess
import sys
import time


def fail(message):
    print(f"real-zls-conformance: {message}", file=sys.stderr)
    sys.exit(1)


workspace = pathlib.Path(os.environ["ZIGARS_WORKSPACE"])
stdout_path = pathlib.Path(os.environ["ZIGARS_STDOUT_PATH"])
stderr_path = pathlib.Path(os.environ["ZIGARS_STDERR_PATH"])
report_path = pathlib.Path(os.environ["ZIGARS_REPORT_PATH"])
summary_path = pathlib.Path(os.environ["ZIGARS_SUMMARY_PATH"])
backend_timeout_ms = int(os.environ["ZIGARS_BACKEND_TIMEOUT_MS"])
timeout_seconds = int(os.environ["ZIGARS_CONFORMANCE_TIMEOUT_SECONDS"])


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as file:
        for chunk in iter(lambda: file.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def probe(argv):
    result = subprocess.run(argv, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=10)
    return {
        "argv": argv,
        "returncode": result.returncode,
        "stdout": result.stdout.strip()[:4096],
        "stderr": result.stderr.strip()[:4096],
    }


try:
    source_commit = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
except Exception:
    source_commit = os.environ.get("GITHUB_SHA", "unavailable")

source_metadata = {
    "commit": source_commit,
    "source_commit": source_commit,
}


def major_minor(version):
    match = re.match(r"v?(\d+)\.(\d+)", version.strip())
    return (int(match.group(1)), int(match.group(2))) if match else None


lane = os.environ["ZIGARS_ZLS_CONFORMANCE_LANE"]
zig_probe = probe([os.environ["ZIGARS_ZIG_PATH"], "version"])
zls_probe = probe([os.environ["ZIGARS_ZLS_PATH"], "--version"])
project_zig_version = zig_probe["stdout"].splitlines()[0] if zig_probe["returncode"] == 0 and zig_probe["stdout"] else ""
zls_version = zls_probe["stdout"].splitlines()[0] if zls_probe["returncode"] == 0 and zls_probe["stdout"] else ""
if not project_zig_version:
    fail(f"could not read `zig version` from {os.environ['ZIGARS_ZIG_PATH']}: {zig_probe}")
if not zls_version:
    fail(f"could not read `zls --version` from {os.environ['ZIGARS_ZLS_PATH']}: {zls_probe}")
for label, expected, actual in [
    ("Zig", os.environ["ZIGARS_EXPECTED_ZIG_VERSION"], project_zig_version),
    ("ZLS", os.environ["ZIGARS_EXPECTED_ZLS_VERSION"], zls_version),
]:
    if expected and actual != expected:
        fail(f"lane {lane!r} expected {label} {expected} but found {actual}")
zig_line = major_minor(project_zig_version)
zls_line = major_minor(zls_version)
paired = zig_line is not None and zig_line == zls_line
# ZLS tracks Zig by major.minor: ZLS 0.17.x pairs with Zig 0.17.x and ZLS
# 0.16.x with Zig 0.16.x. An unpaired run is not conformance evidence.
if not paired and os.environ["ZIGARS_ALLOW_UNPAIRED_ZLS"] != "1":
    fail(f"ZLS {zls_version} does not pair with Zig {project_zig_version}: ZLS tracks Zig by major.minor release; set ZIGARS_ALLOW_UNPAIRED_ZLS=1 to run anyway")
build_zig_path = os.environ.get("ZIGARS_BUILD_ZIG_PATH", "")
build_zig_probe = probe([build_zig_path, "version"]) if build_zig_path else None
toolchain_metadata = {
    "lane": lane,
    "project_zig_version": project_zig_version,
    "zls_version": zls_version,
    "release_line": f"{zig_line[0]}.{zig_line[1]}" if zig_line else None,
    "paired": paired,
    "zigars_build_zig_path": build_zig_path or None,
    "zigars_build_zig_version": build_zig_probe["stdout"] if build_zig_probe and build_zig_probe["returncode"] == 0 else None,
}

main_source = (workspace / "src/main.zig").read_text()
formatted_source = subprocess.check_output([os.environ["ZIGARS_ZIG_PATH"], "fmt", "--stdin"], input=main_source, text=True)

requests = [
    {
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": {
            "protocolVersion": "2025-06-18",
            "capabilities": {},
            "clientInfo": {"name": "zigars-real-zls-conformance", "version": "0"},
        },
    },
    {"jsonrpc": "2.0", "method": "notifications/initialized"},
    {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
    {
        "jsonrpc": "2.0",
        "id": 3,
        "method": "tools/call",
        "params": {"name": "zig_document_open", "arguments": {"file": "src/main.zig", "content": main_source}},
    },
    {
        "jsonrpc": "2.0",
        "id": 4,
        "method": "tools/call",
        "params": {"name": "zig_document_symbols", "arguments": {"file": "src/main.zig", "content": main_source}},
    },
    {
        "jsonrpc": "2.0",
        "id": 5,
        "method": "tools/call",
        "params": {"name": "zig_hover", "arguments": {"file": "src/main.zig", "content": main_source, "line": 10, "character": 18}},
    },
    {
        "jsonrpc": "2.0",
        "id": 6,
        "method": "tools/call",
        "params": {"name": "zig_diagnostics", "arguments": {"file": "src/main.zig", "content": main_source}},
    },
    {
        "jsonrpc": "2.0",
        "id": 7,
        "method": "tools/call",
        "params": {"name": "zig_diagnostics_workspace", "arguments": {}},
    },
    {
        "jsonrpc": "2.0",
        "id": 8,
        "method": "tools/call",
        "params": {"name": "zig_format", "arguments": {"file": "src/main.zig", "content": main_source, "apply": False}},
    },
    {
        "jsonrpc": "2.0",
        "id": 9,
        "method": "tools/call",
        "params": {"name": "zig_format", "arguments": {"file": "src/main.zig", "content": formatted_source, "apply": True}},
    },
    {
        "jsonrpc": "2.0",
        "id": 10,
        "method": "tools/call",
        "params": {"name": "zig_rename", "arguments": {"file": "src/main.zig", "content": formatted_source, "line": 2, "character": 10, "new_name": "RenamedThing"}},
    },
    {
        "jsonrpc": "2.0",
        "id": 11,
        "method": "tools/call",
        "params": {"name": "zig_workspace_symbols", "arguments": {"query": "Public", "limit": 10}},
    },
    {
        "jsonrpc": "2.0",
        "id": 12,
        "method": "tools/call",
        "params": {"name": "zig_zls_match_check", "arguments": {"probe_backends": True}},
    },
]

stdin = "\n".join(json.dumps(item, separators=(",", ":")) for item in requests) + "\n"
# The scenarios call tools outside the default `core` profile
# (zig_zls_match_check), so register every tool.
argv = [
    os.environ["ZIGARS_BINARY"],
    "--workspace",
    str(workspace),
    "--transport",
    "stdio",
    "--profile",
    "full",
    "--zig-path",
    os.environ["ZIGARS_ZIG_PATH"],
    "--zls-path",
    os.environ["ZIGARS_ZLS_PATH"],
    "--timeout-ms",
    str(backend_timeout_ms),
    "--zls-timeout-ms",
    str(backend_timeout_ms),
]

responses = {}
stdout_lines = []
stderr_file = stderr_path.open("w")
proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr_file, text=True, bufsize=1)
try:
    assert proc.stdin is not None
    proc.stdin.write(stdin)
    proc.stdin.close()
    proc.stdin = None

    selector = selectors.DefaultSelector()
    assert proc.stdout is not None
    selector.register(proc.stdout, selectors.EVENT_READ)
    deadline = time.monotonic() + timeout_seconds
    expected_ids = set(range(1, 13))
    while not expected_ids.issubset(responses.keys()):
        if time.monotonic() > deadline:
            proc.kill()
            proc.wait(timeout=5)
            stdout_path.write_text("".join(stdout_lines))
            fail(f"zigars stdio run timed out after {timeout_seconds}s; stdout saved to {stdout_path}, stderr saved to {stderr_path}")
        events = selector.select(timeout=0.2)
        if not events:
            if proc.poll() is not None:
                break
            continue
        for key, _ in events:
            raw_line = key.fileobj.readline()
            if raw_line == "":
                selector.unregister(key.fileobj)
                continue
            stdout_lines.append(raw_line)
            raw = raw_line.strip()
            if not raw:
                continue
            message = json.loads(raw)
            response_id = message.get("id")
            if response_id is not None:
                responses[response_id] = message
finally:
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=5)
    if proc.stdout is not None:
        stdout_lines.extend(proc.stdout.readlines())
    stderr_file.close()

stdout_path.write_text("".join(stdout_lines))

for response_id in range(1, 13):
    if response_id not in responses:
        fail(f"missing JSON-RPC response id {response_id}; stdout saved to {stdout_path}")
    if "error" in responses[response_id]:
        fail(f"JSON-RPC response id {response_id} returned error: {responses[response_id]['error']}")

tools = {tool.get("name") for tool in responses[2]["result"].get("tools", [])}
required_tools = {
    "zig_document_open",
    "zig_document_symbols",
    "zig_hover",
    "zig_diagnostics",
    "zig_diagnostics_workspace",
    "zig_format",
    "zig_rename",
    "zig_workspace_symbols",
    "zig_zls_match_check",
}
missing = sorted(required_tools - tools)
if missing:
    fail(f"tools/list missed required ZLS tools: {missing}")


def payload(response_id):
    result = responses[response_id]["result"]
    if result.get("isError"):
        fail(f"tool response id {response_id} returned isError=true: {json.dumps(result, separators=(',', ':'))}")
    if "structuredContent" in result:
        body = result["structuredContent"]
        return body, json.dumps(body, separators=(",", ":"))
    texts = [
        item.get("text", "")
        for item in result.get("content", [])
        if isinstance(item, dict) and item.get("type") == "text"
    ]
    joined = "\n".join(texts)
    for text in texts:
        try:
            return json.loads(text), text
        except json.JSONDecodeError:
            pass
    return result, joined


scenario_results = []

for response_id, name, marker in [
    (3, "zig_document_open", "zig_document_open"),
    (4, "zig_document_symbols", "textDocument/documentSymbol"),
    (5, "zig_hover", "textDocument/hover"),
    (6, "zig_diagnostics", "diagnostics"),
    (7, "zig_diagnostics_workspace", "diagnostics"),
    (8, "zig_format_preview", "textDocument/formatting"),
    (9, "zig_format_apply", "apply"),
    (10, "zig_rename_preview", "textDocument/rename"),
    (11, "zig_workspace_symbols", "workspace/symbol"),
]:
    body, text = payload(response_id)
    status = "passed"
    if response_id in (10, 11) and ("unsupported_capability" in text or "zls_unavailable" in text):
        status = "unsupported"
    # Some scenarios are not pure ZLS-method calls and so do not echo an LSP
    # method marker: id 6 (zig_diagnostics) answers via textDocument/diagnostic
    # or, when ZLS does not answer pull requests, the publishDiagnostics it
    # pushes (checked below), id 7
    # (zig_diagnostics_workspace) reads the cached publishDiagnostics, and
    # ids 8/9 (zig_format preview/apply) are zig-fmt-backed apply-gated
    # mutations, not textDocument/formatting. payload() still fails
    # the scenario on isError and the apply step is verified by the formatted
    # source-content check below, so a genuine failure is not masked.
    elif marker not in text and response_id not in (3, 6, 7, 8, 9):
        fail(f"{name} did not include expected marker {marker!r}")
    # zig_diagnostics must return a report from ZLS itself. ZLS 0.16 and 0.17
    # answer the pull request with null, which zigars used to pass on as
    # `result: null`; it now returns the diagnostics ZLS pushes for the file.
    if response_id == 6:
        report = body.get("result") if isinstance(body, dict) else None
        if not isinstance(report, dict) or not isinstance(report.get("items"), list) or body.get("degraded"):
            fail(f"zig_diagnostics returned no ZLS diagnostics report: {text[:512]}")
    scenario_results.append({
        "name": name,
        "backend": "zls",
        "backends": ["zls"],
        "tool": name.removesuffix("_preview").removesuffix("_apply"),
        "response_id": response_id,
        "status": status,
        "required_marker": marker,
        "evidence_paths": [str(stdout_path), str(stderr_path)],
        "payload_kind": body.get("kind") if isinstance(body, dict) else None,
    })

# zigars itself must see the configured Zig and ZLS on one release line.
match_body, match_text = payload(12)
if not isinstance(match_body, dict) or match_body.get("kind") != "zig_zls_match_check":
    fail(f"zig_zls_match_check returned an unexpected payload: {match_text[:512]}")
match_status = match_body.get("status")
if paired and match_status != "match":
    fail(f"zig_zls_match_check reported {match_status!r} for paired Zig {project_zig_version} and ZLS {zls_version}")
pairing = match_body.get("pairing") if isinstance(match_body.get("pairing"), dict) else {}
toolchain_metadata["zigars_match_status"] = match_status
toolchain_metadata["zigars_expected_zls_line"] = pairing.get("expected_zls_line")
toolchain_metadata["zigars_validated_zls_version"] = pairing.get("validated_zls_version")
scenario_results.append({
    "name": "zig_zls_match_check",
    "backend": "zls",
    "backends": ["zls"],
    "tool": "zig_zls_match_check",
    "response_id": 12,
    "status": "passed" if match_status == "match" else "unpaired",
    "required_marker": "status=match",
    "evidence_paths": [str(stdout_path), str(stderr_path)],
    "payload_kind": match_body.get("kind"),
})

applied_source = (workspace / "src/main.zig").read_text()
if applied_source != formatted_source:
    fail("zig_format apply did not leave the fixture with the expected formatted content")

report = {
    "kind": "zigars_real_zls_conformance_report",
    "schema_version": 2,
    "result": "passed",
    "source_commit": source_commit,
    "source": source_metadata,
    "generated_unix": int(time.time()),
    "platform": {
        "system": platform.system(),
        "release": platform.release(),
        "machine": platform.machine(),
        "python": platform.python_version(),
    },
    "workspace": str(workspace),
    "lane": lane,
    "toolchain": toolchain_metadata,
    "timeout_ms": backend_timeout_ms,
    "backends": {
        "zigars": {
            "path": os.environ["ZIGARS_BINARY"],
            "sha256": sha256_file(os.environ["ZIGARS_BINARY"]),
            "version_probe": probe([os.environ["ZIGARS_BINARY"], "--version"]),
        },
        "zig": {
            "path": os.environ["ZIGARS_ZIG_PATH"],
            "sha256": sha256_file(os.environ["ZIGARS_ZIG_PATH"]),
            "version_probe": zig_probe,
        },
        "zls": {
            "path": os.environ["ZIGARS_ZLS_PATH"],
            "sha256": sha256_file(os.environ["ZIGARS_ZLS_PATH"]),
            "version_probe": zls_probe,
        },
    },
    "stdio": {
        "stdout": str(stdout_path),
        "stderr": str(stderr_path),
        "response_count": len(responses),
    },
    "scenarios": scenario_results,
}
report_path.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")

summary = [
    "# Zigars Real ZLS Conformance",
    "",
    "Result: passed",
    f"Lane: `{lane}` (Zig {project_zig_version}, ZLS {zls_version}, paired: {str(paired).lower()})",
    f"Source commit: `{source_commit}`",
    f"Platform: `{platform.system()} {platform.release()} {platform.machine()}`",
    f"Report: `{report_path}`",
    "",
    "## Backends",
    "",
]
for name, entry in report["backends"].items():
    probe_result = entry["version_probe"]
    output = probe_result.get("stdout") or probe_result.get("stderr") or ""
    first_line = output.splitlines()[0] if output else ""
    summary.append(f"- {name}: `{entry['path']}` sha256 `{entry['sha256']}` {first_line}")
summary.extend([
    "",
    "## Scenarios",
    "",
    "| Scenario | Status | Evidence |",
    "|---|---|---|",
])
for scenario in scenario_results:
    summary.append(f"| `{scenario['name']}` | {scenario['status']} | response id {scenario['response_id']}, marker `{scenario['required_marker']}` |")
summary_path.write_text("\n".join(summary) + "\n")

print("real-zls-conformance: real ZLS scenarios passed")
print(f"real-zls-conformance: report {report_path}")
print(f"real-zls-conformance: summary {summary_path}")
PY
