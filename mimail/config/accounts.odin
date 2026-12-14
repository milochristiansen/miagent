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

Server_Config :: struct {
	source:                 string, // "local" | "ssh"
	ssh_host:               string,
	ssh_user:               string,
	ssh_key:                string,
	ssh_config:             string,
	archive_root:           string,
	archive_max_bytes:      i64,
	archive_min_free_bytes: i64,
}

Identity_Config :: struct {
	address:      string,
	display_name: string,
	signature_md: string,
}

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
	send:                   bool,
	identities:             [dynamic]Identity_Config,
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

accounts_load :: proc() -> (accounts: []Account_Config, server: Server_Config, note: string) {
	path := accounts_path()
	defer delete(path)
	if !os.exists(path) do return nil, {}, ""
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return nil, {}, fmt.aprintf("reading %s: %v", path, err)
	defer delete(data)
	value, perr := json.parse_string(string(data))
	if perr != nil do return nil, {}, fmt.aprintf("parsing %s: %v", path, perr)
	defer json.destroy_value(value)

	raw_accounts: []json.Value
	root_obj: json.Object
	if obj, ok := value.(json.Object); ok {
		root_obj = obj
		if list, has_list := jsonutil.array(jsonutil.get(obj, "accounts")); has_list {
			raw_accounts = list[:]
		} else {
			raw_accounts = []json.Value{value}
		}
	} else if list, ok := value.(json.Array); ok {
		raw_accounts = list[:]
	} else {
		return nil, {}, fmt.aprintf("%s is not an account object or array", path)
	}
	if server_obj, ok := jsonutil.object(jsonutil.get(root_obj, "server")); ok {
		server.source = clone_or_default(server_obj, "source", "ssh")
		server.ssh_host = clone_string_field(server_obj, "ssh_host")
		server.ssh_user = clone_string_field(server_obj, "ssh_user")
		server.ssh_key = clone_string_field(server_obj, "ssh_key")
		server.ssh_config = clone_string_field(server_obj, "ssh_config")
		server.archive_root = clone_string_field(server_obj, "archive_root")
		server.archive_max_bytes = DEFAULT_ARCHIVE_MAX_BYTES
		server.archive_min_free_bytes = DEFAULT_ARCHIVE_MIN_FREE_BYTES
		if n := jsonutil.integer(jsonutil.get(server_obj, "archive_max_bytes")); n > 0 {
			server.archive_max_bytes = n
		}
		if n := jsonutil.integer(jsonutil.get(server_obj, "archive_min_free_bytes")); n > 0 {
			server.archive_min_free_bytes = n
		}
	}

	out := make([dynamic]Account_Config, 0, len(raw_accounts))
	for raw, i in raw_accounts {
		obj, ok := raw.(json.Object)
		if !ok {
			accounts_destroy(out[:])
			server_destroy(&server)
			return nil, {}, fmt.aprintf("%s account %d is not an object", path, i)
		}
		cfg := Account_Config{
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
		legacy_source := clone_string_field(obj, "source")
		if len(server.source) > 0 {
			cfg.source = strings.clone(server.source)
			if len(legacy_source) > 0 do delete(legacy_source)
		} else if len(legacy_source) > 0 {
			cfg.source = legacy_source
			legacy_source = ""
		} else {
			cfg.source = strings.clone("local")
		}
		if len(legacy_source) > 0 do delete(legacy_source)
		if len(server.ssh_host) > 0 {
			cfg.ssh_host = strings.clone(server.ssh_host)
		} else {
			cfg.ssh_host = clone_string_field(obj, "ssh_host")
		}
		if len(server.ssh_user) > 0 {
			cfg.ssh_user = strings.clone(server.ssh_user)
		} else {
			cfg.ssh_user = clone_string_field(obj, "ssh_user")
		}
		if len(server.ssh_key) > 0 {
			cfg.ssh_key = strings.clone(server.ssh_key)
		} else {
			cfg.ssh_key = clone_string_field(obj, "ssh_key")
		}
		if len(server.ssh_config) > 0 {
			cfg.ssh_config = strings.clone(server.ssh_config)
		} else {
			cfg.ssh_config = clone_string_field(obj, "ssh_config")
		}
		cfg.inbox_path = clone_string_field(obj, "inbox_path")
		cfg.archive_path = clone_string_field(obj, "archive_path")
		if n := jsonutil.integer(jsonutil.get(obj, "archive_max_bytes")); n > 0 {
			cfg.archive_max_bytes = n
		}
		if n := jsonutil.integer(jsonutil.get(obj, "archive_min_free_bytes")); n > 0 {
			cfg.archive_min_free_bytes = n
		}
		// Sending is opt-in per inbox in new configs. Legacy configs without a
		// send/identities field keep the old one-identity-per-inbox behavior.
		_, has_send := obj["send"]
		_, has_identities := obj["identities"]
		cfg.send = true
		if has_send || has_identities {
			cfg.send = false
			if sv, ok := obj["send"].(json.Boolean); ok do cfg.send = bool(sv)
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
		if len(cfg.source) == 0 {
			delete(cfg.source)
			cfg.source = strings.clone("local")
		}
		if cfg.source == "ssh" && len(cfg.ssh_key) == 0 {
			delete(cfg.ssh_key)
			cfg.ssh_key = default_ssh_key_path()
		}
		if identities_raw, has_identities := jsonutil.array(jsonutil.get(obj, "identities")); has_identities {
			for ident_raw in identities_raw {
				ident_obj, ident_ok := ident_raw.(json.Object)
				if !ident_ok do continue
				ident := Identity_Config{
					address = clone_string_field(ident_obj, "address"),
					display_name = clone_or_default(ident_obj, "display_name", cfg.display_name),
					signature_md = clone_string_field(ident_obj, "signature_md"),
				}
				if len(ident.address) > 0 do append(&cfg.identities, ident)
				else {
					delete(ident.address); delete(ident.display_name); delete(ident.signature_md)
				}
			}
		}
		if len(cfg.identities) == 0 && cfg.send && len(cfg.address) > 0 {
			append(&cfg.identities, Identity_Config{
				address = strings.clone(cfg.address),
				display_name = strings.clone(cfg.display_name),
			})
		}
		if len(cfg.address) == 0 || len(cfg.inbox_path) == 0 {
			account_destroy(&cfg)
			for &item in out do account_destroy(&item)
			delete(out)
			server_destroy(&server)
			return nil, {}, fmt.aprintf("%s account %d needs address and inbox_path", path, i)
		}
		append(&out, cfg)
	}
	return out[:], server, ""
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
	for &ident in cfg.identities {
		delete(ident.address)
		delete(ident.display_name)
		delete(ident.signature_md)
	}
	delete(cfg.identities)
	cfg^ = {}
}

server_destroy :: proc(server: ^Server_Config) {
	delete(server.source)
	delete(server.ssh_host)
	delete(server.ssh_user)
	delete(server.ssh_key)
	delete(server.ssh_config)
	delete(server.archive_root)
	server^ = {}
}

accounts_destroy :: proc(accounts: []Account_Config) {
	for i in 0 ..< len(accounts) do account_destroy(&accounts[i])
	delete(accounts)
}
