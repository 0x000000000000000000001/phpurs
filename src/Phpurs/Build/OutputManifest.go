package Phpurs_Build_OutputManifest

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"syscall"
)

const phpursManifestName = ".phpurs-outputs.json"

type phpursManifestEntry struct {
	Path   string `json:"path"`
	Family string `json:"family"`
	Sha256 string `json:"sha256"`
}

type OutputTracker struct {
	mu      sync.Mutex
	entries map[string]phpursManifestEntry
}

type PhpursEmissionFlags struct {
	EmitBundle  bool
	EmitModules bool
}

func phpursShaHex(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

func phpursIsNotExist(err error) bool {
	return errors.Is(err, os.ErrNotExist) || errors.Is(err, syscall.ENOENT)
}

func phpursValidHex64(s string) bool {
	if len(s) != 64 {
		return false
	}
	for i := 0; i < 64; i++ {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return false
		}
	}
	return true
}

func phpursValidManifestEntry(e phpursManifestEntry) bool {
	if (e.Family != "modules" && e.Family != "bundles") || !phpursValidHex64(e.Sha256) {
		return false
	}
	if e.Path == "bundle.php" {
		return e.Family == "bundles"
	}
	if e.Path == "runtime.php" {
		return e.Family == "modules"
	}
	parts := strings.Split(e.Path, "/")
	if len(parts) != 2 || parts[0] == "" || parts[0] == "." || parts[0] == ".." || strings.ContainsAny(parts[0], "\\:\x00") {
		return false
	}
	if e.Family == "modules" {
		return parts[1] == "index.php" || parts[1] == "main.mod.php"
	}
	return parts[1] == "main.bundle.php"
}

func phpursPreviousOutputs(file string) ([]phpursManifestEntry, []byte) {
	data, err := os.ReadFile(file)
	if err != nil {
		if phpursIsNotExist(err) {
			return nil, nil
		}
		panic(err)
	}
	var parsed struct {
		Version int                   `json:"version"`
		Files   []phpursManifestEntry `json:"files"`
	}
	if err := json.Unmarshal(data, &parsed); err != nil || parsed.Version != 1 || parsed.Files == nil {
		return nil, data
	}
	seen := make(map[string]struct{}, len(parsed.Files))
	for _, e := range parsed.Files {
		if !phpursValidManifestEntry(e) {
			return nil, data
		}
		if _, dup := seen[e.Path]; dup {
			return nil, data
		}
		seen[e.Path] = struct{}{}
	}
	return parsed.Files, data
}

func phpursRemoveUnchanged(root string, e phpursManifestEntry) {
	target := filepath.Join(root, e.Path)
	parent := filepath.Dir(target)
	if parent != root {
		info, err := os.Lstat(parent)
		if err != nil {
			if phpursIsNotExist(err) {
				return
			}
			panic(err)
		}
		if !info.IsDir() {
			return
		}
	}
	info, err := os.Lstat(target)
	if err != nil {
		if phpursIsNotExist(err) {
			return
		}
		panic(err)
	}
	if !info.Mode().IsRegular() {
		return
	}
	data, err := os.ReadFile(target)
	if err != nil {
		if phpursIsNotExist(err) {
			return
		}
		panic(err)
	}
	if phpursShaHex(data) == e.Sha256 {
		if err := os.Remove(target); err != nil && !phpursIsNotExist(err) {
			panic(err)
		}
	}
}

func phpursRandomHex() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		panic(err)
	}
	return hex.EncodeToString(b[:])
}

func phpursEncodeManifest(files []phpursManifestEntry) []byte {
	type manifestOut struct {
		Version int                   `json:"version"`
		Files   []phpursManifestEntry `json:"files"`
	}
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	enc.SetIndent("", "  ")
	if err := enc.Encode(manifestOut{Version: 1, Files: files}); err != nil {
		panic(err)
	}
	return buf.Bytes()
}

func phpursWriteFileAtomic(file string, payload []byte) {
	tmp := file + "." + phpursRandomHex() + ".tmp"
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644)
	if err != nil {
		panic(err)
	}
	_, wErr := f.Write(payload)
	cErr := f.Close()
	if wErr != nil || cErr != nil {
		_ = os.Remove(tmp)
		if wErr != nil {
			panic(wErr)
		}
		panic(cErr)
	}
	if err := os.Rename(tmp, file); err != nil {
		_ = os.Remove(tmp)
		panic(err)
	}
}

func NewOutputTracker() *OutputTracker {
	return &OutputTracker{entries: map[string]phpursManifestEntry{}}
}

func RememberOutput(tracker *OutputTracker, bundle bool, relative string, contents string) {
	RememberOutputHash(tracker, bundle, relative, phpursShaHex([]byte(contents)))
}

func RememberOutputHash(tracker *OutputTracker, bundle bool, relative string, sha256Hex string) {
	family := "modules"
	if bundle {
		family = "bundles"
	}
	entry := phpursManifestEntry{
		Path:   relative,
		Family: family,
		Sha256: sha256Hex,
	}
	if phpursValidManifestEntry(entry) {
		tracker.mu.Lock()
		tracker.entries[relative] = entry
		tracker.mu.Unlock()
	}
}

func FinalizeOutputs(tracker *OutputTracker, outputDir string, emission PhpursEmissionFlags, complete bool) {
	absDir, err := filepath.Abs(outputDir)
	if err != nil {
		panic(err)
	}
	root, err := filepath.EvalSymlinks(absDir)
	if err != nil {
		panic(err)
	}
	file := filepath.Join(root, phpursManifestName)
	prevEntries, prevBytes := phpursPreviousOutputs(file)
	tracker.mu.Lock()
	next := make(map[string]phpursManifestEntry, len(tracker.entries)+len(prevEntries))
	for k, v := range tracker.entries {
		next[k] = v
	}
	tracker.mu.Unlock()
	for _, entry := range prevEntries {
		if _, exists := next[entry.Path]; exists {
			continue
		}
		active := emission.EmitModules
		if entry.Family == "bundles" {
			active = emission.EmitBundle
		}
		if !complete || !active {
			next[entry.Path] = entry
		} else {
			phpursRemoveUnchanged(root, entry)
		}
	}
	files := make([]phpursManifestEntry, 0, len(next))
	for _, v := range next {
		files = append(files, v)
	}
	sort.Slice(files, func(i, j int) bool { return files[i].Path < files[j].Path })

	payload := phpursEncodeManifest(files)
	if prevBytes != nil && bytes.Equal(prevBytes, payload) {
		return
	}
	phpursWriteFileAtomic(file, payload)
}
