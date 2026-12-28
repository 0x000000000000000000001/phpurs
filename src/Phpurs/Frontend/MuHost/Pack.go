// Handwritten FFI for Phpurs.Frontend.MuHost.Pack; keep in sync with Pack.purs.
package Phpurs_Frontend_MuHost_Pack

import (
	"encoding/binary"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
)

type MuPackReadFileItem struct {
	Error string
	Ok    bool
	Path  string
	Value string
}

type MuPackWriteResult struct {
	Error string
	Ok    bool
}

type MuPackWriteFileItem struct {
	Content string
	Path    string
}

var (
	muPackCacheMu      sync.Mutex
	muPackCachePath    string
	muPackCacheMtimeNs int64
	muPackCacheSize    int64
	muPackCacheBytes   []byte
	muPackCacheIndex   map[string][2]int
)

func muPackInvalidateLocked() {
	muPackCachePath = ""
	muPackCacheMtimeNs = 0
	muPackCacheSize = 0
	muPackCacheBytes = nil
	muPackCacheIndex = nil
}

func muPackLoadLocked(packPath string) {
	absPath, err := filepath.Abs(packPath)
	if err != nil {
		absPath = packPath
	}
	info, statErr := os.Stat(absPath)
	if statErr != nil {
		muPackCachePath = absPath
		muPackCacheMtimeNs = 0
		muPackCacheSize = 0
		muPackCacheBytes = nil
		muPackCacheIndex = map[string][2]int{}
		return
	}
	mtimeNs := info.ModTime().UnixNano()
	size := info.Size()
	if muPackCachePath == absPath && muPackCacheMtimeNs == mtimeNs && muPackCacheSize == size && muPackCacheIndex != nil {
		return
	}
	data, err := os.ReadFile(absPath)
	if err != nil {
		muPackCachePath = absPath
		muPackCacheMtimeNs = 0
		muPackCacheSize = 0
		muPackCacheBytes = nil
		muPackCacheIndex = map[string][2]int{}
		return
	}
	idx := make(map[string][2]int, 512)
	pos := 0
	n := len(data)
	for pos+8 <= n {
		kLen := uint64(binary.BigEndian.Uint32(data[pos : pos+4]))
		vLen := uint64(binary.BigEndian.Uint32(data[pos+4 : pos+8]))
		pos += 8
		rem := uint64(n - pos)
		if kLen > rem || vLen > rem-kLen {
			break
		}
		kEnd := pos + int(kLen)
		vEnd := kEnd + int(vLen)
		idx[string(data[pos:kEnd])] = [2]int{kEnd, vEnd}
		pos = vEnd
	}
	muPackCachePath = absPath
	muPackCacheMtimeNs = mtimeNs
	muPackCacheSize = size
	muPackCacheBytes = data
	muPackCacheIndex = idx
}

func muPackWriteFrame(buf []byte, pos int, keyPrefix string, keySuffix string, val string) int {
	kLen := len(keyPrefix) + len(keySuffix)
	binary.BigEndian.PutUint32(buf[pos:pos+4], uint32(kLen))
	binary.BigEndian.PutUint32(buf[pos+4:pos+8], uint32(len(val)))
	pos += 8
	copy(buf[pos:], keyPrefix)
	pos += len(keyPrefix)
	if len(keySuffix) > 0 {
		copy(buf[pos:], keySuffix)
		pos += len(keySuffix)
	}
	copy(buf[pos:], val)
	return pos + len(val)
}

func PackExistingKeys(packPath string) []string {
	muPackCacheMu.Lock()
	defer muPackCacheMu.Unlock()
	muPackLoadLocked(packPath)
	out := make([]string, 0, len(muPackCacheIndex))
	for k := range muPackCacheIndex {
		out = append(out, k)
	}
	return out
}

func ReadPackEntries(packPath string, keys []string) []MuPackReadFileItem {
	muPackCacheMu.Lock()
	defer muPackCacheMu.Unlock()
	muPackLoadLocked(packPath)
	out := make([]MuPackReadFileItem, len(keys))
	for i, k := range keys {
		span, ok := muPackCacheIndex[k]
		if !ok {
			out[i] = MuPackReadFileItem{Path: k, Ok: false, Error: "missing pack entry: " + k}
		} else {
			out[i] = MuPackReadFileItem{Path: k, Ok: true, Value: string(muPackCacheBytes[span[0]:span[1]])}
		}
	}
	return out
}

