// MiMail keeps all of its state under <miagent config>/mimail/.
package mailconfig

import "core:fmt"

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
