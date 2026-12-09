// Small tolerant accessors for core:encoding/json values. They intentionally
// return zero values for missing/mismatched types so callers can validate only
// what their protocol requires.
package jsonutil

import "core:encoding/json"
import "core:strings"

get :: proc(o: json.Object, key: string) -> json.Value {
	if v, ok := o[key]; ok do return v
	return nil
}

str :: proc(v: json.Value) -> string {
	#partial switch x in v {
	case json.String: return string(x)
	case: return ""
	}
}

integer :: proc(v: json.Value) -> i64 {
	#partial switch x in v {
	case json.Integer: return i64(x)
	case json.Float: return i64(x)
	case: return 0
	}
}

number_f32 :: proc(v: json.Value) -> f32 {
	#partial switch x in v {
	case json.Float: return f32(x)
	case json.Integer: return f32(x)
	case: return 0
	}
}

boolean :: proc(v: json.Value) -> bool {
	#partial switch x in v {
	case json.Boolean: return bool(x)
	case: return false
	}
}

object :: proc(v: json.Value) -> (json.Object, bool) {
	#partial switch x in v {
	case json.Object: return x, true
	case: return nil, false
	}
}

array :: proc(v: json.Value) -> (json.Array, bool) {
	#partial switch x in v {
	case json.Array: return x, true
	case: return nil, false
	}
}

is_null :: proc(v: json.Value) -> bool {
	#partial switch _ in v {
	case json.Null: return true
	case: return false
	}
}

set :: proc(o: ^json.Object, key: string, value: json.Value) {
	o[strings.clone(key)] = value
}
