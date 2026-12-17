{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.rustypaste;
  format = pkgs.formats.toml { };
  checkTokens = pkgs.writeText "check-rustypaste-tokens.py" ''
    """Reject credentials that Rustypaste would treat as having no tokens."""
    import sys
    from pathlib import Path

    try:
        valid = any(line.strip() for line in Path(sys.argv[1]).read_text(encoding="utf-8").splitlines())
    except (OSError, UnicodeError):
        valid = False
    if not valid:
        sys.exit("Rustypaste credential must contain a readable, nonblank UTF-8 token")
  '';
in
{
  imports = [ ./caddy.nix ];

  options.services.rustypaste = {
    enable = lib.mkEnableOption "Rustypaste file uploads";
    package = lib.mkPackageOption pkgs "rustypaste" { };
    settings = lib.mkOption {
      default = { };
      description = ''
        Rustypaste configuration serialized as TOML. This is stored publicly
        in the Nix store; use `authTokensFile` and `deleteTokensFile` for secrets.
      '';
      type = lib.types.submodule {
        freeformType = format.type;
        options.server = lib.mkOption {
          default = { };
          description = "HTTP server configuration.";
          type = lib.types.submodule {
            freeformType = format.type;
            options = {
              address = lib.mkOption {
                type = lib.types.str;
                default = "127.0.0.1:8000";
                description = "Address and port on which to listen.";
              };
              upload_path = lib.mkOption {
                type = lib.types.str;
                default = "${cfg.workingDirectory}/upload";
                description = "Upload storage path, relative to `workingDirectory` or absolute.";
              };
            };
          };
        };
      };
    };
    authTokensFile = lib.mkOption {
      type = lib.types.nullOr lib.types.externalPath;
      default = null;
      description = ''
        Runtime file containing newline-separated upload tokens. Pass a string path,
        not a Nix path literal, to keep its contents out of the store. Loaded as a
        required systemd credential and checked for a nonblank token before startup.
        Restart the service after changing the source file to refresh its credential.
        With `null`, no credential or check is configured; uploads are public
        unless authentication is configured elsewhere.
      '';
    };
    deleteTokensFile = lib.mkOption {
      type = lib.types.nullOr lib.types.externalPath;
      default = null;
      description = ''
        Runtime file containing newline-separated deletion tokens. Pass a string path,
        not a Nix path literal, to keep its contents out of the store. Loaded as a
        required systemd credential and checked for a nonblank token before startup.
        Restart the service after changing the source file to refresh its credential.
        With `null`, no credential or check is configured; deletion is disabled
        unless deletion tokens are configured elsewhere.
      '';
    };
    workingDirectory = lib.mkOption {
      type = lib.types.externalPath;
      default = "/var/lib/rustypaste";
      description = ''
        Writable base directory for relative paths in the configuration.
        Systemd creates the default. Provision custom directories separately
        with `rustypaste:rustypaste` ownership.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    services.rustypaste.settings = {
      server.max_content_length = lib.mkDefault "10MiB";
      paste.default_extension = lib.mkDefault "txt";
    };

    users.groups.rustypaste = { };
    users.users.rustypaste = {
      isSystemUser = true;
      group = "rustypaste";
    };

    systemd.services.rustypaste = {
      description = "Rustypaste file uploads";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];
      environment = {
        CONFIG = format.generate "rustypaste.toml" cfg.settings;
      }
      // lib.optionalAttrs (cfg.authTokensFile != null) {
        AUTH_TOKENS_FILE = "%d/auth-tokens";
      }
      // lib.optionalAttrs (cfg.deleteTokensFile != null) {
        DELETE_TOKENS_FILE = "%d/delete-tokens";
      };
      preStart =
        lib.optionalString (cfg.authTokensFile != null) ''
          ${pkgs.python3}/bin/python3 ${checkTokens} "$AUTH_TOKENS_FILE"
        ''
        + lib.optionalString (cfg.deleteTokensFile != null) ''
          ${pkgs.python3}/bin/python3 ${checkTokens} "$DELETE_TOKENS_FILE"
        '';
      serviceConfig = {
        ExecStart = "${cfg.package}/bin/rustypaste";
        LoadCredential =
          lib.optional (cfg.authTokensFile != null) "auth-tokens:${cfg.authTokensFile}"
          ++ lib.optional (cfg.deleteTokensFile != null) "delete-tokens:${cfg.deleteTokensFile}";
        User = "rustypaste";
        Group = "rustypaste";
        Restart = "on-failure";
        RestartSec = "5s";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ReadWritePaths = [ cfg.workingDirectory ];
        WorkingDirectory = cfg.workingDirectory;
        UMask = "0027";
      }
      // lib.optionalAttrs (cfg.workingDirectory == "/var/lib/rustypaste") {
        StateDirectory = "rustypaste";
        StateDirectoryMode = "0750";
      };
    };
  };
}
