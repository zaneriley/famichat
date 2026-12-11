//! PDF: a PDF file written again without its metadata and old versions.
//!
//! Z's decision of 2026-12-11: a Rust PDF library in a worker. The library
//! is lopdf (MIT). The browser runs this crate as its own WebAssembly
//! module (`scripts/build-pdf-wasm.sh`), apart from the client core: when
//! bad bytes stop the module, the core and its keys are not touched.
//!
//! The rule (`clean`). The file is read to its newest version, then
//! written again from the objects that the newest version uses. What
//! stays, byte for byte: each page's drawing, fonts, pictures, forms,
//! links, outlines, attached files. What goes:
//!
//! - the document information (title, author, subject, keywords, the
//!   program that made it, dates) and the file's identifier;
//! - every XMP metadata stream, on the document and on any object in it;
//! - private data of the program that made it (`PieceInfo`, with its
//!   `LastModified`), web capture records (`SpiderInfo`), the maker's name
//!   on a layer (`CreatorInfo`);
//! - creation and change dates wherever they are (attached files, notes);
//! - on a note, a highlight or another mark that is not a form field: the
//!   name of who made it (`T`) and when (`M`);
//! - old versions: objects that an earlier save left in the file and that
//!   the newest version does not use, and bytes between or after objects;
//! - in each JPEG picture stored as it came from a camera: EXIF (place,
//!   camera, time, small copy), XMP, Photoshop data and comments. The
//!   coded picture stays byte for byte.
//!
//! Two kinds of PDF cannot be written again and are named, not cleaned:
//! a PDF with a password or other protection (`Outcome::Locked`), and a
//! PDF with a digital signature, which any change breaks
//! (`Outcome::Signed`). The page sends those as they are.
//!
//! The check (`problems`) is written apart from `clean`: it reads a file
//! and lists each thing that the rule forbids.

#[cfg(target_arch = "wasm32")]
mod abi;

use lopdf::xref::XrefEntry;
use lopdf::{Dictionary, Document, LoadOptions, Object, ObjectId, SaveOptions, Stream};

/// The largest file that this module takes: the largest file that is not
/// a movie (`MAX_FILE_BYTES` in assets/js/attachments.js).
pub const MAX_BYTES: usize = 100_000_000;

/// What `clean` gives.
#[derive(Debug, PartialEq, Eq)]
pub enum Outcome {
    /// The new file.
    Clean(Vec<u8>),
    /// Protected by a password or other encryption: not written again.
    Locked,
    /// It has a digital signature: any change breaks it.
    Signed,
    /// Not a PDF that the library reads.
    Refused,
}

/// Keys that go from every dictionary, wherever it is.
const EVERYWHERE: [&[u8]; 7] = [
    b"Metadata",
    b"PieceInfo",
    b"LastModified",
    b"CreationDate",
    b"ModDate",
    b"SpiderInfo",
    b"CreatorInfo",
];

/// True for a note, highlight, link or other annotation.
fn is_annotation(dict: &Dictionary) -> bool {
    dict.has(b"Rect") && (dict.has(b"Subtype") || dict.has_type(b"Annot"))
}

/// The objects that a page lists as its annotations (`Annots`), whatever
/// their own dictionary says they are.
fn listed_marks(document: &Document) -> Vec<ObjectId> {
    let mut listed = Vec::new();
    for object in document.objects.values() {
        let Object::Dictionary(dict) = object else {
            continue;
        };
        let items = match dict.get(b"Annots") {
            Ok(Object::Reference(id)) => document.objects.get(id),
            Ok(direct) => Some(direct),
            Err(_) => None,
        };
        if let Some(Object::Array(items)) = items {
            listed.extend(items.iter().filter_map(|item| match item {
                Object::Reference(id) => Some(*id),
                _ => None,
            }));
        }
    }
    listed
}

/// Takes the time and, when it is no form field, the author's name from
/// an annotation.
fn scrub_mark(dict: &mut Dictionary) {
    dict.remove(b"M");
    if !is_field(dict) {
        dict.remove(b"T");
    }
}

/// True for an annotation that is a form field: its `T` is the field's
/// name, which the form needs.
fn is_field(dict: &Dictionary) -> bool {
    dict.has(b"FT")
        || dict.has(b"Parent")
        || matches!(dict.get(b"Subtype"), Ok(Object::Name(name)) if name == b"Widget")
}

/// True for an XMP metadata stream.
fn is_metadata(object: &Object) -> bool {
    matches!(object, Object::Stream(stream) if stream.dict.has_type(b"Metadata"))
}

/// True for a table of the file's objects (an object stream or a
/// cross-reference stream): the writer makes them again.
fn is_table(object: &Object) -> bool {
    matches!(object.type_name(), Ok(name) if name == b"ObjStm" || name == b"XRef")
}

/// True for a signature dictionary: it says which bytes of the file it
/// signs.
fn is_signature(dict: &Dictionary) -> bool {
    dict.has(b"ByteRange") && dict.has(b"Contents")
}

