package Phpurs_PhpAst_Names

import "strings"

func mangleIdent(s string, escapeUpper bool) string {
	needsEscape := false
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (escapeUpper && c >= 'A' && c <= 'Z') || c == '\'' || c == '"' || c == '$' || c == '\\' || c == '/' {
			needsEscape = true
			break
		}
	}
	if !needsEscape {
		return s
	}
	var b strings.Builder
	b.Grow(len(s) + 8)
	for _, r := range s {
		if escapeUpper && r >= 'A' && r <= 'Z' {
			b.WriteString("maj")
			b.WriteRune(r)
			continue
		}
		switch r {
		case '\'':
			b.WriteString("__prime__")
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

func SafeName(s string) string {
	return mangleIdent(s, false)
}

func SafeFuncName(s string) string {
	return mangleIdent(s, true)
}
