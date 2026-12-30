// Rate-limit backoff policy for the agent loop.
//
// A provider that answers 429 is telling us to come back later. Retrying
// immediately (which is what the loop used to do) only extends the penalty
// window and burns the whole retry budget in milliseconds, so the attempts are
// spaced out here instead.
package harness

import "core:fmt"
import "core:math/rand"
import "core:strconv"
import "core:strings"
import "core:time"

// Backoff doubles per attempt from the base, capped at the max: attempt 1
// waits up to 1s, attempt 2 up to 2s, and so on. The actual wait is drawn
// uniformly from [0, cap); a fixed schedule makes every client that the
// provider just throttled come back at the same moment.
RETRY_BACKOFF_BASE :: 1 * time.Second
RETRY_BACKOFF_MAX :: 30 * time.Second

// Never wait longer than this for a single attempt. A server asking for more
// is out of reach for a chat turn: the turn gives up and tells the user when
// to send the prompt again rather than hanging the UI for hours.
RETRY_AFTER_MAX :: 60 * time.Second

// Retry_Class separates failures a retry can fix from failures it cannot.
Retry_Class :: enum {
	// Fatal means the request itself was rejected (a 4xx other than 429/408).
	// Sending the same bytes again produces the same rejection.
	Fatal,
	// Transient means a transport, timeout, or server-side failure.
	Transient,
	// Rate_Limit means the provider is throttling us and named (or implied) a
	// window to wait out.
	Rate_Limit,
}

// retry_class_for_status classifies a stream_model_turn failure from the HTTP
// status the shim reported. status is 0 when the request succeeded but the
// stream failed, and negative for transport failures.
retry_class_for_status :: proc(status: int) -> Retry_Class {
	switch status {
	case 429:
		return .Rate_Limit
	case 0, -1, 408:
		// 0 here means the stream ended early or reported a stream error;
		// -1 is a libcurl transport failure. Neither is the request's fault.
		return .Transient
	}
	if status >= 500 do return .Transient
	return .Fatal
}

// retry_delay returns how long to wait before the next attempt. A server-named
// Retry-After is honored as-is; otherwise the wait is the jittered exponential
// backoff for this attempt number (1-based).
retry_delay :: proc(retry_after: string, attempt: int) -> time.Duration {
	if seconds, ok := parse_retry_after(retry_after); ok {
		return time.Duration(seconds) * time.Second
	}
	return jittered_backoff(attempt)
}

// retry_after_is_far reports that the server named a wait beyond RETRY_AFTER_MAX.
// That is a spent quota rather than a hiccup: sitting through the backoff only
// to fail again is worse than telling the user when the window reopens.
retry_after_is_far :: proc(retry_after: string) -> (wait: time.Duration, far: bool) {
	seconds, ok := parse_retry_after(retry_after)
	if !ok do return 0, false
	wait = time.Duration(seconds) * time.Second
	return wait, wait > RETRY_AFTER_MAX
}

// retry_after_text renders a long wait for the give-up message: "45m" reads
// better than "2700s" when the provider has told us to come back later.
// Allocated from the temp allocator, which the worker reclaims at the end of
// the work item, so callers do not have to free it.
retry_after_text :: proc(d: time.Duration) -> string {
	seconds := int(d / time.Second)
	if seconds >= 3600 && seconds % 3600 == 0 {
		return fmt.aprintf("%dh", seconds / 3600, allocator = context.temp_allocator)
	}
	if seconds >= 60 {
		if seconds % 60 == 0 do return fmt.aprintf("%dm", seconds / 60, allocator = context.temp_allocator)
		return fmt.aprintf("%dm%02ds", seconds / 60, seconds % 60, allocator = context.temp_allocator)
	}
	return fmt.aprintf("%ds", seconds, allocator = context.temp_allocator)
}

