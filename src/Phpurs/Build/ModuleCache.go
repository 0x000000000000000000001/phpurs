package Phpurs_Build_ModuleCache

import "gopurs/output/gopurs_runtime"

// Native Go host uses the sectioned v2 observation-driven disk cache
// (`Phpurs.Build.NativeCache` / `Phpurs.Build.CacheBin`).
func PersistentCacheSupported() bool {
	return true
}

func NativeCacheSupported() bool {
	return true
}

func LoadModuleStateImpl(_ gopurs_runtime.Value, nothing gopurs_runtime.Value, _ string, _ string, _ string) func() gopurs_runtime.Value {
	return func() gopurs_runtime.Value {
		return nothing
	}
}

func SaveModuleStateImpl(_ string, _ string, _ gopurs_runtime.Value) bool {
	return false
}