fn any_dict(object: &Object, found: &dyn Fn(&Dictionary) -> bool) -> bool {
    match object {
        Object::Dictionary(dict) => {
            found(dict) || dict.iter().any(|(_, value)| any_dict(value, found))
        }
        Object::Stream(stream) => {
            found(&stream.dict) || stream.dict.iter().any(|(_, value)| any_dict(value, found))
        }
        Object::Array(items) => items.iter().any(|item| any_dict(item, found)),
        _ => false,
    }
}

fn scrub_dict(dict: &mut Dictionary) {
    for key in EVERYWHERE {
        dict.remove(key);
    }
    if is_annotation(dict) {
        scrub_mark(dict);
    }
    for (_, value) in dict.iter_mut() {
        scrub(value);
    }
}

fn scrub(object: &mut Object) {
    match object {
        Object::Dictionary(dict) => scrub_dict(dict),
        Object::Stream(stream) => {
            scrub_dict(&mut stream.dict);
            if let Some(clean) = camera_jpeg(stream).and_then(jpeg_without_metadata) {
                stream.set_content(clean);
            }
        }
        Object::Array(items) => items.iter_mut().for_each(scrub),
        _ => {}
    }
}

/// The bytes of a stream that is a JPEG file as it is (one filter:
/// `DCTDecode`).
fn camera_jpeg(stream: &Stream) -> Option<&[u8]> {
    match stream.filters().ok()?.as_slice() {
        [b"DCTDecode"] => Some(&stream.content),
        _ => None,
    }
}

/// One part of a JPEG before its coded picture: `(marker, start, end)`.
type JpegPart = (u8, usize, usize);

/// The parts of a JPEG before its coded picture: `(marker, start, end)`
/// of each, and where the coded picture starts. `None` when the bytes are
/// not a JPEG that this reads to its picture.
fn jpeg_parts(jpeg: &[u8]) -> Option<(Vec<JpegPart>, usize)> {
    if jpeg.get(..2)? != [0xFF, 0xD8] {
        return None;
    }
    let mut parts = Vec::new();
    let mut at = 2_usize;
    loop {
        if *jpeg.get(at)? != 0xFF {
            return None;
        }
        let marker = *jpeg.get(at.checked_add(1)?)?;
        // Fill bytes before a marker.
        if marker == 0xFF {
            at = at.checked_add(1)?;
            continue;
        }
        // The coded picture, or the end.
        if marker == 0xDA || marker == 0xD9 {
            return Some((parts, at));
        }
        let length = usize::from(u16::from_be_bytes([
            *jpeg.get(at.checked_add(2)?)?,
            *jpeg.get(at.checked_add(3)?)?,
        ]));
        if length < 2 {
            return None;
        }
        let end = at.checked_add(2)?.checked_add(length)?;
        if end > jpeg.len() {
            return None;
        }
        parts.push((marker, at, end));
        at = end;
    }
}

/// True for a part of a JPEG that holds metadata and nothing that draws:
/// application parts but JFIF (0), a colour profile (2) and Adobe's colour
/// note (14); and comments.
fn jpeg_part_is_metadata(marker: u8, part: &[u8]) -> bool {
    match marker {
        0xE0 | 0xEE => false,
        0xE2 => part.get(4..16) != Some(b"ICC_PROFILE\0"),
        0xE1 | 0xE3..=0xED | 0xEF | 0xFE => true,
        _ => false,
    }
}

/// Where the JPEG ends: after its end mark. `picture` is where the coded
/// picture starts (`jpeg_parts`). `None` when no end mark is found.
fn jpeg_end(jpeg: &[u8], picture: usize) -> Option<usize> {
    let mut at = picture;
    loop {
        if *jpeg.get(at)? != 0xFF {
            at = at.checked_add(1)?;
            continue;
        }
        let marker = *jpeg.get(at.checked_add(1)?)?;
        match marker {
            // A coded 0xFF, a restart mark, or fill.
            0x00 | 0xD0..=0xD7 => at = at.checked_add(2)?,
            0xFF => at = at.checked_add(1)?,
            0xD9 => return at.checked_add(2),
            // A table or the head of the next scan: it gives its length.
            _ => {
                let length = usize::from(u16::from_be_bytes([
                    *jpeg.get(at.checked_add(2)?)?,
                    *jpeg.get(at.checked_add(3)?)?,
                ]));
                at = at.checked_add(2)?.checked_add(length.max(2))?;
            }
        }
    }
}

/// The JPEG without its metadata parts and without bytes after its end,
/// or `None` when there is nothing to take out or the bytes are not read
/// as a JPEG.
fn jpeg_without_metadata(jpeg: &[u8]) -> Option<Vec<u8>> {
    let (parts, picture) = jpeg_parts(jpeg)?;
    // A JPEG with no end mark (cut short) is kept to its last byte.
    let end = jpeg_end(jpeg, picture).unwrap_or(jpeg.len());
    if end == jpeg.len()
        && !parts.iter().any(|&(marker, start, end)| {
            jpeg_part_is_metadata(marker, jpeg.get(start..end).unwrap_or(&[]))
        })
    {
        return None;
    }
    let mut out = Vec::with_capacity(jpeg.len());
    out.extend_from_slice(jpeg.get(..2)?);
    for (marker, start, end) in parts {
        let part = jpeg.get(start..end)?;
        if !jpeg_part_is_metadata(marker, part) {
            out.extend_from_slice(part);
        }
    }
    out.extend_from_slice(jpeg.get(picture..end)?);
    Some(out)
}

