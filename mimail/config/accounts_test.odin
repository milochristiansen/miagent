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
	  "accounts": [{
	    "address": "test@rsnotifier.com",
	    "display_name": "Test",
	    "domain": "rsnotifier.com",
	    "source": "ssh",
	    "ssh_host": "ssh.rsnotifier.com",
	    "ssh_user": "mimail",
	    "inbox_path": "/srv/mail/test",
	    "archive_path": "/srv/mail-archive/test",
	    "scan": ["new"]
	  }]
	}`
	testing.expect_value(t, os.write_entire_file(path, body), nil)
	accounts, err := accounts_load()
	defer accounts_destroy(accounts)
	testing.expect_value(t, err, "")
	if !testing.expect_value(t, len(accounts), 1) do return
	testing.expect_value(t, accounts[0].source, "ssh")
	testing.expect_value(t, accounts[0].ssh_host, "ssh.rsnotifier.com")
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

@(test)
test_legacy_data_dir_migration :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/mimail-migrate-%d", os.get_pid())
	home := fmt.tprintf("%s/home", root)
	old_dir := fmt.tprintf("%s/.local/share/mimail", home)
	os.remove_all(root)
	defer os.remove_all(root)
	os.make_directory_all(old_dir)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/mimail.db", old_dir), "db"), nil)
	old_home, had_home := os.lookup_env("HOME", context.temp_allocator)
	old_cfg, had_cfg := os.lookup_env("MIAGENT_CONFIG_DIR", context.temp_allocator)
	defer {
		if had_home do _ = os.set_env("HOME", old_home)
		else do os.unset_env("HOME")
		if had_cfg do _ = os.set_env("MIAGENT_CONFIG_DIR", old_cfg)
		else do os.unset_env("MIAGENT_CONFIG_DIR")
	}
	os.set_env("HOME", home)
	os.set_env("MIAGENT_CONFIG_DIR", root)
	testing.expect_value(t, migrate_legacy_data_dir(force = true), "")
	data := data_path()
	defer delete(data)
	testing.expect(t, os.exists(fmt.tprintf("%s/mimail.db", data)))
	testing.expect(t, !os.exists(old_dir))
}
