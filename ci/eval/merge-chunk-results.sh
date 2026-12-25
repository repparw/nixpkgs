#!/usr/bin/env bash
# Merge in the same glob order as cat */result/* | jq -s 'add'.
set -euo pipefail
export LC_ALL=C
chunkOutputDirs=$1
out=$2
cores=$3

mergeTmp=$(mktemp -d)
trap 'rm -rf "$mergeTmp"' EXIT
mkdir -p "$mergeTmp"/{paths,meta,keys,dups}

# Emit exactly two compact objects followed by JSON-encoded keys. Slurp only
# one file at a time so later objects in that file also override earlier ones.
# shellcheck disable=SC2329 # Invoked by xargs in a child shell.
splitChunk() {
  local dir=$1 idx=$2 src=$3
  jq -sc '
    add | select(. != null) |
    if type != "object" then error("expected a chunk object") else
      map_values(.outputs), map_values(.meta), keys_unsorted[]
    end
  ' "$src" |
    awk -v p="$dir/paths/$idx" -v m="$dir/meta/$idx" -v k="$dir/keys/$idx" '
      BEGIN { printf "" > k }
      NR == 1 { print > p; next }
      NR == 2 { print > m; next }
      { print > k }
    '
}
export -f splitChunk

i=0
for f in "$chunkOutputDirs"/*/result/*; do
  printf '%06d\0%s\0' "$i" "$f"
  i=$((i + 1))
done | xargs -0 -P "$cores" -n 2 bash -euo pipefail -c 'splitChunk "$@"' _ "$mergeTmp"

# Record keys overridden by a later chunk in glob order. Keep keys JSON
# encoded so quotes, whitespace and embedded newlines are unambiguous.
awk -v dupdir="$mergeTmp/dups" '
  FNR == 1 {
    n = split(FILENAME, parts, "/")
    idx = parts[n]
  }
  {
    if ($0 in last) {
      prev = last[$0]
      dups[prev] = dups[prev] $0 "\n"
    }
    last[$0] = idx
  }
  END {
    for (prev in dups) {
      f = dupdir "/" prev
      printf "%s", dups[prev] > f
      close(f)
    }
  }
' "$mergeTmp"/keys/*

# Only chunks with collisions need another pass.
# shellcheck disable=SC2329 # Invoked by xargs in a child shell.
stripDuplicates() {
  local dir=$1 dups=$2 file
  for file in "$dir"/{paths,meta}/"${dups##*/}"; do
    jq -c --slurpfile dups "$dups" 'delpaths($dups | map([.]))' "$file" >"$file.new"
    mv "$file.new" "$file"
  done
}
export -f stripDuplicates
shopt -s nullglob
dupFiles=("$mergeTmp"/dups/*)
shopt -u nullglob
if ((${#dupFiles[@]} > 0)); then
  printf '%s\0' "${dupFiles[@]}" |
    xargs -0 -P "$cores" -n 1 bash -euo pipefail -c 'stripDuplicates "$@"' _ "$mergeTmp"
fi

# The compact objects now have disjoint keys. Skip empty objects when joining.
joinDisjointJson() {
  awk '
    BEGIN { printf "{"; first = 1 }
    $0 != "{}" {
      if (!first) printf ","
      first = 0
      printf "%s", substr($0, 2, length($0) - 2)
    }
    END { printf "}\n" }
  ' "$@"
}

joinDisjointJson "$mergeTmp"/paths/* >"$out/paths.json" &
pathsPid=$!
joinDisjointJson "$mergeTmp"/meta/* >"$out/meta.json" &
metaPid=$!
status=0
wait "$pathsPid" || status=$?
wait "$metaPid" || status=$?
exit "$status"
