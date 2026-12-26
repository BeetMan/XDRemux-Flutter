//! Minimal binary plist writer + reader for the style-metadata payload
//! (R3c) and the MakerNote tag-84 SmartStyle dictionary (plan 0.5.0-D).
//!
//! Supports exactly the object kinds the style metadata needs:
//! bool / int (u64) / real (f64) / data / ASCII string / dict / array.
//! The reader is strict: it validates the trailer, the offset table and
//! every object's bounds, and rejects reference cycles — a dictionary it
//! cannot fully parse is an error, never a partial result.

#[derive(Clone)]
enum Obj {
    Bool(bool),
    Int(u64),
    Real(f64),
    Data(Vec<u8>),
    Str(String),
    Dict(Vec<(usize, usize)>), // (key ref, value ref)
    Array(Vec<usize>),
}

pub struct BplistWriter {
    objects: Vec<Obj>,
}

/// Validate the binary plist shape used by Apple Styles and locate its
/// `styleData` payload. The metadata contains several dictionaries and one
/// large Data object; requiring exactly 51,840 bytes catches truncated or
/// incorrectly grafted Styles outputs without depending on Apple's private
/// frameworks.
pub fn contains_data_object(payload: &[u8], expected_len: usize) -> bool {
    if payload.len() < 40 || &payload[..8] != b"bplist00" {
        return false;
    }
    let trailer = payload.len() - 32;
    let offset_size = payload[trailer + 6] as usize;
    let object_ref_size = payload[trailer + 7] as usize;
    let object_count = read_u64_be(&payload[trailer + 8..trailer + 16]);
    let offset_table = read_u64_be(&payload[trailer + 24..trailer + 32]) as usize;
    if offset_size == 0
        || offset_size > 8
        || object_ref_size == 0
        || object_ref_size > 8
        || object_count == 0
        || object_count > usize::MAX as u64
        || offset_table >= trailer
    {
        return false;
    }
    let object_count = object_count as usize;
    let table_len = match object_count.checked_mul(offset_size) {
        Some(v) => v,
        None => return false,
    };
    if offset_table.checked_add(table_len).unwrap_or(usize::MAX) > trailer {
        return false;
    }

    for index in 0..object_count {
        let at = offset_table + index * offset_size;
        let object_offset = read_sized_be(&payload[at..at + offset_size]);
        if object_offset >= offset_table || object_offset >= trailer {
            continue;
        }
        let marker = payload[object_offset];
        if marker >> 4 != 0x4 {
            continue;
        }
        let (length, header_len) = match plist_length(payload, object_offset) {
            Some(v) => v,
            None => continue,
        };
        if length == expected_len
            && object_offset
                .checked_add(header_len)
                .and_then(|start| start.checked_add(length))
                .map(|end| end <= offset_table)
                .unwrap_or(false)
        {
            return true;
        }
    }
    false
}

fn read_sized_be(bytes: &[u8]) -> usize {
    bytes.iter().fold(0usize, |value, byte| {
        value.saturating_mul(256).saturating_add(*byte as usize)
    })
}

/// A parsed binary-plist value (reader output; see [`read_dict`]).
#[derive(Debug, Clone, PartialEq)]
pub enum PlistValue {
    Bool(bool),
    /// Stored unsigned magnitude, exactly as encoded (1/2/4/8 bytes).
    Int(u64),
    Real(f64),
    Str(String),
    Data(Vec<u8>),
    Array(Vec<PlistValue>),
    Dict(Vec<(String, PlistValue)>),
}

impl PlistValue {
    /// Numeric value for comparison purposes: ints and reals unify, every
    /// other type is `None`. Tag-84 user adjustments arrive as reals where
    /// the zero-edit template holds ints, so strict validation must accept
    /// both.
    pub fn as_number(&self) -> Option<f64> {
        match self {
            PlistValue::Int(v) => Some(*v as f64),
            PlistValue::Real(v) => Some(*v),
            _ => None,
        }
    }

