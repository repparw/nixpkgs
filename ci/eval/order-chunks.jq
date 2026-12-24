# Order fixed-size pre-eval chunks by expected evaluation weight.
#
# Keeping the original fixed-size chunk boundaries preserves nix-env's
# per-process deduplication of shared derivations so diff.nix does not report
# false package diffs. Ordering whole chunks by prefix weight starts the
# heaviest chunk immediately (reducing tail latency) while interleaving heavy
# and light chunks across `$cores` workers (reducing concurrent peak RSS).
#
# Inputs:
#   .paths: ordered array of attribute path arrays (from ci/eval/pre-eval.nix)
#   $chunkSize: fixed number of attributes per chunk (integer > 0)
#   $cores: number of parallel workers (integer >= 1)
#
# Output:
#   Zero-padded chunk IDs matching `seq -w 0 (chunkCount - 1)`, one per line
#   when invoked with `jq -r`.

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

def interleave($sorted; $c):
  if $c <= 1 or ($sorted | length) <= 2 then
    $sorted
  else
    {
      lo: 0,
      hi: (($sorted | length) - 1),
      out: []
    }
    | until(.lo > .hi;
        if (.hi - .lo + 1) <= $c then
          # Final wave: emit remaining chunks heaviest-first so the lightest finishes last.
          .out += $sorted[.lo : (.hi + 1)]
          | .lo = .hi + 1
        else
          # Emit 1 heavy chunk followed by ($c - 1) lightest chunks.
          .out += [$sorted[.lo]]
          | .lo += 1
          | reduce range(0; $c - 1) as $_ (.;
              if .lo <= .hi then
                .out += [$sorted[.hi]] | .hi -= 1
              else
                .
              end
            )
        end
      )
    | .out
  end;

(if ($cores | type) == "number" and $cores >= 1 then ($cores | floor) else 1 end) as $workers
| .paths as $paths
| ($paths | length) as $n
| if $n == 0 then
    empty
  else
    ((($n - 1) - (($n - 1) % $chunkSize)) / $chunkSize + 1) as $chunkCount
    | (((($chunkCount - 1) | tostring)) | length) as $width
    | [
        range(0; $chunkCount) as $c
        | ($c * $chunkSize) as $start
        | (if ($start + $chunkSize) < $n then ($start + $chunkSize) else $n end) as $end
        | {
            idx: $c,
            weight: (reduce range($start; $end) as $i (0; . + ($paths[$i] | attr_weight)))
          }
      ]
    | sort_by([-.weight, .idx])
    | interleave(.; $workers)
    | .[].idx | pad_id($width)
  end