fn load(input: &[u8]) -> Option<Document> {
    if input.len() > MAX_BYTES || !input.starts_with(b"%PDF-") {
        return None;
    }
    // Strict: a damaged file that the library would repair is refused.
    // What a repair finds is not always what a viewer shows (of 1,127 real
    // files, 7 repaired ones lost pages or drew differently when written
    // again), and this module must not lose a part of a document.
    let options = LoadOptions {
        strict: true,
        ..LoadOptions::default()
    };
    let document = Document::load_mem_with_options(input, options).ok()?;
    (document.xref_recovery.is_none()
        && document.page_iter().next().is_some()
        && is_whole(&document))
    .then_some(document)
}

fn any_reference(object: &Object, found: &dyn Fn(ObjectId) -> bool) -> bool {
    match object {
        Object::Reference(id) => found(*id),
        Object::Dictionary(dict) => dict.iter().any(|(_, value)| any_reference(value, found)),
        Object::Stream(stream) => stream
            .dict
            .iter()
            .any(|(_, value)| any_reference(value, found)),
        Object::Array(items) => items.iter().any(|item| any_reference(item, found)),
        _ => false,
    }
}

/// True when the library read every object that the file's own table
/// names, every stream has the bytes that its length says, and no object
/// points at one that is not there. Where one of these fails, the library
/// read less than a viewer shows (a viewer looks for the end of a stream
/// with no length; the library reads it as empty), so writing the file
/// again would lose a part of the document.
fn is_whole(document: &Document) -> bool {
    let all_read = document
        .reference_table
        .entries
        .iter()
        .all(|(id, entry)| match entry {
            XrefEntry::Normal { generation, .. } => {
                document.objects.contains_key(&(*id, *generation))
            }
            XrefEntry::Compressed { .. } => document.objects.contains_key(&(*id, 0)),
            XrefEntry::Free | XrefEntry::UnusableFree => true,
        });
    let lengths_hold = document.objects.values().all(|object| match object {
        Object::Stream(stream) => {
            let length = match stream.dict.get(b"Length") {
                Ok(Object::Reference(id)) => document.objects.get(id),
                Ok(direct) => Some(direct),
                Err(_) => None,
            };
            matches!(length, Some(Object::Integer(n)) if usize::try_from(*n) == Ok(stream.content.len()))
        }
        _ => true,
    });
    let none_missing = !document
        .objects
        .values()
        .chain(core::iter::once(&Object::Dictionary(
            document.trailer.clone(),
        )))
        .any(|object| any_reference(object, &|id| !document.objects.contains_key(&id)));
    all_read && lengths_hold && none_missing
}

/// Writes the document again after `head` zero bytes: object streams and
/// a cross-reference stream, the smallest form that every current reader
/// takes. `room` is the size to plan for, so that the bytes are not moved
/// as they grow.
fn save(document: &mut Document, head: usize, room: usize) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(room.saturating_add(head));
    out.resize(head, 0);
    let options = SaveOptions::builder()
        .use_object_streams(true)
        .use_xref_streams(true)
        .compression_level(9)
        .max_objects_per_stream(20_000)
        .build();
    document.save_with_options(&mut out, options).ok()?;
    if let Some(packed) = packed_table(out.get(head..)?) {
        out.truncate(head);
        out.extend_from_slice(&packed);
    }
    Some(out)
}

/// The position of `word` in `bytes`, from the start (`last` false) or
/// from the end.
fn place(bytes: &[u8], word: &[u8], last: bool) -> Option<usize> {
    let mut windows = bytes.windows(word.len());
    if last {
        windows.rposition(|w| w == word)
    } else {
        windows.position(|w| w == word)
    }
}

