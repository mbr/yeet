{ config, lib, ... }:
let
  cfg = config.services.rustypaste;
  proxy = cfg.caddy;
  server = cfg.settings.server;
  prettyUrls = lib.optionalString proxy.prettyUrls.enable ''
    @pretty path_regexp pretty ^/([a-zA-Z0-9]{8}|[a-zA-Z0-9]{20})/([^/]+)\.([^/.]+)$
    rewrite @pretty /{re.pretty.2}.{re.pretty.1}.{re.pretty.3}
  '';
in
{
  options.services.rustypaste.caddy = {
    prettyUrls.enable = lib.mkEnableOption "pretty links for Rustypaste filename suffixes";
    virtualHost = lib.mkOption {
      type = lib.types.nullOr lib.types.nonEmptyStr;
      default = null;
      example = "paste.example.org";
      description = "Caddy virtual host for Rustypaste. Leave unset to run without a proxy.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !proxy.prettyUrls.enable || proxy.virtualHost != null;
        message = "Set services.rustypaste.caddy.virtualHost to enable Caddy extensions.";
      }
    ];

    services.rustypaste.settings.paste.random_url = lib.mkIf proxy.prettyUrls.enable (
      lib.mkDefault {
        type = "alphanumeric";
        length = 20;
        suffix_mode = true;
      }
    );

    services.caddy = lib.mkIf (proxy.virtualHost != null) {
      enable = true;
      virtualHosts.${proxy.virtualHost}.extraConfig = ''
        request_body {
          max_size ${server.max_content_length}
        }
        handle {
          ${prettyUrls}
          reverse_proxy ${server.address} {
            # Rustypaste can leave rejected multipart bodies unread.
            transport http {
              keepalive off
            }
          }
        }
      '';
    };
  };
}
