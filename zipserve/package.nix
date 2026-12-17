{ lib, rustPlatform }:
let
  manifest = (lib.importTOML ./Cargo.toml).package;
in
rustPlatform.buildRustPackage {
  pname = manifest.name;
  inherit (manifest) version;

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./Cargo.toml
      ./Cargo.lock
      ./LICENSE-APACHE
      ./LICENSE-MIT
      ./src
    ];
  };
  cargoLock.lockFile = ./Cargo.lock;

  postInstall = ''
    install -Dm644 -t "$out/share/licenses/zipserve" LICENSE-APACHE LICENSE-MIT
  '';

  meta = {
    inherit (manifest) description;
    mainProgram = manifest.name;
    license = [
      lib.licenses.mit
      lib.licenses.asl20
    ];
    platforms = lib.platforms.unix;
  };
}
