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
volume="$(cd -P "$tools" && pwd -P)"
[ "$mounted" != "$parent" ] || fail "The Lumen Tools volume is not mounted."
base_update=0
source="$tools"
case "$here" in
  "$volume") ;;
  "$volume/Lumen Tools") base_update=1; source="$tools/Lumen Tools" ;;
  *) fail "Run the updater from this machine's mounted Lumen Tools volume." ;;
esac
offered="$source/lumen-guest.sh"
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
if [ "$new" -gt "$old" ]; then
  /bin/sh -n "$offered" || fail "The supplied tools could not be verified."
  [ "$(/usr/bin/id -u)" = 0 ] || fail "Open Update Lumen Tools, or run sudo /bin/sh /var/run/lumen-tools/update.sh in the guest Terminal."
  printf 'Update Lumen Tools from %s to %s in this virtual machine.\n' "$old" "$new"
  /usr/bin/install -S -o root -g wheel -m 755 "$offered" "$installed" ||
    fail "The update did not complete. You can close this window and try again."
fi

# Report the version on disk without replacing the running daemon's status.
actual="$(version "$installed")" || fail "Could not verify the installed tools."
[ "$actual" -ge "$new" ] 2>/dev/null || fail "Could not verify the installed tools. Run Update Lumen Tools again."
for share in "/Volumes/My Shared Files" "/Volumes/My Shared Files 1" /var/run/lumen-share; do
  [ -d "$share" ] && [ ! -L "$share" ] || continue
  here_id="$(/usr/bin/stat -f %d "$share")" || continue
  parent_id="$(/usr/bin/stat -f %d "${share%/*}")" || continue
  [ "$here_id" != "$parent_id" ] || continue
  receipt="$(/usr/bin/mktemp "$share/.lumen-tools-update.XXXXXX")" || continue
  if printf '%s\n' "$actual" > "$receipt" && /bin/chmod 644 "$receipt" &&
     [ ! -d "$share/lumen-tools-update.txt" ] &&
     /bin/mv -fh "$receipt" "$share/lumen-tools-update.txt"; then
      if [ "$base_update" = 1 ]; then
        printf 'Lumen Tools %s installed. Close the base system window in Lumen.\n' "$actual"
      else
        printf 'Lumen Tools %s installed. Save your work and restart this machine from Lumen.\n' "$actual"
      fi
    exit 0
  fi
  /bin/rm -f "$receipt"
done
fail "The tools are installed. Shut down and reopen this machine so Lumen can see the new version."
