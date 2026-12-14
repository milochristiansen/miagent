package mime

import "core:testing"

@(test)
test_simple_plain_and_encoded_subject :: proc(t: ^testing.T) {
	raw := "From: Sarah Chen <sarah@northstar.dev>\r\n" +
		"To: Milo <milo@northstar.dev>\r\n" +
		"Subject: =?UTF-8?B?Q29udHJhY3QgcmVkbGluZXM=?=\r\n" +
		"Content-Type: text/plain; charset=utf-8\r\n" +
		"Content-Transfer-Encoding: quoted-printable\r\n" +
		"\r\n" +
		"Hello=2C world!\r\n" +
		"This is caf=C3=A9.\r\n"
	msg := parse(raw)
	defer mime_message_destroy(&msg)
	testing.expect_value(t, msg.parse_error, "")
	testing.expect_value(t, msg.subject, "Contract redlines")
	testing.expect_value(t, msg.from, "Sarah Chen <sarah@northstar.dev>")
	testing.expect_value(t, msg.body_text, "Hello, world!\r\nThis is café.\r\n")
	testing.expect(t, !msg.has_html)
}

@(test)
test_multipart_alternative_latin1_and_html :: proc(t: ^testing.T) {
	raw := "From: Sarah <sarah@northstar.dev>\r\n" +
		"Subject: Cafe\r\n" +
		"Content-Type: multipart/alternative; boundary=\"b\"\r\n" +
		"\r\n" +
		"--b\r\n" +
		"Content-Type: text/plain; charset=iso-8859-1\r\n" +
		"Content-Transfer-Encoding: quoted-printable\r\n" +
		"\r\n" +
		"caf=E9\r\n" +
		"--b\r\n" +
		"Content-Type: text/html; charset=utf-8\r\n" +
		"Content-Transfer-Encoding: base64\r\n" +
		"\r\n" +
		"PGI+aGk8L2I+\r\n" +
		"--b--\r\n"
	msg := parse(raw)
	defer mime_message_destroy(&msg)
	testing.expect_value(t, msg.parse_error, "")
	testing.expect_value(t, msg.body_text, "café")
	testing.expect_value(t, msg.body_html, "<b>hi</b>")
	testing.expect(t, msg.has_html)
}

@(test)
test_attachment_detection :: proc(t: ^testing.T) {
	raw := "Subject: Files\r\n" +
		"Content-Type: multipart/mixed; boundary=\"m\"\r\n" +
		"\r\n" +
		"--m\r\n" +
		"Content-Type: text/plain; charset=utf-8\r\n" +
		"\r\n" +
		"hello\r\n" +
		"--m\r\n" +
		"Content-Type: application/pdf; name=\"report.pdf\"\r\n" +
		"Content-Disposition: attachment; filename=\"report.pdf\"\r\n" +
		"\r\n" +
		"PDF\r\n" +
		"--m--\r\n"
	msg := parse(raw)
	defer mime_message_destroy(&msg)
	testing.expect(t, msg.has_attachments)
	testing.expect_value(t, msg.body_text, "hello")
	if testing.expect_value(t, len(msg.attachments), 1) {
		testing.expect_value(t, msg.attachments[0].filename, "report.pdf")
		testing.expect_value(t, msg.attachments[0].mime, "application/pdf")
		testing.expect_value(t, msg.attachments[0].data, "PDF")
		testing.expect(t, !msg.attachments[0].is_inline)
	}
}

@(test)
test_inline_base64_image_attachment :: proc(t: ^testing.T) {
	raw := "Subject: Inline\r\n" +
		"Content-Type: multipart/related; boundary=\"r\"\r\n" +
		"\r\n" +
		"--r\r\n" +
		"Content-Type: text/html; charset=utf-8\r\n" +
		"\r\n" +
		"<p>hello</p>\r\n" +
		"--r\r\n" +
		"Content-Type: image/png; name=\"pixel.png\"\r\n" +
		"Content-Disposition: inline; filename=\"pixel.png\"\r\n" +
		"Content-Transfer-Encoding: base64\r\n" +
		"Content-ID: <pixel@example>\r\n" +
		"\r\n" +
		"aGVsbG8=\r\n" +
		"--r--\r\n"
	msg := parse(raw)
	defer mime_message_destroy(&msg)
	testing.expect(t, msg.has_attachments)
	if testing.expect_value(t, len(msg.attachments), 1) {
		testing.expect_value(t, msg.attachments[0].filename, "pixel.png")
		testing.expect_value(t, msg.attachments[0].mime, "image/png")
		testing.expect_value(t, msg.attachments[0].data, "hello")
		testing.expect(t, msg.attachments[0].is_inline)
		testing.expect_value(t, msg.attachments[0].content_id, "<pixel@example>")
	}
}

@(test)
test_malformed_message_keeps_headers :: proc(t: ^testing.T) {
	msg := parse("Subject: Only headers\r\nFrom: a@b.c\r\n")
	defer mime_message_destroy(&msg)
	testing.expect(t, len(msg.parse_error) > 0)
	testing.expect_value(t, msg.subject, "Only headers")
	testing.expect_value(t, msg.from, "a@b.c")
	testing.expect_value(t, msg.body_text, "")
}

@(test)
test_html_to_text :: proc(t: ^testing.T) {
	text := html_to_text("<p>Hello <b>world</b>&nbsp;&amp; friends</p><ul><li>one</li><li>two</li></ul>")
	defer delete(text)
	testing.expect(t, len(text) > 0)
	testing.expect(t, contains(text, "Hello world"))
	testing.expect(t, contains(text, "one"))
}

contains :: proc(haystack, needle: string) -> bool {
	return len(needle) == 0 || (len(haystack) >= len(needle) && index_of(haystack, needle) >= 0)
}

index_of :: proc(haystack, needle: string) -> int {
	for i in 0 ..= len(haystack) - len(needle) {
		if haystack[i:i + len(needle)] == needle do return i
	}
	return -1
}
