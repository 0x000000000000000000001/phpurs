// Handwritten FFI for Phpurs.Frontend.MuHost.Fs; keep in sync with Fs.purs.
package Phpurs_Frontend_MuHost_Fs

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"gopurs/output/gopurs_runtime"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
)

type MuFsReadResult struct {
	Error string
	Ok    bool
	Value string
}

type MuFsReadFileItem struct {
	Error string
	Ok    bool
	Path  string
	Value string
}

type MuFsWriteResult struct {
	Error string
	Ok    bool
}

type MuFsWriteOutputItem struct {
	Json    string
	ModName string
}

type MuFsWriteFileItem struct {
	Content string
	Path    string
}

type MuFsStatItem struct {
	Exists  bool
	MtimeNs string
	Path    string
	Size    int64
}

func muFsParallelFor(n int, seqThreshold int, fn func(i int)) {
	if n <= 0 {
		return
	}
	if n <= seqThreshold {
		for i := 0; i < n; i++ {
			fn(i)
		}
		return
	}
	workers := runtime.GOMAXPROCS(0) * 2
	if workers > 32 {
		workers = 32
	}
	if workers > n {
		workers = n
	}
	var next atomic.Int64
	var wg sync.WaitGroup
	wg.Add(workers)
	for w := 0; w < workers; w++ {
		go func() {
			defer wg.Done()
			for {
				i := int(next.Add(1) - 1)
				if i >= n {
					return
				}
				fn(i)
			}
		}()
	}
	wg.Wait()
}

func ReadTextFile(path string) MuFsReadResult {
	data, err := os.ReadFile(path)
	if err != nil {
		return MuFsReadResult{Ok: false, Value: "", Error: err.Error()}
	}
	return MuFsReadResult{Ok: true, Value: string(data), Error: ""}
}

func ReadTextFilesPar(paths []string) []MuFsReadFileItem {
	n := len(paths)
	if n == 0 {
		return []MuFsReadFileItem{}
	}
	out := make([]MuFsReadFileItem, n)
	muFsParallelFor(n, 4, func(i int) {
		p := paths[i]
		data, err := os.ReadFile(p)
		if err != nil {
			out[i] = MuFsReadFileItem{Path: p, Ok: false, Error: err.Error()}
		} else {
			out[i] = MuFsReadFileItem{Path: p, Ok: true, Value: string(data)}
		}
	})
	return out
}

func WriteTextFile(path string, content string) MuFsWriteResult {
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		return MuFsWriteResult{Ok: false, Error: err.Error()}
	}
	return MuFsWriteResult{Ok: true, Error: ""}
}

func StatFilesPar(paths []string) []MuFsStatItem {
	n := len(paths)
	if n == 0 {
		return []MuFsStatItem{}
	}
	out := make([]MuFsStatItem, n)
	muFsParallelFor(n, 8, func(i int) {
		p := paths[i]
		info, err := os.Stat(p)
		if err != nil {
			out[i] = MuFsStatItem{Path: p, Exists: false, MtimeNs: "", Size: 0}
			return
		}
		out[i] = MuFsStatItem{
			Path:    p,
			Exists:  true,
			MtimeNs: strconv.FormatInt(info.ModTime().UnixNano(), 10),
			Size:    info.Size(),
		}
	})
	return out
}

func WriteFilesPar(items []MuFsWriteFileItem) MuFsWriteResult {
	n := len(items)
	if n == 0 {
		return MuFsWriteResult{Ok: true, Error: ""}
	}
	dirs := make(map[string]struct{}, 8)
	for _, it := range items {
		d := filepath.Dir(it.Path)
		if _, ok := dirs[d]; !ok {
			dirs[d] = struct{}{}
			if err := os.MkdirAll(d, 0o755); err != nil {
				return MuFsWriteResult{Ok: false, Error: "mu: failed to create " + d + ": " + err.Error()}
			}
		}
	}
	errs := make([]string, n)
	muFsParallelFor(n, 4, func(i int) {
		it := items[i]
		if err := os.WriteFile(it.Path, []byte(it.Content), 0o644); err != nil {
			errs[i] = "mu: failed to write " + it.Path + ": " + err.Error()
		}
	})
	for i := 0; i < n; i++ {
		if errs[i] != "" {
			return MuFsWriteResult{Ok: false, Error: errs[i]}
		}
	}
	return MuFsWriteResult{Ok: true, Error: ""}
}

