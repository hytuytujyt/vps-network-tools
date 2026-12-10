#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
OUT_FILE="$ROOT_DIR/install_reality.sh"
CHECK_ONLY=0

case "${1:-}" in
  '') ;;
  --check) CHECK_ONLY=1 ;;
  -h|--help)
    printf 'Usage: %s [--check]\n' "$0"
    printf 'Bundles src/*.sh and tools/* into install_reality.sh.\n'
    exit 0
    ;;
  *)
    printf 'Unknown option: %s\n' "$1" >&2
    exit 1
    ;;
esac

shopt -s nullglob
SRC_FILES=("$ROOT_DIR"/src/*.sh)
shopt -u nullglob

if (( ${#SRC_FILES[@]} == 0 )); then
  printf 'No source modules found under %s/src\n' "$ROOT_DIR" >&2
  exit 1
fi

TMP_FILE=$(mktemp "$ROOT_DIR/.install_reality.build.XXXXXX")
trap 'rm -f -- "$TMP_FILE"' EXIT

emit_module() {
  local src_file="$1" line embed_rel embed_path
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^#\ @@EMBED:([A-Za-z0-9_./-]+)@@$ ]]; then
      embed_rel="${BASH_REMATCH[1]}"
      embed_path="$ROOT_DIR/$embed_rel"
      if [[ ! -f "$embed_path" ]]; then
        printf 'Missing embedded file: %s (referenced in %s)\n' "$embed_rel" "$src_file" >&2
        return 1
      fi
      cat -- "$embed_path"
      if [[ -s "$embed_path" && -n "$(tail -c 1 "$embed_path")" ]]; then
        printf '\n'
      fi
    else
      printf '%s\n' "$line"
    fi
  done < "$src_file"
}

for src_file in "${SRC_FILES[@]}"; do
  emit_module "$src_file" >> "$TMP_FILE"
done

chmod 755 "$TMP_FILE"

if (( CHECK_ONLY == 1 )); then
  if [[ ! -f "$OUT_FILE" ]] || ! cmp -s "$TMP_FILE" "$OUT_FILE"; then
    printf 'install_reality.sh is out of date. Run ./scripts/build.sh to regenerate it.\n' >&2
    exit 1
  fi
  printf 'OK: install_reality.sh matches src/ and tools/.\n'
  exit 0
fi

mv -f -- "$TMP_FILE" "$OUT_FILE"
printf 'Built %s from %d modules.\n' "$OUT_FILE" "${#SRC_FILES[@]}"
