#!/usr/bin/env bash
# Tributiza zero-clone installer for Linux VMs and production VPS.
#
# Installs only deployment artifacts into /opt/tributiza (no Python source code
# or git clone), verifies SHA-256 checksums, logs into ghcr.io when pulling
# private images, exposes `tributiza-ops` globally, and runs setup.sh.
#
# Usage:
#   bash install.sh
#   # or non-interactive:
#   export GH_TOKEN="<pat>"
#   ./install.sh --version v1.0.0 --domain api.yourdomain.com --install-docker --non-interactive
set -euo pipefail

REPO="JDPA-Software-Solutions/tributiza"
GITHUB_USER="${GITHUB_USER:-x-access-token}"
INSTALL_DIR="/opt/tributiza"
SYMLINK_PATH="/usr/local/bin/tributiza-ops"
VERSION=""
DOMAIN=""
PUBLIC_URL=""
HTTP_PORT="80"
HTTP_PORT_SET=0
HTTPS_PORT="443"
HTTPS_PORT_SET=0
BUNDLE_PATH=""
CHECKSUMS_PATH=""
INSTALL_DOCKER=0
CREATE_SYMLINK=1
PULL_IMAGE=1
RUN_VERIFY=1
NON_INTERACTIVE=0
WORK_DIR=""

cleanup() {
  if [[ -n "$WORK_DIR" ]]; then
    rm -rf -- "$WORK_DIR"
  fi
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Tributiza zero-clone installer (GHCR image + /opt/tributiza)

Usage:
  bash install.sh                                       # Interactive mode
  export GH_TOKEN="<pat>"
  ./install.sh --version <vX.Y.Z> --domain <host> --non-interactive [options]

Options:
  --version <tag>        Release tag to install (e.g. v1.0.0). Defaults to latest release.
  --domain <host>        Public DNS host (e.g. api.yourdomain.com), 'localhost', or ':80'.
  --public-url <url>     Explicit API_PUBLIC_URL (required with --domain :80).
  --http-port <port>     Host HTTP port for Caddy (default: 80).
  --https-port <port>    Host HTTPS port for Caddy (default: 443).
  --install-dir <dir>    Target deployment directory (default: /opt/tributiza).
  --repo <owner/name>    GitHub repository (default: JDPA-Software-Solutions/tributiza).
  --github-user <user>   GitHub username for ghcr.io login (default: x-access-token).
  --bundle <tar.gz>      Install from a local deployment tarball (offline/VM testing).
  --checksums <file>     Optional SHA256SUMS.txt to verify --bundle against.
  --install-docker       Install Docker Engine + Compose v2 on Ubuntu/Debian.
  --non-interactive      Disable interactive prompts (fail fast on missing inputs).
  --no-symlink           Do not create /usr/local/bin/tributiza-ops.
  --no-pull              Skip `docker compose pull` (for local preloaded images).
  --skip-verify          Skip post-startup HTTPS/API health verification.
  -h, --help             Show this help message.

Authentication (private repository):
  In interactive mode, install.sh prompts for your token with hidden input.
  For scripted runs, export GH_TOKEN in the environment (never pass tokens as CLI flags):
    export GH_TOKEN="<github-pat-with-read:packages-and-repo-read>"
EOF
}

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '[install] %s\n' "$*"
}

validate_version() {
  local value="$1"
  local label="${2:---version}"
  local ver_re='^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$'
  [[ "$value" =~ $ver_re ]] || die "${label} must look like v1.0.0 (got: ${value})"
}

validate_repo() {
  local value="$1"
  [[ "$value" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || die "--repo must be owner/name (got: ${value})"
}

validate_github_user() {
  local value="$1"
  [[ "$value" =~ ^[A-Za-z0-9-]+$ ]] || die "--github-user contains invalid characters"
}

sha256_file() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  else
    die "Neither sha256sum nor shasum is installed"
  fi
}

verify_checksum() {
  local tarball="$1"
  local checksums="$2"
  local expected_name expected actual
  expected_name="$(basename -- "$tarball")"
  expected="$(awk -v name="$expected_name" '$2 == name || $2 == "*" name {print $1; exit}' "$checksums")"
  [[ -n "$expected" ]] || die "Checksum entry for ${expected_name} not found in ${checksums}"
  [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]] || die "Invalid SHA-256 format in ${checksums}"
  actual="$(sha256_file "$tarball")"
  local actual_lc expected_lc
  actual_lc="$(printf '%s' "$actual" | tr '[:upper:]' '[:lower:]')"
  expected_lc="$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')"
  if [[ "$actual_lc" != "$expected_lc" ]]; then
    die "SHA-256 mismatch for ${expected_name} (expected ${expected}, got ${actual})"
  fi
  info "SHA-256 verified for ${expected_name}."
}

