// Shared multiline prompt input used by MiAgent and MiMail. It deliberately
// draws a transparent ImGui frame over the caller's panel, supports
// Enter-to-submit with Ctrl/Shift-Enter newlines, paints a short hint, and
// renders an optional row of selector pills beside the send button.
package ui

Prompt_Input_Options :: struct {
	id:         cstring,
	buffer:     [^]u8,
	buffer_len: uint,
	hint:       string,
	rect:       Rect,
	font:       ^ImFont,
	font_size:  f32,
	theme:      Theme,
	refocus:    bool,
	flags:      ImGuiInputTextFlags,
}

prompt_input :: proc(list: ^ImDrawList, o: Prompt_Input_Options) -> (submitted, active: bool) {
	igPushStyleColor_Vec4(COL_FRAME_BG, ImVec4{0, 0, 0, 0})
	igPushStyleColor_Vec4(COL_FRAME_BG_HOVERED, ImVec4{0, 0, 0, 0})
	igPushStyleColor_Vec4(COL_FRAME_BG_ACTIVE, ImVec4{0, 0, 0, 0})
	mi_set_cursor_screen(o.rect.x, o.rect.y)
	if o.refocus do igSetKeyboardFocusHere(0)
	igSetNextItemWidth(o.rect.w)
	flags := o.flags
	if flags == 0 {
		flags = INPUT_TEXT_WORD_WRAP | INPUT_TEXT_CTRL_ENTER_FOR_NEWLINE | INPUT_TEXT_ENTER_RETURNS_TRUE
	}
	submitted = igInputTextMultiline(o.id, o.buffer, o.buffer_len,
		ImVec2{o.rect.w, o.rect.h}, flags, nil, nil)
	active = igIsItemActive()
	igPopStyleColor(3)
	if o.buffer[0] == 0 && o.font != nil {
		text_font(list, o.font, o.font_size,
			o.rect.x + mi_style_frame_padding_x(),
			o.rect.y + mi_style_frame_padding_y(),
			o.theme.fg_faint, o.hint)
	}
	return
}

// Prompt_Pill is one compact selector chip (provider, model, or effort) in the
// composer's bottom row.
Prompt_Pill :: struct {
	id:      cstring,
	prefix:  string,
	value:   string,
	tooltip: string,
	enabled: bool,
	max_w:   f32,
}

Prompt_Composer_Options :: struct {
	id:               cstring,
	buffer:           [^]u8,
	buffer_len:       uint,
	hint:             string,
	instruction:      string,
	rect:             Rect,
	font:             ^ImFont,
	font_size:        f32,
	theme:            Theme,
	refocus:          bool,
	running:          bool,
	disabled:         bool,
	show_attach:      bool,
	attach_tooltip:   string,
	pills:            []Prompt_Pill,
}

Prompt_Composer_Result :: struct {
	submitted:      bool,
	active:         bool,
	attach_clicked: bool,
	stop_clicked:   bool,
	pill_clicked:   int, // index into pills, or -1
}

prompt_pill_width :: proc(font: ^ImFont, p: Prompt_Pill) -> f32 {
	w: f32 = 0
	if len(p.prefix) > 0 {
		pw, _ := measure(font, 10.0, p.prefix)
		w += pw + 6
	}
	vw, _ := measure(font, 11.5, p.value)
	w += vw
	w += 12 + 12 + 8 // left pad, chevron, right pad
	if p.max_w > 0 && w > p.max_w do w = p.max_w
	return w
}

prompt_pill_draw :: proc(list: ^ImDrawList, id: cstring, x, y, w, h: f32, p: Prompt_Pill, font: ^ImFont, theme: Theme) -> bool {
	r := rect(x, y, w, h)
	clicked := hit(id, r)
	hovered := mi_hit_hovered()
	fill := theme.bg_raised
	if p.enabled {
		if hovered do fill = theme.bg_hover
		if mi_hit_active() do fill = theme.bg_active
	} else {
		fill = theme.bg_panel
	}
	panel(list, r, fill, 7, theme.border_soft, 1)

	px := r.x + 9
	if len(p.prefix) > 0 {
		ts := ui_text_px(10.0)
		text_font(list, font, 10.0, px, y + (h - ts) * 0.5, theme.fg_faint, p.prefix)
		pw, _ := measure(font, 10.0, p.prefix)
		px += pw + 6
	}
	fg := p.enabled ? theme.fg : theme.fg_faint
	avail := r.x + w - 20 - px
	if avail < 8 do avail = 8
	text_elided(list, font, 11.5, px, y + (h - ui_text_px(11.5)) * 0.5, avail, fg, p.value)
	if p.enabled {
		glyph_chevron_down(list, r.x + w - 11, y + h * 0.5, 3.2, theme.fg_faint)
		if hovered do mi_io_set_mouse_cursor(i32(CURSOR_HAND))
	}
	if hovered && len(p.tooltip) > 0 do tooltip(p.tooltip)
	return clicked && p.enabled
}

