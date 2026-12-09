package Main

import (
	"crypto/sha256"
	"encoding/hex"
	"io"
	"os"
	"runtime"
	"sync"
)

var (
	nativeIdentityOnce sync.Once
	nativeIdentityVal  string
)

func CliArgs() []string {
	if len(os.Args) <= 1 {
		return []string{}
	}
	out := make([]string, len(os.Args)-1)
	copy(out, os.Args[1:])
	return out
}

func ExitFailure() {
	os.Exit(1)
}

func NativeHostIdentity() string {
	nativeIdentityOnce.Do(func() {
		exe, err := os.Executable()
		if err != nil {
			return
		}
		f, err := os.Open(exe)
		if err != nil {
			return
		}
		defer f.Close()
		h := sha256.New()
		if _, err := io.Copy(h, f); err != nil {
			return
		}
		nativeIdentityVal = hex.EncodeToString(h.Sum(nil)) + "|" + runtime.Version() + "|" + runtime.GOOS + "|" + runtime.GOARCH
	})
	return nativeIdentityVal
}
