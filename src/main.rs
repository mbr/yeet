//! Publishes files and static sites to Rustypaste.

mod client;
mod site;

use std::env;
use std::error::Error;
use std::io::{self, Cursor, Write};
use std::path::PathBuf;
use std::process::ExitCode;

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use clap::Parser;
use image::{ImageFormat, Luma};
use qrcode::QrCode;
use reqwest::blocking::multipart::Part;

use client::Client;

/// Upload files to Rustypaste or delete them by URL.
#[derive(Parser)]
#[command(
    version,
    after_help = "Set server in $XDG_CONFIG_HOME/yeet/config.toml and save the bearer token in\n$XDG_CONFIG_HOME/yeet/token. XDG_CONFIG_HOME defaults to ~/.config.\nThe server sets the default expiry."
)]
struct Args {
    /// Publish a directory or ZIP with index.html (requires /sites/ support)
    #[arg(short, long)]
    site: bool,
    /// Display a QR code for the URL (requires Kitty graphics support)
    #[arg(short, long)]
    qr: bool,
    /// Override server expiry (e.g. 30d or 1000years)
    #[arg(long, value_name = "DURATION")]
    expire: Option<String>,
    /// Delete a file or site by URL
    #[arg(short, long, conflicts_with_all = ["site", "qr", "expire"])]
    delete: bool,
    /// File, website directory, or URL with --delete
    target: PathBuf,
}

/// Locates the same XDG configuration on Linux and macOS.
fn config_dir() -> io::Result<PathBuf> {
    env::var_os("XDG_CONFIG_HOME")
        .filter(|root| !root.is_empty())
        .map(PathBuf::from)
        .or_else(|| env::home_dir().map(|home| home.join(".config")))
        .map(|root| root.join("yeet"))
        .ok_or_else(|| io::Error::other("set XDG_CONFIG_HOME or HOME"))
}

/// Emits a PNG in chunks using the Kitty graphics protocol.
fn display_qr(url: &str, out: &mut impl Write) -> Result<(), Box<dyn Error>> {
    let image = QrCode::new(url)?
        .render::<Luma<u8>>()
        .module_dimensions(6, 6)
        .build();
    let mut png = Cursor::new(Vec::new());
    image.write_to(&mut png, ImageFormat::Png)?;
    let encoded = STANDARD.encode(png.into_inner());
    let mut chunks = encoded.as_bytes().chunks(4096);
    let mut metadata = "a=T,f=100,";
    while let Some(chunk) = chunks.next() {
        let more = u8::from(chunks.len() != 0);
        write!(out, "\x1b_G{metadata}q=2,m={more};")?;
        out.write_all(chunk)?;
        out.write_all(b"\x1b\\")?;
        metadata = "";
    }
    out.write_all(b"\r\n")?;
    Ok(())
}

/// Streams the selected upload or deletes a previously published link.
fn run(args: Args) -> Result<(), Box<dyn Error>> {
    let client = Client::load(&config_dir()?)?;
    if args.delete {
        client.delete(args.target.to_str().ok_or("expected a URL")?)?;
        return Ok(());
    }
    let part = if args.site {
        let archive = site::open(&args.target)?;
        let size = archive.metadata()?.len();
        Part::reader_with_length(archive, size).file_name("site.zip")
    } else {
        if args.target.is_dir() {
            return Err("directories require --site".into());
        }
        if !args.target.metadata()?.is_file() {
            return Err("input must be a regular file".into());
        }
        Part::file(args.target)?
    };
    let url = client.upload(part, args.site, args.expire.as_deref())?;
    let mut out = io::stdout().lock();
    if args.qr {
        display_qr(&url, &mut out)?;
    }
    writeln!(out, "{url}")?;
    Ok(())
}

/// Reports errors without printing request or credential data.
fn main() -> ExitCode {
    match run(Args::parse()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprint!("yeet: {error}");
            let mut cause = error.source();
            while let Some(source) = cause {
                eprint!(": {source}");
                cause = source.source();
            }
            eprintln!();
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    //! Verifies terminal output framing.

    use std::error::Error;

    use base64::Engine;
    use base64::engine::general_purpose::STANDARD;

    use super::display_qr;

    /// Checks that a terminal can reassemble a large QR image from Kitty chunks.
    #[test]
    fn qr_chunks_form_one_png() -> Result<(), Box<dyn Error>> {
        let mut output = Vec::new();
        display_qr(
            &format!("https://example.org/{}", "a".repeat(500)),
            &mut output,
        )?;
        let output = String::from_utf8(output)?;
        let chunks = output
            .trim_end()
            .split_terminator("\x1b\\")
            .collect::<Vec<_>>();
        assert!(chunks.len() > 1);
        let mut png = Vec::new();
        for (i, chunk) in chunks.iter().enumerate() {
            let (header, data) = chunk.split_once(';').ok_or("missing Kitty metadata")?;
            let action = if i == 0 { "a=T,f=100," } else { "" };
            let more = u8::from(i + 1 < chunks.len());
            assert_eq!(header, format!("\x1b_G{action}q=2,m={more}"));
            assert!(data.len() <= 4096);
            STANDARD.decode_vec(data, &mut png)?;
        }
        image::load_from_memory(&png)?;
        Ok(())
    }
}