// prompt_composer is the complete input block shared by MiAgent and MiMail:
// multiline input, instruction line, optional selector pills, attachment
// button, send/stop controls, and the same disabled/send behavior in both apps.
prompt_composer :: proc(list: ^ImDrawList, o: Prompt_Composer_Options) -> (res: Prompt_Composer_Result) {
	res.pill_clicked = -1
	input_r := rect(o.rect.x + 14, o.rect.y + 10, o.rect.w - 28, 52)
	res.submitted, res.active = prompt_input(list, Prompt_Input_Options{
		id = o.id,
		buffer = o.buffer,
		buffer_len = o.buffer_len,
		hint = o.hint,
		rect = input_r,
		font = o.font,
		font_size = o.font_size,
		theme = o.theme,
		refocus = o.refocus,
	})

	row_y := o.rect.y + o.rect.h - 44
	btn_h: f32 = 30
	send_w: f32 = 58
	send_r := rect(o.rect.x + o.rect.w - 14 - send_w, row_y - 4, send_w, btn_h)
	has_text := o.buffer[0] != 0
	enabled := has_text && !o.running && !o.disabled
	send_bg := enabled ? o.theme.accent : o.theme.bg_raised
	send_fg := enabled ? o.theme.bg_deep : o.theme.fg_faint
	if button(list, cstr("##send"), send_r, "Send", o.font, 12.0, send_fg, send_bg,
		mix(send_bg, o.theme.fg, 0.08), mix(send_bg, o.theme.fg, 0.16), 8) && enabled {
		res.submitted = true
	}

	stop_r := rect(send_r.x - 38, send_r.y, 30, 30)
	if o.running {
		if button(list, cstr("##stop"), stop_r, "", o.font, 12.0, o.theme.fg, o.theme.bg_raised,
			mix(o.theme.bg_raised, o.theme.red, 0.18), mix(o.theme.bg_raised, o.theme.red, 0.30), 8) {
			res.stop_clicked = true
		}
		panel(list, rect(stop_r.x + 10, stop_r.y + 10, 10, 10), o.theme.red, 2)
	}

	if o.show_attach {
		attach_r := rect(o.rect.x + 14, row_y + 4, 30, 30)
		if icon_button(list, cstr("##attachfiles"), attach_r, "", o.font, 12.0, o.theme.fg_faint, o.theme.bg_hover, 6) {
			res.attach_clicked = true
		}
		attach_hovered := mi_hit_hovered()
		glyph_paperclip(list, attach_r.x + 15, attach_r.y + 15, 5.2, attach_hovered ? o.theme.fg : o.theme.fg_faint)
		if attach_hovered {
			mi_io_set_mouse_cursor(i32(CURSOR_HAND))
			tooltip(o.attach_tooltip)
		}
	}

	// Selector pills occupy the bottom row after the attach button; the
	// instruction hint moves right and is dropped when it would collide.
	right_limit := o.running ? stop_r.x : send_r.x
	pill_x := o.show_attach ? o.rect.x + 52 : o.rect.x + 14
	pill_y := row_y + 2
	pill_h: f32 = 26
	pills_end := pill_x
	for p, i in o.pills {
		pw := prompt_pill_width(o.font, p)
		gap: f32 = 6
		if pill_x + pw > right_limit - 10 do break
		if prompt_pill_draw(list, p.id, pill_x, pill_y, pw, pill_h, p, o.font, o.theme) {
			res.pill_clicked = i
		}
		pill_x += pw + gap
		pills_end = pill_x
	}

	if len(o.instruction) > 0 {
		hint_w, _ := measure(o.font, 11.0, o.instruction)
		hint_x := right_limit - 12 - hint_w
		if hint_x > pills_end + 8 {
			text_font(list, o.font, 11.0, hint_x, row_y + 7, o.theme.fg_faint, o.instruction)
		}
	}
	return
}
