package ssh

import "core:testing"

@(test)
test_shell_quote_and_sha :: proc(t: ^testing.T) {
	q := shell_quote("a'b c")
	defer delete(q)
	testing.expect_value(t, q, "'a'\\''b c'")
	testing.expect(t, valid_sha256("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"))
	testing.expect(t, !valid_sha256("nope"))
	testing.expect(t, !valid_sha256("0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef"))
}
