use sha2::{Digest, Sha256};

pub fn Phpurs_Hash_fingerprintBytesImpl(
    buf: std::sync::Arc<Purs_Node_Buffer_Immutable::ImmutableBuffer>,
) -> purust_core::PursString {
    let bytes = buf.bytes();
    let sum = Sha256::digest(&bytes);
    purust_core::PursString::from_std_string(hex::encode(sum))
}
