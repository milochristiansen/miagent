// Tolerant RFC822/MIME parsing for local ingest. Raw bytes remain the source
// of truth; this module only derives display/search fields. Malformed messages
// still produce a Mime_Message with parse_error set.
package mime

import "core:encoding/base64"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

Attachment_Part :: struct {
	filename:   string,
	mime:       string,
	content_id: string,
	data:       string,
	is_inline:  bool,
}

Mime_Message :: struct {
	subject:         string,
	from:            string,
	to:              string,
	cc:              string,
	date:            string,
	message_id:      string,
	in_reply_to:     string,
	references_:     string,
	body_text:       string,
	body_html:       string,
	has_html:        bool,
	has_attachments: bool,
	attachments:     [dynamic]Attachment_Part,
	parse_error:     string,
}

mime_message_destroy :: proc(m: ^Mime_Message) {
	delete(m.subject)
	delete(m.from)
	delete(m.to)
	delete(m.cc)
	delete(m.date)
	delete(m.message_id)
	delete(m.in_reply_to)
	delete(m.references_)
	delete(m.body_text)
	delete(m.body_html)
	for &a in m.attachments {
		delete(a.filename)
		delete(a.mime)
		delete(a.content_id)
		delete(a.data)
	}
	delete(m.attachments)
	delete(m.parse_error)
	m^ = {}
}

Header :: struct {
	key:   string,
	value: string,
}

Entity :: struct {
	headers: []Header,
	body:    string,
}

entity_destroy :: proc(e: ^Entity) {
	for &h in e.headers {
		delete(h.key)
		delete(h.value)
	}
	delete(e.headers)
	e^ = {}
}

header_get :: proc(headers: []Header, key: string) -> string {
	for h in headers {
		if strings.equal_fold(h.key, key) do return h.value
	}
	return ""
}

header_has :: proc(headers: []Header, key, needle: string) -> bool {
	return strings.contains(strings.to_lower(header_get(headers, key)), needle)
}

parse :: proc(raw: string) -> (out: Mime_Message) {
	root, ok := parse_entity(raw)
	defer entity_destroy(&root)
	if !ok {
		out.parse_error = strings.clone("message has no header/body separator")
	}

	out.subject = decode_header(header_get(root.headers, "subject"))
	out.from = decode_header(header_get(root.headers, "from"))
	out.to = decode_header(header_get(root.headers, "to"))
	out.cc = decode_header(header_get(root.headers, "cc"))
	out.date = strings.clone(header_get(root.headers, "date"))
	out.message_id = strings.clone(strings.trim_space(header_get(root.headers, "message-id")))
	out.in_reply_to = strings.clone(strings.trim_space(header_get(root.headers, "in-reply-to")))
	out.references_ = strings.clone(strings.trim_space(header_get(root.headers, "references")))

	plain_b := strings.builder_make()
	html_b := strings.builder_make()
	warnings := strings.builder_make()
	walk_entity(&root, &out, &plain_b, &html_b, &warnings, 0)

	out.body_text = strings.to_string(plain_b)
	out.body_html = strings.to_string(html_b)
	out.has_html = len(out.body_html) > 0
	if len(out.body_text) == 0 && out.has_html {
		out.body_text = html_to_text(out.body_html)
	}
	if strings.builder_len(warnings) > 0 {
		out.parse_error = strings.to_string(warnings)
	}
	return out
}

parse_entity :: proc(raw: string) -> (entity: Entity, ok: bool) {
	header_end := strings.index(raw, "\r\n\r\n")
	sep := 4
	if header_end < 0 {
		header_end = strings.index(raw, "\n\n")
		sep = 2
	}
	if header_end < 0 {
		// A headers-only fragment is still useful for subject/from.
		header_end = len(raw)
		sep = 0
		ok = false
	} else {
		ok = true
	}
	header_text := raw[:header_end]
	body_start := header_end + sep
	if body_start < len(raw) do entity.body = raw[body_start:]
	entity.headers = parse_headers(header_text)
	return entity, ok
}

parse_headers :: proc(text: string) -> []Header {
	lines := strings.split(text, "\n")
	defer delete(lines)
	out := make([dynamic]Header, 0, 16)
	current := -1
	for line in lines {
		l := strings.trim_suffix(line, "\r")
		if len(l) == 0 do continue
		if (l[0] == ' ' || l[0] == '\t') && current >= 0 {
			old := out[current].value
			out[current].value = fmt.aprintf("%s %s", old, strings.trim_space(l))
			delete(old)
			continue
		}
		colon := strings.index(l, ":")
		if colon <= 0 do continue
		append(&out, Header{
			key = strings.to_lower(strings.trim_space(l[:colon])),
			value = strings.clone(strings.trim_space(l[colon + 1:])),
		})
		current = len(out) - 1
	}
	return out[:]
}

