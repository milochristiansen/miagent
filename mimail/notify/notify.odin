// System notifications for MiMail. In-app toasts always work; this module is
// the optional desktop notification path (notify-send) with quiet hours.
package notify

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

System_Config :: struct {
	enabled:     bool,
	has_quiet:   bool,
	quiet_start: int, // minutes since local midnight
	quiet_end:   int,
}

config_from_values :: proc(enabled: bool, quiet_start, quiet_end: string) -> System_Config {
	cfg := System_Config{enabled = enabled}
	start := parse_hhmm(quiet_start)
	end := parse_hhmm(quiet_end)
	if start >= 0 && end >= 0 && start != end {
		cfg.has_quiet = true
		cfg.quiet_start = start
		cfg.quiet_end = end
	}
	return cfg
}

apply_env_overrides :: proc(cfg: System_Config) -> System_Config {
	out := cfg
	if v := os.get_env("MIMAIL_SYSTEM_NOTIFY", context.temp_allocator); len(v) > 0 {
		out.enabled = !(v == "0" || strings.equal_fold(v, "false") || strings.equal_fold(v, "off") || strings.equal_fold(v, "no"))
	}
	start := parse_hhmm(os.get_env("MIMAIL_QUIET_START", context.temp_allocator))
	end := parse_hhmm(os.get_env("MIMAIL_QUIET_END", context.temp_allocator))
	if start >= 0 && end >= 0 && start != end {
		out.has_quiet = true
		out.quiet_start = start
		out.quiet_end = end
	}
	return out
}

config_from_env :: proc() -> System_Config {
	return apply_env_overrides(System_Config{enabled = true})
}

parse_hhmm :: proc(value: string) -> int {
	v := strings.trim_space(value)
	colon := strings.index_byte(v, ':')
	if colon <= 0 do return -1
	hour, ok_h := strconv.parse_int(v[:colon])
	minute, ok_m := strconv.parse_int(v[colon + 1:])
	if !ok_h || !ok_m || hour < 0 || hour > 23 || minute < 0 || minute > 59 do return -1
	return hour * 60 + minute
}

in_quiet_hours :: proc(now_minutes: int, cfg: System_Config) -> bool {
	if !cfg.has_quiet do return false
	if cfg.quiet_start < cfg.quiet_end {
		return now_minutes >= cfg.quiet_start && now_minutes < cfg.quiet_end
	}
	return now_minutes >= cfg.quiet_start || now_minutes < cfg.quiet_end
}

current_minutes :: proc() -> int {
	dt, ok := time.time_to_datetime(time.now())
	if !ok do return 0
	return int(dt.hour) * 60 + int(dt.minute)
}

send :: proc(title, body: string, cfg: System_Config) -> (sent: bool, err: string) {
	if !cfg.enabled do return false, ""
	if in_quiet_hours(current_minutes(), cfg) do return false, ""
	process, perr := os.process_start({
		command = []string{"notify-send", "-a", "MiMail", title, body},
	})
	if perr != nil do return false, fmt.aprintf("notify-send: %v", perr)
	_, wait_err := os.process_wait(process, 2000)
	if wait_err != nil do return false, fmt.aprintf("notify-send wait: %v", wait_err)
	return true, ""
}
