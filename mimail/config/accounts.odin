// Real mail-account configuration. The file lives beside config.json in the
// miagent config directory; SSH private keys also live there and are never
// copied into the database or logs.
package mailconfig

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import jsonutil "../../shared/jsonutil"

ACCOUNTS_FILE :: "accounts.json"

DEFAULT_ARCHIVE_MAX_BYTES      :: i64(40) * 1024 * 1024 * 1024
DEFAULT_ARCHIVE_MIN_FREE_BYTES :: i64(10) * 1024 * 1024 * 1024

Account_Config :: struct {
	id:                     string,
	address:                string,
	display_name:           string,
	domain:                 string,
	color:                   string,
	source:                 string, // "local" | "ssh"
	ssh_host:               string,
	ssh_user:               string,
	ssh_key:                string, // private key path inside the miagent config
	ssh_config:             string, // optional ssh -F config path
	inbox_path:             string,
	archive_path:           string,
	scan_new:               bool,
	scan_cur:               bool,
	archive_max_bytes:      i64,
	archive_min_free_bytes: i64,
}

accounts_path :: proc() -> string {
	dir := config_dir()
	defer delete(dir)
	return fmt.aprintf("%s/%s", dir, ACCOUNTS_FILE)
}

default_ssh_key_path :: proc() -> string {
	dir := config_dir()
	defer delete(dir)
	return fmt.aprintf("%s/ssh/mimail_ed25519", dir)
}

accounts_load :: proc() -> (accounts: []Account_Config, note: string) {
	path := accounts_path()
	defer delete(path)
	if !os.exists(path) do return nil, ""
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return nil, fmt.aprintf("reading %s: %v", path, err)
	defer delete(data)
	value, perr := json.parse_string(string(data))
	if perr != nil do return nil, fmt.aprintf("parsing %s: %v", path, perr)
	defer json.destroy_value(value)

	raw_accounts: []json.Value
	if obj, ok := value.(json.Object); ok {
		if list, has_list := jsonutil.array(jsonutil.get(obj, "accounts")); has_list {
			raw_accounts = list[:]
		} else {
			raw_accounts = []json.Value{value}
		}
	} else if list, ok := value.(json.Array); ok {
		raw_accounts = list[:]
	} else {
		return nil, fmt.aprintf("%s is not an account object or array", path)
	}

	out := make([dynamic]Account_Config, 0, len(raw_accounts))
	for raw, i in raw_accounts {
		obj, ok := raw.(json.Object)
		if !ok {
			accounts_destroy(out[:])
			return nil, fmt.aprintf("%s account %d is not an object", path, i)
		}
		cfg := Account_Config{
			source = "local",
			color = "#81a2be",
			scan_new = true,
			scan_cur = true,
			archive_max_bytes = DEFAULT_ARCHIVE_MAX_BYTES,
			archive_min_free_bytes = DEFAULT_ARCHIVE_MIN_FREE_BYTES,
		}
		cfg.id = clone_string_field(obj, "id")
		cfg.address = clone_string_field(obj, "address")
		cfg.display_name = clone_string_field(obj, "display_name")
		cfg.domain = clone_string_field(obj, "domain")
		cfg.color = clone_or_default(obj, "color", "#81a2be")
		cfg.source = clone_or_default(obj, "source", "local")
		cfg.ssh_host = clone_string_field(obj, "ssh_host")
		cfg.ssh_user = clone_string_field(obj, "ssh_user")
		cfg.ssh_key = clone_string_field(obj, "ssh_key")
		cfg.ssh_config = clone_string_field(obj, "ssh_config")
		cfg.inbox_path = clone_string_field(obj, "inbox_path")
		cfg.archive_path = clone_string_field(obj, "archive_path")
		if n := jsonutil.integer(jsonutil.get(obj, "archive_max_bytes")); n > 0 {
			cfg.archive_max_bytes = n
		}
		if n := jsonutil.integer(jsonutil.get(obj, "archive_min_free_bytes")); n > 0 {
			cfg.archive_min_free_bytes = n
		}
		if scan, ok := jsonutil.array(jsonutil.get(obj, "scan")); ok {
			cfg.scan_new = false
			cfg.scan_cur = false
			for item in scan {
				lower := strings.to_lower(jsonutil.str(item))
				switch lower {
				case "new": cfg.scan_new = true
				case "cur": cfg.scan_cur = true
				}
				delete(lower)
			}
		}
		if len(cfg.source) == 0 do cfg.source = "local"
		if cfg.source == "ssh" && len(cfg.ssh_key) == 0 {
			cfg.ssh_key = default_ssh_key_path()
		}
		if len(cfg.address) == 0 || len(cfg.inbox_path) == 0 {
			account_destroy(&cfg)
			for &item in out do account_destroy(&item)
			delete(out)
			return nil, fmt.aprintf("%s account %d needs address and inbox_path", path, i)
		}
		append(&out, cfg)
	}
	return out[:], ""
}

clone_string_field :: proc(obj: json.Object, key: string) -> string {
	value := jsonutil.str(jsonutil.get(obj, key))
	if len(value) == 0 do return ""
	return strings.clone(value)
}

clone_or_default :: proc(obj: json.Object, key, fallback: string) -> string {
	value := jsonutil.str(jsonutil.get(obj, key))
	if len(value) == 0 do return strings.clone(fallback)
	return strings.clone(value)
}

account_destroy :: proc(cfg: ^Account_Config) {
	delete(cfg.id)
	delete(cfg.address)
	delete(cfg.display_name)
	delete(cfg.domain)
	delete(cfg.color)
	delete(cfg.source)
	delete(cfg.ssh_host)
	delete(cfg.ssh_user)
	delete(cfg.ssh_key)
	delete(cfg.ssh_config)
	delete(cfg.inbox_path)
	delete(cfg.archive_path)
	cfg^ = {}
}

accounts_destroy :: proc(accounts: []Account_Config) {
	for i in 0 ..< len(accounts) do account_destroy(&accounts[i])
	delete(accounts)
}
