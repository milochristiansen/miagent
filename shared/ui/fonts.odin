// Font-family candidates and ImGui font-loading helpers shared by MiAgent and
// MiMail. The terminal and UI both merge symbol and emoji fallbacks in the
// same order so a missing glyph cannot leave a blank cell.
package ui

import "core:os"

FONT_REGULAR := [?]string{
	"/usr/share/fonts/TTF/FiraCode-Regular.ttf",
	"/usr/share/fonts/truetype/firacode/FiraCode-Regular.ttf",
	"/usr/share/fonts/TTF/DejaVuSansMono.ttf",
	"/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
}

// Fallbacks for the terminal when the configured family cannot be found:
// Fira Code first, with a Nerd Font merged in only for the prompt's
// private-use glyphs (powerline, icons).
FONT_MONO := [?]string{
	"/usr/share/fonts/TTF/FiraCode-Regular.ttf",
	"/usr/share/fonts/truetype/firacode/FiraCode-Regular.ttf",
	"/usr/share/fonts/TTF/DejaVuSansMono.ttf",
}

FONT_MONO_BOLD := [?]string{
	"/usr/share/fonts/TTF/FiraCode-Bold.ttf",
	"/usr/share/fonts/truetype/firacode/FiraCode-Bold.ttf",
	"/usr/share/fonts/TTF/DejaVuSansMono-Bold.ttf",
}

FONT_NERD := [?]string{
	"/usr/share/fonts/TTF/HackNerdFontMono-Regular.ttf",
	"/usr/share/fonts/TTF/HackNerdFont-Regular.ttf",
}

FONT_NERD_BOLD := [?]string{
	"/usr/share/fonts/TTF/HackNerdFontMono-Bold.ttf",
	"/usr/share/fonts/TTF/HackNerdFont-Bold.ttf",
}

// Symbols neither Fira Code nor Hack Nerd Font carry (e.g. U+2714, the check
// used by p10k's right prompt). DejaVu Sans is a common fallback here too.
FONT_SYMBOL := [?]string{
	"/usr/share/fonts/TTF/DejaVuSans.ttf",
	"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
}

load_font_path :: proc(path: string, px: f32) -> ^ImFont {
	if len(path) > 0 && os.exists(path) {
		if f := mi_font_add(zstr(path), px); f != nil do return f
	}
	return nil
}

load_font :: proc(candidates: []string, px: f32) -> ^ImFont {
	for p in candidates {
		if os.exists(p) {
			if f := mi_font_add(zstr(p), px); f != nil do return f
		}
	}
	return nil
}

find_font :: proc(candidates: []string) -> string {
	for p in candidates do if os.exists(p) do return p
	return ""
}

merge_fallback :: proc(primary: ^ImFont, candidates: []string, px: f32) {
	if primary == nil do return
	if p := find_font(candidates); len(p) > 0 {
		mi_font_merge(primary, zstr(p), px)
	}
}

// Emoji comes last so the primary, Nerd, and symbol fonts keep their glyphs
// wherever they overlap. Noto Emoji supplies the emoji that would otherwise
// fall back to the replacement rune.
merge_emoji :: proc(primary: ^ImFont, theme: Terminal_Theme, px: f32) {
	if primary == nil do return
	if path := theme_emoji_font_path(theme); len(path) > 0 {
		mi_font_merge(primary, zstr(path), px)
	}
}

// Dev aid: MIAGENT_SCREENSHOT=/path/out.ppm renders a few frames, dumps the

// Fonts is the resolved face set shared by the UI and terminal renderers.
// cell_w/cell_h are filled in by the terminal once it has measured the mono
// face; MiMail leaves them zero.
Fonts :: struct {
	ui:               ^ImFont,
	mono:             ^ImFont,
	mono_bold:        ^ImFont,
	mono_italic:      ^ImFont,
	mono_bold_italic: ^ImFont,
	ui_size:          f32,
	mono_size:        f32,
	cell_w:           f32,
	cell_h:           f32,
}
