// Conservative HTML hand-off sanitizer. MiMail never renders message HTML in
// its own UI; it writes a sanitized document and opens it in the user's browser.
// The allowlist is intentionally small and drops all scripting, forms, frames,
// remote resources, styles, and event-handler attributes.
package htmlsafe

import "core:fmt"
import "core:strings"

@(private="file")
ALLOWED := [?]string{
	"p", "div", "br", "span", "b", "strong", "i", "em", "u", "s", "small",
	"ul", "ol", "li", "blockquote", "pre", "code", "hr",
	"h1", "h2", "h3", "h4", "h5", "h6",
	"table", "thead", "tbody", "tfoot", "tr", "td", "th", "caption",
	"a", "img",
}

@(private="file")
DANGEROUS := [?]string{
	"script", "style", "iframe", "frame", "frameset", "object", "embed",
	"form", "input", "button", "textarea", "select", "option", "meta",
	"link", "base", "svg", "math", "video", "audio", "source", "track",
}

@(private="file")
VOID := [?]string{"br", "hr", "img"}

@(private="file")
is_allowed :: proc(name: string) -> bool {
	for item in ALLOWED do if strings.equal_fold(name, item) do return true
	return false
}

@(private="file")
is_dangerous :: proc(name: string) -> bool {
	for item in DANGEROUS do if strings.equal_fold(name, item) do return true
	return false
}

@(private="file")
is_void :: proc(name: string) -> bool {
	for item in VOID do if strings.equal_fold(name, item) do return true
	return false
}

@(private="file")
write_escaped :: proc(b: ^strings.Builder, text: string) {
	for c in text {
		switch c {
		case '&': strings.write_string(b, "&amp;")
		case '<': strings.write_string(b, "&lt;")
		case '>': strings.write_string(b, "&gt;")
		case '"': strings.write_string(b, "&quot;")
		case: strings.write_rune(b, c)
		}
	}
}

@(private="file")
tag_end :: proc(input: string, start: int) -> int {
	in_quote: u8 = 0
	for i := start; i < len(input); i += 1 {
		c := input[i]
		if in_quote != 0 {
			if c == in_quote do in_quote = 0
			continue
		}
		if c == '"' || c == '\'' {
			in_quote = c
			continue
		}
		if c == '>' do return i
	}
	return -1
}

@(private="file")
tag_name :: proc(inner: string) -> (name: string, rest: string, closing: bool, self_closing: bool) {
	s := strings.trim_space(inner)
	if strings.has_prefix(s, "/") {
		closing = true
		s = strings.trim_space(s[1:])
	}
	end := 0
	for end < len(s) {
		c := s[end]
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '/' do break
		end += 1
	}
	name = s[:end]
	rest = strings.trim_space(s[end:])
	self_closing = strings.has_suffix(rest, "/")
	return
}

@(private="file")
attr_value :: proc(attrs, key: string) -> string {
	i := 0
	for i < len(attrs) {
		for i < len(attrs) && (attrs[i] == ' ' || attrs[i] == '\t' || attrs[i] == '\r' || attrs[i] == '\n') do i += 1
		start := i
		for i < len(attrs) && attrs[i] != '=' && attrs[i] != ' ' && attrs[i] != '\t' && attrs[i] != '\r' && attrs[i] != '\n' && attrs[i] != '/' do i += 1
		name := attrs[start:i]
		for i < len(attrs) && (attrs[i] == ' ' || attrs[i] == '\t') do i += 1
		if i >= len(attrs) || attrs[i] != '=' {
			if strings.equal_fold(name, key) do return "true"
			continue
		}
		i += 1
		for i < len(attrs) && (attrs[i] == ' ' || attrs[i] == '\t') do i += 1
		value := ""
		if i < len(attrs) && (attrs[i] == '"' || attrs[i] == '\'') {
			quote := attrs[i]
			i += 1
			vs := i
			for i < len(attrs) && attrs[i] != quote do i += 1
			value = attrs[vs:i]
			if i < len(attrs) do i += 1
		} else {
			vs := i
			for i < len(attrs) && attrs[i] != ' ' && attrs[i] != '\t' && attrs[i] != '\r' && attrs[i] != '\n' do i += 1
			value = attrs[vs:i]
		}
		if strings.equal_fold(name, key) do return value
	}
	return ""
}

@(private="file")
safe_url :: proc(value: string, allow_mailto: bool) -> bool {
	v := strings.to_lower(strings.trim_space(value))
	defer delete(v)
	if strings.has_prefix(v, "http://") || strings.has_prefix(v, "https://") do return true
	if allow_mailto && strings.has_prefix(v, "mailto:") do return true
	return false
}