func WriteOutputsPar(outputDir string, compactStderr bool, items []MuFsWriteOutputItem) MuFsWriteResult {
	n := len(items)
	if n == 0 {
		return MuFsWriteResult{Ok: true, Error: ""}
	}
	if err := os.MkdirAll(outputDir, 0o755); err != nil {
		return MuFsWriteResult{Ok: false, Error: "mu: failed to create " + outputDir + ": " + err.Error()}
	}
	errs := make([]string, n)
	muFsParallelFor(n, 1, func(i int) {
		it := items[i]
		modDir := outputDir + "/" + it.ModName
		if err := os.MkdirAll(modDir, 0o755); err != nil {
			errs[i] = "mu: failed to create " + modDir + ": " + err.Error()
			return
		}
		outPath := modDir + "/corefn.json"
		if err := os.WriteFile(outPath, []byte(it.Json), 0o644); err != nil {
			errs[i] = "mu: failed to write " + outPath + ": " + err.Error()
		}
	})
	for i := 0; i < n; i++ {
		if errs[i] != "" {
			return MuFsWriteResult{Ok: false, Error: errs[i]}
		}
	}
	names := make([]string, n)
	for i, it := range items {
		names[i] = it.ModName
	}
	PrintCompiledSummary(outputDir, compactStderr, names)
	return MuFsWriteResult{Ok: true, Error: ""}
}

func MkdirAll(path string) MuFsWriteResult {
	if err := os.MkdirAll(path, 0o755); err != nil {
		return MuFsWriteResult{Ok: false, Error: err.Error()}
	}
	return MuFsWriteResult{Ok: true, Error: ""}
}

func FileExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

func muFsIsJsonArray(raw json.RawMessage) bool {
	trimmed := bytes.TrimSpace(raw)
	return len(trimmed) > 0 && trimmed[0] == '['
}

func muFsIsTastCorefnFile(p string) bool {
	data, err := os.ReadFile(p)
	if err != nil {
		return false
	}
	if !bytes.Contains(data, []byte(`"dataDecls"`)) && !bytes.Contains(data, []byte(`"classDecls"`)) && !bytes.Contains(data, []byte(`"typeTable"`)) {
		return false
	}
	var probe struct {
		DataDecls  json.RawMessage `json:"dataDecls"`
		ClassDecls json.RawMessage `json:"classDecls"`
		TypeTable  json.RawMessage `json:"typeTable"`
	}
	if err := json.Unmarshal(data, &probe); err != nil {
		return false
	}
	return muFsIsJsonArray(probe.DataDecls) || muFsIsJsonArray(probe.ClassDecls) || muFsIsJsonArray(probe.TypeTable)
}

func HasCorefnOutput(outputDir string) bool {
	// If mu already owns this output directory (.mu-cache exists), keep embedded mu
	// active unless --from-corefn is passed explicitly.
	if _, err := os.Stat(filepath.Join(outputDir, ".mu-cache")); err == nil {
		return false
	}
	entries, err := os.ReadDir(outputDir)
	if err != nil {
		return false
	}
	for _, ent := range entries {
		if !ent.IsDir() {
			continue
		}
		name := ent.Name()
		if strings.HasPrefix(name, ".") {
			continue
		}
		if muFsIsTastCorefnFile(filepath.Join(outputDir, name, "corefn.json")) {
			return true
		}
	}
	return false
}

func PrintLine(message string) {
	fmt.Println(message)
}

func PrintErrLine(message string) {
	fmt.Fprintln(os.Stderr, message)
}

