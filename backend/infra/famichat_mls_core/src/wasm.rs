//! The browser binding: the JSON host interface (`host`) as a JavaScript
//! class. It holds no rule; each method passes JSON through.
//!
//! The page gives the time (`now`, seconds since the Unix epoch). The random
//! bytes come from `crypto.getRandomValues`. The page saves `save()` after
//! each step, before it carries out the outputs.

use wasm_bindgen::prelude::*;

use crate::host::{Client, HostError};
use crate::store::DeviceProvider;

/// One device in the page.
#[wasm_bindgen]
pub struct Core(Client<DeviceProvider>);

fn js(error: HostError) -> JsError {
    JsError::new(&format!("{error:?}"))
}

/// Seconds as JavaScript gives them, as a whole number.
fn seconds(now: f64) -> u64 {
    if now.is_finite() && now > 0.0 {
        #[expect(
            clippy::cast_possible_truncation,
            clippy::cast_sign_loss,
            reason = "whole seconds; the value is finite and positive"
        )]
        let whole = now as u64;
        whole
    } else {
        0
    }
}

#[wasm_bindgen]
impl Core {
    /// A new device of the person `user_id`, with a new signature key.
    #[wasm_bindgen(constructor)]
    pub fn new(device_id: &str, user_id: &str) -> Result<Core, JsError> {
        Client::new(DeviceProvider::default(), device_id, user_id)
            .map(Core)
            .map_err(js)
    }

    /// The device that `save` wrote.
    pub fn load(saved: &str) -> Result<Core, JsError> {
        Client::load(saved).map(Core).map_err(js)
    }

    /// Everything the device keeps, as JSON.
    pub fn save(&self) -> String {
        self.0.save()
    }

    /// A KeyPackage, base64, for `POST /me/key_packages`.
    #[wasm_bindgen(js_name = keyPackage)]
    pub fn key_package(&self, now: f64, last_resort: bool) -> Result<String, JsError> {
        self.0.key_package(seconds(now), last_resort).map_err(js)
    }

    /// The public identity displayed on this device.
    pub fn identity(&self) -> String {
        self.0.identity()
    }

    /// Approve a request read from another device.
    pub fn approve(&self, request: &str) -> Result<String, JsError> {
        self.0.approve(request).map_err(js)
    }

    /// Check a signature against a locally trusted identity.
    pub fn verifies(&self, signer: &str, request: &str, proof: &str) -> bool {
        self.0.verifies(signer, request, proof)
    }

    /// Actual group members and pending additions.
    pub fn recipients(&self, conversation_id: &str) -> Result<String, JsError> {
        self.0.recipients(conversation_id).map_err(js)
    }

    /// One step: an event (JSON) in, the outputs (a JSON array) out.
    pub fn step(
        &mut self,
        conversation_id: &str,
        now: f64,
        event: &str,
    ) -> Result<String, JsError> {
        self.0
            .step(conversation_id, seconds(now), event)
            .map_err(js)
    }
}

// Files (ATT-01, ATT-03): seal a file before upload, open a blob after
// download. Kept apart from `Core`: a file needs no device state.

/// One sealed file (`seal::Sealed`): `key`, `sha256` and `size` go in the
/// message, `blob` goes to the server.
#[wasm_bindgen]
pub struct SealedFile(crate::seal::Sealed);

#[wasm_bindgen]
impl SealedFile {
    /// The key of this file only.
    #[wasm_bindgen(getter)]
    pub fn key(&self) -> Vec<u8> {
        self.0.key.to_vec()
    }

    /// The SHA-256 of the blob.
    #[wasm_bindgen(getter)]
    pub fn sha256(&self) -> Vec<u8> {
        self.0.sha256.to_vec()
    }

    /// The size of the file, in bytes.
    #[wasm_bindgen(getter)]
    pub fn size(&self) -> f64 {
        #[expect(clippy::cast_precision_loss, reason = "a file is far below 2^53 bytes")]
        let size = self.0.size as f64;
        size
    }

