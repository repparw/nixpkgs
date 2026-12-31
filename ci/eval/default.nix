# Evaluates all the accessible paths in nixpkgs.
# *This only builds on Linux* since it requires the Linux sandbox isolation to
# be able to write in various places while evaluating inside the sandbox.
#
# This file is used by nixpkgs CI (see .github/workflows/eval.yml) as well as
# being used directly as an entry point in Lix's CI (in `flake.nix` in the Lix
# repo).
#
# If you know you are doing a breaking API change, please ping the nixpkgs CI
# maintainers and the Lix maintainers (`nix eval -f . lib.teams.lix`).
{
  callPackage,
  lib,
  runCommand,
  writeShellScript,
  symlinkJoin,
  busybox,
  jq,
  nix,
  perf,
}:

{
  # The number of attributes per chunk, see ./README.md for more info.
  chunkSize ? 5000,
  # Whether to just evaluate a single chunk for quick testing
  quickTest ? false,
  # Don't try to eval packages marked as broken.
  includeBroken ? false,
  # Customize the config used to evaluate nixpkgs
  extraNixpkgsConfig ? { },
}:

let
  nixpkgs =
    with lib.fileset;
    toSource {
      root = ../..;
      fileset = unions (
        map (lib.path.append ../..) [
          ".version"
          "ci/eval/pre-eval.nix"
          "ci/eval/chunk.nix"
          "ci/eval/outpaths.nix"
          "default.nix"
          "doc"
          "lib"
          "maintainers"
          "modules"
          "nixos"
          "pkgs"
        ]
      );
    };

  supportedSystems = builtins.fromJSON (
    builtins.readFile ../../pkgs/top-level/release-supported-systems.json
  );

  preEval =
    {
      evalSystem,
    }:
    runCommand "pre-eval"
      {
        src = nixpkgs;
        # Don't depend on -dev outputs to reduce closure size for CI.
        nativeBuildInputs = map lib.getBin [
          busybox
          nix
        ];
      }
      ''
        export NIX_STATE_DIR=$(mktemp -d)
        mkdir $out
        export GC_INITIAL_HEAP_SIZE=4g
        command time -f "Pre-eval done [%MKB max resident, %Es elapsed] %C" \
          nix-instantiate --eval --strict --json --show-trace \
            "$src/ci/eval/pre-eval.nix" \
            -A result \
            -I "$src" \
            --argstr extraNixpkgsConfigJson ${lib.escapeShellArg (builtins.toJSON extraNixpkgsConfig)} \
            --option restrict-eval true \
            --option allow-import-from-derivation false \
            --option eval-system "${evalSystem}" > $out/result.json
      '';

  singleSystem =
    {
      # The system to evaluate.
      # Note that this is intentionally not called `system`,
      # because `--argstr system` would only be passed to the ci/default.nix file!
      evalSystem ? builtins.currentSystem,
      # The path to the `result.json` file from `preEval`
      preEvalFile ? "${preEval { inherit evalSystem; }}/result.json",
      # Output the number of assembly instructions executed during evaluation
      countInstructions ? false,
    }:
    let
      singleChunk = writeShellScript "single-chunk" ''
        set -euo pipefail
        chunkSize=$1
        myChunk=$2
        system=$3
        outputDir=$4
        preEvalFile=$5

        # Default is 5, higher values effectively disable the warning.
        # This randomly breaks Eval.
        export GC_LARGE_ALLOC_WARN_INTERVAL=1000

        export NIX_SHOW_STATS=1
        export NIX_SHOW_STATS_PATH="$outputDir/stats/$myChunk"
        echo "Chunk $myChunk on $system start"
        startSec=""
        if [[ -r /proc/uptime ]] && read -r startSec _ < /proc/uptime; then
          :
        else
          startSec=$(date +%s)
        fi
        set +e
        command time -o "$outputDir/timestats/$myChunk" \
          -f "Chunk $myChunk on $system done [%MKB max resident, %Es elapsed] %C" \
          nix-env -f "${nixpkgs}/ci/eval/chunk.nix" \
          --eval-system "$system" \
          --option restrict-eval true \
          --option allow-import-from-derivation false \
          --query --available \
          --out-path --json \
          --meta \
          --show-trace \
          --arg chunkSize "$chunkSize" \
          --arg myChunk "$myChunk" \
          --arg preEvalFile "$preEvalFile" \
          --arg systems "[ \"$system\" ]" \
          --arg includeBroken ${lib.boolToString includeBroken} \
          --argstr extraNixpkgsConfigJson ${lib.escapeShellArg (builtins.toJSON extraNixpkgsConfig)} \
          -I ${nixpkgs} \
          -I "$preEvalFile" \
          > "$outputDir/result/$myChunk" \
          2> "$outputDir/stderr/$myChunk"
        exitCode=$?
        set -e
        finishSec=""
        if [[ -r /proc/uptime ]] && read -r finishSec _ < /proc/uptime; then
          :
        else
          finishSec=$(date +%s)
        fi
        cat "$outputDir/stderr/$myChunk"
        cat "$outputDir/timestats/$myChunk"
        (
          maxRssKb=""
          if [[ -r "$outputDir/timestats/$myChunk" ]]; then
            timestatLine=$(cat "$outputDir/timestats/$myChunk" 2>/dev/null || true)
            if [[ "$timestatLine" =~ \[([0-9]+)KB\ max\ resident ]]; then
              maxRssKb="''${BASH_REMATCH[1]}"
            fi
          fi
          mkdir -p "$outputDir/chunk-timings"
          printf '%s\t%s\t%s\t%s\t%s\n' "$myChunk" "$startSec" "$finishSec" "$maxRssKb" "$exitCode" \
            > "$outputDir/chunk-timings/$myChunk"
        ) || true
        if (( exitCode != 0 )); then
          echo "Evaluation failed with exit code $exitCode"
          # This immediately halts all xargs processes
          kill $PPID
        elif [[ -s "$outputDir/stderr/$myChunk" ]]; then
          echo "Nixpkgs on $system evaluated with warnings, aborting"
          kill $PPID
        fi
      '';
    in
    runCommand "nixpkgs-eval-${evalSystem}"
      {
        # Don't depend on -dev outputs to reduce closure size for CI.
        nativeBuildInputs = map lib.getBin (
          [
            busybox
            jq
            nix
          ]
          ++ lib.optionals countInstructions [ perf ]
        );
        env = {
          inherit evalSystem chunkSize countInstructions;
        };
        __structuredAttrs = true;
        unsafeDiscardReferences.out = true;
      }
      ''
        export NIX_STATE_DIR=$(mktemp -d)
        nix-store --init

        echo "System: $evalSystem"
        cores=$NIX_BUILD_CORES
        echo "Cores: $cores"

        mkdir -p $out/${evalSystem}

        read_monotonic_sec() {
          local uptimeSec=""
          if [[ -r /proc/uptime ]] && read -r uptimeSec _ < /proc/uptime; then
            printf '%s\n' "$uptimeSec"
          else
            date +%s
          fi
        }

        resolve_cgroup_v2_dir() {
          if [[ -n "''${CGROUP_V2_DIR:-}" ]]; then
            if [[ -d "$CGROUP_V2_DIR" ]] && { [[ -r "$CGROUP_V2_DIR/memory.current" ]] || [[ -r "$CGROUP_V2_DIR/memory.stat" ]]; }; then
              printf '%s\n' "$CGROUP_V2_DIR"
            fi
            return 0
          fi
          if [[ ! -d /sys/fs/cgroup ]]; then
            return 0
          fi
          local rel=""
          if [[ -r /proc/self/cgroup ]]; then
            rel=$(awk -F: '$1 == "0" && $2 == "" { print $3; exit }' /proc/self/cgroup 2>/dev/null || true)
          fi
          local candidate="/sys/fs/cgroup"
          if [[ -n "$rel" && "$rel" != "/" ]]; then
            candidate="/sys/fs/cgroup''${rel}"
          fi
          if [[ -d "$candidate" ]] && { [[ -r "$candidate/memory.current" ]] || [[ -r "$candidate/memory.stat" ]]; }; then
            printf '%s\n' "$candidate"
          elif [[ -r /sys/fs/cgroup/memory.current ]] || [[ -r /sys/fs/cgroup/memory.stat ]]; then
            printf '%s\n' "/sys/fs/cgroup"
          fi
        }

        read_cgroup_uint() {
          local path=$1
          local val=""
          if [[ -r "$path" ]] && read -r val < "$path" && [[ "$val" =~ ^[0-9]+$ ]]; then
            printf '%s' "$val"
          else
            printf 'null'
          fi
        }

        read_cgroup_v2_snapshot() {
          local cgDir=$1
          local currentBytes peakBytes swapCurrentBytes swapPeakBytes
          local anonBytes=null fileBytes=null shmemBytes=null
          local pressureJson=null eventsJson=null

          currentBytes=$(read_cgroup_uint "$cgDir/memory.current")
          peakBytes=$(read_cgroup_uint "$cgDir/memory.peak")
          swapCurrentBytes=$(read_cgroup_uint "$cgDir/memory.swap.current")
          swapPeakBytes=$(read_cgroup_uint "$cgDir/memory.swap.peak")

          if [[ -r "$cgDir/memory.stat" ]]; then
            read -r anonBytes fileBytes shmemBytes < <(
              awk '
                BEGIN { a = "null"; f = "null"; s = "null" }
                $1 == "anon" && $2 ~ /^[0-9]+$/ { a = $2 }
                $1 == "file" && $2 ~ /^[0-9]+$/ { f = $2 }
                $1 == "shmem" && $2 ~ /^[0-9]+$/ { s = $2 }
                END { print a, f, s }
              ' "$cgDir/memory.stat" 2>/dev/null || echo "null null null"
            )
          fi

          if [[ -r "$cgDir/memory.pressure" ]]; then
            pressureJson=$(
              awk '
                function parse_kv(arr, i, kv) {
                  for (i = 2; i <= NF; i++) {
                    split($i, kv, "=")
                    arr[kv[1]] = kv[2]
                  }
                }
                $1 == "some" { parse_kv(s); has_s = 1 }
                $1 == "full" { parse_kv(f); has_f = 1 }
                END {
                  if (!has_s && !has_f) { print "null"; exit }
                  printf "{"
                  if (has_s) {
                    printf "\"some\":{\"avg10\":%s,\"avg60\":%s,\"avg300\":%s,\"total\":%s}",
                      (s["avg10"] != "" ? s["avg10"] : "null"),
                      (s["avg60"] != "" ? s["avg60"] : "null"),
                      (s["avg300"] != "" ? s["avg300"] : "null"),
                      (s["total"] != "" ? s["total"] : "null")
                  } else {
                    printf "\"some\":null"
                  }
                  printf ","
                  if (has_f) {
                    printf "\"full\":{\"avg10\":%s,\"avg60\":%s,\"avg300\":%s,\"total\":%s}",
                      (f["avg10"] != "" ? f["avg10"] : "null"),
                      (f["avg60"] != "" ? f["avg60"] : "null"),
                      (f["avg300"] != "" ? f["avg300"] : "null"),
                      (f["total"] != "" ? f["total"] : "null")
                  } else {
                    printf "\"full\":null"
                  }
                  printf "}\n"
                }
              ' "$cgDir/memory.pressure" 2>/dev/null || echo "null"
            )
          fi

          if [[ -r "$cgDir/memory.events" ]]; then
            eventsJson=$(
              awk '
                BEGIN {
                  e["low"] = "null"; e["high"] = "null"; e["max"] = "null";
                  e["oom"] = "null"; e["oom_kill"] = "null"; e["oom_group_kill"] = "null";
                }
                $2 ~ /^[0-9]+$/ { e[$1] = $2; has = 1 }
                END {
                  if (!has) { print "null"; exit }
                  printf "{\"low\":%s,\"high\":%s,\"max\":%s,\"oom\":%s,\"oomKill\":%s,\"oomGroupKill\":%s}\n",
                    e["low"], e["high"], e["max"], e["oom"], e["oom_kill"], e["oom_group_kill"]
                }
              ' "$cgDir/memory.events" 2>/dev/null || echo "null"
            )
          fi

          jq -nc \
            --argjson currentBytes "$currentBytes" \
            --argjson peakBytes "$peakBytes" \
            --argjson swapCurrentBytes "$swapCurrentBytes" \
            --argjson swapPeakBytes "$swapPeakBytes" \
            --argjson anonBytes "$anonBytes" \
            --argjson fileBytes "$fileBytes" \
            --argjson shmemBytes "$shmemBytes" \
            --argjson pressure "$pressureJson" \
            --argjson events "$eventsJson" \
            '{
              currentBytes: $currentBytes,
              peakBytes: $peakBytes,
              swapCurrentBytes: $swapCurrentBytes,
              swapPeakBytes: $swapPeakBytes,
              stat: {
                anonBytes: $anonBytes,
                fileBytes: $fileBytes,
                shmemBytes: $shmemBytes
              },
              pressure: $pressure,
              events: $events
            }' 2>/dev/null || echo "null"
        }

        telemetryDir=$(mktemp -d 2>/dev/null || true)
        cgroupV2Dir=$(resolve_cgroup_v2_dir || true)
        cgroupStartSnapshot=null
        if [[ -n "$cgroupV2Dir" && -n "$telemetryDir" ]]; then
          echo "Cgroup v2 telemetry enabled: $cgroupV2Dir"
          cgroupStartSnapshot=$(read_cgroup_v2_snapshot "$cgroupV2Dir" || echo "null")
        else
          echo "Cgroup v2 telemetry unavailable in this environment; using free -m fallback"
        fi

        # Record and print stats on free memory, swap, and cgroup v2 telemetry in the background
        (
          while true; do
            availMemory=$(free -m | grep Mem | awk '{print $7}')
            freeSwap=$(free -m | grep Swap | awk '{print $4}')
            echo "Available memory: $(( availMemory )) MiB, free swap: $(( freeSwap )) MiB"

            if [[ ! -f "$out/${evalSystem}/min-avail-memory" ]] || (( availMemory < $(<$out/${evalSystem}/min-avail-memory) )); then
              echo "$availMemory" > $out/${evalSystem}/min-avail-memory
            fi
            if [[ ! -f $out/${evalSystem}/min-free-swap ]] || (( freeSwap < $(<$out/${evalSystem}/min-free-swap) )); then
              echo "$freeSwap" > $out/${evalSystem}/min-free-swap
            fi

            if [[ -n "$cgroupV2Dir" && -n "$telemetryDir" ]]; then
              snap=$(read_cgroup_v2_snapshot "$cgroupV2Dir" 2>/dev/null || true)
              if [[ -n "$snap" && "$snap" != "null" ]]; then
                printf '%s\n' "$snap" >> "$telemetryDir/cgroup-samples.jsonl"
                jq -r '
                  def mib: if . == null then "n/a" else ((. / 1048576) | round | tostring) + " MiB" end;
                  "Cgroup v2 memory: current=\(.currentBytes | mib), lifetimePeak=\(.peakBytes | mib), anon=\(.stat.anonBytes | mib), file=\(.stat.fileBytes | mib), shmem=\(.stat.shmemBytes | mib), swap=\(.swapCurrentBytes | mib) (lifetimePeak=\(.swapPeakBytes | mib)), high=\(.events.high // "n/a"), oom=\(.events.oom // "n/a")"
                ' <<< "$snap" 2>/dev/null || true
              fi
            fi
            sleep 4
          done
        ) &
        monitorPid=$!
        stop_monitor() {
          if [[ -n "''${monitorPid:-}" ]]; then
            kill "$monitorPid" 2>/dev/null || true
            wait "$monitorPid" 2>/dev/null || true
            monitorPid=""
          fi
        }
        exitHooks+=(stop_monitor)
        failureHooks+=(stop_monitor)

        chunkedEval() {
          local chunkOutputDir=$1
          local preEvalFile=$2

          local attrCount=$(jq '.paths | length' "$preEvalFile")
          echo "Attribute count: $attrCount"
          echo "Chunk size: $chunkSize"
          # Same as `attrCount / chunkSize` but rounded up
          local chunkCount=$(( (attrCount - 1) / chunkSize + 1 ))
          echo "Chunk count: $chunkCount"

          local seq_end=$(( chunkCount - 1 ))
          ${lib.optionalString quickTest ''
            seq_end=0
          ''}

          mkdir -p "$chunkOutputDir"/{result,stats,timestats,stderr,chunk-timings}

          runAllChunks() {
            seq -w 0 "$seq_end" |
              xargs -I{} -P"$cores" \
              ${singleChunk} "$chunkSize" {} "$evalSystem" "$chunkOutputDir" "$preEvalFile"
          }

          local passStartSec
          passStartSec=$(read_monotonic_sec)

          if [[ -n "$countInstructions" ]]; then
            export seq_end cores chunkSize evalSystem chunkOutputDir preEvalFile
            export -f runAllChunks
            perf stat \
              --event instructions:u --field-separator , --output "$chunkOutputDir"/perf-output-file \
              bash -c runAllChunks
            cat "$chunkOutputDir"/perf-output-file | tail -n 1 | cut -d, -f1 > "$chunkOutputDir"/instructions
            rm "$chunkOutputDir"/perf-output-file
          else
            runAllChunks
          fi

          local passFinishSec
          passFinishSec=$(read_monotonic_sec)

          (
            tmpSummary="$chunkOutputDir/timing-summary.json.tmp"
            if cat "$chunkOutputDir"/chunk-timings/* 2>/dev/null |
              jq -R -s -f ${./summarize-timings.jq} \
                --argjson passStart "$passStartSec" \
                --argjson passFinish "$passFinishSec" \
                --argjson cores "$cores" \
                > "$tmpSummary" && [[ -s "$tmpSummary" ]] && jq -e . "$tmpSummary" >/dev/null 2>&1; then
              mv "$tmpSummary" "$chunkOutputDir/timing-summary.json"
              jq -r '"Chunk timing summary: wall=\(.passWallSeconds)s, maxWait=\(.maxWaitSeconds // "n/a")s, p95Wait=\(.p95WaitSeconds // "n/a")s, idleCapacity=\((.idleCapacityFraction * 1000 | round) / 10)%, perProcessPeakRssKb(min/med/max)=\(.perProcessPeakRssKb.min // "n/a")/\(.perProcessPeakRssKb.median // "n/a")/\(.perProcessPeakRssKb.max // "n/a")"' \
                "$chunkOutputDir/timing-summary.json"
            else
              rm -f "$tmpSummary"
            fi
          ) || true

          if (( chunkSize * chunkCount != attrCount )); then
            # A final incomplete chunk would mess up the stats, don't include it
            rm "$chunkOutputDir"/stats/"$seq_end"
          fi
        }

        chunkOutputDirs=$(mktemp -d)

        # Preparation for the second eval
        disallowedAttributesPreEvalFile=$(mktemp)
        jq '{
          paths: (.attrPathsDisallowedForInternalUse | map(.attrPath)),
          attrPathsDisallowedForInternalUse: []
        }' ${preEvalFile} > "$disallowedAttributesPreEvalFile"

        startEpoch=$(date +%s)

        # The first eval evaluates only attributes that are not disallowed for internal Nixpkgs use, ensuring that they don't depend on disallowed attributes
        # Because the first eval doesn't evaluate the disallowed attributes themselves, but we still want to check that they don't fail evaluation, we evaluate them separately in a second eval
        # The reason we need two evals is because we want disallowed attributes to be able to depend on other disallowed attributes, which inherently needs a separate Nixpkgs instantiation
        # And while we could interleave that instantiation into a single eval, that would ~double memory usage for all chunks, while doing it separately doesn't
        echo "Evaluating the internally allowed attributes"
        chunkedEval "$chunkOutputDirs"/allowed ${preEvalFile}
        echo "Evaluating the internally disallowed attributes"
        chunkedEval "$chunkOutputDirs"/disallowed "$disallowedAttributesPreEvalFile"

        echo $(( $(date +%s) - startEpoch )) > "$out/${evalSystem}/total-time"

        # We only use the stats from the allowed attrs eval, because the disallowed attrs are generally not even a full chunk
        cp -r "$chunkOutputDirs"/allowed/stats $out/${evalSystem}/stats-by-chunk
        if [[ -f "$chunkOutputDirs"/allowed/instructions ]]; then
          cp "$chunkOutputDirs"/allowed/instructions $out/${evalSystem}/instructions
        fi

        cat "$chunkOutputDirs"/*/result/* | jq -s 'add | map_values(.outputs)' > $out/${evalSystem}/paths.json
        cat "$chunkOutputDirs"/*/result/* | jq -s 'add | map_values(.meta)' > $out/${evalSystem}/meta.json

        stop_monitor

        (
          allowedFile=/dev/null
          disallowedFile=/dev/null
          if [[ -r "$chunkOutputDirs/allowed/timing-summary.json" ]] && [[ -s "$chunkOutputDirs/allowed/timing-summary.json" ]] && jq -e . "$chunkOutputDirs/allowed/timing-summary.json" >/dev/null 2>&1; then
            allowedFile="$chunkOutputDirs/allowed/timing-summary.json"
          fi
          if [[ -r "$chunkOutputDirs/disallowed/timing-summary.json" ]] && [[ -s "$chunkOutputDirs/disallowed/timing-summary.json" ]] && jq -e . "$chunkOutputDirs/disallowed/timing-summary.json" >/dev/null 2>&1; then
            disallowedFile="$chunkOutputDirs/disallowed/timing-summary.json"
          fi
          tmpChunkTimings="$chunkOutputDirs/chunk-timings.json.tmp"
          if jq -n \
            --arg system "$evalSystem" \
            --argjson cores "$cores" \
            --argjson chunkSize "$chunkSize" \
            --slurpfile allowed "$allowedFile" \
            --slurpfile disallowed "$disallowedFile" \
            '{
              system: $system,
              cores: $cores,
              chunkSize: $chunkSize,
              allowed: ($allowed[0] // null),
              disallowed: ($disallowed[0] // null)
            }' > "$tmpChunkTimings" && [[ -s "$tmpChunkTimings" ]] && jq -e . "$tmpChunkTimings" >/dev/null 2>&1; then
            mv "$tmpChunkTimings" "$out/${evalSystem}/chunk-timings.json"
          else
            rm -f "$tmpChunkTimings"
          fi
        ) || true

        (
          tmpCgroupTelemetry="$chunkOutputDirs/cgroup-telemetry.json.tmp"
          if [[ -n "$cgroupV2Dir" && -n "$telemetryDir" ]]; then
            cgroupEndSnapshot=$(read_cgroup_v2_snapshot "$cgroupV2Dir" || echo "null")
            samplesFile="$telemetryDir/cgroup-samples.jsonl"
            : >> "$samplesFile"
            jq -n \
              --arg cgroupPath "$cgroupV2Dir" \
              --argjson start "$cgroupStartSnapshot" \
              --argjson end "$cgroupEndSnapshot" \
              --slurpfile samples "$samplesFile" \
              '
                def max_or_null(arr): (arr | map(select(. != null))) as $v | if ($v | length) > 0 then ($v | max) else null end;
                def delta(a; b): if (a | type) == "number" and (b | type) == "number" then (b - a) else null end;
                ($samples + ([$start, $end] | map(select(. != null)))) as $all
                | {
                    available: true,
                    cgroupPath: $cgroupPath,
                    samplesCount: ($samples | length),
                    sampledPhaseMaxima: {
                      currentBytes: max_or_null($all | map(.currentBytes)),
                      swapCurrentBytes: max_or_null($all | map(.swapCurrentBytes)),
                      anonBytes: max_or_null($all | map(.stat.anonBytes)),
                      fileBytes: max_or_null($all | map(.stat.fileBytes)),
                      shmemBytes: max_or_null($all | map(.stat.shmemBytes))
                    },
                    lifetimeCgroupCounters: {
                      startPeakBytes: ($start.peakBytes // null),
                      endPeakBytes: ($end.peakBytes // null),
                      maxPeakBytes: max_or_null($all | map(.peakBytes)),
                      startSwapPeakBytes: ($start.swapPeakBytes // null),
                      endSwapPeakBytes: ($end.swapPeakBytes // null),
                      maxSwapPeakBytes: max_or_null($all | map(.swapPeakBytes))
                    },
                    deltas: {
                      swapSampledMaxMinusStartBytes: delta($start.swapCurrentBytes; max_or_null($all | map(.swapCurrentBytes))),
                      pressureSomeTotalUs: delta($start.pressure.some.total; $end.pressure.some.total),
                      pressureFullTotalUs: delta($start.pressure.full.total; $end.pressure.full.total),
                      eventsHigh: delta($start.events.high; $end.events.high),
                      eventsMax: delta($start.events.max; $end.events.max),
                      eventsOom: delta($start.events.oom; $end.events.oom),
                      eventsOomKill: delta($start.events.oomKill; $end.events.oomKill),
                      eventsOomGroupKill: delta($start.events.oomGroupKill; $end.events.oomGroupKill)
                    },
                    start: $start,
                    end: $end
                  }
              ' > "$tmpCgroupTelemetry"
          else
            jq -n '{ available: false, cgroupPath: null, samplesCount: 0, sampledPhaseMaxima: null, lifetimeCgroupCounters: null, deltas: null, start: null, end: null }' \
              > "$tmpCgroupTelemetry"
          fi
          if [[ -s "$tmpCgroupTelemetry" ]] && jq -e . "$tmpCgroupTelemetry" >/dev/null 2>&1; then
            mv "$tmpCgroupTelemetry" "$out/${evalSystem}/cgroup-telemetry.json"
            echo "Cgroup v2 telemetry summary: $(jq -c '{available, cgroupPath, samplesCount, sampledPhaseMaxima, lifetimeCgroupCounters, deltas}' "$out/${evalSystem}/cgroup-telemetry.json")"
          else
            rm -f "$tmpCgroupTelemetry"
          fi
        ) || true
      '';

  diff = callPackage ./diff.nix { };

  combine =
    {
      diffDir,
    }:
    runCommand "combined-eval"
      {
        # Don't depend on -dev outputs to reduce closure size for CI.
        nativeBuildInputs = map lib.getBin [
          jq
        ];
      }
      ''
        mkdir -p $out

        # Combine output paths from all systems
        cat ${diffDir}/*/diff.json | jq -s '
          reduce .[] as $item ({}; {
            added: (.added + $item.added),
            changed: (.changed + $item.changed),
            removed: (.removed + $item.removed),
            rebuilds: (.rebuilds + $item.rebuilds)
          })
        ' > $out/combined-diff.json

        # Combine maintainers from all systems
        cat ${diffDir}/*/maintainers.json | jq -s '
          add | group_by(.package) | map({
            key: .[0].package,
            value: map(.maintainers) | flatten | unique
          }) | from_entries
        ' > $out/maintainers.json

        mkdir -p $out/before/stats $out/before/instructions
        for d in ${diffDir}/before/*; do
          cp -r "$d"/stats-by-chunk $out/before/stats/$(basename "$d")
          if [[ -f "$d"/instructions ]]; then
            cp "$d"/instructions $out/before/instructions/$(basename "$d")
          fi
        done

        mkdir -p $out/after/stats $out/after/instructions
        for d in ${diffDir}/after/*; do
          cp -r "$d"/stats-by-chunk $out/after/stats/$(basename "$d")
          if [[ -f "$d"/instructions ]]; then
            cp "$d"/instructions $out/after/instructions/$(basename "$d")
          fi
        done
      '';

  compare = callPackage ./compare { };

  baseline =
    {
      # Whether to evaluate on a specific set of systems, by default all are evaluated
      evalSystems ? if quickTest then [ "x86_64-linux" ] else supportedSystems,
      # Output the number of assembly instructions executed during evaluation on
      # each system
      countInstructions ? false,
    }:
    symlinkJoin {
      name = "nixpkgs-eval-baseline";
      paths = map (
        evalSystem:
        singleSystem {
          inherit evalSystem countInstructions;
        }
      ) evalSystems;
    };

  full =
    {
      # Whether to evaluate on a specific set of systems, by default all are evaluated
      evalSystems ? if quickTest then [ "x86_64-linux" ] else supportedSystems,
      baseline,
      # What files have been touched? Defaults to none; use the expression below to calculate it.
      # ```
      # git diff --name-only --merge-base master HEAD \
      #   | jq --raw-input --slurp 'split("\n")[:-1]' > touched-files.json
      # ```
      touchedFilesJson ? builtins.toFile "touched-files.json" "[ ]",
      # The branch the local comparison is made against; matches the `master`
      # used in the touched-files expression above.
      baseBranch ? "master",
      # Output the number of assembly instructions executed during evaluation on
      # each system
      countInstructions ? false,
    }:
    let
      diffs = symlinkJoin {
        name = "nixpkgs-eval-diffs";
        paths = map (
          evalSystem:
          diff {
            inherit evalSystem;
            beforeDir = baseline;
            afterDir = singleSystem {
              inherit evalSystem countInstructions;
            };
          }
        ) evalSystems;
      };
      comparisonReport = compare {
        combinedDir = combine { diffDir = diffs; };
        inherit touchedFilesJson baseBranch;
      };
    in
    comparisonReport;

in
{
  inherit
    preEval
    singleSystem
    diff
    combine
    compare
    # The above three are used by separate VMs in a GitHub workflow,
    # while the below are intended for testing on a single local machine
    baseline
    full
    ;
}
