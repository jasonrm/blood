{
  description = "Blood — self-hosting systems programming language";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
  };

  outputs =
    { self, nixpkgs }:
    let
      lib = nixpkgs.lib;

      versionFile = builtins.readFile ./compiler/ir/version.blood;
      versionPart =
        part:
        let
          m = builtins.match ".*pub const BLOOD_VERSION_${part}: u16 = ([0-9]+)u16.*" versionFile;
        in
        if m == null then
          throw "flake.nix: failed to parse BLOOD_VERSION_${part} from compiler/ir/version.blood"
        else
          builtins.head m;
      version = "${versionPart "MAJOR"}.${versionPart "MINOR"}.${versionPart "PATCH"}";

      seedManifest = builtins.fromJSON (builtins.readFile ./.github/release/seed.json);
      seedTag = seedManifest.tag;
      seedVersion = lib.removePrefix "v" seedTag;

      platformForAll = {
        "x86_64-linux" = "linux-x86_64";
        "aarch64-linux" = "linux-arm64";
        "aarch64-darwin" = "macos-arm64";
      };
      platformFor = lib.filterAttrs (_: platform: seedManifest.sha256 ? ${platform}) platformForAll;
      supportedSystems = builtins.attrNames platformFor;
      forAllSystems = lib.genAttrs supportedSystems;

      bootstrapMembers =
        let
          rawLines = lib.splitString "\n" (builtins.readFile ./tools/bootstrap-members.txt);
          trimmed = map lib.trim rawLines;
        in
        builtins.filter (line: line != "" && !(lib.hasPrefix "#" line)) trimmed;

      bloodSrc = lib.fileset.toSource {
        root = ./.;
        fileset = lib.fileset.unions (
          [
            ./package.blood
            ./LICENSE
            ./UNICODE-LICENSE.txt
            ./THIRD-PARTY-NOTICES.md
            ./tools/bootstrap-members.txt
            ./tools/stage-bootstrap-ws.sh
            ./tools/check-packaged-std.sh
          ]
          ++ map (member: ./. + "/${member}") bootstrapMembers
        );
      };

      llvmToolsFor = pkgs: [
        pkgs.llvmPackages.lld
        pkgs.llvmPackages.llvm
      ];

      toolchainFor =
        pkgs:
        [ pkgs.gitMinimal ]
        ++ llvmToolsFor pkgs
        ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [
          pkgs.clangStdenv.cc.bintools
        ];

      mkPackages =
        pkgs:
        let
          lib = pkgs.lib;
          stdenv = pkgs.clangStdenv;
          system = stdenv.hostPlatform.system;
          platform =
            if stdenv.buildPlatform.system != system then
              throw "blood: cross-compilation is not supported (${stdenv.buildPlatform.system} -> ${system})"
            else
              platformFor.${system}
                or (throw "blood: unsupported system '${system}' (supported: ${lib.concatStringsSep ", " supportedSystems})");

          llvmTools = llvmToolsFor pkgs;
          runtimeTools = [ stdenv.cc ] ++ toolchainFor pkgs;

          blood-seed = pkgs.stdenvNoCC.mkDerivation {
            pname = "blood-seed";
            version = seedVersion;

            src = pkgs.fetchurl {
              url = "https://github.com/anomalyco/blood/releases/download/${seedTag}/blood-${seedVersion}-${platform}.tar.gz";
              sha256 = seedManifest.sha256.${platform};
            };

            dontUnpack = true;
            dontConfigure = true;
            dontBuild = true;
            dontStrip = true;
            dontFixup = stdenv.hostPlatform.isDarwin;
            strictDeps = true;

            nativeBuildInputs = lib.optionals stdenv.hostPlatform.isLinux [
              pkgs.autoPatchelfHook
            ];

            installPhase = ''
              runHook preInstall

              mkdir -p "$out/bin"
              tar -xzf "$src" -C "$out/bin" blood
              chmod 755 "$out/bin/blood"

              runHook postInstall
            '';

            meta = {
              description = "Pinned Blood bootstrap seed compiler from GitHub Releases";
              homepage = "https://github.com/anomalyco/blood";
              license = lib.licenses.mit;
              platforms = supportedSystems;
              mainProgram = "blood";
            };
          };

          mkStage =
            {
              pname,
              compiler,
              final ? false,
              passthru ? { },
            }:
            stdenv.mkDerivation (
              {
                inherit pname version passthru;
                src = bloodSrc;

                strictDeps = true;

                nativeBuildInputs =
                  [ compiler ]
                  ++ llvmTools
                  ++ lib.optionals final [ pkgs.makeBinaryWrapper ];

                dontConfigure = true;

                buildPhase = ''
                  runHook preBuild

                  export HOME="$TMPDIR/home"
                  export XDG_CACHE_HOME="$TMPDIR/cache"
                  mkdir -p "$HOME" "$XDG_CACHE_HOME" "$TMPDIR/out-bin"

                  sh tools/stage-bootstrap-ws.sh "$TMPDIR/bootstrap-ws" "$PWD"

                  (
                    cd "$TMPDIR/bootstrap-ws"
                    BLOOD_LTO=thin \
                      BLOOD_STD_STORE=0 \
                      BLOOD_OBJ_CACHE=0 \
                      BLOOD_DIRECT_LD=0 \
                      BLOOD_CC="${lib.getExe stdenv.cc}" \
                      blood --db "$TMPDIR/boot-db" build blood.drive.main -o "$TMPDIR/out-bin/blood"
                  )

                  runHook postBuild
                '';

                installPhase = ''
                  runHook preInstall

                  install -Dm755 "$TMPDIR/out-bin/blood" "$out/bin/blood"
                  ${lib.optionalString final ''
                    install -Dm644 LICENSE UNICODE-LICENSE.txt THIRD-PARTY-NOTICES.md -t "$out/share/doc/blood"
                  ''}

                  runHook postInstall
                '';

                meta = {
                  description = "Systems programming language with incremental checks, effects and ownership";
                  longDescription = ''
                    Blood is a pre-alpha systems programming language that compiles to
                    native code and WebAssembly.
                  '';
                  homepage = "https://github.com/anomalyco/blood";
                  changelog = "https://github.com/anomalyco/blood/releases/tag/v${version}";
                  license = lib.licenses.mit;
                  sourceProvenance = with lib.sourceTypes; [ fromSource ];
                  platforms = supportedSystems;
                  mainProgram = "blood";
                };
              }
              // lib.optionalAttrs final {
                # Wrap blood in postFixup and append std-store sealing to postFixupHooks so it runs
                # AFTER strip, patchelf, and Darwin's autoSignDarwinBinariesHook: the K2 manifest
                # hashes the exact final bytes of .blood-wrapped (and any bundled dev-runtime .so).
                preFixup = ''
                  sealStdStore() {
                    (
                      cd "$TMPDIR/bootstrap-ws"
                      BLOOD_STD_STORE=0 BLOOD_OBJ_CACHE=0 BLOOD_DIRECT_LD=0 \
                        BLOOD_CC="${lib.getExe stdenv.cc}" \
                        "$out/bin/blood" build --std-store "$out/share/blood/std-store"
                    )
                    test -s "$out/share/blood/std-store/sysroot.k2"
                  }
                  postFixupHooks+=(sealStdStore)
                '';

                postFixup = ''
                  wrapProgram "$out/bin/blood" \
                    --set-default BLOOD_CC "${lib.getExe stdenv.cc}" \
                    --suffix PATH : "${lib.makeBinPath runtimeTools}"
                '';

                doInstallCheck = true;
                installCheckPhase = ''
                  runHook preInstallCheck

                  export HOME="$TMPDIR/check-home"
                  export XDG_CACHE_HOME="$HOME/.cache"
                  mkdir -p "$HOME" "$XDG_CACHE_HOME"

                  run_clean() {
                    env -i PATH="/nonexistent" HOME="$HOME" XDG_CACHE_HOME="$XDG_CACHE_HOME" TMPDIR="$TMPDIR" \
                      "$out/bin/blood" "$@"
                  }

                  blood_ver_out=$(run_clean --version)
                  blood_ver=$(printf '%s\n' "$blood_ver_out" | head -n 1)
                  echo "built: $blood_ver"
                  case "$blood_ver" in
                    "blood ${version}"|"blood ${version} "*) ;;
                    *) echo "unexpected blood --version: $blood_ver" >&2; exit 1 ;;
                  esac

                  sh tools/check-packaged-std.sh "$out/bin/blood"

                  smoke="$TMPDIR/smoke"
                  mkdir -p "$smoke"
                  printf 'Package { name: "smoke" }\n' > "$smoke/package.blood"
                  cat > "$smoke/main.blood" <<'EOF'
                  namespace smoke

                  pub fn answer() -> str {
                      "ok\n"
                  }

                  pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError } {
                      std.sys.Stdio.write_out(answer())?
                  }

                  test "checks answer" {
                      assert answer() == "ok\n"
                  }
                  EOF

                  (
                    cd "$smoke"
                    run_clean check
                    run_clean test
                    run_clean build smoke.main -o smoke
                    out_text=$(./smoke)
                    test "$out_text" = "ok"
                  )

                  runHook postInstallCheck
                '';
              }
            );

          blood-stage1 = mkStage {
            pname = "blood-stage1";
            compiler = blood-seed;
          };

          blood-stage2 = mkStage {
            pname = "blood-stage2";
            compiler = blood-stage1;
          };

          blood = mkStage {
            pname = "blood";
            compiler = blood-stage2;
            final = true;
            passthru = {
              seed = blood-seed;
              stage1 = blood-stage1;
              stage2 = blood-stage2;
            };
          };
        in
        {
          inherit blood;
          default = blood;
        };
    in
    {
      overlays.default = final: _prev: {
        inherit (mkPackages final) blood;
        buildBloodPackage = final.callPackage ./nix/build-blood-package.nix { };
      };

      packages = forAllSystems (system: mkPackages nixpkgs.legacyPackages.${system});

      checks = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system}.extend self.overlays.default;
          blood = self.packages.${system}.blood;
        in
        {
          blood = assert pkgs.blood.drvPath == blood.drvPath; blood;

          buildBloodPackage = pkgs.buildBloodPackage {
            pname = "blood-builder-smoke";
            version = "0.1.0";
            src = pkgs.runCommand "blood-builder-smoke-src" { } ''
              mkdir -p "$out"
              cat > "$out/package.blood" <<'EOF'
              Package {
                  name: "smoke"
                  version: "0.1.0"
                  entry: "smoke.main"
              }
              EOF
              cat > "$out/main.blood" <<'EOF'
              namespace smoke

              pub fn answer() -> str {
                  "ok\n"
              }

              pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError } {
                  std.sys.Stdio.write_out(answer())?
              }

              test "checks answer" {
                  assert answer() == "ok\n"
              }
              EOF
            '';
            postCheck = ''
              touch "$TMPDIR/blood-checked"
            '';
            doInstallCheck = true;
            installCheckPhase = ''
              runHook preInstallCheck
              test -f "$TMPDIR/blood-checked"
              out_text=$("$out/bin/blood-builder-smoke")
              test "$out_text" = "ok"
              runHook postInstallCheck
            '';
          };
        }
      );

      devShells = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          # Uses the pinned bootstrap seed so `nix develop` opens immediately without
          # triggering the 3-stage compiler build on checkout edits.
          default = (pkgs.mkShell.override { stdenv = pkgs.clangStdenv; }) {
            packages = [ self.packages.${system}.blood.seed ] ++ toolchainFor pkgs;
          };
        }
      );
    };
}
