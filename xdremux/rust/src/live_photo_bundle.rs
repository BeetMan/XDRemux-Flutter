//! Apple Live Photo bundle (`.pvt`) packaging, cross-platform.
//!
//! A `.pvt` is the directory package AirDrop and Telegram use to carry one
//! Live Photo (UTI `com.apple.private.live-photo-bundle`, conforming to
//! `com.apple.live-photo`). Layout, taken from an iPhone 18 Pro / iOS 27.2
//! sample and accepted by macOS Photos as a single Live Photo asset
//! (2026-10-30):
//!
//! ```text
//! <name>.pvt/
//!   <stem>.heic        still with the Apple MakerNote content identifier
//!   <stem>.mov         paired MOV with the same content identifier
//!   metadata.plist     PFVideoComplementMetadataVersionKey = "1"
//! ```
//!
//! The media files are copied byte-for-byte from an already composed pair
//! (`live_photo::make_live_photo`); nothing is re-encoded here.

use std::fs;
use std::path::{Path, PathBuf};

use quick_xml::events::{BytesStart, Event};
use quick_xml::Reader;

use crate::live_photo;
use crate::live_photo_publish::{compare_file, parent_of, Publication};

pub const BUNDLE_EXTENSION: &str = "pvt";
pub const METADATA_FILE: &str = "metadata.plist";
const METADATA_VERSION_KEY: &str = "PFVideoComplementMetadataVersionKey";
/// Same metadata budget as the upstream/LibLivePhoto PVT reader (64 KiB).
const MAX_METADATA_PLIST_BYTES: usize = 64 * 1024;

/// `metadata.plist` byte-for-byte as iOS writes it (XML plist, trailing newline).
pub const METADATA_PLIST: &str = concat!(
    r#"<?xml version="1.0" encoding="UTF-8"?>"#,
    "\n",
    r#"<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">"#,
    "\n",
    r#"<plist version="1.0"><dict><key>PFVideoComplementMetadataVersionKey</key><string>1</string></dict></plist>"#,
    "\n",
);

const STILL_EXTENSIONS: &[&str] = &["heic", "heif", "jpg", "jpeg"];
const MOVIE_EXTENSIONS: &[&str] = &["mov"];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BundlePaths {
    pub bundle: PathBuf,
    pub still: PathBuf,
    pub movie: PathBuf,
}

fn has_extension(path: &Path, allowed: &[&str]) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .map(|e| allowed.iter().any(|a| e.eq_ignore_ascii_case(a)))
        .unwrap_or(false)
}

fn bundle_stem(bundle: &Path) -> Result<String, String> {
    if !has_extension(bundle, &[BUNDLE_EXTENSION]) {
        return Err(format!(
            "Live Photo bundle must end with .{BUNDLE_EXTENSION}"
        ));
    }
    bundle
        .file_stem()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .ok_or_else(|| "Live Photo bundle name is empty or not valid UTF-8".to_string())
}

fn invalid_plist(detail: impl AsRef<str>) -> String {
    format!(
        "{METADATA_FILE} is not a valid version-1 XML plist ({}); {}",
        METADATA_VERSION_KEY,
        detail.as_ref()
    )
}

fn next_plist_event<'a>(reader: &mut Reader<&'a [u8]>) -> Result<Event<'a>, String> {
    loop {
        match reader
            .read_event()
            .map_err(|e| invalid_plist(format!("XML parse error: {e}")))?
        {
            Event::Text(text) if text.as_bytes().iter().all(u8::is_ascii_whitespace) => {
                continue;
            }
            Event::Comment(_) => continue,
            other => return Ok(other),
        }
    }
}

fn has_no_attributes(start: &BytesStart<'_>) -> bool {
    start.attributes().next().is_none()
}

fn valid_root_plist_attributes(start: &BytesStart<'_>) -> Result<(), String> {
    let attrs = start
        .attributes()
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| invalid_plist(format!("plist attributes: {e}")))?;
    if attrs.is_empty()
        || (attrs.len() == 1
            && attrs[0].key.as_ref() == "version"
            && attrs[0].value.as_ref() == "1.0")
    {
        Ok(())
    } else {
        Err(invalid_plist("<plist> version must be \"1.0\""))
    }
}

/// Compare decoded keys, including numeric references to the version key.
fn read_plist_text(reader: &mut Reader<&[u8]>, tag: &str) -> Result<String, String> {
    let mut out = String::new();
    loop {
        match reader
            .read_event()
            .map_err(|e| invalid_plist(e.to_string()))?
        {
            Event::Text(text) => out.push_str(
                std::str::from_utf8(text.as_bytes()).map_err(|_| invalid_plist("invalid text"))?,
            ),
            // Foundation accepts CDATA and XML references in text-based
            // values. Inline comments are not plist character data.
            Event::CData(text) if matches!(tag, "key" | "string" | "real") => {
                out.push_str(text.as_ref());
            }
            Event::GeneralRef(reference) if matches!(tag, "key" | "string" | "real") => {
                if let Some(c) = reference
                    .resolve_char_ref()
                    .map_err(|e| invalid_plist(e.to_string()))?
                {
                    out.push(c);
                } else {
                    let name = reference.as_ref();
                    out.push_str(
                        quick_xml::escape::resolve_xml_entity(name)
                            .ok_or_else(|| invalid_plist("unknown XML entity"))?,
                    );
                }
            }
            Event::End(end) if end.name().as_ref() == tag => return Ok(out),
            _ => return Err(invalid_plist("expected text-only plist element")),
        }
    }
}