    /// The bytes for the server, in segments of `SEGMENT + TAG` bytes (the
    /// last can be shorter).
    #[wasm_bindgen(getter)]
    pub fn blob(&self) -> Vec<u8> {
        self.0.blob.clone()
    }
}

/// Seals a file with a new random key.
#[wasm_bindgen(js_name = sealFile)]
pub fn seal_file(file: &[u8]) -> Result<SealedFile, JsError> {
    crate::seal::seal(file)
        .map(SealedFile)
        .ok_or_else(|| JsError::new("seal"))
}

/// The file in a downloaded blob, or an error when the blob is not the one
/// the message names.
#[wasm_bindgen(js_name = openFile)]
pub fn open_file(key: &[u8], sha256: &[u8], size: f64, blob: &[u8]) -> Result<Vec<u8>, JsError> {
    let key: &[u8; 32] = key.try_into().map_err(|_| JsError::new("key"))?;
    let sha256: &[u8; 32] = sha256.try_into().map_err(|_| JsError::new("sha256"))?;
    crate::seal::open(key, sha256, whole(size)?, blob).ok_or_else(|| JsError::new("open"))
}

/// Opens a blob segment by segment as it downloads (`seal::Opener`, video
/// loop V3). `push` gives the file bytes of the next segment or throws;
/// `finish` throws unless every segment came and the whole blob has the
/// message's SHA-256.
#[wasm_bindgen]
pub struct FileOpener(Option<crate::seal::Opener>);

#[wasm_bindgen]
impl FileOpener {
    #[wasm_bindgen(constructor)]
    pub fn new(key: &[u8], sha256: &[u8], size: f64) -> Result<FileOpener, JsError> {
        let key: &[u8; 32] = key.try_into().map_err(|_| JsError::new("key"))?;
        let sha256: &[u8; 32] = sha256.try_into().map_err(|_| JsError::new("sha256"))?;
        crate::seal::Opener::new(key, sha256, whole(size)?)
            .map(|o| FileOpener(Some(o)))
            .ok_or_else(|| JsError::new("size"))
    }

    pub fn push(&mut self, segment: &[u8]) -> Result<Vec<u8>, JsError> {
        self.0
            .as_mut()
            .and_then(|o| o.push(segment))
            .ok_or_else(|| JsError::new("open"))
    }

    pub fn finish(&mut self) -> Result<(), JsError> {
        match self.0.take().map(crate::seal::Opener::finish) {
            Some(true) => Ok(()),
            _ => Err(JsError::new("open")),
        }
    }
}

/// How many segments the blob of a file of `size` bytes has: a device
/// downloads segments 0 to this number less one.
/// What a follow brings, put on the attachment it follows (ATT-10): the
/// same rule as the core's fold. Gives the new attachment JSON, or
/// undefined when the follow adds nothing.
#[wasm_bindgen(js_name = followInto)]
pub fn follow_into(attachment: &str, follow: &str) -> Result<Option<String>, JsError> {
    crate::host::follow_into(attachment, follow).map_err(js)
}

/// A piece of a display copy put with the pieces of its attachment (ATT-12):
/// the same rule as the core's fold. Gives the new JSON list of pieces, or
/// undefined when the piece adds nothing.
#[wasm_bindgen(js_name = pieceInto)]
pub fn piece_into(pieces: &str, piece: &str) -> Result<Option<String>, JsError> {
    crate::host::piece_into(pieces, piece).map_err(js)
}

/// Cleans the pieces of a movie that is still being made (`movie::pieces`).
#[wasm_bindgen]
pub struct MoviePieces(crate::movie::pieces::Pieces);

#[wasm_bindgen]
impl MoviePieces {
    /// A new movie of `duration_ms` milliseconds (0: not known).
    #[wasm_bindgen(constructor)]
    #[must_use]
    pub fn new(duration_ms: u32) -> Self {
        Self(crate::movie::pieces::Pieces::new(duration_ms))
    }