    pub fn is_number(&self) -> bool {
        self.as_number().is_some()
    }
}

/// Parse a binary plist whose top object is a dictionary with string keys.
/// Returns entries in stored order. Distinct failure modes (bad trailer,
/// out-of-bounds object, cycle, non-string key) all surface as `Err` with a
/// stage-tagged message — callers merging MakerNote state treat any `Err`
/// as "do not touch this dictionary".
pub fn read_dict(payload: &[u8]) -> Result<Vec<(String, PlistValue)>, String> {
    let reader = BplistReader::new(payload)?;
    let top = reader.read_object(reader.top_index, &mut Vec::new())?;
    match top {
        PlistValue::Dict(entries) => Ok(entries),
        _ => Err("bplist top object is not a dictionary".into()),
    }
}

/// Only for our freshly generated metadata. Its scalar reals occupy separate
/// eight-byte objects. Updating them leaves the fitted curve and light maps intact.
pub(crate) fn set_generated_semantics(
    plist: &mut [u8],
    flags: &crate::styles_native::SemanticFlags,
) -> Result<(), String> {
    let reader = BplistReader::new(plist)?;
    let group = reader.dict_field(reader.top_index, "7")?;
    let location = |key| -> Result<usize, String> {
        let pos = reader.offsets[reader.dict_field(group, key)?];
        if reader.bytes_at(pos, 9)?[0] != 0x23 {
            return Err(format!("generated style field {key} is not an f64"));
        }
        Ok(pos + 1)
    };
    let fields = [
        (location("PeopleRatio")?, flags.people_ratio),
        (location("SkinRatio")?, flags.skin_ratio),
        (
            location("PersonMasksValidHint")?,
            flags.person_masks_valid_hint,
        ),
    ];
    for (at, value) in fields {
        plist[at..at + 8].copy_from_slice(&value.to_be_bytes());
    }
    Ok(())
}

struct BplistReader<'a> {
    payload: &'a [u8],
    offsets: Vec<usize>,
    ref_size: usize,
    top_index: usize,
}

impl<'a> BplistReader<'a> {
    fn new(payload: &'a [u8]) -> Result<Self, String> {
        if payload.len() < 40 || &payload[..8] != b"bplist00" {
            return Err("bplist: missing bplist00 header".into());
        }
        let trailer = payload.len() - 32;
        // The 6 trailer prefix bytes are unused and Apple fills them with
        // non-zero junk in practice (the golden tag-84 template does), so
        // they are deliberately not validated here.
        let offset_size = payload[trailer + 6] as usize;
        let ref_size = payload[trailer + 7] as usize;
        let count = read_u64_be(&payload[trailer + 8..trailer + 16]);
        let top = read_u64_be(&payload[trailer + 16..trailer + 24]);
        let table = read_u64_be(&payload[trailer + 24..trailer + 32]);
        if !(1..=8).contains(&offset_size) || !(1..=8).contains(&ref_size) {
            return Err("bplist: offset/ref sizes out of range".into());
        }
        let count = usize::try_from(count).map_err(|_| "bplist: object count overflow")?;
        let top_index = usize::try_from(top).map_err(|_| "bplist: top index overflow")?;
        let table_start = usize::try_from(table).map_err(|_| "bplist: offset table overflow")?;
        if count == 0 || top_index >= count {
            return Err("bplist: top object index out of range".into());
        }
        let table_end = table_start
            .checked_add(
                count
                    .checked_mul(offset_size)
                    .ok_or("bplist: table size overflow")?,
            )
            .ok_or("bplist: table size overflow")?;
        if table_end != trailer {
            return Err("bplist: offset table does not end at the trailer".into());
        }
        let mut offsets = Vec::with_capacity(count);
        for i in 0..count {
            let at = table_start + i * offset_size;
            let offset = read_sized_be(&payload[at..at + offset_size]);
            if offset < 8 || offset >= table_start {
                return Err(format!("bplist: object {i} offset {offset} out of range"));
            }
            offsets.push(offset);
        }
        Ok(Self {
            payload,
            offsets,
            ref_size,
            top_index,
        })
    }

