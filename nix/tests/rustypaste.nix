{ pkgs }:
let
  node =
    authenticated:
    { lib, ... }:
    {
      imports = [ ../rustypaste.nix ];
      services.rustypaste = {
        enable = true;
        workingDirectory = lib.mkIf authenticated "/srv/rustypaste";
        authTokensFile = if authenticated then "/run/auth-tokens" else null;
        deleteTokensFile = if authenticated then "/run/delete-tokens" else null;
        settings.paste = {
          duplicate_files = true;
          random_url = {
            type = "alphanumeric";
            length = 20;
          };
        };
      };
      systemd.tmpfiles.rules = lib.optional authenticated "d /srv/rustypaste 0750 rustypaste rustypaste -";
      systemd.services.rustypaste.serviceConfig.Restart = lib.mkForce "no";
      system.activationScripts.test-tokens.text = lib.optionalString authenticated ''
        umask 077
        printf 'upload-token\nsecond-upload-token\n' > /run/auth-tokens
        printf 'delete-token\n' > /run/delete-tokens
      '';
      environment.systemPackages = [ pkgs.curl ];
    };
in
pkgs.testers.runNixOSTest {
  name = "rustypaste-credentials";
  nodes.authenticated = node true;
  nodes.public = node false;
  testScript = ''
    import base64
    import shlex

    def upload(node, token=None):
        """Upload a fixture and retain the returned URL for deletion checks."""
        authorization = "" if token is None else f"-H 'Authorization: Bearer {token}'"
        return node.succeed(
            "curl --silent --show-error --max-time 5 -o /tmp/upload-url -w '%{http_code}' "
            f"{authorization} -F file=@/etc/hostname http://127.0.0.1:8000/"
        )

    def restore_tokens():
        """Restore private test credentials before each failed-start scenario."""
        authenticated.succeed(
            "umask 077; printf 'upload-token\\n' > /run/auth-tokens; "
            "printf 'delete-token\\n' > /run/delete-tokens"
        )

    start_all()
    authenticated.wait_for_unit("rustypaste.service")
    public.wait_for_unit("rustypaste.service")

    with subtest("Required credentials protect uploads and deletion"):
        authenticated.succeed("test -r /run/credentials/rustypaste.service/auth-tokens")
        authenticated.fail("su -s /bin/sh rustypaste -c 'cat /run/auth-tokens'")
        assert upload(authenticated) == "401"
        assert upload(authenticated, "wrong-token") == "401"
        assert upload(authenticated, "upload-token") == "200"
        assert upload(authenticated, "second-upload-token") == "200"
        assert authenticated.succeed(
            "curl --silent -o /dev/null -w '%{http_code}' -X DELETE $(cat /tmp/upload-url)"
        ) == "401"
        assert authenticated.succeed(
            "curl --silent -o /dev/null -w '%{http_code}' -X DELETE "
            "-H 'Authorization: Bearer delete-token' $(cat /tmp/upload-url)"
        ) == "200"
        authenticated.succeed("rm /run/auth-tokens /run/delete-tokens")
        assert upload(authenticated, "upload-token") == "200"
        assert upload(authenticated) == "401"

    for filename in ["auth-tokens", "delete-tokens"]:
        for payload in [None, b"", b" \n\t\r\n", "\u00a0\u2003\n".encode(), b"\xff\n"]:
            with subtest(f"Refuse to start with invalid {filename}: {payload!r}"):
                authenticated.succeed("systemctl stop rustypaste.service; systemctl reset-failed rustypaste.service")
                restore_tokens()
                if payload is None:
                    authenticated.succeed(f"rm /run/{filename}")
                else:
                    encoded = shlex.quote(base64.b64encode(payload).decode())
                    authenticated.succeed(f"printf %s {encoded} | base64 --decode > /run/{filename}")
                authenticated.fail("systemctl start rustypaste.service")
                assert authenticated.succeed("systemctl show -p MainPID --value rustypaste.service").strip() == "0"
                authenticated.fail("curl --fail --silent --connect-timeout 1 http://127.0.0.1:8000/")
    restore_tokens()
    authenticated.succeed("systemctl reset-failed rustypaste.service; systemctl start rustypaste.service")
    assert upload(authenticated, "upload-token") == "200"

    with subtest("Null credentials intentionally allow public uploads without a startup check"):
        public.succeed("touch /run/auth-tokens /run/delete-tokens; systemctl restart rustypaste.service")
        unit = public.succeed("systemctl cat rustypaste.service")
        assert "LoadCredential=" not in unit
        assert "ExecStartPre=" not in unit
        environment = public.succeed("systemctl show -p Environment --value rustypaste.service")
        assert "AUTH_TOKENS_FILE" not in environment
        assert "DELETE_TOKENS_FILE" not in environment
        assert upload(public) == "200"
        assert public.succeed(
            "curl --silent -o /dev/null -w '%{http_code}' -X DELETE $(cat /tmp/upload-url)"
        ) == "404"
  '';
}
