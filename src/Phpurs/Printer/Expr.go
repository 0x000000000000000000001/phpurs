package Phpurs_Printer_Expr

import (
	"strconv"
	"strings"
)

func ShowInt32Impl(i int64) string {
	return strconv.FormatInt(int64(int32(i)), 10)
}

// EscapePhpStringImpl escapes characters special inside PHP double-quoted
// literals. Go strings are UTF-8, so lone UTF-16 surrogates never appear as
// decoded runes (unlike Expr.js, which encodes unpaired UTF-16 surrogates).
func EscapePhpStringImpl(s string) string {
	var out strings.Builder
	out.Grow(len(s))
	for _, r := range s {
		switch r {
		case '"':
			out.WriteString(`\"`)
		case '\\':
			out.WriteString(`\\`)
		case '$':
			out.WriteString(`\$`)
		default:
			out.WriteRune(r)
		}
	}
	return out.String()
}
