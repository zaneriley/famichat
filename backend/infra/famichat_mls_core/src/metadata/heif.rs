//! HEIF (HEIC, AVIF) without its metadata. See `heif`.

use super::Refusal;

/// Item types whose data is metadata: EXIF, a typed document (XMP is
/// `application/rdf+xml`) and a URI item.
const METADATA_ITEMS: [&[u8; 4]; 3] = [b"Exif", b"mime", b"uri "];

/// Headers that must not be left anywhere in a HEIF file after `heif`.
const LEFT_OVER: [&[u8]; 4] = [
    b"Exif\0\0MM\0*",
    b"Exif\0\0II*\0",
    b"<x:xmpmeta",
    b"<rdf:RDF",
];

/// The boxes of "meta" that `heif` keeps: the handler, the data
/// references, the primary item, the items, their references, their
/// properties, their data and places, and the groups of items.
const IN_META: [&[u8; 4]; 9] = [
    b"hdlr", b"dinf", b"pitm", b"iinf", b"iref", b"iprp", b"idat", b"iloc", b"grpl",
];

/// One box: its type, where it starts, and where its content starts and
/// ends.
#[derive(Clone, Copy)]
struct Box4 {
    kind: [u8; 4],
    at: usize,
    start: usize,
    end: usize,
}

/// The number of `size` bytes (0 to 8), big endian, at `at`.
fn number(bytes: &[u8], at: usize, size: usize) -> Option<u64> {
    let field = bytes.get(at..at.checked_add(size)?)?;
    let mut value = 0_u64;
    for byte in field {
        value = value.checked_mul(256)?.checked_add(u64::from(*byte))?;
    }
    Some(value)
}

/// Writes `value` in the `size` bytes at `at`, big endian. `None` when it
/// does not fit.
fn put_number(bytes: &mut [u8], at: usize, size: usize, value: u64) -> Option<()> {
    let field = bytes.get_mut(at..at.checked_add(size)?)?;
    let mut rest = value;
    for slot in field.iter_mut().rev() {
        *slot = u8::try_from(rest & 0xFF).ok()?;
        rest >>= 8;
    }
    (rest == 0).then_some(())
}

fn place(value: u64) -> Result<usize, Refusal> {
    usize::try_from(value).map_err(|_| Refusal::Cut)
}

/// `at` and `more`, or `Cut`.
fn after(at: usize, more: usize) -> Result<usize, Refusal> {
    at.checked_add(more).ok_or(Refusal::Cut)
}

/// The boxes from `start` to `end` of `bytes`, or `Cut` when they do not
/// fill it exactly. Only a box that ends the file can say "to the end"
/// (size 0).
fn boxes(bytes: &[u8], start: usize, end: usize) -> Result<Vec<Box4>, Refusal> {
    let cut = Refusal::Cut;
    let mut found = Vec::new();
    let mut at = start;
    while at < end {
        let kind_at = after(at, 4)?;
        let kind: [u8; 4] = bytes
            .get(kind_at..after(kind_at, 4)?)
            .and_then(|k| k.try_into().ok())
            .ok_or(cut)?;
        let (size, header) = match number(bytes, at, 4).ok_or(cut)? {
            0 if end == bytes.len() => (end.saturating_sub(at), 8_usize),
            0 => return Err(cut),
            1 => (place(number(bytes, after(at, 8)?, 8).ok_or(cut)?)?, 16),
            n => (place(n)?, 8),
        };
        let box_end = after(at, size)?;
        if size < header || box_end > end {
            return Err(cut);
        }
        found.push(Box4 {
            kind,
            at,
            start: after(at, header)?,
            end: box_end,
        });
        at = box_end;
    }
    if at == end {
        Ok(found)
    } else {
        Err(cut)
    }
}

/// One item of "iinf": its id, if its type is a metadata type, and where
/// its entry is.
struct Entry {
    id: u64,
    metadata: bool,
    at: usize,
    end: usize,
}

/// The items of an "iinf" box. Each entry must give the item's type
/// (versions 2 and 3), and each id is there once: with two, a picture
/// could take the id of a metadata item.
fn entries(bytes: &[u8], iinf: Box4) -> Result<Vec<Entry>, Refusal> {
    let cut = Refusal::Cut;
    let count_size = if number(bytes, iinf.start, 1).ok_or(cut)? == 0 {
        2
    } else {
        4
    };
    let first = after(after(iinf.start, 4)?, count_size)?;
    let mut found: Vec<Entry> = Vec::new();
    for infe in boxes(bytes, first, iinf.end)? {
        if &infe.kind != b"infe" {
            return Err(Refusal::Unknown);
        }
        let id_size = match number(bytes, infe.start, 1).ok_or(cut)? {
            2 => 2,
            3 => 4,
            _ => return Err(Refusal::Unknown),
        };
        let id_at = after(infe.start, 4)?;
        let id = number(bytes, id_at, id_size).ok_or(cut)?;
        // After the id: the protection index (2 bytes), then the type.
        let kind_at = after(after(id_at, id_size)?, 2)?;
        // The type is in the entry, not after it.
        let kind = bytes
            .get(..infe.end)
            .and_then(|entry| entry.get(kind_at..kind_at.checked_add(4)?))
            .ok_or(cut)?;
        if found.iter().any(|e| e.id == id) {
            return Err(Refusal::Unknown);
        }
        found.push(Entry {
            id,
            metadata: METADATA_ITEMS.iter().any(|m| m.as_slice() == kind),
            at: infe.at,
            end: infe.end,
        });
    }
    Ok(found)
}

/// One extent of an item: where its offset field is, and its offset and
/// length.
struct Extent {
    at: usize,
    offset: u64,
    length: u64,
}

/// One item of "iloc": where its entry is, its construction method, its
/// base offset and where that field is, and its extents.
struct Place {
    id: u64,
    at: usize,
    end: usize,
    method: u64,
    base_at: usize,
    base: u64,
    extents: Vec<Extent>,
}

/// An "iloc" box: the sizes of its offset and base fields, and its items.
struct Index {
    offset_size: usize,
    base_size: usize,
    places: Vec<Place>,
}

/// The size in bytes of the number of items of "iloc" or "iinf", and of an
/// item id, for a box of this version.
fn wide(version: u64) -> usize {
    if version < 2 {
        2
    } else {
        4
    }
}

