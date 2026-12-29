package Phpurs_Printer_ModuleScan

import "strings"

func RawLen(s string) int64 {
	return int64(len(s))
}

func RawCodeAt(s string, i int64) int64 {
	if i < 0 || i >= int64(len(s)) {
		return -1
	}
	return int64(s[i])
}

func RawIndexOfByte(s string, needle int64, start int64) int64 {
	if start < 0 {
		start = 0
	}
	if start >= int64(len(s)) || needle < 0 || needle > 255 {
		return -1
	}
	rel := strings.IndexByte(s[start:], byte(needle))
	if rel < 0 {
		return -1
	}
	return start + int64(rel)
}

func RawSlice(s string, start int64, end int64) string {
	n := int64(len(s))
	if start < 0 {
		start = 0
	}
	if end > n {
		end = n
	}
	if start >= end {
		return ""
	}
	return s[start:end]
}
