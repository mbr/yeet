//! Restricts authenticated requests to the configured Rustypaste server.

use std::fs;
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::time::Duration;

use percent_encoding::percent_decode_str;
use reqwest::blocking::multipart::{Form, Part};
use reqwest::blocking::{RequestBuilder, Response};
use reqwest::{StatusCode, Url, redirect};
use sec::Secret;
use serde::Deserialize;
use thiserror::Error;

/// Bounds the plain-text response containing a single upload URL.
const MAX_RESPONSE: u64 = 16 * 1024;

/// Describes configuration, transport and protocol failures.
#[derive(Debug, Error)]
pub enum Error {
    /// A required runtime file is unavailable.
    #[error("cannot read {0}")]
    Read(PathBuf, #[source] io::Error),
    /// The settings do not match the client configuration schema.
    #[error("expected TOML with a server URL and optional boolean pretty_urls in {0}")]
    Config(PathBuf),
    /// The configured URL is unsuitable for authenticated requests.
    #[error(
        "use an HTTPS server URL without credentials, query or fragment (HTTP allowed on loopback)"
    )]
    Server,
    /// The credential is not a single bearer token.
    #[error("expected one bearer token in {0}")]
    Token(PathBuf),
    /// The supplied link does not identify a publication on this server.
    #[error("expected a file or site root URL under {0}")]
    Link(Url),
    /// An expiry duration must fit in one HTTP header.
    #[error("invalid expiry duration")]
    Expiry,
    /// The HTTP client could not send or receive the request.
    #[error(transparent)]
    Http(#[from] reqwest::Error),
    /// The server rejected or redirected the request.
    #[error("server returned HTTP {0}")]
    Status(StatusCode),
    /// The server did not return a readable upload link.
    #[error("cannot read the upload URL")]
    Response(#[source] io::Error),
}

/// Describes the public endpoint and its link format.
#[derive(Deserialize)]
struct Config {
    /// Trusted base URL, including any deployment prefix.
    server: String,
    /// Whether the proxy accepts filename suffixes as path prefixes.
    #[serde(default)]
    pretty_urls: bool,
}

/// Holds the endpoint and credentials for a single invocation.
pub struct Client {
    /// Base URL ending in a slash.
    server: Url,
    /// Whether to print filename-preserving links.
    pretty_urls: bool,
    /// Credential for upload and deletion only.
    token: Secret<String>,
    /// Transport shared with the public site availability check.
    http: reqwest::blocking::Client,
}

impl Client {
    /// Reads settings and credentials before opening any connection.
    pub fn load(dir: &Path) -> Result<Self, Error> {
        let config_path = dir.join("config.toml");
        let text =
            fs::read_to_string(&config_path).map_err(|e| Error::Read(config_path.clone(), e))?;
        let config: Config = toml::from_str(&text).map_err(|_| Error::Config(config_path))?;
        let server = server_url(&config.server)?;
        let path = dir.join("token");
        let token =
            Secret::new(fs::read_to_string(&path).map_err(|e| Error::Read(path.clone(), e))?)
                .map_revealed(|raw| raw.trim().to_owned());
        let value = token.reveal_str().trim_end_matches('=');
        if value.is_empty()
            || !value
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"._~+/-".contains(&b))
        {
            return Err(Error::Token(path));
        }
        let http = reqwest::blocking::Client::builder()
            .redirect(redirect::Policy::none())
            .timeout(None)
            .build()?;
        Ok(Self {
            server,
            pretty_urls: config.pretty_urls,
            token,
            http,
        })
    }

    /// Sends an authenticated multipart upload and verifies site links anonymously.
    pub fn upload(&self, part: Part, site: bool, expire: Option<&str>) -> Result<String, Error> {
        let mut request = self
            .http
            .post(self.server.clone())
            .bearer_auth(self.token.reveal_str())
            .multipart(Form::new().part("file", part));
        if let Some(duration) = expire {
            if duration.is_empty() || duration.contains(char::is_control) {
                return Err(Error::Expiry);
            }
            request = request.header("expire", duration);
        }
        let mut body = String::new();
        send(request)?
            .take(MAX_RESPONSE + 1)
            .read_to_string(&mut body)
            .map_err(Error::Response)?;
        let url = body.trim();
        let path = relative_path(&self.server, url)?;
        if body.len() as u64 > MAX_RESPONSE || path.contains('/') {
            return Err(Error::Link(self.server.clone()));
        }
        if site {
            if !is_archive(path) {
                return Err(Error::Link(self.server.clone()));
            }
            let root = format!("{}sites/{path}/", self.server);
            send(self.http.head(&root).timeout(Duration::from_secs(60)))?;
            return Ok(root);
        }
        if self.pretty_urls
            && let Some(pretty) = pretty_path(path)
        {
            return Ok(format!("{}{pretty}", self.server));
        }
        Ok(url.to_owned())
    }

    /// Deletes the backing file, never an individual site asset.
    pub fn delete(&self, url: &str) -> Result<(), Error> {
        let path = delete_path(&self.server, url)?;
        send(
            self.http
                .delete(format!("{}{path}", self.server))
                .bearer_auth(self.token.reveal_str()),
        )?;
        Ok(())
    }
}

