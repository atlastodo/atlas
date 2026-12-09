//! What an invitee sees before accepting (`invitePreview.ts`): the project's name, icon, colour
//! and kind, padded and sealed under the project key, bound to the project and key id.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use super::{
    decrypt_aes_gcm, encrypt_aes_gcm, json_aad, pad_plaintext_from, unpad_plaintext, CryptoError,
    CryptoResult, EncryptedPayload,
};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SealedInvitePreview {
    pub v: u8,
    pub kid: String,
    pub iv: String,
    pub ct: String,
}

const PREVIEW_FIELDS: [&str; 4] = ["name", "icon", "color", "kind"];

fn preview_aad(project_id: &str, kid: &str) -> Vec<u8> {
    json_aad(&[
        "atlas-invite-preview".into(),
        1.into(),
        project_id.into(),
        kid.into(),
    ])
}

fn pick(v: &Value) -> Map<String, Value> {
    PREVIEW_FIELDS
        .iter()
        .filter_map(|k| v.get(*k).map(|x| ((*k).to_owned(), x.clone())))
        .collect()
}

pub fn seal_invite_preview(
    pek: &[u8],
    kid: &str,
    project_id: &str,
    preview: &Value,
) -> CryptoResult<SealedInvitePreview> {
    let plain = serde_json::to_vec(&Value::Object(pick(preview))).expect("JSON");
    let p = encrypt_aes_gcm(
        pek,
        &pad_plaintext_from(&plain, 64),
        &preview_aad(project_id, kid),
    )?;
    Ok(SealedInvitePreview {
        v: 1,
        kid: kid.to_owned(),
        iv: p.iv,
        ct: p.ct,
    })
}

/// Fails unless `pek` sealed it for `project_id`.
pub fn open_invite_preview(
    pek: &[u8],
    project_id: &str,
    sealed: &SealedInvitePreview,
) -> CryptoResult<Value> {
    let plain = decrypt_aes_gcm(
        pek,
        &EncryptedPayload {
            iv: sealed.iv.clone(),
            ct: sealed.ct.clone(),
        },
        &preview_aad(project_id, &sealed.kid),
    )?;
    let parsed: Value = serde_json::from_slice(unpad_plaintext(&plain)?)
        .map_err(|_| CryptoError::new("malformed invite preview"))?;
    if !parsed.is_object() {
        return Err(CryptoError::new("malformed invite preview"));
    }
    Ok(Value::Object(pick(&parsed)))
}
