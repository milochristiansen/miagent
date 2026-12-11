// MiMail keeps all of its state under <miagent config>/mimail/. The old
// ~/.local/share/mimail location is migrated once when it is safe to do so.
package mailconfig

import "core:fmt"
import "core:os"

data_path :: proc() -> string {
	dir := config_dir()
	defer delete(dir)
	return fmt.aprintf("%s/data", dir)
}

sessions_path :: proc() -> string {
	dir := config_dir()
	defer delete(dir)
	return fmt.aprintf("%s/sessions", dir)
}

legacy_data_path :: proc() -> string {
	home, err := os.user_home_dir(context.temp_allocator)
	if err != nil || len(home) == 0 do return ""
	return fmt.aprintf("%s/.local/share/mimail", home)
}

migrate_legacy_data_dir :: proc(force := false) -> string {
	if !force {
		// Never migrate the user's real home data into a test/custom config.
		if len(os.get_env("MIAGENT_CONFIG_DIR", context.temp_allocator)) > 0 do return ""
	}
	new_dir := data_path()
	defer delete(new_dir)
	if os.exists(new_dir) do return ""
	old_dir := legacy_data_path()
	defer delete(old_dir)
	if len(old_dir) == 0 || !os.exists(old_dir) do return ""
	parent := config_dir()
	defer delete(parent)
	if err := os.make_directory_all(parent); err != nil && !os.exists(parent) {
		return fmt.aprintf("creating %s: %v", parent, err)
	}
	if err := os.rename(old_dir, new_dir); err != nil {
		return fmt.aprintf("moving %s to %s: %v", old_dir, new_dir, err)
	}
	return ""
}

config_dir_path :: proc() -> string {
	return config_dir()
}
