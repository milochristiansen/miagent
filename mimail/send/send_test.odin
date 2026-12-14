package send

import "core:os"
import "core:strings"
import "core:testing"
import store "../store"

fake_ok :: proc(req: Send_Request) -> Send_Result {
	_ = req
	return Send_Result{ok = true, provider_id = strings.clone("fake-1")}
}

fake_retry :: proc(req: Send_Request) -> Send_Result {
	_ = req
	return Send_Result{error = strings.clone("try later"), retryable = true}
}

@(test)
test_outbox_attempt_success_and_retry :: proc(t: ^testing.T) {
	st, err := store.store_open(":memory:")
	if !testing.expectf(t, len(err) == 0, "store: %s", err) do return
	defer store.store_close(&st)
	account, _ := store.store_insert_account(&st, store.Account_Input{
		address = "milo@northstar.dev", display_name = "Milo", domain = "northstar.dev",
		color = "#81a2be", inbox_path = "/tmp/Inbox", archive_path = "/tmp/archive",
	})
	identity, ierr := store.store_ensure_identity(&st, account, "milo@northstar.dev", "Milo")
	if !testing.expectf(t, len(ierr) == 0, "identity: %s", ierr) do return
	id, eerr := store.store_enqueue_outbox(&st, store.Outbox_Input{
		identity_id = identity, to_json = `[{"name":"","address":"sarah@example.com"}]`,
		subject = "Hello", body_text = "Body", message_id = "<1@local>",
	})
	if !testing.expectf(t, len(eerr) == 0, "enqueue: %s", eerr) do return

	res, aerr := Attempt(&st, id, fake_retry)
	if !testing.expectf(t, len(aerr) == 0, "attempt retry: %s", aerr) do return
	testing.expect(t, !res.ok)
	delete(res.error)
	row, found, _ := store.store_get_outbox(&st, id)
	if testing.expect(t, found) {
		testing.expect_value(t, row.status, "queued")
		testing.expect_value(t, row.attempts, 1)
	}
	store.outbox_row_destroy(&row)

	res2, aerr2 := Attempt(&st, id, fake_ok)
	if !testing.expectf(t, len(aerr2) == 0, "attempt ok: %s", aerr2) do return
	testing.expect(t, res2.ok)
	delete(res2.provider_id)
	row2, found2, _ := store.store_get_outbox(&st, id)
	if testing.expect(t, found2) {
		testing.expect_value(t, row2.status, "sent")
		testing.expect(t, row2.sent_at > 0)
	}
	store.outbox_row_destroy(&row2)
}

@(test)
test_postmark_missing_key_is_retryable :: proc(t: ^testing.T) {
	root := "/tmp/mimail-postmark-test"
	os.remove_all(root)
	_ = os.make_directory_all(root)
	defer os.remove_all(root)
	old_cfg, had_cfg := os.lookup_env("MIAGENT_CONFIG_DIR", context.temp_allocator)
	old_key, had_key := os.lookup_env("POSTMARK_API_KEY", context.temp_allocator)
	defer {
		if had_cfg do _ = os.set_env("MIAGENT_CONFIG_DIR", old_cfg)
		else do os.unset_env("MIAGENT_CONFIG_DIR")
		if had_key do _ = os.set_env("POSTMARK_API_KEY", old_key)
		else do os.unset_env("POSTMARK_API_KEY")
	}
	_ = os.set_env("MIAGENT_CONFIG_DIR", root)
	os.unset_env("POSTMARK_API_KEY")
	res := Postmark_Adapter(Send_Request{identity_address = "from@example.com"})
	defer delete(res.error)
	testing.expect(t, !res.ok)
	testing.expect(t, res.retryable)
	testing.expect(t, strings.contains(res.error, "POSTMARK_API_KEY"))
}

@(test)
test_postmark_address_json :: proc(t: ^testing.T) {
	out, err := addresses_from_json(`[{"name":"Sarah","address":"sarah@example.com"}]`)
	defer free_strings(out)
	defer delete(err)
	testing.expect_value(t, err, "")
	if testing.expect_value(t, len(out), 1) {
		testing.expect_value(t, out[0], "Sarah <sarah@example.com>")
	}
}
