package Phpurs_CodeGen_Pipeline

// RefEq compares two values for exact Go equality (including heap pointer
// identity for boxed records/ADTs).
func RefEq[A comparable](a, b A) bool {
	return a == b
}