// PrintCompiledSummary writes compact progress to stderr when compactStderr (mu's quiet flag)
// is set, or verbose per-module output paths to stdout otherwise.
func PrintCompiledSummary(outputDir string, compactStderr bool, modNames []string) {
	n := len(modNames)
	if n == 0 {
		return
	}
	if compactStderr {
		bw := bufio.NewWriter(os.Stderr)
		for i, m := range modNames {
			fmt.Fprintf(bw, "[%d of %d] Compiling %s\n", i+1, n, m)
		}
		_ = bw.Flush()
	} else {
		bw := bufio.NewWriter(os.Stdout)
		for _, m := range modNames {
			fmt.Fprintf(bw, "mu: compiled %s -> %s/%s/corefn.json\n", m, outputDir, m)
		}
		_ = bw.Flush()
	}
}

type muFsAsyncWriteJob struct {
	modName string
	jsonStr string
}

type muFsAsyncWriter struct {
	dir   string
	ch    chan muFsAsyncWriteJob
	wg    sync.WaitGroup
	errMu sync.Mutex
	err   string
}

var (
	muFsAsyncMu     sync.Mutex
	muFsAsyncActive *muFsAsyncWriter
	muFsAsyncDir    string
)

func muFsWriteOutputFileSync(outputDir string, modName string, jsonStr string) string {
	modDir := outputDir + "/" + modName
	if err := os.Mkdir(modDir, 0o755); err != nil && !os.IsExist(err) {
		if err2 := os.MkdirAll(modDir, 0o755); err2 != nil {
			return "mu: failed to create " + modDir + ": " + err2.Error()
		}
	}
	outPath := modDir + "/corefn.json"
	if err := os.WriteFile(outPath, []byte(jsonStr), 0o644); err != nil {
		return "mu: failed to write " + outPath + ": " + err.Error()
	}
	return ""
}

func muFsCloseAsyncWriter(w *muFsAsyncWriter) {
	if w == nil {
		return
	}
	close(w.ch)
	w.wg.Wait()
}

func StartAsyncOutputWriter(outputDir string) int64 {
	muFsAsyncMu.Lock()
	prev := muFsAsyncActive
	muFsAsyncActive = nil
	muFsAsyncMu.Unlock()
	muFsCloseAsyncWriter(prev)

	w := &muFsAsyncWriter{
		dir: outputDir,
		ch:  make(chan muFsAsyncWriteJob, 256),
	}
	if err := os.MkdirAll(outputDir, 0o755); err != nil {
		w.err = "mu: failed to create " + outputDir + ": " + err.Error()
	}
	writers := 8
	w.wg.Add(writers)
	for i := 0; i < writers; i++ {
		go func() {
			defer w.wg.Done()
			for job := range w.ch {
				if err := muFsWriteOutputFileSync(w.dir, job.modName, job.jsonStr); err != "" {
					w.errMu.Lock()
					if w.err == "" {
						w.err = err
					}
					w.errMu.Unlock()
				}
			}
		}()
	}
	muFsAsyncMu.Lock()
	displaced := muFsAsyncActive
	muFsAsyncDir = outputDir
	muFsAsyncActive = w
	muFsAsyncMu.Unlock()
	muFsCloseAsyncWriter(displaced)
	return 1
}

func EnqueueOutputFile(_ int64, modName string, jsonStr string) string {
	muFsAsyncMu.Lock()
	w := muFsAsyncActive
	dir := muFsAsyncDir
	muFsAsyncMu.Unlock()
	if w == nil {
		return muFsWriteOutputFileSync(dir, modName, jsonStr)
	}
	w.ch <- muFsAsyncWriteJob{modName: modName, jsonStr: jsonStr}
	return ""
}

