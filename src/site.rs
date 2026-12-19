//! Prepares bounded ZIP uploads without extracting supplied archives.

use std::fs::File;
use std::io::{self, Read, Seek};
use std::path::Path;

use walkdir::WalkDir;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

/// Limits both the upload and its expanded contents.
const MAX_SIZE: u64 = 64 * 1024 * 1024;
/// Bounds each file served from an archive.
const MAX_MEMBER: u64 = 16 * 1024 * 1024;
/// Bounds archive metadata and directory traversal.
const MAX_ENTRIES: usize = 4096;

/// Tracks the same limits for supplied and generated archives.
#[derive(Default)]
struct Budget {
    /// Number of members encountered.
    count: usize,
    /// Combined uncompressed size in bytes.
    total: u64,
}

impl Budget {
    /// Charges a member before reading its contents.
    fn add(&mut self, size: u64) -> io::Result<()> {
        if self.count >= MAX_ENTRIES || size > MAX_MEMBER || self.total + size > MAX_SIZE {
            return Err(io::Error::other(
                "website exceeds limits: 4096 entries, 64 MiB total, 16 MiB per file",
            ));
        }
        self.count += 1;
        self.total += size;
        Ok(())
    }
}

/// Opens a validated archive at its beginning, ready to stream.
pub fn open(source: &Path) -> io::Result<File> {
    let mut file = if source.is_dir() {
        pack(source)?
    } else if source.metadata()?.is_file() {
        File::open(source)?
    } else {
        return Err(io::Error::other("expected a website directory or ZIP file"));
    };
    if file.metadata()?.len() > MAX_SIZE {
        return Err(io::Error::other("website ZIP exceeds 64 MiB"));
    }
    let mut archive = ZipArchive::new(&mut file)?;
    if archive.index_for_name("index.html").is_none() {
        return Err(io::Error::other(
            "website ZIP must contain index.html at its root",
        ));
    }
    let mut budget = Budget::default();
    for i in 0..archive.len() {
        budget.add(archive.by_index_raw(i)?.size())?;
    }
    file.rewind()?;
    Ok(file)
}

/// Archives visible regular files relative to the site root.
fn pack(root: &Path) -> io::Result<File> {
    if !root.join("index.html").is_file() {
        return Err(io::Error::other(
            "website directory must contain index.html at its root",
        ));
    }
    let mut zip = ZipWriter::new(tempfile::tempfile()?);
    let options = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
    let mut budget = Budget::default();
    for entry in WalkDir::new(root)
        .min_depth(1)
        .sort_by_file_name()
        .into_iter()
        .filter_entry(|e| !e.file_name().as_encoded_bytes().starts_with(b"."))
    {
        let entry = entry?;
        if entry.file_type().is_dir() {
            continue;
        }
        if !entry.file_type().is_file() {
            return Err(io::Error::other(
                "website directories cannot contain links or special files",
            ));
        }
        let path = entry.path();
        let name = path.strip_prefix(root).map_err(io::Error::other)?;
        let file = File::open(path)?;
        let size = file.metadata()?.len();
        budget.add(size)?;
        zip.start_file_from_path(name, options)?;
        if io::copy(&mut file.take(size + 1), &mut zip)? != size {
            return Err(io::Error::other("website file changed during upload"));
        }
    }
    Ok(zip.finish()?)
}

#[cfg(test)]
mod tests {
    //! Checks site packaging and resource limits.

    use std::fs;
    use std::io::{self, Read};
    use std::os::unix::fs::symlink;

    use zip::ZipArchive;

    use super::{Budget, MAX_ENTRIES, MAX_MEMBER, MAX_SIZE, open};

    /// Publishes visible files relative to the root and refuses links.
    #[test]
    fn directory_contents() -> io::Result<()> {
        let dir = tempfile::tempdir()?;
        let root = dir.path();
        fs::create_dir(root.join(".hidden"))?;
        fs::write(root.join(".hidden/key"), "private")?;
        fs::write(root.join(".secret"), "private")?;
        fs::create_dir(root.join("assets"))?;
        fs::write(root.join("assets/style.css"), "body {}")?;
        assert!(open(root).is_err());
        fs::write(root.join("index.html"), "hello")?;
        let archive = ZipArchive::new(open(root)?)?;
        assert_eq!(
            archive.file_names().collect::<Vec<_>>(),
            ["assets/style.css", "index.html"]
        );
        symlink(root.join(".secret"), root.join("link"))?;
        assert!(open(root).is_err());
        Ok(())
    }

    /// Preserves a supplied archive byte for byte and rejects invalid ZIPs.
    #[test]
    fn supplied_zip() -> io::Result<()> {
        let dir = tempfile::tempdir()?;
        fs::write(dir.path().join("index.html"), "hello")?;
        let mut bytes = Vec::new();
        open(dir.path())?.read_to_end(&mut bytes)?;
        let path = dir.path().join("input.zip");
        fs::write(&path, &bytes)?;
        let mut uploaded = Vec::new();
        open(&path)?.read_to_end(&mut uploaded)?;
        assert_eq!(uploaded, bytes);
        fs::write(&path, b"not an archive")?;
        assert!(open(&path).is_err());
        Ok(())
    }

    /// Rejects oversized members, expanded contents and entry counts.
    #[test]
    fn archive_limits() -> io::Result<()> {
        let mut budget = Budget::default();
        assert!(budget.add(u64::MAX).is_err());
        for _ in 0..MAX_SIZE / MAX_MEMBER {
            budget.add(MAX_MEMBER)?;
        }
        assert!(budget.add(1).is_err());
        for _ in budget.count..MAX_ENTRIES {
            budget.add(0)?;
        }
        assert!(budget.add(0).is_err());
        Ok(())
    }
}
