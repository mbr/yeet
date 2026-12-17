{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "rustypaste-caddy";
  nodes.basic = { };
  nodes.extended.services.rustypaste.caddy = {
    prettyUrls.enable = true;
    inlineSvg.enable = true;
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
    '';
    environment.systemPackages = [ pkgs.curl ];
  };

  testScript = ''
    import re
    import shlex

    base = "http://127.0.0.1:8080/"
    curl = "curl -sS --max-time 10"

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

    with subtest("Proxy honors authentication and preserves the public host"):
        assert status(basic, base, "-F file=@/etc/hostname") == "401"
        url = upload(basic, "/etc/hostname")
        basic.succeed(f"{curl} -f {url} | cmp - /etc/hostname")
        assert status(basic, url, "-X DELETE") == "401"
        assert status(basic, url, "-X DELETE -H 'Authorization: Bearer delete'") == "200"
        assert status(basic, url) == "404"

    with subtest("Proxy enforces the configured upload limit"):
        basic.succeed("truncate -s 2M /tmp/large.bin")
        code = status(basic, base, "-H 'Authorization: Bearer upload' -F file=@/tmp/large.bin")
        assert code == "413", code

    with subtest("Pretty links preserve filenames and support deletion"):
        extended.succeed("echo report > /tmp/report.txt")
        raw = upload(extended, "/tmp/report.txt")
        match = re.fullmatch(r"report\.([a-zA-Z0-9]{20})\.txt", raw.removeprefix(base))
        assert match, raw
        pretty = base + match[1] + "/report.txt"
        assert extended.succeed(f"{curl} -f {pretty}") == "report\n"
        assert status(extended, pretty, "-X DELETE -H 'Authorization: Bearer delete'") == "200"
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
  '';
}