    fn bytes_at(&self, start: usize, len: usize) -> Result<&'a [u8], String> {
        self.payload
            .get(start..start.checked_add(len).ok_or("bplist: length overflow")?)
            .ok_or_else(|| "bplist: object extends past the payload".to_string())
    }

    /// `(length, content_start)` for a length-prefixed object body.
    fn body(&self, marker: u8, at: usize) -> Result<(usize, usize), String> {
        let inline = (marker & 0x0f) as usize;
        if inline < 15 {
            return Ok((inline, at + 1));
        }
        let int_marker = *self.payload.get(at + 1).ok_or("bplist: truncated length")?;
        if int_marker >> 4 != 0x1 || (int_marker & 0x0f) > 3 {
            return Err("bplist: malformed length".into());
        }
        let byte_count = 1usize << (int_marker & 0x0f);
        let raw = self.bytes_at(at + 2, byte_count)?;
        let length =
            usize::try_from(read_u64_be_padded(raw)).map_err(|_| "bplist: length overflow")?;
        Ok((length, at + 2 + byte_count))
    }

    fn read_refs(&self, start: usize, count: usize) -> Result<Vec<usize>, String> {
        let mut refs = Vec::with_capacity(count);
        for i in 0..count {
            let raw = self.bytes_at(start + i * self.ref_size, self.ref_size)?;
            let value = read_sized_be(raw);
            if value >= self.offsets.len() {
                return Err(format!("bplist: object reference {value} out of range"));
            }
            refs.push(value);
        }
        Ok(refs)
    }

    fn dict_field(&self, index: usize, key: &str) -> Result<usize, String> {
        let at = self.offsets[index];
        let marker = self.payload[at];
        if marker >> 4 != 0xd {
            return Err(format!("expected dictionary for {key}"));
        }
        let (count, start) = self.body(marker, at)?;
        let keys = self.read_refs(start, count)?;
        for (n, k) in keys.into_iter().enumerate() {
            if matches!(self.read_object(k, &mut Vec::new())?, PlistValue::Str(s) if s == key) {
                return Ok(self.read_refs(start + (count + n) * self.ref_size, 1)?[0]);
            }
        }
        Err(format!("missing plist field {key}"))
    }

    fn read_object(&self, index: usize, stack: &mut Vec<usize>) -> Result<PlistValue, String> {
        if stack.contains(&index) {
            return Err("bplist: object reference cycle".into());
        }
        if stack.len() >= 64 {
            return Err("bplist: object nesting too deep".into());
        }
        let at = self.offsets[index];
        let marker = self.payload[at];
        let kind = marker >> 4;
        stack.push(index);
        let result = (|| {
            match kind {
                0x0 => match marker {
                    0x00 => Ok(PlistValue::Bool(false)),
                    0x09 => Ok(PlistValue::Bool(true)),
                    0x08 => Ok(PlistValue::Bool(false)),
                    _ => Err(format!("bplist: unsupported simple marker 0x{marker:02x}")),
                },
                0x1 => {
                    let byte_count = 1usize
                        .checked_shl((marker & 0x0f) as u32)
                        .ok_or("bplist: int size overflow")?;
                    if !(1..=8).contains(&byte_count) {
                        return Err("bplist: int longer than 8 bytes".into());
                    }
                    let raw = self.bytes_at(at + 1, byte_count)?;
                    let mut value: u64 = 0;
                    for &b in raw {
                        value = (value << 8) | u64::from(b);
                    }
                    Ok(PlistValue::Int(value))
                }
                0x2 => {
                    let byte_count = 1usize
                        .checked_shl((marker & 0x0f) as u32)
                        .ok_or("bplist: real size overflow")?;
                    // Native tag-84 user adjustments are 4-byte reals
                    // (marker 0x22); our writer emits 8-byte (0x23). Both
                    // widen losslessly to f64.
                    match byte_count {
                        4 => {
                            let raw = self.bytes_at(at + 1, 4)?;
                            Ok(PlistValue::Real(f64::from(f32::from_be_bytes(
                                raw.try_into().unwrap(),
                            ))))
                        }
                        8 => {
                            let raw = self.bytes_at(at + 1, 8)?;
                            Ok(PlistValue::Real(f64::from_be_bytes(
                                raw.try_into().unwrap(),
                            )))
                        }
                        _ => Err("bplist: unsupported real size".into()),
                    }
                }
                0x4 => {
                    let (len, start) = self.body(marker, at)?;
                    Ok(PlistValue::Data(self.bytes_at(start, len)?.to_vec()))
                }
                0x5 => {
                    let (len, start) = self.body(marker, at)?;
                    let raw = self.bytes_at(start, len)?;
                    let text = std::str::from_utf8(raw)
                        .map_err(|_| "bplist: non-UTF8 ASCII string".to_string())?;
                    Ok(PlistValue::Str(text.to_string()))
                }
                0x6 => {
                    let (len, start) = self.body(marker, at)?;
                    let raw = self.bytes_at(start, len * 2)?;
                    let units: Vec<u16> = raw
                        .chunks_exact(2)
                        .map(|c| u16::from_be_bytes([c[0], c[1]]))
                        .collect();
                    let text = String::from_utf16(&units)
                        .map_err(|_| "bplist: invalid UTF-16 string".to_string())?;
                    Ok(PlistValue::Str(text))
                }
                0x8 => Err("bplist: UID objects are not supported".into()),
                0xa => {
                    let (len, start) = self.body(marker, at)?;
                    let refs = self.read_refs(start, len)?;
                    let mut items = Vec::with_capacity(len);
                    for r in refs {
                        items.push(self.read_object(r, stack)?);
                    }
                    Ok(PlistValue::Array(items))
                }
                0xd => {
                    let (len, start) = self.body(marker, at)?;
                    let key_refs = self.read_refs(start, len)?;
                    let value_refs = self.read_refs(start + len * self.ref_size, len)?;
                    let mut entries = Vec::with_capacity(len);
                    for (k, v) in key_refs.into_iter().zip(value_refs) {
                        let key = match self.read_object(k, stack)? {
                            PlistValue::Str(s) => s,
                            _ => return Err("bplist: dictionary key is not a string".into()),
                        };
                        let value = self.read_object(v, stack)?;
                        entries.push((key, value));
                    }
                    Ok(PlistValue::Dict(entries))
                }
                _ => Err(format!("bplist: unsupported object marker 0x{marker:02x}")),
            }
        })();
        stack.pop();
        result
    }
}