/// Validate ancillary metadata without building a second copy of the plist.
/// Containers retain whether the next entry requires a dictionary key.
fn validate_plist_value(reader: &mut Reader<&[u8]>, first: Event<'_>) -> Result<(), String> {
    let mut containers = Vec::new();
    let mut event = first;
    loop {
        let (start, empty) = match event {
            Event::Start(start) => (start, false),
            Event::Empty(start) => (start, true),
            _ => return Err(invalid_plist("expected plist value after key")),
        };
        if !has_no_attributes(&start) {
            return Err(invalid_plist("unexpected value attribute"));
        }
        let name = start.name();
        let tag = name.as_ref();
        match tag {
            "dict" | "array" => {
                if !empty {
                    containers.push(tag == "dict");
                }
            }
            "string" | "integer" | "real" | "data" | "date" | "true" | "false" => {
                let text = if empty {
                    String::new()
                } else {
                    read_plist_text(reader, tag)?
                };
                let value = text.as_str();
                let valid = match tag {
                    "integer" => {
                        let space = [' ', '\t', '\n', '\r'];
                        let number = value.trim_start_matches(space);
                        let negative = number.starts_with('-');
                        let digits = number
                            .strip_prefix(['+', '-'])
                            .unwrap_or(number)
                            .trim_start_matches(space);
                        let (digits, radix) = match digits
                            .strip_prefix("0x")
                            .or_else(|| digits.strip_prefix("0X"))
                        {
                            Some(hex) => (hex, 16),
                            None => (digits, 10),
                        };
                        !digits.starts_with('+')
                            && u64::from_str_radix(digits, radix)
                                .is_ok_and(|n| !negative || n <= i64::MIN.unsigned_abs())
                    }
                    "real" => {
                        // Foundation recognizes special values before scanning decimal numbers.
                        let magnitude = value.strip_prefix(['-', '+']).unwrap_or(value);
                        value.eq_ignore_ascii_case("nan")
                            || magnitude.eq_ignore_ascii_case("inf")
                            || magnitude.eq_ignore_ascii_case("infinity")
                            || (value.bytes().any(|b| b.is_ascii_digit())
                                && value
                                    .trim_start_matches([' ', '\t', '\n', '\r'])
                                    .parse::<f64>()
                                    .is_ok())
                    }
                    "true" | "false" => value.is_empty(),
                    "date" => {
                        let format = b"0000-00-00T00:00:00Z";
                        value.len() == format.len()
                            && value.bytes().zip(format).all(|(byte, &part)| {
                                if part == b'0' {
                                    byte.is_ascii_digit()
                                } else {
                                    byte == part
                                }
                            })
                    }
                    "data" => value.bytes().all(|b| {
                        b.is_ascii_alphanumeric()
                            || b.is_ascii_whitespace()
                            || matches!(b, b'+' | b'/' | b'=')
                    }),
                    _ => true,
                };
                if !valid {
                    return Err(invalid_plist("invalid plist scalar"));
                }
            }
            _ => return Err(invalid_plist("unexpected element in plist value")),
        }
        loop {
            let Some(&dict) = containers.last() else {
                return Ok(());
            };
            event = next_plist_event(reader)?;
            if matches!(event, Event::End(_)) {
                containers.pop();
                continue;
            }
            if dict {
                match event {
                    Event::Start(key)
                        if key.name().as_ref() == "key" && has_no_attributes(&key) =>
                    {
                        if read_plist_text(reader, "key")? == METADATA_VERSION_KEY {
                            return Err(invalid_plist(
                                "version key must not appear in a nested dictionary",
                            ));
                        }
                    }
                    _ => return Err(invalid_plist("missing dictionary key")),
                }
                event = next_plist_event(reader)?;
            }
            break;
        }
    }
}

/// Validate Apple's PVT XML property-list contract: one complete XML document
/// whose root `<plist>` holds a root `<dict>` containing a unique direct
/// `PFVideoComplementMetadataVersionKey` key with value `<string>1</string>`.
/// Other keys with well-formed values are allowed. Comments, nested keys,
/// truncated XML, mismatched tags, extra documents and trailing non-whitespace
/// content do not satisfy or extend the version entry. Never writes the file.
fn validate_metadata_plist(bytes: &[u8]) -> Result<(), String> {
    if bytes.len() > MAX_METADATA_PLIST_BYTES {
        return Err(invalid_plist("metadata.plist exceeds 64 KiB"));
    }
    let text = std::str::from_utf8(bytes)
        .map_err(|_| invalid_plist("metadata.plist is not valid UTF-8"))?;
    let mut reader = Reader::from_str(text);

    // Prolog: optional single XML declaration (literal first token), then optional single DOCTYPE.
    let mut seen_decl = false;
    let mut seen_doctype = false;
    let mut token_index = 0usize;
    loop {
        match reader.read_event() {
            Ok(Event::Text(ref t)) if t.as_bytes().iter().all(u8::is_ascii_whitespace) => {
                token_index += 1;
                continue;
            }
            Ok(Event::Comment(_)) => {
                token_index += 1;
                continue;
            }
            Ok(Event::Decl(_)) if token_index == 0 && !seen_decl && !seen_doctype => {
                seen_decl = true;
            }
            Ok(Event::DocType(_)) if !seen_doctype => {
                seen_doctype = true;
            }
            Ok(Event::Start(start)) if start.name().as_ref() == "plist" => {
                valid_root_plist_attributes(&start)?;
                break;
            }
            Ok(_) => return Err(invalid_plist("expected <plist> root element")),
            Err(e) => return Err(invalid_plist(format!("XML parse error: {e}"))),
        }
        token_index += 1;
    }

    // Single root <dict> directly under <plist>.
    match next_plist_event(&mut reader)? {
        Event::Start(start) if start.name().as_ref() == "dict" && has_no_attributes(&start) => {}
        _ => {
            return Err(invalid_plist(
                "expected a single root <dict> with no attributes",
            ))
        }
    }

    let mut version_seen = false;
    loop {
        match next_plist_event(&mut reader)? {
            Event::End(end) if end.name().as_ref() == "dict" => break,
            Event::Start(start) if start.name().as_ref() == "key" && has_no_attributes(&start) => {
                let key = read_plist_text(&mut reader, "key")?;
                let value = next_plist_event(&mut reader)?;
                if key == METADATA_VERSION_KEY {
                    if version_seen {
                        return Err(invalid_plist(
                            "duplicate PFVideoComplementMetadataVersionKey",
                        ));
                    }
                    version_seen = true;
                    match value {
                        Event::Start(s)
                            if s.name().as_ref() == "string" && has_no_attributes(&s) =>
                        {
                            if read_plist_text(&mut reader, "string")? != "1" {
                                return Err(invalid_plist(
                                    "version value must be <string>1</string>",
                                ));
                            }
                        }
                        _ => return Err(invalid_plist("version value must be <string>1</string>")),
                    }
                } else {
                    validate_plist_value(&mut reader, value)?;
                }
            }
            _ => {
                return Err(invalid_plist(
                    "root <dict> entries must be <key> followed by one value",
                ))
            }
        }
    }

    match next_plist_event(&mut reader)? {
        Event::End(end) if end.name().as_ref() == "plist" => {}
        _ => {
            return Err(invalid_plist(
                "expected </plist> immediately after root </dict>",
            ))
        }
    }

    // Exactly one XML document; only whitespace or comments may follow.
    loop {
        match reader
            .read_event()
            .map_err(|e| invalid_plist(format!("trailing XML parse error: {e}")))?
        {
            Event::Eof => break,
            Event::Text(text) if text.as_bytes().iter().all(u8::is_ascii_whitespace) => {}
            Event::Comment(_) => {}
            _ => return Err(invalid_plist("trailing content after </plist>")),
        }
    }

    if !version_seen {
        return Err(invalid_plist("root <dict> lacks version key"));
    }
    Ok(())
}

