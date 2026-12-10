package Phpurs_Hash

import (
	"crypto/sha256"
	"encoding/hex"
)

func FingerprintBytesImpl(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}
