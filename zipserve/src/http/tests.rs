//! Exercises the HTTP contract and streaming resource lifecycle.

use std::{fs::File, io::Write, num::NonZeroUsize, path::Path, time::Duration};

use axum::{
    Router,
    body::{Body, to_bytes},
    http::{Method, Request, StatusCode, header},
    response::Response,
};
use tempfile::TempDir;
use tower::ServiceExt;
use zip::{CompressionMethod, ZipWriter, write::SimpleFileOptions};

use super::router;
use crate::config::Config;

/// Owns a temporary archive and the binary content used to verify streaming.
struct Fixture {
    /// Retains the archive directory for the lifetime of each test.
    directory: TempDir,
    /// Provides content larger than the streaming channel capacity.
    payload: Vec<u8>,
}

impl Fixture {
    /// Creates both compressed and stored entries, directories, and a symlink.
    fn new() -> Self {
        let directory = TempDir::new().expect("temporary directory");
        let payload: Vec<u8> = (0..512 * 1024).map(|index| (index % 251) as u8).collect();
        let fixture = Self { directory, payload };
        fixture.write_archive(b"<h1>hello</h1>");
        fixture
    }

    /// Creates an archive generation with a selectable index page.
    fn write_archive(&self, index: &[u8]) {
        let path = self.directory.path().join("next.zip");
        let mut zip = ZipWriter::new(File::create(&path).expect("create ZIP"));
        for (name, bytes, method) in [
            ("index.html", index, CompressionMethod::Deflated),
            (
                "images/baz.png",
                self.payload.as_slice(),
                CompressionMethod::Deflated,
            ),
            ("plain.txt", b"plain".as_slice(), CompressionMethod::Stored),
            (
                "docs/index.html",
                b"docs".as_slice(),
                CompressionMethod::Stored,
            ),
            (
                "space #?%.txt",
                b"encoded".as_slice(),
                CompressionMethod::Deflated,
            ),
            ("%2e.txt", b"once".as_slice(), CompressionMethod::Stored),
        ] {
            zip.start_file(
                name,
                SimpleFileOptions::default().compression_method(method),
            )
            .expect("start entry");
            zip.write_all(bytes).expect("write entry");
        }
        zip.add_directory("empty/", SimpleFileOptions::default())
            .expect("directory");
        zip.add_symlink("link", "plain.txt", SimpleFileOptions::default())
            .expect("symlink");
        zip.finish().expect("finish ZIP");
        std::fs::rename(path, self.directory.path().join("site.zip")).expect("replace archive");
    }

    /// Constructs an upstream request with the trusted archive path.
    fn request(&self, method: Method, uri: &str) -> Request<Body> {
        request(method, uri, &self.directory.path().join("site.zip"))
    }
}

/// Constructs a request for an arbitrary archive path.
fn request(method: Method, uri: &str, archive: &Path) -> Request<Body> {
    Request::builder()
        .method(method)
        .uri(uri)
        .header("x-zip-file", archive.to_str().expect("UTF-8 fixture path"))
        .body(Body::empty())
        .expect("request")
}

/// Executes one in-process HTTP request.
async fn send(app: &Router, request: Request<Body>) -> Response {
    app.clone()
        .oneshot(request)
        .await
        .expect("infallible router")
}

/// Collects a fixture-sized response body.
async fn body(response: Response) -> Vec<u8> {
    to_bytes(response.into_body(), 1024 * 1024)
        .await
        .expect("response body")
        .to_vec()
}

/// Serves compressed and stored entries with correct HTTP metadata and decoding.
#[tokio::test]
async fn serves_entries_and_indexes() {
    let fixture = Fixture::new();
    let app = router(&Config::default());
    for (uri, expected, mime) in [
        ("/", b"<h1>hello</h1>".as_slice(), "text/html"),
        (
            "/index.html?ignored=1",
            b"<h1>hello</h1>".as_slice(),
            "text/html",
        ),
        ("/docs/", b"docs".as_slice(), "text/html"),
        ("/images/baz.png", fixture.payload.as_slice(), "image/png"),
        ("/plain.txt", b"plain".as_slice(), "text/plain"),
        (
            "/space%20%23%3F%25.txt",
            b"encoded".as_slice(),
            "text/plain",
        ),
        ("/%252e.txt", b"once".as_slice(), "text/plain"),
    ] {
        let response = send(&app, fixture.request(Method::GET, uri)).await;
        assert_eq!(response.status(), StatusCode::OK, "{uri}");
        assert_eq!(response.headers()[header::CONTENT_TYPE], mime);
        assert_eq!(
            response.headers()[header::CONTENT_LENGTH],
            expected.len().to_string()
        );
        assert_eq!(body(response).await, expected, "{uri}");
        let response = send(&app, fixture.request(Method::HEAD, uri)).await;
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(
            response.headers()[header::CONTENT_LENGTH],
            expected.len().to_string()
        );
        assert!(body(response).await.is_empty());
    }
    let unicode_path = fixture.directory.path().join("caf\u{e9}.zip");
    std::fs::rename(fixture.directory.path().join("site.zip"), &unicode_path)
        .expect("rename archive");
    let response = send(&app, request(Method::GET, "/plain.txt", &unicode_path)).await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(body(response).await, b"plain");
}