/// The written file with its table of objects made small. The library
/// writes the table (the last object, 7 bytes for each object of the
/// file) with no compression: in a file of 65,000 small objects that is
/// 459 kB. Here each row becomes its difference from the row above (PNG
/// "up", predictor 12), and the rows are deflated. The table is the last
/// object, so no other object moves. `None` when the end of the file is
/// not as the library writes it, or when the table does not get smaller
/// by more than its new fields take: the file then stays as it is.
fn packed_table(file: &[u8]) -> Option<Vec<u8>> {
    const ROW: usize = 7;
    let word = place(file, b"startxref\n", true)?;
    let digits = file.get(word.checked_add(10)?..)?;
    let digits = digits.get(..place(digits, b"\n", false)?)?;
    let at: usize = std::str::from_utf8(digits).ok()?.parse().ok()?;
    let object = file.get(at..word)?;
    let open = place(object, b"<<", false)?;
    let close = place(object, b">>stream\n", false)?;
    let fields = object.get(open.checked_add(2)?..close)?;
    let length_at = place(fields, b"/Length ", false)?;
    let after = fields.get(length_at.checked_add(8)?..)?;
    let length_digits = after.iter().take_while(|b| b.is_ascii_digit()).count();
    let length: usize = std::str::from_utf8(after.get(..length_digits)?)
        .ok()?
        .parse()
        .ok()?;
    if place(fields, b"/W[1 4 2]", false).is_none()
        || place(fields, b"/Filter", false).is_some()
        || place(fields, b"/DecodeParms", false).is_some()
    {
        return None;
    }
    let rows_at = close.checked_add(9)?;
    let rows = object.get(rows_at..rows_at.checked_add(length)?)?;
    let end = object.get(rows_at.checked_add(length)?..)?;
    if rows.len() % ROW != 0 || !end.starts_with(b"\nendstream") && !end.starts_with(b"endstream") {
        return None;
    }
    let mut up = Vec::with_capacity(rows.len() / ROW * (ROW + 1));
    let mut above = [0u8; ROW];
    for row in rows.as_chunks::<ROW>().0 {
        up.push(2);
        up.extend(
            row.iter()
                .zip(above)
                .map(|(byte, over)| byte.wrapping_sub(over)),
        );
        above = *row;
    }
    let mut deflated = Stream::new(Dictionary::new(), up);
    deflated.compress().ok()?;
    if !deflated.dict.has(b"Filter") || deflated.content.len().saturating_add(64) >= rows.len() {
        return None;
    }
    let mut out = Vec::with_capacity(file.len());
    out.extend_from_slice(file.get(..at.checked_add(open)?.checked_add(2)?)?);
    out.extend_from_slice(fields.get(..length_at)?);
    out.extend_from_slice(after.get(length_digits..)?);
    out.extend_from_slice(
        format!(
            "/Filter/FlateDecode/DecodeParms<</Columns {ROW}/Predictor 12>>/Length {}>>stream\n",
            deflated.content.len()
        )
        .as_bytes(),
    );
    out.extend_from_slice(&deflated.content);
    out.extend_from_slice(end);
    out.extend_from_slice(file.get(word..)?);
    Some(out)
}

/// The PDF without its metadata and old versions. See the module text for
/// the rule.
pub fn clean(input: &[u8]) -> Outcome {
    clean_owned(input.to_vec(), 0)
}

/// `clean` for a caller that gives the file away: the file's bytes are
/// let go as soon as they are read, so the most memory in use is the
/// document two times (read, and written), not three or more. A cleaned
/// file comes after `head` zero bytes, for the caller's own header.
pub fn clean_owned(input: Vec<u8>, head: usize) -> Outcome {
    let Some(mut document) = load(&input) else {
        // A locked file that the library does not open is still named.
        return if names_encryption(&input) {
            Outcome::Locked
        } else {
            Outcome::Refused
        };
    };
    let room = input.len();
    drop(input);
    if document.is_encrypted() || document.was_encrypted() {
        return Outcome::Locked;
    }
    if document
        .objects
        .values()
        .any(|object| any_dict(object, &is_signature))
    {
        return Outcome::Signed;
    }
    // Of the trailer only the document's root stays: not the information
    // (`Info`), not the identifier (`ID`), and no name that the rule does
    // not know (the fuzzer changed `Info` by one byte: the information
    // then stayed in the file as an object that the trailer still used).
    let root = document.trailer.get(b"Root").ok().cloned();
    document.trailer = Dictionary::new();
    match root {
        Some(root) => document.trailer.set("Root", root),
        None => return Outcome::Refused,
    }
    let metadata: Vec<ObjectId> = document
        .objects
        .iter()
        .filter(|(_, object)| is_metadata(object))
        .map(|(id, _)| *id)
        .collect();
    // Made empty, not taken out: an object that still points at one under
    // a name of its own must not point at nothing. One that nothing
    // points at goes with the unused objects below.
    for id in metadata {
        document.objects.insert(id, Object::Null);
    }
    document.objects.values_mut().for_each(scrub);
    for id in listed_marks(&document) {
        if let Some(Object::Dictionary(dict)) = document.objects.get_mut(&id) {
            scrub_mark(dict);
        }
    }
    // The file's own tables of objects are made again on save.
    document.objects.retain(|_, object| !is_table(object));
    document.prune_objects();
    // Numbers from 1 with no gaps: a clean file cleaned again is the same
    // bytes.
    document.renumber_objects();
    match save(&mut document, head, room) {
        Some(out) => Outcome::Clean(out),
        None => Outcome::Refused,
    }
}

/// True when the first or last 4096 bytes have the name of an encryption
/// dictionary. Only for a file that the library did not read: for one it
/// read, the library's view says if it is locked (these bytes can also be
/// inside a stream; the fuzzer found a clean file named locked that way).
fn names_encryption(input: &[u8]) -> bool {
    let tail = input
        .get(input.len().saturating_sub(4096)..)
        .unwrap_or(input);
    let has = |within: &[u8]| within.windows(8).any(|w| w == b"/Encrypt");
    has(tail) || has(input.get(..input.len().min(4096)).unwrap_or(input))
}

