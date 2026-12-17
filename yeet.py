#!/usr/bin/env python3
"""An alternative command-line client for Rustypaste."""

import argparse
import base64
import os
import re
import stat
import subprocess
import sys
import tempfile
import tomllib
import urllib.parse
import zipfile
from pathlib import Path

MAX_SIZE = 64 * 1024 * 1024
MAX_MEMBER = 16 * 1024 * 1024
MAX_ENTRIES = 4096


def config_dir():
    """Locate the user's configuration and credential files."""
    root = os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config"
    return Path(root) / "yeet"


def settings():
    """Load the trusted Rustypaste base URL and optional proxy features."""
    path = config_dir() / "config.toml"
    try:
        with path.open("rb") as f:
            config = tomllib.load(f)
    except FileNotFoundError:
        raise ValueError(f"set `server` to your Rustypaste URL in {path}") from None
    server = config.get("server")
    if not isinstance(server, str) or not server or any(c.isspace() for c in server):
        raise ValueError(f"expected a Rustypaste server URL in {path}")
    parsed = urllib.parse.urlsplit(server)
    local = parsed.hostname in ("localhost", "127.0.0.1", "::1")
    if (
        not parsed.hostname
        or parsed.username is not None
        or any(c in server for c in "?#\\")
        or not (parsed.scheme == "https" or (local and parsed.scheme == "http"))
    ):
        raise ValueError(
            f"use an HTTPS server URL without credentials, query or fragment in {path} (HTTP allowed on loopback)"
        )
    pretty = config.get("pretty_urls", False)
    if pretty is not True and pretty is not False:
        raise ValueError(f"expected a boolean for pretty_urls in {path}")
    return server.rstrip("/") + "/", pretty


def token_header():
    """Read a single bearer token from the user's XDG configuration."""
    path = config_dir() / "token"
    try:
        token = path.read_text(encoding="utf-8").strip()
    except FileNotFoundError:
        raise ValueError(f"save your token in {path} (mode 0600)") from None
    if not re.fullmatch(r"[A-Za-z0-9._~+/-]+=*", token):
        raise ValueError(f"expected one bearer token in {path}")
    return f"Authorization: Bearer {token}\n"


def request(*args):
    """Keep the bearer token off the command line and ignore user curl defaults."""
    return subprocess.run(
        [
            "curl",
            "--disable",
            "--globoff",
            "--fail",
            "--silent",
            "--show-error",
            "--header",
            "@-",
            *args,
        ],
        input=token_header(),
        text=True,
        stdout=subprocess.PIPE,
        check=True,
    ).stdout.strip()


def file_path(server, url):
    """Return the path relative to the configured server, rejecting other targets."""
    if not url.startswith(server) or any(c.isspace() for c in url):
        raise ValueError(f"expected a URL under {server}")
    path = url[len(server) :]
    if (
        not path
        or any(c in path for c in "?#\\")
        or any(part in (".", "..") for part in urllib.parse.unquote(path).split("/"))
    ):
        raise ValueError("expected a file or site URL without a query or fragment")
    return path


def delete(url):
    """Delete an upload via its original URL, pretty URL, or site root."""
    server, _ = settings()
    path = file_path(server, url)
    if path.startswith("sites/"):
        match = re.fullmatch(r"sites/([A-Za-z0-9][A-Za-z0-9._-]*\.zip)/?", path)
        if not match:
            raise ValueError("expected the site root URL")
        path = match[1]
    elif not re.fullmatch(r"(?:[A-Za-z0-9]{8}(?:[A-Za-z0-9]{12})?/)?[^/]+", path):
        raise ValueError("expected a file URL")
    request("--request", "DELETE", server + path)


