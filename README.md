# `yeet`

Share files and static websites at `https://paste.example.org/`. Anyone with the link can read an upload. Links expire after 30 days by default.

## Install

You need GitHub read access to this private repository and a separate service token. With GitHub SSH access, install the CLI on Linux or macOS:

```sh
nix profile add 'git+ssh://git@github.com/mbr/yeet.git'
```

Save the token as a single line in `~/.config/yeet/token` (or `$XDG_CONFIG_HOME/yeet/token`), readable only by you. For example, if you received a token file:

```sh
mkdir -p "${XDG_CONFIG_HOME:-$HOME/.config}/yeet"
install -m 600 /path/to/received-token "${XDG_CONFIG_HOME:-$HOME/.config}/yeet/token"
```

## Usage

```sh
yeet report.pdf
yeet --expire 2h --qr photo.jpg
yeet --site ./dist
yeet --site website.zip
yeet --delete 'https://paste.example.org/0123456789abcdefghij/report.pdf'
```

Uploads print a URL. `--qr` also displays a QR code in terminals supporting the Kitty graphics protocol. For a website, put `index.html` at the root of the directory or ZIP. Directory uploads skip dotfiles and reject symlinks. Treat everything in a supplied ZIP as public.

To delete an upload, pass the URL printed by `yeet`. For a site, use the site root URL to delete the entire archive. Deletion requires a token with delete access and is **not restricted to your own uploads**.

## Home Manager

As an alternative to `nix profile add`, add this input to your flake:

```nix
inputs.yeet = {
  url = "git+ssh://git@github.com/mbr/yeet.git";
  inputs.nixpkgs.follows = "nixpkgs";
};
```

Include `inputs.yeet.homeManagerModules.default` in your Home Manager `modules` list, then enable the client:

```nix
programs.yeet = {
  enable = true;
  skill.enable = true; # Optional agent skill
  # Optional: link an existing secret instead of managing the token file yourself.
  # tokenFile = "/run/secrets/yeet";
};
```

By default, the module installs the program and leaves the token file alone. If `tokenFile` is set, Home Manager creates an out-of-store symlink at the usual config location. Use an absolute string path to a separate file, never a Nix path literal or the token itself.

## Agent skill

`programs.yeet.skill.enable` installs the [skill](skills/yeet/SKILL.md) under `~/.agents/skills/yeet/` for Pi and other compatible agents. With a profile install instead of Home Manager, link it manually:

```sh
mkdir -p ~/.agents/skills
ln -s ~/.nix-profile/share/skills/yeet ~/.agents/skills/yeet
```

In Pi, run `/reload` to discover the skill. Ask to share a file or publish a site, or invoke it directly with `/skill:yeet share report.pdf`.

## Development

Run `nix flake check` to build the client and run the offline tests. `nix run . -- --help` needs no token.