/// The items of an "iloc" box. The box must end with its last item.
fn index(bytes: &[u8], iloc: Box4) -> Result<Index, Refusal> {
    let read = |at: &mut usize, size: usize| -> Result<u64, Refusal> {
        let value = number(bytes, *at, size).ok_or(Refusal::Cut)?;
        *at = after(*at, size)?;
        Ok(value)
    };
    let mut at = iloc.start;
    let version = read(&mut at, 1)?;
    if version > 2 {
        return Err(Refusal::Unknown);
    }
    read(&mut at, 3)?;
    let sizes = read(&mut at, 2)?;
    let field = |shift: u32| -> Result<usize, Refusal> {
        match (sizes >> shift) & 0xF {
            0 => Ok(0),
            4 => Ok(4),
            8 => Ok(8),
            _ => Err(Refusal::Unknown),
        }
    };
    let (offset_size, length_size, base_size) = (field(12)?, field(8)?, field(4)?);
    // Version 0 has no extent index: the bits of its size are not used.
    let index_size = field(0)?;
    if version == 0 && index_size != 0 {
        return Err(Refusal::Unknown);
    }
    let count = read(&mut at, wide(version))?;
    let mut places: Vec<Place> = Vec::new();
    for _ in 0..count {
        let start = at;
        let id = read(&mut at, wide(version))?;
        let method = if version == 0 { 0 } else { read(&mut at, 2)? };
        // The data is in another file.
        if read(&mut at, 2)? != 0 {
            return Err(Refusal::CannotRemove);
        }
        let base_at = at;
        let base = read(&mut at, base_size)?;
        let extent_count = read(&mut at, 2)?;
        let mut extents = Vec::new();
        for _ in 0..extent_count {
            read(&mut at, index_size)?;
            let offset_at = at;
            let offset = read(&mut at, offset_size)?;
            let length = read(&mut at, length_size)?;
            // Length 0 is "to the end of the file": not a place that
            // stays the same in a new file.
            if length == 0 {
                return Err(Refusal::Unknown);
            }
            extents.push(Extent {
                at: offset_at,
                offset,
                length,
            });
        }
        if places.iter().any(|p| p.id == id) {
            return Err(Refusal::Unknown);
        }
        places.push(Place {
            id,
            at: start,
            end: at,
            method,
            base_at,
            base,
            extents,
        });
    }
    if at != iloc.end {
        return Err(Refusal::Unknown);
    }
    Ok(Index {
        offset_size,
        base_size,
        places,
    })
}

/// The item ids that other boxes of "meta" name as the target of
/// something: the primary item, the targets of the references of kept
/// items, the items with properties, the members of groups. Gives also
/// the references that come from a metadata item (to drop), how many
/// references stay, and the items that those are from and to.
struct Named {
    ids: Vec<u64>,
    referenced: Vec<u64>,
    dropped: Vec<(usize, usize)>,
    kept_references: usize,
}

fn named(
    bytes: &[u8],
    parts: &[Box4],
    is_metadata: &dyn Fn(u64) -> bool,
) -> Result<Named, Refusal> {
    let cut = Refusal::Cut;
    let version_of = |b: &Box4| number(bytes, b.start, 1).ok_or(cut);
    let mut found = Named {
        ids: Vec::new(),
        referenced: Vec::new(),
        dropped: Vec::new(),
        kept_references: 0,
    };
    for part in parts {
        match &part.kind {
            b"pitm" => {
                let size = if version_of(part)? == 0 { 2 } else { 4 };
                found
                    .ids
                    .push(number(bytes, after(part.start, 4)?, size).ok_or(cut)?);
            }
            b"iref" => {
                let size = match version_of(part)? {
                    0 => 2,
                    1 => 4,
                    _ => return Err(Refusal::Unknown),
                };
                for reference in boxes(bytes, after(part.start, 4)?, part.end)? {
                    let from = number(bytes, reference.start, size).ok_or(cut)?;
                    let mut at = after(reference.start, size)?;
                    let count = number(bytes, at, 2).ok_or(cut)?;
                    at = after(at, 2)?;
                    let mut to = Vec::new();
                    for _ in 0..count {
                        to.push(number(bytes, at, size).ok_or(cut)?);
                        at = after(at, size)?;
                    }
                    if at != reference.end {
                        return Err(Refusal::Unknown);
                    }
                    if is_metadata(from) {
                        found.dropped.push((reference.at, reference.end));
                    } else {
                        found.referenced.push(from);
                        found.referenced.extend(&to);
                        found.ids.extend(to);
                        found.kept_references = found.kept_references.saturating_add(1);
                    }
                }
            }
            b"iprp" => {
                for ipma in boxes(bytes, part.start, part.end)? {
                    if &ipma.kind != b"ipma" {
                        continue;
                    }
                    let id_size = if version_of(&ipma)? == 0 { 2 } else { 4 };
                    // The last flag bit: property numbers of 2 bytes.
                    let flags = number(bytes, after(ipma.start, 3)?, 1).ok_or(cut)?;
                    let property_size = if flags & 1 == 1 { 2 } else { 1 };
                    let mut at = after(ipma.start, 4)?;
                    let count = number(bytes, at, 4).ok_or(cut)?;
                    at = after(at, 4)?;
                    for _ in 0..count {
                        found.ids.push(number(bytes, at, id_size).ok_or(cut)?);
                        at = after(at, id_size)?;
                        let properties = place(number(bytes, at, 1).ok_or(cut)?)?;
                        at = after(after(at, 1)?, properties.saturating_mul(property_size))?;
                    }
                    if at != ipma.end {
                        return Err(Refusal::Unknown);
                    }
                }
            }
            b"grpl" => {
                for group in boxes(bytes, part.start, part.end)? {
                    // Version and flags, the group's id, then its members.
                    let mut at = after(group.start, 8)?;
                    let count = number(bytes, at, 4).ok_or(cut)?;
                    at = after(at, 4)?;
                    for _ in 0..count {
                        found.ids.push(number(bytes, at, 4).ok_or(cut)?);
                        at = after(at, 4)?;
                    }
                    if at != group.end {
                        return Err(Refusal::Unknown);
                    }
                }
            }
            _ => {}
        }
    }
    Ok(found)
}

