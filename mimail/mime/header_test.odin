package mime

import "core:testing"

// A Q-encoded payload that starts with an escape puts "?=" inside the word:
// "=?utf-8?Q?=F0=9F=A6=86...?=" has the "=" of "=F0" right after the encoding's
// "?". Scanning for the first "?=" found that instead of the terminator and
// left the whole header undecoded, so any subject starting with an emoji or a
// space showed up as raw encoded-word soup.
@(test)
test_q_word_payload_starting_with_escape :: proc(t: ^testing.T) {
	raw := "=?utf-8?Q?=F0=9F=A6=86=20Gate=20Guard=20Simulator=3A=20Gates=20Open=20in=20January?="
	out := decode_header(raw)
	defer delete(out)
	testing.expect_value(t, out, "\U0001F986 Gate Guard Simulator: Gates Open in January")
}

@(test)
test_q_word_leading_space_escape :: proc(t: ^testing.T) {
	out := decode_header("=?utf-8?Q?=20Leading=20space?=")
	defer delete(out)
	testing.expect_value(t, out, " Leading space")
}

// The same shaped subject arriving as a real message header must land in
// Mime_Message.subject decoded, which is what the row stores.
@(test)
test_encoded_subject_through_parse :: proc(t: ^testing.T) {
	raw := "From: Forklift Crew <crew@forklift.gg>\r\n" +
		"To: <milo@example.test>\r\n" +
		"Subject: =?utf-8?Q?=F0=9F=A6=86=20Gate=20Guard=20Simulator?=\r\n" +
		"Content-Type: text/plain; charset=utf-8\r\n" +
		"\r\n" +
		"Body.\r\n"
	msg := parse(raw)
	defer mime_message_destroy(&msg)
	testing.expect_value(t, msg.parse_error, "")
	testing.expect_value(t, msg.subject, "\U0001F986 Gate Guard Simulator")
	testing.expect_value(t, msg.from, "Forklift Crew <crew@forklift.gg>")
}

@(test)
test_adjacent_encoded_words_still_join :: proc(t: ^testing.T) {
	out := decode_header("=?utf-8?Q?=F0=9F=A6=86?= =?utf-8?Q?=20Gate?=")
	defer delete(out)
	testing.expect_value(t, out, "\U0001F986  Gate")
}

@(test)
test_base64_word_beside_q_word :: proc(t: ^testing.T) {
	out := decode_header("=?utf-8?B?8J+miA==?= =?utf-8?Q?=20Gate?=")
	defer delete(out)
	testing.expect_value(t, out, "\U0001F988  Gate")
}

// Malformed words keep their literal text (and must not swallow the rest of
// the subject) while later, valid words still decode.
@(test)
test_malformed_words_are_left_literal :: proc(t: ^testing.T) {
	cases := [?]string{
		"=?utf-8?Q?unterminated",
		"=?bad?=",
		"=?bad?= =?utf-8?Q?ok?=",
		"=?utf-8??hi?=",
	}
	expect := [?]string{
		"=?utf-8?Q?unterminated",
		"=?bad?=",
		"=?bad?= ok",
		"=?utf-8??hi?=",
	}
	for raw, i in cases {
		out := decode_header(raw)
		testing.expect_value(t, out, expect[i])
		delete(out)
	}
}

@(test)
test_plain_subject_passes_through :: proc(t: ^testing.T) {
	out := decode_header("Quarterly numbers")
	defer delete(out)
	testing.expect_value(t, out, "Quarterly numbers")
}

// An encoded-word nested in mixed text decodes in place.
@(test)
test_encoded_word_inside_text :: proc(t: ^testing.T) {
	out := decode_header("Re: =?utf-8?Q?=F0=9F=A6=86=20Gate?= duck")
	defer delete(out)
	testing.expect_value(t, out, "Re: \U0001F986 Gate duck")
}
