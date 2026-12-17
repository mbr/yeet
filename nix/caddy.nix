{ config, lib, ... }:
let
  cfg = config.services.rustypaste;
  proxy = cfg.caddy;
  server = cfg.settings.server;
  zipserve = config.services.zipserve;
  uploads =
    if lib.hasPrefix "/" server.upload_path then
      server.upload_path
    else
      "${cfg.workingDirectory}/${server.upload_path}";
  staticSites = lib.optionalString proxy.staticSites.enable ''
    handle /sites/* {
      @site {
        method GET HEAD
        path_regexp site ^/sites/([A-Za-z0-9][A-Za-z0-9._-]{0,180}\.zip)(/.*)?$
        not path_regexp hidden (^|/)\.
      }
      handle @site {
        # Let Rustypaste check expiry even before its cleanup job removes the ZIP.
        forward_auth ${server.address} {
          uri /{re.site.1}
          header_up Range bytes=0-0
          header_up -If-*
        }
        @archive file {
          root "${uploads}"
          try_files {re.site.1}.[0-9]* {re.site.1}
        }
        handle @archive {
          @siteRoot expression `{re.site.2} == ""`
          map {query} {siteQuery} {
            "" ""
            default ?{query}
          }
          redir @siteRoot /sites/{re.site.1}/{siteQuery} 308
          uri strip_prefix /sites/{re.site.1}
          header {
            Cache-Control no-store
            X-Content-Type-Options nosniff
            Referrer-Policy no-referrer
            Content-Security-Policy "worker-src 'none'"
          }
          reverse_proxy unix/${zipserve.listenAddress} {
            header_up X-Zip-File {file_match.absolute}
          }
        }
        respond 404
      }
      respond 404
    }
  '';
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
  imports = [ ../zipserve/module.nix ];

  options.services.rustypaste.caddy = {
    staticSites.enable = lib.mkEnableOption "serving uploaded ZIPs as websites through zipserve";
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
        assertion =
          (proxy.prettyUrls.enable || proxy.inlineSvg.enable || proxy.staticSites.enable)
          -> proxy.virtualHost != null;
        message = "Set services.rustypaste.caddy.virtualHost to enable Caddy extensions.";
      }
      {
        assertion = proxy.staticSites.enable -> lib.hasPrefix "/run/" zipserve.listenAddress;
        message = "Rustypaste static sites require a private zipserve Unix socket under /run/.";
      }
    ];

    services.zipserve = lib.mkIf proxy.staticSites.enable {
      enable = true;
      listenAddress = lib.mkDefault "/run/zipserve/http.sock";
      maxEntryBytes = lib.mkDefault (16 * 1024 * 1024);
    };
    systemd.services = lib.mkIf proxy.staticSites.enable {
      zipserve = {
        unitConfig.RequiresMountsFor = uploads;
        serviceConfig = {
          SupplementaryGroups = [ "rustypaste" ];
          MemoryMax = lib.mkDefault "512M";
        };
      };
      caddy = {
        unitConfig.RequiresMountsFor = uploads;
        serviceConfig.SupplementaryGroups = [
          "rustypaste"
          zipserve.group
        ];
      };
    };

    # The client uploads every site as `site.zip`; give each one a distinct URL.
    services.rustypaste.settings.paste.random_url =
      lib.mkIf (proxy.prettyUrls.enable || proxy.staticSites.enable)
        (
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
        ${staticSites}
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