/// A HEIF picture file (HEIC, AVIF) made again from the parts that draw
/// it: the "ftyp" box, the "meta" box and the data of the items that are
/// not metadata. It drops each EXIF, XMP and other metadata item (its
/// entry in the list of items, its place, its references and its data),
/// every byte of "mdat" and "idat" that no kept item has, and "free"
/// boxes. The places of the kept items are written again for the new
/// file; the bytes of their data do not change.
///
/// It refuses what it does not know: a box at the top that is not "ftyp",
/// "meta", "mdat" or "free" (a movie track, a "uuid" box), a box of
/// "meta" that is not in `IN_META`, an item without a type, an item whose
/// data is not in "mdat" or "idat". It refuses a file in which something
/// that stays names a metadata item (the primary item, a reference, a
/// property, a group). Then no EXIF or XMP header may be left anywhere in
/// the result.
pub fn heif(input: &[u8]) -> Result<Vec<u8>, Refusal> {
    let top = boxes(input, 0, input.len())?;
    let (first, rest) = top.split_first().ok_or(Refusal::NotThisFormat)?;
    if &first.kind != b"ftyp" {
        return Err(Refusal::NotThisFormat);
    }
    // What goes: ranges of the file, in any order.
    let mut gone: Vec<(usize, usize)> = Vec::new();
    // The boxes that hold item data.
    let mut data: Vec<Box4> = Vec::new();
    let mut metas: Vec<Box4> = Vec::new();
    for part in rest {
        match &part.kind {
            b"meta" => metas.push(*part),
            b"mdat" => data.push(*part),
            b"free" | b"skip" => gone.push((part.at, part.end)),
            _ => return Err(Refusal::Unknown),
        }
    }
    let [meta] = metas.as_slice() else {
        return Err(Refusal::Unknown);
    };
    // "meta" is a full box: version and flags first.
    let mut parts: Vec<Box4> = Vec::new();
    for part in boxes(input, after(meta.start, 4)?, meta.end)? {
        if matches!(&part.kind, b"free" | b"skip") {
            gone.push((part.at, part.end));
        } else if !IN_META.contains(&&part.kind) || parts.iter().any(|p| p.kind == part.kind) {
            return Err(Refusal::Unknown);
        } else {
            parts.push(part);
        }
    }
    let part = |kind: &[u8; 4]| parts.iter().find(|p| &p.kind == kind).copied();
    let idat = part(b"idat");
    data.extend(idat);

    let items = match part(b"iinf") {
        Some(iinf) => entries(input, iinf)?,
        None => Vec::new(),
    };
    let is_metadata = |id: u64| items.iter().any(|e| e.metadata && e.id == id);
    let named = named(input, &parts, &is_metadata)?;
    if named.ids.iter().any(|id| is_metadata(*id)) {
        return Err(Refusal::CannotRemove);
    }
    // A reference that stays is from and to items of the list.
    if named
        .referenced
        .iter()
        .any(|id| !items.iter().any(|e| e.id == *id))
    {
        return Err(Refusal::Unknown);
    }
    gone.extend(items.iter().filter(|e| e.metadata).map(|e| (e.at, e.end)));
    // A box of references with no reference left goes as a whole.
    let mut sized = vec![*meta];
    sized.extend(&data);
    sized.extend(part(b"iinf"));
    match part(b"iref") {
        Some(iref) if named.kept_references == 0 => gone.push((iref.at, iref.end)),
        Some(iref) => {
            gone.extend(&named.dropped);
            sized.push(iref);
        }
        None => {}
    }

    // The places of the kept items, and the bytes they have.
    let index = match part(b"iloc") {
        Some(iloc) => {
            sized.push(iloc);
            index(input, iloc)?
        }
        None => Index {
            offset_size: 0,
            base_size: 0,
            places: Vec::new(),
        },
    };
    let mut kept: Vec<(usize, usize)> = Vec::new();
    let mut kept_places: Vec<(&Place, usize)> = Vec::new();
    for item in &index.places {
        if is_metadata(item.id) {
            gone.push((item.at, item.end));
            continue;
        }
        // An item that "iinf" does not have, or data made from other
        // items: not known.
        let origin = match (item.method, idat) {
            _ if !items.iter().any(|e| e.id == item.id) => return Err(Refusal::Unknown),
            (0, _) => 0,
            (1, Some(idat)) => idat.start,
            _ => return Err(Refusal::Unknown),
        };
        for extent in &item.extents {
            let from = item.base.checked_add(extent.offset).ok_or(Refusal::Cut)?;
            let start = after(origin, place(from)?)?;
            let end = after(start, place(extent.length)?)?;
            if !data.iter().any(|d| d.start <= start && end <= d.end) {
                return Err(Refusal::Unknown);
            }
            kept.push((start, end));
        }
        kept_places.push((item, origin));
    }
    // Every byte of a data box that no kept item has goes.
    kept.sort_unstable();
    for holder in &data {
        let mut at = holder.start;
        for (start, end) in &kept {
            if holder.start <= *start && *end <= holder.end {
                // Nothing, when this item starts where the last one ended.
                gone.push((at, at.max(*start)));
                at = at.max(*end);
            }
        }
        gone.push((at, holder.end));
    }
    gone.sort_unstable();

    // The new file: the old one without what goes.
    let mut out = Vec::with_capacity(input.len());
    let mut at = 0;
    for (start, end) in &gone {
        out.extend_from_slice(input.get(at..*start).ok_or(Refusal::Cut)?);
        at = *end;
    }
    out.extend_from_slice(input.get(at..).ok_or(Refusal::Cut)?);
    // How many bytes went before place `p` of the old file, and where `p`
    // is in the new file.
    let before = |p: usize| -> usize {
        gone.iter().fold(0_usize, |sum, (start, end)| {
            sum.saturating_add(p.min(*end).saturating_sub(*start))
        })
    };
    let moved = |p: usize| p.saturating_sub(before(p));

    // The sizes of the boxes that lost bytes, and the two numbers of items.
    let cut = Refusal::Cut;
    for holder in &sized {
        let less = before(holder.end).saturating_sub(before(holder.at));
        // A size of 0 ("to the end of the file") stays 0.
        let (field, size) = match number(input, holder.at, 4).ok_or(cut)? {
            1 => (after(holder.at, 8)?, 8),
            _ => (holder.at, 4),
        };
        let old = number(input, field, size).ok_or(cut)?;
        let new = old.saturating_sub(u64::try_from(less).map_err(|_| cut)?);
        put_number(&mut out, moved(field), size, new).ok_or(cut)?;
    }
    let count_of = |n: usize| u64::try_from(n).map_err(|_| cut);
    if let Some(iinf) = part(b"iinf") {
        let size = wide(number(input, iinf.start, 1).ok_or(cut)?.saturating_mul(2));
        let stay = items.iter().filter(|e| !e.metadata).count();
        put_number(
            &mut out,
            moved(after(iinf.start, 4)?),
            size,
            count_of(stay)?,
        )
        .ok_or(cut)?;
    }
    if let Some(iloc) = part(b"iloc") {
        let size = wide(number(input, iloc.start, 1).ok_or(cut)?);
        put_number(
            &mut out,
            moved(after(iloc.start, 6)?),
            size,
            count_of(kept_places.len())?,
        )
        .ok_or(cut)?;
    }
    // The places of the kept items in the new file. A place can only
    // become smaller, so it fits in its field.
    for (item, origin) in kept_places {
        let mut places = Vec::new();
        // The base moves as far as the extent that moves most; with no
        // base field, the offset is the whole place.
        let mut base = if index.base_size == 0 { 0 } else { item.base };
        for extent in &item.extents {
            let old = after(origin, place(item.base.saturating_add(extent.offset))?)?;
            let new = count_of(moved(old).saturating_sub(moved(origin)))?;
            if index.base_size != 0 {
                base = base.min(new.saturating_sub(extent.offset));
            }
            places.push(new);
        }
        put_number(&mut out, moved(item.base_at), index.base_size, base).ok_or(cut)?;
        for (extent, new) in item.extents.iter().zip(places) {
            put_number(
                &mut out,
                moved(extent.at),
                index.offset_size,
                new.saturating_sub(base),
            )
            .ok_or(cut)?;
        }
    }
    if LEFT_OVER
        .iter()
        .any(|header| out.windows(header.len()).any(|w| w == *header))
    {
        return Err(Refusal::CannotRemove);
    }
    Ok(out)
}

/// A reader for `heif_clean`: takes numbers one after the other.
struct Reader<'a> {
    bytes: &'a [u8],
    at: usize,
}

impl Reader<'_> {
    fn take(&mut self, size: usize) -> Option<u64> {
        let value = number(self.bytes, self.at, size)?;
        self.at = self.at.checked_add(size)?;
        Some(value)
    }
}

