package Phpurs_Printer_Names

import "strings"

func SafeNameImpl(s string) string {
	var b strings.Builder
	b.Grow(len(s))
	for _, r := range s {
		switch r {
		case '\'':
			b.WriteString("quote")
		case '"':
			b.WriteString("dquote")
		case '$':
			b.WriteString("dollar")
		case '\\':
			b.WriteString("bslash")
		case '/':
			b.WriteString("slash")
		default:
			b.WriteRune(r)
		}
	}
	return b.String()
}

func SafeFuncNameImpl(s string) string {
	var b strings.Builder
	b.Grow(len(s) + 8)
	for _, r := range s {
		if r >= 'A' && r <= 'Z' {
			b.WriteString("maj")
			b.WriteRune(r)
		} else {
			switch r {
			case '\'':
				b.WriteString("quote")
			case '"':
				b.WriteString("dquote")
			case '$':
				b.WriteString("dollar")
			case '\\':
				b.WriteString("bslash")
			case '/':
				b.WriteString("slash")
			default:
				b.WriteRune(r)
			}
		}
	}
	return b.String()
}