// retry_delay_text renders a wait for the user-facing retry note: "3s", "1.5s",
// or "800ms" for the sub-second waits the first attempt can draw. Allocated
// from the temp allocator, which the worker reclaims at the end of the work
// item, so callers do not have to free it.
retry_delay_text :: proc(d: time.Duration) -> string {
	ms := time.duration_milliseconds(d)
	if ms < 1000 do return fmt.aprintf("%dms", int(ms), allocator = context.temp_allocator)
	if ms >= 10000 do return fmt.aprintf("%ds", int(ms / 1000 + 0.5), allocator = context.temp_allocator)
	// One decimal is enough to make "1.4s" distinct from "1.6s" without
	// turning the note into noise.
	if int(ms) % 1000 == 0 do return fmt.aprintf("%ds", int(ms / 1000), allocator = context.temp_allocator)
	return fmt.aprintf("%.1fs", ms / 1000, allocator = context.temp_allocator)
}

// jittered_backoff draws the wait for a 1-based attempt number from
// [0, min(base << (attempt-1), max)).
jittered_backoff :: proc(attempt: int) -> time.Duration {
	ceiling := RETRY_BACKOFF_BASE
	for i in 1 ..< max(attempt, 1) {
		if ceiling >= RETRY_BACKOFF_MAX / 2 {
			ceiling = RETRY_BACKOFF_MAX
			break
		}
		ceiling *= 2
	}
	if ceiling > RETRY_BACKOFF_MAX do ceiling = RETRY_BACKOFF_MAX
	return time.Duration(rand.int_max(int(ceiling)))
}

// parse_retry_after reads a Retry-After header value. RFC 9110 allows either
// delay-seconds ("120") or an HTTP-date ("Wed, 21 Oct 2015 07:28:00 GMT"); both
// are accepted, and a date in the past means "now".
parse_retry_after :: proc(value: string) -> (seconds: int, ok: bool) {
	text := strings.trim_space(value)
	if len(text) == 0 do return 0, false

	if n, digits_ok := strconv.parse_int(text, 10); digits_ok && n >= 0 {
		return n, true
	}

	// IMF-fixdate: "Wed, 21 Oct 2015 07:28:00 GMT"
	fields := strings.fields(text, context.temp_allocator)
	if len(fields) != 6 do return 0, false
	day, day_ok := strconv.parse_int(fields[1], 10)
	month, month_ok := month_from_name(fields[2])
	year, year_ok := strconv.parse_int(fields[3], 10)
	if !day_ok || !month_ok || !year_ok do return 0, false

	clock := strings.split(fields[4], ":", context.temp_allocator)
	if len(clock) != 3 do return 0, false
	hour, hour_ok := strconv.parse_int(clock[0], 10)
	minute, minute_ok := strconv.parse_int(clock[1], 10)
	second, second_ok := strconv.parse_int(clock[2], 10)
	if !hour_ok || !minute_ok || !second_ok do return 0, false

	when_time, time_ok := time.components_to_time(year, month, day, hour, minute, second)
	if !time_ok do return 0, false
	delta := time.to_unix_seconds(when_time) - time.to_unix_seconds(time.now())
	if delta < 0 do delta = 0
	return int(delta), true
}

month_from_name :: proc(name: string) -> (month: int, ok: bool) {
	MONTHS :: [12]string{
		"Jan", "Feb", "Mar", "Apr", "May", "Jun",
		"Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
	}
	for month_name, i in MONTHS {
		if strings.equal_fold(name, month_name) do return i + 1, true
	}
	return 0, false
}

// sleep_interruptible waits for d, returning false if the turn was cancelled
// first. The worker thread is the one that has to notice a Stop, so a backoff
// polls for cancellation instead of sleeping through it.
sleep_interruptible :: proc(h: ^Harness, d: time.Duration) -> bool {
	if d <= 0 do return !h_cancelled(h)
	start := time.tick_now()
	for {
		if h_cancelled(h) do return false
		remaining := d - time.tick_since(start)
		if remaining <= 0 do return true
		time.sleep(min(remaining, 100 * time.Millisecond))
	}
}
