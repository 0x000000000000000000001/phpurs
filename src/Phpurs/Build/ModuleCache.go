package Phpurs_Build_ModuleCache

// Native Go host uses the sectioned v2 observation-driven disk cache
// (`Phpurs.Build.NativeCache` / `Phpurs.Build.CacheBin`) instead of the v1
// JS module-state store.
func PersistentCacheSupported() bool {
	return false
}

func NativeCacheSupported() bool {
	return true
}

func LoadModuleStateImpl[A, B any](_ A, nothing B, _ string, _ string, _ string) func() B {
	return func() B {
		return nothing
	}
}

func SaveModuleStateImpl(_ string, _ string, _ any) bool {
	return false
}
