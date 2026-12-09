// Shared agent-transcript renderer. MiAgent uses the full style (selection,
// collapsible reasoning/tool cards, status animation); MiMail uses the compact
// style for its narrower agent pane. Message semantics stay identical.
package turnview

import "core:fmt"
import "core:math"
import "core:strings"
import markdown "../markdown"
import ui "../ui"

Render_Context :: struct {
	fonts:          ui.Fonts,
	th:             ui.Theme,
	now:            f32,
	compact:        bool,
	active:         bool,
	sel:            ^ui.Sel_State,
	links:          ^[dynamic]markdown.Md_Link_Rect,
	images:         ^markdown.Md_Image_Context,
	assistant_name: string,
}

draw_message :: proc(
	list: ^ui.ImDrawList,
	m: ^View_Message,
	index: int,
	x, y, w: f32,
	ctx: ^Render_Context,
) -> f32 {
	if ctx.compact do return draw_message_compact(list, m, x, y, w, ctx)

	th := ctx.th
	rec_local: ui.Sel_Recorder
	rec: ^ui.Sel_Recorder
	if ctx.sel != nil {
		rec_local = ui.Sel_Recorder{items = &ctx.sel.items, msg_index = index}
		rec = &rec_local
	}
	switch m.kind {
	case .Note:
		nw, _ := ui.measure(ctx.fonts.ui, 11.5, m.text)
		nx := nw < w ? x + (w - nw) * 0.5 : x
		return markdown.draw_plain_wrapped(list, ctx.fonts.ui, 11.5, nx, y + 2, min(nw, w), th.fg_faint, m.text, rec) + 14

	case .Error:
		hh := markdown.plain_wrapped_height(ctx.fonts.ui, 13.0, w - 38, m.text)
		card := ui.rect(x, y, w, hh + 22)
		ui.panel(list, card, ui.over(th.bg, ui.alpha(th.red, 0.10)), 8, ui.alpha(th.red, 0.28), 1)
		ui.dot(list, x + 13, y + 14, 3, th.red)
		markdown.draw_plain_wrapped(list, ctx.fonts.ui, 13.0, x + 24, y + 9, w - 38, ui.mix(th.fg, th.red, 0.18), m.text, rec)
		return card.h + 16

	case .User:
		max_bubble := w * 0.74
		tw, _ := ui.measure(ctx.fonts.ui, 15.0, m.text)
		bubble_w := min(tw + 28, max_bubble)
		tht := markdown.plain_wrapped_height(ctx.fonts.ui, 15.0, bubble_w - 28, m.text)
		meta_h: f32 = len(m.meta) > 0 ? 16 : 0
		bx := x + w - bubble_w
		br := ui.rect(bx, y, bubble_w, tht + 22 + meta_h)
		ui.panel(list, br, ui.over(th.bg, ui.alpha(th.accent, 0.16)), 10, ui.alpha(th.accent, 0.22), 1)
		if meta_h > 0 {
			ui.text_font(list, ctx.fonts.ui, 10.5, br.x + 14, br.y + 7, th.fg_faint, m.meta)
		}
		markdown.draw_plain_wrapped(list, ctx.fonts.ui, 15.0, br.x + 14, br.y + 11 + meta_h, bubble_w - 28, th.fg, m.text, rec)
		return br.h + 18

	case .Assistant:
		name := len(m.name) > 0 ? m.name : ctx.assistant_name
		if len(name) == 0 do name = "MiAgent"
		ui.dot(list, x + 4, y + 6, 3.2, th.accent)
		ui.text_font(list, ctx.fonts.ui, 12.0, x + 13, y, th.accent, name)
		lw, _ := ui.measure(ctx.fonts.ui, 12.0, name)
		if len(m.meta) > 0 {
			ui.text_font(list, ctx.fonts.ui, 11.5, x + 13 + lw + 8, y + 0.5, th.fg_faint, m.meta)
		}
		body_w := w * 0.90
		bh := markdown.draw_markdown(list, ctx.fonts.ui, ctx.fonts.mono, 15.0, x + 13, y + 20, body_w, th, m.text, ui.mix(th.fg, th.bg, 0.04), rec, ctx.links, ctx.images)
		return 20 + bh + 18

	case .Reasoning:
		header := ui.rect(x, y, w, 24)
		idbuf: [64]u8
		clicked := ui.hit(ui.id_cstr(idbuf[:], "reason%d", index), header)
		if ui.mi_hit_hovered() do ui.panel(list, header, th.bg_hover, 6)
		if clicked && !ctx.active do m.open = !m.open
		if m.open {
			ui.glyph_chevron_down(list, x + 8, y + 11, 4.0, th.fg_faint)
		} else {
			ui.glyph_chevron_right(list, x + 8, y + 11, 4.0, th.fg_faint)
		}
		ui.text_font(list, ctx.fonts.ui, 11.5, x + 18, y + 5, th.fg_faint, "Thinking")
		if !m.open do return 34
		body_y := y + 26
		bh := markdown.draw_markdown(list, ctx.fonts.ui, ctx.fonts.mono, 13.0, x + 4, body_y, w - 10, th, m.text, ui.mix(th.fg, th.bg, 0.38), rec, ctx.links, ctx.images)
		ui.vrule(list, x + 1, body_y - 4, body_y + bh, th.border_soft)
		return 26 + bh + 12

	case .Tool:
		header_h: f32 = 30
		idbuf: [64]u8
		clicked := ui.hit(ui.id_cstr(idbuf[:], "toolhead%d", index), ui.rect(x, y, w, header_h))
		if clicked && !ctx.active do m.open = !m.open

		args_h: f32 = 0
		stdout_h: f32 = 0
		stderr_h: f32 = 0
		if m.open {
			if len(m.args) > 0 {
				args_h = markdown.code_wrapped_height(ctx.fonts.mono, 12.0, w - 24, m.args) + 14
			}
			if len(m.stdout) > 0 {
				stdout_h = markdown.code_wrapped_height(ctx.fonts.mono, 12.0, w - 24, m.stdout) + 12
			}
			if len(m.stderr) > 0 {
				stderr_h = markdown.code_wrapped_height(ctx.fonts.mono, 12.0, w - 24, m.stderr) + 12
			}
		}
		body_h := args_h + stdout_h + stderr_h
		card_h := header_h + body_h
		card := ui.rect(x, y, w, card_h)
		ui.panel(list, card, th.bg_panel, 9, th.border_soft, 1)
		if ui.mi_hit_hovered() do ui.panel(list, ui.rect(x + 1, y + 1, w - 2, header_h - 1), th.bg_hover, 8)

		status_col := th.green
		switch m.status {
		case .Ok: status_col = th.green
		case .Running: status_col = th.yellow
		case .Failed: status_col = th.red
		case .None: status_col = th.fg_faint
		}

		if m.open {
			ui.glyph_chevron_down(list, x + 9, y + header_h * 0.5, 4.0, th.fg_faint)
		} else {
			ui.glyph_chevron_right(list, x + 9, y + header_h * 0.5, 4.0, th.fg_faint)
		}
		// Fixed status slot so the tool name does not shift when a running
		// tool settles into success/failure.
		if m.status == .Running {
			phase := ctx.now * 3.0
			for i in 0 ..< 3 {
				a := 0.25 + 0.75 * (0.5 + 0.5 * math.sin(phase + f32(i) * 1.1))
				ui.dot(list, x + 24 + f32(i) * 6, y + header_h * 0.5, 2.2, ui.alpha(status_col, a))
			}
		} else {
			ui.dot(list, x + 27, y + header_h * 0.5, 3, status_col)
		}
		ui.text_font(list, ctx.fonts.mono, 13.0, x + 44, y + 8, th.fg_dim, m.name)
		meta := m.meta
		if m.status == .Failed && len(meta) == 0 do meta = fmt.tprintf("exit %d", m.code)
		if len(meta) > 0 {
			mw, _ := ui.measure(ctx.fonts.ui, 11.5, meta)
			ui.text_font(list, ctx.fonts.ui, 11.5, card.x + card.w - mw - 14, y + 9, th.fg_faint, meta)
		}

		if !m.open do return card.h + 16

		cy := y + header_h
		if args_h > 0 {
			markdown.draw_code_wrapped(list, ctx.fonts.mono, 12.0, x + 14, cy + 5, w - 24, m.args, ui.mix(th.fg, th.bg, 0.35), rec)
			cy += args_h
		}
		if stdout_h > 0 {
			ui.rule(list, x + 1, x + w - 1, cy, th.border_soft)
			markdown.draw_code_wrapped(list, ctx.fonts.mono, 12.0, x + 14, cy + 6, w - 24, m.stdout, ui.mix(th.fg, th.bg, 0.22), rec)
			cy += stdout_h
		}
		if stderr_h > 0 {
			markdown.draw_code_wrapped(list, ctx.fonts.mono, 12.0, x + 14, cy + 6, w - 24, m.stderr, ui.mix(th.fg, th.red, 0.25), rec)
		}
		return card.h + 16
	}
	return 0
}