/// Each thing in `bytes` that the rule forbids, in words; empty for a
/// clean file. Tests, the fuzzer and `verification/media` use it on the
/// output of `clean`.
pub fn problems(bytes: &[u8]) -> Vec<String> {
    let mut found = Vec::new();
    let Some(document) = load(bytes) else {
        return vec!["not a PDF that can be read".to_owned()];
    };
    for key in [&b"Info"[..], b"ID", b"Encrypt", b"Prev"] {
        if document.trailer.has(key) {
            found.push(format!("the trailer has {}", String::from_utf8_lossy(key)));
        }
    }
    if document.xref_section_count != 1 {
        found.push(format!(
            "{} cross-reference sections: old versions",
            document.xref_section_count
        ));
    }
    let end = bytes
        .iter()
        .rposition(|byte| !byte.is_ascii_whitespace())
        .map_or(0, |last| last.saturating_add(1));
    if !bytes
        .get(..end)
        .is_some_and(|body| body.ends_with(b"%%EOF"))
    {
        found.push("bytes after the end of the file".to_owned());
    }
    for (id, object) in &document.objects {
        let name = |what: &str| format!("object {} {}: {what}", id.0, id.1);
        if is_metadata(object) {
            found.push(name("a metadata stream"));
        }
        for key in EVERYWHERE {
            if any_dict(object, &|dict| dict.has(key)) {
                found.push(name(&String::from_utf8_lossy(key)));
            }
        }
        if any_dict(object, &|dict| is_annotation(dict) && dict.has(b"M")) {
            found.push(name("the time of a mark"));
        }
        if any_dict(object, &|dict| {
            is_annotation(dict) && !is_field(dict) && dict.has(b"T")
        }) {
            found.push(name("the name of who made a mark"));
        }
        if let Object::Stream(stream) = object {
            if let Some((parts, picture)) = camera_jpeg(stream).and_then(jpeg_parts) {
                if jpeg_end(&stream.content, picture).is_some_and(|end| end != stream.content.len())
                {
                    found.push(name("a JPEG with bytes after its end"));
                }
                for (marker, start, end) in parts {
                    let part = stream.content.get(start..end).unwrap_or(&[]);
                    if jpeg_part_is_metadata(marker, part) {
                        found.push(name(&format!("a JPEG with metadata part {marker:02X}")));
                    }
                }
            }
        }
    }
    for id in listed_marks(&document) {
        if let Some(Object::Dictionary(dict)) = document.objects.get(&id) {
            if dict.has(b"M") || !is_field(dict) && dict.has(b"T") {
                found.push(format!(
                    "object {} {}: the time or name of a listed mark",
                    id.0, id.1
                ));
            }
        }
    }
    let mut pruned = document.clone();
    pruned.objects.retain(|_, object| !is_table(object));
    let unused = pruned.prune_objects();
    if !unused.is_empty() {
        found.push(format!("{} objects that nothing uses", unused.len()));
    }
    found
}

#[cfg(test)]
#[allow(
    clippy::indexing_slicing,
    clippy::unwrap_used,
    clippy::panic,
    clippy::arithmetic_side_effects,
    reason = "tests"
)]
mod tests {
    use super::*;
    use lopdf::{dictionary, StringFormat};

    fn text(value: &str) -> Object {
        Object::String(value.as_bytes().to_vec(), StringFormat::Literal)
    }

    /// A JPEG with the parts named, a coded picture and an end mark.
    fn jpeg(parts: &[(u8, &[u8])], after: &[u8]) -> Vec<u8> {
        let mut out = vec![0xFF, 0xD8];
        for (marker, body) in parts {
            out.extend_from_slice(&[0xFF, *marker]);
            out.extend_from_slice(&u16::try_from(body.len() + 2).unwrap().to_be_bytes());
            out.extend_from_slice(body);
        }
        // Scan head, coded bytes with a coded 0xFF and a restart mark, end.
        out.extend_from_slice(&[0xFF, 0xDA, 0x00, 0x02, 1, 2, 0xFF, 0x00, 3, 0xFF, 0xD0, 4]);
        out.extend_from_slice(&[0xFF, 0xD9]);
        out.extend_from_slice(after);
        out
    }

    const JFIF: (u8, &[u8]) = (0xE0, b"JFIF\0\x01\x01\0\0\x01\0\x01\0\0");
    const TABLE: (u8, &[u8]) = (0xDB, &[0; 65]);

