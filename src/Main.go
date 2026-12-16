package Main

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"strings"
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

func ExitSuccess() {
	os.Exit(0)
}

func exeSha256Cached(exe string) (string, bool) {
	resolved, err := filepath.EvalSymlinks(exe)
	if err != nil {
		resolved = exe
	}
	info, err := os.Stat(resolved)
	if err != nil {
		return "", false
	}
	stamp := fmt.Sprintf("%s:%d:%d", resolved, info.Size(), info.ModTime().UnixNano())
	keySum := sha256.Sum256([]byte(stamp))
	key := hex.EncodeToString(keySum[:])[:24]
	cachePath := filepath.Join(os.TempDir(), "phpurs-exe-id-"+key+".hex")
	if raw, err := os.ReadFile(cachePath); err == nil {
		trimmed := strings.TrimSpace(string(raw))
		if len(trimmed) == 64 {
			ok := true
			for i := 0; i < 64; i++ {
				c := trimmed[i]
				if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {
					ok = false
					break
				}
			}
			if ok {
				return trimmed, true
			}
		}
	}
	f, err := os.Open(resolved)
	if err != nil {
		return "", false
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", false
	}
	digest := hex.EncodeToString(h.Sum(nil))
	_ = os.WriteFile(cachePath, []byte(digest), 0o644)
	return digest, true
}

func NativeHostIdentity() string {
	nativeIdentityOnce.Do(func() {
		exe, err := os.Executable()
		if err != nil {
			return
		}
		digest, ok := exeSha256Cached(exe)
		if !ok {
			return
		}
		nativeIdentityVal = digest + "|" + runtime.Version() + "|" + runtime.GOOS + "|" + runtime.GOARCH
	})
	return nativeIdentityVal
}