/// Locate the still and movie inside an existing bundle. Requires
/// `metadata.plist` with a valid version-1 root version entry and exactly one
/// still and one MOV sharing a file stem; hidden files (`.DS_Store`,
/// AppleDouble) are ignored.
pub fn read_bundle(bundle: &Path) -> Result<BundlePaths, String> {
    let plist = fs::read(bundle.join(METADATA_FILE))
        .map_err(|e| format!("bundle has no readable {METADATA_FILE}: {e}"))?;
    validate_metadata_plist(&plist)?;
    let mut stills = Vec::new();
    let mut movies = Vec::new();
    for entry in fs::read_dir(bundle).map_err(|e| format!("read bundle: {e}"))? {
        let path = entry.map_err(|e| format!("read bundle: {e}"))?.path();
        let hidden = path
            .file_name()
            .and_then(|n| n.to_str())
            .map(|n| n.starts_with('.'))
            .unwrap_or(true);
        if hidden || !path.is_file() {
            continue;
        }
        if has_extension(&path, STILL_EXTENSIONS) {
            stills.push(path);
        } else if has_extension(&path, MOVIE_EXTENSIONS) {
            movies.push(path);
        }
    }
    if stills.len() != 1 || movies.len() != 1 {
        return Err(format!(
            "bundle must hold one still and one MOV (found {} and {})",
            stills.len(),
            movies.len()
        ));
    }
    let (still, movie) = (stills.remove(0), movies.remove(0));
    if still.file_stem() != movie.file_stem() {
        return Err("bundle still and MOV do not share a file name".into());
    }
    Ok(BundlePaths {
        bundle: bundle.to_path_buf(),
        still,
        movie,
    })
}

/// True when `bundle` is structurally complete and its pair content
/// identifiers match.
pub fn bundle_is_valid(bundle: &Path) -> bool {
    let Ok(paths) = read_bundle(bundle) else {
        return false;
    };
    match (fs::read(&paths.still), fs::read(&paths.movie)) {
        (Ok(still), Ok(movie)) => live_photo::existing_pair_is_valid(&still, &movie),
        _ => false,
    }
}

/// Package a composed pair into `bundle` (`<dir>/<stem>.pvt`). The pair is
/// checked first; the bundle is assembled in a hidden sibling directory and
/// only then moved into place, replacing an earlier bundle of the same name
/// (only ever a directory). The bundle in place is then read back: it must be
/// structurally complete, and its still, MOV and metadata.plist must equal
/// what was written. If that fails, the new bundle is removed and the earlier
/// one restored. The source files are never written.
pub fn write_bundle(still: &Path, movie: &Path, bundle: &Path) -> Result<BundlePaths, String> {
    write_bundle_with(
        still,
        movie,
        bundle,
        live_photo::existing_pair_is_valid,
        |_| {},
    )
}

fn write_bundle_with(
    still: &Path,
    movie: &Path,
    bundle: &Path,
    pair_is_valid: impl Fn(&[u8], &[u8]) -> bool,
    before_verify: impl FnOnce(&Path),
) -> Result<BundlePaths, String> {
    let stem = bundle_stem(bundle)?;
    if !has_extension(still, STILL_EXTENSIONS) {
        return Err("Live Photo still must be HEIC/HEIF/JPEG".into());
    }
    if still.starts_with(bundle) || movie.starts_with(bundle) {
        return Err("Live Photo sources must not live inside the target bundle".into());
    }
    let still_bytes = fs::read(still).map_err(|e| format!("cannot read still: {e}"))?;
    let movie_bytes = fs::read(movie).map_err(|e| format!("cannot read movie: {e}"))?;
    if still_bytes.is_empty() || movie_bytes.is_empty() {
        return Err("Live Photo still or movie is empty".into());
    }
    if !pair_is_valid(&still_bytes, &movie_bytes) {
        return Err("still and MOV content identifiers do not match".into());
    }

    let still_ext = still
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("heic")
        .to_ascii_lowercase();
    publish_contents(
        bundle,
        &stem,
        &still_ext,
        &still_bytes,
        &movie_bytes,
        true,
        before_verify,
    )
}

/// HDR Look publishes freshly rendered bytes and must never replace a bundle.
pub(crate) fn publish_new_heic_bundle(
    still: &[u8],
    movie: &[u8],
    bundle: &Path,
) -> Result<BundlePaths, String> {
    let stem = bundle_stem(bundle)?;
    if !live_photo::existing_pair_is_valid(still, movie) {
        return Err("still and MOV content identifiers do not match".into());
    }
    publish_contents(bundle, &stem, "heic", still, movie, false, |_| {})
}