func FlushAsyncOutputWriter(_ gopurs_runtime.Value) MuFsWriteResult {
	muFsAsyncMu.Lock()
	w := muFsAsyncActive
	muFsAsyncActive = nil
	muFsAsyncMu.Unlock()
	if w == nil {
		return MuFsWriteResult{Ok: true, Error: ""}
	}
	muFsCloseAsyncWriter(w)
	w.errMu.Lock()
	err := w.err
	w.errMu.Unlock()
	if err != "" {
		return MuFsWriteResult{Ok: false, Error: err}
	}
	return MuFsWriteResult{Ok: true, Error: ""}
}

func muFsMatchDoubleStarSuffix(suffix string, hasSlash bool, baseName string, relSlash string) bool {
	if suffix == "" {
		return true
	}
	if !hasSlash {
		ok, _ := filepath.Match(suffix, baseName)
		return ok
	}
	if ok, _ := filepath.Match(suffix, relSlash); ok {
		return true
	}
	for i := 0; i < len(relSlash); i++ {
		if relSlash[i] == '/' {
			if ok, _ := filepath.Match(suffix, relSlash[i+1:]); ok {
				return true
			}
		}
	}
	return false
}

func muFsExpandDoubleStarGlob(pat string, idx int, add func(string)) {
	rawPrefix := pat[:idx]
	prefix := strings.TrimRight(rawPrefix, "/")
	if prefix == "" {
		if strings.HasPrefix(rawPrefix, "/") {
			prefix = "/"
		} else {
			prefix = "."
		}
	}
	suffix := strings.TrimLeft(pat[idx+2:], "/")
	hasSlash := strings.Contains(suffix, "/")

	realRoot, err := filepath.EvalSymlinks(prefix)
	if err != nil {
		return
	}
	visitedDirs := map[string]struct{}{realRoot: {}}
	var matched []string

	var walk func(dir string)
	walk = func(dir string) {
		entries, err := os.ReadDir(dir)
		if err != nil {
			return
		}
		for _, ent := range entries {
			full := filepath.Join(dir, ent.Name())
			if ent.IsDir() {
				walk(full)
				continue
			}
			if (ent.Type() & fs.ModeSymlink) != 0 {
				info, serr := os.Stat(full)
				if serr != nil {
					continue
				}
				if info.IsDir() {
					realDir, rerr := filepath.EvalSymlinks(full)
					if rerr != nil {
						continue
					}
					if _, seen := visitedDirs[realDir]; !seen {
						visitedDirs[realDir] = struct{}{}
						walk(full)
					}
					continue
				}
				if !info.Mode().IsRegular() {
					continue
				}
			}
			rel, rerr := filepath.Rel(prefix, full)
			if rerr != nil {
				rel = full
			}
			if muFsMatchDoubleStarSuffix(suffix, hasSlash, ent.Name(), filepath.ToSlash(rel)) {
				matched = append(matched, full)
			}
		}
	}

	walk(prefix)
	sort.Strings(matched)
	for _, m := range matched {
		add(m)
	}
}

func ExpandGlobs(patterns []string) []string {
	seen := make(map[string]struct{}, len(patterns)*4)
	out := make([]string, 0, len(patterns)*4)
	add := func(p string) {
		if _, ok := seen[p]; !ok {
			seen[p] = struct{}{}
			out = append(out, p)
		}
	}
	for _, pat := range patterns {
		if !strings.ContainsAny(pat, "*?[") {
			add(pat)
			continue
		}
		if idx := strings.Index(pat, "**"); idx >= 0 {
			muFsExpandDoubleStarGlob(pat, idx, add)
			continue
		}
		if matches, err := filepath.Glob(pat); err == nil {
			sort.Strings(matches)
			for _, m := range matches {
				add(m)
			}
		}
	}
	return out
}

type MuFsFastSpagoResult struct {
	CensorWarnings []string
	Files          []string
	Ok             bool
	PackageDirs    []string
}

type fastSpagoDisk struct {
	Schema         int      `json:"schema"`
	ScopeKey       string   `json:"scopeKey"`
	IncludeTests   bool     `json:"includeTests"`
	PackageName    string   `json:"packageName"`
	YamlStamp      string   `json:"yamlStamp"`
	LockStamp      string   `json:"lockStamp"`
	PackageDirs    []string `json:"packageDirs"`
	CensorWarnings []string `json:"censorWarnings"`
	Files          []string `json:"files"`
}

