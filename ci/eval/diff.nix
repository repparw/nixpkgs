{
  lib,
  runCommand,
  python3,
}:

{
  beforeDir,
  afterDir,
  evalSystem,
}:

let
  # Usually we expect a derivation, but when evaluating in multiple separate steps, we pass
  # nix store paths around. These need to be turned into (fake) derivations again to track
  # dependencies properly.
  # We use two steps for evaluation, because we compare results from two different checkouts.
  # CI additionalls spreads evaluation across multiple workers.
  before = if lib.isDerivation beforeDir then beforeDir else lib.toDerivation beforeDir;
  after = if lib.isDerivation afterDir then afterDir else lib.toDerivation afterDir;
in
runCommand "diff"
  {
    # Don't depend on -dev outputs to reduce closure size for CI.
    nativeBuildInputs = map lib.getBin [
      python3
    ];
  }
  ''
    mkdir -p $out/${evalSystem}

    cp -r --no-preserve=mode ${before} $out/before
    cp -r --no-preserve=mode ${after} $out/after
    # JSON files are processed below explicitly, so avoid copying over
    # the source files to keep the artifacts smaller.
    find $out/before $out/after -iname '*.json' -delete

    python3 ${./diff.py} \
      ${before}/${evalSystem}/paths.json \
      ${after}/${evalSystem}/paths.json \
      ${after}/${evalSystem}/meta.json \
      $out/${evalSystem}/diff.json \
      $out/${evalSystem}/maintainers.json
  ''
