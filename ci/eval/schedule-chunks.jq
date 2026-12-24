# Deterministic ramp-staggered memory-aware LPT chunk scheduler.
#
# Usage:
#   jq -n -r --argjson seqEnd "$seq_end" --argjson cores "$cores" -f schedule-chunks.jq
#
# Emits zero-padded chunk IDs matching `seq -w 0 "$seq_end"` in an order that:
# 1. Launches up to the top 2 longest and bottom 2 shortest predicted chunks first
#    (for N >= cores) so short chunks exit early and stagger heavy RSS ramps.
# 2. Keeps all `$cores` workers busy with zero idle cores, selecting the longest
#    remaining chunk unless active predicted peak RSS exceeds 10,500 MiB, in which
#    case it selects the longest remaining light chunk (< 2,600 MiB predicted RSS).
#
# Priors are indexed by fractional chunk position `pos = id / (N - 1)` (with
# `pos = 0` when N == 1) and piecewise-linearly interpolated, with zero hardcoded
# chunk IDs.

def rssThresholdMiB: 10500;
def lightRssMiB: 2600;

# Median duration (seconds) and peak RSS (MiB) by fractional position pos in [0, 1],
# derived from Nixpkgs CI x86_64-linux baseline traces.
def priorCurve:
  [
    { pos: 0.000000, dur: 70.71, rss: 3946.3 },
    { pos: 0.071429, dur: 68.48, rss: 3818.9 },
    { pos: 0.142857, dur: 10.57, rss: 1095.6 },
    { pos: 0.214286, dur: 10.67, rss: 1092.8 },
    { pos: 0.285714, dur: 59.17, rss: 2989.6 },
    { pos: 0.357143, dur: 63.67, rss: 3622.3 },
    { pos: 0.428571, dur: 25.25, rss: 2026.0 },
    { pos: 0.500000, dur: 31.90, rss: 2446.2 },
    { pos: 0.571429, dur: 23.00, rss: 1844.4 },
    { pos: 0.642857, dur: 20.11, rss: 1657.4 },
    { pos: 0.714286, dur: 38.55, rss: 2506.7 },
    { pos: 0.785714, dur: 54.15, rss: 5995.9 },
    { pos: 0.857143, dur: 13.10, rss: 1119.9 },
    { pos: 0.928571, dur: 21.01, rss: 1781.1 },
    { pos: 1.000000, dur: 14.17, rss: 1387.1 }
  ];

def interpPrior($pos):
  priorCurve as $curve
  | if $pos <= $curve[0].pos then
      { dur: $curve[0].dur, rss: $curve[0].rss }
    elif $pos >= $curve[-1].pos then
      { dur: $curve[-1].dur, rss: $curve[-1].rss }
    else
      first(
        range(0; ($curve | length) - 1)
        | $curve[.] as $a
        | $curve[. + 1] as $b
        | select($pos >= $a.pos and $pos <= $b.pos)
        | (($pos - $a.pos) / ($b.pos - $a.pos)) as $t
        | {
            dur: ($a.dur + $t * ($b.dur - $a.dur)),
            rss: ($a.rss + $t * ($b.rss - $a.rss))
          }
      )
    end;

def padChunk($width):
  tostring as $s
  | ("0" * ($width - ($s | length))) + $s;

def pickNext($remaining; $activeRss):
  if $activeRss > rssThresholdMiB then
    ($remaining | map(select(.rss < lightRssMiB))) as $light
    | if ($light | length) > 0 then
        ($light | sort_by([-.dur, .id]) | .[0])
      else
        ($remaining | sort_by([-.dur, .id]) | .[0])
      end
  else
    ($remaining | sort_by([-.dur, .id]) | .[0])
  end;

def schedule($n; $effCores):
  [
    range(0; $n) as $id
    | (if $n <= 1 then 0 else $id / ($n - 1) end) as $pos
    | interpPrior($pos)
    | . + { id: $id }
  ] as $chunks
  | if $n <= 1 then
      $chunks | map(.id)
    elif $n < $effCores then
      $chunks | sort_by([-.dur, .id]) | map(.id)
    else
      ([2, (($effCores / 2) | floor)] | min) as $kShort
      | ([2, ($effCores - $kShort)] | min) as $kLong
      | ($chunks | sort_by([-.dur, .id]) | .[:$kLong]) as $initLong
      | ($initLong | map(.id)) as $longIds
      | ($chunks | map(select(.id as $i | $longIds | index($i) | not))) as $afterLong
      | ($afterLong | sort_by([.dur, .id]) | .[:$kShort]) as $initShort
      | ($initShort | map(.id)) as $shortIds
      | ($afterLong | map(select(.id as $i | $shortIds | index($i) | not))) as $rem0
      | ($initLong + $initShort) as $initWave
      | {
          order: ($initWave | map(.id)),
          workers: ($initWave | map({ finish: .dur, id: .id, rss: .rss })),
          remaining: $rem0
        }
      # If cores > kLong + kShort, fill remaining initial worker slots at t = 0
      | until(
          (.workers | length) >= $effCores or (.remaining | length) == 0;
          ((.workers | map(.rss) | add) // 0) as $activeRss
          | pickNext(.remaining; $activeRss) as $nxt
          | .order += [$nxt.id]
          | .workers += [{ finish: $nxt.dur, id: $nxt.id, rss: $nxt.rss }]
          | .remaining |= map(select(.id != $nxt.id))
        )
      # Dispatch remaining chunks as workers finish, keeping all cores busy
      | until(
          (.remaining | length) == 0;
          (.workers | sort_by([.finish, .id])) as $sorted
          | $sorted[0].finish as $t
          | $sorted[1:] as $active
          | (($active | map(.rss) | add) // 0) as $activeRss
          | pickNext(.remaining; $activeRss) as $nxt
          | .order += [$nxt.id]
          | .workers = ($active + [{ finish: ($t + $nxt.dur), id: $nxt.id, rss: $nxt.rss }])
          | .remaining |= map(select(.id != $nxt.id))
        )
      | .order
    end;

if $seqEnd < 0 then
  empty
else
  ($seqEnd + 1) as $n
  | (if $cores < 1 then 1 else $cores end) as $effCores
  | ($seqEnd | tostring | length) as $width
  | schedule($n; $effCores)[]
  | padChunk($width)
end
