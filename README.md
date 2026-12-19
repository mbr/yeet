# `yeet`

An alternative command-line client for [Rustypaste](https://github.com/orhun/rustypaste), written in Rust. Upload files, show links as QR codes, and delete uploads by URL. The server determines the default expiry and who can access a link.

## Install

Install with Nix on Linux or macOS:

```sh
nix profile add github:mbr/yeet
```

Set your Rustypaste base URL in `~/.config/yeet/config.toml` (or `$XDG_CONFIG_HOME/yeet/config.toml`). There is no default server. Use HTTPS, except for local testing on loopback.

```toml
server = "https://paste.example.org"
```

Save the matching bearer token in `yeet/token` beside the config file, readable only by you. For example, if you received a token file:

```sh
mkdir -p "${XDG_CONFIG_HOME:-$HOME/.config}/yeet"
install -m 600 /path/to/received-token "${XDG_CONFIG_HOME:-$HOME/.config}/yeet/token"
```

## Usage

```sh
yeet report.pdf
yeet --expire 2h --qr photo.jpg
yeet --delete 'https://paste.example.org/report.0123456789abcdefghij.pdf'
```

Uploads print the URL returned by Rustypaste. `--qr` also displays a QR code in terminals supporting the Kitty graphics protocol.

To delete an upload, pass the URL printed by `yeet`. For a site, use the site root URL to delete the entire archive. Deletion requires a token with delete access and is **not restricted to your own uploads**.

## Optional server features

Stock Rustypaste does not serve ZIPs as websites or rewrite file links. Only use these features if your reverse proxy supports them:

- `yeet --site ./dist` or `yeet --site website.zip` uploads a ZIP and checks that `/sites/<archive>.zip/` serves it as a website. Put `index.html` at the root. Directory uploads skip dotfiles and reject symlinks. Treat everything in a supplied ZIP as public.
- `pretty_urls = true` in `config.toml` rewrites `report.<id>.pdf` to `<id>/report.pdf` for 8- or 20-character alphanumeric IDs. The proxy must map these paths back to the original files.

## Home Manager

As an alternative to `nix profile add`, add this input to your flake:

```nix
inputs.yeet.url = "github:mbr/yeet";
```

Include `inputs.yeet.homeManagerModules.default` in your Home Manager `modules` list, then enable the client:

```nix
programs.yeet = {
  enable = true;
  server = "https://paste.example.org";
  # prettyUrls = true; # Only with a compatible reverse proxy
  skill.enable = true; # Optional agent skill
  # Optional: link an existing secret instead of managing the token file yourself.
  # tokenFile = "/run/secrets/yeet";
};
```

Setting `server` makes Home Manager write `yeet/config.toml`. Otherwise, manage that file yourself. By default, the module leaves the token file alone. If `tokenFile` is set, Home Manager creates an out-of-store symlink at the usual config location. Use an absolute string path to a separate file, never a Nix path literal or the token itself.

## Agent skill

`programs.yeet.skill.enable` installs the [skill](skills/yeet/SKILL.md) under `~/.agents/skills/yeet/` for Pi and other compatible agents. With a profile install instead of Home Manager, link it manually:

```sh
mkdir -p ~/.agents/skills
ln -s ~/.nix-profile/share/skills/yeet ~/.agents/skills/yeet
```

In Pi, run `/reload` to discover the skill. Ask to share a file or publish a site, or invoke it directly with `/skill:yeet share report.pdf`.

## NixOS server

Import `inputs.yeet.nixosModules.rustypaste` in your NixOS configuration. The module runs the stock `pkgs.rustypaste` on `127.0.0.1:8000` and stores uploads under `/var/lib/rustypaste/upload` by default.

```nix
services.rustypaste = {
  enable = true;
  authTokensFile = "/run/secrets/uploads";
  deleteTokensFile = "/run/secrets/deletions";
  settings = {
    server.max_content_length = "4GB";
    paste.default_expiry = "30d";
  };
};
```

`settings` becomes Rustypaste TOML in the Nix store. Keep secrets out of it. Use absolute string paths to files containing one token per line. Systemd loads them at startup; restart `rustypaste.service` after rotation. Missing or blank configured credentials prevent startup. Omitting `authTokensFile` allows public uploads and omitting `deleteTokensFile` disables deletion unless configured separately.

### Caddy

Set `virtualHost` to enable Caddy and proxy requests to the configured Rustypaste listener. Caddy uses the same upload limit as Rustypaste. Enable `services.caddy.openFirewall` separately if needed. Leave `virtualHost` unset to run without Caddy.

```nix
services.rustypaste.caddy = {
  virtualHost = "paste.example.org";
  prettyUrls.enable = true;
  inlineSvg.enable = true;
  staticSites.enable = true;
};
```

The three extensions are independent and off by default:

- `prettyUrls` accepts `/<id>/report.pdf` in addition to the native URL, including legacy 8-character IDs. Enable `pretty_urls` on the client to print these links.
- `inlineSvg` restores `image/svg+xml` for successful SVG responses with a sandboxed content security policy. Explicit downloads (`?download=true`) and error responses are left alone.
- `staticSites` serves ZIP entries at `/sites/<archive>.zip/` without extracting them. Caddy checks each request with Rustypaste, so expiration and deletion take effect before disk cleanup. It selects the ZIP from the upload directory and passes its path to `zipserve` over a private Unix socket. The module configures the service, groups, a 16 MiB per-entry limit and a 512 MiB memory limit automatically.

Both `prettyUrls` and `staticSites` default `settings.paste.random_url` to 20-character alphanumeric filename suffixes. This gives each `site.zip` upload a distinct URL.

**Enable static sites only for trusted uploaders on a dedicated origin.** All sites share the same origin and can run JavaScript. Keep unrelated applications and sensitive cookies off this host. Caddy and `zipserve` need read access to the upload directory. If you use custom storage, keep it under `workingDirectory` and allow the `rustypaste` group to traverse its parent directories.

## Standalone ZIP server

`nix run .#zipserve -- --help` runs the [ZIP server](zipserve/README.md). To use it independently on NixOS, import `inputs.yeet.nixosModules.zipserve` and set `services.zipserve.enable = true`. Only trusted callers should reach its listener: the `X-Zip-File` header selects any archive the service can read.

## Development

Run `nix develop` for the Rust toolchain. `cargo test` runs the client tests offline, and `cargo run -- --help` needs no token. The client handles HTTPS, ZIPs, and QR codes without external commands.

Run `nix fmt` to format Nix, Rust, and Markdown with `treefmt`. `nix flake check` checks formatting and builds and tests the client. On Linux it also runs the NixOS VM tests.
