package harness

import "core:fmt"
import "core:testing"
import "core:time"

// Retry-After arrives in two forms. delay-seconds is what providers send in
// practice; the HTTP-date form is required by RFC 9110, so a server that uses
// it must not be mistaken for one that sent nothing — that would fall back to
// the much shorter exponential schedule and get us throttled again.
@(test)
test_parse_retry_after_seconds :: proc(t: ^testing.T) {
	seconds, ok := parse_retry_after("120")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, seconds, 120)

	// The shim trims the value, but the parser should not depend on that.
	seconds2, ok2 := parse_retry_after("  7  ")
	testing.expect_value(t, ok2, true)
	testing.expect_value(t, seconds2, 7)

	_, zero_ok := parse_retry_after("0")
	testing.expect_value(t, zero_ok, true)
}

@(test)
test_parse_retry_after_rejects_garbage :: proc(t: ^testing.T) {
	for bad in ([]string{"", "   ", "soon", "-5", "Wed"}) {
		_, ok := parse_retry_after(bad)
		testing.expectf(t, !ok, "%q should not parse as a Retry-After", bad)
	}
}

@(test)
test_parse_retry_after_http_date :: proc(t: ^testing.T) {
	// A date in the past means "you may retry now", not a negative wait.
	seconds, ok := parse_retry_after("Wed, 21 Oct 2015 07:28:00 GMT")
	testing.expect_value(t, ok, true)
	testing.expect_value(t, seconds, 0)

	// A future date yields the remaining wait. The test tolerates a couple of
	// seconds of clock drift while it runs.
	target := time.time_add(time.now(), 45 * time.Second)
	formatted := http_date(target)
	defer delete(formatted)
	wait, fut_ok := parse_retry_after(formatted)
	testing.expectf(t, fut_ok, "%q should parse as a Retry-After", formatted)
	testing.expectf(t, wait >= 43 && wait <= 45, "future date gave %d seconds, want ~45", wait)
}

// http_date formats a Time the way RFC 9110 spells a Retry-After date:
// "Wed, 21 Oct 2015 07:28:00 GMT". The test needs a date it can compute
// rather than one hardcoded to a fixed weekday.
http_date :: proc(t: time.Time) -> string {
	weekdays := [7]string{"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"}
	months := [12]string{
		"Jan", "Feb", "Mar", "Apr", "May", "Jun",
		"Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
	}
	year, month, day := time.date(t)
	hour, minute, second := time.clock(t)
	weekday := time.weekday(t)
	return fmt.aprintf("%s, %02d %s %04d %02d:%02d:%02d GMT",
		weekdays[int(weekday)], day, months[int(month) - 1], year, hour, minute, second)
}

// The backoff schedule must grow and stay inside its bounds. Without jitter
// every client the provider just throttled returns at the same instant.
@(test)
test_backoff_grows_and_stays_bounded :: proc(t: ^testing.T) {
	// The ceiling doubles per attempt: 1s, 2s, 4s, ... capped at RETRY_BACKOFF_MAX.
	for attempt in 1 ..< 12 {
		ceiling := RETRY_BACKOFF_BASE
		for i in 1 ..< attempt {
			ceiling *= 2
			if ceiling > RETRY_BACKOFF_MAX {
				ceiling = RETRY_BACKOFF_MAX
				break
			}
		}
		for _ in 0 ..< 20 {
			d := jittered_backoff(attempt)
			testing.expectf(t, d >= 0, "attempt %d slept %v", attempt, d)
			testing.expectf(t, d <= ceiling, "attempt %d slept %v, ceiling %v", attempt, d, ceiling)
		}
	}
}

// A server-named wait wins over the exponential schedule: honoring Retry-After
// is the whole point, and the schedule's much shorter delay would get us
// throttled again immediately.
@(test)
test_retry_delay_prefers_retry_after :: proc(t: ^testing.T) {
	d := retry_delay("8", 1)
	testing.expect_value(t, d, 8 * time.Second)

	// ...but never longer than the cap the turn is willing to sit through.
	wait, far := retry_after_is_far("3600")
	testing.expect_value(t, far, true)
	testing.expect_value(t, wait, 3600 * time.Second)

	_, near_ok := retry_after_is_far("5")
	testing.expect_value(t, near_ok, false)
}

@(test)
test_retry_delay_text_reads_well :: proc(t: ^testing.T) {
	testing.expect_value(t, retry_delay_text(0), "0ms")
	testing.expect_value(t, retry_delay_text(800 * time.Millisecond), "800ms")
	testing.expect_value(t, retry_delay_text(1500 * time.Millisecond), "1.5s")
	testing.expect_value(t, retry_delay_text(3 * time.Second), "3s")
	testing.expect_value(t, retry_delay_text(15 * time.Second), "15s")
}

// A rejected request is not retried: the same bytes would be rejected again,
// and the retry budget is better spent on failures a resend can fix.
@(test)
test_retry_classification :: proc(t: ^testing.T) {
	testing.expect_value(t, retry_class_for_status(429), Retry_Class.Rate_Limit)
	testing.expect_value(t, retry_class_for_status(500), Retry_Class.Transient)
	testing.expect_value(t, retry_class_for_status(503), Retry_Class.Transient)
	testing.expect_value(t, retry_class_for_status(408), Retry_Class.Transient)
	// A transport failure (negative) and a stream that died after a 200 (0)
	// are both worth another attempt.
	testing.expect_value(t, retry_class_for_status(-1), Retry_Class.Transient)
	testing.expect_value(t, retry_class_for_status(0), Retry_Class.Transient)
	// Request-shaped failures are final.
	testing.expect_value(t, retry_class_for_status(400), Retry_Class.Fatal)
	testing.expect_value(t, retry_class_for_status(401), Retry_Class.Fatal)
	testing.expect_value(t, retry_class_for_status(404), Retry_Class.Fatal)
	testing.expect_value(t, retry_class_for_status(422), Retry_Class.Fatal)
}
