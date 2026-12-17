"""Exercise the client without connecting to the service."""

import os
import secrets
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

import yeet


class ClientTests(unittest.TestCase):
    """Use isolated XDG configuration and intercept curl invocations."""

    def setUp(self):
        """Give each test an ephemeral credential and home directory."""
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(
            patch.dict(
                os.environ, HOME=str(self.home), XDG_CONFIG_HOME=str(self.home / "xdg")
            )
        )
        self.path = self.home / "xdg/yeet/token"
        self.path.parent.mkdir(parents=True)
        self.token = secrets.token_hex(16)
        self.path.write_text(self.token + "\n")
        self.run = self.enterContext(patch.object(yeet.subprocess, "run"))
        self.server = "https://paste.example.org/uploads/"
        self.config = self.path.with_name("config.toml")
        self.config.write_text('server = "https://paste.example.org/uploads"\n')
        self.run.return_value.stdout = self.server + "test.0123456789abcdefghij.txt\n"

    def test_upload(self):
        """Use stdin for authentication and preserve the server's link and expiry."""
        url = yeet.upload(Path("test.txt"), False)
        self.assertEqual(url, self.server + "test.0123456789abcdefghij.txt")
        args = self.run.call_args.args[0]
        self.assertEqual(args[-1], self.server)
        self.assertEqual(args[1], "--disable")
        self.assertIn("@-", args)
        self.assertNotIn(self.token, " ".join(args))
        self.assertEqual(
            self.run.call_args.kwargs["input"], f"Authorization: Bearer {self.token}\n"
        )
        self.assertNotIn("expire:", " ".join(args))

    def test_pretty_urls(self):
        """Only rewrite suffix URLs when the proxy supports them."""
        self.config.write_text(f'server = "{self.server}"\npretty_urls = true\n')
        self.assertEqual(
            yeet.upload(Path("test.txt"), False),
            self.server + "0123456789abcdefghij/test.txt",
        )

    def test_invalid_config(self):
        """Never send credentials to a fallback or insecure server."""
        self.config.unlink()
        for config in (
            None,
            "",
            'server = "http://paste.example.org"',
            'server = "https://user@paste.example.org"',
            'server = "https://paste.example.org?query"',
            'server = "https://paste.example.org"\npretty_urls = "no"',
        ):
            with self.subTest(config=config):
                if config is not None:
                    self.config.write_text(config)
                with self.assertRaises(ValueError):
                    yeet.upload(Path("test.txt"), False)
        self.run.assert_not_called()

    def test_expiry(self):
        """Pass an explicit expiry through the CLI."""
        source = self.home / "test.txt"
        source.write_text("expiry test")
        with (
            patch("sys.argv", ["yeet", "--expire", "1000years", str(source)]),
            patch("builtins.print"),
        ):
            self.assertEqual(yeet.main(), 0)
        self.assertIn("expire: 1000years", self.run.call_args.args[0])

    def test_default_path(self):
        """Look under the home directory without XDG configuration."""
        del os.environ["XDG_CONFIG_HOME"]
        self.path.parent.parent.rename(self.home / ".config")
        self.assertIn(self.token, yeet.token_header())
        self.assertEqual(yeet.settings(), (self.server, False))

    def test_bad_credentials(self):
        """Never send a request with missing, blank or multiline credentials."""
        self.path.unlink()
        for value in (None, " ", "first\nsecond"):
            with self.subTest(value=value):
                if value is not None:
                    self.path.write_text(value)
                with self.assertRaises(ValueError):
                    yeet.upload(Path("test.txt"), False)
        self.run.assert_not_called()

    def test_delete_file(self):
        """Forward pretty and native file URLs to the service."""
        for path in ("01234567/test.txt", "test.01234567.txt"):
            url = self.server + path
            with patch("sys.argv", ["yeet", "--delete", url]):
                self.assertEqual(yeet.main(), 0)
            self.assertEqual(
                self.run.call_args.args[0][-3:], ["--request", "DELETE", url]
            )
            self.assertIn(self.token, self.run.call_args.kwargs["input"])

    def test_site(self):
        """Check availability without authentication and delete the backing archive."""
        archive = self.server + "site.01234567.zip"
        self.run.return_value.stdout = archive
        site = yeet.upload(Path("test.zip"), True)
        self.assertEqual(site, self.server + "sites/site.01234567.zip/")
        self.assertIn("--head", self.run.call_args.args[0])
        self.assertNotIn("input", self.run.call_args.kwargs)
        yeet.delete(site)
        self.assertEqual(
            self.run.call_args.args[0][-3:], ["--request", "DELETE", archive]
        )

    def test_reject_unsafe_urls(self):
        """Do not send credentials to other hosts or delete individual site assets."""
        for url in (
            "https://paste.example.org@example.org/test",
            "https://example.org/test",
            "http://paste.example.org/test",
            "https://paste.example.org/other/test",
            self.server,
            self.server + "..",
            self.server + "%2e%2e",
            self.server + "sites/site.01234567.zip/page",
        ):
            with self.subTest(url=url), self.assertRaises(ValueError):
                yeet.delete(url)
        self.run.assert_not_called()

    def test_pack(self):
        """Omit hidden files and reject symlinks in website directories."""
        site = self.home / "site"
        site.mkdir()
        (site / "index.html").write_text("hello")
        (site / ".hidden").touch()
        archive = self.home / "site.zip"
        yeet.pack(site, archive)
        yeet.validate(archive)
        with zipfile.ZipFile(archive) as packed:
            self.assertEqual(packed.namelist(), ["index.html"])
        (site / "link").symlink_to(self.path)
        with self.assertRaises(ValueError):
            yeet.pack(site, archive)
