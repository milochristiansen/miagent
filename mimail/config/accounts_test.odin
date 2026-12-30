package mailconfig

import "core:fmt"
import "core:os"
import "core:testing"

@(test)
test_accounts_load_ssh_and_scan :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/mimail-accounts-%d", os.get_pid())
	os.remove_all(root)
	defer os.remove_all(root)
	os.make_directory_all(fmt.tprintf("%s/mimail", root))
	old, had_old := os.lookup_env("MIAGENT_CONFIG_DIR", context.temp_allocator)
	defer {
		if had_old do _ = os.set_env("MIAGENT_CONFIG_DIR", old)
		else do os.unset_env("MIAGENT_CONFIG_DIR")
	}
	os.set_env("MIAGENT_CONFIG_DIR", root)
	path := accounts_path()
	defer delete(path)
	body := `{
	  "server": {
	    "source": "ssh",
	    "ssh_host": "ssh.rsnotifier.com",
	    "ssh_user": "mimail",
	    "archive_root": "/srv/mail-archive",
	    "archive_max_bytes": 123456,
	    "archive_min_free_bytes": 789
	  },
	  "accounts": [{
	    "address": "test@rsnotifier.com",
	    "display_name": "Test",
	    "domain": "rsnotifier.com",
	    "inbox_path": "/srv/mail/test",
	    "archive_path": "/srv/mail-archive/test",
	    "scan": ["new"],
	    "send": true,
	    "identities": [
	      {"address": "test@rsnotifier.com", "display_name": "Test"},
	      {"address": "alias@rsnotifier.com", "display_name": "Test Alias"}
	    ]
	  }, {
	    "address": "alerts@rsnotifier.com",
	    "display_name": "Alerts",
	    "domain": "rsnotifier.com",
	    "inbox_path": "/srv/mail/alerts",
	    "archive_path": "/srv/mail-archive/alerts",
	    "send": false
	  }]
	}`
	testing.expect_value(t, os.write_entire_file(path, body), nil)
	accounts, server, err := accounts_load()
	defer accounts_destroy(accounts)
	defer server_destroy(&server)
	testing.expect_value(t, err, "")
	if !testing.expect_value(t, len(accounts), 2) do return
	testing.expect_value(t, accounts[0].source, "ssh")
	testing.expect_value(t, accounts[0].ssh_host, "ssh.rsnotifier.com")
	testing.expect_value(t, server.ssh_host, "ssh.rsnotifier.com")
	testing.expect_value(t, server.archive_root, "/srv/mail-archive")
	testing.expect_value(t, server.archive_max_bytes, i64(123456))
	testing.expect_value(t, server.archive_min_free_bytes, i64(789))
	if testing.expect_value(t, len(accounts[0].identities), 2) {
		testing.expect_value(t, accounts[0].identities[0].address, "test@rsnotifier.com")
		testing.expect_value(t, accounts[0].identities[1].address, "alias@rsnotifier.com")
	}
	testing.expect(t, accounts[0].send)
	testing.expect(t, !accounts[1].send)
	testing.expect_value(t, len(accounts[1].identities), 0)
	testing.expect(t, accounts[0].scan_new)
	testing.expect(t, !accounts[0].scan_cur)
	testing.expect_value(t, accounts[0].archive_max_bytes, DEFAULT_ARCHIVE_MAX_BYTES)
	testing.expect(t, len(accounts[0].ssh_key) > 0)
}

@(test)
test_data_and_session_paths_live_under_mimail :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/mimail-paths-%d", os.get_pid())
	os.remove_all(root)
	defer os.remove_all(root)
	os.make_directory_all(root)
	old, had_old := os.lookup_env("MIAGENT_CONFIG_DIR", context.temp_allocator)
	defer {
		if had_old do _ = os.set_env("MIAGENT_CONFIG_DIR", old)
		else do os.unset_env("MIAGENT_CONFIG_DIR")
	}
	os.set_env("MIAGENT_CONFIG_DIR", root)
	data := data_path()
	defer delete(data)
	sessions := sessions_path()
	defer delete(sessions)
	testing.expect_value(t, data, fmt.tprintf("%s/mimail/data", root))
	testing.expect_value(t, sessions, fmt.tprintf("%s/mimail/sessions", root))
}

// An account-level legacy `source` next to a server-level one used to free the
// same string twice and abort at startup.
@(test)
test_accounts_load_with_legacy_account_source :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/mimail-accounts-legacy-%d", os.get_pid())
	os.remove_all(root)
	defer os.remove_all(root)
	os.make_directory_all(fmt.tprintf("%s/mimail", root))
	old, had_old := os.lookup_env("MIAGENT_CONFIG_DIR", context.temp_allocator)
	defer {
		if had_old do _ = os.set_env("MIAGENT_CONFIG_DIR", old)
		else do os.unset_env("MIAGENT_CONFIG_DIR")
	}
	os.set_env("MIAGENT_CONFIG_DIR", root)
	path := accounts_path()
	defer delete(path)
	body := `{
	  "server": {"source": "local", "archive_root": "/tmp/archive"},
	  "accounts": [{
	    "address": "milo@example.com",
	    "display_name": "Milo",
	    "domain": "example.com",
	    "source": "local",
	    "inbox_path": "/tmp/Inbox",
	    "archive_path": "/tmp/archive",
	    "send": true,
	    "identities": [{"address": "milo@example.com", "display_name": "Milo"}]
	  }]
	}`
	testing.expect_value(t, os.write_entire_file(path, body), nil)
	accounts, server, err := accounts_load()
	defer accounts_destroy(accounts)
	defer server_destroy(&server)
	testing.expect_value(t, err, "")
	if !testing.expect_value(t, len(accounts), 1) do return
	testing.expect_value(t, accounts[0].source, "local")
	testing.expect_value(t, len(accounts[0].identities), 1)
}
