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

const MAX_PLAIN: usize = 64 * 1024 * 1024;
pub(super) const MAX_FILE: usize = 20 * 1024 * 1024;
const KEY_PREFIX: &str = "G1-";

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
}
impl Vault {
    pub fn generate() -> Result<Value> {
        let secret = random::<32>()?;
        let mut code = secret.to_vec();
        code.extend_from_slice(&Sha256::digest(secret)[..4]);
        Ok(json!({"key":format!("{KEY_PREFIX}{}",B64.encode(code))}))
    }
    pub fn new(input: &str) -> Result<Self> {
        let bad = || Fault::new("InvalidSyncKey", "Enter the complete Gargantua sync key.");
        let encoded = input
            .trim()
            .strip_prefix(KEY_PREFIX)
            .filter(|s| s.len() == 48)
            .ok_or_else(bad)?;
        let bytes = B64.decode(encoded).map_err(|_| bad())?;
        if bytes.len() != 36 || Sha256::digest(&bytes[..32])[..4] != bytes[32..] {
            return Err(bad());
        }
        let cipher = XChaCha20Poly1305::new_from_slice(&bytes[..32]).map_err(|_| bad())?;
        // A non-secret namespace separates independent sync groups in a shared folder.
        let id = Sha256::new()
            .chain_update(b"gargantua/sync/v1/id")
            .chain_update(&bytes[..32])
            .finalize();
        Ok(Self {
            cipher,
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
        let body = zip.finish().map_err(|_| full())?;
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
        let mut decoded = Vec::new();
        ZlibDecoder::new(&zip[..])
            .take((MAX_PLAIN + 1) as u64)
            .read_to_end(&mut decoded)
            .map_err(|_| invalid())?;
        if decoded.len() > MAX_PLAIN {
            return Err(full());
        }
        serde_json::from_slice(&decoded).map_err(|_| invalid())
    }
}
