#!/usr/bin/env bash
set -euo pipefail

die() {
  printf 'setup-real-backends: error: %s\n' "$*" >&2
  exit 1
}

note() {
  printf 'setup-real-backends: %s\n' "$*" >&2
}

usage() {
  cat <<'EOF'
Usage: bash .github/scripts/setup-real-backends.sh [--zls-only]

Provision repo-pinned optional release-validation backends into:
  .zigars-cache/real-backends/bin

Pinned ZLS releases (downloaded release assets, verified by SHA-256):
  zls-0.17.0  pairs with Zig 0.17.x (ZLS 0.17.0 requires Zig >= 0.17.0);
              also installed as bin/zls, the default release-validation ZLS
  zls-0.16.1  pairs with Zig 0.16.x (the support window for 0.16 projects)

Options:
  --zls-only  Provision only the pinned ZLS releases; needs no Zig toolchain.

Environment:
  ZIGARS_REAL_BACKENDS_DIR  Override the cache/output directory.
  ZIGARS_BACKEND_ZIG_PATH   Zig executable used for backend source builds; must be
                            0.16.0 (the pinned zflame source has not moved to Zig
                            0.17). Not used with --zls-only.
                            Defaults to ZIGARS_ZIG_PATH, then zig on PATH.
  ZIGARS_ZIG_PATH           Fallback for ZIGARS_BACKEND_ZIG_PATH.
EOF
}

zls_only=0
case "${1:-}" in
  -h | --help)
    usage
    exit 0
    ;;
  --zls-only)
    zls_only=1
    shift
    ;;
esac
if [[ $# -ne 0 ]]; then
  usage >&2
  die "unexpected arguments: $*"
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
manifest_path="$repo_root/tools/release/real_backend_pins.json"
patch_path="$repo_root/tools/release/backend-patches/zflame-pin-zbench-archive.patch"
cache_root="${ZIGARS_REAL_BACKENDS_DIR:-$repo_root/.zigars-cache/real-backends}"
bin_dir="$cache_root/bin"
downloads_dir="$cache_root/downloads"
extract_dir="$cache_root/extract"
src_dir="$cache_root/src/zflame-4bb890d891390519bf3eec0ce1d08b8175a175ab"
zig_global_cache="$cache_root/zig-global-cache"

required_zig_version="0.16.0"
zwanzig_version="0.11.0"
zwanzig_tag="v0.11.0"
zflame_repo="https://github.com/hendriknielaender/zflame"
zflame_tag="v0.0.2"
zflame_commit="4bb890d891390519bf3eec0ce1d08b8175a175ab"
zflame_patch_sha256="3fc443cb37bac5e8689d5df78a4e5b8780497f05389bba2740399bc0919cadb6"
zls_repo="https://github.com/zigtools/zls"
# ZLS tracks Zig by major.minor: 0.17.x pairs with Zig 0.17.x, 0.16.x with Zig 0.16.x.
zls_current_version="0.17.0"
zls_current_commit="542462c4ddf045493fa9ca028ee6bc3f38b2754a"
zls_window_version="0.16.1"
zls_window_commit="5c1823267369bb358bdad8c5b9a3249e131ab494"

need_command() {
  command -v "$1" >/dev/null 2>&1 || die "missing required command '$1'"
}

sha256_file() {
  local path="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$path" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$path" | awk '{print $1}'
  else
    die "missing sha256sum or shasum for checksum verification"
  fi
}

verify_sha256() {
  local path="$1"
  local expected="$2"
  local label="$3"
  local actual
  actual="$(sha256_file "$path")"
  [[ "$actual" == "$expected" ]] || die "$label checksum mismatch: expected $expected, got $actual"
}

download_file() {
  local url="$1"
  local output="$2"
  local expected_sha="$3"
  local label="$4"
  if [[ -f "$output" ]]; then
    if [[ "$(sha256_file "$output")" == "$expected_sha" ]]; then
      note "using cached $label"
      return
    fi
    note "discarding cached $label with mismatched checksum"
    rm -f "$output"
  fi
  note "downloading $label"
  curl --fail --location --show-error --retry 3 --output "$output" "$url"
  verify_sha256 "$output" "$expected_sha" "$label"
}

detect_platform() {
  local os
  local arch
  os="$(uname -s)"
  arch="$(uname -m)"
  case "$os:$arch" in
    Darwin:arm64) printf 'macos-aarch64' ;;
    Darwin:x86_64) printf 'macos-x86_64' ;;
    Linux:x86_64 | Linux:amd64) printf 'linux-x86_64' ;;
    Linux:aarch64 | Linux:arm64) printf 'linux-aarch64' ;;
    *)
      die "unsupported platform $os/$arch; pinned ZLS releases cover linux-x86_64, linux-aarch64, macos-x86_64, and macos-aarch64, and pinned zwanzig $zwanzig_tag covers macos-aarch64 and linux-x86_64"
      ;;
  esac
}

