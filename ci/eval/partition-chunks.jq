# Partition pre-eval attribute paths into contiguous, prefix-preserving chunks
# weighted by expected evaluation memory footprint.
#
# Inputs:
#   .paths: ordered array of attribute path arrays (from ci/eval/pre-eval.nix)
#   $chunkSize: target weighted budget per chunk (integer, e.g. 5000 or 8000)
#
# Output:
#   Array of { id, start, length, weight } objects where:
#   - slices are contiguous, non-overlapping, and cover 0..(paths|length)-1
#   - weights use fixed-point integer scale 10 (10 == 1.0 baseline attribute)
#   - id is zero-padded to match `seq -w 0 (chunkCount - 1)`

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

($chunkSize * 10) as $budget
| .paths as $paths
| ($paths | length) as $n
| if $n == 0 then
    []
  else
    (
      reduce range(0; $n) as $i (
        { chunks: [], start: 0, len: 0, acc: 0 };
        ($paths[$i] | attr_weight) as $w
        | if .len > 0 and (.acc + $w > $budget) then
            {
              chunks: (.chunks + [{ start: .start, length: .len, weight: .acc }]),
              start: $i,
              len: 1,
              acc: $w
            }
          else
            .len += 1 | .acc += $w
          end
      )
      | .chunks + [{ start: .start, length: .len, weight: .acc }]
    )
    # Merge a tiny trailing remainder (< 15% of budget) into the penultimate chunk
    # to avoid spawning a whole nix-env process for a handful of attributes and
    # to keep chunk counts stable across small PRs.
    | if length > 1 and (.[-1].weight * 100 < $budget * 15) then
        .[0:-2] + [{
          start: .[-2].start,
          length: (.[-2].length + .[-1].length),
          weight: (.[-2].weight + .[-1].weight)
        }]
      else
        .
      end
    | (((length - 1) | tostring) | length) as $width
    | to_entries
    | map({
        id: (.key | pad_id($width)),
        start: .value.start,
        length: .value.length,
        weight: .value.weight
      })
  end
