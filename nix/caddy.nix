{ config, lib, ... }:
let
  cfg = config.services.rustypaste;
  proxy = cfg.caddy;
  server = cfg.settings.server;
  inlineSvg = lib.optionalString proxy.inlineSvg.enable ''
    @svg {
      method GET HEAD
      path *.svg
    }
    # Rustypaste normally serves SVG as text/plain. Leave explicit downloads alone.
    header @svg {
      Content-Type image/svg+xml
      Content-Security-Policy "default-src 'none'; style-src 'unsafe-inline'; img-src data:; sandbox"
      X-Content-Type-Options nosniff
      match {
        status 200 206
        header Content-Type text/plain*
        header Content-Type image/svg+xml*
      }
    }
  '';
  prettyUrls = lib.optionalString proxy.prettyUrls.enable ''
    @pretty path_regexp pretty ^/([a-zA-Z0-9]{8}|[a-zA-Z0-9]{20})/([^/]+)\.([^/.]+)$
    rewrite @pretty /{re.pretty.2}.{re.pretty.1}.{re.pretty.3}
  '';
in
{
  options.services.rustypaste.caddy = {
    inlineSvg.enable = lib.mkEnableOption "sandboxed inline rendering of SVG uploads";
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
        assertion = (proxy.prettyUrls.enable || proxy.inlineSvg.enable) -> proxy.virtualHost != null;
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
          ${inlineSvg}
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
