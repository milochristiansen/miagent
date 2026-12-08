package notify

import "core:testing"

@(test)
test_parse_hhmm_and_quiet_hours :: proc(t: ^testing.T) {
	testing.expect_value(t, parse_hhmm("22:30"), 22 * 60 + 30)
	testing.expect_value(t, parse_hhmm(" 07:05 "), 7 * 60 + 5)
	testing.expect_value(t, parse_hhmm("24:00"), -1)
	testing.expect_value(t, parse_hhmm("nope"), -1)

	night := System_Config{enabled = true, has_quiet = true, quiet_start = 22 * 60, quiet_end = 7 * 60}
	testing.expect(t, in_quiet_hours(23 * 60, night))
	testing.expect(t, in_quiet_hours(6 * 60 + 30, night))
	testing.expect(t, !in_quiet_hours(12 * 60, night))
	testing.expect(t, !in_quiet_hours(7 * 60, night))

	day := System_Config{enabled = true, has_quiet = true, quiet_start = 9 * 60, quiet_end = 17 * 60}
	testing.expect(t, in_quiet_hours(10 * 60, day))
	testing.expect(t, !in_quiet_hours(18 * 60, day))
}

@(test)
test_disabled_system_notifications :: proc(t: ^testing.T) {
	sent, err := send("title", "body", System_Config{enabled = false})
	testing.expect(t, !sent)
	testing.expect_value(t, err, "")
}
