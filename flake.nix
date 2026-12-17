{
  description = "An alternative command-line client for Rustypaste";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  outputs =
    { self, nixpkgs }:
    let
      forEachSystem = nixpkgs.lib.genAttrs [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-darwin"
        "x86_64-linux"
      ];
    in
    {
      packages = forEachSystem (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        rec {
          yeet = pkgs.callPackage ./package.nix { };
          default = yeet;
        }
      );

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
      );

      formatter = forEachSystem (system: nixpkgs.legacyPackages.${system}.nixfmt);
    };
}
