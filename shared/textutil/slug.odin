// Stable identifiers for rules, policies, and GUI session names.
package textutil

import "core:strings"

// slugify lower-level identifier text: ASCII alphanumerics are kept, runs of
// other characters become one dash, and an empty result uses fallback.
// keep_ident preserves underscore and dash characters as-is.
slugify :: proc(value, fallback: string, keep_ident := false) -> string {
	b := strings.builder_make()
	last_dash := false
	for c in value {
		alnum := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
		if alnum || (keep_ident && (c == '_' || c == '-')) {
			strings.write_byte(&b, u8(c))
			last_dash = false
		} else if !last_dash && strings.builder_len(b) > 0 {
			strings.write_byte(&b, '-')
			last_dash = true
		}
	}
	out := strings.to_string(b)
	if len(out) == 0 {
		delete(out)
		return strings.clone(fallback)
	}
	return out
}