fn read_u64_be_padded(bytes: &[u8]) -> u64 {
    bytes.iter().fold(0u64, |v, &b| (v << 8) | u64::from(b))
}

fn read_u64_be(bytes: &[u8]) -> u64 {
    bytes.iter().fold(0u64, |value, byte| {
        value.saturating_mul(256).saturating_add(*byte as u64)
    })
}

fn plist_length(payload: &[u8], object_offset: usize) -> Option<(usize, usize)> {
    let marker = payload[object_offset];
    let inline = (marker & 0x0f) as usize;
    if inline < 15 {
        return Some((inline, 1));
    }
    let int_marker = *payload.get(object_offset + 1)?;
    if int_marker >> 4 != 0x1 {
        return None;
    }
    let byte_count = 1usize.checked_shl((int_marker & 0x0f) as u32)?;
    let start = object_offset.checked_add(2)?;
    let end = start.checked_add(byte_count)?;
    if end > payload.len() {
        return None;
    }
    Some((read_sized_be(&payload[start..end]), 2 + byte_count))
}

impl BplistWriter {
    pub fn new() -> Self {
        Self {
            objects: Vec::new(),
        }
    }
    pub fn add_bool(&mut self, v: bool) -> usize {
        self.objects.push(Obj::Bool(v));
        self.objects.len() - 1
    }
    pub fn add_int(&mut self, v: u64) -> usize {
        self.objects.push(Obj::Int(v));
        self.objects.len() - 1
    }
    pub fn add_i64(&mut self, v: i64) -> usize {
        self.objects.push(Obj::Int(v as u64));
        self.objects.len() - 1
    }
    pub fn add_json_value(&mut self, val: &serde_json::Value) -> Result<usize, String> {
        match val {
            serde_json::Value::Null => Err("bplist cannot encode null".into()),
            serde_json::Value::Bool(b) => Ok(self.add_bool(*b)),
            serde_json::Value::Number(n) => {
                if let Some(u) = n.as_u64() {
                    Ok(self.add_int(u))
                } else if let Some(i) = n.as_i64() {
                    Ok(self.add_i64(i))
                } else if let Some(f) = n.as_f64() {
                    if !f.is_finite() {
                        return Err("bplist cannot encode non-finite float".into());
                    }
                    Ok(self.add_real(f))
                } else {
                    Err("unsupported json number for bplist".into())
                }
            }
            serde_json::Value::String(s) => Ok(self.add_str(s)),
            serde_json::Value::Array(arr) => {
                let mut ids = Vec::with_capacity(arr.len());
                for item in arr {
                    ids.push(self.add_json_value(item)?);
                }
                Ok(self.add_array(&ids))
            }
            serde_json::Value::Object(map) => {
                let mut keys: Vec<&String> = map.keys().collect();
                keys.sort();
                let mut entries = Vec::with_capacity(keys.len());
                for k in keys {
                    let kid = self.add_str(k);
                    let vid = self.add_json_value(&map[k])?;
                    entries.push((kid, vid));
                }
                Ok(self.add_dict(&entries))
            }
        }
    }
    pub fn add_real(&mut self, v: f64) -> usize {
        self.objects.push(Obj::Real(v));
        self.objects.len() - 1
    }
    pub fn add_data(&mut self, v: &[u8]) -> usize {
        self.objects.push(Obj::Data(v.to_vec()));
        self.objects.len() - 1
    }
    pub fn add_str(&mut self, v: &str) -> usize {
        self.objects.push(Obj::Str(v.to_string()));
        self.objects.len() - 1
    }
    pub fn add_dict(&mut self, entries: &[(usize, usize)]) -> usize {
        self.objects.push(Obj::Dict(entries.to_vec()));
        self.objects.len() - 1
    }
    pub fn add_array(&mut self, items: &[usize]) -> usize {
        self.objects.push(Obj::Array(items.to_vec()));
        self.objects.len() - 1
    }

