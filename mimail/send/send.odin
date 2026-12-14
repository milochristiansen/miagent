// Outbound mail seam. Postmark's /email API is the live adapter; a deterministic
// stub remains available through MIMAIL_SEND_STUB for tests.
package send

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import harness "../../src/harness"
import shared_config "../../shared/config"
import store "../store"

Send_Request :: struct {
	identity_address: string,
	identity_name:    string,
	to:               string,
	cc:               string,
	bcc:              string,
	subject:          string,
	body_text:        string,
	body_html:        string,
	message_id:       string,
	in_reply_to:      string,
	references:       string,
	attachments:      []string,
}

Send_Result :: struct {
	ok:         bool,
	provider_id: string,
	error:      string,
	retryable:  bool,
}

Adapter :: proc(req: Send_Request) -> Send_Result

// Stub_Adapter is the placeholder implementation. Set MIMAIL_SEND_STUB=ok to
// exercise the successful outbox path in development; the default fails with a
// clear "not configured" message.
Stub_Adapter :: proc(req: Send_Request) -> Send_Result {
	_ = req
	mode := strings.to_lower(strings.trim_space(os.get_env("MIMAIL_SEND_STUB", context.temp_allocator)))
	defer delete(mode)
	switch mode {
	case "ok", "success":
		return Send_Result{
			ok = true,
			provider_id = fmt.aprintf("stub-%d", time.to_unix_nanoseconds(time.now())),
		}
	case "retry", "retryable":
		return Send_Result{error = strings.clone("Postmark adapter is not configured (stub retry)"), retryable = true}
	case:
		return Send_Result{error = strings.clone("Postmark adapter is not configured (stub)")}
	}
}

// Attempt sends one queued outbox row through the adapter. It updates the row
// to sent or failed; retryable failures stay queued.
Attempt :: proc(st: ^store.Store, id: i64, adapter: Adapter = Default_Adapter) -> (result: Send_Result, err: string) {
	row, found, gerr := store.store_get_outbox(st, id)
	if len(gerr) > 0 do return {}, gerr
	if !found do return {}, "outbox item not found"
	defer store.outbox_row_destroy(&row)
	if row.status == "sent" {
		return Send_Result{ok = true, provider_id = strings.clone(row.provider_id)}, ""
	}

	attachments, attach_err := parse_string_array(row.attachments_json)
	if len(attach_err) > 0 {
		delete(attach_err)
		attach_err = ""
	}
	defer free_strings(attachments)
	req := Send_Request{
		identity_address = row.identity_address,
		identity_name = row.identity_name,
		to = row.to_json,
		cc = row.cc_json,
		bcc = row.bcc_json,
		subject = row.subject,
		body_text = row.body_text,
		body_html = row.body_html,
		message_id = row.message_id,
		in_reply_to = row.in_reply_to,
		references = row.references,
		attachments = attachments,
	}
	result = adapter(req)
	attempts := row.attempts + 1
	status := "failed"
	sent_at := i64(0)
	if result.ok {
		status = "sent"
		sent_at = time.to_unix_seconds(time.now())
	} else if result.retryable {
		status = "queued"
	}
	if serr := store.store_set_outbox_state(st, id, status, result.error, result.provider_id, attempts, sent_at); len(serr) > 0 {
		delete(result.provider_id)
		delete(result.error)
		return {}, serr
	}
	return result, ""
}

POSTMARK_ENDPOINT :: "https://api.postmarkapp.com/email"

postmark_endpoint :: proc() -> string {
	if value := os.get_env("MIMAIL_POSTMARK_ENDPOINT", context.temp_allocator); len(value) > 0 do return value
	return POSTMARK_ENDPOINT
}

Postmark_Header :: struct {
	Name:  string `json:"Name"`,
	Value: string `json:"Value"`,
}

Postmark_Attachment :: struct {
	Name:        string `json:"Name"`,
	Content:     string `json:"Content"`,
	ContentType: string `json:"ContentType"`,
}

