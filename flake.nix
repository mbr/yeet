{
  description = "An alternative command-line client for Rustypaste";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      treefmt-nix,
    }:
    let
      forEachSystem = nixpkgs.lib.genAttrs [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-darwin"
        "x86_64-linux"
      ];
      treefmt = forEachSystem (
        system:
        (treefmt-nix.lib.evalModule nixpkgs.legacyPackages.${system} {
          projectRootFile = "flake.nix";
          programs = {
            nixfmt.enable = true;
            ruff-format.enable = true;
            rustfmt = {
              enable = true;
              edition = "2024";
            };
            prettier.enable = true;
          };
        }).config.build
      );
    in
    {
      packages = forEachSystem (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        rec {
          yeet = pkgs.callPackage ./package.nix { };
          zipserve = pkgs.callPackage ./zipserve/package.nix { };
          default = yeet;
        }
      );

      nixosModules = {
        rustypaste = ./nix/rustypaste.nix;
        zipserve = ./zipserve/module.nix;
      };

      homeManagerModules = {
        yeet = import ./home-manager.nix;
        default = self.homeManagerModules.yeet;
      };

      checks = forEachSystem (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          formatting = treefmt.${system}.check self;
          client =
            pkgs.runCommand "yeet-tests"
              {
                nativeBuildInputs = [
                  pkgs.python3
                  self.packages.${system}.default
                ];
              }
              ''
                cp ${./yeet.py} yeet.py
                cp ${./test_yeet.py} test_yeet.py
                python3 -m unittest
                yeet --help > "$out"
              '';
        }
        // nixpkgs.lib.optionalAttrs pkgs.stdenv.isLinux {
          rustypaste = import ./nix/tests/rustypaste.nix { inherit pkgs; };
          caddy = import ./nix/tests/caddy.nix { inherit pkgs; };
          zipserve = import ./zipserve/test.nix { inherit pkgs; };
        }
      );

      formatter = forEachSystem (system: treefmt.${system}.wrapper);
    };
}
