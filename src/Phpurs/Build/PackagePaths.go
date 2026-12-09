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

func phpursGetScanDirs(rootDir string, ffiDir string) []string {
	var scanDirs []string
	spagoDirs := []string{
		filepath.Join(rootDir, ".spago"),
		filepath.Join(rootDir, "spago.d"),
		filepath.Join(rootDir, "bak/spago.d/php/p"),
	}
	for _, spagoDir := range spagoDirs {
		info, err := os.Stat(spagoDir)
		if err != nil || !info.IsDir() {
			continue
		}
		pkgs, err := os.ReadDir(spagoDir)
		if err != nil {
			continue
		}
		for _, pkg := range pkgs {
			pkgDir := filepath.Join(spagoDir, pkg.Name())
			pInfo, err := os.Stat(pkgDir)
			if err != nil || !pInfo.IsDir() {
				continue
			}
			hasVersion := false
			subdirs, err := os.ReadDir(pkgDir)
			if err == nil {
				for _, sub := range subdirs {
					if strings.HasPrefix(sub.Name(), "v") {
						vDir := filepath.Join(pkgDir, sub.Name())
						if vInfo, err := os.Stat(vDir); err == nil && vInfo.IsDir() {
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

	var siblingRoots []string
	parent := filepath.Dir(rootDir)
	resolvedRoot, _ := filepath.Abs(rootDir)
	if entries, err := os.ReadDir(parent); err == nil {
		for _, ent := range entries {
			if !strings.HasPrefix(ent.Name(), "phpurs-") {
				continue
			}
			cand, _ := filepath.Abs(filepath.Join(parent, ent.Name()))
			if cand == resolvedRoot {
				continue
			}
			if _, err := os.Stat(filepath.Join(cand, "spago.yaml")); err != nil {
				continue
			}
			if info, err := os.Stat(cand); err == nil && info.IsDir() {
				siblingRoots = append(siblingRoots, cand)
			}
		}
	}

	composerList := append([]string{}, scanDirs...)
	for _, mp := range input.ModulePaths {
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

	ffiList := make([]string, 0, len(siblingRoots)+len(scanDirs)+1)
	ffiList = append(ffiList, siblingRoots...)
	ffiList = append(ffiList, scanDirs...)
	ffiList = append(ffiList, rootDir)

	return PackagePathsResult{
		FfiRoots:      phpursDedupStrings(ffiList),
		ComposerRoots: phpursDedupStrings(composerList),
	}
}

func FindForeignFileImpl(roots []string, moduleName string, modulePath string) func() gopurs_runtime.Value {
	return func() gopurs_runtime.Value {
		seen := map[string]struct{}{}
		exists := func(cand string) bool {
			abs, err := filepath.Abs(cand)
			if err != nil {
				abs = cand
			}
			if _, ok := seen[abs]; ok {
				return false
			}
			seen[abs] = struct{}{}
			_, err = os.Stat(cand)
			return err == nil
		}

		if modulePath != "" {
			adj := modulePath
			if strings.HasSuffix(adj, ".purs") {
				adj = adj[:len(adj)-5] + ".php"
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