// draw_message_compact is MiMail's narrower transcript: left-aligned user
// cards, no selection, and tool calls shown as a read-only code trace.
draw_message_compact :: proc(
	list: ^ui.ImDrawList,
	m: ^View_Message,
	x, y, w: f32,
	ctx: ^Render_Context,
) -> f32 {
	th := ctx.th
	switch m.kind {
	case .User:
		_, text_h := ui.measure(ctx.fonts.ui, 12.5, m.text, w - 28)
		card_h := text_h + 20
		ui.panel(list, ui.rect(x, y, w, card_h), th.bg_raised, 6, th.border_soft, 1)
		ui.text_wrapped(list, ctx.fonts.ui, 12.5, x + 14, y + 10, w - 28, th.fg, m.text)
		return card_h + 8

	case .Assistant:
		name := ctx.assistant_name
		if len(name) == 0 do name = len(m.name) > 0 ? m.name : "agent"
		ui.text_font(list, ctx.fonts.ui, 11, x + 4, y, th.accent, name)
		body_h := markdown.draw_markdown(list, ctx.fonts.ui, ctx.fonts.mono, 13.5, x + 4, y + 16, w - 20, th, m.text, th.fg, nil, ctx.links, ctx.images)
		return 16 + body_h + 14

	case .Tool:
		start_y := y
		head := ui.rect(x, y, w, 24)
		ui.panel(list, head, th.bg_panel, 5, th.border_soft, 1)
		label := len(m.name) > 0 ? m.name : "host call"
		ui.text_font(list, ctx.fonts.mono, 10.5, head.x + 10, head.y + 6, th.fg_dim,
			fmt.tprintf("CODE · %s", label))
		cy := y + 24
		lines := strings.split(m.args, "\n")
		defer delete(lines)
		code_h := min(f32(len(lines) * 15 + 12), 200)
		ui.panel(list, ui.rect(x, cy, w, code_h), th.bg_deep, 5, th.border_soft, 1)
		ly := cy + 6
		for line, i in lines {
			if i >= 12 do break
			ui.text_font(list, ctx.fonts.mono, 10.5, x + 10, ly, th.fg_dim, line)
			ly += 15
		}
		cy += code_h + 8
		if len(m.stdout) > 0 {
			ui.text_font(list, ctx.fonts.mono, 9.5, x + 6, cy, th.fg_faint, "host-call trace recorded")
			cy += 16
		}
		return cy - start_y + 8

	case .Error:
		card_h := ui.text_wrapped(list, ctx.fonts.ui, 11.5, x + 12, y + 8, w - 24, th.red, m.text) + 16
		ui.panel(list, ui.rect(x, y, w, card_h), ui.alpha(th.red, 0.10), 6, ui.alpha(th.red, 0.35), 1)
		return card_h + 8

	case .Note:
		ui.text_font(list, ctx.fonts.ui, 10.5, x + 4, y, th.fg_faint, m.text)
		return 18

	case .Reasoning:
		ui.text_font(list, ctx.fonts.ui, 10.5, x + 4, y, th.fg_faint, "reasoning hidden")
		return 16
	}
	return 0
}