    /// One page with every kind of thing that the rule names.
    fn full() -> Document {
        let mut doc = Document::with_version("1.4");
        let pages = doc.new_object_id();
        let content = doc.add_object(Stream::new(dictionary! {}, b"BT (Hello) Tj ET".to_vec()));
        let photo = jpeg(
            &[
                JFIF,
                (0xE1, b"Exif\0\0PLANTED place"),
                (0xE2, b"ICC_PROFILE\0\x01\x01profile"),
                (0xE2, b"MPF\0PLANTED"),
                (0xED, b"Photoshop 3.0\0PLANTED"),
                (0xEE, b"Adobe\0\x64\0\0\0\0\x01"),
                (0xFE, b"PLANTED comment"),
                TABLE,
            ],
            b"PLANTED after the end",
        );
        let xmp = doc.add_object(Stream::new(
            dictionary! { "Type" => "Metadata", "Subtype" => "XML" },
            b"<x:xmpmeta>PLANTED</x:xmpmeta>".to_vec(),
        ));
        let image = doc.add_object(Stream::new(
            dictionary! {
                "Type" => "XObject", "Subtype" => "Image", "Width" => 1, "Height" => 1,
                "ColorSpace" => "DeviceRGB", "BitsPerComponent" => 8, "Filter" => "DCTDecode",
                "Metadata" => xmp,
            },
            photo,
        ));
        let note = doc.add_object(dictionary! {
            "Type" => "Annot", "Subtype" => "Text", "Rect" => vec![0.into(), 0.into(), 9.into(), 9.into()],
            "Contents" => text("Check this"), "T" => text("PLANTED reviewer"),
            "M" => text("D:20260102"), "CreationDate" => text("D:20260102"),
        });
        let field = doc.add_object(dictionary! {
            "Type" => "Annot", "Subtype" => "Widget", "FT" => "Tx",
            "Rect" => vec![0.into(), 0.into(), 9.into(), 9.into()],
            "T" => text("family_name"), "V" => text("Riverside"), "M" => text("D:20260102"),
        });
        let attached = doc.add_object(Stream::new(
            dictionary! {
                "Type" => "EmbeddedFile",
                "Params" => dictionary! { "Size" => 4, "CreationDate" => text("D:2026"), "ModDate" => text("D:2026") },
            },
            b"milk".to_vec(),
        ));
        let page = doc.add_object(dictionary! {
            "Type" => "Page", "Parent" => pages, "Contents" => content,
            "MediaBox" => vec![0.into(), 0.into(), 100.into(), 100.into()],
            "Resources" => dictionary! { "XObject" => dictionary! { "Im1" => image } },
            "Annots" => vec![note.into(), field.into()],
            "PieceInfo" => dictionary! { "App" => dictionary! { "Private" => text("PLANTED") } },
            "LastModified" => text("D:2026"),
        });
        doc.objects.insert(
            pages,
            Object::Dictionary(
                dictionary! { "Type" => "Pages", "Kids" => vec![page.into()], "Count" => 1 },
            ),
        );
        let catalog_xmp = doc.add_object(Stream::new(
            dictionary! { "Type" => "Metadata", "Subtype" => "XML" },
            b"<x:xmpmeta>PLANTED author</x:xmpmeta>".to_vec(),
        ));
        let catalog = doc.add_object(dictionary! {
            "Type" => "Catalog", "Pages" => pages, "Metadata" => catalog_xmp,
            "SpiderInfo" => dictionary! { "V" => 1 },
            "AcroForm" => dictionary! { "Fields" => vec![field.into()] },
            "Names" => dictionary! { "EmbeddedFiles" => dictionary! { "Names" => vec![
                text("list.txt"),
                Object::Dictionary(dictionary! { "Type" => "Filespec", "F" => text("list.txt"), "EF" => dictionary! { "F" => attached } }),
            ] } },
        });
        let info = doc.add_object(dictionary! {
            "Title" => text("PLANTED title"), "Author" => text("PLANTED author"),
            "Producer" => text("PLANTED producer"), "CreationDate" => text("D:2026"),
        });
        // An object of an old version: nothing uses it.
        doc.add_object(Stream::new(
            dictionary! {},
            b"BT (PLANTED old text) Tj ET".to_vec(),
        ));
        doc.trailer.set("Root", catalog);
        doc.trailer.set("Info", info);
        doc.trailer
            .set("ID", vec![text("PLANTED id"), text("PLANTED id")]);
        doc
    }

    fn bytes(mut doc: Document) -> Vec<u8> {
        let mut out = Vec::new();
        doc.save_to(&mut out).unwrap();
        out
    }

    fn cleaned(input: &[u8]) -> Vec<u8> {
        match clean(input) {
            Outcome::Clean(out) => out,
            other => panic!("{other:?}"),
        }
    }

    fn has(haystack: &[u8], needle: &[u8]) -> bool {
        haystack.windows(needle.len()).any(|w| w == needle)
    }

    /// Every byte of every object, with streams opened.
    fn opened(file: &[u8]) -> Vec<u8> {
        let mut doc = Document::load_mem(file).unwrap();
        doc.decompress();
        let mut out = Vec::new();
        doc.save_to(&mut out).unwrap();
        out
    }

    #[test]
    fn the_metadata_goes_and_the_document_stays() {
        let input = bytes(full());
        assert!(has(&opened(&input), b"PLANTED"));
        assert!(problems(&input).len() >= 10, "{:?}", problems(&input));
        let out = cleaned(&input);
        assert_eq!(problems(&out), Vec::<String>::new());
        let all = opened(&out);
        assert!(!has(&all, b"PLANTED") && !has(&out, b"PLANTED"));
        // What the person made stays.
        for kept in [
            &b"(Hello) Tj"[..],
            b"Check this",
            b"family_name",
            b"Riverside",
            b"list.txt",
            b"milk",
        ] {
            assert!(has(&all, kept), "{}", String::from_utf8_lossy(kept));
        }
        // The JPEG: its picture bytes, JFIF, the colour profile, Adobe's
        // note and the table, and nothing else.
        let doc = Document::load_mem(&out).unwrap();
        let picture = doc
            .objects
            .values()
            .find_map(|object| match object {
                Object::Stream(stream) if camera_jpeg(stream).is_some() => {
                    Some(stream.content.clone())
                }
                _ => None,
            })
            .unwrap();
        assert_eq!(
            picture,
            jpeg(
                &[
                    JFIF,
                    (0xE2, b"ICC_PROFILE\0\x01\x01profile"),
                    (0xEE, b"Adobe\0\x64\0\0\0\0\x01"),
                    TABLE
                ],
                b""
            )
        );
        // A clean file cleaned again is the same bytes.
        assert_eq!(cleaned(&out), out);
        assert!(out.len() < input.len());
    }

