package Phpurs_Build_PackagePaths

import (
	"gopurs/output/gopurs_runtime"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

type PackagePathsInput struct {
	FfiDir      gopurs_runtime.Value
	ModulePaths []string
}

type PackagePathsResult struct {
	ComposerRoots []string
	FfiRoots      []string
}

var phpursPkgSrcRe = regexp.MustCompile(`^(.*?)/(?:src|test)/`)

func phpursIsDir(p string) bool {
	info, err := os.Stat(p)
	return err == nil && info.IsDir()
}

func phpursScanSpagoRoot(spagoDir string, isDotSpago bool, scanDirs []string) []string {
	if !phpursIsDir(spagoDir) {
		return scanDirs
	}
	pkgs, err := os.ReadDir(spagoDir)
	if err != nil {
		return scanDirs
	}
	for _, pkg := range pkgs {
		pkgDir := filepath.Join(spagoDir, pkg.Name())
		if !phpursIsDir(pkgDir) {
			continue
		}
		if isDotSpago && pkg.Name() == "p" {
			entries, err := os.ReadDir(pkgDir)
			if err != nil {
				continue
			}
			for _, ent := range entries {
				entDir := filepath.Join(pkgDir, ent.Name())
				if phpursIsDir(entDir) {
					scanDirs = append(scanDirs, entDir)
				}
			}
			continue
		}
		hasVersion := false
		if subdirs, err := os.ReadDir(pkgDir); err == nil {
			for _, sub := range subdirs {
				if strings.HasPrefix(sub.Name(), "v") {
					vDir := filepath.Join(pkgDir, sub.Name())
					if phpursIsDir(vDir) {
						scanDirs = append(scanDirs, vDir)
						hasVersion = true
					}
				}
			}
		}
		if !hasVersion {
			scanDirs = append(scanDirs, pkgDir)
		}
	}
	return scanDirs
}

func phpursGetScanDirs(rootDir string, ffiDir string) []string {
	var scanDirs []string
	type spagoRoot struct {
		dir        string
		isDotSpago bool
	}
	spagoDirs := []spagoRoot{
		{dir: filepath.Join(rootDir, ".spago"), isDotSpago: true},
		{dir: filepath.Join(rootDir, "spago.d"), isDotSpago: false},
	}
	for _, sr := range spagoDirs {
		scanDirs = phpursScanSpagoRoot(sr.dir, sr.isDotSpago, scanDirs)
	}
	if ffiDir != "" {
		if filepath.IsAbs(ffiDir) {
			scanDirs = append(scanDirs, filepath.Clean(ffiDir))
		} else {
			scanDirs = append(scanDirs, filepath.Join(rootDir, ffiDir))
		}
	}
	return scanDirs
}

func phpursDedupStrings(xs []string) []string {
	seen := make(map[string]struct{}, len(xs))
	out := make([]string, 0, len(xs))
	for _, x := range xs {
		if _, ok := seen[x]; ok {
			continue
		}
		seen[x] = struct{}{}
		out = append(out, x)
	}
	return out
}

func phpursAbsOrClean(p string) string {
	if abs, err := filepath.Abs(p); err == nil {
		return abs
	}
	return filepath.Clean(p)
}

func phpursSiblingRoots(rootDir string) []string {
	var siblingRoots []string
	parent := filepath.Dir(rootDir)
	resolvedRoot := phpursAbsOrClean(rootDir)
	entries, err := os.ReadDir(parent)
	if err != nil {
		return siblingRoots
	}
	for _, ent := range entries {
		if !strings.HasPrefix(ent.Name(), "phpurs-") {
			continue
		}
		cand := phpursAbsOrClean(filepath.Join(parent, ent.Name()))
		if cand == resolvedRoot {
			continue
		}
		if _, err := os.Stat(filepath.Join(cand, "spago.yaml")); err != nil {
			continue
		}
		if phpursIsDir(cand) {
			siblingRoots = append(siblingRoots, cand)
		}
	}
	return siblingRoots
}

func phpursModuleComposerRoots(rootDir string, scanDirs []string, modulePaths []string) []string {
	composerList := make([]string, 0, len(scanDirs)+len(modulePaths))
	composerList = append(composerList, scanDirs...)
	for _, mp := range modulePaths {
		if mp == "" {
			continue
		}
		var base string
		if m := phpursPkgSrcRe.FindStringSubmatch(mp); m != nil {
			base = m[1]
		} else {
			base = filepath.Dir(mp)
		}
		if !filepath.IsAbs(base) {
			base = filepath.Join(rootDir, base)
		}
		composerList = append(composerList, filepath.Clean(base))
	}
	return phpursDedupStrings(composerList)
}

func ResolvePackagePathsImpl(input PackagePathsInput) PackagePathsResult {
	rootDir, err := os.Getwd()
	if err != nil {
		panic(err)
	}
	ffiDir := ""
	if input.FfiDir.Type == gopurs_runtime.TypeString {
		ffiDir = input.FfiDir.StrVal()
	}
	scanDirs := phpursGetScanDirs(rootDir, ffiDir)
	siblingRoots := phpursSiblingRoots(rootDir)

	ffiList := make([]string, 0, len(siblingRoots)+len(scanDirs)+1)
	ffiList = append(ffiList, siblingRoots...)
	ffiList = append(ffiList, scanDirs...)
	ffiList = append(ffiList, rootDir)

	return PackagePathsResult{
		FfiRoots:      phpursDedupStrings(ffiList),
		ComposerRoots: phpursModuleComposerRoots(rootDir, scanDirs, input.ModulePaths),
	}
}

func FindForeignFileImpl(roots []string, moduleName string, modulePath string) func() gopurs_runtime.Value {
	return func() gopurs_runtime.Value {
		seen := map[string]struct{}{}
		exists := func(cand string) bool {
			abs := phpursAbsOrClean(cand)
			if _, ok := seen[abs]; ok {
				return false
			}
			seen[abs] = struct{}{}
			_, err := os.Stat(cand)
			return err == nil
		}

		if modulePath != "" {
			adj := modulePath
			if base, ok := strings.CutSuffix(adj, ".purs"); ok {
				adj = base + ".php"
			}
			if exists(adj) {
				return gopurs_runtime.Str(adj)
			}
		}

		parts := strings.Split(moduleName, ".")
		for _, root := range roots {
			relParts := append([]string{root, "src"}, parts...)
			cands := []string{
				filepath.Join(relParts...) + ".php",
				filepath.Join(root, "src", moduleName+".php"),
				filepath.Join(root, moduleName+".php"),
			}
			for _, cand := range cands {
				if exists(cand) {
					return gopurs_runtime.Str(cand)
				}
			}
		}
		return gopurs_runtime.Any(nil)
	}
}
