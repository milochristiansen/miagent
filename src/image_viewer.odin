// The expanded image overlay lives in MiAgent because it owns App state
// (window size, theme, fonts, and mouse). The cache/loading/drawing helpers it
// calls are shared with MiMail through the markdown package.
package main

// draw_image_viewer is a top-level overlay drawn after every other panel. It
// uses the foreground draw list so the image cannot end up underneath a window
// that was created later in the frame.
draw_image_viewer :: proc(app: ^App) {
	v := &app.image_viewer
	if !v.open || v.asset == nil || v.asset.texture == 0 {
		if v.open do image_viewer_close(v)
		return
	}

	if !mi_begin_overlay("##imageviewer", 0, 0, app.width, app.height) {
		igEnd()
		return
	}
	defer igEnd()

	th := app.th
	mi_io_set_mouse_cursor(i32(CURSOR_ARROW))
	// A full-screen invisible item makes the overlay own hover and click
	// handling, keeping the UI underneath inert.
	_ = hit(cstr("##imageviewerblock"), rect(0, 0, app.width, app.height))

	if igIsKeyPressed_Bool(KEY_ESCAPE, false) {
		app.shortcut_fired = true
		image_viewer_close(v)
		return
	}

	list := igGetForegroundDrawList_Nil()
	panel(list, rect(0, 0, app.width, app.height), rgb(0, 0, 0, 0.84), 0)

	margin := IMAGE_VIEW_MARGIN
	area := rect(margin, margin, max(app.width - margin * 2, 40), max(app.height - margin * 2, 40))
	fit := image_fit_rect(v.asset.width, v.asset.height, area.w, area.h, true, IMAGE_VIEW_MAX_SCALE)
	img := rect(
		area.x + (area.w - fit.w) * 0.5,
		area.y + (area.h - fit.h) * 0.5,
		fit.w,
		fit.h,
	)

	panel(list, rect(img.x - 10, img.y - 10, img.w + 20, img.h + 20), rgb(0, 0, 0, 0.35), 10)
	mi_draw_image(
		list,
		u64(v.asset.texture),
		img.x,
		img.y,
		img.x + img.w,
		img.y + img.h,
		0, 0, 1, 1,
		color_u32(rgb(255, 255, 255)),
		6,
	)
	panel(list, img, {0, 0, 0, 0}, 6, alpha(th.fg, 0.16), 1)

	label := "Open externally"
	tw, _ := measure(app.f.ui, 12.0, label)
	btn := rect(0, 0, tw + 24, 28)
	btn.x = img.x + img.w - btn.w - 10
	btn.y = img.y + 10
	if img.w < btn.w + 32 || img.h < 56 {
		btn.x = img.x + img.w - btn.w
		btn.y = max(img.y - btn.h - 8, area.y)
	}
	over_btn := rect_contains(btn, app.mouse.x, app.mouse.y)
	fill := alpha(th.bg_raised, over_btn ? 0.96 : 0.72)
	panel(list, btn, fill, 6, alpha(th.fg, over_btn ? 0.22 : 0.10), 1)
	ts := ui_text_px(12.0)
	text_font(list, app.f.ui, 12.0, btn.x + 12, btn.y + (btn.h - ts) * 0.5 - ts * 0.06,
		over_btn ? th.fg : th.fg_dim, label)

	over_img := rect_contains(img, app.mouse.x, app.mouse.y)
	if over_btn || over_img do mi_io_set_mouse_cursor(i32(CURSOR_HAND))

	if igIsMouseClicked_Bool(0, false) {
		if over_btn {
			image_open_external(v.asset)
		} else {
			// Clicking the image returns to the conversation. A click on the
			// dimmed backdrop behaves the same way.
			image_viewer_close(v)
		}
	}
}
