// Shared provider/model/effort selector menu. Drawn as a top-level overlay so
// it can cover the composer and transcript without fighting other panels.
package ui

Pill_Menu_Kind :: enum i32 {
	None,
	Provider,
	Model,
	Effort,
}

Pill_Menu_State :: struct {
	scroll:    f32,
	key_index: int,
}

Pill_Menu_Item :: struct {
	label:    string,
	meta:     string,
	selected: bool,
	disabled: bool,
}

Pill_Menu_Options :: struct {
	id:          cstring,
	block_id:    cstring,
	anchor:      Rect,
	title:       string,
	items:       []Pill_Menu_Item,
	footer:      string,
	mouse:       ImVec2,
	screen_w:    f32,
	screen_h:    f32,
	font:        ^ImFont,
	theme:       Theme,
	empty_text:  string,
}

Pill_Menu_Result :: struct {
	chosen:         int,
	dismissed:      bool,
	footer_clicked: bool,
}

pill_menu :: proc(o: Pill_Menu_Options, state: ^Pill_Menu_State) -> (res: Pill_Menu_Result) {
	res.chosen = -1
	if !mi_begin_overlay(o.id, 0, 0, o.screen_w, o.screen_h) {
		igEnd()
		res.dismissed = true
		return
	}
	defer igEnd()

	list := igGetWindowDrawList()
	th := o.theme
	font := o.font
	item_h: f32 = 30
	header_h: f32 = 34
	footer_h: f32 = len(o.footer) > 0 ? 34 : 0
	menu_w := max(o.anchor.w, f32(260))
	menu_w = min(menu_w, o.screen_w - 16)
	list_h := f32(len(o.items)) * item_h
	if list_h > 320 do list_h = 320
	if len(o.items) == 0 do list_h = 40
	if len(o.items) == 0 && len(o.empty_text) > 0 do list_h = 46
	menu_h := header_h + list_h + footer_h + 8

	mx := clamp(o.anchor.x, f32(8), max(f32(8), o.screen_w - menu_w - 8))
	my := o.anchor.y - menu_h - 6
	if my < 8 do my = o.anchor.y + o.anchor.h + 6
	if my + menu_h > o.screen_h - 8 do my = max(f32(8), o.screen_h - 8 - menu_h)
	menu_rect := rect(mx, my, menu_w, menu_h)

	panel(list, menu_rect, th.bg_panel, 9, th.border, 1)
	text_font(list, font, 11.5, mx + 12, my + 10, th.fg_dim, o.title)

	list_y := my + header_h
	list_x := mx + 4
	list_w := menu_w - 8

	// Keyboard navigation skips disabled entries.
	step_key :: proc(items: []Pill_Menu_Item, from, delta: int) -> int {
		if len(items) == 0 do return -1
		i := from
		if i < 0 || i >= len(items) do i = delta > 0 ? -1 : len(items)
		for _ in 0 ..< len(items) {
			i = (i + delta + len(items)) % len(items)
			if !items[i].disabled do return i
		}
		return -1
	}

	if igIsKeyPressed_Bool(KEY_ESCAPE, false) {
		res.dismissed = true
		return
	}
	if igIsKeyPressed_Bool(KEY_DOWN, true) {
		state.key_index = step_key(o.items, state.key_index, 1)
		// Keep the keyboard row visible.
		if state.key_index >= 0 {
			row_top := f32(state.key_index) * item_h
			if row_top < state.scroll do state.scroll = row_top
			if row_top + item_h > state.scroll + list_h do state.scroll = row_top + item_h - list_h
		}
	}
	if igIsKeyPressed_Bool(KEY_UP, true) {
		state.key_index = step_key(o.items, state.key_index, -1)
		if state.key_index >= 0 {
			row_top := f32(state.key_index) * item_h
			if row_top < state.scroll do state.scroll = row_top
			if row_top + item_h > state.scroll + list_h do state.scroll = row_top + item_h - list_h
		}
	}
	if igIsKeyPressed_Bool(KEY_ENTER, false) && state.key_index >= 0 && state.key_index < len(o.items) {
		if !o.items[state.key_index].disabled do res.chosen = state.key_index
	}

	if rect_contains(menu_rect, o.mouse.x, o.mouse.y) {
		wheel := mi_io_wheel()
		if wheel != 0 do state.scroll -= wheel * 40
	}
	max_scroll := max(f32(0), f32(len(o.items)) * item_h - list_h)
	if state.scroll < 0 do state.scroll = 0
	if state.scroll > max_scroll do state.scroll = max_scroll

	// Items claim hover before the full-screen blocker below, so a click inside
	// a row selects it and a click anywhere else dismisses the menu.
	mi_clip_push(list, list_x, list_y, list_x + list_w, list_y + list_h)
	if len(o.items) == 0 && len(o.empty_text) > 0 {
		text_font(list, font, 11.5, list_x + 10, list_y + 14, th.fg_faint, o.empty_text)
	}
	idbuf: [64]u8
	for item, i in o.items {
		y := list_y + f32(i) * item_h - state.scroll
		if y + item_h <= list_y || y >= list_y + list_h do continue
		row := rect(list_x, y, list_w, item_h)
		row_id := id_cstr(idbuf[:], "%s-row-%d", o.id, i)
		row_clicked := hit(row_id, row)
		hovered := mi_hit_hovered()
		kb := state.key_index == i
		if hovered && !item.disabled do state.key_index = i
		if row_clicked && !item.disabled do res.chosen = i
		if item.selected || hovered || kb {
			fill := item.disabled ? th.bg_panel : (hovered || kb ? th.bg_hover : th.bg_raised)
			panel(list, rect(row.x, row.y + 1, row.w, row.h - 2), fill, 5)
		}
		label_fg := item.disabled ? th.fg_faint : (item.selected ? th.fg : th.fg_dim)
		label_x := row.x + 10
		if item.selected {
			dot(list, row.x + 4, row.y + item_h * 0.5, 2.2, th.accent)
		}
		meta_w: f32 = 0
		if len(item.meta) > 0 {
			meta_w, _ = measure(font, 9.5, item.meta)
		}
		text_elided(list, font, 11.5, label_x, row.y + 8, row.w - 18 - meta_w - (meta_w > 0 ? 10 : 0), label_fg, item.label)
		if len(item.meta) > 0 {
			text_font(list, font, 9.5, row.x + row.w - meta_w - 8, row.y + 10, th.fg_faint, item.meta)
		}
	}
	mi_clip_pop(list)

	if len(o.footer) > 0 {
		footer_rect := rect(mx + 6, my + menu_h - footer_h - 2, menu_w - 12, footer_h - 4)
		ftr_id := id_cstr(idbuf[:], "%s-footer", o.id)
		clicked := hit(ftr_id, footer_rect)
		hovered := mi_hit_hovered()
		panel(list, footer_rect, hovered ? th.bg_hover : th.bg_raised, 5, th.border_soft, 1)
		text_font(list, font, 10.5, footer_rect.x + 10, footer_rect.y + 7, hovered ? th.fg : th.fg_dim, o.footer)
		if clicked do res.footer_clicked = true
		if hovered do mi_io_set_mouse_cursor(i32(CURSOR_HAND))
	}

	// Full-screen click blocker, submitted last so rows keep hover priority.
	block_id := o.block_id
	if hit(block_id, rect(0, 0, o.screen_w, o.screen_h)) {
		res.dismissed = true
	}
	if rect_contains(menu_rect, o.mouse.x, o.mouse.y) && res.chosen < 0 && !res.footer_clicked {
		mi_io_set_mouse_cursor(i32(CURSOR_ARROW))
	}
	return
}