    #[test]
    fn the_check_names_each_thing_the_rule_forbids() {
        let clean_file = cleaned(&bytes(full()));
        let with = |change: &dyn Fn(&mut Document)| {
            let mut doc = Document::load_mem(&clean_file).unwrap();
            doc.objects.retain(|_, object| !is_table(object));
            change(&mut doc);
            problems(&bytes(doc))
        };
        assert!(with(&|_| {}).is_empty());
        let page = |doc: &mut Document| doc.page_iter().next().unwrap();
        type Change = Box<dyn Fn(&mut Document)>;
        let cases: Vec<(&str, Change)> = vec![
            (
                "Info",
                Box::new(|doc| {
                    let info = doc.add_object(dictionary! { "Title" => text("t") });
                    doc.trailer.set("Info", info);
                }),
            ),
            (
                "ID",
                Box::new(|doc| doc.trailer.set("ID", vec![text("a"), text("a")])),
            ),
            (
                "metadata stream",
                Box::new(|doc| {
                    let xmp = doc.add_object(Stream::new(
                        dictionary! { "Type" => "Metadata" },
                        b"x".to_vec(),
                    ));
                    doc.catalog_mut().unwrap().set("Lang", xmp);
                }),
            ),
            (
                "PieceInfo",
                Box::new(move |doc| {
                    let id = page(doc);
                    doc.get_dictionary_mut(id)
                        .unwrap()
                        .set("PieceInfo", dictionary! {});
                }),
            ),
            (
                "ModDate",
                Box::new(move |doc| {
                    let id = page(doc);
                    doc.get_dictionary_mut(id).unwrap().set(
                        "Deep",
                        vec![Object::Dictionary(dictionary! { "ModDate" => text("D:1") })],
                    );
                }),
            ),
            (
                "the time of a mark",
                Box::new(move |doc| {
                    let id = page(doc);
                    let mark = doc.add_object(dictionary! { "Subtype" => "Highlight", "Rect" => vec![0.into()], "M" => text("D:1") });
                    doc.get_dictionary_mut(id)
                        .unwrap()
                        .set("Annots", vec![mark.into()]);
                }),
            ),
            (
                "the name of who made a mark",
                Box::new(move |doc| {
                    let id = page(doc);
                    let mark = doc.add_object(dictionary! { "Subtype" => "Highlight", "Rect" => vec![0.into()], "T" => text("me") });
                    doc.get_dictionary_mut(id)
                        .unwrap()
                        .set("Annots", vec![mark.into()]);
                }),
            ),
            (
                "nothing uses",
                Box::new(|doc| {
                    doc.add_object(dictionary! { "Old" => text("version") });
                }),
            ),
            (
                "JPEG with metadata part E1",
                Box::new(move |doc| {
                    let id = page(doc);
                    let photo = doc.add_object(Stream::new(
                        dictionary! { "Filter" => "DCTDecode" },
                        jpeg(&[(0xE1, b"Exif\0\0")], b""),
                    ));
                    doc.get_dictionary_mut(id).unwrap().set("Thumb", photo);
                }),
            ),
            (
                "bytes after its end",
                Box::new(move |doc| {
                    let id = page(doc);
                    let photo = doc.add_object(Stream::new(
                        dictionary! { "Filter" => "DCTDecode" },
                        jpeg(&[TABLE], b"more"),
                    ));
                    doc.get_dictionary_mut(id).unwrap().set("Thumb", photo);
                }),
            ),
        ];
        for (word, change) in cases {
            let found = with(&*change);
            assert!(
                found.iter().any(|problem| problem.contains(word)),
                "{word}: {found:?}"
            );
        }
        // Bytes after the end of the file, and a second version added to it.
        let mut longer = clean_file.clone();
        longer.extend_from_slice(b"PLANTED");
        assert!(problems(&longer)
            .iter()
            .any(|p| p.contains("after the end")));
    }

