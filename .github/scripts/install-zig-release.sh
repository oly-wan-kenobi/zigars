#!/usr/bin/env bash
# Install the Zig compiler that builds release assets (x86_64 Linux only).
#
# The archive never comes from the Actions cache, and it must match the SHA-256
# below before it is unpacked or run. The hash makes any source safe, so Zig's
# community mirrors are tried first: ziglang.org is slow and is the fallback.
# When bumping Zig, update both values from
# https://ziglang.org/download/index.json.
set -euo pipefail

ZIG_VERSION="0.17.1"
ZIG_SHA256="3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a"

platform="$(uname -s)-$(uname -m)"
if [[ "$platform" != "Linux-x86_64" ]]; then
  echo "install-zig-release: unsupported platform ${platform}" >&2
  exit 1
fi

name="zig-x86_64-linux-${ZIG_VERSION}"
workdir="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/zig-release.XXXXXX")"
archive="${workdir}/${name}.tar.xz"

# download <max-seconds> <url>: fetch the archive and check its hash.
download() {
  echo "Fetching $2"
  curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --retry 2 --retry-all-errors --connect-timeout 20 --max-time "$1" --output "$archive" "$2" || return 1
  printf '%s  %s\n' "$ZIG_SHA256" "$archive" | sha256sum --check --strict - || return 1
}

# Mirrors from https://ziglang.org/download/community-mirrors.txt
download 120 "https://pkg.hexops.org/zig/${name}.tar.xz" ||
  download 120 "https://zigmirror.hryx.net/zig/${name}.tar.xz" ||
  download 120 "https://zig.linus.dev/zig/${name}.tar.xz" ||
  download 1500 "https://ziglang.org/download/${ZIG_VERSION}/${name}.tar.xz" || {
  echo "install-zig-release: no source served Zig ${ZIG_VERSION} with the pinned SHA-256" >&2
  exit 1
}

tar -xJf "$archive" -C "$workdir"
rm -f "$archive"

actual_version="$("${workdir}/${name}/zig" version)"
if [[ "$actual_version" != "$ZIG_VERSION" ]]; then
  echo "install-zig-release: expected Zig ${ZIG_VERSION}, got ${actual_version}" >&2
  exit 1
fi

if [[ -n "${GITHUB_PATH:-}" ]]; then
  printf '%s\n' "${workdir}/${name}" >>"$GITHUB_PATH"
fi
echo "Installed Zig ${actual_version} in ${workdir}/${name}"