    /// The next piece (whole top-level parts, in order) without metadata.
    /// Throws `metadata` when the piece is refused.
    pub fn piece(&mut self, bytes: &[u8]) -> Result<Vec<u8>, JsError> {
        self.0.piece(bytes).map_err(|_| JsError::new("metadata"))
    }
}

#[wasm_bindgen(js_name = blobSegments)]
pub fn blob_segments(size: f64) -> Result<u32, JsError> {
    crate::blob::layout(whole(size)?)
        .map(|layout| layout.count)
        .ok_or_else(|| JsError::new("size"))
}

// Photos (media spec R2, R4): remove metadata before sealing; make and
// draw the preview.

/// A JPEG without its metadata (`metadata::jpeg`). Throws `metadata` when
/// the file is refused: the page then does not send it as a photo.
#[wasm_bindgen(js_name = jpegWithoutMetadata)]
pub fn jpeg_without_metadata(file: &[u8]) -> Result<Vec<u8>, JsError> {
    crate::metadata::jpeg(file).map_err(|_| JsError::new("metadata"))
}

/// A PNG without its metadata (`metadata::png`). Throws `metadata` when the
/// file is refused.
#[wasm_bindgen(js_name = pngWithoutMetadata)]
pub fn png_without_metadata(file: &[u8]) -> Result<Vec<u8>, JsError> {
    crate::metadata::png(file).map_err(|_| JsError::new("metadata"))
}

/// A movie (MP4, MOV, 3GP, M4A) without its metadata and with its index
/// first (`movie::movie`). Throws `metadata` when the movie is refused.
#[wasm_bindgen(js_name = movieWithoutMetadata)]
pub fn movie_without_metadata(file: &[u8]) -> Result<Vec<u8>, JsError> {
    crate::movie::movie(file).map_err(|_| JsError::new("metadata"))
}

/// A HEIF file (HEIC, AVIF) without its metadata (`metadata::heif`), the
/// same length. Throws `metadata` when the file is refused.
#[wasm_bindgen(js_name = heifWithoutMetadata)]
pub fn heif_without_metadata(file: &[u8]) -> Result<Vec<u8>, JsError> {
    let mut bytes = file.to_vec();
    crate::metadata::heif(&mut bytes)
        .map(|_| bytes)
        .map_err(|_| JsError::new("metadata"))
}

/// The preview (ThumbHash) of a picture of at most 100 x 100 RGBA pixels.
#[wasm_bindgen(js_name = previewOf)]
pub fn preview_of(width: u32, height: u32, rgba: &[u8]) -> Result<Vec<u8>, JsError> {
    let size = |n: u32| usize::try_from(n).map_err(|_| JsError::new("preview"));
    crate::preview::of(size(width)?, size(height)?, rgba).ok_or_else(|| JsError::new("preview"))
}

/// The blur of a preview as RGBA pixels: the first 4 bytes are its width
/// and height (2 bytes each, big endian), then the pixels. Throws `preview`
/// when the bytes are not a preview.
#[wasm_bindgen(js_name = previewPixels)]
pub fn preview_pixels(preview: &[u8]) -> Result<Vec<u8>, JsError> {
    let (width, height, rgba) =
        crate::preview::pixels(preview).ok_or_else(|| JsError::new("preview"))?;
    let side = |n: usize| u16::try_from(n).map_err(|_| JsError::new("preview"));
    let mut out = Vec::with_capacity(rgba.len().saturating_add(4));
    out.extend_from_slice(&side(width)?.to_be_bytes());
    out.extend_from_slice(&side(height)?.to_be_bytes());
    out.extend_from_slice(&rgba);
    Ok(out)
}

/// A JavaScript number that is a whole number of bytes.
fn whole(size: f64) -> Result<u64, JsError> {
    if !(size.is_finite() && size >= 0.0 && size.fract() == 0.0 && size < 9_007_199_254_740_992.0) {
        return Err(JsError::new("size"));
    }
    #[expect(
        clippy::cast_possible_truncation,
        clippy::cast_sign_loss,
        reason = "a whole number from 0 to 2^53, checked above"
    )]
    let size = size as u64;
    Ok(size)
}