Postmark_Request :: struct {
	From:        string                `json:"From"`,
	To:          string                `json:"To"`,
	Cc:          string                `json:"Cc,omitempty"`,
	Bcc:         string                `json:"Bcc,omitempty"`,
	Subject:     string                `json:"Subject"`,
	TextBody:    string                `json:"TextBody,omitempty"`,
	HtmlBody:    string                `json:"HtmlBody,omitempty"`,
	Headers:     [dynamic]Postmark_Header     `json:"Headers,omitempty"`,
	Attachments: [dynamic]Postmark_Attachment `json:"Attachments,omitempty"`,
}

// Postmark_Adapter sends through Postmark's /email endpoint. The server token
// is read from POSTMARK_API_KEY in the process environment or the shared
// MiAgent .env file. A missing key is a retryable configuration error.
Postmark_Adapter :: proc(req: Send_Request) -> Send_Result {
	key := lookup_env("POSTMARK_API_KEY")
	defer delete(key)
	if len(key) == 0 {
		return Send_Result{
			error = strings.clone("POSTMARK_API_KEY is not set"),
			retryable = true,
		}
	}

	to, terr := addresses_from_json(req.to)
	if len(terr) > 0 do return Send_Result{error = terr}
	defer free_strings(to)
	cc, ccerr := addresses_from_json(req.cc)
	if len(ccerr) > 0 do return Send_Result{error = ccerr}
	defer free_strings(cc)
	bcc, bccerr := addresses_from_json(req.bcc)
	if len(bccerr) > 0 do return Send_Result{error = bccerr}
	defer free_strings(bcc)
	if len(to) == 0 {
		return Send_Result{error = strings.clone("Postmark requires at least one To recipient")}
	}

	from := req.identity_address
	if len(req.identity_name) > 0 && len(from) > 0 do from = fmt.tprintf("%s %s", req.identity_name, from)
	to_line := strings.join(to, ", ")
	defer delete(to_line)
	cc_line := strings.join(cc, ", ")
	defer delete(cc_line)
	bcc_line := strings.join(bcc, ", ")
	defer delete(bcc_line)
	request := Postmark_Request{
		From = from,
		To = to_line,
		Cc = cc_line,
		Bcc = bcc_line,
		Subject = req.subject,
		TextBody = req.body_text,
		HtmlBody = req.body_html,
	}
	if len(req.message_id) > 0 {
		append(&request.Headers, Postmark_Header{Name = "Message-ID", Value = req.message_id})
	}
	if len(req.in_reply_to) > 0 {
		append(&request.Headers, Postmark_Header{Name = "In-Reply-To", Value = req.in_reply_to})
	}
	if len(req.references) > 0 {
		append(&request.Headers, Postmark_Header{Name = "References", Value = req.references})
	}
	defer delete(request.Headers)
	attachments, aerr := postmark_attachments(req.attachments)
	if len(aerr) > 0 do return Send_Result{error = aerr}
	defer postmark_attachments_destroy(attachments)
	request.Attachments = attachments

	payload, jerr := json.marshal(request)
	if jerr != nil {
		return Send_Result{error = strings.clone("encoding Postmark request failed")}
	}
	defer delete(payload)
	res := harness.harness_http_post_json_header(
		postmark_endpoint(),
		"X-Postmark-Server-Token",
		key,
		string(payload),
	)
	defer harness.buffered_result_destroy(&res)
	if res.status != 0 {
		body := strings.trim_space(res.body)
		if len(body) > 4096 do body = body[:4096]
		if len(body) > 0 {
			fmt.eprintf("mimail postmark error: HTTP %d: %s\n", res.status, body)
		}
		if len(res.err) > 0 do fmt.eprintln("mimail postmark transport:", res.err)
		msg, retryable := postmark_error(res.status, res.body)
		if len(msg) == 0 do msg = fmt.aprintf("Postmark HTTP %d", res.status)
		return Send_Result{error = msg, retryable = retryable}
	}
	value, perr := json.parse_string(res.body)
	if perr != nil do return Send_Result{error = strings.clone("Postmark returned invalid JSON")}
	defer json.destroy_value(value)
	root, ok := value.(json.Object)
	if !ok do return Send_Result{error = strings.clone("Postmark response is not an object")}
	message_id := ""
	if v, ok := root["MessageID"].(json.String); ok do message_id = strings.clone(string(v))
	if len(message_id) == 0 do return Send_Result{error = strings.clone("Postmark response has no MessageID")}
	return Send_Result{ok = true, provider_id = message_id}
}

