// Shared installation paths. Both MiAgent and MiMail read the same
// ~/.config/miagent directory for model provider settings and theme, even
// though their mail state and sessions live elsewhere.
package config

import "core:fmt"
import "core:os"
import "core:strings"

CONFIG_DIR_ENV :: "MIAGENT_CONFIG_DIR"

// config_dir_path resolves the installation configuration directory without
// loading dotenv files: MIAGENT_CONFIG_DIR when set, otherwise
// $XDG_CONFIG_HOME/miagent or ~/.config/miagent.
config_dir_path :: proc() -> string {
	if dir := os.get_env(CONFIG_DIR_ENV, context.temp_allocator); len(dir) > 0 {
		return strings.clone(dir)
	}
	base := os.get_env("XDG_CONFIG_HOME", context.temp_allocator)
	if len(base) == 0 || base[0] != '/' {
		home, err := os.user_home_dir(context.temp_allocator)
		if err != nil || len(home) == 0 do home = "."
		base = fmt.tprintf("%s/.config", home)
	}
	if len(base) > 0 && base[len(base) - 1] == '/' {
		return fmt.aprintf("%smiagent", base)
	}
	return fmt.aprintf("%s/miagent", base)
}