    /// Write a parsed [`PlistValue`] back (used to re-serialize a merged
    /// tag-84 dictionary without disturbing untouched entries).
    pub fn add_value(&mut self, value: &PlistValue) -> usize {
        match value {
            PlistValue::Bool(v) => self.add_bool(*v),
            PlistValue::Int(v) => self.add_int(*v),
            PlistValue::Real(v) => self.add_real(*v),
            PlistValue::Str(s) => self.add_str(s),
            PlistValue::Data(bytes) => self.add_data(bytes),
            PlistValue::Array(items) => {
                let refs: Vec<usize> = items.iter().map(|v| self.add_value(v)).collect();
                self.add_array(&refs)
            }
            PlistValue::Dict(entries) => {
                let refs: Vec<(usize, usize)> = entries
                    .iter()
                    .map(|(k, v)| {
                        let key_ref = self.add_str(k);
                        let value_ref = self.add_value(v);
                        (key_ref, value_ref)
                    })
                    .collect();
                self.add_dict(&refs)
            }
        }
    }

    pub fn finish(&self, top: usize) -> Vec<u8> {
        // Object references must be addressable: 1 byte covers 255 objects,
        // but the stats-override path can exceed that, so widen dynamically.
        let object_ref_size = if self.objects.len() <= 0xff { 1 } else { 2 };
        let mut out = b"bplist00".to_vec();
        let mut offsets: Vec<u64> = Vec::with_capacity(self.objects.len());
        for obj in &self.objects {
            offsets.push(out.len() as u64);
            write_obj(&mut out, obj, object_ref_size);
        }
        let offset_table_offset = out.len() as u64;
        let max_offset = offset_table_offset + 8; // safe upper bound
        let offset_int_size = if max_offset <= 0xff {
            1u8
        } else if max_offset <= 0xffff {
            2
        } else {
            4
        };
        for off in &offsets {
            match offset_int_size {
                1 => out.push(*off as u8),
                2 => out.extend_from_slice(&(*off as u16).to_be_bytes()),
                _ => out.extend_from_slice(&(*off as u32).to_be_bytes()),
            }
        }
        // Trailer: 6 pad + offsetIntSize + objectRefSize + numObjects +
        // topObject + offsetTableOffset.
        out.extend_from_slice(&[0; 6]);
        out.push(offset_int_size);
        out.push(object_ref_size);
        out.extend_from_slice(&(self.objects.len() as u64).to_be_bytes());
        out.extend_from_slice(&(top as u64).to_be_bytes());
        out.extend_from_slice(&offset_table_offset.to_be_bytes());
        out
    }
}