Default_Adapter :: proc(req: Send_Request) -> Send_Result {
	mode := strings.trim_space(os.get_env("MIMAIL_SEND_STUB", context.temp_allocator))
	if len(mode) > 0 do return Stub_Adapter(req)
	return Postmark_Adapter(req)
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

addresses_from_json :: proc(body: string) -> (out: []string, err: string) {
	trimmed := strings.trim_space(body)
	if len(trimmed) == 0 || trimmed == "[]" do return nil, ""
	value, perr := json.parse_string(trimmed)
	if perr != nil do return nil, "invalid recipient JSON in outbox"
	defer json.destroy_value(value)
	items, ok := value.(json.Array)
	if !ok do return nil, "recipient JSON is not an array"
	result := make([dynamic]string, 0, len(items))
	for item in items {
		if direct, ok := item.(json.String); ok {
			if len(direct) > 0 do append(&result, strings.clone(string(direct)))
			continue
		}
		obj, oo := item.(json.Object)
		if !oo do continue
		address, _ := obj["address"].(json.String)
		if len(address) == 0 do continue
		append(&result, strings.clone(string(address)))
	}
	return result[:], ""
}

free_strings :: proc(values: []string) {
	for value in values do delete(value)
	delete(values)
}

parse_string_array :: proc(body: string) -> (out: []string, err: string) {
	trimmed := strings.trim_space(body)
	if len(trimmed) == 0 || trimmed == "[]" do return nil, ""
	value, perr := json.parse_string(trimmed)
	if perr != nil do return nil, "invalid attachment JSON in outbox"
	defer json.destroy_value(value)
	items, ok := value.(json.Array)
	if !ok do return nil, "attachment JSON is not an array"
	result := make([dynamic]string, 0, len(items))
	for item in items {
		if s, ok := item.(json.String); ok && len(s) > 0 do append(&result, strings.clone(string(s)))
	}
	return result[:], ""
}

postmark_attachments :: proc(paths: []string) -> (out: [dynamic]Postmark_Attachment, err: string) {
	total := i64(0)
	for path in paths {
		data, rerr := os.read_entire_file(path, context.allocator)
		if rerr != nil do return nil, fmt.aprintf("reading attachment %s: %v", path, rerr)
		total += i64(len(data))
		if total > 10 * 1024 * 1024 {
			delete(data)
			postmark_attachments_destroy(out)
			return nil, strings.clone("Postmark attachments exceed 10 MB")
		}
		encoded, eerr := base64.encode(data)
		delete(data)
		if eerr != nil {
			postmark_attachments_destroy(out)
			return nil, fmt.aprintf("encoding attachment %s", path)
		}
		name := os.base(path)
		if len(name) == 0 do name = "attachment"
		append(&out, Postmark_Attachment{
			Name = strings.clone(name),
			Content = encoded,
			ContentType = attachment_mime(path),
		})
	}
	return out, ""
}

postmark_attachments_destroy :: proc(items: [dynamic]Postmark_Attachment) {
	for item in items {
		delete(item.Name)
		delete(item.Content)
		delete(item.ContentType)
	}
	delete(items)
}

attachment_mime :: proc(path: string) -> string {
	ext := strings.to_lower(path[strings.last_index_byte(path, '.') + 1:])
	defer delete(ext)
	switch ext {
	case "pdf": return "application/pdf"
	case "png": return "image/png"
	case "jpg", "jpeg": return "image/jpeg"
	case "gif": return "image/gif"
	case "txt": return "text/plain"
	case "csv": return "text/csv"
	case "html", "htm": return "text/html"
	case "zip": return "application/zip"
	case: return "application/octet-stream"
	}
}

postmark_error :: proc(status: int, body: string) -> (msg: string, retryable: bool) {
	retryable = status == 429 || status >= 500 || status < 0
	value, err := json.parse_string(body)
	if err != nil do return "", retryable
	defer json.destroy_value(value)
	root, ok := value.(json.Object)
	if !ok do return "", retryable
	if message, mok := root["Message"].(json.String); mok && len(message) > 0 {
		msg = strings.clone(string(message))
	}
	return msg, retryable
}
