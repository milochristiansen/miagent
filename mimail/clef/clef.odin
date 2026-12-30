// Cloudflare Clef client. Clef is a typed decision model: the caller sends a
// state plus 1-64 questions and receives probabilities per answer.
package clef

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import harness "../../src/harness"
import shared_config "../../shared/config"

ENDPOINT_PREFIX :: "https://api.cloudflare.com/client/v4/accounts/"

Credentials :: struct {
	account_id: string,
	api_key:    string,
}

credentials_destroy :: proc(c: ^Credentials) {
	delete(c.account_id)
	delete(c.api_key)
	c^ = {}
}

// load reads CLOUDFLARE_API_ID / CLOUDFLARE_API_KEY from the process
// environment first, then from the shared MiAgent .env.
load_credentials :: proc() -> (creds: Credentials, err: string) {
	creds.account_id = lookup_env("CLOUDFLARE_API_ID")
	creds.api_key = lookup_env("CLOUDFLARE_API_KEY")
	if len(creds.account_id) == 0 do return {}, "CLOUDFLARE_API_ID is not set"
	if len(creds.api_key) == 0 do return {}, "CLOUDFLARE_API_KEY is not set"
	return creds, ""
}

lookup_env :: proc(key: string) -> string {
	if value := os.get_env(key, context.allocator); len(value) > 0 do return value
	dir := shared_config.config_dir_path()
	defer delete(dir)
	path := fmt.aprintf("%s/.env", dir)
	defer delete(path)
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return ""
	defer delete(data)
	return parse_dotenv(string(data), key)
}

parse_dotenv :: proc(data, key: string) -> string {
	lines := strings.split(data, "\n")
	defer delete(lines)
	for line in lines {
		l := strings.trim_space(line)
		if len(l) == 0 || l[0] == '#' do continue
		eq := strings.index_byte(l, '=')
		if eq <= 0 do continue
		if strings.trim_space(l[:eq]) != key do continue
		value := strings.trim_space(l[eq + 1:])
		if len(value) >= 2 && ((value[0] == '"' && value[len(value) - 1] == '"') ||
		   (value[0] == '\'' && value[len(value) - 1] == '\'')) {
			value = value[1:len(value) - 1]
		}
		return strings.clone(value)
	}
	return ""
}

model_name :: proc() -> string {
	if v := os.get_env("MIMAIL_TRIAGE_MODEL", context.temp_allocator); len(v) > 0 do return v
	return "clef"
}

endpoint :: proc(account_id: string) -> string {
	return fmt.aprintf("%s%s/ai/run/@cf/cloudflare/clef", ENDPOINT_PREFIX, account_id)
}

Request :: struct {
	model:     string `json:"model"`,
	state:     string `json:"state"`,
	questions: json.Object `json:"questions"`,
}

// run executes one Clef request. state and questions are JSON-ready strings;
// questions must be a JSON object.
run :: proc(project_dir, state, questions: string, user_data: rawptr) -> (body, err: string) {
	_ = user_data
	_ = project_dir
	creds, cerr := load_credentials()
	if len(cerr) > 0 do return "", cerr
	defer credentials_destroy(&creds)
	questions_value, perr := json.parse_string(questions)
	if perr != nil do return "", strings.clone("invalid Clef questions JSON")
	defer json.destroy_value(questions_value)
	questions_obj, qok := questions_value.(json.Object)
	if !qok do return "", strings.clone("Clef questions must be a JSON object")
	req := Request{model = model_name(), state = state, questions = questions_obj}
	payload, jerr := json.marshal(req)
	if jerr != nil do return "", strings.clone("encoding Clef request failed")
	defer delete(payload)
	url := endpoint(creds.account_id)
	defer delete(url)
	res := harness.harness_http_post_json(url, creds.api_key, string(payload))
	defer harness.buffered_result_destroy(&res)
	if len(res.err) > 0 do return "", res.err
	return unwrap_response(res.body)
}

unwrap_response :: proc(body: string) -> (result_body, err: string) {
	value, perr := json.parse_string(body)
	if perr != nil do return "", strings.clone("invalid Cloudflare response JSON")
	defer json.destroy_value(value)
	root, ok := value.(json.Object)
	if !ok do return "", strings.clone("invalid Cloudflare response")
	if success, sok := root["success"].(json.Boolean); sok && !bool(success) {
		if errors, eok := root["errors"].(json.Array); eok && len(errors) > 0 {
			if eo, oo := errors[0].(json.Object); oo {
				if msg, mok := eo["message"].(json.String); mok && len(msg) > 0 {
					return "", fmt.aprintf("Cloudflare: %s", msg)
				}
			}
		}
		return "", strings.clone("Cloudflare request failed")
	}
	result_value, rok := root["result"]
	if !rok do return "", strings.clone("Cloudflare response has no result")
	data, merr := json.marshal(result_value)
	if merr != nil do return "", strings.clone("encoding Cloudflare result failed")
	defer delete(data)
	return strings.clone(string(data)), ""
}

// Run is the injectable seam used by classifier tests.
Run :: proc(project_dir, state, questions: string, user_data: rawptr) -> (body, err: string)
