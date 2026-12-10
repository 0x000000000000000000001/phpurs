package Phpurs_Hash

import (
	"crypto/sha256"
	"encoding/hex"
	"gopurs/output/gopurs_runtime"
)

func FingerprintBytesImpl(bufVal gopurs_runtime.Value) string {
	if bufVal.UnsafePtr == nil {
		sum := sha256.Sum256(nil)
		return hex.EncodeToString(sum[:])
	}
	b := (*(*any)(bufVal.UnsafePtr)).([]byte)
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}