walk_entity :: proc(
	e: ^Entity,
	out: ^Mime_Message,
	plain: ^strings.Builder,
	html: ^strings.Builder,
	warnings: ^strings.Builder,
	depth: int,
) {
	if depth > 20 {
		warn(warnings, "MIME nesting is too deep")
		return
	}

	content_type := strings.to_lower(header_get(e.headers, "content-type"))
	defer delete(content_type)
	disposition := strings.to_lower(header_get(e.headers, "content-disposition"))
	defer delete(disposition)
	filename := decode_header(content_type_param(header_get(e.headers, "content-disposition"), "filename"))
	defer delete(filename)
	if len(filename) == 0 {
		delete(filename)
		filename = decode_header(content_type_param(header_get(e.headers, "content-type"), "name"))
	}
	is_inline := strings.has_prefix(disposition, "inline")
	is_attachment := strings.has_prefix(disposition, "attachment") || len(filename) > 0

	if strings.has_prefix(content_type, "multipart/") {
		boundary := content_type_param(header_get(e.headers, "content-type"), "boundary")
		if len(boundary) == 0 {
			warn(warnings, "multipart message has no boundary")
			return
		}
		parts, closed := split_multipart(e.body, boundary)
		defer delete(parts)
		if !closed do warn(warnings, "multipart message has no closing boundary")
		for part in parts {
			child, child_ok := parse_entity(part)
			if !child_ok && len(child.headers) == 0 {
				// Some malformed parts have no blank line; treat the whole
				// fragment as text rather than dropping it.
				child.headers = make([]Header, 0)
				child.body = part
			}
			walk_entity(&child, out, plain, html, warnings, depth + 1)
			entity_destroy(&child)
		}
		return
	}

	if strings.has_prefix(content_type, "message/rfc822") {
		name := strings.clone("message.eml")
		append_attachment(out, name, "message/rfc822", header_get(e.headers, "content-id"), strings.clone(e.body), is_inline)
		return
	}

	is_text := strings.has_prefix(content_type, "text/plain") || strings.has_prefix(content_type, "text/html")
	if is_attachment || (!is_text && len(content_type) > 0) {
		decoded, decode_warning := decode_transfer(e.body, header_get(e.headers, "content-transfer-encoding"))
		if len(decode_warning) > 0 {
			warn(warnings, decode_warning)
			delete(decode_warning)
		}
		if len(filename) == 0 {
			delete(filename)
			filename = default_attachment_name(content_type, len(out.attachments))
		}
		append_attachment(out, filename, content_type, header_get(e.headers, "content-id"), decoded, is_inline)
		filename = ""
		return
	}

	decoded, decode_warning := decode_transfer(e.body, header_get(e.headers, "content-transfer-encoding"))
	if len(decode_warning) > 0 {
		warn(warnings, decode_warning)
		delete(decode_warning)
	}
	charset := content_type_param(header_get(e.headers, "content-type"), "charset")
	text, charset_warning := decode_charset(decoded, charset)
	delete(decoded)
	if len(charset_warning) > 0 {
		warn(warnings, charset_warning)
		delete(charset_warning)
	}

	if strings.has_prefix(content_type, "text/html") {
		if strings.builder_len(html^) > 0 do strings.write_string(html, "\n\n")
		strings.write_string(html, text)
	} else {
		if strings.builder_len(plain^) > 0 do strings.write_string(plain, "\n\n")
		strings.write_string(plain, text)
	}
	delete(text)
}

append_attachment :: proc(out: ^Mime_Message, filename, mime, content_id, data: string, is_inline: bool) {
	base_mime := mime
	if semi := strings.index_byte(base_mime, ';'); semi >= 0 do base_mime = strings.trim_space(base_mime[:semi])
	append(&out.attachments, Attachment_Part{
		filename = filename,
		mime = strings.clone(base_mime),
		content_id = strings.clone(strings.trim_space(content_id)),
		data = data,
		is_inline = is_inline,
	})
	out.has_attachments = true
}

