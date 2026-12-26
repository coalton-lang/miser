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
        let
          miser-for =
            targetPkgs:
            lib.makeScope targetPkgs.newScope (self: {
              libffi = self.callPackage ./nix/libffi.nix { };
              miser = self.callPackage ./nix/miser.nix {
                # Ensure sbcl is never built statically.
                sbcl = pkgs.sbcl;
              };
              asdf = self.callPackage ./nix/asdf.nix { asdfSrc = inputs.asdf; };
              miser-asdf = self.callPackage ./nix/miser-asdf.nix { };
            });
        in
        {
          treefmt.programs.nixfmt.enable = true;
          treefmt.programs.nixfmt.strict = true;

          packages.miser = (miser-for pkgs).miser;
          packages.miser-asdf = (miser-for pkgs).miser-asdf;
          packages.miser-static = (miser-for pkgs.pkgsStatic).miser;
          packages.miser-asdf-static = (miser-for pkgs.pkgsStatic).miser-asdf;
        };
    };
}
