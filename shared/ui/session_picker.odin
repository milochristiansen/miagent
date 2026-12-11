// Shared session chooser for MiAgent and MiMail. The two apps keep their own
// page shells and session data sources, but selection is one component.
package ui

import "core:fmt"

Session_Picker_Item :: struct {
	path:  string,
	name:  string,
	title: string,
	busy:  bool,
}

Session_Picker_Options :: struct {
	id:            string,
	rect:          Rect,
	items:         []Session_Picker_Item,
	selected_path: string,
	title:         string,
	fonts:         Fonts,
	theme:         Theme,
}

Session_Picker_Result :: struct {
	selected: int,
	closed:   bool,
}

session_picker_draw :: proc(list: ^ImDrawList, opts: Session_Picker_Options) -> Session_Picker_Result {
	res := Session_Picker_Result{selected = -1}
	th := opts.theme
	f := opts.fonts
	prefix := len(opts.id) > 0 ? opts.id : "sessions"
	panel(list, opts.rect, th.bg_raised, 8, th.border, 1)
	title := len(opts.title) > 0 ? opts.title : "Sessions"
	text_font(list, f.ui, 13, opts.rect.x + 14, opts.rect.y + 12, th.fg, title)

	close_id := zstr(fmt.tprintf("##%s-close", prefix))
	if button(list, close_id, rect(opts.rect.x + opts.rect.w - 30, opts.rect.y + 8, 22, 20), "x",
		f.ui, 10, th.fg_faint, th.bg_panel, th.bg_hover, th.bg_active, 4, th.border_soft) {
		res.closed = true
		return res
	}

	cy := opts.rect.y + 40
	if len(opts.items) == 0 {
		text_font(list, f.ui, 12, opts.rect.x + 14, cy + 8, th.fg_faint, "No sessions")
		return res
	}
	for item, i in opts.items {
		if cy + 50 > opts.rect.y + opts.rect.h - 6 do break
		row := rect(opts.rect.x + 10, cy - 2, opts.rect.w - 20, 48)
		if opts.selected_path == item.path {
			panel(list, row, th.bg_hover, 5)
		} else if mi_hit_hovered() {
			panel(list, row, th.bg_panel, 5)
		}
		row_id := zstr(fmt.tprintf("##%s-%d", prefix, i))
		if hit(row_id, row) do res.selected = i
		x := row.x + 10
		title_x := x
		if item.busy {
			dot(list, x + 3, row.y + 14, 2.4, th.yellow)
			title_x += 12
		}
		text_elided(list, f.ui, 12, title_x, row.y + 7, row.w - (title_x - row.x) - 12, th.fg,
			len(item.title) > 0 ? item.title : item.name)
		text_elided(list, f.mono, 9.5, x, row.y + 27, row.w - (x - row.x) - 12, th.fg_faint, item.name)
		cy += 54
	}
	return res
}
