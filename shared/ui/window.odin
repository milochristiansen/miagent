// Shared GLFW + ImGui window bootstrap and frame boundary helpers. The apps
// keep their own event-loop scheduling, but window creation, theme/font
// loading, viewport clearing, presentation, and screenshots live here.
package ui

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import glfw "vendor:glfw"
import gl "vendor:OpenGL"

Window_Platform :: enum {
	Auto,
	X11,
	Wayland,
}

Window_Config :: struct {
	title:           string,
	width:           i32,
	height:          i32,
	min_width:       i32,
	min_height:      i32,
	x:               i32,
	y:               i32,
	has_position:    bool,
	platform:        Window_Platform,
	ui_px:           f32,
	mono_px:         f32,
}

Window :: struct {
	handle:       glfw.WindowHandle,
	ctx:          ^ImGuiContext,
	theme:        Terminal_Theme,
	th:           Theme,
	fonts:        Fonts,
	theme_note:   string,
	glfw_ready:   bool,
	glfw_backend: bool,
	gl_backend:   bool,
}

window_platform_from_env :: proc(primary, fallback: string) -> Window_Platform {
	requested := os.get_env(primary, context.temp_allocator)
	if len(requested) == 0 && len(fallback) > 0 {
		requested = os.get_env(fallback, context.temp_allocator)
	}
	switch requested {
	case "x11":     return .X11
	case "wayland": return .Wayland
	}
	return .Auto
}

// mono_px_for_theme converts the theme's point size to the pixel line box
// ImGui should bake. 1.25 is the ascent+descent ratio of the bundled mono
// faces; rounding to whole pixels avoids fractional bitmap rescaling.
mono_px_for_theme :: proc(theme: Terminal_Theme, fallback: f32) -> f32 {
	if theme.font_size <= 0 do return fallback
	return math.round(clamp(theme.font_size * (96.0 / 72.0) * 1.25, 10.0, 32.0))
}

// window_open returns an owned error string; callers delete(win_err). The
// failure paths must clone their literals, since delete() on a literal aborts
// with "free(): invalid pointer".
window_open :: proc(cfg: Window_Config) -> (w: Window, err: string) {
	switch cfg.platform {
	case .X11:     glfw.InitHint(glfw.PLATFORM, glfw.PLATFORM_X11)
	case .Wayland: glfw.InitHint(glfw.PLATFORM, glfw.PLATFORM_WAYLAND)
	case .Auto:
	}
	if !glfw.Init() do return {}, strings.clone("failed to initialize GLFW")
	w.glfw_ready = true

	glfw.WindowHint(glfw.CONTEXT_VERSION_MAJOR, 3)
	glfw.WindowHint(glfw.CONTEXT_VERSION_MINOR, 3)
	glfw.WindowHint(glfw.OPENGL_PROFILE, glfw.OPENGL_CORE_PROFILE)
	glfw.WindowHint(glfw.VISIBLE, 1)
	glfw.WindowHint(glfw.SAMPLES, 0)
	if cfg.has_position {
		glfw.WindowHint_int(glfw.POSITION_X, cfg.x)
		glfw.WindowHint_int(glfw.POSITION_Y, cfg.y)
	}
	title := strings.clone_to_cstring(cfg.title, context.temp_allocator)
	w.handle = glfw.CreateWindow(cfg.width, cfg.height, title, nil, nil)
	if w.handle == nil {
		window_destroy(&w)
		return {}, strings.clone("failed to create window")
	}
	glfw.MakeContextCurrent(w.handle)
	glfw.SwapInterval(1)
	if cfg.min_width > 0 && cfg.min_height > 0 {
		glfw.SetWindowSizeLimits(w.handle, cfg.min_width, cfg.min_height, glfw.DONT_CARE, glfw.DONT_CARE)
	}
	gl.load_up_to(3, 3, glfw.gl_set_proc_address)

	w.ctx = igCreateContext(nil)
	if w.ctx == nil {
		window_destroy(&w)
		return {}, strings.clone("failed to create the ImGui context")
	}
	mi_io_setup(nil)
	mi_style_apply(1.0)
	if !ImGui_ImplGlfw_InitForOpenGL(cast(^GLFWwindow)w.handle, true) {
		window_destroy(&w)
		return {}, strings.clone("failed to initialize the GLFW backend")
	}
	w.glfw_backend = true
	if !ImGui_ImplOpenGL3_Init("#version 330 core") {
		window_destroy(&w)
		return {}, strings.clone("failed to initialize the OpenGL3 backend")
	}
	w.gl_backend = true

	w.theme, w.theme_note = theme_config_load()
	w.th = theme_init(w.theme)
	theme_apply_imgui(w.th)
	w.fonts = load_fonts(w.theme, cfg.ui_px, mono_px_for_theme(w.theme, cfg.mono_px))
	return w, ""
}