    #[test]
    fn a_locked_or_signed_file_is_named_and_not_written() {
        let mut signed = full();
        let signature = signed.add_object(dictionary! {
            "Type" => "Sig", "ByteRange" => vec![0.into(), 1.into(), 2.into(), 3.into()], "Contents" => text("00"),
        });
        signed
            .catalog_mut()
            .unwrap()
            .set("Perms", dictionary! { "DocMDP" => signature });
        assert_eq!(clean(&bytes(signed)), Outcome::Signed);

        let mut locked = full();
        let encrypt = locked.add_object(dictionary! { "Filter" => "Standard", "V" => 1, "R" => 2 });
        locked.trailer.set("Encrypt", encrypt);
        assert_eq!(clean(&bytes(locked)), Outcome::Locked);

        // The name of an encryption dictionary inside a stream does not
        // lock a file that is read whole (found by the fuzzer: the second
        // pass named a clean file locked).
        let mut plain = full();
        let words = plain.add_object(Stream::new(dictionary! {}, b"/Encrypt 9 0 R".to_vec()));
        plain.catalog_mut().unwrap().set("Words", words);
        let out = cleaned(&bytes(plain));
        assert!(out.windows(8).any(|w| w == b"/Encrypt"));
        assert_eq!(clean(&out), Outcome::Clean(out.clone()));
        // A file that is not read, with that name: locked, not refused.
        assert_eq!(clean(b"%PDF-1.7 /Encrypt 9 0 R"), Outcome::Locked);
    }

    #[test]
    fn odd_names_do_not_hide_a_mark_or_leave_a_pointer_to_nothing() {
        // Both found by the fuzzer, from one changed byte in a name.
        let mut doc = full();
        for object in doc.objects.values_mut() {
            match object {
                // A note that only the page's list names as an annotation.
                Object::Dictionary(dict) if dict.has(b"Contents") && dict.has(b"T") => {
                    dict.remove(b"Subtype");
                    dict.remove(b"Type");
                }
                // The metadata stream under a name that the rule does not
                // know: the stream goes, the pointer must not hang.
                Object::Stream(stream) if stream.dict.has(b"Metadata") => {
                    let xmp = stream.dict.remove(b"Metadata").unwrap();
                    stream.dict.set("Metada|a", xmp);
                }
                _ => {}
            }
        }
        // The information under a name that the trailer does not have.
        let info = doc.trailer.remove(b"Info").unwrap();
        doc.trailer.set("Inf0", info);
        let out = cleaned(&bytes(doc));
        assert_eq!(problems(&out), Vec::<String>::new());
        assert!(!has(&opened(&out), b"PLANTED"));
        assert!(has(&opened(&out), b"Check this"));
        assert_eq!(clean(&out), Outcome::Clean(out.clone()));
    }

    #[test]
    fn the_table_of_objects_is_packed() {
        // A small table stays as it is: the new fields cost more.
        assert!(!has(&cleaned(&bytes(full())), b"/Predictor 12"));
        let mut doc = full();
        let many: Vec<Object> = (0..500)
            .map(|n| doc.add_object(dictionary! { "N" => n }).into())
            .collect();
        doc.catalog_mut().unwrap().set("Many", many);
        let input = bytes(doc);
        let out = cleaned(&input);
        assert!(has(&out, b"/Predictor 12"));
        // The library reads it back: every object is there.
        assert_eq!(problems(&out), Vec::<String>::new());
        // An end that is not the library's: left as it is.
        assert_eq!(packed_table(b"%PDF-1.5 startxref\n5\n%%EOF"), None);
        assert_eq!(packed_table(b""), None);
    }

    #[test]
    fn what_is_no_pdf_is_refused() {
        assert_eq!(clean(b""), Outcome::Refused);
        assert_eq!(clean(b"%PDF-1.7 nothing more"), Outcome::Refused);
        assert_eq!(clean(b"GIF89a"), Outcome::Refused);
        let input = bytes(full());
        assert_eq!(clean(&input[5..]), Outcome::Refused);
        // Cut anywhere: refused or clean, never a stop, never metadata.
        for cut in (0..input.len()).step_by(37) {
            if let Outcome::Clean(out) = clean(&input[..cut]) {
                assert_eq!(problems(&out), Vec::<String>::new(), "cut at {cut}");
            }
        }
    }

    #[test]
    fn a_jpeg_keeps_its_picture_bytes() {
        // Nothing to take out: not written again.
        assert_eq!(jpeg_without_metadata(&jpeg(&[JFIF, TABLE], b"")), None);
        // No end mark (cut short): kept to the last byte, less its metadata.
        let whole = jpeg(&[(0xE1, b"Exif\0\0"), TABLE], b"");
        let cut = &whole[..whole.len() - 2];
        let plain = jpeg(&[TABLE], b"");
        assert_eq!(
            jpeg_without_metadata(cut).unwrap(),
            plain[..plain.len() - 2]
        );
        // Not a JPEG, or parts that run past the end: left as it is.
        assert_eq!(jpeg_without_metadata(b"\x89PNG"), None);
        assert_eq!(
            jpeg_without_metadata(&[0xFF, 0xD8, 0xFF, 0xE1, 0xFF, 0xFF, 1]),
            None
        );
        // A second scan and a table after the first: the end is the true one.
        let mut two = jpeg(&[(0xFE, b"c")], b"");
        two.truncate(two.len() - 2);
        two.extend_from_slice(&[
            0xFF, 0xC4, 0x00, 0x04, 0xFF, 0xD9, 0xFF, 0xDA, 0x00, 0x02, 7, 0xFF, 0xD9, 9, 9,
        ]);
        let out = jpeg_without_metadata(&two).unwrap();
        assert!(out.ends_with(&[7, 0xFF, 0xD9]));
    }
}
