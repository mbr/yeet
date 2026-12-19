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
      ./src
      ./skills/yeet/SKILL.md
    ];
  };
  cargoLock.lockFile = ./Cargo.lock;

  postInstall = ''
    install -Dm644 skills/yeet/SKILL.md "$out/share/skills/yeet/SKILL.md"
  '';

  meta = {
    inherit (manifest) description;
    mainProgram = manifest.name;
    platforms = lib.platforms.unix;
  };
}
