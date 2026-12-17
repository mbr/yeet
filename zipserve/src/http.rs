//! Adapts trusted proxy requests to streaming ZIP responses.

use std::{io, path::PathBuf, sync::Arc};

use axum::{
    Router,
    body::Body,
    extract::State,
    http::{HeaderMap, Method, StatusCode, Uri, header},
    response::{IntoResponse, Response},
    routing::get,
};
use percent_encoding::percent_decode_str;
use tokio::sync::{Semaphore, mpsc};
use tokio_stream::wrappers::ReceiverStream;
use zip::result::ZipError;

use crate::{archive, config::Config};

/// Shares admission control and entry limits across requests.
#[derive(Clone)]
struct App {
    /// Bounds active blocking archive readers.
    readers: Arc<Semaphore>,
    /// Bounds the uncompressed size of a served entry.
    max_entry_bytes: u64,
}

/// Builds a router that accepts entry paths at any depth.
pub fn router(config: &Config) -> Router {
    Router::new().fallback(get(serve)).with_state(App {
        readers: Arc::new(Semaphore::new(config.max_concurrent_requests.get())),
        max_entry_bytes: config.max_entry_bytes,
    })
}

/// Serves an entry selected by the URI and the trusted archive header.
#[tracing::instrument(skip(app, headers), fields(archive))]
async fn serve(State(app): State<App>, method: Method, uri: Uri, headers: HeaderMap) -> Response {
    let mut paths = headers.get_all("x-zip-file").iter();
    let Some(path) = paths
        .next()
        .and_then(|value| std::str::from_utf8(value.as_bytes()).ok())
    else {
        return StatusCode::BAD_REQUEST.into_response();
    };
    if paths.next().is_some() || !path.starts_with('/') {
        return StatusCode::BAD_REQUEST.into_response();
    }
    tracing::Span::current().record("archive", path);
    let path = PathBuf::from(path);
    let Ok(decoded) = percent_decode_str(uri.path()).decode_utf8() else {
        return StatusCode::BAD_REQUEST.into_response();
    };
    let mut name = decoded.strip_prefix('/').unwrap_or(&decoded).to_owned();
    if name.is_empty() || name.ends_with('/') {
        name.push_str("index.html");
    }
    let Ok(permit) = app.readers.try_acquire_owned() else {
        return (
            StatusCode::SERVICE_UNAVAILABLE,
            [(header::RETRY_AFTER, "1")],
        )
            .into_response();
    };
    let prepared = tokio::task::spawn_blocking(move || {
        let entry = archive::Entry::open(&path, &name, app.max_entry_bytes);
        (entry, permit)
    })
    .await;
    let (entry, permit) = match prepared {
        Ok((Ok(entry), permit)) => (entry, permit),
        Ok((Err(error), _permit)) => return archive_error(error),
        Err(error) => {
            tracing::error!(%error, "archive worker failed");
            return StatusCode::INTERNAL_SERVER_ERROR.into_response();
        }
    };
    let size = entry.size;
    let content_type = entry.content_type.clone();
    let body = if method == Method::HEAD {
        Body::empty()
    } else {
        let (sender, receiver) = mpsc::channel(2);
        let span = tracing::Span::current();
        tokio::task::spawn_blocking(move || {
            let _permit = permit;
            let _span = span.enter();
            entry.stream(sender);
        });
        Body::from_stream(ReceiverStream::new(receiver))
    };
    (
        [
            (header::CONTENT_TYPE, content_type),
            (header::CONTENT_LENGTH, size.to_string()),
        ],
        body,
    )
        .into_response()
}

/// Maps archive failures without exposing filesystem details in responses.
fn archive_error(error: archive::Error) -> Response {
    let status = match &error {
        archive::Error::NotFound | archive::Error::Zip(ZipError::FileNotFound) => {
            StatusCode::NOT_FOUND
        }
        archive::Error::Open(error) if error.kind() == io::ErrorKind::NotFound => {
            StatusCode::NOT_FOUND
        }
        archive::Error::TooLarge => StatusCode::PAYLOAD_TOO_LARGE,
        archive::Error::Open(_) | archive::Error::Zip(_) => {
            tracing::warn!(%error, source = ?error, "archive lookup failed");
            StatusCode::INTERNAL_SERVER_ERROR
        }
    };
    status.into_response()
}

#[cfg(test)]
mod tests;