fn publish_contents(
    bundle: &Path,
    stem: &str,
    still_ext: &str,
    still_bytes: &[u8],
    movie_bytes: &[u8],
    replace: bool,
    before_verify: impl FnOnce(&Path),
) -> Result<BundlePaths, String> {
    const WHAT: &str = "Live Photo bundle";
    fs::create_dir_all(parent_of(bundle)).map_err(|e| format!("create bundle parent: {e}"))?;
    let still_name = format!("{stem}.{still_ext}");
    let movie_name = format!("{stem}.mov");
    let mut publication = Publication::new(replace);
    if let Err(e) = publication.stage_directory(
        bundle,
        &[
            (still_name.as_str(), still_bytes),
            (movie_name.as_str(), movie_bytes),
            (METADATA_FILE, METADATA_PLIST.as_bytes()),
        ],
    ) {
        return Err(publication.abandon(WHAT, e).into());
    }
    publication
        .finish(WHAT, || {
            before_verify(bundle);
            verify_written_bundle(bundle, still_bytes, movie_bytes)
        })
        .map_err(String::from)
}

/// Read a just-written bundle back: complete layout, and the still, MOV and
/// metadata.plist equal to what was written. The pair itself was checked
/// before writing.
fn verify_written_bundle(bundle: &Path, still: &[u8], movie: &[u8]) -> Result<BundlePaths, String> {
    let paths = read_bundle(bundle)?;
    live_photo::compare_written_pair(still, movie, &paths.still, &paths.movie)?;
    compare_file(&bundle.join(METADATA_FILE), METADATA_PLIST.as_bytes())?;
    Ok(paths)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "xdremux_pvt_{name}_{}_{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn pair(dir: &Path) -> (PathBuf, PathBuf) {
        let still = dir.join("IMG_1_iso.heic");
        let movie = dir.join("IMG_1_iso.mov");
        fs::write(&still, b"still-bytes").unwrap();
        fs::write(&movie, b"movie-bytes").unwrap();
        (still, movie)
    }

    #[test]
    fn writes_apple_layout_byte_for_byte() {
        let dir = scratch("layout");
        let (still, movie) = pair(&dir);
        let bundle = dir.join("out").join("IMG_1_iso.pvt");
        let paths = write_bundle_with(&still, &movie, &bundle, |_, _| true, |_| {}).unwrap();
        assert_eq!(paths.still, bundle.join("IMG_1_iso.heic"));
        assert_eq!(paths.movie, bundle.join("IMG_1_iso.mov"));
        assert_eq!(fs::read(&paths.still).unwrap(), b"still-bytes");
        assert_eq!(fs::read(&paths.movie).unwrap(), b"movie-bytes");
        let plist = fs::read_to_string(bundle.join(METADATA_FILE)).unwrap();
        assert!(plist.contains("<key>PFVideoComplementMetadataVersionKey</key><string>1</string>"));
        let names = crate::live_photo_publish::test_support::names(&bundle);
        assert_eq!(names, ["IMG_1_iso.heic", "IMG_1_iso.mov", "metadata.plist"]);
        // Sources are copied, not moved; no staging directory is left behind.
        assert!(still.exists() && movie.exists());
        assert_eq!(entry_count(&dir.join("out")), 1);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn rejects_mismatched_pair_without_touching_existing_bundle() {
        let dir = scratch("mismatch");
        let (still, movie) = pair(&dir);
        let bundle = dir.join("IMG_1_iso.pvt");
        write_bundle_with(&still, &movie, &bundle, |_, _| true, |_| {}).unwrap();
        let err = write_bundle_with(&still, &movie, &bundle, |_, _| false, |_| {}).unwrap_err();
        assert!(err.contains("content identifiers"), "{err}");
        assert!(read_bundle(&bundle).is_ok());
        // The real validator rejects bytes without content identifiers.
        assert!(write_bundle(&still, &movie, &dir.join("other.pvt")).is_err());
        assert!(!dir.join("other.pvt").exists());
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn replaces_existing_bundle_and_drops_stale_files() {
        let dir = scratch("replace");
        let (still, movie) = pair(&dir);
        let bundle = dir.join("IMG_1_iso.pvt");
        fs::create_dir_all(&bundle).unwrap();
        fs::write(bundle.join("stale.mov"), b"old").unwrap();
        write_bundle_with(&still, &movie, &bundle, |_, _| true, |_| {}).unwrap();
        assert!(!bundle.join("stale.mov").exists());
        assert!(read_bundle(&bundle).is_ok());
        let leftovers = hidden_entries(&dir);
        assert!(leftovers.is_empty(), "{leftovers:?}");
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn rejects_bad_targets_and_sources() {
        let dir = scratch("targets");
        let (still, movie) = pair(&dir);
        assert!(
            write_bundle_with(&still, &movie, &dir.join("x.zip"), |_, _| true, |_| {}).is_err()
        );
        assert!(write_bundle_with(&still, &movie, &dir.join(".pvt"), |_, _| true, |_| {}).is_err());
        assert!(
            write_bundle_with(&movie, &movie, &dir.join("x.pvt"), |_, _| true, |_| {}).is_err()
        );
        let bundle = dir.join("IMG_1_iso.pvt");
        let paths = write_bundle_with(&still, &movie, &bundle, |_, _| true, |_| {}).unwrap();
        let err = write_bundle_with(&paths.still, &paths.movie, &bundle, |_, _| true, |_| {})
            .unwrap_err();
        assert!(err.contains("inside"), "{err}");
        fs::write(dir.join("empty.mov"), b"").unwrap();
        assert!(write_bundle_with(
            &still,
            &dir.join("empty.mov"),
            &dir.join("e.pvt"),
            |_, _| true,
            |_| {}
        )
        .is_err());
        fs::remove_dir_all(&dir).unwrap();
    }

    /// A real pair (see `live_photo::pair_fixture`) written as source files.
    fn real_pair(dir: &Path, content_id: &str) -> (PathBuf, PathBuf, Vec<u8>, Vec<u8>) {
        let (still_bytes, movie_bytes) = crate::live_photo::pair_fixture::pair(content_id);
        let still = dir.join("IMG_1_iso.heic");
        let movie = dir.join("IMG_1_iso.mov");
        fs::write(&still, &still_bytes).unwrap();
        fs::write(&movie, &movie_bytes).unwrap();
        (still, movie, still_bytes, movie_bytes)
    }

    fn hidden_entries(dir: &Path) -> Vec<String> {
        crate::live_photo_publish::test_support::names(dir)
            .into_iter()
            .filter(|n| n.starts_with('.'))
            .collect()
    }

    fn entry_count(dir: &Path) -> usize {
        crate::live_photo_publish::test_support::names(dir).len()
    }

    #[test]
    fn real_pair_is_bundled_and_verified() {
        let dir = scratch("verified");
        let content_id = crate::live_photo::pair_fixture::CONTENT_ID;
        let (still, movie, still_bytes, movie_bytes) = real_pair(&dir, content_id);
        let bundle = dir.join("out").join("IMG_1_iso.pvt");
        let paths = write_bundle(&still, &movie, &bundle).unwrap();
        assert!(bundle_is_valid(&bundle));
        assert_eq!(fs::read(&paths.still).unwrap(), still_bytes);
        assert_eq!(fs::read(&paths.movie).unwrap(), movie_bytes);
        assert_eq!(entry_count(&dir.join("out")), 1);
        // Sources untouched.
        assert_eq!(fs::read(&still).unwrap(), still_bytes);
        assert_eq!(fs::read(&movie).unwrap(), movie_bytes);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_changed_bundle_is_removed_and_the_previous_one_restored() {
        let dir = scratch("changed");
        let (still, movie, still_bytes, movie_bytes) =
            real_pair(&dir, "0F1E2D3C-4B5A-4978-8695-A4B3C2D1E0F9");
        let bundle = dir.join("IMG_1_iso.pvt");
        write_bundle(&still, &movie, &bundle).unwrap();
        let previous = fs::read(bundle.join("IMG_1_iso.mov")).unwrap();

        let (still, movie, still_bytes2, movie_bytes2) =
            real_pair(&dir, crate::live_photo::pair_fixture::CONTENT_ID);
        assert_ne!(
            (still_bytes, movie_bytes),
            (still_bytes2.clone(), movie_bytes2.clone())
        );
        // The MOV in the new bundle changes after it was moved into place.
        let err = write_bundle_with(
            &still,
            &movie,
            &bundle,
            live_photo::existing_pair_is_valid,
            |b| {
                let mov = b.join("IMG_1_iso.mov");
                let len = fs::metadata(&mov).unwrap().len();
                crate::live_photo_publish::test_support::truncate_to(&mov, len / 2);
            },
        )
        .unwrap_err();
        assert!(
            err.contains("Live Photo bundle failed verification"),
            "{err}"
        );
        assert!(
            err.ends_with(
                "rolled back: removed IMG_1_iso.pvt; restored the previous IMG_1_iso.pvt"
            ),
            "{err}"
        );
        assert!(bundle_is_valid(&bundle), "earlier bundle is back");
        assert_eq!(fs::read(bundle.join("IMG_1_iso.mov")).unwrap(), previous);
        assert!(
            hidden_entries(&dir).is_empty(),
            "{:?}",
            hidden_entries(&dir)
        );
        // Sources untouched.
        assert_eq!(fs::read(&still).unwrap(), still_bytes2);
        assert_eq!(fs::read(&movie).unwrap(), movie_bytes2);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn failed_verification_without_an_earlier_bundle_leaves_nothing() {
        let dir = scratch("nothing_left");
        let (still, movie, _, _) = real_pair(&dir, crate::live_photo::pair_fixture::CONTENT_ID);
        let bundle = dir.join("out").join("IMG_1_iso.pvt");
        // A stray file shows up in the new bundle, so it no longer holds
        // exactly one still and one MOV.
        let err = write_bundle_with(
            &still,
            &movie,
            &bundle,
            live_photo::existing_pair_is_valid,
            |b| {
                fs::write(b.join("IMG_2.heic"), b"stray").unwrap();
            },
        )
        .unwrap_err();
        assert!(err.contains("one still and one MOV"), "{err}");
        assert!(err.ends_with("rolled back: removed IMG_1_iso.pvt"), "{err}");
        assert_eq!(entry_count(&dir.join("out")), 0, "no bundle, no staging");
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_file_at_the_bundle_path_is_never_replaced() {
        let dir = scratch("file_target");
        let (still, movie, _, _) = real_pair(&dir, crate::live_photo::pair_fixture::CONTENT_ID);
        let bundle = dir.join("IMG_1_iso.pvt");
        fs::write(&bundle, b"not a bundle").unwrap();
        let err = write_bundle(&still, &movie, &bundle).unwrap_err();
        assert!(err.contains("it is a file"), "{err}");
        assert_eq!(fs::read(&bundle).unwrap(), b"not a bundle");
        assert!(
            hidden_entries(&dir).is_empty(),
            "{:?}",
            hidden_entries(&dir)
        );
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn read_bundle_requires_metadata_and_one_matching_pair() {
        let dir = scratch("read");
        let bundle = dir.join("A.pvt");
        fs::create_dir_all(&bundle).unwrap();
        fs::write(bundle.join("A.heic"), b"s").unwrap();
        fs::write(bundle.join("A.mov"), b"m").unwrap();
        assert!(read_bundle(&bundle).unwrap_err().contains(METADATA_FILE));
        fs::write(bundle.join(METADATA_FILE), "<plist/>").unwrap();
        assert!(read_bundle(&bundle).is_err());
        fs::write(bundle.join(METADATA_FILE), METADATA_PLIST).unwrap();
        fs::write(bundle.join(".DS_Store"), b"x").unwrap();
        // Mixed-case extensions and a different bundle name are both what
        // iOS itself produces (IMG_3648_HDR10_Live.pvt/IMG_3648_..._experimental.heic).
        fs::rename(bundle.join("A.mov"), bundle.join("A.MOV")).unwrap();
        let paths = read_bundle(&bundle).unwrap();
        assert_eq!(paths.movie, bundle.join("A.MOV"));
        assert!(
            !bundle_is_valid(&bundle),
            "fake bytes carry no content identifier"
        );
        fs::write(bundle.join("B.mov"), b"m").unwrap();
        assert!(read_bundle(&bundle).is_err());
        fs::remove_file(bundle.join("B.mov")).unwrap();
        fs::rename(bundle.join("A.MOV"), bundle.join("C.mov")).unwrap();
        assert!(read_bundle(&bundle).unwrap_err().contains("share"));
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn metadata_plist_accepts_apple_xml_with_extra_keys_and_comments() {
        assert!(validate_metadata_plist(METADATA_PLIST.as_bytes()).is_ok());
        // Project plist without optional plist version attribute (Apple DTD default 1.0).
        assert!(validate_metadata_plist(
            b"<plist><dict><key>PFVideoComplementMetadataVersionKey</key><string>1</string></dict></plist>"
        )
        .is_ok());

        let pretty = format!(
            "\u{feff}<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
             <!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n\
             <!-- header <key>{METADATA_VERSION_KEY}</key><string>2</string> -->\n\
             <plist version=\"1.0\">\n\
               <dict>\n\
                 <key>OtherString</key>\n\
                 <string>hello &amp; world</string>\n\
                 <!-- decoy inside value comment: {METADATA_VERSION_KEY} -->\n\
                 <key>PFVideoComplementMetadataVersionKey</key>\n\
                 <string>1</string>\n\
                 <key>Count</key><integer>3</integer>\n\
                 <key>Ratio</key><real>1.5</real>\n\
                 <key>Flag</key><true/>\n\
                 <key>Nested</key>\n\
                 <dict>\n\
                   <key>Inner</key><string>ok</string>\n\
                   <key>Array</key><array><string>a</string><integer>1</integer><dict><key>K</key><true/></dict></array>\n\
                 </dict>\n\
                 <key>EmptyDict</key><dict/>\n\
                 <key>EmptyArray</key><array/>\n\
               </dict>\n\
             </plist>\n<!-- trailing comment -->\n"
        );
        assert!(
            validate_metadata_plist(pretty.as_bytes()).is_ok(),
            "{pretty}"
        );
    }

    #[test]
    fn metadata_plist_checks_extra_scalars_and_decodes_keys() {
        let doc = |extra: &str| {
            format!("<plist><dict><key>{METADATA_VERSION_KEY}</key><string>1</string>{extra}</dict></plist>")
        };
        let escaped = "<key>A &amp; B &#38; C</key><array><dict><key>&lt;OK&gt;</key><integer>-7</integer></dict></array>";
        assert!(validate_metadata_plist(doc(escaped).as_bytes()).is_ok());
        let caption = "<key>Caption</key><string>before<![CDATA[A & B]]>after</string>";
        assert!(validate_metadata_plist(doc(caption).as_bytes()).is_ok());
        let extra = "<key><![CDATA[ratio]]></key><!-- unit --><real><![CDATA[1.5]]></real><key>created</key><date>2026-01-01T00:00:00Z</date>";
        assert!(validate_metadata_plist(doc(extra).as_bytes()).is_ok());
        let invalid_version = doc(caption).replace(
            "<string>1</string>",
            "<string>1<!-- note --><![CDATA[0]]></string>",
        );
        assert!(validate_metadata_plist(invalid_version.as_bytes()).is_err());
        let numeric = "<key>Count</key><integer> 7</integer><key>Exposure</key><real>\n 1.5</real><key>Flags</key><integer>+ 0Xff</integer>";
        assert!(validate_metadata_plist(doc(numeric).as_bytes()).is_ok());
        let special = "<key>limits</key><array><real>NaN</real><real>-Inf</real><real>+Infinity</real></array>";
        assert!(validate_metadata_plist(doc(special).as_bytes()).is_ok());
        for invalid in [
            "<real> NaN</real>",
            "<real> inf</real>",
            "<real>-NaN</real>",
            "<string>A<!-- note -->B</string>",
            "<integer><![CDATA[7]]></integer>",
            "<integer>&#55;</integer>",
            "<integer>7<!-- note --></integer>",
            "<date><![CDATA[2026-01-01T00:00:00Z]]></date>",
            "<date>TZ</date>",
            "<data><![CDATA[MTIz]]></data>",
            "<true><![CDATA[]]></true>",
            "<integer>letters</integer>",
            "<integer> 7 </integer>",
            "<integer>+-4</integer>",
            "<integer>0x+F</integer>",
            "<real>1.5 </real>",
            "<integer/>",
            "<real>not-a-number</real>",
            "<array><integer>1a</integer></array>",
            "<dict><key>dangling</key></dict>",
            "<dict><string>missing-key</string></dict>",
            "<true>no</true>",
            "<unknown/>",
        ] {
            assert!(
                validate_metadata_plist(doc(&format!("<key>extra</key>{invalid}")).as_bytes())
                    .is_err(),
                "{invalid}"
            );
        }
        let duplicate = format!(
            "<key>&#80;{}</key><string>1</string>",
            &METADATA_VERSION_KEY[1..]
        );
        assert!(validate_metadata_plist(doc(&duplicate).as_bytes()).is_err());
    }

    #[test]
    fn metadata_plist_rejects_corrupt_version_and_xml_structure() {
        let valid_pair_entry = format!("<key>{METADATA_VERSION_KEY}</key><string>1</string>");
        let doc = |body: &str| format!("<plist version=\"1.0\"><dict>{body}</dict></plist>");
        let truncated_at_key_end = {
            let cut = METADATA_PLIST.find("</key>").unwrap() + "</key>".len();
            METADATA_PLIST[..cut].to_string()
        };
        let missing_plist_close = METADATA_PLIST.replace("</plist>", "");
        let duplicate = doc(&format!("{valid_pair_entry}{valid_pair_entry}"));
        let duplicate_second_bad = doc(&format!(
            "{valid_pair_entry}<key>{METADATA_VERSION_KEY}</key><string>2</string>"
        ));
        let cases: Vec<(&str, String)> = vec![
            ("truncated after </key>", truncated_at_key_end),
            ("version string 2", METADATA_PLIST.replace("<string>1</string>", "<string>2</string>")),
            ("version string 01", METADATA_PLIST.replace("<string>1</string>", "<string>01</string>")),
            ("version string whitespace", METADATA_PLIST.replace("<string>1</string>", "<string> 1</string>")),
            ("version empty string", METADATA_PLIST.replace("<string>1</string>", "<string></string>")),
            ("version self-closing string", METADATA_PLIST.replace("<string>1</string>", "<string/>")),
            ("version integer", METADATA_PLIST.replace("<string>1</string>", "<integer>1</integer>")),
            ("version bool", METADATA_PLIST.replace("<string>1</string>", "<true/>")),
            ("version real", METADATA_PLIST.replace("<string>1</string>", "<real>1</real>")),
            ("version array", METADATA_PLIST.replace("<string>1</string>", "<array><string>1</string></array>")),
            ("version dict", METADATA_PLIST.replace("<string>1</string>", "<dict><key>a</key><string>1</string></dict>")),

            ("missing version key", "<plist version=\"1.0\"><dict><key>Other</key><string>1</string></dict></plist>".into()),
            ("empty dict", "<plist version=\"1.0\"><dict/></plist>".into()),
            ("comment only version key", format!("<!-- <key>{METADATA_VERSION_KEY}</key><string>1</string> -->")),
            ("comment before xml declaration", format!("<!-- lead -->{METADATA_PLIST}")),
            ("whitespace before xml declaration", format!(" \n{METADATA_PLIST}")),
            ("comment only inside dict", doc(&format!("<!-- {valid_pair_entry} -->"))),
            ("key text only as string value", doc(&format!("<key>Other</key><string>{METADATA_VERSION_KEY}</string>"))),
            ("duplicate version key", duplicate),
            ("duplicate version key second invalid", duplicate_second_bad),
            ("version key with nested child", doc(&format!("<key>{METADATA_VERSION_KEY}</key><string><b>1</b></string>"))),
            ("version key without value", doc(&format!("<key>{METADATA_VERSION_KEY}</key>"))),
            ("key without value at end", doc(&format!("{valid_pair_entry}<key>TrailingKey</key>"))),
            ("non-key in root dict", doc(&format!("{valid_pair_entry}<string>loose</string>"))),
            ("nested version key only", format!("<plist version=\"1.0\"><dict><key>Outer</key><dict><key>{METADATA_VERSION_KEY}</key><string>1</string></dict></dict></plist>")),
            ("nested version key alongside root", format!("<plist version=\"1.0\"><dict><key>Outer</key><dict><key>{METADATA_VERSION_KEY}</key><string>1</string></dict>{valid_pair_entry}</dict></plist>")),
            ("version key in array of dicts", format!("<plist version=\"1.0\"><dict><key>Outer</key><array><dict><key>{METADATA_VERSION_KEY}</key><string>1</string></dict></array>{valid_pair_entry}</dict></plist>")),
            ("two root dicts", format!("<plist version=\"1.0\"><dict><key>{METADATA_VERSION_KEY}</key><string>1</string></dict><dict/></plist>")),
            ("dict not direct child", format!("<plist version=\"1.0\"><wrapper><dict>{valid_pair_entry}</dict></wrapper></plist>")),
            ("root array instead of dict", format!("<plist version=\"1.0\"><array><key>{METADATA_VERSION_KEY}</key><string>1</string></array></plist>")),
            ("wrong root tag", format!("<root><dict>{valid_pair_entry}</dict></root>")),
            ("plist version 2 attribute", format!("<plist version=\"2.0\"><dict>{valid_pair_entry}</dict></plist>")),
            ("truncated missing </string>", doc(&format!("<key>{METADATA_VERSION_KEY}</key><string>1"))),
            ("truncated missing </dict>", format!("<plist version=\"1.0\"><dict>{valid_pair_entry}")),
            ("truncated missing </plist>", missing_plist_close),
            ("truncated mid closing tag", format!("<plist version=\"1.0\"><dict>{valid_pair_entry}</dic")),
            ("concatenated documents", format!("{METADATA_PLIST}{METADATA_PLIST}")),
            ("second xml declaration", format!("{METADATA_PLIST}<?xml version=\"1.0\"?><plist version=\"1.0\"><dict>{valid_pair_entry}</dict></plist>")),
            ("second declaration inside same doc", format!("<?xml version=\"1.0\"?><plist version=\"1.0\"><?xml version=\"1.0\"?><dict>{valid_pair_entry}</dict></plist>")),
            ("doctype after root", format!("{METADATA_PLIST}<!DOCTYPE plist>")),
            ("trailing non-whitespace text", format!("{METADATA_PLIST}trailing")),
            ("trailing second plist root", format!("<plist version=\"1.0\"><dict>{valid_pair_entry}</dict></plist><plist version=\"1.0\"><dict>{valid_pair_entry}</dict></plist>")),
            ("unclosed root", "<plist version=\"1.0\">".into()),
            ("plain text", "not xml".into()),
            ("empty file", String::new()),
        ];
        for (name, xml) in cases {
            assert!(
                validate_metadata_plist(xml.as_bytes()).is_err(),
                "case `{name}` must be rejected"
            );
        }
        // Invalid UTF-8 and oversized plists are rejected before XML parsing.
        assert!(validate_metadata_plist(&[0xff, 0xfe, b'<', 0x00]).is_err());
        let huge = format!(
            "<!--{}-->{METADATA_PLIST}",
            "a".repeat(MAX_METADATA_PLIST_BYTES)
        );
        assert!(validate_metadata_plist(huge.as_bytes()).is_err());
    }

    fn write_plist_bytes(bundle: &Path, bytes: &[u8]) {
        fs::write(bundle.join(METADATA_FILE), bytes).unwrap();
    }

    #[test]
    fn corrupt_metadata_rejected_by_ffi_and_never_auto_repaired() {
        use std::ffi::CString;

        // Synthetic layout check for read_bundle on mutated metadata.plist.
        let dir = scratch("plist_mutations");
        let simple = dir.join("A.pvt");
        fs::create_dir_all(&simple).unwrap();
        fs::write(simple.join("A.heic"), b"s").unwrap();
        fs::write(simple.join("A.mov"), b"m").unwrap();
        write_plist_bytes(&simple, METADATA_PLIST.as_bytes());
        assert!(read_bundle(&simple).is_ok());
        let cut = &METADATA_PLIST.as_bytes()[..METADATA_PLIST.find("</key>").unwrap() + 6];
        write_plist_bytes(&simple, cut);
        assert!(read_bundle(&simple).is_err());
        assert_eq!(fs::read(simple.join(METADATA_FILE)).unwrap(), cut);

        // Real paired bundle: C FFI `xdremux_live_photo_bundle_valid` must flip to 0
        // while HEIC/MOV stay matched, and files must remain byte-for-byte untouched.
        let (still, movie, still_bytes, movie_bytes) =
            real_pair(&dir, crate::live_photo::pair_fixture::CONTENT_ID);
        let bundle = dir.join("Real.pvt");
        let paths = write_bundle(&still, &movie, &bundle).unwrap();
        assert_eq!(fs::read(&paths.still).unwrap(), still_bytes);
        assert_eq!(fs::read(&paths.movie).unwrap(), movie_bytes);
        assert_eq!(
            fs::read(bundle.join(METADATA_FILE)).unwrap(),
            METADATA_PLIST.as_bytes()
        );
        let c_path = CString::new(bundle.to_string_lossy().into_owned()).unwrap();
        assert_eq!(crate::xdremux_live_photo_bundle_valid(c_path.as_ptr()), 1);

        for (label, bad) in [
            ("truncated", cut.to_vec()),
            (
                "version 2",
                METADATA_PLIST
                    .replace("<string>1</string>", "<string>2</string>")
                    .into_bytes(),
            ),
            (
                "integer 1",
                METADATA_PLIST
                    .replace("<string>1</string>", "<integer>1</integer>")
                    .into_bytes(),
            ),
            (
                "duplicate",
                METADATA_PLIST
                    .replace(
                        "</dict>",
                        "<key>PFVideoComplementMetadataVersionKey</key><string>1</string></dict>",
                    )
                    .into_bytes(),
            ),
            (
                "nested",
                format!(
                    "<plist version=\"1.0\"><dict><key>Outer</key><dict><key>{METADATA_VERSION_KEY}</key><string>1</string></dict></dict></plist>"
                )
                .into_bytes(),
            ),
            ("concatenated", format!("{METADATA_PLIST}{METADATA_PLIST}").into_bytes()),
            ("missing", b"<plist version=\"1.0\"><dict/></plist>".to_vec()),
        ] {
            write_plist_bytes(&bundle, &bad);
            assert!(!bundle_is_valid(&bundle), "{label} must be invalid");
            assert_eq!(
                crate::xdremux_live_photo_bundle_valid(c_path.as_ptr()),
                0,
                "{label} must fail C FFI"
            );
            assert_eq!(
                fs::read(&paths.still).unwrap(),
                still_bytes,
                "{label}: still untouched"
            );
            assert_eq!(
                fs::read(&paths.movie).unwrap(),
                movie_bytes,
                "{label}: movie untouched"
            );
            assert_eq!(
                fs::read(bundle.join(METADATA_FILE)).unwrap(),
                bad,
                "{label}: no auto-repair"
            );
            assert_eq!(entry_count(&bundle), 3, "{label}: no extra files written");
        }

        write_plist_bytes(&bundle, METADATA_PLIST.as_bytes());
        assert_eq!(crate::xdremux_live_photo_bundle_valid(c_path.as_ptr()), 1);

        // Local Apple-pair PVT fixture from test-media, when available.
        let sample = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../test-media/p0-2-verify/out/IMG_3715_iso.pvt");
        if sample.is_dir() {
            let copied = dir.join("sample.pvt");
            fs::create_dir(&copied).unwrap();
            for name in ["IMG_3715_iso.heic", "IMG_3715_iso.mov", METADATA_FILE] {
                fs::copy(sample.join(name), copied.join(name)).unwrap();
            }
            let sample_c = CString::new(copied.to_string_lossy().into_owned()).unwrap();
            assert!(bundle_is_valid(&copied));
            assert_eq!(crate::xdremux_live_photo_bundle_valid(sample_c.as_ptr()), 1);
            write_plist_bytes(&copied, cut);
            assert!(!bundle_is_valid(&copied));
            assert_eq!(crate::xdremux_live_photo_bundle_valid(sample_c.as_ptr()), 0);
            write_plist_bytes(
                &copied,
                METADATA_PLIST
                    .replace("<string>1</string>", "<string>2</string>")
                    .as_bytes(),
            );
            assert!(!bundle_is_valid(&copied));
            assert_eq!(crate::xdremux_live_photo_bundle_valid(sample_c.as_ptr()), 0);
            write_plist_bytes(&copied, METADATA_PLIST.as_bytes());
            assert!(bundle_is_valid(&copied));
            // Source fixture itself was never modified.
            assert_eq!(
                fs::read(sample.join(METADATA_FILE)).unwrap(),
                METADATA_PLIST.as_bytes()
            );
        }
        fs::remove_dir_all(&dir).unwrap();
    }
}