func WritePackEntries(packPath string, reset bool, items []MuPackWriteFileItem) MuPackWriteResult {
	muPackCacheMu.Lock()
	defer muPackCacheMu.Unlock()
	muPackInvalidateLocked()
	if len(items) == 0 && !reset {
		return MuPackWriteResult{Ok: true, Error: ""}
	}
	dir := filepath.Dir(packPath)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return MuPackWriteResult{Ok: false, Error: "mu: failed to create " + dir + ": " + err.Error()}
	}
	total := 0
	for _, it := range items {
		total += 8 + len(it.Path) + len(it.Content)
	}
	buf := make([]byte, total)
	pos := 0
	for _, it := range items {
		pos = muPackWriteFrame(buf, pos, it.Path, "", it.Content)
	}
	if reset {
		if err := os.WriteFile(packPath, buf, 0o644); err != nil {
			return MuPackWriteResult{Ok: false, Error: "mu: failed to write " + packPath + ": " + err.Error()}
		}
		return MuPackWriteResult{Ok: true, Error: ""}
	}
	f, err := os.OpenFile(packPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return MuPackWriteResult{Ok: false, Error: "mu: failed to open " + packPath + ": " + err.Error()}
	}
	_, werr := f.Write(buf)
	cerr := f.Close()
	if werr != nil {
		return MuPackWriteResult{Ok: false, Error: "mu: failed to append " + packPath + ": " + werr.Error()}
	}
	if cerr != nil {
		return MuPackWriteResult{Ok: false, Error: "mu: failed to close " + packPath + ": " + cerr.Error()}
	}
	return MuPackWriteResult{Ok: true, Error: ""}
}

func WriteColdCache(packPath string, manifestPath string, modKeys []string, ifaceStrs []string, instsStrs []string, manifestEntries []string) MuPackWriteResult {
	n := len(modKeys)
	if len(ifaceStrs) != n || len(instsStrs) != n {
		return MuPackWriteResult{Ok: false, Error: "mu: WriteColdCache length mismatch"}
	}
	packDir := filepath.Dir(packPath)
	if err := os.MkdirAll(packDir, 0o755); err != nil {
		return MuPackWriteResult{Ok: false, Error: "mu: failed to create " + packDir + ": " + err.Error()}
	}
	manDir := filepath.Dir(manifestPath)
	if manDir != packDir {
		if err := os.MkdirAll(manDir, 0o755); err != nil {
			return MuPackWriteResult{Ok: false, Error: "mu: failed to create " + manDir + ": " + err.Error()}
		}
	}
	var wg sync.WaitGroup
	var packErr, manErr string
	wg.Add(2)
	go func() {
		defer wg.Done()
		total := 0
		for i := 0; i < n; i++ {
			kLen := len(modKeys[i]) + 6
			total += 8 + kLen + len(ifaceStrs[i])
			if len(instsStrs[i]) > 0 {
				total += 8 + kLen + len(instsStrs[i])
			}
		}
		buf := make([]byte, total)
		pos := 0
		for i := 0; i < n; i++ {
			pos = muPackWriteFrame(buf, pos, modKeys[i], ".iface", ifaceStrs[i])
			if len(instsStrs[i]) > 0 {
				pos = muPackWriteFrame(buf, pos, modKeys[i], ".insts", instsStrs[i])
			}
		}
		muPackCacheMu.Lock()
		muPackInvalidateLocked()
		err := os.WriteFile(packPath, buf, 0o644)
		muPackCacheMu.Unlock()
		if err != nil {
			packErr = "mu: failed to write " + packPath + ": " + err.Error()
		}
	}()
	go func() {
		defer wg.Done()
		var sb strings.Builder
		sb.Grow(32 + len(manifestEntries)*256)
		sb.WriteString("mu-externs-v3\n")
		sb.WriteString(strconv.Itoa(len(manifestEntries)))
		for _, e := range manifestEntries {
			sb.WriteByte('\n')
			sb.WriteString(e)
		}
		f, err := os.OpenFile(manifestPath, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o644)
		if err != nil {
			manErr = "mu: failed to write " + manifestPath + ": " + err.Error()
			return
		}
		_, werr := f.WriteString(sb.String())
		cerr := f.Close()
		if werr != nil {
			manErr = "mu: failed to write " + manifestPath + ": " + werr.Error()
		} else if cerr != nil {
			manErr = "mu: failed to close " + manifestPath + ": " + cerr.Error()
		}
	}()
	wg.Wait()
	if packErr != "" {
		return MuPackWriteResult{Ok: false, Error: packErr}
	}
	if manErr != "" {
		return MuPackWriteResult{Ok: false, Error: manErr}
	}
	return MuPackWriteResult{Ok: true, Error: ""}
}
