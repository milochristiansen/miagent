package ssh

import "core:strings"
import "core:testing"

@(test)
test_watch_command_deploys_source_and_quotes_inboxes :: proc(t: ^testing.T) {
	command := watch_command([]string{"/srv/mail one/new", "/srv/mail-two"})
	defer delete(command)
	testing.expect(t, strings.contains(command, "MIMAIL_WATCH_SOURCE"))
	testing.expect(t, strings.contains(command, `"$PY" "$d/watch.py"`))
	testing.expect(t, strings.contains(command, "'/srv/mail one/new'"))
	testing.expect(t, strings.contains(command, "'/srv/mail-two'"))
}
