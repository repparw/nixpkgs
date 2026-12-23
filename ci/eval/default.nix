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
        system=$2
        myChunk=$3
        outputDir=$4
        preEvalFile=$5
        passName=$(basename "$outputDir")

        # Default is 5, higher values effectively disable the warning.
        # This randomly breaks Eval.
        export GC_LARGE_ALLOC_WARN_INTERVAL=1000

        export NIX_SHOW_STATS=1
        export NIX_SHOW_STATS_PATH="$outputDir/stats/$myChunk"
        echo "Chunk $myChunk ($passName) on $system start [$(date +%s)]"
        set +e
        command time -o "$outputDir/timestats/$myChunk" \
          -f "Chunk $myChunk ($passName) on $system done [%MKB max resident, %Es elapsed] %C" \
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
        cat "$outputDir/stderr/$myChunk"
        cat "$outputDir/timestats/$myChunk"
        if (( exitCode != 0 )); then
          echo "Evaluation failed with exit code $exitCode"
          # This immediately halts all xargs processes
          kill $PPID
          exit "$exitCode"
        elif [[ -s "$outputDir/stderr/$myChunk" ]]; then
          echo "Nixpkgs on $system evaluated with warnings, aborting"
          kill $PPID
          exit 1
        fi

        # Extract compact per-chunk paths and meta JSON after nix-env has exited
        # so the two processes never overlap in memory within a worker slot.
        jqStartEpoch=$(date +%s)
        if ! jq -c 'map_values(.outputs)' "$outputDir/result/$myChunk" > "$outputDir/paths/$myChunk" \
          || ! jq -c 'map_values(.meta)' "$outputDir/result/$myChunk" > "$outputDir/meta/$myChunk"; then
          echo "JSON extraction failed for chunk $myChunk ($passName) on $system"
          kill $PPID
          exit 1
        fi
        rm "$outputDir/result/$myChunk"
        echo "Chunk $myChunk ($passName) on $system jq done [$(( $(date +%s) - jqStartEpoch ))s elapsed]"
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

        # Record and print stats on free memory and swap in the background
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
            sleep 4
          done
        ) &

        prepareEvalPass() {
          local chunkOutputDir=$1
          local preEvalFile=$2
          local attrCountVar=$3
          local chunkCountVar=$4
          local seqEndVar=$5

          local attrCount
          attrCount=$(jq '.paths | length' "$preEvalFile")
          echo "Attribute count: $attrCount"
          echo "Chunk size: $chunkSize"
          # Same as `attrCount / chunkSize` but rounded up
          local chunkCount=$(( (attrCount - 1) / chunkSize + 1 ))
          echo "Chunk count: $chunkCount"

          local seq_end=$(( chunkCount - 1 ))
          ${lib.optionalString quickTest ''
            seq_end=0
          ''}

          mkdir -p "$chunkOutputDir"/{result,paths,meta,stats,timestats,stderr}

          printf -v "$attrCountVar" '%s' "$attrCount"
          printf -v "$chunkCountVar" '%s' "$chunkCount"
          printf -v "$seqEndVar" '%s' "$seq_end"
        }

        emitChunkJobs() {
          local chunkOutputDir=$1
          local preEvalFile=$2
          local seq_end=$3
          local chunk
          for chunk in $(seq -w 0 "$seq_end"); do
            printf '%s %s %s\n' "$chunk" "$chunkOutputDir" "$preEvalFile"
          done
        }

        # Concatenate compact single-line JSON objects ("{...}\n") in deterministic order.
        # Empty objects ("{}\n") are skipped so no leading or double commas are emitted.
        mergeJsonObjects() {
          local outFile=$1
          shift
          local first=1
          local f size rc
          {
            printf '{'
            for f in "$@"; do
              [[ -f "$f" ]] || continue
              size=$(wc -c < "$f")
              # Skip empty objects ("{}\n" is 3 bytes)
              if (( size <= 3 )); then
                continue
              fi
              if (( first )); then
                first=0
              else
                printf ','
              fi
              # Strip leading '{' (1 byte) and trailing '}\n' (2 bytes)
              rc=0
              tail -c +2 "$f" | head -c $(( size - 3 )) || rc=$?
              # Ignore SIGPIPE (141) from tail when head closes the pipe after reading size - 3 bytes
              if (( rc != 0 && rc != 141 )); then
                return "$rc"
              fi
            done
            printf '}\n'
          } > "$outFile"
        }

        chunkOutputDirs=$(mktemp -d)

        # Preparation for the second eval
        preEvalPrepStartEpoch=$(date +%s)
        disallowedAttributesPreEvalFile=$(mktemp)
        jq '{
          paths: (.attrPathsDisallowedForInternalUse | map(.attrPath)),
          attrPathsDisallowedForInternalUse: []
        }' ${preEvalFile} > "$disallowedAttributesPreEvalFile"
        echo "Prepared disallowed pre-eval file [$(( $(date +%s) - preEvalPrepStartEpoch ))s elapsed]"

        echo "Preparing the internally allowed attributes"
        prepareEvalPass "$chunkOutputDirs"/allowed ${preEvalFile} allowedAttrCount allowedChunkCount allowedSeqEnd
        echo "Preparing the internally disallowed attributes"
        prepareEvalPass "$chunkOutputDirs"/disallowed "$disallowedAttributesPreEvalFile" disallowedAttrCount disallowedChunkCount disallowedSeqEnd

        runAllowedChunks() {
          emitChunkJobs "$chunkOutputDirs"/allowed "${preEvalFile}" "$allowedSeqEnd" |
            xargs -n 3 -P"$cores" \
              ${singleChunk} "$chunkSize" "$evalSystem"
        }

        runDisallowedChunks() {
          emitChunkJobs "$chunkOutputDirs"/disallowed "$disallowedAttributesPreEvalFile" "$disallowedSeqEnd" |
            xargs -n 3 -P"$cores" \
              ${singleChunk} "$chunkSize" "$evalSystem"
        }

        runQueuedChunks() {
          {
            emitChunkJobs "$chunkOutputDirs"/allowed "${preEvalFile}" "$allowedSeqEnd"
            emitChunkJobs "$chunkOutputDirs"/disallowed "$disallowedAttributesPreEvalFile" "$disallowedSeqEnd"
          } |
            xargs -n 3 -P"$cores" \
              ${singleChunk} "$chunkSize" "$evalSystem"
        }

        startEpoch=$(date +%s)

        # The first eval evaluates only attributes that are not disallowed for internal Nixpkgs use, ensuring that they don't depend on disallowed attributes
        # Because the first eval doesn't evaluate the disallowed attributes themselves, but we still want to check that they don't fail evaluation, we evaluate them separately in a second eval
        # The reason we need two evals is because we want disallowed attributes to be able to depend on other disallowed attributes, which inherently needs a separate Nixpkgs instantiation
        # And while we could interleave that instantiation into a single eval, that would ~double memory usage for all chunks, while doing it separately doesn't
        if [[ -n "$countInstructions" ]]; then
          echo "Evaluating the internally allowed attributes (counting instructions) [$(date +%s)]"
          export chunkOutputDirs allowedSeqEnd cores chunkSize evalSystem
          export -f emitChunkJobs runAllowedChunks
          perf stat \
            --event instructions:u --field-separator , --output "$chunkOutputDirs"/allowed/perf-output-file \
            bash -c runAllowedChunks
          cat "$chunkOutputDirs"/allowed/perf-output-file | tail -n 1 | cut -d, -f1 > "$chunkOutputDirs"/allowed/instructions
          rm "$chunkOutputDirs"/allowed/perf-output-file

          echo "Evaluating the internally disallowed attributes [$(date +%s)]"
          runDisallowedChunks
        else
          # Queue disallowed chunks behind allowed chunks in a single xargs worker pool
          # so disallowed evaluation starts automatically as allowed workers enter their tail,
          # while capping active workers at $cores.
          echo "Evaluating the internally allowed and disallowed attributes [$(date +%s)]"
          runQueuedChunks
        fi

        if (( chunkSize * allowedChunkCount != allowedAttrCount )); then
          # A final incomplete chunk would mess up the stats, don't include it
          rm -f "$chunkOutputDirs"/allowed/stats/"$allowedSeqEnd"
        fi

        echo $(( $(date +%s) - startEpoch )) > "$out/${evalSystem}/total-time"

        # We only use the stats from the allowed attrs eval, because the disallowed attrs are generally not even a full chunk
        cp -r "$chunkOutputDirs"/allowed/stats $out/${evalSystem}/stats-by-chunk
        if [[ -f "$chunkOutputDirs"/allowed/instructions ]]; then
          cp "$chunkOutputDirs"/allowed/instructions $out/${evalSystem}/instructions
        fi

        # Merge per-chunk paths and meta JSON in parallel using deterministic C-locale ordering
        # (allowed chunks followed by disallowed chunks).
        mergeStartEpoch=$(date +%s)
        (
          export LC_ALL=C
          mergeJsonObjects "$out/${evalSystem}/paths.json" "$chunkOutputDirs"/allowed/paths/* "$chunkOutputDirs"/disallowed/paths/*
        ) &
        mergePathsPid=$!
        (
          export LC_ALL=C
          mergeJsonObjects "$out/${evalSystem}/meta.json" "$chunkOutputDirs"/allowed/meta/* "$chunkOutputDirs"/disallowed/meta/*
        ) &
        mergeMetaPid=$!
        wait "$mergePathsPid"
        wait "$mergeMetaPid"
        echo "Merged paths.json and meta.json [$(( $(date +%s) - mergeStartEpoch ))s elapsed]"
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
