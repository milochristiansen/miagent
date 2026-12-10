#!/usr/bin/env bash
# Generate the MiMail SSH key in the miagent config and install its public half
# for the remote `mimail` account. Run this from the machine that will run
# MiMail; root SSH access is only used for installation.
#
#   scripts/mimail-ssh-setup.sh [ssh-host] [root-user]
#
# The private key stays in $MIAGENT_CONFIG_DIR/mimail/ssh/ and is never copied.
set -euo pipefail

host="${1:-ssh.rsnotifier.com}"
root_user="${2:-root}"
config_dir="${MIAGENT_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/miagent}"
key_dir="$config_dir/mimail/ssh"
key="$key_dir/mimail_ed25519"
pub="$key.pub"

umask 077
mkdir -p "$key_dir"
chmod 700 "$config_dir/mimail" "$key_dir"

if [[ ! -f "$key" ]]; then
  ssh-keygen -q -t ed25519 -N '' -C "mimail@$(hostname)" -f "$key"
  echo "generated $key"
else
  echo "using existing $key"
fi
chmod 600 "$key"
chmod 644 "$pub"

root_ssh=(ssh -F /dev/null -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=yes "$root_user@$host")
auth_line="restrict,no-agent-forwarding,no-port-forwarding,no-X11-forwarding,no-pty $(cat "$pub")"

printf '%s\n' "$auth_line" | "${root_ssh[@]}" '
  set -eu
  install -d -m 700 -o mimail -g mimail /home/mimail/.ssh
  f=/home/mimail/.ssh/authorized_keys
  touch "$f"
  chown mimail:mimail "$f"
  chmod 600 "$f"
  line=$(cat)
  grep -qxF "$line" "$f" || printf "%s\n" "$line" >> "$f"
'
echo "installed public key for mimail@$host"

ssh -F /dev/null -i "$key" -o IdentitiesOnly=yes -o BatchMode=yes \
  -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no \
  -o StrictHostKeyChecking=yes -o ConnectTimeout=15 \
  "mimail@$host" 'find /srv/newvps/data/mail/mail-data/rsnotifier.com/test/new /srv/newvps/data/mail/mail-data/rsnotifier.com/test/cur -maxdepth 1 -type f -printf "%p\0"' \
  | tr '\0' '\n'
echo "mimail SSH key works for $host"