default_attachment_name :: proc(mime: string, index: int) -> string {
	ext := ""
	if slash := strings.index_byte(mime, '/'); slash >= 0 {
		sub := mime[slash + 1:]
		if semi := strings.index_byte(sub, ';'); semi >= 0 do sub = sub[:semi]
		sub = strings.trim_space(sub)
		if len(sub) > 0 && len(sub) <= 16 {
			for c in sub do if !(c >= 'a' && c <= 'z') && !(c >= 'A' && c <= 'Z') && !(c >= '0' && c <= '9') do return fmt.aprintf("attachment-%d", index + 1)
			ext = sub
		}
	}
	if len(ext) == 0 do return fmt.aprintf("attachment-%d", index + 1)
	return fmt.aprintf("attachment-%d.%s", index + 1, ext)
}

warn :: proc(b: ^strings.Builder, message: string) {
	if strings.builder_len(b^) > 0 do strings.write_string(b, "; ")
	strings.write_string(b, message)
}

content_type :: proc(headers: []Header) -> string {
	return strings.to_lower(header_get(headers, "content-type"))
}

content_type_param :: proc(value, key: string) -> string {
	parts := strings.split(value, ";")
	defer delete(parts)
	for part, i in parts {
		if i == 0 do continue
		eq := strings.index(part, "=")
		if eq <= 0 do continue
		name := strings.trim_space(part[:eq])
		if !strings.equal_fold(name, key) do continue
		val := strings.trim_space(part[eq + 1:])
		if len(val) >= 2 && val[0] == '"' && val[len(val) - 1] == '"' {
			val = val[1:len(val) - 1]
		}
		return val
	}
	return ""
}

split_multipart :: proc(body, boundary: string) -> (parts: []string, closed: bool) {
	delimiter := fmt.tprintf("--%s", boundary)
	closing := fmt.tprintf("--%s--", boundary)
	out := make([dynamic]string, 0, 8)
	current := -1
	i := 0
	for i <= len(body) {
		line_start := i
		line_end := strings.index_byte(body[i:], '\n')
		next := len(body)
		if line_end >= 0 {
			line_end += i
			next = line_end + 1
		} else {
			line_end = len(body)
		}
		line := strings.trim_suffix(body[line_start:line_end], "\r")
		trimmed := strings.trim_space(line)
		if trimmed == delimiter || trimmed == closing {
			if current >= 0 {
				append(&out, trim_part(body[current:line_start]))
			}
			if trimmed == closing {
				closed = true
				break
			}
			current = next
		}
		if next >= len(body) do break
		i = next
	}
	if current >= 0 && current <= len(body) && !closed {
		// Keep an unterminated final part; the warning is emitted by the caller.
		append(&out, trim_part(body[current:]))
	}
	return out[:], closed
}

trim_part :: proc(part: string) -> string {
	p := part
	if strings.has_prefix(p, "\r\n") {
		p = p[2:]
	} else if strings.has_prefix(p, "\n") {
		p = p[1:]
	}
	if strings.has_suffix(p, "\r\n") {
		p = p[:len(p) - 2]
	} else if strings.has_suffix(p, "\n") {
		p = p[:len(p) - 1]
	}
	return p
}

decode_transfer :: proc(body, encoding: string) -> (text: string, warning: string) {
	enc := strings.to_lower(strings.trim_space(encoding))
	defer delete(enc)
	switch enc {
	case "", "7bit", "8bit", "binary":
		return strings.clone(body), ""
	case "base64":
		clean_b := strings.builder_make()
		for c in body {
			if c == '\r' || c == '\n' || c == ' ' || c == '\t' do continue
			strings.write_rune(&clean_b, c)
		}
		clean := strings.to_string(clean_b)
		defer delete(clean)
		decoded, err := base64.decode(clean)
		if err != base64.Decode_Error.None {
			delete(decoded)
			return strings.clone(body), "invalid base64 body"
		}
		text = strings.clone(string(decoded))
		delete(decoded)
		return text, ""
	case "quoted-printable":
		return quoted_printable_decode(body, false), ""
	case:
		return strings.clone(body), fmt.aprintf("unsupported transfer encoding %q", encoding)
	}
}