def pack(source, destination):
    """Zip a site's contents, excluding dotfiles and rejecting links or special files."""
    if not (source / "index.html").is_file():
        raise ValueError("website directory must contain index.html at its root")
    count = total = 0
    with zipfile.ZipFile(destination, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for directory, dirs, files in os.walk(source, followlinks=False):
            dirs[:] = sorted(name for name in dirs if not name.startswith("."))
            for name in [*dirs, *sorted(files)]:
                if name.startswith("."):
                    continue
                path = Path(directory) / name
                info = path.lstat()
                if stat.S_ISLNK(info.st_mode) or not (
                    stat.S_ISDIR(info.st_mode) or stat.S_ISREG(info.st_mode)
                ):
                    raise ValueError(
                        "website directories cannot contain links or special files"
                    )
                if stat.S_ISDIR(info.st_mode):
                    continue
                count += 1
                total += info.st_size
                if count > MAX_ENTRIES or total > MAX_SIZE or info.st_size > MAX_MEMBER:
                    raise ValueError(
                        "website exceeds limits: 4096 files, 64 MiB total, 16 MiB per file"
                    )
                archive.write(path, path.relative_to(source).as_posix())


def validate(source):
    """Check ZIP input bounds and layout without rewriting the supplied archive."""
    if source.stat().st_size > MAX_SIZE:
        raise ValueError("website ZIP exceeds 64 MiB")
    with zipfile.ZipFile(source) as archive:
        entries = archive.infolist()
        if (
            len(entries) > MAX_ENTRIES
            or sum(entry.file_size for entry in entries) > MAX_SIZE
        ):
            raise ValueError("website exceeds 4096 entries or 64 MiB expanded")
        if any(entry.file_size > MAX_MEMBER for entry in entries):
            raise ValueError("website member exceeds 16 MiB")
        if "index.html" not in archive.namelist():
            raise ValueError("website ZIP must contain index.html at its root")


def upload(source, site, expire=None):
    """Upload a file and return its public link."""
    escaped = str(source).replace("\\", "\\\\").replace('"', '\\"')
    field = f'file=@"{escaped}"' + (";filename=site.zip" if site else "")
    if expire is not None and not expire.isprintable():
        raise ValueError("invalid expiry duration")
    headers = ["--header", f"expire: {expire}"] if expire is not None else []
    server, pretty = settings()
    url = request("--form", field, *headers, server)
    path = file_path(server, url)
    if site:
        url = server + "sites/" + path + "/"
        subprocess.run(
            [
                "curl",
                "--disable",
                "--globoff",
                "--fail",
                "--silent",
                "--show-error",
                "--head",
                "--output",
                os.devnull,
                "--max-time",
                "60",
                url,
            ],
            check=True,
        )
    elif pretty:
        url = re.sub(
            r"/([^/]+)\.([a-zA-Z0-9]{8}|[a-zA-Z0-9]{20})\.([^.]+)$", r"/\2/\1.\3", url
        )
    return url


def display_qr(url):
    """Render a URL as a PNG using the Kitty graphics protocol."""
    image = subprocess.run(
        ["qrencode", "--type=PNG", "--size=6", "--output=-", url],
        stdout=subprocess.PIPE,
        check=True,
    ).stdout
    encoded = base64.b64encode(image).decode("ascii")
    for offset in range(0, len(encoded), 4096):
        chunk = encoded[offset : offset + 4096]
        more = int(offset + 4096 < len(encoded))
        metadata = "a=T,f=100,q=2," if offset == 0 else "q=2,"
        sys.stdout.write(f"\x1b_G{metadata}m={more};{chunk}\x1b\\")
    sys.stdout.write("\r\n")


def main():
    """Parse the publication mode and clean up temporary archives on all exits."""
    parser = argparse.ArgumentParser(
        prog="yeet",
        description=__doc__,
        epilog=f"Set server in {config_dir() / 'config.toml'} and save the bearer token in {config_dir() / 'token'}. Default expiry is set by the server.",
    )
    parser.add_argument(
        "--site",
        "-s",
        action="store_true",
        help="publish a directory or ZIP with index.html (requires a server with /sites/ support)",
    )
    parser.add_argument(
        "--qr",
        "-q",
        action="store_true",
        help="display a QR code for the uploaded file or website URL (requires Kitty graphics support)",
    )
    parser.add_argument(
        "--expire",
        metavar="DURATION",
        help="override server expiry (e.g. 30d or 1000years)",
    )
    parser.add_argument(
        "--delete", "-d", action="store_true", help="delete a file or site by URL"
    )
    parser.add_argument("target", help="file, site directory, or URL with --delete")
    args = parser.parse_args()
    try:
        if args.delete:
            if args.site or args.qr or args.expire is not None:
                parser.error("--delete cannot be combined with upload options")
            delete(args.target)
            return 0
        source = Path(args.target).absolute()
        with tempfile.TemporaryDirectory(prefix="yeet-") as temporary:
            if source.is_dir():
                if not args.site:
                    parser.error("directories require --site")
                packed = Path(temporary) / "site.zip"
                pack(source, packed)
                source = packed
            if not source.is_file():
                parser.error("input must be a regular file or website directory")
            if args.site:
                validate(source)
            url = upload(source, args.site, args.expire)
            if args.qr:
                display_qr(url)
            print(url)
    except (
        OSError,
        ValueError,
        zipfile.BadZipFile,
        subprocess.CalledProcessError,
    ) as error:
        print(f"yeet: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