zls_asset_name() {
  case "$1" in
    linux-x86_64) printf 'zls-x86_64-linux.tar.xz' ;;
    linux-aarch64) printf 'zls-aarch64-linux.tar.xz' ;;
    macos-x86_64) printf 'zls-x86_64-macos.tar.xz' ;;
    macos-aarch64) printf 'zls-aarch64-macos.tar.xz' ;;
    *) die "no pinned ZLS release asset for $1" ;;
  esac
}

# SHA-256 of each pinned ZLS release asset, recorded from the GitHub release
# downloads; keep in sync with tools/release/real_backend_pins.json.
zls_asset_sha256() {
  case "$1:$2" in
    0.17.0:linux-x86_64) printf 'dfa4514e1868803fdf2ae56832c88b9d400094d70ea6bb136b57bcc91af10258' ;;
    0.17.0:linux-aarch64) printf '0d314f3cab30da770328e1b8c84ab89bb308e56dbc26a85ac82429ff02b44873' ;;
    0.17.0:macos-x86_64) printf '0801481ebf0027620db6729968c069401c7b80f376d35f9f91f480d72c393523' ;;
    0.17.0:macos-aarch64) printf '2e451358b4f7e2d4b1fccb65db177dbb321c5a98e95f67e09aa72d6ecfb39d20' ;;
    0.16.1:linux-x86_64) printf '7f3f993d61134b7db0d2f26f5e4a9e20d20c96521bae11d667ff78bbca97e357' ;;
    0.16.1:linux-aarch64) printf '6d2f2de1dd4c62b6f8ab2272aebdf701032a4789204a050f099543cfd152057a' ;;
    0.16.1:macos-x86_64) printf '996bd864095208728096ec5b879fffb7ec5c125df70793cfb151e2838cac8abb' ;;
    0.16.1:macos-aarch64) printf '777df2d16f5ca9d9d77ee2f10db47e90b474039f008bf735c0066cc70c498d91' ;;
    *) die "no pinned ZLS $1 release asset checksum for $2" ;;
  esac
}

install_zls() {
  local version="$1"
  local commit="$2"
  local platform="$3"
  local asset
  local asset_sha
  asset="$(zls_asset_name "$platform")"
  asset_sha="$(zls_asset_sha256 "$version" "$platform")"

  local archive_path="$downloads_dir/zls-$version-$asset"
  local work_dir="$extract_dir/zls-$version"
  download_file "$zls_repo/releases/download/$version/$asset" "$archive_path" "$asset_sha" "ZLS $version $asset (tag $version, commit $commit)"
  rm -rf "$work_dir"
  mkdir -p "$work_dir"
  tar -xJf "$archive_path" -C "$work_dir"
  [[ -f "$work_dir/zls" ]] || die "zls binary was not found in ZLS $version $asset"
  cp "$work_dir/zls" "$bin_dir/zls-$version"
  chmod 0755 "$bin_dir/zls-$version"

  local reported
  reported="$("$bin_dir/zls-$version" --version 2>/dev/null || true)"
  [[ "$reported" == "$version" ]] || die "ZLS $version probe reported '${reported:-<no output>}'"
}