window_destroy :: proc(w: ^Window) {
	if w.gl_backend {
		ImGui_ImplOpenGL3_Shutdown()
		w.gl_backend = false
	}
	if w.glfw_backend {
		ImGui_ImplGlfw_Shutdown()
		w.glfw_backend = false
	}
	if w.ctx != nil {
		igDestroyContext(w.ctx)
		w.ctx = nil
	}
	if w.handle != nil {
		glfw.DestroyWindow(w.handle)
		w.handle = nil
	}
	if w.glfw_ready {
		glfw.Terminate()
		w.glfw_ready = false
	}
	terminal_theme_destroy(&w.theme)
	delete(w.theme_note)
	w^ = {}
}

// window_new_frame starts an ImGui frame and clears the GL framebuffer. It
// returns ok=false for minimized/zero-sized surfaces that cannot be drawn.
window_new_frame :: proc(w: ^Window) -> (fw, fh: i32, ok: bool) {
	fw, fh = glfw.GetFramebufferSize(w.handle)
	if fw <= 0 || fh <= 0 do return fw, fh, false
	ImGui_ImplOpenGL3_NewFrame()
	ImGui_ImplGlfw_NewFrame()
	igNewFrame()
	gl.Viewport(0, 0, fw, fh)
	gl.ClearColor(w.th.bg[0], w.th.bg[1], w.th.bg[2], 1.0)
	gl.Clear(gl.COLOR_BUFFER_BIT)
	return fw, fh, true
}

// window_present finalizes the ImGui frame and optionally submits it to the
// compositor. on-demand apps call it with present=false when nothing changed.
window_present :: proc(w: ^Window, present: bool) {
	igRender()
	if !present do return
	ImGui_ImplOpenGL3_RenderDrawData(igGetDrawData())
	glfw.SwapBuffers(w.handle)
}

// capture_framebuffer writes the current GL framebuffer as a binary PPM. It is
// a development aid used by MIAGENT_SCREENSHOT/MIMAIL_SCREENSHOT.
capture_framebuffer :: proc(w, h: i32, path: string) {
	px := make([]u8, int(w) * int(h) * 4, context.temp_allocator)
	gl.ReadPixels(0, 0, w, h, gl.RGBA, gl.UNSIGNED_BYTE, raw_data(px))
	f, ferr := os.create(path)
	if ferr != nil {
		fmt.eprintln("screenshot:", ferr)
		return
	}
	defer os.close(f)
	fmt.fprintf(f, "P6\n%d %d\n255\n", w, h)
	row := make([]u8, int(w) * 3, context.temp_allocator)
	for y := int(h) - 1; y >= 0; y -= 1 {
		for x := 0; x < int(w); x += 1 {
			i := (y * int(w) + x) * 4
			row[x * 3 + 0] = px[i + 0]
			row[x * 3 + 1] = px[i + 1]
			row[x * 3 + 2] = px[i + 2]
		}
		os.write(f, row)
	}
}