/// Distinguishes missing entries, invalid proxy requests, and broken archives.
#[tokio::test]
async fn reports_request_and_archive_errors() {
    let fixture = Fixture::new();
    let app = router(&Config::default());
    for uri in ["/absent", "/empty/", "/link", "/docs", "/PLAIN.txt"] {
        assert_eq!(
            send(&app, fixture.request(Method::GET, uri)).await.status(),
            StatusCode::NOT_FOUND
        );
    }
    let missing = Request::builder()
        .uri("/")
        .body(Body::empty())
        .expect("request");
    assert_eq!(send(&app, missing).await.status(), StatusCode::BAD_REQUEST);
    assert_eq!(
        send(&app, request(Method::GET, "/", Path::new("relative.zip")))
            .await
            .status(),
        StatusCode::BAD_REQUEST
    );
    let mut duplicate = fixture.request(Method::GET, "/");
    duplicate
        .headers_mut()
        .append("x-zip-file", "/other.zip".parse().expect("header"));
    assert_eq!(
        send(&app, duplicate).await.status(),
        StatusCode::BAD_REQUEST
    );
    assert_eq!(
        send(&app, fixture.request(Method::GET, "/%FF"))
            .await
            .status(),
        StatusCode::BAD_REQUEST
    );
    let response = send(&app, fixture.request(Method::POST, "/")).await;
    assert_eq!(response.status(), StatusCode::METHOD_NOT_ALLOWED);
    assert_eq!(response.headers()[header::ALLOW], "GET,HEAD");
    let missing_path = fixture.directory.path().join("missing.zip");
    assert_eq!(
        send(&app, request(Method::GET, "/", &missing_path))
            .await
            .status(),
        StatusCode::NOT_FOUND
    );
    let bad_path = fixture.directory.path().join("broken.zip");
    std::fs::write(&bad_path, b"not a ZIP").expect("write broken archive");
    assert_eq!(
        send(&app, request(Method::GET, "/", &bad_path))
            .await
            .status(),
        StatusCode::INTERNAL_SERVER_ERROR
    );
    let limited = router(&Config {
        max_entry_bytes: 4,
        ..Config::default()
    });
    assert_eq!(
        send(&limited, fixture.request(Method::GET, "/plain.txt"))
            .await
            .status(),
        StatusCode::PAYLOAD_TOO_LARGE
    );
}

/// Preserves open archive generations but sees replacements on subsequent requests.
#[tokio::test]
async fn handles_replacement_and_deletion() {
    let fixture = Fixture::new();
    let app = router(&Config::default());
    let previous = send(&app, fixture.request(Method::GET, "/images/baz.png")).await;
    fixture.write_archive(b"new index");
    assert_eq!(body(previous).await, fixture.payload);
    assert_eq!(
        body(send(&app, fixture.request(Method::GET, "/")).await).await,
        b"new index"
    );
    std::fs::remove_file(fixture.directory.path().join("site.zip")).expect("delete archive");
    assert_eq!(
        send(&app, fixture.request(Method::GET, "/")).await.status(),
        StatusCode::NOT_FOUND
    );
}

/// Applies backpressure and releases a reader when the client drops its body.
#[tokio::test]
async fn limits_concurrency_and_releases_disconnected_streams() {
    let fixture = Fixture::new();
    let app = router(&Config {
        max_concurrent_requests: NonZeroUsize::new(1).expect("nonzero"),
        ..Config::default()
    });
    let slow = send(&app, fixture.request(Method::GET, "/images/baz.png")).await;
    let busy = send(&app, fixture.request(Method::GET, "/plain.txt")).await;
    assert_eq!(busy.status(), StatusCode::SERVICE_UNAVAILABLE);
    assert_eq!(busy.headers()[header::RETRY_AFTER], "1");
    drop(slow);
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let response = send(&app, fixture.request(Method::GET, "/plain.txt")).await;
            if response.status() != StatusCode::SERVICE_UNAVAILABLE {
                assert_eq!(response.status(), StatusCode::OK);
                assert_eq!(body(response).await, b"plain");
                break;
            }
            tokio::task::yield_now().await;
        }
    })
    .await
    .expect("reader released after disconnect");
}
