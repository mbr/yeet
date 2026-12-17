{ config, lib, ... }:
let
  cfg = config.services.rustypaste;
  proxy = cfg.caddy;
  server = cfg.settings.server;
in
{
  options.services.rustypaste.caddy = {
    virtualHost = lib.mkOption {
      type = lib.types.nullOr lib.types.nonEmptyStr;
      default = null;
      example = "paste.example.org";
      description = "Caddy virtual host for Rustypaste. Leave unset to run without a proxy.";
    };
  };

  config = lib.mkIf (cfg.enable && proxy.virtualHost != null) {
    services.caddy.enable = true;
    services.caddy.virtualHosts.${proxy.virtualHost}.extraConfig = ''
      request_body {
        max_size ${server.max_content_length}
      }
      handle {
        reverse_proxy ${server.address} {
          # Rustypaste can leave rejected multipart bodies unread.
          transport http {
            keepalive off
          }
        }
      }
    '';
  };
}