quoted_printable_decode :: proc(s: string, underscore_space: bool) -> string {
	b := strings.builder_make()
	i := 0
	for i < len(s) {
		c := s[i]
		if c == '=' {
			if i + 1 < len(s) && s[i + 1] == '\n' {
				i += 2
				continue
			}
			if i + 2 < len(s) && s[i + 1] == '\r' && s[i + 2] == '\n' {
				i += 3
				continue
			}
			if i + 2 < len(s) {
				hi, ok_hi := hex_value(s[i + 1])
				lo, ok_lo := hex_value(s[i + 2])
				if ok_hi && ok_lo {
					strings.write_byte(&b, hi * 16 + lo)
					i += 3
					continue
				}
			}
			strings.write_byte(&b, c)
			i += 1
		} else if c == '_' && underscore_space {
			strings.write_byte(&b, ' ')
			i += 1
		} else {
			strings.write_byte(&b, c)
			i += 1
		}
	}
	return strings.to_string(b)
}

hex_value :: proc(c: u8) -> (u8, bool) {
	switch {
	case c >= '0' && c <= '9': return c - '0', true
	case c >= 'a' && c <= 'f': return c - 'a' + 10, true
	case c >= 'A' && c <= 'F': return c - 'A' + 10, true
	}
	return 0, false
}

decode_charset :: proc(data, charset: string) -> (text: string, warning: string) {
	cs := strings.to_lower(strings.trim_space(charset))
	defer delete(cs)
	switch cs {
	case "", "utf-8", "utf8", "us-ascii", "ascii":
		return strings.clone(data), ""
	case "iso-8859-1", "latin1", "latin-1", "windows-1252", "cp1252":
		b := strings.builder_make()
		for i in 0 ..< len(data) {
			c := data[i]
			r := rune(c)
			if c >= 0x80 && c < 0xa0 {
				r = windows_1252(c)
			}
			strings.write_rune(&b, r)
		}
		return strings.to_string(b), ""
	case:
		return strings.clone(data), fmt.aprintf("unsupported charset %q", charset)
	}
}

windows_1252 :: proc(c: u8) -> rune {
	switch c {
	case 0x80: return '€'
	case 0x85: return '…'
	case 0x91: return '‘'
	case 0x92: return '’'
	case 0x93: return '“'
	case 0x94: return '”'
	case 0x96: return '–'
	case 0x97: return '—'
	}
	return rune(c)
}

// encoded_word_span matches one RFC 2047 encoded-word starting at start (which
// must point at the "=?"), returning the index of the closing "?=" and whether
// the word is well formed. It walks the "?" separators -- charset, encoding,
// encoded-text -- instead of scanning for the first "?=" after "=?", because a
// Q-encoded payload may begin with an escape: "=?utf-8?Q?=F0=9F=A6=86?=" has
// "?=" inside the payload (the "=" of "=F0" after the encoding's "?"), which a
// naive scan mistakes for the terminator. Every such subject (any Q-word whose
// payload starts with an escape, i.e. a leading space or non-ASCII text) was
// left undecoded and shown raw.
encoded_word_span :: proc(value: string, start: int) -> (end: int, ok: bool) {
	charset_end := strings.index_byte(value[start + 2:], '?')
	if charset_end <= 0 do return 0, false
	charset_end += start + 2
	encoding_end := strings.index_byte(value[charset_end + 1:], '?')
	if encoding_end < 0 do return 0, false
	encoding_end += charset_end + 1
	// Both fields are RFC 2047 tokens: no spaces or '='. Requiring that keeps
	// stray "=?text?=" in a subject from being mistaken for an encoded-word.
	if !encoded_word_token(value[start + 2:charset_end]) do return 0, false
	if !encoded_word_token(value[charset_end + 1:encoding_end]) do return 0, false
	text_end := strings.index(value[encoding_end + 1:], "?=")
	if text_end < 0 do return 0, false
	return encoding_end + 1 + text_end, true
}

// encoded_word_token reports whether value can be a charset or encoding field:
// a non-empty run with no whitespace and no '='.
encoded_word_token :: proc(value: string) -> bool {
	if len(value) == 0 do return false
	for i in 0 ..< len(value) {
		c := value[i]
		if c == '=' || c == ' ' || c == '\t' || c == '\r' || c == '\n' do return false
	}
	return true
}

