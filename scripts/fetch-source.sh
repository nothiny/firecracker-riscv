#!/usr/bin/env bash
# Fetch one pinned dependency, or verify the cached archive without networking.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
src="${FC_RV_ROOT:-$ROOT}/src-deps"
archive="${1:?Usage: fetch-source.sh archive-name [--check]}"
if [[ $# -gt 2 || ( -n "${2:-}" && "$2" != --check ) ]]; then
  echo "Usage: $0 archive-name [--check]" >&2
  exit 2
fi
while read -r hash url; do
  if [[ "${url##*/}" == "$archive" ]]; then
    break
  fi
done < "$ROOT/scripts/source-archives.sha256"
if [[ -z "$url" || "${url##*/}" != "$archive" ]]; then
  echo "ERROR: Add the SHA-256 and URL for $archive to scripts/source-archives.sha256" >&2
  exit 1
fi

verify() {
  local digest
  digest=$(sha256sum < "$1")
  if [[ "${digest%% *}" != "$hash" ]]; then
    echo "ERROR: SHA-256 mismatch for $archive. Check the source and cached file in $src." >&2
    exit 1
  fi
}

if [[ -f "$src/$archive" ]]; then
  verify "$src/$archive"
elif [[ "${2:-}" == --check ]]; then
  echo "Missing archive: $src/$archive" >&2
  exit 1
else
  mkdir -p "$src"
  tmp=$(mktemp "$src/.$archive.XXXXXXXX")
  trap 'rm -f "$tmp"' EXIT
  curl --fail --location --retry 3 --output "$tmp" "$url"
  verify "$tmp"
  mv "$tmp" "$src/$archive"
fi