/// True when `out` has only what `heif` may keep. It is the check that
/// tests and the fuzzer use on the output of `heif`, written apart from
/// it, on the rule only: "ftyp", then one "meta" and "mdat" boxes; in
/// "meta" only the boxes of `IN_META`; no item of a metadata type; each
/// place and each reference is of an item of the list; each byte of
/// "mdat" and "idat" is a byte of an item; no EXIF or XMP header.
pub fn heif_clean(out: &[u8]) -> bool {
    clean(out).unwrap_or(false)
}

fn clean(out: &[u8]) -> Option<bool> {
    let top = boxes(out, 0, out.len()).ok()?;
    let (first, rest) = top.split_first()?;
    let metas: Vec<&Box4> = rest.iter().filter(|b| &b.kind == b"meta").collect();
    let [meta] = metas.as_slice() else {
        return Some(false);
    };
    if &first.kind != b"ftyp" || rest.iter().any(|b| !matches!(&b.kind, b"meta" | b"mdat")) {
        return Some(false);
    }
    let parts = boxes(out, meta.start.checked_add(4)?, meta.end).ok()?;
    if parts.iter().any(|p| !IN_META.contains(&&p.kind)) {
        return Some(false);
    }
    let part = |kind: &[u8; 4]| parts.iter().find(|p| &p.kind == kind);

    // The items of the list: none is metadata.
    let mut ids = Vec::new();
    if let Some(iinf) = part(b"iinf") {
        let mut reader = Reader {
            bytes: out,
            at: iinf.start,
        };
        let version = reader.take(1)?;
        reader.take(3)?;
        reader.take(if version == 0 { 2 } else { 4 })?;
        for infe in boxes(out, reader.at, iinf.end).ok()? {
            let mut reader = Reader {
                bytes: out,
                at: infe.start,
            };
            let version = reader.take(1)?;
            reader.take(3)?;
            ids.push(reader.take(if version == 2 { 2 } else { 4 })?);
            reader.take(2)?;
            let kind = out.get(reader.at..reader.at.checked_add(4)?)?;
            if &infe.kind != b"infe"
                || !matches!(version, 2 | 3)
                || METADATA_ITEMS.iter().any(|m| m.as_slice() == kind)
            {
                return Some(false);
            }
        }
    }

    // The places: each is of an item of the list.
    let idat = part(b"idat");
    let mut covered: Vec<(u64, u64)> = Vec::new();
    if let Some(iloc) = part(b"iloc") {
        let mut reader = Reader {
            bytes: out,
            at: iloc.start,
        };
        let version = reader.take(1)?;
        reader.take(3)?;
        let sizes = reader.take(2)?;
        let size = |shift: u32| usize::try_from((sizes >> shift) & 0xF).ok();
        let id_size = if version < 2 { 2 } else { 4 };
        if version == 0 && size(0)? != 0 {
            return Some(false);
        }
        for _ in 0..reader.take(id_size)? {
            let id = reader.take(id_size)?;
            let method = if version == 0 { 0 } else { reader.take(2)? };
            reader.take(2)?;
            let base = reader.take(size(4)?)?;
            let origin = match method {
                0 => 0,
                1 => u64::try_from(idat?.start).ok()?,
                _ => return Some(false),
            };
            for _ in 0..reader.take(2)? {
                reader.take(size(0)?)?;
                let start = origin
                    .checked_add(base)?
                    .checked_add(reader.take(size(12)?)?)?;
                let length = reader.take(size(8)?)?;
                if length == 0 {
                    return Some(false);
                }
                covered.push((start, start.checked_add(length)?));
            }
            if !ids.contains(&id) {
                return Some(false);
            }
        }
    }
    covered.sort_unstable();
    for holder in rest.iter().filter(|b| &b.kind == b"mdat").chain(idat) {
        let mut at = u64::try_from(holder.start).ok()?;
        for (start, end) in &covered {
            if *start <= at {
                at = at.max(*end);
            }
        }
        if at < u64::try_from(holder.end).ok()? {
            return Some(false);
        }
    }

    // The references: from and to items of the list.
    if let Some(iref) = part(b"iref") {
        let id_size = if number(out, iref.start, 1)? == 0 {
            2
        } else {
            4
        };
        for reference in boxes(out, iref.start.checked_add(4)?, iref.end).ok()? {
            let mut reader = Reader {
                bytes: out,
                at: reference.start,
            };
            let from = reader.take(id_size)?;
            let mut named = vec![from];
            for _ in 0..reader.take(2)? {
                named.push(reader.take(id_size)?);
            }
            if named.iter().any(|id| !ids.contains(id)) {
                return Some(false);
            }
        }
    }
    Some(
        !LEFT_OVER
            .iter()
            .any(|header| out.windows(header.len()).any(|w| w == *header)),
    )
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

    const PICTURE: &[u8] = b"PICTUREDATA-hevc";
    const GRID: &[u8] = b"GRIDDATA";
    const EXIF_DATA: &[u8] = b"\0\0\0\x06Exif\0\0MM\0*GPS35.6586";
    const XMP: &[u8] = b"<x:xmpmeta><rdf:RDF>GPS</rdf:RDF></x:xmpmeta>";

    /// The forms of the index of a HEIF file that `heif` reads.
    #[derive(Clone, Copy, Debug)]
    struct Shape {
        /// The version of "iloc": 0, 1 or 2 (or one that `heif` refuses).
        /// With 2, the ids in "iloc", "pitm", "iref" and "ipma" have 4
        /// bytes.
        iloc: u8,
        /// The version of each "infe": 2 (ids of 2 bytes) or 3 (4 bytes).
        infe: u8,
        /// Offsets, lengths and bases of 8 bytes (not 4, and no base).
        wide: bool,
        /// An extent index of 4 bytes before each extent (not for iloc 0).
        index: bool,
        /// A second kept item, made from the picture, with its data in
        /// "idat", and the metadata before it in "idat" (not for iloc 0).
        /// Else the metadata is in "mdat", before the picture.
        in_idat: bool,
        /// "mdat" gives its size as a 64-bit number.
        large: bool,
        /// "mdat" comes before "meta".
        data_first: bool,
    }

    const PLAIN: Shape = Shape {
        iloc: 1,
        infe: 2,
        wide: false,
        index: false,
        in_idat: false,
        large: false,
        data_first: false,
    };
    const WITH_IDAT: Shape = Shape {
        in_idat: true,
        ..PLAIN
    };

    fn bx(kind: &[u8; 4], body: &[u8]) -> Vec<u8> {
        let mut out = u32::try_from(body.len() + 8)
            .unwrap()
            .to_be_bytes()
            .to_vec();
        out.extend_from_slice(kind);
        out.extend_from_slice(body);
        out
    }

    fn be(value: usize, size: usize) -> Vec<u8> {
        u64::try_from(value).unwrap().to_be_bytes()[8 - size..].to_vec()
    }

    /// Where the box at the end of `path` is (its start, its content's
    /// start and its end). A reader for the tests, apart from `boxes`.
    fn find(file: &[u8], path: &[&[u8; 4]]) -> (usize, usize, usize) {
        let (mut from, mut to) = (0, file.len());
        let mut found = (0, 0, 0);
        for kind in path {
            let mut at = from;
            loop {
                assert!(at < to, "no {:?}", std::str::from_utf8(*kind));
                let size =
                    usize::try_from(u32::from_be_bytes(file[at..at + 4].try_into().unwrap()))
                        .unwrap();
                let (size, head) = match size {
                    0 => (to - at, 8),
                    1 => (
                        usize::try_from(u64::from_be_bytes(
                            file[at + 8..at + 16].try_into().unwrap(),
                        ))
                        .unwrap(),
                        16,
                    ),
                    n => (n, 8),
                };
                if &file[at + 4..at + 8] == *kind {
                    found = (at, at + head, at + size);
                    break;
                }
                at += size;
            }
            // "meta" has a version and flags before its boxes.
            from = found.1 + if *kind == b"meta" { 4 } else { 0 };
            to = found.2;
        }
        found
    }

    /// A HEIF file of the given shape: a picture item (id 1), with
    /// `in_idat` an item made from it (id 4), and with `metadata` an EXIF
    /// item (2), an XMP item (3), their references and two "free" boxes.
    /// Without `metadata` it is the file that `heif` must make from the
    /// file with `metadata`.
    fn shaped(shape: Shape, metadata: bool) -> Vec<u8> {
        let ids = if shape.iloc >= 2 { 4 } else { 2 };
        let version = u8::from(shape.iloc >= 2);
        let secret: Vec<u8> = if metadata {
            [EXIF_DATA, XMP].concat()
        } else {
            Vec::new()
        };
        let ftyp = bx(b"ftyp", b"heic\0\0\0\0mif1heic");
        let hdlr = bx(b"hdlr", &[&[0; 8][..], b"pict", &[0; 13]].concat());
        let pitm = bx(b"pitm", &[&[version, 0, 0, 0][..], &be(1, ids)].concat());
        // (id, type, what follows the type)
        let mut listed: Vec<(usize, &[u8; 4], &[u8])> = vec![(1, b"hvc1", b"\0")];
        if metadata {
            listed.push((2, b"Exif", b"\0"));
            listed.push((3, b"mime", b"\0application/rdf+xml\0"));
        }
        if shape.in_idat {
            listed.push((4, b"grid", b"\0"));
        }
        let entry_ids = if shape.infe == 3 { 4 } else { 2 };
        let mut iinf_body = vec![u8::from(shape.infe == 3), 0, 0, 0];
        iinf_body.extend(be(listed.len(), entry_ids));
        for (id, kind, rest) in &listed {
            let body = [
                &[shape.infe, 0, 0, 0][..],
                &be(*id, entry_ids),
                &[0, 0],
                &kind[..],
                rest,
            ]
            .concat();
            iinf_body.extend(bx(b"infe", &body));
        }
        let iinf = bx(b"iinf", &iinf_body);
        let ipco = bx(b"ipco", &bx(b"ispe", &[0; 12]));
        let ipma = bx(
            b"ipma",
            &[
                &[version, 0, 0, 0][..],
                &[0, 0, 0, 1],
                &be(1, ids),
                &[1, 0x81],
            ]
            .concat(),
        );
        let iprp = bx(b"iprp", &[ipco, ipma].concat());
        let reference = |kind: &[u8; 4], from: usize, to: usize| {
            bx(kind, &[be(from, ids), vec![0, 1], be(to, ids)].concat())
        };
        let mut references = Vec::new();
        if metadata {
            references.extend(reference(b"cdsc", 2, 1));
        }
        if shape.in_idat {
            references.extend(reference(b"dimg", 4, 1));
        }
        if metadata {
            references.extend(reference(b"cdsc", 3, 1));
        }
        let iref = if references.is_empty() {
            Vec::new()
        } else {
            bx(b"iref", &[&[version, 0, 0, 0][..], &references].concat())
        };
        let idat = if shape.in_idat {
            bx(b"idat", &[&secret[..], GRID].concat())
        } else {
            Vec::new()
        };
        let data = if shape.in_idat {
            PICTURE.to_vec()
        } else {
            [&secret[..], PICTURE].concat()
        };
        let mdat = if shape.large {
            [&[0, 0, 0, 1][..], b"mdat", &be(data.len() + 16, 8), &data].concat()
        } else {
            bx(b"mdat", &data)
        };
        // (id, method, place from the origin of the method, length)
        let file_of = |places: &[(usize, u8, usize, usize)]| -> Vec<u8> {
            let size = if shape.wide { 8_u8 } else { 4 };
            let base_size = if shape.wide { 8_u8 } else { 0 };
            let index_size = if shape.index { 4_u8 } else { 0 };
            let mut body = vec![
                shape.iloc,
                0,
                0,
                0,
                size << 4 | size,
                base_size << 4 | index_size,
            ];
            body.extend(be(places.len(), ids));
            for (id, method, place, length) in places {
                body.extend(be(*id, ids));
                if shape.iloc > 0 {
                    body.extend_from_slice(&[0, *method]);
                }
                body.extend_from_slice(&[0, 0]);
                // With a base, a part of the place is in the base.
                let offset = if shape.wide { 3.min(*place) } else { *place };
                if shape.wide {
                    body.extend(be(place - offset, 8));
                }
                body.extend_from_slice(&[0, 1]);
                if shape.index {
                    body.extend_from_slice(&[0, 0, 0, 9]);
                }
                body.extend(be(offset, usize::from(size)));
                body.extend(be(*length, usize::from(size)));
            }
            let skip = if metadata {
                bx(b"skip", b"PLANTED skip")
            } else {
                Vec::new()
            };
            let meta = bx(
                b"meta",
                &[
                    &[0, 0, 0, 0][..],
                    &skip,
                    &hdlr,
                    &pitm,
                    &iinf,
                    &iprp,
                    &iref,
                    &idat,
                    &bx(b"iloc", &body),
                ]
                .concat(),
            );
            let free = if metadata {
                bx(b"free", b"PLANTED free")
            } else {
                Vec::new()
            };
            if shape.data_first {
                [&ftyp[..], &free, &mdat, &meta].concat()
            } else {
                [&ftyp[..], &free, &meta, &mdat].concat()
            }
        };
        // The places: from a draft with the same lengths.
        let places = |file: &[u8]| -> Vec<(usize, u8, usize, usize)> {
            let in_mdat = find(file, &[b"mdat"]).1;
            let mut found = Vec::new();
            if shape.in_idat {
                found.push((1, 0, in_mdat, PICTURE.len()));
                if metadata {
                    found.push((2, 1, 0, EXIF_DATA.len()));
                }
                found.push((4, 1, secret.len(), GRID.len()));
                if metadata {
                    found.push((3, 1, EXIF_DATA.len(), XMP.len()));
                }
            } else {
                if metadata {
                    found.push((3, 0, in_mdat + EXIF_DATA.len(), XMP.len()));
                }
                found.push((1, 0, in_mdat + secret.len(), PICTURE.len()));
                if metadata {
                    found.push((2, 0, in_mdat, EXIF_DATA.len()));
                }
            }
            found
        };
        let count = listed.len();
        let draft = file_of(&vec![(1, 0, 0, 1); count]);
        let file = file_of(&places(&draft));
        assert_eq!(file.len(), draft.len());
        file
    }

    fn shapes() -> Vec<Shape> {
        let mut shapes = Vec::new();
        for iloc in 0..=2 {
            for infe in [2, 3] {
                for bits in 0..32_u8 {
                    let on = |bit: u8| bits & (1 << bit) != 0;
                    let shape = Shape {
                        iloc,
                        infe,
                        wide: on(0),
                        index: on(1),
                        in_idat: on(2),
                        large: on(3),
                        data_first: on(4),
                    };
                    if iloc > 0 || !(shape.index || shape.in_idat) {
                        shapes.push(shape);
                    }
                }
            }
        }
        shapes
    }

    fn has(bytes: &[u8], word: &[u8]) -> bool {
        bytes.windows(word.len()).any(|w| w == word)
    }

    // req: ATT-07
    #[test]
    fn heif_makes_the_file_that_never_had_the_metadata() {
        let shapes = shapes();
        assert_eq!(shapes.len(), 144);
        for shape in shapes {
            let with = shaped(shape, true);
            let without = shaped(shape, false);
            assert!(has(&with, b"GPS") && has(&with, b"PLANTED"));
            assert!(!heif_clean(&with), "{shape:?}");
            assert!(heif_clean(&without), "{shape:?}");
            let out = heif(&with).unwrap_or_else(|r| panic!("{shape:?}: {r:?}"));
            assert_eq!(out, without, "{shape:?}");
            assert_eq!(heif(&without).as_ref(), Ok(&without), "{shape:?}");
        }
    }

    /// The first byte of item `n` (from 0) of the "iloc" of a file of
    /// shape `PLAIN` or `WITH_IDAT`: each item has 16 bytes (id 2, method
    /// 2, data reference 2, extents 2, offset 4, length 4).
    fn item(file: &[u8], n: usize) -> usize {
        find(file, &[b"meta", b"iloc"]).1 + 8 + 16 * n
    }

    /// `file` with `value` at `at`.
    fn set(file: &[u8], at: usize, value: &[u8]) -> Vec<u8> {
        let mut out = file.to_vec();
        out[at..at + value.len()].copy_from_slice(value);
        out
    }

    /// `file` (of a shape with "mdat" first) with `more` at the end of
    /// the box at `path`, which ends the file, and of the boxes around it.
    fn grown(file: &[u8], path: &[&[u8; 4]], more: &[u8]) -> Vec<u8> {
        let mut out = file.to_vec();
        for depth in 1..=path.len() {
            let (at, _, end) = find(file, &path[..depth]);
            assert_eq!(end, file.len());
            let size = u32::try_from(end - at + more.len()).unwrap();
            out[at..at + 4].copy_from_slice(&size.to_be_bytes());
        }
        out.extend_from_slice(more);
        out
    }

    // req: ATT-07
    #[test]
    fn heif_refuses_the_boxes_it_does_not_know() {
        let file = shaped(
            Shape {
                data_first: true,
                ..PLAIN
            },
            true,
        );
        assert!(heif(&file).is_ok());
        let ftyp = &file[..find(&file, &[b"ftyp"]).2];
        let (meta_at, _, meta_end) = find(&file, &[b"meta"]);
        let meta = &file[meta_at..meta_end];
        let (mdat_at, _, mdat_end) = find(&file, &[b"mdat"]);
        let mdat = &file[mdat_at..mdat_end];
        let unknown = Err(Refusal::Unknown);
        // Not HEIF: nothing, or another first box.
        assert_eq!(heif(&[]), Err(Refusal::NotThisFormat));
        assert_eq!(
            heif(&[mdat, ftyp, meta].concat()),
            Err(Refusal::NotThisFormat)
        );
        // At the top: a box of another kind, no "meta", two "meta".
        for kind in [b"uuid", b"moov", b"moof", b"udta"] {
            let other = bx(kind, b"PLANTED place 35.6586");
            assert_eq!(heif(&[&file[..], &other].concat()), unknown);
            assert!(!heif_clean(&[&shaped(PLAIN, false)[..], &other].concat()));
        }
        assert_eq!(heif(&[ftyp, mdat].concat()), unknown);
        assert_eq!(heif(&[&file[..], meta].concat()), unknown);
        assert!(!heif_clean(&[ftyp, mdat].concat()));
        // In "meta": a box of another kind, and the same box twice.
        assert_eq!(
            heif(&grown(&file, &[b"meta"], &bx(b"udta", b"PLANTED"))),
            unknown
        );
        let (hdlr_at, _, hdlr_end) = find(&file, &[b"meta", b"hdlr"]);
        let again = &file[hdlr_at..hdlr_end];
        assert_eq!(heif(&grown(&file, &[b"meta"], again)), unknown);
        // In the list of items: a box that is no entry, an entry of a
        // version without a type, two entries with one id.
        let (_, list, _) = find(&file, &[b"meta", b"iinf"]);
        assert_eq!(heif(&set(&file, list + 6 + 4, b"inff")), unknown);
        for version in [0, 1, 4] {
            assert_eq!(heif(&set(&file, list + 6 + 8, &[version])), unknown);
        }
        // An entry that ends before its type: the bytes after it (the
        // next box) are not its type.
        let no_type = bx(b"infe", &[2, 0, 0, 0, 0, 1, 0, 0]);
        let listed = bx(b"iinf", &[&[0, 0, 0, 0, 0, 1][..], &no_type].concat());
        let body = [&[0; 4][..], &listed, again].concat();
        assert_eq!(
            heif(&[ftyp, &bx(b"meta", &body)].concat()),
            Err(Refusal::Cut)
        );
        let second = list + 6 + 21;
        assert_eq!(&file[second + 4..second + 8], b"infe");
        assert_eq!(heif(&set(&file, second + 12, &[0, 1])), unknown);
        // The same checks, by the check on the output.
        let clean = shaped(PLAIN, false);
        let (_, list, _) = find(&clean, &[b"meta", b"iinf"]);
        assert!(!heif_clean(&set(&clean, list + 6 + 4, b"inff")));
        for version in [0, 1, 4] {
            assert!(!heif_clean(&set(&clean, list + 6 + 8, &[version])));
        }
        assert!(!heif_clean(&set(&clean, list + 6 + 16, b"Exif")));
        assert!(!heif_clean(&set(&clean, list + 6 + 16, b"mime")));
        assert!(!heif_clean(&set(&clean, list + 6 + 16, b"uri ")));
        let (meta_at, ..) = find(&clean, &[b"meta"]);
        let (hdlr_at, ..) = find(&clean, &[b"meta", b"hdlr"]);
        assert!(!heif_clean(&set(&clean, hdlr_at + 4, b"udta")));
        assert!(!heif_clean(&set(&clean, hdlr_at + 4, b"free")));
        assert!(!heif_clean(&set(&clean, meta_at + 4, b"free")));
        assert!(!heif_clean(&clean[find(&clean, &[b"ftyp"]).2..]));
    }

    // req: ATT-07
    #[test]
    fn heif_refuses_places_it_cannot_write_again() {
        let unknown = Err(Refusal::Unknown);
        let file = shaped(PLAIN, true);
        // The items of the index: XMP (3), the picture (1), EXIF (2).
        let picture = item(&file, 1);
        assert_eq!(&file[picture..picture + 8], &[0, 1, 0, 0, 0, 0, 0, 1]);
        let (iloc_at, iloc, _) = find(&file, &[b"meta", b"iloc"]);
        // A version and sizes that are not known.
        assert_eq!(heif(&set(&file, iloc, &[3])), unknown);
        for sizes in [[0x24, 0x00], [0x42, 0x00], [0x44, 0x20]] {
            assert_eq!(heif(&set(&file, iloc + 4, &sizes)), unknown);
        }
        // An extent index of a size that is not known (version 1 and 2
        // have one; version 0 does not, and its bits must be 0).
        assert_eq!(heif(&set(&file, iloc + 5, &[0x02])), unknown);
        for old in [true, false].map(|metadata| shaped(Shape { iloc: 0, ..PLAIN }, metadata)) {
            let old_iloc = find(&old, &[b"meta", b"iloc"]).1;
            for bits in [0x02, 0x04] {
                assert_eq!(heif(&set(&old, old_iloc + 5, &[bits])), unknown);
                assert!(!heif_clean(&set(&old, old_iloc + 5, &[bits])));
            }
        }
        // Data in another file.
        assert_eq!(
            heif(&set(&file, picture + 4, &[0, 1])),
            Err(Refusal::CannotRemove)
        );
        // A length of 0, for the picture and for metadata.
        assert_eq!(heif(&set(&file, picture + 12, &[0; 4])), unknown);
        assert_eq!(heif(&set(&file, item(&file, 0) + 12, &[0; 4])), unknown);
        // Two places for one item, and a place for an item that is not in
        // the list.
        assert_eq!(heif(&set(&file, picture, &[0, 3])), unknown);
        assert_eq!(heif(&set(&file, picture, &[0, 9])), unknown);
        // A method that is not known, and "idat" data with no "idat".
        assert_eq!(heif(&set(&file, picture + 2, &[0, 2])), unknown);
        assert_eq!(heif(&set(&file, picture + 2, &[0, 1])), unknown);
        // The picture's data in no data box: before "mdat" (by 1 byte and
        // at the start of the file), and after its end (by 1 byte).
        let place = u32::from_be_bytes(file[picture + 8..picture + 12].try_into().unwrap());
        assert_eq!(usize::try_from(place).unwrap() + PICTURE.len(), file.len());
        for bad in [0, find(&file, &[b"mdat"]).1 as u32 - 1, place + 1] {
            assert_eq!(heif(&set(&file, picture + 8, &bad.to_be_bytes())), unknown);
        }
        // Bytes in the index after its last item.
        let last = shaped(
            Shape {
                data_first: true,
                ..PLAIN
            },
            true,
        );
        assert_eq!(heif(&grown(&last, &[b"meta", b"iloc"], &[0])), unknown);
        // A number of items that is larger than the box.
        assert!(heif(&set(&file, iloc + 6, &[0, 4])).is_err());
        assert!(iloc_at > 0);

        // The same for the check on the output.
        let clean = shaped(PLAIN, false);
        let picture = item(&clean, 0);
        assert!(!heif_clean(&set(&clean, picture, &[0, 9])));
        assert!(!heif_clean(&set(&clean, picture + 2, &[0, 2])));
        assert!(!heif_clean(&set(&clean, picture + 2, &[0, 1])));
        assert!(!heif_clean(&set(&clean, picture + 12, &[0; 4])));
        // One byte of "mdat" that no item has: at its start, and at its end.
        let place = u32::from_be_bytes(clean[picture + 8..picture + 12].try_into().unwrap());
        let length = u32::try_from(PICTURE.len()).unwrap();
        assert!(!heif_clean(&set(
            &clean,
            picture + 8,
            &(place + 1).to_be_bytes()
        )));
        assert!(!heif_clean(&set(
            &clean,
            picture + 12,
            &(length - 1).to_be_bytes()
        )));
        // The same for "idat".
        let clean = shaped(WITH_IDAT, false);
        let grid = item(&clean, 1);
        assert_eq!(&clean[grid..grid + 4], &[0, 4, 0, 1]);
        assert!(!heif_clean(&set(&clean, grid + 8, &[0, 0, 0, 1])));
        assert!(!heif_clean(&set(&clean, grid + 12, &[0, 0, 0, 7])));
        assert!(heif_clean(&set(&clean, grid + 12, &[0, 0, 0, 9])));
    }

    // req: ATT-07
    #[test]
    fn heif_refuses_a_file_in_which_something_kept_names_a_metadata_item() {
        let cannot = Err(Refusal::CannotRemove);
        let unknown = Err(Refusal::Unknown);
        for wide_ids in [false, true] {
            let shape = Shape {
                iloc: if wide_ids { 2 } else { 1 },
                ..WITH_IDAT
            };
            let ids = if wide_ids { 4 } else { 2 };
            let id = |n: u8| [vec![0; ids - 1], vec![n]].concat();
            let file = shaped(shape, true);
            assert!(heif(&file).is_ok());
            // The primary item.
            let (_, pitm, _) = find(&file, &[b"meta", b"pitm"]);
            assert_eq!(heif(&set(&file, pitm + 4, &id(2))), cannot);
            // The item that has properties.
            let (_, ipma, _) = find(&file, &[b"meta", b"iprp", b"ipma"]);
            assert_eq!(heif(&set(&file, ipma + 8, &id(3))), cannot);
            // The item that a kept item is made from. The references:
            // 2 to 1, 4 to 1, 3 to 1, each of 8 + 2 ids + 2 bytes.
            let (_, iref, _) = find(&file, &[b"meta", b"iref"]);
            let each = 8 + 2 * ids + 2;
            let made_from = iref + 4 + each + 8 + ids + 2;
            assert_eq!(
                &file[made_from - 2 - ids..made_from],
                [id(4), vec![0, 1]].concat()
            );
            assert_eq!(heif(&set(&file, made_from, &id(2))), cannot);
            // A reference that says it has no target, or two: its box
            // does not end where its targets end.
            assert_eq!(heif(&set(&file, made_from - 2, &[0, 0])), unknown);
            assert_eq!(heif(&set(&file, made_from - 2, &[0, 2])), unknown);
            let short = set(
                &file,
                iref + 4 + each + 3,
                &[u8::try_from(each).unwrap() + 1],
            );
            assert!(heif(&short).is_err());
            // A list of properties that does not end where its box ends.
            assert_eq!(heif(&set(&file, ipma + 8 + ids, &[0])), unknown);
            // The same for the check on the output: a reference from or
            // to an item that is not in the list.
            let clean = shaped(shape, false);
            assert!(heif_clean(&clean));
            let (_, iref, _) = find(&clean, &[b"meta", b"iref"]);
            assert!(!heif_clean(&set(&clean, iref + 4 + 8, &id(2))));
            assert!(!heif_clean(&set(&clean, iref + 4 + 8 + ids + 2, &id(2))));
        }
        // Versions of the references that are not known.
        let file = shaped(WITH_IDAT, true);
        let (_, iref, _) = find(&file, &[b"meta", b"iref"]);
        assert_eq!(heif(&set(&file, iref, &[2])), unknown);
        // Property numbers of 2 bytes (the flag), and two items with
        // properties: the second one is read at its place.
        let last = shaped(
            Shape {
                data_first: true,
                ..PLAIN
            },
            true,
        );
        let properties = |flag: u8, entries: &[u8]| {
            bx(
                b"iprp",
                &bx(
                    b"ipma",
                    &[&[0, 0, 0, flag, 0, 0, 0, 2][..], entries].concat(),
                ),
            )
        };
        let (iprp_at, _, iprp_end) = find(&last, &[b"meta", b"iprp"]);
        let with = |iprp: &[u8]| {
            let mut out = [&last[..iprp_at], &last[iprp_end..]].concat();
            let (meta_at, ..) = find(&out, &[b"meta"]);
            let size = u32::from_be_bytes(out[meta_at..meta_at + 4].try_into().unwrap());
            let size = size - u32::try_from(iprp_end - iprp_at).unwrap();
            out[meta_at..meta_at + 4].copy_from_slice(&size.to_be_bytes());
            // The index is the last box of "meta": the new box goes
            // after it, and the places in "mdat" (first) stay.
            grown(&out, &[b"meta"], iprp)
        };
        assert!(heif(&with(&properties(0, &[0, 1, 2, 1, 2, 0, 1, 0]))).is_ok());
        assert_eq!(
            heif(&with(&properties(0, &[0, 1, 2, 1, 2, 0, 2, 0]))),
            cannot
        );
        assert!(heif(&with(&properties(1, &[0, 1, 1, 0, 2, 0, 1, 1, 0, 3]))).is_ok());
        assert_eq!(
            heif(&with(&properties(1, &[0, 1, 1, 0, 2, 0, 3, 1, 0, 3]))),
            cannot
        );
        // A group of items: of kept items, with a metadata item, and one
        // that does not end where its box ends.
        let group = |ids: &[u8], count: u8| {
            bx(
                b"grpl",
                &bx(
                    b"altr",
                    &[&[0, 0, 0, 0, 0, 0, 0, 7, 0, 0, 0, count][..], ids].concat(),
                ),
            )
        };
        let out = heif(&grown(
            &last,
            &[b"meta"],
            &group(&[0, 0, 0, 1, 0, 0, 0, 1], 2),
        ))
        .unwrap();
        assert!(heif_clean(&out) && has(&out, b"altr"));
        assert_eq!(
            heif(&grown(
                &last,
                &[b"meta"],
                &group(&[0, 0, 0, 1, 0, 0, 0, 3], 2)
            )),
            cannot
        );
        assert_eq!(
            heif(&grown(
                &last,
                &[b"meta"],
                &group(&[0, 0, 0, 1, 0, 0, 0, 1], 1)
            )),
            unknown
        );
    }

    // req: ATT-07
    #[test]
    fn heif_reads_box_sizes_by_the_rule_and_leaves_no_header() {
        let file = shaped(PLAIN, true);
        let clean = shaped(PLAIN, false);
        // "mdat" that says "to the end of the file" stays so.
        let (mdat, ..) = find(&file, &[b"mdat"]);
        let (clean_mdat, ..) = find(&clean, &[b"mdat"]);
        assert_eq!(
            heif(&set(&file, mdat, &[0; 4])),
            Ok(set(&clean, clean_mdat, &[0; 4]))
        );
        assert!(heif_clean(&set(&clean, clean_mdat, &[0; 4])));
        // A box in "meta" cannot say that.
        let (hdlr, ..) = find(&file, &[b"meta", b"hdlr"]);
        assert_eq!(heif(&set(&file, hdlr, &[0; 4])), Err(Refusal::Cut));
        // A box that says it is shorter than its own header, and one that
        // says it is longer than the file.
        let short = [&file[..], &[0, 0, 0, 4, 0, 0, 0, 8, b'f', b'r', b'e', b'e']].concat();
        assert_eq!(heif(&short), Err(Refusal::Cut));
        assert_eq!(
            heif(&[&file[..], &[0, 0, 0, 9], b"free"].concat()),
            Err(Refusal::Cut)
        );
        assert!(heif(&[&file[..], &[0, 0, 0, 8], b"free"].concat()).is_ok());
        // A 64-bit size smaller than its header of 16 bytes.
        let tiny = [
            &[0, 0, 0, 1][..],
            b"free",
            &[0, 0, 0, 0, 0, 0, 0, 15],
            &[0; 7],
        ]
        .concat();
        assert_eq!(heif(&[&file[..], &tiny].concat()), Err(Refusal::Cut));
        // "meta" with no room for its version.
        let ftyp = &file[..find(&file, &[b"ftyp"]).2];
        assert_eq!(
            heif(&[ftyp, &bx(b"meta", &[0, 0])].concat()),
            Err(Refusal::Cut)
        );
        // "meta" with nothing in it, and no data: nothing to drop.
        let empty = [ftyp, &bx(b"meta", &[0; 4])].concat();
        assert_eq!(heif(&empty).as_ref(), Ok(&empty));
        assert!(heif_clean(&empty));
        // An EXIF or XMP header in the bytes of the picture.
        let at = file.len() - PICTURE.len();
        for header in LEFT_OVER {
            let planted = set(&file, at, header);
            assert_eq!(heif(&planted), Err(Refusal::CannotRemove));
            assert!(!heif_clean(&set(
                &clean,
                clean.len() - PICTURE.len(),
                header
            )));
        }
        // Every cut and every one-byte change: never a panic; what passes
        // is clean, and a second pass takes it and does not change it.
        let file = shaped(WITH_IDAT, true);
        for n in 0..file.len() {
            if let Ok(out) = heif(&file[..n]) {
                assert!(heif_clean(&out), "cut {n}");
            }
        }
        for at in 0..file.len() {
            for value in [0x00, 0x01, 0x02, 0x03, 0x7F, 0xFF] {
                let changed = set(&file, at, &[value]);
                if let Ok(out) = heif(&changed) {
                    assert!(heif_clean(&out), "{at} {value}");
                    assert_eq!(heif(&out).as_ref(), Ok(&out), "{at} {value}");
                }
            }
        }
    }

    #[test]
    fn numbers_are_read_and_written_big_endian() {
        assert_eq!(number(&[1, 2, 3], 1, 2), Some(0x0203));
        assert_eq!(number(&[1, 2, 3], 1, 0), Some(0));
        assert_eq!(number(&[1, 2, 3], 2, 2), None);
        assert_eq!(number(&[0xFF; 8], 0, 8), Some(u64::MAX));
        let mut field = [9_u8; 4];
        assert_eq!(put_number(&mut field, 1, 2, 0x0A0B), Some(()));
        assert_eq!(field, [9, 0x0A, 0x0B, 9]);
        assert_eq!(put_number(&mut field, 1, 2, 0x1_0000), None);
        assert_eq!(put_number(&mut field, 1, 0, 0), Some(()));
        assert_eq!(put_number(&mut field, 1, 0, 1), None);
        assert_eq!(put_number(&mut field, 3, 2, 1), None);
    }
}