/// Requires a successful response even when the server offers a redirect.
fn send(request: RequestBuilder) -> Result<Response, Error> {
    let response = request.send()?;
    if !response.status().is_success() {
        return Err(Error::Status(response.status()));
    }
    Ok(response)
}

/// Validates the configured origin before attaching any credentials.
fn server_url(raw: &str) -> Result<Url, Error> {
    let server =
        Url::parse(&format!("{}/", raw.trim_end_matches('/'))).map_err(|_| Error::Server)?;
    let local = matches!(server.host_str(), Some("localhost" | "127.0.0.1" | "[::1]"));
    if !(server.scheme() == "https" || local && server.scheme() == "http")
        || raw.contains(['?', '#', '\\'])
        || raw.contains(char::is_whitespace)
        || raw.contains(char::is_control)
        || raw
            .split_once("://")
            .and_then(|(_, rest)| rest.split('/').next())
            .is_none_or(|host| host.is_empty() || host.contains('@'))
        || !server.username().is_empty()
        || server.password().is_some()
    {
        return Err(Error::Server);
    }
    Ok(server)
}

/// Checks the raw path before URL parsing can normalize away traversal segments.
fn relative_path<'a>(server: &Url, url: &'a str) -> Result<&'a str, Error> {
    let invalid = || Error::Link(server.clone());
    let path = url.strip_prefix(server.as_str()).ok_or_else(invalid)?;
    if path.is_empty() || path.contains(['?', '#']) || path.contains(char::is_whitespace) {
        return Err(invalid());
    }
    for segment in path.split('/') {
        let decoded = percent_decode_str(segment)
            .decode_utf8()
            .map_err(|_| invalid())?;
        if matches!(&*decoded, "." | "..")
            || decoded.contains(['/', '\\'])
            || decoded.contains(char::is_control)
        {
            return Err(invalid());
        }
    }
    Ok(path)
}

/// Recognizes the archive names accepted by the static site route.
fn is_archive(name: &str) -> bool {
    name.ends_with(".zip")
        && name
            .as_bytes()
            .first()
            .is_some_and(u8::is_ascii_alphanumeric)
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
}

/// Recognizes current and legacy alphanumeric suffixes.
fn is_id(id: &str) -> bool {
    matches!(id.len(), 8 | 20) && id.bytes().all(|b| b.is_ascii_alphanumeric())
}

/// Moves a Rustypaste suffix out of the filename for compatible proxies.
fn pretty_path(path: &str) -> Option<String> {
    let (stem, extension) = path.rsplit_once('.')?;
    let (name, id) = stem.rsplit_once('.')?;
    (is_id(id) && !name.is_empty() && !extension.is_empty())
        .then(|| format!("{id}/{name}.{extension}"))
}

