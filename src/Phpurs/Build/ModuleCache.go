package Phpurs_Build_ModuleCache

import "gopurs/output/gopurs_runtime"

// V1 Go host: optional module-state cache is a safe miss; incremental frontend
// caching is handled in-memory by embedded mu (.mu-cache).
func PersistentCacheSupported() bool {
	return false
}

func LoadModuleStateImpl(_ gopurs_runtime.Value, nothing gopurs_runtime.Value, _ string, _ string, _ string) func() gopurs_runtime.Value {
	return func() gopurs_runtime.Value {
		return nothing
	}
}

func SaveModuleStateImpl(_ string, _ string, _ gopurs_runtime.Value) bool {
	return false
}
