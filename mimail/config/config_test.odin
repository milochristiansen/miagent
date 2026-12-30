package mailconfig

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_save_and_load_config :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/mimail-config-test-%d", os.get_pid())
	os.remove_all(root)
	defer os.remove_all(root)
	old, had_old := os.lookup_env("MIAGENT_CONFIG_DIR", context.temp_allocator)
	defer {
		if had_old {
			_ = os.set_env("MIAGENT_CONFIG_DIR", old)
		} else {
			os.unset_env("MIAGENT_CONFIG_DIR")
		}
	}
	if err := os.set_env("MIAGENT_CONFIG_DIR", root); !testing.expectf(t, err == nil, "set env: %v", err) do return

	cfg, note := load()
	testing.expect_value(t, note, "")
	testing.expect(t, cfg.system_notifications)

	cfg.quiet_start = strings.clone("22:00")
	cfg.quiet_end = strings.clone("07:00")
	cfg.system_notifications = false
	cfg.sync_minutes = 15
	cfg.model = Model_Selection{
		provider = strings.clone("opencode-go"),
		model = strings.clone("glm-5.3"),
		effort = strings.clone("high"),
	}
	cfg.brief_model = strings.clone("opencode-go/gpt-5.6-luna")
	cfg.proofread_model = strings.clone("opencode-go/glm-5.3")
	testing.expect_value(t, save(cfg), "")
	destroy(&cfg)

	loaded, lnote := load()
	defer destroy(&loaded)
	testing.expect_value(t, lnote, "")
	testing.expect(t, !loaded.system_notifications)
	testing.expect_value(t, loaded.quiet_start, "22:00")
	testing.expect_value(t, loaded.quiet_end, "07:00")
	testing.expect_value(t, loaded.sync_minutes, 15)
	testing.expect_value(t, loaded.model.provider, "opencode-go")
	testing.expect_value(t, loaded.model.model, "glm-5.3")
	testing.expect_value(t, loaded.model.effort, "high")
	testing.expect_value(t, loaded.brief_model, "opencode-go/gpt-5.6-luna")
	testing.expect_value(t, loaded.proofread_model, "opencode-go/glm-5.3")
}
