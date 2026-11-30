#!/bin/sh
# Run from guest Terminal with sudo, on the dedicated, read-only tools volume.
# macOS sudo handles the administrator prompt. Only the installed startup script changes.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
unset CDPATH
fail() { printf '%s\n' "$*" >&2; exit 1; }

case "$(/usr/sbin/sysctl -n hw.model)" in
  VirtualMac*) ;;
  *) fail "This updater runs inside a Lumen virtual machine." ;;
esac

tools=/private/var/run/lumen-tools
installed=/usr/local/lumen/lumen-guest.sh
here="$(cd -P "$(dirname "$0")" && pwd -P)"
mounted="$(/usr/bin/stat -f %d "$tools")" || fail "The tools volume is unavailable."
parent="$(/usr/bin/stat -f %d "${tools%/*}")" || fail "The tools mount could not be verified."
[ "$here" = "$(cd -P "$tools" && pwd -P)" ] && [ "$mounted" != "$parent" ] ||
  fail "Run the updater from this machine's mounted Lumen tools volume."
offered="$tools/lumen-guest.sh"
[ -f "$offered" ] && [ ! -L "$offered" ] && [ -f "$installed" ] && [ ! -L "$installed" ] ||
  fail "The installed or supplied Lumen tools could not be found."
for directory in /usr/local /usr/local/lumen; do
  [ -d "$directory" ] && [ ! -L "$directory" ] || fail "Invalid Lumen installation directory."
  case "$(/usr/bin/stat -f '%u:%Sp' "$directory")" in
    0:d????-??-?) ;;
    *) fail "The Lumen installation directory must be controlled by root." ;;
  esac
done
version() { /usr/bin/sed -n 's/^TOOLS_VERSION=\([0-9]\{1,9\}\)$/\1/p' "$1"; }
old="$(version "$installed")" || fail "Could not read the installed tools."
new="$(version "$offered")" || fail "macOS did not grant access to the Lumen tools volume."
case "$old:$new" in *[!0-9:]*|:*|*:) fail "Could not verify the tools versions." ;; esac
if [ "$new" -le "$old" ]; then
  printf 'Lumen Tools %s is already installed.\n' "$old"
  exit 0
fi
/bin/sh -n "$offered" || fail "The supplied tools could not be verified."
[ "$(/usr/bin/id -u)" = 0 ] || fail "Run sudo /bin/sh /var/run/lumen-tools/update.sh in the guest Terminal."
printf 'Update Lumen Tools from %s to %s in this virtual machine.\n' "$old" "$new"
/usr/bin/install -S -o root -g wheel -m 755 "$offered" "$installed" ||
  fail "The update did not complete. You can close this window and try again."
printf 'Lumen Tools %s installed. Shut down this virtual machine and start it again.\n' "$new"