resolve_zig() {
  local configured="${ZIGARS_BACKEND_ZIG_PATH:-${ZIGARS_ZIG_PATH:-zig}}"
  local resolved
  resolved="$(command -v "$configured" 2>/dev/null || true)"
  [[ -n "$resolved" ]] || die "could not resolve Zig executable '$configured'"
  local actual
  actual="$("$resolved" version 2>/dev/null || true)"
  [[ "$actual" == "$required_zig_version" ]] || die "Zig $required_zig_version is required for source builds; '$resolved version' returned '${actual:-<no output>}'"
  printf '%s' "$resolved"
}

install_zwanzig() {
  local platform="$1"
  local archive_name
  local archive_url
  local archive_sha
  case "$platform" in
    macos-aarch64)
      archive_name="zwanzig-v$zwanzig_version-macos-aarch64.tar.gz"
      archive_url="https://github.com/forketyfork/zwanzig/releases/download/$zwanzig_tag/$archive_name"
      archive_sha="8b42de9c4f8ff1ea6323b34944fe2437ab473ab9de2f3b7742b960deafa1813a"
      ;;
    linux-x86_64)
      archive_name="zwanzig-v$zwanzig_version-linux-x86_64.tar.gz"
      archive_url="https://github.com/forketyfork/zwanzig/releases/download/$zwanzig_tag/$archive_name"
      archive_sha="b8f05be32f968a45b4643d8c5a1c20a5dcb3bc28859a19162ec898f9ba9e681c"
      ;;
    *)
      die "no pinned zwanzig release asset for $platform"
      ;;
  esac

  local archive_path="$downloads_dir/$archive_name"
  local work_dir="$extract_dir/zwanzig"
  download_file "$archive_url" "$archive_path" "$archive_sha" "$archive_name"
  rm -rf "$work_dir"
  mkdir -p "$work_dir"
  tar -xzf "$archive_path" -C "$work_dir"

  local candidate="$work_dir/zwanzig"
  if [[ ! -f "$candidate" ]]; then
    candidate="$(find "$work_dir" -type f -name zwanzig -print -quit)"
  fi
  [[ -n "$candidate" && -f "$candidate" ]] || die "zwanzig binary was not found in $archive_name"
  cp "$candidate" "$bin_dir/zwanzig"
  chmod 0755 "$bin_dir/zwanzig"
  "$bin_dir/zwanzig" --version >/dev/null || "$bin_dir/zwanzig" --help >/dev/null || die "zwanzig probe failed after install"
}

build_zflame_suite() {
  local zig_path="$1"
  verify_sha256 "$patch_path" "$zflame_patch_sha256" "zflame patch"

  rm -rf "$src_dir"
  note "cloning zflame $zflame_tag"
  git clone --depth 1 --branch "$zflame_tag" "$zflame_repo" "$src_dir" || die "failed to clone zflame $zflame_tag"

  local actual_commit
  actual_commit="$(git -C "$src_dir" rev-parse HEAD)"
  [[ "$actual_commit" == "$zflame_commit" ]] || die "zflame tag $zflame_tag resolved to $actual_commit, expected $zflame_commit"

  git -C "$src_dir" apply --check "$patch_path" || die "zflame patch no longer applies cleanly to $zflame_commit"
  git -C "$src_dir" apply "$patch_path"

  note "building zflame and diff-folded with Zig $required_zig_version"
  (
    cd "$src_dir"
    "$zig_path" build \
      --cache-dir "$src_dir/.zig-cache" \
      --global-cache-dir "$zig_global_cache" \
      -Doptimize=ReleaseSafe \
      --summary all
  )

  [[ -x "$src_dir/zig-out/bin/zflame" ]] || die "zflame build did not produce zig-out/bin/zflame"
  [[ -x "$src_dir/zig-out/bin/diff-folded" ]] || die "zflame build did not produce zig-out/bin/diff-folded"
  cp "$src_dir/zig-out/bin/zflame" "$bin_dir/zflame"
  cp "$src_dir/zig-out/bin/diff-folded" "$bin_dir/diff-folded"
  chmod 0755 "$bin_dir/zflame" "$bin_dir/diff-folded"
  "$bin_dir/zflame" --help >/dev/null || die "zflame probe failed after build"
  "$bin_dir/diff-folded" --help >/dev/null || die "diff-folded probe failed after build"
}

