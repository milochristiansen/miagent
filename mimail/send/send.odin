// Outbound mail seam. The real SMTP2GO client is intentionally not implemented
// yet; this package owns the request/result shape and a deterministic stub so
// compose and outbox behavior can be tested without a provider.
package send

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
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
		return Send_Result{error = strings.clone("SMTP2GO adapter is not configured (stub retry)"), retryable = true}
	case:
		return Send_Result{error = strings.clone("SMTP2GO adapter is not configured (stub)")}
	}
}

// Attempt sends one queued outbox row through the adapter. It updates the row
// to sent or failed; retryable failures stay queued.
Attempt :: proc(st: ^store.Store, id: i64, adapter: Adapter = Stub_Adapter) -> (result: Send_Result, err: string) {
	row, found, gerr := store.store_get_outbox(st, id)
	if len(gerr) > 0 do return {}, gerr
	if !found do return {}, "outbox item not found"
	defer store.outbox_row_destroy(&row)
	if row.status == "sent" {
		return Send_Result{ok = true, provider_id = strings.clone(row.provider_id)}, ""
	}

	attachments: []string
	if len(row.attachments_json) > 0 {
		// The stub does not open files; the parser will be shared with the real
		// adapter once the provider contract is finalized.
	}
	_ = attachments
	req := Send_Request{
		identity_address = row.identity_address,
		to = row.to_json,
		cc = row.cc_json,
		bcc = row.bcc_json,
		subject = row.subject,
		body_text = row.body_text,
		body_html = row.body_html,
		message_id = row.message_id,
		in_reply_to = row.in_reply_to,
		references = row.references,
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
