package Phpurs_Printer_Expr

import (
	"strconv"
	"strings"
)

func ShowInt32Impl(i int64) string {
	return strconv.FormatInt(int64(int32(i)), 10)
}

// EscapePhpStringImpl escapes characters special inside PHP double-quoted
// literals, preserving WTF-8 encoded lone UTF-16 surrogates as \xHH\xHH\xHH
// bytes (matching Expr.js).
func EscapePhpStringImpl(s string) string {
	var out strings.Builder
	out.Grow(len(s))
	const hexChars = "0123456789ABCDEF"
	for i := 0; i < len(s); i++ {
		b := s[i]
		switch b {
		case '"':
			out.WriteString(`\"`)
		case '\\':
			out.WriteString(`\\`)
		case '$':
			out.WriteString(`\$`)
		default:
			if b == 0xED && i+2 < len(s) && s[i+1] >= 0xA0 && s[i+1] <= 0xBF && (s[i+2]&0xC0) == 0x80 {
				for j := 0; j < 3; j++ {
					x := s[i+j]
					out.WriteString(`\x`)
					out.WriteByte(hexChars[x>>4])
					out.WriteByte(hexChars[x&0x0F])
				}
				i += 2
			} else {
				out.WriteByte(b)
			}
		}
	}
	return out.String()
}
