// Ghostty RGB values are terminal-specific, so their conversion stays in the
// MiAgent package instead of the shared UI theme.
package main

color_from_ghostty :: proc(c: GhosttyColorRgb) -> Color {
	return rgb(c.r, c.g, c.b)
}
