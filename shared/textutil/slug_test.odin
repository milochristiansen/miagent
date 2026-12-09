package textutil

import "core:testing"

@(test)
test_slugify :: proc(t: ^testing.T) {
	a := slugify("Hello, World!", "fallback")
	defer delete(a)
	b := slugify("  ", "fallback")
	defer delete(b)
	c := slugify("a__b-c", "fallback", true)
	defer delete(c)
	d := slugify("a__b-c", "fallback")
	defer delete(d)
	testing.expect_value(t, a, "Hello-World-")
	testing.expect_value(t, b, "fallback")
	testing.expect_value(t, c, "a__b-c")
	testing.expect_value(t, d, "a-b-c")
}