validate_tarball_entries() {
  local tarball="$1"
  local line entry norm

  # Reject symlinks, hardlinks, devices, FIFOs — only regular files ('-') and directories ('d').
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    case "${line:0:1}" in
      -|d) ;;
      *) die "Refusing to extract non-regular tar entry: ${line}" ;;
    esac
  done < <(tar -tvzf "$tarball")

  while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
    if [[ "$entry" == /* ]] || [[ "$entry" == ".." ]] || [[ "$entry" == ../* ]] || [[ "$entry" == */../* ]] || [[ "$entry" == */.. ]]; then
      die "Refusing to extract unsafe tar entry: ${entry}"
    fi
    norm="${entry#./}"
    if [[ "$norm" == ".env" || "$norm" == */.env ]]; then
      die "Refusing to extract tarball containing .env file: ${entry}"
    fi
  done < <(tar -tzf "$tarball")
}

is_interactive() {
  (( NON_INTERACTIVE == 0 )) && [[ -t 0 && -t 1 && -t 2 ]]
}

trim_whitespace() {
  local val="$1"
  val="${val#"${val%%[![:space:]]*}"}"
  val="${val%"${val##*[![:space:]]}"}"
  printf '%s' "$val"
}

validate_gh_token() {
  local token="${1:-}"
  [[ -n "$token" ]] || return 0
  if [[ "$token" == *$'\n'* ]] || [[ "$token" == *$'\r'* ]] || [[ "$token" =~ [[:cntrl:][:space:]] ]]; then
    die "GH_TOKEN must not contain whitespace or control characters"
  fi
}

github_api_get() {
  local url="$1"
  local accept="$2"
  local out_file="$3"
  local api_re='^https://api\.github\.com/'
  [[ "$url" =~ $api_re ]] || die "Refusing to send GitHub credentials to unexpected URL: ${url}"
  validate_gh_token "${GH_TOKEN:-}"
  local headers
  headers="$(printf 'Accept: %s\nUser-Agent: tributiza-installer\n' "$accept")"
  if [[ -n "${GH_TOKEN:-}" ]]; then
    headers="$(printf '%s\nAuthorization: Bearer %s\n' "$headers" "$GH_TOKEN")"
  fi
  printf '%s\n' "$headers" | curl --proto '=https' --tlsv1.2 -fsSL -H @- -o "$out_file" "$url"
}

extract_tag_from_release_json() {
  local file="$1"
  [[ -s "$file" ]] || return 1
  if command -v python3 >/dev/null 2>&1; then
    python3 -c '
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        data = json.load(fh)
except (ValueError, OSError):
    sys.exit(1)

def pick_tag(obj):
    if isinstance(obj, dict) and not obj.get("draft", False):
        tag = obj.get("tag_name")
        if isinstance(tag, str) and tag:
            return tag
    return ""

if isinstance(data, dict):
    tag = pick_tag(data)
    if tag:
        print(tag)
elif isinstance(data, list):
    for rel in data:
        tag = pick_tag(rel)
        if tag:
            print(tag)
            break
' "$file"
  elif command -v jq >/dev/null 2>&1; then
    jq -r '
      if type == "object" then
        (if .draft != true and (.tag_name | type == "string") and (.tag_name | length > 0) then .tag_name else "" end)
      elif type == "array" then
        ([.[] | select(type == "object" and .draft != true and (.tag_name | type == "string") and (.tag_name | length > 0))][0].tag_name // "")
      else
        ""
      end
    ' "$file"
  else
    die "python3 or jq is required to parse GitHub Release metadata"
  fi
}

resolve_latest_version() {
  local work_dir="$1"
  command -v curl >/dev/null 2>&1 || die "curl is required to resolve the latest release"
  local latest_json="${work_dir}/latest.json"
  local resolved=""

  info "Detecting latest release for ${REPO}..."
  if github_api_get "https://api.github.com/repos/${REPO}/releases/latest" "application/vnd.github+json" "$latest_json" 2>/dev/null; then
    resolved="$(extract_tag_from_release_json "$latest_json" 2>/dev/null || true)"
  fi

  # Fall back to newest non-draft release (including prereleases such as v0.1.0-rc.2).
  if [[ -z "$resolved" ]]; then
    github_api_get "https://api.github.com/repos/${REPO}/releases?per_page=30" "application/vnd.github+json" "$latest_json" \
      || die "Failed to query releases for ${REPO} (verify GH_TOKEN has read access to the private repository)"
    resolved="$(extract_tag_from_release_json "$latest_json")" \
      || die "Failed to parse GitHub Release metadata for ${REPO}"
  fi

  [[ -n "$resolved" ]] || die "No published releases found in ${REPO}"
  validate_version "$resolved" "Resolved release tag"
  VERSION="$resolved"
  info "Resolved latest release: ${VERSION}"
}

is_debian_like_linux() {
  [[ "$(uname -s)" == "Linux" && -r /etc/os-release ]] || return 1
  local os_id="" os_like=""
  os_id="$(awk -F= '$1 == "ID" {gsub(/"/, "", $2); print $2; exit}' /etc/os-release)"
  os_like="$(awk -F= '$1 == "ID_LIKE" {gsub(/"/, "", $2); print $2; exit}' /etc/os-release)"
  [[ "$os_id" == "ubuntu" || "$os_id" == "debian" || "$os_like" == *debian* || "$os_like" == *ubuntu* ]]
}