// decode_encoded_word decodes the encoded-word that spans value[start:end + 2].
decode_encoded_word :: proc(value: string, start, end: int) -> string {
	charset_end := strings.index_byte(value[start + 2:], '?') + start + 2
	encoding_end := strings.index_byte(value[charset_end + 1:], '?') + charset_end + 1
	charset := value[start + 2:charset_end]
	encoding := strings.to_lower(value[charset_end + 1:encoding_end])
	defer delete(encoding)
	payload := value[encoding_end + 1:end]

	text: string
	charset_warning: string
	// "B" and "Q" are the transfer encodings RFC 2047 defines. Anything else
	// keeps its payload as-is, which is what this parser has always done.
	// An unsupported charset returns a warning alongside the raw text; a
	// header value has nowhere to report it, so the warning is freed.
	if encoding == "b" {
		decoded_bytes, decode_err := base64.decode(payload)
		if decode_err != nil do return strings.clone(value[start:end + 2])
		text, charset_warning = decode_charset(string(decoded_bytes), charset)
		delete(decoded_bytes)
	} else if encoding == "q" {
		qtext := quoted_printable_decode(payload, true)
		text, charset_warning = decode_charset(qtext, charset)
		delete(qtext)
	} else {
		text, charset_warning = decode_charset(payload, charset)
	}
	delete(charset_warning)
	return text
}

decode_header :: proc(value: string) -> string {
	if !strings.contains(value, "=?") do return strings.clone(value)
	b := strings.builder_make()
	i := 0
	for i < len(value) {
		start := strings.index(value[i:], "=?")
		if start < 0 {
			strings.write_string(&b, value[i:])
			break
		}
		start += i
		strings.write_string(&b, value[i:start])
		end, ok := encoded_word_span(value, start)
		if !ok {
			// Not an encoded-word: emit the "=?" literally and keep scanning so
			// a later, well-formed word still decodes.
			strings.write_string(&b, value[start:start + 2])
			i = start + 2
			continue
		}
		text := decode_encoded_word(value, start, end)
		strings.write_string(&b, text)
		delete(text)
		i = end + 2
	}
	return strings.to_string(b)
}

html_to_text :: proc(html: string) -> string {
	b := strings.builder_make()
	i := 0
	in_tag := false
	skip_until := ""
	lower := strings.to_lower(html, context.temp_allocator)
	for i < len(html) {
		if len(skip_until) > 0 {
			idx := strings.index(lower[i:], skip_until)
			if idx < 0 do break
			i += idx + len(skip_until)
			skip_until = ""
			continue
		}
		c := html[i]
		if c == '<' {
			if strings.has_prefix(lower[i:], "<script") {
				skip_until = "</script>"
				i += len("<script")
				continue
			}
			if strings.has_prefix(lower[i:], "<style") {
				skip_until = "</style>"
				i += len("<style")
				continue
			}
			if strings.has_prefix(lower[i:], "<br") || strings.has_prefix(lower[i:], "</p") ||
			   strings.has_prefix(lower[i:], "</div") || strings.has_prefix(lower[i:], "</li") {
				strings.write_byte(&b, '\n')
			} else if strings.has_prefix(lower[i:], "<li") {
				strings.write_string(&b, "\n- ")
			}
			in_tag = true
			i += 1
			continue
		}
		if in_tag {
			if c == '>' do in_tag = false
			i += 1
			continue
		}
		if c == '&' {
			if strings.has_prefix(lower[i:], "&nbsp;") {
				strings.write_byte(&b, ' ')
				i += 6
				continue
			}
			if strings.has_prefix(lower[i:], "&amp;") {
				strings.write_byte(&b, '&')
				i += 5
				continue
			}
			if strings.has_prefix(lower[i:], "&lt;") {
				strings.write_byte(&b, '<')
				i += 4
				continue
			}
			if strings.has_prefix(lower[i:], "&gt;") {
				strings.write_byte(&b, '>')
				i += 4
				continue
			}
			if strings.has_prefix(lower[i:], "&quot;") {
				strings.write_byte(&b, '"')
				i += 6
				continue
			}
		}
		strings.write_byte(&b, c)
		i += 1
	}
	text := strings.to_string(b)
	defer delete(text)
	lines := strings.split(text, "\n")
	defer delete(lines)
	out := strings.builder_make()
	blank := false
	for line in lines {
		t := strings.trim_space(line)
		if len(t) == 0 {
			if !blank && strings.builder_len(out) > 0 do strings.write_byte(&out, '\n')
			blank = true
			continue
		}
		if strings.builder_len(out) > 0 && !blank do strings.write_byte(&out, '\n')
		strings.write_string(&out, t)
		blank = false
	}
	return strings.to_string(out)
}

// Unused in the parser but kept explicit so invalid UTF-8 can be detected by
// callers that need it without importing utf8 themselves.
valid_utf8 :: proc(s: string) -> bool {
	return utf8.valid_string(s)
}