write_outputs() {
  cp "$manifest_path" "$cache_root/real_backend_pins.json"
  local binaries=("zls" "zls-$zls_current_version" "zls-$zls_window_version")
  if [[ "$zls_only" != "1" ]]; then
    binaries+=("zwanzig" "zflame" "diff-folded")
  fi
  {
    printf 'export ZIGARS_ZLS_PATH=%q\n' "$bin_dir/zls"
    printf 'export ZIGARS_ZLS_SUPPORT_WINDOW_PATH=%q\n' "$bin_dir/zls-$zls_window_version"
    if [[ "$zls_only" != "1" ]]; then
      printf 'export ZIGARS_ZWANZIG_PATH=%q\n' "$bin_dir/zwanzig"
      printf 'export ZIGARS_ZFLAME_PATH=%q\n' "$bin_dir/zflame"
      printf 'export ZIGARS_DIFF_FOLDED_PATH=%q\n' "$bin_dir/diff-folded"
    fi
  } >"$cache_root/env.sh"
  {
    local name
    for name in "${binaries[@]}"; do
      printf '%s  %s\n' "$(sha256_file "$bin_dir/$name")" "$bin_dir/$name"
    done
    printf '%s  %s\n' "$(sha256_file "$cache_root/real_backend_pins.json")" "$cache_root/real_backend_pins.json"
  } >"$cache_root/checksums.sha256"
}

main() {
  need_command awk
  need_command curl
  need_command tar
  [[ -f "$manifest_path" ]] || die "missing pin manifest $manifest_path"
  if [[ "$zls_only" != "1" ]]; then
    need_command find
    need_command git
    [[ -f "$patch_path" ]] || die "missing zflame patch $patch_path"
  fi

  mkdir -p "$bin_dir" "$downloads_dir" "$extract_dir"

  local platform
  platform="$(detect_platform)"
  local zig_path=""
  if [[ "$zls_only" != "1" ]]; then
    mkdir -p "$zig_global_cache" "$(dirname "$src_dir")"
    zig_path="$(resolve_zig)"
  fi

  note "platform $platform"
  install_zls "$zls_current_version" "$zls_current_commit" "$platform"
  install_zls "$zls_window_version" "$zls_window_commit" "$platform"
  cp "$bin_dir/zls-$zls_current_version" "$bin_dir/zls"
  chmod 0755 "$bin_dir/zls"
  if [[ "$zls_only" != "1" ]]; then
    install_zwanzig "$platform"
    build_zflame_suite "$zig_path"
  fi
  write_outputs

  note "provisioned real backends under $bin_dir"
  note "source $cache_root/env.sh before release-readiness to use these paths"
  printf 'ZIGARS_ZLS_PATH=%s\n' "$bin_dir/zls"
  printf 'ZIGARS_ZLS_SUPPORT_WINDOW_PATH=%s\n' "$bin_dir/zls-$zls_window_version"
  if [[ "$zls_only" != "1" ]]; then
    printf 'ZIGARS_ZWANZIG_PATH=%s\n' "$bin_dir/zwanzig"
    printf 'ZIGARS_ZFLAME_PATH=%s\n' "$bin_dir/zflame"
    printf 'ZIGARS_DIFF_FOLDED_PATH=%s\n' "$bin_dir/diff-folded"
  fi
}

main "$@"
