//! Only opaque ciphertext crosses the storage adapter. The key is generated
//! from the OS random source and is never placed in an operation receipt.
use super::*;
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD as B64};
use chacha20poly1305::{
    KeyInit, XChaCha20Poly1305, XNonce,
    aead::{Aead, Payload},
};
use flate2::{Compression, read::ZlibDecoder, write::ZlibEncoder};
use std::io::{Read, Write};
use zeroize::Zeroizing;

const MAX_PLAIN: usize = 64 * 1024 * 1024;
pub(super) const MAX_FILE: usize = 20 * 1024 * 1024;

/// Only PCs issue QR codes. Version 5-Q holds the 57-byte invitation.
/// Include the four-module quiet zone even on dark backgrounds.
#[cfg(any(target_os = "macos", target_os = "windows", target_os = "linux"))]
pub(super) fn key_qr(invitation: &str) -> Result<Value> {
    use qrcode::{Color, EcLevel, QrCode, Version};
    let code = QrCode::with_version(invitation, Version::Normal(5), EcLevel::Q)
        .map_err(|_| Fault::unavailable())?;
    const BORDER: usize = 4;
    let side = code.width() + 2 * BORDER;
    let mut modules = vec![b'0'; side * side];
    for y in 0..code.width() {
        for x in 0..code.width() {
            if code[(x, y)] == Color::Dark {
                modules[(y + BORDER) * side + x + BORDER] = b'1';
            }
        }
    }
    Ok(json!({"modules": String::from_utf8(modules).map_err(|_| invalid())?, "code":invitation}))
}

fn invalid_key() -> Fault {
    Fault::new("InvalidSyncKey", "Enter the complete Gargantua sync key.")
}

fn random<const N: usize>() -> Result<[u8; N]> {
    let mut bytes = [0; N];
    getrandom::fill(&mut bytes).map_err(|_| Fault::unavailable())?;
    Ok(bytes)
}

pub(super) fn digest(bytes: &[u8]) -> String {
    B64.encode(Sha256::digest(bytes))
}

pub(super) struct Vault {
    cipher: XChaCha20Poly1305,
    pub id: String,
    pub client: bool,
}
impl Vault {
    pub fn fresh(prefix: &str) -> Result<String> {
        let mut bytes = Zeroizing::new([0u8; 36]);
        getrandom::fill(&mut bytes[..32]).map_err(|_| Fault::unavailable())?;
        let checksum = Sha256::digest(&bytes[..32]);
        bytes[32..].copy_from_slice(&checksum[..4]);
        Ok(format!("{prefix}{}", B64.encode(&bytes[..])))
    }
    pub fn new(input: &str) -> Result<Self> {
        let client = input.starts_with("M2-");
        #[cfg(any(target_os = "ios", target_os = "android"))]
        if !client {
            return Err(invalid_key());
        }
        let encoded = input
            .strip_prefix(if client { "M2-" } else { "P2-" })
            .filter(|s| s.len() == 48)
            .ok_or_else(invalid_key)?;
        let bytes = Zeroizing::new(B64.decode(encoded).map_err(|_| invalid_key())?);
        if bytes.len() != 36 || Sha256::digest(&bytes[..32])[..4] != bytes[32..] {
            return Err(invalid_key());
        }
        let cipher = XChaCha20Poly1305::new_from_slice(&bytes[..32]).map_err(|_| invalid_key())?;
        // Each registration has an independent namespace in the provider folder.
        let id = Sha256::new()
            .chain_update(b"gargantua/sync/v1/id")
            .chain_update(&bytes[..32])
            .finalize();
        Ok(Self {
            cipher,
            client,
            id: Uuid::from_slice(&id[..16])
                .map_err(|_| invalid())?
                .simple()
                .to_string(),
        })
    }
    pub fn prefix(&self) -> String {
        format!("gargantua-{}-", self.id)
    }
    pub fn filename(&self, device: Uuid) -> String {
        format!("{}{device}.gcs", self.prefix())
    }
    pub fn seal(&self, name: &str, bytes: &[u8]) -> Result<String> {
        if bytes.len() > MAX_PLAIN {
            return Err(full());
        }
        let mut zip = ZlibEncoder::new(Vec::new(), Compression::fast());
        zip.write_all(bytes).map_err(|_| full())?;
        let body = Zeroizing::new(zip.finish().map_err(|_| full())?);
        let nonce = random::<24>()?;
        let encrypted = self
            .cipher
            .encrypt(
                &XNonce::from(nonce),
                Payload {
                    aad: name.as_bytes(),
                    msg: &body,
                },
            )
            .map_err(|_| invalid())?;
        let mut data = Vec::with_capacity(24 + encrypted.len());
        data.extend_from_slice(&nonce);
        data.extend_from_slice(&encrypted);
        let file = format!("GCS1.{}", B64.encode(data));
        if file.len() > MAX_FILE {
            return Err(full());
        }
        Ok(file)
    }
    pub fn open<T: DeserializeOwned>(&self, name: &str, file: &str) -> Result<T> {
        self.open_limited(name, file, MAX_PLAIN)
    }
    pub fn open_limited<T: DeserializeOwned>(
        &self,
        name: &str,
        file: &str,
        limit: usize,
    ) -> Result<T> {
        if file.len() > MAX_FILE || name.len() > 96 {
            return Err(full());
        }
        let bytes = B64
            .decode(file.strip_prefix("GCS1.").ok_or_else(invalid)?)
            .map_err(|_| invalid())?;
        let (prefix, body) = bytes.split_at_checked(24).ok_or_else(invalid)?;
        let nonce: [u8; 24] = prefix.try_into().map_err(|_| invalid())?;
        let zip = self
            .cipher
            .decrypt(
                &XNonce::from(nonce),
                Payload {
                    aad: name.as_bytes(),
                    msg: body,
                },
            )
            .map_err(|_| invalid())?;
        let zip = Zeroizing::new(zip);
        let mut decoded = Zeroizing::new(Vec::new());
        ZlibDecoder::new(&zip[..])
            .take((limit + 1) as u64)
            .read_to_end(&mut decoded)
            .map_err(|_| invalid())?;
        if decoded.len() > limit {
            return Err(full());
        }
        serde_json::from_slice(&decoded).map_err(|_| invalid())
    }
}
