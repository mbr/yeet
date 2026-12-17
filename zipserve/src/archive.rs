//! Opens ZIP entries and streams decompressed bytes without extracting files.

use std::{
    fs::File,
    io::{self, Read},
    path::Path,
};

use axum::body::Bytes;
use thiserror::Error;
use tokio::sync::mpsc;
use zip::{ZipArchive, result::ZipError};

/// Describes an archive lookup failure.
#[derive(Debug, Error)]
pub enum Error {
    /// Indicates that the archive could not be opened.
    #[error("cannot open archive")]
    Open(#[source] io::Error),
    /// Indicates malformed or unsupported archive content.
    #[error("cannot read ZIP archive")]
    Zip(#[source] ZipError),
    /// Indicates that no regular entry matches the request.
    #[error("entry not found")]
    NotFound,
    /// Indicates that an entry exceeds the configured limit.
    #[error("entry exceeds size limit")]
    TooLarge,
}

/// Holds an open archive and the selected entry's response metadata.
pub struct Entry {
    /// Keeps this request on the same archive even after atomic replacement.
    archive: ZipArchive<File>,
    /// Identifies the entry in the central directory.
    index: usize,
    /// Records the uncompressed response length.
    pub size: u64,
    /// Records the MIME type inferred from the entry name.
    pub content_type: String,
}

impl Entry {
    /// Opens an archive and locates a regular entry within it.
    pub fn open(path: &Path, name: &str, max_bytes: u64) -> Result<Self, Error> {
        let file = File::open(path).map_err(Error::Open)?;
        let mut archive = ZipArchive::new(file).map_err(Error::Zip)?;
        let index = archive.index_for_name(name).ok_or(Error::NotFound)?;
        let entry = archive.by_index(index).map_err(Error::Zip)?;
        if entry.is_dir() || entry.is_symlink() {
            return Err(Error::NotFound);
        }
        if entry.size() > max_bytes {
            return Err(Error::TooLarge);
        }
        let size = entry.size();
        drop(entry);
        Ok(Self {
            archive,
            index,
            size,
            content_type: mime_guess::from_path(name)
                .first_or_octet_stream()
                .to_string(),
        })
    }

    /// Streams bounded chunks, stopping when the receiver disconnects.
    pub fn stream(mut self, sender: mpsc::Sender<Result<Bytes, io::Error>>) {
        if let Err(error) = self.copy_to(&sender) {
            tracing::warn!(%error, "archive stream failed");
            let _ = sender.blocking_send(Err(error));
        }
    }

    /// Decompresses the selected entry while verifying its advertised length.
    fn copy_to(&mut self, sender: &mpsc::Sender<Result<Bytes, io::Error>>) -> io::Result<()> {
        let mut entry = self.archive.by_index(self.index)?;
        let mut remaining = self.size;
        let mut buffer = [0; 64 * 1024];
        loop {
            if sender.is_closed() {
                return Ok(());
            }
            let count = entry.read(&mut buffer)?;
            if count == 0 {
                return if remaining == 0 {
                    Ok(())
                } else {
                    Err(io::Error::new(
                        io::ErrorKind::UnexpectedEof,
                        "short ZIP entry",
                    ))
                };
            }
            remaining = remaining.checked_sub(count as u64).ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::InvalidData,
                    "ZIP entry exceeds declared size",
                )
            })?;
            if sender
                .blocking_send(Ok(Bytes::copy_from_slice(&buffer[..count])))
                .is_err()
            {
                return Ok(());
            }
        }
    }
}
