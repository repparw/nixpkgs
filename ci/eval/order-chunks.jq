# Order fixed-size pre-eval chunks by expected evaluation weight.
#
# Keeping the original fixed-size chunk boundaries preserves nix-env's
# per-process deduplication of shared derivations so diff.nix does not report
# false package diffs. Using content-derived prefix weights to drive a
# ramp-staggered memory-aware LPT schedule starts heavy and light chunks
# together at t = 0 (staggering RSS ramps) and paces remaining heavy chunks
# against active normalized RSS load while keeping heavy chunks out of the tail.
#
# Inputs:
#   .paths: ordered array of attribute path arrays (from ci/eval/pre-eval.nix)
#   $chunkSize: fixed number of attributes per chunk (integer > 0)
#   $cores: number of parallel workers (integer >= 1)
#
# Output:
#   Zero-padded chunk IDs matching `seq -w 0 (chunkCount - 1)`, one per line
#   when invoked with `jq -r`.

def rss_cap_per_active: 1.30;
def light_rss_mult: 0.95;
def dur_cap_mult: 1.60;

def attr_weight:
  if length == 1 then
    # Top-level packages each import independent expressions and dependency graphs.
    25
  else
    .[0] as $p0
    | if $p0 == "tests" then
        # Most `tests.*` subtrees instantiate separate stdenv/cross/NixOS graphs,
        # while `tests.home-assistant-components` is a large homogeneous set.
        if (length > 1) and (.[1] == "home-assistant-components") then
          8
        else
          350
        end
      elif $p0 == "pkgsLLVM" or $p0 == "pkgsArocc" or $p0 == "pkgsZig" or $p0 == "pkgsStatic" or $p0 == "pkgsMusl" then
        # Variant stdenvs each instantiate a separate package-set universe.
        1500
      elif $p0 == "linuxKernel" or ($p0 | startswith("linuxPackages")) or $p0 == "kdePackages" then
        20
      elif $p0 == "haskellPackages" or $p0 == "texlivePackages" or $p0 == "typstPackages" then
        # Large homogeneous package sets with low marginal RSS per attribute.
        4
      elif (($p0 | startswith("python")) and ($p0 | endswith("Packages")))
        or (($p0 | startswith("perl")) and ($p0 | endswith("Packages")))
        or $p0 == "sbclPackages"
        or $p0 == "vimPlugins"
        or $p0 == "gnomeExtensions"
        or $p0 == "vscode-extensions"
        or $p0 == "tree-sitter-grammars"
      then
        6
      else
        10
      end
  end;

def pad_id($width):
  tostring as $s
  | ($width - ($s | length)) as $pad
  | if $pad > 0 then ("0" * $pad) + $s else $s end;

def pick_next($remaining; $activeRss; $rssCap):
  if $activeRss > $rssCap then
    ($remaining | map(select(.rss <= light_rss_mult))) as $light
    | if ($light | length) > 0 then
        ($light | sort_by([-.dur, -.rss, .idx]) | .[0])
      else
        ($remaining | sort_by([-.dur, -.rss, .idx]) | .[0])
      end
  else
    ($remaining | sort_by([-.dur, -.rss, .idx]) | .[0])
  end;

def schedule($chunks; $effCores):
  ($chunks | length) as $m
  | if $m <= 1 then
      $chunks | map(.idx)
    elif $effCores <= 1 or $m < $effCores then
      $chunks | sort_by([-.dur, -.rss, .idx]) | map(.idx)
    else
      ([2, (($effCores / 2) | floor)] | min) as $kShort
      | ([2, ($effCores - $kShort)] | min) as $kLong
      | (rss_cap_per_active * ([1, ($effCores - 1)] | max)) as $rssCap
      | ($chunks | sort_by([-.dur, -.rss, .idx]) | .[:$kLong]) as $initLong
      | ($initLong | map(.idx)) as $longIds
      | ($chunks | map(select(.idx as $i | $longIds | index($i) | not))) as $afterLong
      | ($afterLong | sort_by([.dur, .rss, .idx]) | .[:$kShort]) as $initShort
      | ($initShort | map(.idx)) as $shortIds
      | ($afterLong | map(select(.idx as $i | $shortIds | index($i) | not))) as $rem0
      | ($initLong + $initShort) as $initWave
      | {
          order: ($initWave | map(.idx)),
          workers: ($initWave | map({ finish: .dur, idx: .idx, rss: .rss })),
          remaining: $rem0
        }
      | until(
          (.workers | length) >= $effCores or (.remaining | length) == 0;
          ((.workers | map(.rss) | add) // 0) as $activeRss
          | pick_next(.remaining; $activeRss; $rssCap) as $nxt
          | .order += [$nxt.idx]
          | .workers += [{ finish: $nxt.dur, idx: $nxt.idx, rss: $nxt.rss }]
          | .remaining |= map(select(.idx != $nxt.idx))
        )
      | until(
          (.remaining | length) == 0;
          (.workers | sort_by([.finish, .idx])) as $sorted
          | $sorted[0].finish as $t
          | $sorted[1:] as $active
          | (($active | map(.rss) | add) // 0) as $activeRss
          | pick_next(.remaining; $activeRss; $rssCap) as $nxt
          | .order += [$nxt.idx]
          | .workers = ($active + [{ finish: ($t + $nxt.dur), idx: $nxt.idx, rss: $nxt.rss }])
          | .remaining |= map(select(.idx != $nxt.idx))
        )
      | .order
    end;

(if ($cores | type) == "number" and $cores >= 1 then ($cores | floor) else 1 end) as $workers
| .paths as $paths
| ($paths | length) as $n
| if $n == 0 then
    "0"
  else
    ((($n - 1) - (($n - 1) % $chunkSize)) / $chunkSize + 1) as $chunkCount
    | (((($chunkCount - 1) | tostring)) | length) as $width
    | [
        range(0; $chunkCount) as $c
        | ($c * $chunkSize) as $start
        | (if ($start + $chunkSize) < $n then ($start + $chunkSize) else $n end) as $end
        | (reduce range($start; $end) as $i (0; . + ($paths[$i] | attr_weight))) as $w
        | { idx: $c, sw: ($w | sqrt) }
      ] as $raw
    | ((($raw | map(.sw) | add) / $chunkCount) | if . > 0 then . else 1 end) as $meanSw
    | ($raw | map(
        (.sw / $meanSw) as $rss
        | { idx: .idx, rss: $rss, dur: ([$rss, dur_cap_mult] | min) }
      )) as $chunks
    | schedule($chunks; $workers)[]
    | pad_id($width)
  end
