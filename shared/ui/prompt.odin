// Shared multiline prompt input used by MiAgent and MiMail. It deliberately
// draws a transparent ImGui frame over the caller's panel, supports
// Enter-to-submit with Ctrl/Shift-Enter newlines, and paints a short hint.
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
}

Prompt_Composer_Result :: struct {
	submitted:     bool,
	active:        bool,
	attach_clicked: bool,
	stop_clicked:  bool,
}

// prompt_composer is the complete input block shared by MiAgent and MiMail:
// multiline input, instruction line, attachment button, send/stop controls, and
// the same disabled/send behavior in both apps.
prompt_composer :: proc(list: ^ImDrawList, o: Prompt_Composer_Options) -> (res: Prompt_Composer_Result) {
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

	if len(o.instruction) > 0 {
		hint_x := o.show_attach ? o.rect.x + 52 : o.rect.x + 14
		hint_w, _ := measure(o.font, 11.0, o.instruction)
		right_limit := o.running ? stop_r.x : send_r.x
		if hint_x + hint_w < right_limit - 12 {
			text_font(list, o.font, 11.0, hint_x, row_y + 7, o.theme.fg_faint, o.instruction)
		}
	}
	return
}
