package Main

import (
	"crypto/sha256"
	"encoding/hex"
	"io"
	"os"
	"runtime"
	"runtime/debug"
	"sync"
)

var (
	nativeIdentityOnce sync.Once
	nativeIdentityVal  string
)

func init() {
	// Compiler invocations are short-lived allocation bursts; raising GOGC
	// avoids thrashing GC while a soft memory limit bounds peak RSS on large repos.
	if os.Getenv("GOGC") == "" {
		debug.SetGCPercent(400)
	}
	if os.Getenv("GOMEMLIMIT") == "" {
		debug.SetMemoryLimit(8 << 30)
	}
	// Pre-warm the executable SHA-256 asynchronously so it overlaps with
	// frontend startup (zero wall-clock overhead on warm builds).
	go func() { _ = NativeHostIdentity() }()
}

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
