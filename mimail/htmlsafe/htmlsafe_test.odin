package htmlsafe

import "core:strings"
import "core:testing"

@(test)
test_sanitize_keeps_basic_markup_and_links :: proc(t: ^testing.T) {
	input := `<p>Hello <b>world</b> <a href="https://example.com/x" onclick="evil()">link</a></p>`
	out := sanitize(input)
	defer delete(out)
	testing.expect(t, strings.contains(out, "<p>"))
	testing.expect(t, strings.contains(out, "<b>world</b>"))
	testing.expect(t, strings.contains(out, `href="https://example.com/x"`))
	testing.expect(t, !strings.contains(out, "onclick"))
}

@(test)
test_sanitize_removes_scripts_forms_and_frames :: proc(t: ^testing.T) {
	input := `<script>alert(1)</script><style>body{display:none}</style><iframe src="https://evil"></iframe><form><input value="x"></form><p>safe</p>`
	out := sanitize(input)
	defer delete(out)
	testing.expect(t, !strings.contains(out, "alert"))
	testing.expect(t, !strings.contains(out, "iframe"))
	testing.expect(t, !strings.contains(out, "<form"))
	testing.expect(t, strings.contains(out, "<p>safe</p>"))
}

@(test)
test_sanitize_blocks_unsafe_urls_and_allows_data_images :: proc(t: ^testing.T) {
	input := `<a href="javascript:alert(1)">bad</a><img src="https://tracker/x.png"><img src="data:image/png;base64,AAAA" alt="pixel">`
	out := sanitize(input)
	defer delete(out)
	testing.expect(t, !strings.contains(out, "javascript:"))
	testing.expect(t, !strings.contains(out, "tracker"))
	testing.expect(t, strings.contains(out, "data:image/png;base64,AAAA"))
	testing.expect(t, strings.contains(out, `alt="pixel"`))
}

@(test)
test_wrap_document_sets_csp :: proc(t: ^testing.T) {
	out := wrap_document("<p>hi</p>", "Subject")
	defer delete(out)
	testing.expect(t, strings.contains(out, "Content-Security-Policy"))
	testing.expect(t, strings.contains(out, "default-src 'none'"))
	testing.expect(t, strings.contains(out, "<p>hi</p>"))
	testing.expect(t, !strings.contains(out, "MISSING CLOSE BRACE"))
	testing.expect(t, !strings.contains(out, "font%"))
}

@(test)
test_visible_content_and_plain_fallback :: proc(t: ^testing.T) {
	testing.expect(t, has_visible_content(`<p>hello</p>`))
	testing.expect(t, has_visible_content(`<div><img src="data:image/png;base64,AA"></div>`))
	stripped := sanitize(`<style>body{color:red}</style>`)
	defer delete(stripped)
	testing.expect(t, !has_visible_content(stripped))
	plain := plain_text_html("hello <world>\nnext")
	defer delete(plain)
	testing.expect(t, strings.contains(plain, "hello &lt;world&gt;"))
	testing.expect(t, strings.contains(plain, "<br>"))
}

@(test)
test_unclosed_style_does_not_drop_body :: proc(t: ^testing.T) {
	out := sanitize(`<style>body{color:red}<p>Visible body</p>`)
	defer delete(out)
	testing.expect(t, strings.contains(out, "Visible body"))
}