func muFsFileStampToken(p string) string {
	info, err := os.Stat(p)
	if err != nil || !info.Mode().IsRegular() {
		return ""
	}
	return strconv.FormatInt(info.Size(), 10) + ":" + strconv.FormatInt(info.ModTime().UnixNano(), 10)
}

func TryFastSpagoScope(cachePath, scopePath, scopeKey, spagoYaml, spagoLock string, includeTests bool, pkgName string) MuFsFastSpagoResult {
	empty := MuFsFastSpagoResult{
		CensorWarnings: []string{},
		Files:          []string{},
		Ok:             false,
		PackageDirs:    []string{},
	}
	if scopeKey == "" {
		return empty
	}
	scopeBytes, err := os.ReadFile(scopePath)
	if err != nil || string(scopeBytes) != scopeKey {
		return empty
	}
	raw, err := os.ReadFile(cachePath)
	if err != nil {
		return empty
	}
	var disk fastSpagoDisk
	if json.Unmarshal(raw, &disk) != nil || disk.Schema != 1 || disk.ScopeKey != scopeKey ||
		disk.IncludeTests != includeTests || disk.PackageName != pkgName || len(disk.Files) == 0 {
		return empty
	}
	yStamp := muFsFileStampToken(spagoYaml)
	lStamp := muFsFileStampToken(spagoLock)
	if yStamp == "" || lStamp == "" || yStamp != disk.YamlStamp || lStamp != disk.LockStamp {
		return empty
	}
	if disk.PackageDirs == nil {
		disk.PackageDirs = []string{}
	}
	if disk.CensorWarnings == nil {
		disk.CensorWarnings = []string{}
	}
	return MuFsFastSpagoResult{
		CensorWarnings: disk.CensorWarnings,
		Files:          disk.Files,
		Ok:             true,
		PackageDirs:    disk.PackageDirs,
	}
}

func SaveFastSpagoScope(cachePath, scopeKey, spagoYaml, spagoLock string, includeTests bool, pkgName string, packageDirs, censorWarnings, files []string) MuFsWriteResult {
	if scopeKey == "" || len(files) == 0 {
		return MuFsWriteResult{Ok: true, Error: ""}
	}
	yStamp := muFsFileStampToken(spagoYaml)
	lStamp := muFsFileStampToken(spagoLock)
	if yStamp == "" || lStamp == "" {
		return MuFsWriteResult{Ok: true, Error: ""}
	}
	disk := fastSpagoDisk{
		Schema:         1,
		ScopeKey:       scopeKey,
		IncludeTests:   includeTests,
		PackageName:    pkgName,
		YamlStamp:      yStamp,
		LockStamp:      lStamp,
		PackageDirs:    packageDirs,
		CensorWarnings: censorWarnings,
		Files:          files,
	}
	raw, err := json.Marshal(disk)
	if err != nil {
		return MuFsWriteResult{Ok: false, Error: err.Error()}
	}
	_ = os.MkdirAll(filepath.Dir(cachePath), 0o755)
	if err := os.WriteFile(cachePath, raw, 0o644); err != nil {
		return MuFsWriteResult{Ok: false, Error: err.Error()}
	}
	return MuFsWriteResult{Ok: true, Error: ""}
}

type MuLock struct {
	mu sync.Mutex
}

func NewMuLock() *MuLock {
	return &MuLock{}
}

func WithMuLockImpl(l *MuLock, action gopurs_runtime.Value) func() gopurs_runtime.Value {
	return func() gopurs_runtime.Value {
		l.mu.Lock()
		defer l.mu.Unlock()
		eff := gopurs_runtime.Apply(action, gopurs_runtime.Value{})
		return gopurs_runtime.Apply(eff, gopurs_runtime.Value{})
	}
}