prompt_missing_inputs() {
  is_interactive || return 0

  if [[ ( -z "$BUNDLE_PATH" || "$PULL_IMAGE" -eq 1 ) && -z "${GH_TOKEN:-}" ]]; then
    local entered_token=""
    read -r -s -p "GitHub access token (input hidden): " entered_token || { printf '\n' >&2; die "Installation aborted"; }
    printf '\n' >&2
    GH_TOKEN="$(trim_whitespace "$entered_token")"
    validate_gh_token "$GH_TOKEN"
    if [[ -z "$GH_TOKEN" ]]; then
      info "No token entered; continuing without GitHub authentication."
    fi
  fi

  if [[ -z "$DOMAIN" && ! -f "${INSTALL_DIR%/}/.env" ]]; then
    local entered_domain=""
    read -r -p "API domain (e.g. api.yourdomain.com, Enter for localhost): " entered_domain || { printf '\n' >&2; die "Installation aborted"; }
    entered_domain="$(trim_whitespace "$entered_domain")"
    DOMAIN="${entered_domain:-localhost}"
  fi

  if [[ "$DOMAIN" == ":80" && -z "$PUBLIC_URL" && ! -f "${INSTALL_DIR%/}/.env" ]]; then
    local entered_url=""
    read -r -p "Public HTTPS URL (e.g. https://xxx.trycloudflare.com): " entered_url || { printf '\n' >&2; die "Installation aborted"; }
    PUBLIC_URL="$(trim_whitespace "$entered_url")"
  fi

  if ! command -v docker >/dev/null 2>&1 && (( INSTALL_DOCKER == 0 )) && is_debian_like_linux; then
    local docker_ans=""
    read -r -p "Docker is not installed. Install Docker Engine now? [Y/n]: " docker_ans || { printf '\n' >&2; die "Installation aborted"; }
    docker_ans="$(printf '%s' "$(trim_whitespace "$docker_ans")" | tr '[:upper:]' '[:lower:]')"
    if [[ -z "$docker_ans" || "$docker_ans" == "y" || "$docker_ans" == "yes" || "$docker_ans" == "s" || "$docker_ans" == "si" || "$docker_ans" == "sí" || "$docker_ans" == "sÍ" ]]; then
      INSTALL_DOCKER=1
    fi
  fi
}

