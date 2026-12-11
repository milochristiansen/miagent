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
