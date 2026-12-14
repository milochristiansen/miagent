// MiMail-specific settings. Shared model/provider settings stay in the parent
// ~/.config/miagent/.env; this file holds mail UI and notification policy.
package mailconfig

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import shared_config "../../shared/config"

CONFIG_FILE :: "config.json"

Mail_Config :: struct {
	system_notifications: bool,
	quiet_start:          string,
	quiet_end:            string,
	sync_minutes:         int,
}

config_dir :: proc() -> string {
	base := shared_config.config_dir_path()
	defer delete(base)
	return fmt.aprintf("%s/mimail", base)
}

config_path :: proc() -> string {
	dir := config_dir()
	defer delete(dir)
	return fmt.aprintf("%s/%s", dir, CONFIG_FILE)
}

load :: proc() -> (cfg: Mail_Config, note: string) {
	cfg = Mail_Config{system_notifications = true}
	path := config_path()
	defer delete(path)
	if !os.exists(path) do return cfg, ""
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return cfg, fmt.aprintf("reading %s: %v", path, err)
	defer delete(data)
	value, perr := json.parse_string(string(data))
	if perr != nil do return cfg, fmt.aprintf("parsing %s: %v", path, perr)
	defer json.destroy_value(value)
	obj, ok := value.(json.Object)
	if !ok do return cfg, fmt.aprintf("%s is not a JSON object", path)
	if v, ok := obj["system_notifications"].(json.Boolean); ok {
		cfg.system_notifications = bool(v)
	}
	if v, ok := obj["quiet_start"].(json.String); ok {
		cfg.quiet_start = strings.clone(string(v))
	}
	if v, ok := obj["quiet_end"].(json.String); ok {
		cfg.quiet_end = strings.clone(string(v))
	}
	#partial switch v in obj["sync_minutes"] {
	case json.Integer: cfg.sync_minutes = int(v)
	case json.Float: cfg.sync_minutes = int(v)
	}
	return cfg, ""
}

save :: proc(cfg: Mail_Config) -> string {
	dir := config_dir()
	defer delete(dir)
	if err := os.make_directory_all(dir); err != nil && !os.exists(dir) {
		return fmt.aprintf("creating %s: %v", dir, err)
	}
	path := config_path()
	defer delete(path)
	obj := make(json.Object)
	obj[strings.clone("system_notifications")] = json.Boolean(cfg.system_notifications)
	obj[strings.clone("quiet_start")] = json.String(strings.clone(cfg.quiet_start))
	obj[strings.clone("quiet_end")] = json.String(strings.clone(cfg.quiet_end))
	obj[strings.clone("sync_minutes")] = json.Integer(cfg.sync_minutes)
	data, err := json.marshal(obj)
	json.destroy_value(obj)
	if err != nil do return "encoding config failed"
	defer delete(data)
	if werr := os.write_entire_file(path, data); werr != nil {
		return fmt.aprintf("writing %s: %v", path, werr)
	}
	return ""
}

destroy :: proc(cfg: ^Mail_Config) {
	if len(cfg.quiet_start) > 0 do delete(cfg.quiet_start)
	if len(cfg.quiet_end) > 0 do delete(cfg.quiet_end)
	cfg^ = {}
}
