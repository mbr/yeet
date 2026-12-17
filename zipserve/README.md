# `zipserve`

Serve files inside ZIP archives without extracting them. A trusted reverse proxy selects the archive through `X-Zip-File`; the request path selects an entry. Never expose this listener directly to untrusted clients. Anyone who can reach it can select any archive the service can read.

From the repository root, run `nix run .#zipserve` and try:

```sh
curl -H 'X-Zip-File: /absolute/path/site.zip' http://127.0.0.1:3000/index.html
```

Use `--config /path/to/config.toml` or `ZIPSERVE_CONFIG` to change these defaults:

```toml
listen_address = "127.0.0.1:3000"
max_concurrent_requests = 16
max_entry_bytes = 1073741824
```

`GET` streams a stored or DEFLATE-compressed entry. `HEAD` returns metadata without decompressing it. Paths are case-sensitive and decoded once. Paths ending in `/` look up `index.html`. There is no extraction, directory listing or range support. Each request opens the archive anew. Replace archives atomically rather than editing them in place.

## NixOS

```nix
{
  imports = [ inputs.yeet.nixosModules.zipserve ];
  services.zipserve = {
    enable = true;
    listenAddress = "/run/zipserve/http.sock";
  };
}
```

The module creates the socket directory under `/run`. Give the trusted proxy access via `systemd.services.<proxy>.serviceConfig.SupplementaryGroups = [ "zipserve-service" ];`. The dynamic service user needs read and directory search access to the archives. For group-readable files, add their group to `systemd.services.zipserve.serviceConfig.SupplementaryGroups`.

Entry and concurrency limits do not bound the memory needed to parse ZIP central directories. Set `systemd.services.zipserve.serviceConfig.MemoryMax` when serving untrusted uploads.

## License

`zipserve` is available under either the [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE) license.