/// Resolves native, pretty and site root links to deletable paths.
fn delete_path<'a>(server: &Url, url: &'a str) -> Result<&'a str, Error> {
    let path = relative_path(server, url)?;
    match path.split_once('/') {
        None => Ok(path),
        Some(("sites", rest)) => {
            let name = rest.strip_suffix('/').unwrap_or(rest);
            if is_archive(name) {
                Ok(name)
            } else {
                Err(Error::Link(server.clone()))
            }
        }
        Some((id, file)) if is_id(id) && !file.is_empty() && !file.contains('/') => Ok(path),
        _ => Err(Error::Link(server.clone())),
    }
}

#[cfg(test)]
mod tests {
    //! Exercises configuration and link handling without contacting a server.

    use std::fs;

    use super::{Client, delete_path, pretty_path, server_url};

    /// Rejects missing or malformed settings and multiline credentials locally.
    #[test]
    fn requires_explicit_settings_and_one_token() -> std::io::Result<()> {
        let dir = tempfile::tempdir()?;
        let load = || Client::load(dir.path());
        let config = dir.path().join("config.toml");
        let token = dir.path().join("token");
        assert!(load().is_err());
        fs::write(&token, "test\n")?;
        for text in ["", "server = 'https://example.org'\npretty_urls = 'no'"] {
            fs::write(&config, text)?;
            assert!(load().is_err());
        }
        fs::write(&config, "server = 'https://example.org/files'")?;
        let client = load().expect("valid client");
        assert_eq!(client.server.as_str(), "https://example.org/files/");
        assert!(!client.pretty_urls);
        fs::remove_file(&token)?;
        assert!(load().is_err());
        for value in [" ", "first\nsecond", "abc=def", "==="] {
            fs::write(&token, value)?;
            assert!(load().is_err());
        }
        Ok(())
    }

    /// Allows plain HTTP only for local testing.
    #[test]
    fn validates_server_before_authentication() {
        assert!(server_url("http://[::1]:8000").is_ok());
        for url in [
            "http://example.org",
            "https://user@example.org",
            "https://example.org?x",
            "https://example.org/#x",
            "https:///example.org",
        ] {
            assert!(server_url(url).is_err(), "{url}");
        }
    }

    /// Keeps deletions under the configured prefix and maps site roots to ZIPs.
    #[test]
    fn resolves_only_publication_links() {
        let server = server_url("https://example.org/files").expect("valid URL");
        for path in ["a.txt", "abcdefgh/a.txt", "0123456789abcdefghij/a.txt"] {
            assert_eq!(
                delete_path(&server, &format!("{server}{path}")).expect("file"),
                path
            );
        }
        for suffix in ["", "/"] {
            assert_eq!(
                delete_path(&server, &format!("{server}sites/test.zip{suffix}")).expect("site"),
                "test.zip"
            );
        }
        for url in [
            "https://example.org@other.org/files/a",
            "https://example.org/other/a",
            "http://example.org/files/a",
        ] {
            assert!(delete_path(&server, url).is_err());
        }
        for path in [
            "",
            "..",
            "%2e%2e",
            "a%2fb",
            "a?x",
            "a#x",
            "//other.org",
            "sites/test.zip/page",
        ] {
            assert!(
                delete_path(&server, &format!("{server}{path}")).is_err(),
                "{path}"
            );
        }
    }

    /// Preserves the filename when moving a recognized suffix.
    #[test]
    fn pretty_links_require_a_known_id() {
        assert_eq!(
            pretty_path("a.b.12345678.txt").as_deref(),
            Some("12345678/a.b.txt")
        );
        assert_eq!(
            pretty_path("a.0123456789abcdefghij.txt").as_deref(),
            Some("0123456789abcdefghij/a.txt")
        );
        assert_eq!(pretty_path("a.short.txt"), None);
        assert_eq!(pretty_path("a.1234567-.txt"), None);
    }
}