sanitize :: proc(input: string) -> string {
	out := strings.builder_make()
	i := 0
	for i < len(input) {
		lt := strings.index_byte(input[i:], '<')
		if lt < 0 {
			write_escaped(&out, input[i:])
			break
		}
		lt += i
		write_escaped(&out, input[i:lt])
		if strings.has_prefix(input[lt:], "<!--") {
			end := strings.index(input[lt + 4:], "-->")
			if end < 0 do break
			i = lt + 4 + end + 3
			continue
		}
		end := tag_end(input, lt + 1)
		if end < 0 {
			write_escaped(&out, input[lt:])
			break
		}
		inner := input[lt + 1:end]
		name, rest, closing, self_closing := tag_name(inner)
		if len(name) == 0 {
			i = end + 1
			continue
		}
		if is_dangerous(name) {
			if !closing && !self_closing {
				needle := fmt.tprintf("</%s", name)
				lower_tail := strings.to_lower(input[end + 1:])
				close_at := strings.index(lower_tail, needle)
				delete(lower_tail)
				if close_at < 0 {
					// Malformed mail sometimes omits the closing tag. Drop the
					// opening tag and keep scanning; otherwise a missing </style>
					// would erase the entire body after it.
					i = end + 1
					continue
				}
				close_abs := end + 1 + close_at
				close_end := tag_end(input, close_abs + 1)
				if close_end < 0 do break
				i = close_end + 1
			} else {
				i = end + 1
			}
			continue
		}
		if !is_allowed(name) {
			i = end + 1
			continue
		}
		if closing {
			if !is_void(name) {
				strings.write_string(&out, "</")
				strings.write_string(&out, name)
				strings.write_byte(&out, '>')
			}
			i = end + 1
			continue
		}
		strings.write_byte(&out, '<')
		strings.write_string(&out, name)
		switch name {
		case "a":
			href := attr_value(rest, "href")
			if safe_url(href, true) {
				strings.write_string(&out, ` href="`)
				write_escaped(&out, href)
				strings.write_string(&out, `" rel="noreferrer noopener"`)
			}
			title := attr_value(rest, "title")
			if len(title) > 0 {
				strings.write_string(&out, ` title="`)
				write_escaped(&out, title)
				strings.write_byte(&out, '"')
			}
		case "img":
			src := attr_value(rest, "src")
			lower_src := strings.to_lower(strings.trim_space(src))
			is_safe_src := strings.has_prefix(lower_src, "data:image/")
			delete(lower_src)
			if is_safe_src {
				strings.write_string(&out, ` src="`)
				write_escaped(&out, src)
				strings.write_byte(&out, '"')
			}
			alt := attr_value(rest, "alt")
			if len(alt) > 0 {
				strings.write_string(&out, ` alt="`)
				write_escaped(&out, alt)
				strings.write_byte(&out, '"')
			}
		case "td", "th":
			for key in ([]string{"colspan", "rowspan"}) {
				value := attr_value(rest, key)
				if len(value) > 0 {
					valid := true
					for c in value do if c < '0' || c > '9' do valid = false
					if valid {
						strings.write_string(&out, " ")
						strings.write_string(&out, key)
						strings.write_string(&out, `="`)
						write_escaped(&out, value)
						strings.write_byte(&out, '"')
					}
				}
			}
		}
		if self_closing || is_void(name) {
			strings.write_string(&out, " />")
		} else {
			strings.write_byte(&out, '>')
		}
		i = end + 1
	}
	return strings.to_string(out)
}

has_visible_content :: proc(html: string) -> bool {
	i := 0
	for i < len(html) {
		if strings.has_prefix(html[i:], "<!--") {
			end := strings.index(html[i + 4:], "-->")
			if end < 0 do return false
			i += 4 + end + 3
			continue
		}
		if html[i] == '<' {
			head := html[i:min(len(html), i + 4)]
			lower_head := strings.to_lower(head)
			is_img := strings.has_prefix(lower_head, "<img")
			delete(lower_head)
			if is_img do return true
			end := tag_end(html, i + 1)
			if end < 0 do return false
			i = end + 1
			continue
		}
		c := html[i]
		if c != ' ' && c != '\t' && c != '\r' && c != '\n' && c != '&' do return true
		i += 1
	}
	return false
}

has_visible_text :: proc(html: string) -> bool {
	i := 0
	for i < len(html) {
		if strings.has_prefix(html[i:], "<!--") {
			end := strings.index(html[i + 4:], "-->")
			if end < 0 do return false
			i += 4 + end + 3
			continue
		}
		if html[i] == '<' {
			end := tag_end(html, i + 1)
			if end < 0 do return false
			i = end + 1
			continue
		}
		c := html[i]
		if c != ' ' && c != '\t' && c != '\r' && c != '\n' && c != '&' do return true
		i += 1
	}
	return false
}

plain_text_html :: proc(text: string) -> string {
	out := strings.builder_make()
	start := 0
	for i := 0; i < len(text); i += 1 {
		if text[i] == '\n' {
			write_escaped(&out, text[start:i])
			strings.write_string(&out, "<br>\n")
			start = i + 1
		}
	}
	write_escaped(&out, text[start:])
	return strings.to_string(out)
}

wrap_document :: proc(body, title: string) -> string {
	out := strings.builder_make()
	strings.write_string(&out, `<!doctype html>
<html><head><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'">
<meta name="referrer" content="no-referrer">
<title>`)
	write_escaped(&out, title)
	strings.write_string(&out, `</title>
<style>body{font:14px/1.55 system-ui,sans-serif;max-width:900px;margin:32px auto;padding:0 20px;color:#1d1f21;background:#fff}img{max-width:100%;height:auto}pre{overflow:auto;background:#f4f5f6;padding:10px}blockquote{border-left:3px solid #bbb;margin-left:0;padding-left:12px;color:#555}</style>
</head><body>`)
	strings.write_string(&out, body)
	strings.write_string(&out, `</body></html>`)
	return strings.to_string(out)
}