fn write_len_prefixed(out: &mut Vec<u8>, marker_base: u8, len: usize) {
    if len < 15 {
        out.push(marker_base | len as u8);
    } else {
        out.push(marker_base | 0x0f);
        // length as an int object (inline, not registered)
        if len <= 0xff {
            out.push(0x10);
            out.push(len as u8);
        } else if len <= 0xffff {
            out.push(0x11);
            out.extend_from_slice(&(len as u16).to_be_bytes());
        } else {
            out.push(0x12);
            out.extend_from_slice(&(len as u32).to_be_bytes());
        }
    }
}

fn write_obj(out: &mut Vec<u8>, obj: &Obj, ref_size: u8) {
    match obj {
        Obj::Bool(false) => out.push(0x08),
        Obj::Bool(true) => out.push(0x09),
        Obj::Int(v) => {
            let bytes = if *v <= 0xff {
                1
            } else if *v <= 0xffff {
                2
            } else if *v <= 0xffff_ffff {
                4
            } else {
                8
            };
            let marker = 0x10
                | match bytes {
                    1 => 0,
                    2 => 1,
                    4 => 2,
                    _ => 3,
                };
            out.push(marker);
            out.extend_from_slice(&v.to_be_bytes()[8 - bytes..]);
        }
        Obj::Real(v) => {
            out.push(0x23);
            out.extend_from_slice(&v.to_be_bytes());
        }
        Obj::Data(v) => {
            write_len_prefixed(out, 0x40, v.len());
            out.extend_from_slice(v);
        }
        Obj::Str(s) => {
            if s.is_ascii() {
                write_len_prefixed(out, 0x50, s.len());
                out.extend_from_slice(s.as_bytes());
            } else {
                let utf16: Vec<u16> = s.encode_utf16().collect();
                write_len_prefixed(out, 0x60, utf16.len());
                for unit in utf16 {
                    out.extend_from_slice(&unit.to_be_bytes());
                }
            }
        }
        Obj::Dict(entries) => {
            write_len_prefixed(out, 0xd0, entries.len());
            for (k, _) in entries {
                push_ref(out, *k, ref_size);
            }
            for (_, v) in entries {
                push_ref(out, *v, ref_size);
            }
        }
        Obj::Array(items) => {
            write_len_prefixed(out, 0xa0, items.len());
            for v in items {
                push_ref(out, *v, ref_size);
            }
        }
    }
}