download_release_assets() {
  local work_dir="$1"
  command -v curl >/dev/null 2>&1 || die "curl is required to download release assets"

  local release_json="${work_dir}/release.json"
  local release_url="https://api.github.com/repos/${REPO}/releases/tags/${VERSION}"
  info "Fetching release metadata for ${REPO}@${VERSION}..."
  github_api_get "$release_url" "application/vnd.github+json" "$release_json" \
    || die "Failed to fetch release ${VERSION} from ${REPO} (for private repos, export GH_TOKEN with contents:read)"

  local bundle_name="tributiza-deploy-${VERSION}.tar.gz"
  local bundle_asset_url sums_asset_url

  if command -v python3 >/dev/null 2>&1; then
    bundle_asset_url="$(python3 -c '
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
for asset in data.get("assets", []):
    if asset.get("name") == sys.argv[2]:
        print(asset.get("url", ""))
        break
' "$release_json" "$bundle_name")"
    sums_asset_url="$(python3 -c '
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
for asset in data.get("assets", []):
    if asset.get("name") == "SHA256SUMS.txt":
        print(asset.get("url", ""))
        break
' "$release_json")"
  elif command -v jq >/dev/null 2>&1; then
    bundle_asset_url="$(jq -r --arg n "$bundle_name" '.assets[] | select(.name == $n) | .url' "$release_json" | head -n 1)"
    sums_asset_url="$(jq -r '.assets[] | select(.name == "SHA256SUMS.txt") | .url' "$release_json" | head -n 1)"
  else
    die "python3 or jq is required to parse GitHub Release metadata"
  fi

  [[ -n "$bundle_asset_url" ]] || die "Release asset ${bundle_name} not found in ${REPO}@${VERSION}"
  [[ -n "$sums_asset_url" ]] || die "Release asset SHA256SUMS.txt not found in ${REPO}@${VERSION}"

  BUNDLE_PATH="${work_dir}/${bundle_name}"
  CHECKSUMS_PATH="${work_dir}/SHA256SUMS.txt"

  info "Downloading ${bundle_name} and SHA256SUMS.txt..."
  github_api_get "$bundle_asset_url" "application/octet-stream" "$BUNDLE_PATH"
  github_api_get "$sums_asset_url" "application/octet-stream" "$CHECKSUMS_PATH"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --version)
        [[ $# -ge 2 ]] || die "--version requires a value"
        VERSION="$2"
        shift 2
        ;;
      --domain)
        [[ $# -ge 2 ]] || die "--domain requires a value"
        DOMAIN="$2"
        shift 2
        ;;
      --public-url)
        [[ $# -ge 2 ]] || die "--public-url requires a value"
        PUBLIC_URL="$2"
        shift 2
        ;;
      --http-port)
        [[ $# -ge 2 ]] || die "--http-port requires a value"
        HTTP_PORT="$2"
        HTTP_PORT_SET=1
        shift 2
        ;;
      --https-port)
        [[ $# -ge 2 ]] || die "--https-port requires a value"
        HTTPS_PORT="$2"
        HTTPS_PORT_SET=1
        shift 2
        ;;
      --install-dir)
        [[ $# -ge 2 ]] || die "--install-dir requires a value"
        INSTALL_DIR="$2"
        shift 2
        ;;
      --repo)
        [[ $# -ge 2 ]] || die "--repo requires a value"
        REPO="$2"
        shift 2
        ;;
      --github-user)
        [[ $# -ge 2 ]] || die "--github-user requires a value"
        GITHUB_USER="$2"
        shift 2
        ;;
      --bundle)
        [[ $# -ge 2 ]] || die "--bundle requires a value"
        BUNDLE_PATH="$2"
        shift 2
        ;;
      --checksums)
        [[ $# -ge 2 ]] || die "--checksums requires a value"
        CHECKSUMS_PATH="$2"
        shift 2
        ;;
      --install-docker)
        INSTALL_DOCKER=1
        shift
        ;;
      --non-interactive)
        NON_INTERACTIVE=1
        shift
        ;;
      --no-symlink)
        CREATE_SYMLINK=0
        shift
        ;;
      --no-pull)
        PULL_IMAGE=0
        shift
        ;;
      --skip-verify)
        RUN_VERIFY=0
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown option: $1 (use --help for usage)"
        ;;
    esac
  done
}

prepare_install_dir() {
  local dir="$1"
  if mkdir -p -- "$dir" 2>/dev/null && [[ -w "$dir" ]]; then
    return 0
  fi
  if [[ "$(id -u)" -ne 0 ]] && command -v sudo >/dev/null 2>&1; then
    local current_user current_group
    current_user="$(id -un)"
    current_group="$(id -gn)"
    sudo mkdir -p -- "$dir"
    sudo chown "${current_user}:${current_group}" -- "$dir"
    return 0
  fi
  die "Cannot create or write to ${dir}; run with sudo or pass --install-dir <writable-path>"
}

install_global_symlink() {
  local target="${INSTALL_DIR%/}/scripts/ops.sh"
  local link_dir
  link_dir="$(dirname -- "$SYMLINK_PATH")"
  if [[ -w "$link_dir" ]]; then
    ln -sfn -- "$target" "$SYMLINK_PATH"
  elif [[ "$(id -u)" -ne 0 ]] && command -v sudo >/dev/null 2>&1; then
    sudo mkdir -p -- "$link_dir"
    sudo ln -sfn -- "$target" "$SYMLINK_PATH"
  else
    info "Skipping global symlink ${SYMLINK_PATH} (directory not writable)."
    return 0
  fi
  info "Installed global command: ${SYMLINK_PATH} -> ${target}"
}

main() {
  parse_args "$@"
  validate_repo "$REPO"
  validate_github_user "$GITHUB_USER"
  validate_gh_token "${GH_TOKEN:-}"
  if [[ -n "$VERSION" ]]; then
    validate_version "$VERSION"
  fi
  if [[ -n "$BUNDLE_PATH" ]]; then
    [[ -f "$BUNDLE_PATH" ]] || die "Bundle file not found: ${BUNDLE_PATH}"
    if [[ -n "$CHECKSUMS_PATH" ]]; then
      [[ -f "$CHECKSUMS_PATH" ]] || die "Checksums file not found: ${CHECKSUMS_PATH}"
    fi
  fi

  WORK_DIR="$(mktemp -d)"

  prompt_missing_inputs

  if [[ ! -f "${INSTALL_DIR%/}/.env" ]]; then
    [[ -n "$DOMAIN" ]] || die "Provide --domain <host> (or run interactively)"
    if [[ "$DOMAIN" == ":80" && -z "$PUBLIC_URL" ]]; then
      die "--public-url <https://...> is required when --domain is :80"
    fi
  fi

  if [[ -n "$BUNDLE_PATH" ]]; then
    if [[ -n "$CHECKSUMS_PATH" ]]; then
      verify_checksum "$BUNDLE_PATH" "$CHECKSUMS_PATH"
    fi
  else
    if [[ -z "$VERSION" ]]; then
      resolve_latest_version "$WORK_DIR"
    fi
    download_release_assets "$WORK_DIR"
    verify_checksum "$BUNDLE_PATH" "$CHECKSUMS_PATH"
  fi

  validate_tarball_entries "$BUNDLE_PATH"
  prepare_install_dir "$INSTALL_DIR"
  INSTALL_DIR="$(cd -- "$INSTALL_DIR" && pwd -P)"
  [[ "$INSTALL_DIR" != "/" ]] || die "Refusing to install directly into '/'"

  info "Extracting deployment bundle into ${INSTALL_DIR}..."
  tar --no-same-owner -xzf "$BUNDLE_PATH" -C "$INSTALL_DIR"
  chmod 755 "${INSTALL_DIR%/}/scripts/setup.sh" "${INSTALL_DIR%/}/scripts/ops.sh"

  local release_image=""
  if [[ -f "${INSTALL_DIR%/}/RELEASE_IMAGE" ]]; then
    release_image="$(tr -d ' \t\r\n' < "${INSTALL_DIR%/}/RELEASE_IMAGE")"
  fi
  [[ -n "$release_image" ]] || die "RELEASE_IMAGE is missing or empty in deployment bundle"

  if (( CREATE_SYMLINK == 1 )); then
    install_global_symlink
  fi

  local setup_args=(
    --image "$release_image"
    --update-image
    --no-build
  )
  if (( HTTP_PORT_SET == 1 )); then
    setup_args+=(--http-port "$HTTP_PORT")
  fi
  if (( HTTPS_PORT_SET == 1 )); then
    setup_args+=(--https-port "$HTTPS_PORT")
  fi
  if [[ -n "$DOMAIN" ]]; then
    setup_args+=(--domain "$DOMAIN")
  fi
  if [[ -n "$PUBLIC_URL" ]]; then
    setup_args+=(--public-url "$PUBLIC_URL")
  fi
  if (( INSTALL_DOCKER == 1 )); then
    setup_args+=(--install-docker)
  fi
  if (( PULL_IMAGE == 0 )); then
    setup_args+=(--no-pull)
  fi
  if (( RUN_VERIFY == 0 )); then
    setup_args+=(--skip-verify)
  fi

  GH_TOKEN="${GH_TOKEN:-}" GITHUB_USER="$GITHUB_USER" "${INSTALL_DIR%/}/scripts/setup.sh" "${setup_args[@]}"
}

main "$@"
