# Adapted to test the local NixOS module and its default package.
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "zipserve-service";

  nodes = {
    server = {
      imports = [ ./module.nix ];
      services.zipserve = {
        enable = true;
        listenAddress = "/run/zipserve/http.sock";
      };
      users.groups.uploads = { };
      users.users.caller = {
        isSystemUser = true;
        group = "zipserve-service";
      };
      systemd.services.zipserve.serviceConfig.SupplementaryGroups = [ "uploads" ];
      environment.systemPackages = [
        pkgs.curl
        pkgs.python3
      ];
    };
    tcp = {
      imports = [ ./module.nix ];
      services.zipserve.enable = true;
      environment.systemPackages = [
        pkgs.curl
        pkgs.python3
      ];
    };
  };

  testScript = ''
    import shlex

    start_all()
    server.wait_for_unit("zipserve.service")
    server.wait_until_succeeds("test -S /run/zipserve/http.sock")
    tcp.wait_for_unit("zipserve.service")
    tcp.wait_for_open_port(3000)

    fixture = """
    import os
    import zipfile
    os.makedirs('/srv/uploads', exist_ok=True)
    os.makedirs('/var/lib/other-process', exist_ok=True)
    with zipfile.ZipFile('/srv/uploads/site.zip', 'w', zipfile.ZIP_DEFLATED) as archive:
        archive.writestr('index.html', '<h1>hello</h1>')
        archive.writestr('images/baz.png', b'PNG fixture')
        archive.writestr('space #?%.txt', 'escaped entry')
        archive.writestr('%2e.txt', 'decoded once')
        archive.writestr('large.bin', bytes(range(256)) * 8192)
    with zipfile.ZipFile('/var/lib/other-process/arbitrary data', 'w') as archive:
        archive.writestr('index.html', 'other archive')
    with open('/srv/uploads/broken.zip', 'w') as archive:
        archive.write('not a ZIP')
    """
    for machine in [server, tcp]:
        machine.succeed("python3 -c " + shlex.quote(fixture))
        machine.fail("systemctl is-active caddy.service")
        machine.fail("systemctl is-active postgresql.service")
    server.succeed("chown -R root:uploads /srv/uploads /var/lib/other-process; chmod 0750 /srv/uploads /var/lib/other-process; chmod 0640 /srv/uploads/* /var/lib/other-process/*")

    def request(path, archive="/srv/uploads/site.zip", flags="-fsS"):
        """Constructs a direct request from an authorized local caller."""
        return (
            "runuser -u caller -- curl --unix-socket /run/zipserve/http.sock "
            + flags + " -H " + shlex.quote("X-Zip-File: " + archive)
            + " " + shlex.quote("http://localhost" + path)
        )

    def get(path, expected, archive="/srv/uploads/site.zip"):
        """Verifies the body returned for an archive entry."""
        actual = server.succeed(request(path, archive))
        assert actual == expected, (path, actual)

    def status(path, expected, archive="/srv/uploads/site.zip"):
        """Verifies the status of an archive lookup."""
        actual = server.succeed(request(path, archive, "-sS -o /dev/null -w '%{http_code}'"))
        assert actual == str(expected), (path, actual)

    with subtest("arbitrary readable archives and encoded entries"):
        get("/images/baz.png", "PNG fixture")
        get("/", "<h1>hello</h1>")
        get("/", "other archive", "/var/lib/other-process/arbitrary data")
        get("/space%20%23%3F%25.txt?ignored=1", "escaped entry")
        get("/%252e.txt", "decoded once")
        response = server.succeed(request("/images/baz.png", flags="-fsSI")).lower()
        assert "content-type: image/png" in response, response
        assert "content-length: 11" in response, response
        server.succeed(request("/large.bin") + " > /tmp/large.bin")
        server.succeed("python3 -c \"assert open('/tmp/large.bin', 'rb').read() == bytes(range(256)) * 8192\"")
        status("/absent", 404)
        status("/", 404, "/srv/uploads/absent.zip")
        status("/", 500, "/srv/uploads/broken.zip")
        assert server.succeed(request("/", flags="-sS -X POST -o /dev/null -w '%{http_code}'")) == "405"

    with subtest("TCP listener"):
        assert tcp.succeed("curl -fsS -H 'X-Zip-File: /var/lib/other-process/arbitrary data' http://127.0.0.1:3000/") == "other archive"

    with subtest("replacement and deletion are visible immediately"):
        server.succeed("cp -p '/var/lib/other-process/arbitrary data' /srv/uploads/next.zip; mv /srv/uploads/next.zip /srv/uploads/site.zip")
        get("/", "other archive")
        server.succeed("rm /srv/uploads/site.zip")
        status("/", 404)

    with subtest("Unix permissions and service restarts"):
        server.fail("runuser -u nobody -- curl --unix-socket /run/zipserve/http.sock http://localhost/")
        server.succeed("systemctl restart zipserve.service")
        server.wait_until_succeeds(request("/", "/var/lib/other-process/arbitrary data"))
        server.succeed("systemctl kill --signal=KILL zipserve.service")
        server.wait_until_succeeds(request("/", "/var/lib/other-process/arbitrary data"))
        server.succeed("systemctl stop zipserve.service; test ! -e /run/zipserve/http.sock")
        server.succeed("systemctl start zipserve.service")
        server.wait_until_succeeds(request("/", "/var/lib/other-process/arbitrary data"))
  '';
}
