#!/usr/bin/env bash
set -euo pipefail

: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
: "${DRY_RUN:=true}"

GH_REPO="${GH_REPO:-$GITHUB_REPOSITORY}"
BRANCH="${BRANCH:-master}"

# addon|upstream repo|GHCR image|config path
SYNC_SPECS=(
  "mosquitto|home-assistant/app-mosquitto|ghcr.io/jeynek/armv7-addon-mosquitto|mosquitto/config.yaml"
  "dnsmasq|home-assistant/app-dnsmasq|ghcr.io/jeynek/armv7-addon-dnsmasq|dnsmasq/config.yaml"
)

log() {
  printf '%s\n' "$*"
}

validate_version() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?([.-][0-9A-Za-z.-]+)?$ ]]
}

version_gt() {
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" = "$1" ]
}

read_config_version() {
  local path="$1"
  sed -n 's/^version:[[:space:]]*//p' "$path" | head -n 1 | tr -d '[:space:]'
}

set_version_line() {
  local path="$1"
  local version="$2"
  python3 - "$path" "$version" <<'PY'
import re
import sys

path, version = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as fh:
    data = fh.read()
updated, count = re.subn(r"(?m)^version:[^\n]*$", f"version: {version}", data, count=1)
if count != 1:
    sys.exit(f"version line not found in {path}")
if updated != data:
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(updated)
PY
}

resolve_upstream_version() {
  local upstream_repo="$1"
  local config_path="$2"
  local tag=""
  tag=$(gh api "repos/${upstream_repo}/releases/latest" --jq '.tag_name // empty' 2>/dev/null || true)
  if [ -z "$tag" ]; then
    tag=$(git ls-remote --tags --refs "https://github.com/${upstream_repo}.git" 2>/dev/null \
      | awk '{print $2}' | sed 's#^refs/tags/##' \
      | grep -E '^v?[0-9]+\.[0-9]+(\.[0-9]+)?$' | sort -V | tail -n 1 || true)
  fi
  if [ -z "$tag" ]; then
    local cfg_version=""
    cfg_version=$(gh api "repos/${upstream_repo}/contents/${config_path}" --jq '.content' 2>/dev/null \
      | base64 -d 2>/dev/null \
      | awk '/^version:[[:space:]]*/{print $2; exit}' || true)
    if [ -n "$cfg_version" ] && [ "$cfg_version" != "dev" ] && validate_version "$cfg_version"; then
      tag="$cfg_version"
    fi
  fi
  if [ -z "$tag" ]; then
    log "ERROR: unable to determine latest upstream version for ${upstream_repo}"
    return 1
  fi
  local version="${tag#v}"
  if ! validate_version "$version"; then
    log "ERROR: invalid upstream version '${version}' from tag '${tag}' for ${upstream_repo}"
    return 1
  fi
  printf '%s' "$version"
}

check_image() {
  local image="$1"
  local version="$2"
  docker buildx imagetools inspect "${image}:${version}" >/dev/null 2>&1
}

changed=()
would_change=0

for spec in "${SYNC_SPECS[@]}"; do
  IFS='|' read -r addon upstream_repo image config_path <<< "$spec"
  version=$(resolve_upstream_version "$upstream_repo" "$config_path")
  current=$(read_config_version "$config_path")

  if version_gt "$version" "$current"; then
    if check_image "$image" "$version"; then
      if [ "$DRY_RUN" = "true" ]; then
        would_change=$((would_change + 1))
        log "Dry-run: would update ${config_path} version ${current} -> ${version} (GHCR ${image}:${version} exists)"
      else
        set_version_line "$config_path" "$version"
        changed+=("$config_path")
        log "Updating ${config_path} version ${current} -> ${version} (GHCR ${image}:${version} exists)"
      fi
    else
      log "${addon}: deferring version bump; GHCR image ${image}:${version} does not exist yet (config stays ${current})"
    fi
  else
    log "${addon}: no update (config version ${current}, upstream version ${version})"
  fi
done

if [ "$DRY_RUN" = "true" ]; then
  if [ "$would_change" -eq 0 ]; then
    log "Dry-run: no changes (no-op)"
  fi
  exit 0
fi

if [ "${#changed[@]}" -gt 0 ]; then
  git config user.name "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  git add -- "${changed[@]}"
  staged=$(git diff --cached --name-only)
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    case "$file" in
      mosquitto/config.yaml|dnsmasq/config.yaml) ;;
      *)
        log "ERROR: refusing to commit unexpected file: ${file}"
        exit 1
        ;;
    esac
  done <<< "$staged"
  if ! git diff --cached --quiet; then
    git commit -m "Update add-on versions after GHCR image publish [skip ci]"
    git push origin "HEAD:${BRANCH}"
    log "Pushed add-on version updates for: ${changed[*]}"
  else
    log "No staged changes to commit"
  fi
else
  log "No version updates to commit"
fi
