package jsonutil

import "core:encoding/json"
import "core:testing"

@(test)
test_accessors :: proc(t: ^testing.T) {
	o := make(json.Object)
	defer {
		for key in o do delete(key)
		delete(o)
	}
	set(&o, "s", json.String("hello"))
	set(&o, "i", json.Integer(42))
	set(&o, "f", json.Float(2.5))
	set(&o, "b", json.Boolean(true))
	testing.expect_value(t, str(get(o, "s")), "hello")
	testing.expect_value(t, integer(get(o, "i")), i64(42))
	testing.expect_value(t, integer(get(o, "f")), i64(2))
	testing.expect_value(t, number_f32(get(o, "f")), f32(2.5))
	testing.expect(t, boolean(get(o, "b")))
	testing.expect_value(t, str(get(o, "missing")), "")
	_, ok := object(get(o, "s"))
	testing.expect(t, !ok)
}
