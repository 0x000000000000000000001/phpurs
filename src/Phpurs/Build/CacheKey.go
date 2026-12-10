package Phpurs_Build_CacheKey

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"path/filepath"
	"sort"
)

type PhpursToolchain struct {
	Arch          string
	Backend       string
	NodeVersion   string
	PboVersion    string
	PhpursVersion string
	Platform      string
	V8Version     string
}

type PhpursOptionsImpl struct {
	AutoloadPath *string
	Cwd          string
	DevMode      bool
	EmitBundle   bool
	EmitModules  bool
	FfiRoots     []string
	MainModule   *string
	OutputDir    string
	RewriteLimit int64
}

type PhpursPlanContext struct {
	Directives string
	Options    PhpursOptionsImpl
	Toolchain  PhpursToolchain
}

type PhpursForeignImpl struct {
	Content *string
	Kind    string
	Path    *string
}

type PhpursModuleInputImpl struct {
	CoreFn       string
	Dependencies []string
	ForeignInput PhpursForeignImpl
	Name         string
}

type PhpursModuleKey struct {
	Key  string
	Name string
}

type PhpursKeyPlan struct {
	Context string
	Key     string
	Modules []PhpursModuleKey
}

func phpursCKNullableStr(v *string) any {
	if v != nil {
		return *v
	}
	return nil
}

func phpursCKHash(tag string, fields ...any) string {
	arr := make([]any, 0, 3+len(fields))
	arr = append(arr, "phpurs/module-cache-key", 1, tag)
	arr = append(arr, fields...)
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(arr)
	b := bytes.TrimSuffix(buf.Bytes(), []byte("\n"))
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

func phpursValidatePlanInputs(cwd string, modules []PhpursModuleInputImpl) ([]string, [][]string, string) {
	if !filepath.IsAbs(cwd) {
		return nil, nil, "Cache keys require an absolute working directory"
	}
	names := make(map[string]int, len(modules))
	modNames := make([]string, len(modules))
	for i, m := range modules {
		if m.Name == "" {
			return nil, nil, "Empty or duplicate cache module: " + m.Name
		}
		if _, dup := names[m.Name]; dup {
			return nil, nil, "Empty or duplicate cache module: " + m.Name
		}
		names[m.Name] = i
		modNames[i] = m.Name
	}
	depsSorted := make([][]string, len(modules))
	for i, m := range modules {
		seen := make(map[string]struct{}, len(m.Dependencies))
		ds := make([]string, 0, len(m.Dependencies))
		for _, d := range m.Dependencies {
			if d == m.Name {
				continue
			}
			if _, ok := seen[d]; ok {
				continue
			}
			seen[d] = struct{}{}
			ds = append(ds, d)
		}
		sort.Strings(ds)
		for _, d := range ds {
			if depIdx, ok := names[d]; ok && depIdx >= i {
				return nil, nil, "Cache dependency " + d + " must precede " + m.Name
			}
		}
		depsSorted[i] = ds
	}
	return modNames, depsSorted, ""
}

func PlanKeysImpl[R any](left func(string) R, right func(PhpursKeyPlan) R, ctx PhpursPlanContext, modules []PhpursModuleInputImpl) R {
	o := ctx.Options
	t := ctx.Toolchain
	modNames, depsSorted, errMsg := phpursValidatePlanInputs(o.Cwd, modules)
	if errMsg != "" {
		return left(errMsg)
	}

	ffiRoots := o.FfiRoots
	if ffiRoots == nil {
		ffiRoots = []string{}
	}
	contextKey := phpursCKHash(
		"context",
		[]any{t.PhpursVersion, t.PboVersion, t.Backend, t.NodeVersion, t.V8Version, t.Platform, t.Arch},
		[]any{o.Cwd, o.OutputDir, ffiRoots, o.EmitModules, o.EmitBundle, phpursCKNullableStr(o.MainModule), phpursCKNullableStr(o.AutoloadPath), o.RewriteLimit, o.DevMode},
		ctx.Directives,
		modNames,
	)
	prefix := phpursCKHash("prefix-start", contextKey)
	completed := make(map[string]string, len(modules))
	keyVals := make([]PhpursModuleKey, len(modules))
	for i, m := range modules {
		ffi := m.ForeignInput
		localKey := phpursCKHash("input", m.Name, m.CoreFn, []any{ffi.Kind, phpursCKNullableStr(ffi.Path), phpursCKNullableStr(ffi.Content)})
		depPairs := make([]any, len(depsSorted[i]))
		for j, d := range depsSorted[i] {
			if prev, ok := completed[d]; ok {
				depPairs[j] = []any{d, prev}
			} else {
				depPairs[j] = []any{d, nil}
			}
		}
		modKey := phpursCKHash("module", contextKey, localKey, prefix, depPairs)
		completed[m.Name] = modKey
		prefix = phpursCKHash("prefix-step", prefix, m.Name, modKey)
		keyVals[i] = PhpursModuleKey{Key: modKey, Name: m.Name}
	}
	planKey := phpursCKHash("plan", contextKey, prefix)
	return right(PhpursKeyPlan{
		Context: contextKey,
		Key:     planKey,
		Modules: keyVals,
	})
}
