# Summarize per-chunk dispatch/execution timings and separate per-process peak RSS.
#
# Inputs (invoked with `jq -R -s -f summarize-timings.jq`):
#   Tab-separated lines: <chunk>\t<startSec>\t<finishSec>\t<maxRssKb>\t<exitCode>
#   --argjson passStart: monotonic timestamp (seconds) before chunk dispatch began
#   --argjson passFinish: monotonic timestamp (seconds) after all chunks finished
#   --argjson cores: worker concurrency ($NIX_BUILD_CORES)
#
# Output:
#   JSON object with pass wall time, max/p95 chunk dispatch wait, idle capacity
#   fraction, separate per-process peak RSS summary (never summing independent
#   process peaks), and per-chunk timing records.

def round3:
  ((. * 1000) | round) / 1000;

def round4:
  ((. * 10000) | round) / 10000;

def to_num_or_null:
  if type == "string" and length > 0 then (tonumber? // null) else null end;

def percentile($sorted; $p):
  ($sorted | length) as $n
  | if $n == 0 then
      null
    elif $n == 1 then
      ($sorted[0] | round3)
    else
      (($n - 1) * $p) as $pos
      | ($pos | floor) as $lo
      | ($pos | ceil) as $hi
      | (($sorted[$lo] + ($pos - $lo) * ($sorted[$hi] - $sorted[$lo])) | round3)
    end;

(if ($cores | type) == "number" and $cores >= 1 then ($cores | floor) else 1 end) as $effCores
| (if ($passStart | type) == "number" and ($passFinish | type) == "number" and ($passFinish - $passStart) > 0 then
    (($passFinish - $passStart) | round3)
  else
    0
  end) as $passWall
| (
    split("\n")
    | map(select(length > 0) | split("\t") | select(length >= 4))
    | map(
        (.[1] | to_num_or_null) as $s
        | (.[2] | to_num_or_null) as $f
        | (.[3] | to_num_or_null) as $rss
        | (if length >= 5 then (.[4] | to_num_or_null) else null end) as $rc
        | {
            chunk: .[0],
            startOffsetSeconds: (if $s != null and ($passStart | type) == "number" then ([0, ($s - $passStart)] | max | round3) else null end),
            finishOffsetSeconds: (if $f != null and ($passStart | type) == "number" then ([0, ($f - $passStart)] | max | round3) else null end),
            elapsedSeconds: (if $s != null and $f != null then ([0, ($f - $s)] | max | round3) else null end),
            peakRssKb: (if $rss != null then ($rss | floor) else null end),
            exitCode: (if $rc != null then ($rc | floor) else null end)
          }
      )
    | sort_by([.startOffsetSeconds // 0, .chunk])
  ) as $chunks
| ($chunks | map(.startOffsetSeconds | select(. != null)) | sort) as $waits
| ($chunks | map(.peakRssKb | select(. != null)) | sort) as $rssVals
| (($chunks | map(.elapsedSeconds | select(. != null)) | add // 0) | round3) as $totalChunkWall
| (if ($effCores * $passWall) > 0 then
    (1 - ($totalChunkWall / ($effCores * $passWall))) | [0, .] | max | [1, .] | min | round4
  else
    0
  end) as $idleFrac
| {
    cores: $effCores,
    chunkCount: ($chunks | length),
    passWallSeconds: $passWall,
    totalChunkWallSeconds: $totalChunkWall,
    idleCapacityFraction: $idleFrac,
    maxWaitSeconds: (if ($waits | length) > 0 then ($waits[-1] | round3) else null end),
    p95WaitSeconds: percentile($waits; 0.95),
    perProcessPeakRssKb: {
      count: ($rssVals | length),
      min: (if ($rssVals | length) > 0 then $rssVals[0] else null end),
      median: (if ($rssVals | length) > 0 then (percentile($rssVals; 0.5) | round) else null end),
      max: (if ($rssVals | length) > 0 then $rssVals[-1] else null end)
    },
    chunks: $chunks
  }
