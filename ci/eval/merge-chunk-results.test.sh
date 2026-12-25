#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp"/chunks/{allowed,disallowed}/result "$tmp/out"

# Multiple JSON objects per file, a chunk entirely overridden by later
# chunks, and an escaped key that occurs on both sides of the split.
cat >"$tmp/chunks/allowed/result/00" <<'JSON'
{"z":{"outputs":{"out":"old"}},"a\n\"λ":{"meta":{"description":"old"}}}
{"z":{"outputs":{"out":"new"}},"b":{"meta":null}}
JSON
printf '%s\n' '{"a\n\"λ":{"outputs":{},"meta":{}}}' >"$tmp/chunks/allowed/result/01"
printf '%s\n' '{}' >"$tmp/chunks/allowed/result/02"
printf '%s\n' '{"a\n\"λ":{"outputs":{"out":"last"},"meta":null},"":{}}' >"$tmp/chunks/disallowed/result/00"

bash "$(dirname "$0")/merge-chunk-results.sh" "$tmp/chunks" "$tmp/out" 2
for name in paths meta; do
  field=$name
  if [[ $name == paths ]]; then field=outputs; fi
  jq -Scs "add | map_values(.$field)" "$tmp"/chunks/*/result/* >"$tmp/expected"
  jq -Sc . "$tmp/out/$name.json" >"$tmp/actual"
  cmp "$tmp/expected" "$tmp/actual"

  # Parsing as a normal object would hide duplicate keys. Compare leaf paths
  # from the raw streams as well, including repeated occurrences.
  for file in "$tmp/expected" "$tmp/out/$name.json"; do
    jq --stream -c 'select(length == 2) | .[0]' "$file" | sort >"$file.keys"
  done
  cmp "$tmp/expected.keys" "$tmp/out/$name.json.keys"
done
