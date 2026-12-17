{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.yeet;
in
{
  options.programs.yeet = {
    enable = lib.mkEnableOption "yeet, an alternative Rustypaste client";
    server = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "https://paste.example.org";
      description = "Rustypaste base URL. Leave unset to manage `yeet/config.toml` yourself.";
    };
    prettyUrls = lib.mkEnableOption "pretty links on servers that rewrite random filename suffixes";
    skill.enable = lib.mkEnableOption "the `yeet` agent skill in `~/.agents/skills/yeet`";
    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ./package.nix { };
      description = "The `yeet` package to install.";
    };
    tokenFile = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "/.+");
      default = null;
      example = "/run/secrets/yeet";
      description = ''
        Absolute path to an existing token file, as a string. Home Manager
        links it to `yeet/token` under the XDG config directory without
        copying its contents into the Nix store. Leave unset to manage
        `yeet/token` yourself.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [ cfg.package ];
    assertions = [
      {
        assertion = !cfg.prettyUrls || cfg.server != null;
        message = "Set programs.yeet.server to use programs.yeet.prettyUrls.";
      }
    ];
    xdg.configFile."yeet/config.toml" = lib.mkIf (cfg.server != null) {
      source = (pkgs.formats.toml { }).generate "yeet-config.toml" {
        inherit (cfg) server;
        pretty_urls = cfg.prettyUrls;
      };
    };
    home.file.".agents/skills/yeet/SKILL.md" = lib.mkIf cfg.skill.enable {
      source = ./skills/yeet/SKILL.md;
    };
    xdg.configFile."yeet/token" = lib.mkIf (cfg.tokenFile != null) {
      source = config.lib.file.mkOutOfStoreSymlink cfg.tokenFile;
    };
  };
}
