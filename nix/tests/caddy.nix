{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "rustypaste-caddy";
  nodes.basic = { };
  nodes.extended.services.rustypaste = {
    settings.server.upload_path = "upload";
    caddy = {
      prettyUrls.enable = true;
      inlineSvg.enable = true;
      staticSites.enable = true;
    };
  };
  defaults = {
    imports = [ ../rustypaste.nix ];
    services.rustypaste = {
      enable = true;
      authTokensFile = "/run/upload-token";
      deleteTokensFile = "/run/delete-token";
      settings.server = {
        address = "127.0.0.1:9000";
        max_content_length = "1MiB";
      };
      caddy.virtualHost = "http://127.0.0.1:8080";
    };
    system.activationScripts.test-tokens.text = ''
      umask 077
      echo upload > /run/upload-token
      echo delete > /run/delete-token
      mkdir -p /run/config/yeet
      echo client > /run/config/yeet/token
      echo client >> /run/upload-token
      echo client >> /run/delete-token
    '';
    environment.systemPackages = [
      pkgs.curl
      (pkgs.callPackage ../../package.nix { })
    ];
  };

  testScript = ''
    import re
    import shlex

    base = "http://127.0.0.1:8080/"
    curl = "curl -sS --max-time 10"
    yeet = "XDG_CONFIG_HOME=/run/config yeet"

    def upload(node, file, options=""):
        """Return the public URL of a new upload via Caddy."""
        url = node.succeed(
            f"{curl} -f -H 'Authorization: Bearer upload' "
            f"-F file=@{shlex.quote(file)} {options} {base}"
        ).strip()
        assert url.startswith(base), url
        return url

    def status(node, url, options=""):
        """Return the HTTP status without the response body."""
        return node.succeed(f"{curl} -o /dev/null -w '%{{http_code}}' {options} {shlex.quote(url)}")

    def headers(node, url, options="-I"):
        """Fetch response headers without including the body."""
        return node.succeed(f"{curl} -D - -o /dev/null {options} {shlex.quote(url)}").lower()

    start_all()
    for node in [basic, extended]:
        node.wait_for_unit("rustypaste.service")
        node.wait_for_unit("caddy.service")
        node.wait_for_open_port(9000)
        node.wait_for_open_port(8080)
        node.succeed(f"echo 'server = \"{base}\"' > /run/config/yeet/config.toml")

    with subtest("Proxy honors authentication and preserves the public host"):
        assert status(basic, base, "-F file=@/etc/hostname") == "401"
        url = basic.succeed(f"{yeet} /etc/hostname").strip()
        assert url.startswith(base), url
        basic.succeed(f"{curl} -f {url} | cmp - /etc/hostname")
        assert status(basic, url, "-X DELETE") == "401"
        assert status(basic, url, "-X DELETE -H 'Authorization: Bearer delete'") == "200"
        assert status(basic, url) == "404"

    with subtest("Proxy enforces the configured upload limit"):
        basic.succeed("truncate -s 2M /tmp/large.bin")
        code = status(basic, base, "-H 'Authorization: Bearer upload' -F file=@/tmp/large.bin")
        assert code == "413", code

    with subtest("Pretty links preserve filenames and support deletion"):
        extended.succeed("echo pretty_urls = true >> /run/config/yeet/config.toml")
        extended.succeed("echo report > /tmp/report.txt")
        pretty = extended.succeed(f"{yeet} /tmp/report.txt").strip()
        match = re.fullmatch(r"([a-zA-Z0-9]{20})/report\.txt", pretty.removeprefix(base))
        assert match, pretty
        raw = base + "report." + match[1] + ".txt"
        assert extended.succeed(f"{curl} -f {pretty}") == "report\n"
        assert extended.succeed(f"{yeet} --delete {pretty}") == ""
        assert status(extended, raw) == "404"

    with subtest("Only the opted-in proxy rewrites legacy links"):
        for node in [basic, extended]:
            node.succeed("echo legacy > /var/lib/rustypaste/upload/file.12345678.txt")
            assert status(node, base + "file.12345678.txt") == "200"
        assert status(basic, base + "12345678/file.txt") == "404"
        assert status(extended, base + "12345678/file.txt") == "200"

    with subtest("Inline SVG is opt-in and sandboxed on full and partial responses"):
        for node in [basic, extended]:
            node.succeed("echo '<svg></svg>' > /tmp/icon.svg")
        assert "content-type: text/plain" in headers(basic, upload(basic, "/tmp/icon.svg"))
        svg = upload(extended, "/tmp/icon.svg")
        for options in ["-I", "-r 0-3"]:
            response = headers(extended, svg, options)
            assert "content-type: image/svg+xml" in response, response
            assert "content-security-policy: default-src 'none'" in response and "sandbox" in response
            assert "x-content-type-options: nosniff" in response
        assert "content-type: application/octet-stream" in headers(extended, svg + "?download=true")
        assert "image/svg+xml" not in headers(extended, base + "missing.svg")

    with subtest("Static sites use a private socket and only serve visible ZIP entries"):
        basic.fail("systemctl is-active zipserve.service")
        basic.fail("systemctl show caddy -p SupplementaryGroups | grep -w rustypaste")
        extended.wait_for_unit("zipserve.service")
        extended.wait_until_succeeds("test -S /run/zipserve/http.sock")
        extended.fail("runuser -u nobody -- curl --unix-socket /run/zipserve/http.sock http://localhost/")
        fixture = """
    import zipfile
    with zipfile.ZipFile('/tmp/site.zip', 'w', zipfile.ZIP_DEFLATED) as archive:
        archive.writestr('index.html', 'welcome')
        archive.writestr('assets/style.css', 'body {}')
        archive.writestr('assets/.hidden', 'hidden')
    """
        extended.succeed("${pkgs.python3}/bin/python3 -c " + shlex.quote(fixture))
        site = extended.succeed(f"{yeet} --site --expire 5m /tmp/site.zip").strip()
        assert site.startswith(base + "sites/") and site.endswith(".zip/"), site
        archive = base + site.removeprefix(base + "sites/").rstrip("/")
        assert status(extended, site) == "200"
        assert extended.succeed(f"{curl} -f -H 'X-Zip-File: /missing.zip' {site}") == "welcome"
        assert extended.succeed(f"{curl} -f {site}assets/style.css") == "body {}"
        response = headers(extended, site)
        assert "cache-control: no-store" in response, response
        assert "content-security-policy: worker-src 'none'" in response
        assert "x-content-type-options: nosniff" in response and "referrer-policy: no-referrer" in response
        redirect = headers(extended, site.rstrip("/") + "?a=1")
        assert "308" in redirect and "location: " + site.removeprefix(base.rstrip("/")).lower() + "?a=1" in redirect, redirect
        assert status(extended, site + "assets/.hidden") == "404"
        assert status(extended, site + "missing") == "404"
        assert status(extended, site, "-X DELETE -H 'Authorization: Bearer delete'") == "404"
        extended.succeed(f"{yeet} -d {site}")
        assert status(extended, archive) == "404"
        assert status(extended, site) == "404"

    with subtest("Expired archives on disk are no longer served"):
        extended.succeed("mkdir /tmp/dist && echo welcome > /tmp/dist/index.html")
        published = extended.succeed(f"{yeet} -s --expire 5s /tmp/dist").strip()
        expired = published.removeprefix(base + "sites/").rstrip("/")
        extended.wait_until_succeeds(f"test $({curl} -o /dev/null -w '%{{http_code}}' {base}{expired}) = 404", timeout=20)
        extended.succeed(f"test -f /var/lib/rustypaste/upload/{expired}.[0-9]*")
        assert status(extended, base + "sites/" + expired + "/") == "404"
  '';
}
