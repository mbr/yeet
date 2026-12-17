//! Binds Unix listeners while recovering sockets left behind by crashes.

use std::{io, os::unix::fs::FileTypeExt, path::Path};

use tokio::{
    fs,
    net::{UnixListener, UnixStream},
};

/// Removes only stale sockets, preserving active listeners and other files.
pub async fn bind(path: &Path) -> io::Result<UnixListener> {
    match fs::symlink_metadata(path).await {
        Ok(metadata) if metadata.file_type().is_socket() => match UnixStream::connect(path).await {
            Ok(_) => return Err(io::Error::new(io::ErrorKind::AddrInUse, "socket is active")),
            Err(error) if error.kind() == io::ErrorKind::ConnectionRefused => {
                fs::remove_file(path).await?;
            }
            Err(error) => return Err(error),
        },
        Ok(_) => return Err(io::Error::new(io::ErrorKind::AlreadyExists, "not a socket")),
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => return Err(error),
    }
    UnixListener::bind(path)
}

#[cfg(test)]
mod tests {
    use std::{fs, io};

    use tempfile::tempdir;

    use super::bind;

    /// Recovers stale sockets without deleting active sockets or regular files.
    #[tokio::test]
    async fn recovers_only_stale_sockets() {
        let directory = tempdir().expect("temporary directory");
        let path = directory.path().join("http.sock");
        let listener = bind(&path).await.expect("bind new socket");
        assert_eq!(
            bind(&path).await.expect_err("active socket").kind(),
            io::ErrorKind::AddrInUse
        );
        drop(listener);
        drop(bind(&path).await.expect("recover stale socket"));
        fs::remove_file(&path).expect("remove stale socket");
        fs::write(&path, "keep").expect("write regular file");
        assert_eq!(
            bind(&path).await.expect_err("regular file").kind(),
            io::ErrorKind::AlreadyExists
        );
        assert_eq!(fs::read(&path).expect("preserved file"), b"keep");
    }
}
