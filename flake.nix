{
  description = "Miser: An economical implementation of Common lisp.";

  inputs = {
    flake-parts.url = "github:hercules-ci/flake-parts";
    treefmt-nix.url = "github:numtide/treefmt-nix";
    treefmt-nix.inputs.nixpkgs.follows = "nixpkgs";
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    asdf = {
      url = "git+https://gitlab.common-lisp.net/asdf/asdf.git?rev=91dacfd325022892be7e7dd9499bf1ccfa69cd25";
      flake = false;
    };
  };

  outputs =
    inputs@{ flake-parts, ... }:

    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
        "x86_64-darwin"
      ];
      imports = [ inputs.treefmt-nix.flakeModule ];

      # A temporary measure until the packages are all supported properly.
      # In another flake, when you use cl-nix-lite via flake-parts,
      # configure the cl-nix-lite module like so:
      #   cl-nix-lite = {
      #     enable = true;
      #     setPkgs = true;
      #     packages = inputs.miser.overlays.cl-nix-lite;
      #   };
      flake.overlays.cl-nix-lite = import ./patched-packages.nix;
      perSystem =
        {
          config,
          self',
          inputs',
          pkgs,
          lib,
          system,
          ...
        }:
        {
          treefmt.programs.nixfmt.enable = true;
          treefmt.programs.nixfmt.strict = true;

          packages.libffi = pkgs.libffiReal.overrideAttrs (old: rec {
            version = "3.4.8";
            src = builtins.fetchurl {
              url = "https://github.com/libffi/libffi/releases/download/v${version}/libffi-${version}.tar.gz";
              sha256 = "bc9842a18898bfacb0ed1252c4febcc7e78fa139fd27fdc7a3e30d9d9356119b";
            };

            patches = [ ];
            outputs = [ "out" "dev" ];
            # Checks take forever.
            doCheck = false;

            configureFlags = old.configureFlags ++ [
              "--disable-shared"
              "--enable-static"
              "--disable-docs"
              "--disable-multi-os-directory"
              "--enable-portable-binary"
              "--with-pic"
            ];
          });

          packages.asdf = pkgs.stdenvNoCC.mkDerivation {
            name = "asdf";
            src = inputs.asdf;
            nativeBuildInputs = [
              pkgs.gnumake
              config.packages.miser
            ];

            buildPhase = ''
              make
              patch -p1 -d "build" < ${./tests/bench/deps/asdf/miser.patch}
              ${lib.getExe config.packages.miser} --eval '(compile-file "build/asdf.lisp" :output-file (merge-pathnames "build/asdf.tape"))'
            '';

            installPhase = ''
              mkdir -p $out/modules/
              cp build/asdf.tape $out/modules/
            '';
          };

          packages.miser =
            let
              readEnv =
                file:
                lib.pipe file [
                  builtins.readFile
                  (lib.splitString "\n")
                  (map (builtins.match "([A-Za-z_][A-Za-z0-9_]*)=([^\r]*)\r?"))
                  (builtins.filter (m: m != null))
                  (map (m: lib.nameValuePair (builtins.elemAt m 0) (builtins.elemAt m 1)))
                  builtins.listToAttrs
                ];

              jit = readEnv ./tools/sljit.mk;
              sljit = builtins.fetchurl {
                url = "https://github.com/zherczeg/sljit/archive/${jit.SLJIT_REV}.tar.gz";
                sha256 = jit.SLJIT_SHA256;
              };
            in
            pkgs.stdenv.mkDerivation {
              name = "miser";
              src = lib.cleanSource ./.;
              nativeBuildInputs = with pkgs; [
                sbcl
                config.packages.libffi
              ];

              preBuild = ''
                mkdir -p build
                tar -xzf ${sljit} -C build sljit-${jit.SLJIT_REV}/sljit_src sljit-${jit.SLJIT_REV}/LICENSE
              '';

              buildPhase = ''
                runHook preBuild
                make release
                runHook postBuild
              '';

              installPhase = ''
                runHook preInstall
                mkdir -p $out/bin/
                cp -R build/* $out/bin
                runHook postInstall
              '';

              meta = {
                description = "An economical implementation of Common Lisp.";
                homepage = "https://github.com/coalton-lang/miser";
                platforms = [
                  "i686-linux"
                  "x86_64-linux"
                  "aarch64-linux"
                  "x86_64-darwin"
                  "aarch64-darwin"
                  "x86_64-windows"
                  "aarch64-windows"
                ];
                mainProgram = "miser";
              };
              passthru = {
                withTapes =
                  tapes:
                  let
                    deps = [ config.packages.miser ] ++ tapes;
                    name = (lib.concatMapStringsSep "_" (x: x.name) deps);
                  in
                  pkgs.runCommand name { } ''
                    mkdir -p $out
                    cp -r ${config.packages.miser}/* $out/
                    chmod +w $out/bin/modules
                    ${lib.concatMapStringsSep "\n" (tape: "cp ${tape}/modules/* $out/bin/modules/") (
                      builtins.tail deps
                    )}
                  ''
                  // {
                    meta.mainProgram = "miser";
                  };
              };
            };

          packages.miser-asdf = (config.packages.miser.withTapes [ config.packages.asdf ]);
        };
    };
}