fn push_ref(out: &mut Vec<u8>, index: usize, ref_size: u8) {
    match ref_size {
        1 => out.push(index as u8),
        _ => out.extend_from_slice(&(index as u16).to_be_bytes()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dict_round_trips_through_writer_and_reader() {
        let mut w = BplistWriter::new();
        let entries: Vec<(String, PlistValue)> = vec![
            ("0".into(), PlistValue::Int(1)),
            ("1".into(), PlistValue::Real(0.830901287553649)),
            ("2".into(), PlistValue::Real(-0.6808510422706604)),
            ("4".into(), PlistValue::Int(4)),
            ("5".into(), PlistValue::Bool(true)),
            ("6".into(), PlistValue::Str("keep".into())),
            ("7".into(), PlistValue::Data(vec![1, 2, 3])),
            (
                "8".into(),
                PlistValue::Array(vec![PlistValue::Int(9), PlistValue::Real(1.5)]),
            ),
            (
                "9".into(),
                PlistValue::Dict(vec![("inner".into(), PlistValue::Int(3))]),
            ),
        ];
        let refs: Vec<(usize, usize)> = entries
            .iter()
            .map(|(k, v)| {
                let kr = w.add_str(k);
                let vr = w.add_value(v);
                (kr, vr)
            })
            .collect();
        let top = w.add_dict(&refs);
        let bytes = w.finish(top);
        assert_eq!(read_dict(&bytes).unwrap(), entries);
    }

    #[test]
    fn reader_rejects_truncated_and_corrupt_payloads() {
        let mut w = BplistWriter::new();
        let k = w.add_str("0");
        let v = w.add_int(1);
        let top = w.add_dict(&[(k, v)]);
        let bytes = w.finish(top);
        for n in 0..bytes.len() {
            assert!(
                read_dict(&bytes[..n]).is_err(),
                "prefix of {n} bytes must not parse"
            );
        }
        let mut corrupt = bytes.clone();
        let trailer = corrupt.len() - 32;
        corrupt[trailer + 6] = 9; // offset size out of range
        assert!(read_dict(&corrupt).is_err());
        let mut corrupt = bytes.clone();
        corrupt[8] ^= 0xff; // first object marker
        assert!(read_dict(&corrupt).is_err());
    }

    /// A native edited tag-84 (IMG_3716, keys 0-7 with real user values)
    /// must decode with types intact — merges preserve these reals instead
    /// of resetting them to the zero-edit template (plan 0.5.0-D1.2).
    #[test]
    fn native_edited_tag84_decodes_with_user_reals() {
        let hex = "62706c6973743030d80102030405060708090a0b0c0d0e0b0f513751335134513051355131513651321000223ef5555510041001100122bf37603a22bf2e4c4108191b1d1f21232527292b303234363b0000000000000101000000000000001000000000000000000000000000000040";
        let bytes: Vec<u8> = (0..hex.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap())
            .collect();
        let entries = read_dict(&bytes).unwrap();
        let by_key: std::collections::BTreeMap<&str, &PlistValue> =
            entries.iter().map(|(k, v)| (k.as_str(), v)).collect();
        assert_eq!(by_key["0"], &PlistValue::Int(1));
        assert_eq!(by_key["4"], &PlistValue::Int(4));
        assert_eq!(by_key["5"], &PlistValue::Int(1));
        assert_eq!(by_key["6"], &PlistValue::Int(4));
        assert_eq!(by_key["7"], &PlistValue::Int(0));
        for key in ["1", "2", "3"] {
            let value = by_key[key].as_number().expect("user adjustment is numeric");
            assert!(value.is_finite(), "key {key}");
        }
        assert_eq!(entries.len(), 8);
    }
}
