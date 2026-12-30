package main

import "core:math"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_drawer_width_clamps :: proc(t: ^testing.T) {
	app := App{width = 1440}
	testing.expectf(t, math.abs(drawer_base_width(&app) - 576) < 0.01,
		"default drawer width: got %.2f", drawer_base_width(&app))

	app.drawer_width = 100
	testing.expect_value(t, drawer_base_width(&app), DRAWER_MIN_W)

	app.drawer_width = 10000
	testing.expect_value(t, drawer_base_width(&app), drawer_max_width(&app))

	// A narrower window lowers the cap so the conversation always keeps its
	// usable width.
	app.width = 1120
	testing.expect_value(t, drawer_base_width(&app), drawer_max_width(&app))
}

@(test)
test_ui_text_sizes_are_integral :: proc(t: ^testing.T) {
	sizes := [?]f32{9.5, 10.0, 10.5, 11.0, 11.5, 12.0, 12.5, 13.0, 15.0}
	for size in sizes {
		px := ui_text_px(size)
		testing.expectf(t, px == math.round(px),
			"ui_text_px(%.1f) should be a whole pixel, got %.3f", size, px)
	}
}

@(test)
test_conversation_tab_attachments :: proc(t: ^testing.T) {
	tab: Conversation_Tab
	conversation_tab_init(&tab, "/tmp/session.jsonl", "test")
	defer conversation_tab_destroy(&tab)

	testing.expect(t, conversation_tab_add_attachment(&tab, "/tmp/a.png"))
	testing.expect(t, !conversation_tab_add_attachment(&tab, "/tmp/a.png"))
	testing.expect(t, conversation_tab_add_attachment(&tab, "/tmp/b.md"))
	testing.expect_value(t, len(tab.attachments), 2)
	testing.expect_value(t, tab.attachments[0], "/tmp/a.png")
	testing.expect_value(t, tab.attachments[1], "/tmp/b.md")

	conversation_tab_remove_attachment(&tab, 0)
	testing.expect_value(t, len(tab.attachments), 1)
	testing.expect_value(t, tab.attachments[0], "/tmp/b.md")

	conversation_tab_clear_attachments(&tab)
	testing.expect_value(t, len(tab.attachments), 0)
}

// The picker helpers re-exec their own binary. After an install swaps the
// binary on disk, /proc/self/exe reads "<path> (deleted)", which cannot be
// spawned; the resolver must fall back to /proc/self/exe instead.
@(test)
test_picker_helper_path_survives_deleted_exe :: proc(t: ^testing.T) {
	path := picker_helper_path()
	testing.expectf(t, len(path) > 0, "expected a spawnable helper path")
	testing.expectf(t, !strings.has_suffix(path, " (deleted)"), "helper path must not be the deleted name: %s", path)
	testing.expectf(t, os.exists(path) || path == "/proc/self/exe", "helper path must exist: %s", path)
}
