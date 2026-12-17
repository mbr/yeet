# Adapted to resolve the default package without a flake input.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.zipserve;
  isUnixSocket = lib.hasPrefix "/" cfg.listenAddress;
  socketDirectory = builtins.dirOf cfg.listenAddress;
  configurationFile = (pkgs.formats.toml { }).generate "zipserve.toml" {
    listen_address = cfg.listenAddress;
    max_concurrent_requests = cfg.maxConcurrentRequests;
    max_entry_bytes = cfg.maxEntryBytes;
  };
in
{
  options.services.zipserve = {
    enable = lib.mkEnableOption "ZIP archive HTTP server";
    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ./package.nix { };
      defaultText = lib.literalExpression "pkgs.callPackage ./package.nix { }";
      description = "Package containing the zipserve executable.";
    };
    listenAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1:3000";
      example = "/run/zipserve/http.sock";
      description = ''
        TCP socket address or absolute Unix socket path in a dedicated directory
        under `/run`. Only allow trusted callers: `X-Zip-File` selects any
        archive readable by the service.
      '';
    };
    user = lib.mkOption {
      type = lib.types.str;
      default = "zipserve";
      description = "Dynamic user under which the service runs.";
    };
    group = lib.mkOption {
      type = lib.types.str;
      default = "zipserve-service";
      description = "Service group controlling access to the Unix socket.";
    };
    maxConcurrentRequests = lib.mkOption {
      type = lib.types.ints.positive;
      default = 16;
      description = "Maximum number of simultaneous archive readers.";
    };
    maxEntryBytes = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 1073741824;
      description = "Maximum uncompressed size of an entry served over HTTP.";
    };
    shutdownTimeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = "Seconds allowed for graceful shutdown before the service is killed.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !isUnixSocket || lib.hasPrefix "/run/" socketDirectory;
        message = "services.zipserve.listenAddress Unix socket must be inside a subdirectory of /run";
      }
      {
        assertion = cfg.user != cfg.group;
        message = "services.zipserve.group must differ from the dynamic service user";
      }
    ];

    users.groups.${cfg.group} = { };
    systemd.services.zipserve = {
      description = "ZIP archive HTTP server";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "exec";
        ExecStart = "${lib.getExe cfg.package} --config ${configurationFile}";
        User = cfg.user;
        Group = cfg.group;
        DynamicUser = true;
        Restart = "on-failure";
        RestartSec = "1s";
        TimeoutStopSec = cfg.shutdownTimeout;
        CapabilityBoundingSet = "";
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        NoNewPrivileges = true;
        PrivateDevices = true;
        PrivateTmp = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectSystem = "strict";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [ "@system-service" ];
        UMask = if isUnixSocket then "0007" else "0077";
      }
      // lib.optionalAttrs isUnixSocket {
        RuntimeDirectory = lib.removePrefix "/run/" socketDirectory;
        RuntimeDirectoryMode = "0750";
      };
    };
  };
}
