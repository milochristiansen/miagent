package send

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
