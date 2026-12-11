package main

import "core:fmt"
import "core:os"
import "core:time"
import glfw "vendor:glfw"

// Wayland/X11 may ask us to repaint after the surface is exposed or resized by
// the compositor even when no input arrived.
window_refresh_requested: bool

on_window_refresh :: proc "c" (window: glfw.WindowHandle) {
	window_refresh_requested = true
}

// ImGui's GLFW backend intentionally ignores GLFW_REPEAT events and implements
// typematic repeat itself. Non-text keys such as arrows and backspace therefore
// produce no queued ImGui input event, so an on-demand renderer must wake on the
// repeat callback explicitly.
key_repeat_requested: bool

on_key :: proc "c" (window: glfw.WindowHandle, key, scancode, action, mods: i32) {
	if action == glfw.REPEAT do key_repeat_requested = true
	ImGui_ImplGlfw_KeyCallback(cast(^GLFWwindow)window, key, scancode, action, mods)
}

main :: proc() {
	// Hidden child mode for the XDG portal folder picker. This runs before
	// GLFW is initialized, so the helper has no window or other GUI state.
	args := os.args
	if len(args) >= 2 && (args[1] == FOLDER_PICKER_FLAG || args[1] == FILES_PICKER_FLAG) {
		folder_picker_helper(args)
		return
	}

	// GLFW 3.5 can run natively on Wayland or through XWayland. Let a launch
	// select the platform explicitly; this is useful for isolating driver
	// paths and as a workaround for compositor/EGL driver leaks.
	// Global GUI settings live beside the agent's .env. Load them first so the
	// window opens at its previous position and size.
	gui, gui_note := gui_config_load()
	defer gui_config_destroy(&gui)

	win_cfg := Window_Config{
		title = "MiAgent Desktop",
		width = i32(gui.window.width),
		height = i32(gui.window.height),
		min_width = GUI_MIN_WINDOW_W,
		min_height = GUI_MIN_WINDOW_H,
		x = i32(gui.window.x),
		y = i32(gui.window.y),
		has_position = gui.window.has_position,
		platform = window_platform_from_env("MIAGENT_GLFW_PLATFORM", ""),
		ui_px = ui_text_px(UI_PX),
		mono_px = MONO_PX,
	}
	win_state, win_err := window_open(win_cfg)
	if len(win_err) > 0 {
		fmt.eprintln(win_err)
		delete(win_err)
		return
	}
	defer window_destroy(&win_state)
	win := win_state.handle
	th := win_state.th
	glfw.SetWindowRefreshCallback(win, on_window_refresh)
	// ImGui installs the default key callback during backend init. Replace it
	// with ours so key-repeat events also wake the on-demand renderer.
	glfw.SetKeyCallback(win, on_key)

	// Terminal colors and fonts come from compiled-in defaults plus the
	// optional theme.json in the MiAgent configuration directory.
	fmt.printf("theme: %s (font_size %.1f)\n", th.source, win_state.theme.font_size)
	if len(win_state.theme_note) > 0 {
		if len(gui_note) > 0 {
			combined := fmt.aprintf("%s\n%s", gui_note, win_state.theme_note)
			delete(gui_note)
			gui_note = combined
		} else {
			gui_note = fmt.aprintf("%s", win_state.theme_note)
		}
	}

	app := App{}
	app_init(&app, win_state.fonts, th, &gui, gui_note)
	if len(os.get_env("MIAGENT_SESSIONS", context.temp_allocator)) > 0 do app.session_picker_open = true
	defer app_destroy(&app)

	shot := os.get_env("MIAGENT_SCREENSHOT", context.allocator)
	profile := len(os.get_env("MIAGENT_PROFILE", context.temp_allocator)) > 0
	frame_count := 0
	render_count := 0
	start_time := glfw.GetTime()

	last_render: f64 = -1000.0
	next_frame_at: f64 = 0
	prev_fw: i32 = -1
	prev_fh: i32 = -1
	prev_focused := false

	for !glfw.WindowShouldClose(win) {
		glfw.PollEvents()
		focused := glfw.GetWindowAttrib(win, glfw.FOCUSED) != 0
		app.window_focused = focused
		fw, fh := glfw.GetFramebufferSize(win)
		pending_input := mi_io_input_pending_count() > 0
		repeat_pending := key_repeat_requested
		key_repeat_requested = false
		forced := frame_count < 3 || fw != prev_fw || fh != prev_fh ||
			focused != prev_focused || window_refresh_requested ||
			repeat_pending || len(shot) > 0
		realtime := app_wants_realtime_frames(&app)
		animating := app_wants_animation_frames(&app)
		was_animating := animating
		now := glfw.GetTime()

		// A worker can start a turn or emit an event while the UI is sleeping
		// on a long idle timer. Shorten the next wakeup as soon as that happens
		// so streaming stays responsive without returning to a 60 Hz swap loop.
		if realtime && next_frame_at > now + 1.0 / 30.0 {
			next_frame_at = now + 1.0 / 30.0
		}

		// Build and present a frame only when something needs it. In
		// particular, do not touch the GL/compositor swap path just because the
		// event loop woke up: repeated no-op presents are exactly what lets a
		// compositor/EGL driver leak slowly while the app is idle.
		if !(forced || pending_input || animating || glfw.GetTime() >= next_frame_at) {
			if focused {
				time.sleep(4 * time.Millisecond)
			} else {
				time.sleep(50 * time.Millisecond)
			}
			continue
		}
		window_refresh_requested = false

		if _, _, frame_ok := window_new_frame(&win_state); !frame_ok do continue

		frame_start := time.tick_now()
		app_changed := app_frame(&app)
		frame_count += 1
		if profile && (frame_count <= 3 || frame_count % 60 == 0) {
			view := app_active_view(&app)
			fmt.eprintf("frame %d: %.2f ms, %d messages, %d selection cells, %d presents\n",
				frame_count,
				time.duration_milliseconds(time.tick_since(frame_start)),
				len(view.messages), len(view.sel.items), render_count)
		}

		now = glfw.GetTime()
		animating = app_wants_animation_frames(&app)
		realtime = app_wants_realtime_frames(&app)
		changed := forced || pending_input || repeat_pending || app_changed ||
			animating || was_animating

		// Streaming deltas and shell output can arrive faster than the eye can
		// use them. Coalesce non-input updates to 20 Hz; animations still run at
		// the display rate.
		if !animating && !forced && !pending_input && app_changed &&
		   now - last_render < 1.0 / 20.0 {
			changed = false
		}

		// Keep spinners, status cards, and text cursors alive at low rates.
		if !changed && realtime && now - last_render >= 0.25 {
			changed = true
		}
		if !changed && mi_io_want_text_input() != 0 && now - last_render >= 0.5 {
			changed = true
		}
		if !changed && app.mcp_configured && now - last_render >= 1.0 {
			changed = true
		}

		window_present(&win_state, changed)
		if changed {
			last_render = now
			render_count += 1
		}

		// Schedule the next frame. Animations need every loop; background work
		// is polled at 30 Hz; a focused idle window keeps a slow repaint timer
		// for compositor/expose safety, and an unfocused one waits for events.
		switch {
		case animating:
			next_frame_at = now
		case realtime:
			next_frame_at = now + 1.0 / 30.0
		case mi_io_want_text_input() != 0:
			next_frame_at = now + 0.5
		case app.mcp_configured:
			next_frame_at = now + 1.0
		case focused:
			next_frame_at = now + 2.0
		case:
			next_frame_at = now + 3600.0
		}

		prev_fw = fw
		prev_fh = fh
		prev_focused = focused

		if len(shot) > 0 && glfw.GetTime() - start_time > 2.0 {
			capture_framebuffer(fw, fh, shot)
			break
		}

		free_all(context.temp_allocator)
	}

	// A screenshot run is a development aid; do not let it rewrite the user's
	// normal window geometry or project list.
	if len(shot) == 0 {
		capture_window_metrics(&gui, win)
		app_sync_gui_config(&app, &gui)
		if err := gui_config_save(&gui); err != "" {
			fmt.eprintln("gui config:", err)
		}
	}
}

capture_window_metrics :: proc(gui: ^Gui_Config, win: glfw.WindowHandle) {
	w, h := glfw.GetWindowSize(win)
	if w > 0 && h > 0 {
		gui.window.width = int(w)
		gui.window.height = int(h)
	}
	x, y := glfw.GetWindowPos(win)
	gui.window.x = int(x)
	gui.window.y = int(y)
	gui.window.has_position = true
}
