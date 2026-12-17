{
  lib,
  runCommand,
  makeWrapper,
  python3,
  curl,
  qrencode,
}:
runCommand "yeet"
  {
    nativeBuildInputs = [ makeWrapper ];
    buildInputs = [ python3 ];
    meta.mainProgram = "yeet";
  }
  ''
    install -Dm755 ${./yeet.py} "$out/bin/yeet"
    install -Dm644 ${./skills/yeet/SKILL.md} "$out/share/skills/yeet/SKILL.md"
    patchShebangs --host "$out/bin/yeet"
    wrapProgram "$out/bin/yeet" \
      --prefix PATH : ${
        lib.makeBinPath [
          curl
          qrencode
        ]
      }
  ''
