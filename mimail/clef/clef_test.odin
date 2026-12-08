package clef

import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_parse_dotenv :: proc(t: ^testing.T) {
	data := "# comment\nCLOUDFLARE_API_ID=abc123\nCLOUDFLARE_API_KEY='secret'\nOTHER=x\n"
	id := parse_dotenv(data, "CLOUDFLARE_API_ID")
	defer delete(id)
	key := parse_dotenv(data, "CLOUDFLARE_API_KEY")
	defer delete(key)
	testing.expect_value(t, id, "abc123")
	testing.expect_value(t, key, "secret")
}

@(test)
test_endpoint :: proc(t: ^testing.T) {
	url := endpoint("acc")
	defer delete(url)
	testing.expect_value(t, url, "https://api.cloudflare.com/client/v4/accounts/acc/ai/run/@cf/cloudflare/clef")
}

@(test)
test_request_marshals_questions :: proc(t: ^testing.T) {
	q, qerr := json.parse_string(`{"urgent":{"type":"noul","instructions":"Urgent?"}}`)
	testing.expect_value(t, qerr, nil)
	defer json.destroy_value(q)
	obj, _ := q.(json.Object)
	req := Request{model = "clef", state = "hello", questions = obj}
	data, err := json.marshal(req)
	testing.expect_value(t, err, nil)
	defer delete(data)
	testing.expect(t, strings.contains(string(data), `"questions"`))
	testing.expect(t, strings.contains(string(data), `"type":"noul"`))
}

@(test)
test_unwrap_response_envelope :: proc(t: ^testing.T) {
	body := `{"result":{"model":"clef","answers":{"urgent":{"type":"noul","noul":0.9}},"usage":{"input_tokens":1,"output_tokens":0}},"success":true,"errors":[],"messages":[]}`
	unwrapped, err := unwrap_response(body)
	defer delete(unwrapped)
	testing.expect_value(t, err, "")
	testing.expect(t, strings.contains(unwrapped, `"answers"`))
	testing.expect(t, strings.contains(unwrapped, `"model":"clef"`))

	_, err2 := unwrap_response(`{"success":false,"errors":[{"message":"bad token"}]}`)
	defer delete(err2)
	testing.expect(t, strings.contains(err2, "bad token"))
}

// Opt-in live check: MIMAIL_CLEF_LIVE=1 odin test mimail/clef ...
@(test)
test_live_clef_optional :: proc(t: ^testing.T) {
	if os.get_env("MIMAIL_CLEF_LIVE", context.temp_allocator) != "1" do return
	state := `{"messages":[{"subject":"Deploy failed","body_text":"Production deploy failed three times. Fix by 3pm."}]}`
	questions := `{"urgent":{"type":"noul","instructions":"Is this urgent?"},"priority":{"type":"choice","instructions":"Priority?","criteria":{"high":"Important and time-sensitive","normal":"Can wait","low":"FYI"}}}`
	body, err := run(".", state, questions, nil)
	defer delete(body)
	defer delete(err)
	testing.expect_value(t, err, "")
	testing.expect(t, strings.contains(body, `"answers"`))
	testing.expect(t, strings.contains(body, `"priority"`))
}
