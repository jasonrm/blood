{
  lib,
  clangStdenv,
  blood,
  git,
  cacert,
}:

let
  fodPassThroughAttrs = [
    "sourceRoot"
    "setSourceRoot"
    "unpackPhase"
    "preUnpack"
    "postUnpack"
    "dontPatch"
    "patches"
    "patchFlags"
    "patchPhase"
    "prePatch"
    "postPatch"
    "stripRoot"
  ];

  customAttrs = [
    "entry"
    "binaryName"
    "binaries"
    "buildRoot"
    "depsHash"
    "bloodDeps"
    "bloodBuildFlags"
    "bloodTestFlags"
  ];

  validBinName =
    name: name != "" && name != "." && name != ".." && !(lib.hasInfix "/" name);
in
{
  pname,
  version,
  src,
  entry ? null,
  binaryName ? pname,
  binaries ? null,
  buildRoot ? ".",
  depsHash ? null,
  bloodDeps ? null,
  bloodBuildFlags ? [ ],
  bloodTestFlags ? [ ],
  doCheck ? true,
  ...
}@args:

assert lib.assertMsg (
  binaries == null || entry == null
) "buildBloodPackage: set at most one of 'entry' or 'binaries'";
assert lib.assertMsg (
  binaries == null || binaries != { }
) "buildBloodPackage: 'binaries' must be a non-empty attrset";
assert lib.assertMsg (
  bloodDeps == null || depsHash == null
) "buildBloodPackage: set at most one of 'depsHash' or 'bloodDeps'";

let
  targets =
    if binaries != null then
      binaries
    else
      {
        ${binaryName} = entry;
      };

  invalidBinNames = builtins.filter (name: !(validBinName name)) (builtins.attrNames targets);

  fodExtra = lib.intersectAttrs (lib.genAttrs fodPassThroughAttrs (_: null)) args;

  fetchedDeps =
    if bloodDeps != null then
      bloodDeps
    else if depsHash != null then
      clangStdenv.mkDerivation (
        fodExtra
        // {
          name = "${pname}-${version}-blood-deps";
          inherit src;

          strictDeps = true;

          nativeBuildInputs = [
            blood
            git
            cacert
          ];

          dontConfigure = true;
          dontInstall = true;
          dontFixup = true;

          outputHashAlgo = null;
          outputHash = depsHash;
          outputHashMode = "recursive";

          buildPhase = ''
            runHook preBuild

            export HOME="$TMPDIR/home"
            export XDG_CACHE_HOME="$TMPDIR/cache"
            export SSL_CERT_FILE="${cacert}/etc/ssl/certs/ca-bundle.crt"
            export GIT_SSL_CAINFO="$SSL_CERT_FILE"
            mkdir -p "$HOME" "$XDG_CACHE_HOME" "$out"

            (
              cd ${lib.escapeShellArg buildRoot}
              if [ ! -f package.lock ]; then
                echo "buildBloodPackage: package.lock is missing in $PWD (run 'blood pkg lock')" >&2
                exit 1
              fi
              BLOOD_PKG_CACHE="$out" blood pkg fetch
            )

            # Strip non-deterministic bare git mirrors, compiler-keyed FFI symbol caches,
            # and lockfiles; Blood's content-addressed trees and receipts suffice offline.
            chmod -R u+rwX "$out"
            rm -rf "$out/git" "$out/ffi-symbols" "$out"/*.lock

            runHook postBuild
          '';
        }
      )
    else
      null;

  buildCommands = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (
      name: targetEntry:
      "blood --db \"$BLOOD_DB\" build ${lib.escapeShellArgs (bloodBuildFlags ++ lib.optional (targetEntry != null) targetEntry)} -o \"$BLOOD_OUT/bin/\"${lib.escapeShellArg name}"
    ) targets
  );

  installCommands = lib.concatStringsSep "\n" (
    map (
      name:
      "install -Dm755 \"$BLOOD_OUT/bin/\"${lib.escapeShellArg name} \"$out/bin/\"${lib.escapeShellArg name}"
    ) (builtins.attrNames targets)
  );

  baseArgs = removeAttrs args customAttrs;
in
assert lib.assertMsg (
  invalidBinNames == [ ]
) "buildBloodPackage: invalid binary name(s): ${lib.concatStringsSep ", " invalidBinNames}";
clangStdenv.mkDerivation (
  baseArgs
  // {
    inherit doCheck;
    strictDeps = args.strictDeps or true;
    dontConfigure = args.dontConfigure or true;

    nativeBuildInputs = [ blood ] ++ (args.nativeBuildInputs or [ ]);

    preConfigurePhases = [ "bloodSetupPhase" ] ++ (args.preConfigurePhases or [ ]);

    bloodSetupPhase = ''
      export HOME="$TMPDIR/home"
      export XDG_CACHE_HOME="$TMPDIR/cache"
      export BLOOD_DB="$TMPDIR/blood-db"
      export BLOOD_OUT="$TMPDIR/blood-out"
      export BLOOD_OBJ_CACHE=0
      export BLOOD_DIRECT_LD=0
      export BLOOD_CC="${lib.getExe clangStdenv.cc}"
      mkdir -p "$HOME" "$XDG_CACHE_HOME" "$BLOOD_OUT/bin"

      ${
        if fetchedDeps != null then
          ''
            export BLOOD_PKG_CACHE="${fetchedDeps}"
            (
              cd ${lib.escapeShellArg buildRoot}
              blood pkg fetch --offline
            )
          ''
        else
          ''
            export BLOOD_PKG_CACHE="$TMPDIR/pkg-cache"
            mkdir -p "$BLOOD_PKG_CACHE"
          ''
      }
    '';

    buildPhase =
      args.buildPhase or ''
        runHook preBuild

        (
          cd ${lib.escapeShellArg buildRoot}
          ${buildCommands}
        )

        runHook postBuild
      '';

    checkPhase =
      args.checkPhase or ''
        runHook preCheck

        (
          cd ${lib.escapeShellArg buildRoot}
          blood --db "$BLOOD_DB" test ${lib.escapeShellArgs bloodTestFlags}
        )

        runHook postCheck
      '';

    installPhase =
      args.installPhase or ''
        runHook preInstall

        ${installCommands}

        runHook postInstall
      '';

    passthru =
      (lib.optionalAttrs (fetchedDeps != null) { bloodDeps = fetchedDeps; })
      // (args.passthru or { });

    meta = (lib.optionalAttrs (binaries == null) { mainProgram = binaryName; }) // (args.meta or { });
  }
)
