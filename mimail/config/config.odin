// MiMail-specific settings. Shared model/provider settings stay in the parent
// ~/.config/miagent/.env; this file holds mail UI and notification policy.
package mailconfig

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import shared_config "../../shared/config"

CONFIG_FILE :: "config.json"

// Model_Selection mirrors harness.Selection in MiMail's own config file. The
// model reference is stored as provider + model id; effort may be empty.
Model_Selection :: struct {
	provider: string,
	model:    string,
	effort:   string,
}

Mail_Config :: struct {
	system_notifications: bool,
	quiet_start:          string,
	quiet_end:            string,
	sync_minutes:         int,
	// Agent model selection, plus optional per-feature model refs
	// ("provider/model") for the daily brief and draft proofreading.
	model:           Model_Selection,
	brief_model:     string,
	proofread_model: string,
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
	if mo, ok := obj["model"].(json.Object); ok {
		if v, vok := mo["provider"].(json.String); vok do cfg.model.provider = strings.clone(string(v))
		if v, vok := mo["model"].(json.String); vok do cfg.model.model = strings.clone(string(v))
		if v, vok := mo["effort"].(json.String); vok do cfg.model.effort = strings.clone(string(v))
	}
	if v, ok := obj["brief_model"].(json.String); ok do cfg.brief_model = strings.clone(string(v))
	if v, ok := obj["proofread_model"].(json.String); ok do cfg.proofread_model = strings.clone(string(v))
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
	if len(cfg.model.provider) > 0 || len(cfg.model.model) > 0 || len(cfg.model.effort) > 0 {
		mo := make(json.Object)
		if len(cfg.model.provider) > 0 do mo[strings.clone("provider")] = json.String(strings.clone(cfg.model.provider))
		if len(cfg.model.model) > 0 do mo[strings.clone("model")] = json.String(strings.clone(cfg.model.model))
		if len(cfg.model.effort) > 0 do mo[strings.clone("effort")] = json.String(strings.clone(cfg.model.effort))
		obj[strings.clone("model")] = mo
	}
	if len(cfg.brief_model) > 0 do obj[strings.clone("brief_model")] = json.String(strings.clone(cfg.brief_model))
	if len(cfg.proofread_model) > 0 do obj[strings.clone("proofread_model")] = json.String(strings.clone(cfg.proofread_model))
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
	delete(cfg.quiet_start)
	delete(cfg.quiet_end)
	cfg.quiet_start = ""
	cfg.quiet_end = ""
	delete(cfg.model.provider)
	delete(cfg.model.model)
	delete(cfg.model.effort)
	cfg.model = {}
	delete(cfg.brief_model)
	delete(cfg.proofread_model)
	cfg^ = {}
}
