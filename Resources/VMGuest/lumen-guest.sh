#!/bin/sh
# Lumen's start-up helper inside a virtual machine (docs/VM.md): the root LaunchDaemon
# io.lumenbrowser.guest, installed into the base system by install.sh and so present in every
# profile's machine, which is a copy of it.
#
# At each start it reads what Lumen left in the folder the machine shares with the Mac
# (lumen-settings.env: KEY=value lines, read as text and never run), and makes this macOS the
# profile's: its time zone, its language and region, its clock and week, its name, its appearance
# and accent colour, its Dock and scroll bars, its desktop picture; then it opens Safari, says in the same folder what macOS and Safari this is (lumen-status.env),
# and from then on waits for Lumen's request to shut down (a file named lumen-shutdown), which it
# answers by quitting Safari and shutting macOS down, as the Apple menu would.
#
# Lumen keeps the machine's screen behind a cover until this start's settings are in (tools 13):
# the status file says, as the script goes, which step it is at (LUMEN_STAGE) and, once the
# settings are in — before Safari is opened, which then starts in the machine's language —
# which settings those were (LUMEN_READY_REVISION). Only then does the person get the screen.
#
# For a machine whose profile chose it, Lumen leaves a word in the same folder while the
# machine's window on the Mac has been out of sight for a while (lumen-screen-sleep, tools 14):
# the display is put to sleep while it is there, as a Mac's display sleeps, and woken when it is
# gone — only where the person's screen lock is off, so that waking asks for no password.
#
# The host's read-only tools mount authorizes upgrades. The ordinary share
# is guest-writable. Treat its files as untrusted, including the transport
# copy of the script (see verified_copy). Publish status by atomic rename.

TOOLS_VERSION=22
SHARE="/Volumes/My Shared Files"
OWN_MOUNT=/var/run/lumen-share
TAG=com.apple.virtio-fs.automount
TOOLS_TAG=io.lumenbrowser.tools
TOOLS_MOUNT=/var/run/lumen-tools

log() { /usr/bin/logger -t lumen-guest "$*"; }

# value KEY FILE: the value of the first KEY= line.
value() { /usr/bin/sed -n "s/^$1=//p" "$2" 2>/dev/null | /usr/bin/head -n 1; }

# only CHARACTERS VALUE: true when VALUE is not empty and made of CHARACTERS alone.
only() {
  case "$2" in
    "") return 1 ;;
    *[!$1]*) return 1 ;;
  esac
  return 0
}

# Every profile's machine is, to its macOS, a Mac it has never seen: a hardware identity of its
# own. At the first sign-in on such a Mac, macOS shows the person its panes for a new Mac — and on
# recent macOS its "Welcome" screen, whose "Get Started" did not answer a click in a machine (a
# client's report, 14 November). The person signed in by itself (the base's account) has seen
# them all in the base's setup: they are marked seen for them here, at the start, before the
# sign-in. Keys macOS does not know are not read; nothing of it reaches the network.
quiet_setup_assistant() {
  who="$1"
  only 'A-Za-z0-9._-' "$who" || return 0
  /usr/bin/id -u "$who" >/dev/null 2>&1 || return 0
  version="$(/usr/bin/sw_vers -productVersion 2>/dev/null)"
  build="$(/usr/bin/sw_vers -buildVersion 2>/dev/null)"
  for key in DidSeeCloudSetup DidSeePrivacy DidSeeSiriSetup DidSeeTouchIDSetup DidSeeScreenTime \
      DidSeeAppearanceSetup DidSeeAccessibility DidSeeActivationLock DidSeeApplePaySetup DidSeeAvatarSetup \
      DidSeeiCloudLoginForStorageServices DidSeeSyncSetup DidSeeSyncSetup2 DidSeeTermsOfAddress \
      DidSeeTrueTonePrivacy DidSeeIntelligence DidSeeLockdownMode DidSeeWelcome; do
    /usr/bin/sudo -u "$who" /usr/bin/defaults write com.apple.SetupAssistant "$key" -bool true 2>/dev/null
  done
  if only '0-9.' "$version"; then
    for key in LastSeenCloudProductVersion LastSeenDiagnosticsProductVersion LastSeenSiriProductVersion \
        LastPreLoginTasksPerformedVersion; do
      /usr/bin/sudo -u "$who" /usr/bin/defaults write com.apple.SetupAssistant "$key" -string "$version" 2>/dev/null
    done
  fi
  if only 'A-Za-z0-9' "$build"; then
    for key in LastSeenBuddyBuildVersion LastPreLoginTasksPerformedBuild; do
      /usr/bin/sudo -u "$who" /usr/bin/defaults write com.apple.SetupAssistant "$key" -string "$build" 2>/dev/null
    done
  fi
  /usr/bin/sudo -u "$who" /usr/bin/defaults write com.apple.SetupAssistant LastPrivacyBundleVersion -string 9999 2>/dev/null
}
quiet_setup_assistant "$(/usr/bin/defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser 2>/dev/null)"

# mounted DIRECTORY: true when a volume is mounted there (it is on another device than the folder
# it is in).
mounted() {
  [ -d "$1" ] || return 1
  here="$(/usr/bin/stat -f %d "$1" 2>/dev/null)"
  above="$(/usr/bin/stat -f %d "$1/.." 2>/dev/null)"
  [ -n "$here" ] && [ -n "$above" ] && [ "$here" != "$above" ]
}

# shared DIRECTORY: true when the directory is the folder shared with the Mac — a mounted volume,
# or a folder with Lumen's settings in it (which only Lumen writes). Not a folder of that name
# that a start cut short left behind: macOS then mounts the share beside it under another name,
# and what this script wrote into the leftover would keep it there for good.
shared() {
  [ -d "$1" ] && /bin/ls "$1" >/dev/null 2>&1 || return 1
  [ -f "$1/lumen-settings.env" ] || mounted "$1"
}

# The shared folder: macOS mounts it by itself; when it has not after a while, here. A copy of
# this script that a newer one took the place of hands the folder it found on, and a folder
# mounted here at an earlier run of the script is still there.
share=""
case "${LUMEN_GUEST_SHARE:-}" in
  "$SHARE"|"$SHARE 1"|"$OWN_MOUNT") ! shared "$LUMEN_GUEST_SHARE" || share="$LUMEN_GUEST_SHARE" ;;
esac
tries=0
while [ -z "$share" ] && [ "$tries" -lt 120 ]; do
  for place in "$SHARE" "$SHARE 1" "$OWN_MOUNT"; do
    if shared "$place"; then
      share="$place"
      break
    fi
  done
  [ -z "$share" ] || break
  if [ "$tries" -ge 25 ]; then
    /bin/mkdir -p "$OWN_MOUNT"
    if /sbin/mount_virtiofs "$TAG" "$OWN_MOUNT" 2>/dev/null || /sbin/mount -t virtiofs "$TAG" "$OWN_MOUNT" 2>/dev/null; then
      share="$OWN_MOUNT"
      break
    fi
  fi
  /bin/sleep 1
  tries=$((tries + 1))
done
[ -n "$share" ] || log "the shared folder did not appear: this machine keeps the settings it has"

# macOS may refuse background reads on the tools volume. In that case the
# host publishes the exact SHA-256 as a filename on that read-only mount.
# Read a bounded regular file once, check those same bytes, and only then
# write them into the root-owned staging file. Never trust a guest marker.
verified_copy() {
  [ -n "$share" ] && [ -f "$share/lumen-settings.env" ] && mounted "$TOOLS_MOUNT" || return 1
  /usr/bin/perl -MDigest::SHA=sha256_hex -MFcntl=:DEFAULT -e '
    my ($source, $mount) = @ARGV;
    sysopen(my $in, $source, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or exit 1;
    exit 1 unless -f $in && -s $in <= 1048576;
    my $data = "";
    while (1) {
      my $n = sysread($in, my $block, 65536);
      exit 1 unless defined $n;
      last unless $n;
      $data .= $block;
      exit 1 if length($data) > 1048576;
    }
    my $marker = "$mount/approved-" . sha256_hex($data);
    exit 1 unless -f $marker && !-l $marker;
    print $data or exit 1;
    close STDOUT or exit 1;
  ' "$share/lumen-guest.sh" "$TOOLS_MOUNT" > "$1" 2>/dev/null
}

script_version() {
  /usr/bin/sed -n 's/^TOOLS_VERSION=\([0-9]\{1,9\}\)$/\1/p' "$1" 2>/dev/null
}

# On a full boot hand over before applying settings. During a session stage
# the upgrade for the next boot so existing apps and documents stay open.
check_tools() {
  own=/usr/local/lumen/lumen-guest.sh
  [ ! -L "$TOOLS_MOUNT" ] || return 1
  /bin/mkdir -p "$TOOLS_MOUNT" 2>/dev/null || return 1
  if ! mounted "$TOOLS_MOUNT"; then
    /bin/chmod 700 "$TOOLS_MOUNT" 2>/dev/null || return 1
    /sbin/mount_virtiofs "$TOOLS_TAG" "$TOOLS_MOUNT" 2>/dev/null || return 1
  fi
  offered="$TOOLS_MOUNT/lumen-guest.sh"
  # The base has its own interactive installer in a subdirectory.
  if [ ! -f "$offered" ]; then
    [ -d "$TOOLS_MOUNT/Lumen Tools" ] && [ ! -f "$share/lumen-settings.env" ]
    return $?
  fi
  [ ! -L "$offered" ] || return 1
  next="$(/usr/bin/mktemp "$own.XXXXXX" 2>/dev/null)" || return 1
  if ! /bin/cp "$offered" "$next" 2>/dev/null && ! verified_copy "$next"; then
    /bin/rm -f "$next"
    return 1
  fi
  theirs="$(script_version "$next")"
  installed="$(script_version "$own")"
  if ! only '0-9' "$theirs"; then /bin/rm -f "$next"; return 1; fi
  if [ "$theirs" -le "$TOOLS_VERSION" ] || [ "$theirs" -le "${installed:-0}" ]; then
    /bin/rm -f "$next"
    return 0
  fi
  if ! /usr/sbin/chown root:wheel "$next" || ! /bin/chmod 755 "$next" ||
     ! /bin/sh -n "$next" || ! /bin/mv -f "$next" "$own"; then
    /bin/rm -f "$next"
    return 1
  fi
  log "installed tools $theirs"
  if [ "$1" = boot ]; then
    LUMEN_GUEST_UPDATED=1 LUMEN_GUEST_SHARE="$share" exec /bin/sh "$own"
  fi
}

retry_tools=0
if [ "${LUMEN_GUEST_UPDATED:-0}" != 1 ]; then
  check_tools boot || retry_tools=5
fi

revision="" timezone="" language="" locale="" hostname="" start_url="" computer="" appearance="" accent="" open_safari=1
wallpaper=0 hours="" first_weekday="" dock_position="" dock_autohide="" dock_size="" scrollbars=""
start_url_2="" start_url_3="" start_url_4="" start_url_5="" start_url_6="" keyboard="" browser_mode=0
clipboard_import=0 clipboard_sync=0
file_transfer=0
transfer_mounted=0
settings="$share/lumen-settings.env"
if [ -n "$share" ] && [ -f "$settings" ] && [ ! -L "$settings" ]; then
  revision="$(value LUMEN_REVISION "$settings")"
  timezone="$(value LUMEN_TIMEZONE "$settings")"
  language="$(value LUMEN_LANGUAGE "$settings")"
  locale="$(value LUMEN_LOCALE "$settings")"
  hostname="$(value LUMEN_HOSTNAME "$settings")"
  start_url="$(value LUMEN_START_URL "$settings")"
  computer="$(value LUMEN_COMPUTER_NAME "$settings")"
  appearance="$(value LUMEN_APPEARANCE "$settings")"
  accent="$(value LUMEN_ACCENT "$settings")"
  open_safari="$(value LUMEN_OPEN_SAFARI "$settings")"
  wallpaper="$(value LUMEN_WALLPAPER "$settings")"
  hours="$(value LUMEN_HOURS "$settings")"
  first_weekday="$(value LUMEN_FIRST_WEEKDAY "$settings")"
  dock_position="$(value LUMEN_DOCK_POSITION "$settings")"
  dock_autohide="$(value LUMEN_DOCK_AUTOHIDE "$settings")"
  dock_size="$(value LUMEN_DOCK_SIZE "$settings")"
  scrollbars="$(value LUMEN_SCROLLBARS "$settings")"
  start_url_2="$(value LUMEN_START_URL_2 "$settings")"
  start_url_3="$(value LUMEN_START_URL_3 "$settings")"
  start_url_4="$(value LUMEN_START_URL_4 "$settings")"
  start_url_5="$(value LUMEN_START_URL_5 "$settings")"
  start_url_6="$(value LUMEN_START_URL_6 "$settings")"
  keyboard="$(value LUMEN_KEYBOARD "$settings")"
  browser_mode="$(value LUMEN_BROWSER_MODE "$settings")"
  file_transfer="$(value LUMEN_FILE_TRANSFER "$settings")"
  clipboard_import="$(value LUMEN_CLIPBOARD_IMPORT "$settings")"
  clipboard_sync="$(value LUMEN_CLIPBOARD_SYNC "$settings")"
fi
only 'A-Za-z0-9' "$revision" || revision=""
only 'A-Za-z0-9_+/-' "$timezone" || timezone=""
only 'A-Za-z0-9-' "$language" || language=""
only 'A-Za-z0-9_' "$locale" || locale=""
only 'A-Za-z0-9-' "$hostname" || hostname=""
# page ADDRESS: the address if it is an http(s) one made of an address's characters; nothing else.
page() {
  case "$1" in
    http://*|https://*) ! only ']A-Za-z0-9:/?#@&=+,.~%_[-' "$1" || printf '%s' "$1" ;;
  esac
}
start_url="$(page "$start_url")"
start_url_2="$(page "$start_url_2")"
start_url_3="$(page "$start_url_3")"
start_url_4="$(page "$start_url_4")"
start_url_5="$(page "$start_url_5")"
start_url_6="$(page "$start_url_6")"
case "$timezone" in *..*|/*) timezone="" ;; esac
only "A-Za-z0-9 '-" "$computer" || computer=""
case "$appearance" in light|dark|auto) ;; *) appearance="" ;; esac
case "$accent" in multi|-1|0|1|2|3|4|5|6) ;; *) accent="" ;; esac
[ "$open_safari" = 0 ] || open_safari=1
[ "$wallpaper" = 1 ] || wallpaper=0
case "$hours" in 12|24) ;; *) hours="" ;; esac
case "$first_weekday" in 1|2|3|4|5|6|7) ;; *) first_weekday="" ;; esac
case "$dock_position" in bottom|left|right) ;; *) dock_position="" ;; esac
case "$dock_autohide" in 0|1) ;; *) dock_autohide="" ;; esac
case "$dock_size" in 16|[2-9][0-9]|1[01][0-9]|12[0-8]) ;; *) dock_size="" ;; esac
case "$scrollbars" in Automatic|WhenScrolling|Always) ;; *) scrollbars="" ;; esac
only 'a-z,' "$keyboard" || keyboard=""
[ "$browser_mode" = 1 ] || browser_mode=0

# layout NAME: macOS's own number, name and identifier of a keyboard layout Lumen names, into
# layout_id, layout_name and layout_source; false for a name that is none of them.
layout() {
  case "$1" in
    us) layout_id=0 layout_name="U.S." layout_source=com.apple.keylayout.US ;;
    british) layout_id=2 layout_name="British" layout_source=com.apple.keylayout.British ;;
    german) layout_id=3 layout_name="German" layout_source=com.apple.keylayout.German ;;
    french) layout_id=1 layout_name="French" layout_source=com.apple.keylayout.French ;;
    spanish) layout_id=87 layout_name="Spanish - ISO" layout_source=com.apple.keylayout.Spanish-ISO ;;
    russian) layout_id=19456 layout_name="Russian" layout_source=com.apple.keylayout.Russian ;;
    abc) layout_id=252 layout_name="ABC" layout_source=com.apple.keylayout.ABC ;;
    *) return 1 ;;
  esac
}

# The colour of selected text that goes with an accent colour, as System Settings sets the two.
highlight() {
  case "$1" in
    -1) printf '%s' "0.847059 0.847059 0.862745 Graphite" ;;
    0) printf '%s' "1.000000 0.733333 0.721569 Red" ;;
    1) printf '%s' "1.000000 0.874510 0.701961 Orange" ;;
    2) printf '%s' "1.000000 0.937255 0.690196 Yellow" ;;
    3) printf '%s' "0.752941 0.964706 0.678431 Green" ;;
    4) printf '%s' "0.698039 0.843137 1.000000 Blue" ;;
    5) printf '%s' "0.968627 0.831373 1.000000 Purple" ;;
    6) printf '%s' "1.000000 0.749020 0.823529 Pink" ;;
  esac
}

# The system's own settings: the time zone a page reads from Safari, and the machine's name.
if [ -n "$timezone" ] && [ -e "/var/db/timezone/zoneinfo/$timezone" ]; then
  /usr/bin/defaults write /Library/Preferences/com.apple.timezone.auto Active -bool false
  /usr/sbin/systemsetup -settimezone "$timezone" >/dev/null 2>&1 \
    || /bin/ln -sfn "/var/db/timezone/zoneinfo/$timezone" /etc/localtime
fi
if [ -n "$hostname" ]; then
  for name in ComputerName LocalHostName HostName; do
    /usr/sbin/scutil --set "$name" "$hostname" 2>/dev/null
  done
fi
# The name the person gave the computer, as Sharing shows it; the host name above goes with it.
[ -z "$computer" ] || /usr/sbin/scutil --set ComputerName "$computer" 2>/dev/null

user=""
uid=""
as_user() { /bin/launchctl asuser "$uid" /usr/bin/sudo -u "$user" "$@"; }

# put FILE TARGET: FILE, a new file of this script's, takes TARGET's place in one step, whatever was
# there: a link is replaced, never written through — nor followed into a folder it points to
# (mv -h; where mv has no -h, a link is removed first). A real folder in its place is left, and
# FILE is not put.
put() {
  /bin/mv -f -h "$1" "$2" 2>/dev/null && return 0
  [ ! -L "$2" ] || /bin/rm -f "$2"
  [ ! -d "$2" ] || return 1
  /bin/mv -f "$1" "$2"
}

# Which step of the start this script is at (tools 13), for the cover Lumen keeps over the
# machine's screen until the settings are in: signin (waiting for the person's session), locale,
# look, wallpaper, safari (the settings are in; Safari is being opened), ready. And, once this
# start's settings are in, which settings those were: the cover goes then.
stage=signin
ready_revision=""
# What this macOS and its Safari are: read once, at the first status written.
macos_version=""
macos_build=""
safari_version=""

# What this script says back, into the shared folder: written to a new file of its own and put in
# the status file's place, so that whatever was left there (a link) is replaced, not written
# through.
write_status() {
  [ -n "$share" ] || return 0
  said_file="$(/usr/bin/mktemp "$share/.lumen-status.XXXXXX" 2>/dev/null)" || return 0
  [ -n "$said_file" ] || return 0
  [ -n "$macos_version" ] || macos_version="$(/usr/bin/sw_vers -productVersion 2>/dev/null)"
  [ -n "$macos_build" ] || macos_build="$(/usr/bin/sw_vers -buildVersion 2>/dev/null)"
  [ -n "$safari_version" ] \
    || safari_version="$(/usr/bin/defaults read /Applications/Safari.app/Contents/Info CFBundleShortVersionString 2>/dev/null)"
  {
    [ "$transfer_mounted" = 0 ] || printf 'LUMEN_FILES_READY=1\n'
    printf 'LUMEN_TOOLS_VERSION=%s\n' "$TOOLS_VERSION"
    printf 'LUMEN_TOOLS_INSTALLED=%s\n' "$(script_version /usr/local/lumen/lumen-guest.sh)"
    [ "$retry_tools" = 0 ] || printf 'LUMEN_TOOLS_RETRY=1\n'
    printf 'LUMEN_MACOS_VERSION=%s\n' "$macos_version"
    printf 'LUMEN_MACOS_BUILD=%s\n' "$macos_build"
    printf 'LUMEN_SAFARI_VERSION=%s\n' "$safari_version"
    printf 'LUMEN_STAGE=%s\n' "$stage"
    [ -z "$ready_revision" ] || printf 'LUMEN_READY_REVISION=%s\n' "$ready_revision"
    [ -z "$1" ] || printf 'LUMEN_APPLIED_REVISION=%s\n' "$1"
    [ -z "$wallpaper_state" ] || printf 'LUMEN_WALLPAPER_STATE=%s\n' "$wallpaper_state"
    [ -z "$wallpaper_note" ] || printf 'LUMEN_WALLPAPER_NOTE=%s\n' "$wallpaper_note"
    [ -z "$keyboard_state" ] || printf 'LUMEN_KEYBOARD_STATE=%s\n' "$keyboard_state"
    [ -z "$menu_bar_state" ] || printf 'LUMEN_MENU_BAR_STATE=%s\n' "$menu_bar_state"
    [ -z "$screen_sleep" ] || printf 'LUMEN_SCREEN_SLEEP=%s\n' "$screen_sleep"
    [ -z "$screen_sleep_note" ] || printf 'LUMEN_SCREEN_SLEEP_NOTE=%s\n' "$screen_sleep_note"
    # What the system has now, read back from it: Lumen compares it with what it asked for.
    zone_now="$(/usr/bin/readlink /etc/localtime 2>/dev/null)"
    zone_now="${zone_now#/var/db/timezone/zoneinfo/}"
    ! only 'A-Za-z0-9_+/-' "$zone_now" || printf 'LUMEN_TIMEZONE_NOW=%s\n' "$zone_now"
    if [ -n "$user" ]; then
      language_now="$(as_user /usr/bin/defaults read -g AppleLanguages 2>/dev/null | /usr/bin/tr -d ' ",()' | /usr/bin/sed -n '/./{p;q;}')"
      ! only 'A-Za-z0-9-' "$language_now" || printf 'LUMEN_LANGUAGE_NOW=%s\n' "$language_now"
      locale_now="$(as_user /usr/bin/defaults read -g AppleLocale 2>/dev/null | /usr/bin/head -n 1)"
      ! only 'A-Za-z0-9_@=;-' "$locale_now" || printf 'LUMEN_LOCALE_NOW=%s\n' "$locale_now"
    fi
    printf 'LUMEN_SETUP_DONE=1\n'
  } > "$said_file" 2>/dev/null
  /bin/chmod 644 "$said_file" 2>/dev/null
  put "$said_file" "$share/lumen-status.env" 2>/dev/null || /bin/rm -f "$said_file" 2>/dev/null
}

# Lumen's desktop picture, as the app drew it for this machine's screen. A picture is kept under a
# name of its own (by its checksum) — macOS shows a changed file of the same name as the old one.
#
# It is set at sign-in and looked at again a few times in the machine's first minute and a half:
# a machine at its first start is a Mac the system has not seen (new hardware, a new display),
# and what the system then settles on for its desktop can come after the picture was set. Once
# that time has passed with the picture in place it is left alone for good — a person who then
# chooses another in the machine keeps theirs.
#
# What came of it goes back to Lumen in the status file: LUMEN_WALLPAPER_STATE (off, none — no
# picture in the shared folder —, set, kept, failed) and, for a failure, what the system said.
#
# The pictures are kept in a folder of root's, which nobody else can write: root writes there.
# (Tools 6 and before kept them in /Users/Shared/Lumen, which anyone can write; a picture marked
# set there is taken as set, and nothing else is read from there.) The picture in the shared
# folder is read as the person — the folder is theirs to write, and a link there to a file only
# root may read must not become a picture anyone may read — at most 64 MB of it.
WALLPAPERS="/Library/Application Support/Lumen"
OLD_WALLPAPERS=/Users/Shared/Lumen
wallpaper_state=""
wallpaper_note=""
wallpaper_looks=0
picture=""
# wallpapers_ready: the folder for the pictures is there, a folder (not a link), root's, 755.
wallpapers_ready() {
  [ ! -L "$WALLPAPERS" ] || return 1
  /bin/mkdir -p "$WALLPAPERS" 2>/dev/null || return 1
  [ -d "$WALLPAPERS" ] && [ ! -L "$WALLPAPERS" ] || return 1
  /usr/sbin/chown root:wheel "$WALLPAPERS" 2>/dev/null
  /bin/chmod 755 "$WALLPAPERS"
}
set_wallpaper() {
  wallpaper_note=""
  if [ "$wallpaper" != 1 ]; then wallpaper_state=off; return 0; fi
  offered="$share/lumen-wallpaper.png"
  if [ -z "$share" ] || [ ! -f "$offered" ] || [ -L "$offered" ]; then wallpaper_state=none; return 0; fi
  sum="$(as_user /usr/bin/cksum "$offered" 2>/dev/null | /usr/bin/cut -d ' ' -f 1)"
  if ! only '0-9' "$sum"; then wallpaper_state=failed; wallpaper_note="the picture could not be read"; return 0; fi
  picture="$WALLPAPERS/wallpaper-$sum.png"
  if [ -e "$picture.set" ] || [ -e "$OLD_WALLPAPERS/wallpaper-$sum.png.set" ]; then wallpaper_state=kept; return 0; fi
  if ! wallpapers_ready; then
    wallpaper_state=failed; wallpaper_note="the folder for the picture could not be made"; return 0
  fi
  if [ ! -f "$picture" ] || [ -L "$picture" ]; then
    /bin/rm -f "$WALLPAPERS"/wallpaper-*.png "$WALLPAPERS"/wallpaper-*.png.set 2>/dev/null
    incoming="$(/usr/bin/mktemp "$WALLPAPERS/incoming.XXXXXX" 2>/dev/null)"
    # The copy is the picture whose checksum was taken: one changed meanwhile is not taken.
    if [ -z "$incoming" ] || ! as_user /usr/bin/head -c 67108864 "$offered" > "$incoming" 2>/dev/null \
        || [ "$(/usr/bin/cksum < "$incoming" 2>/dev/null | /usr/bin/cut -d ' ' -f 1)" != "$sum" ] \
        || ! /bin/chmod 644 "$incoming" || ! /bin/mv -f "$incoming" "$picture"; then
      [ -z "$incoming" ] || /bin/rm -f "$incoming" 2>/dev/null
      wallpaper_state=failed; wallpaper_note="the picture could not be copied into the machine"; return 0
    fi
  fi
  # By the system's own call for it, in the person's session: no other app is told to do it, so
  # nothing asks the person for a permission. A screen that already shows the picture is left.
  answer="$(as_user /usr/bin/osascript -l JavaScript -e 'function run(argv) {
    ObjC.import("AppKit");
    var path = argv[0];
    var url = $.NSURL.fileURLWithPath(path);
    var workspace = $.NSWorkspace.sharedWorkspace;
    var screens = $.NSScreen.screens;
    var count = screens.count;
    if (!(count > 0)) { return "no screen to set it on"; }
    var answer = "kept";
    for (var i = 0; i < count; i++) {
      var screen = screens.objectAtIndex(i);
      var shown = "";
      try { shown = ObjC.unwrap(workspace.desktopImageURLForScreen(screen).path); } catch (e) { shown = ""; }
      if (shown === path) { continue; }
      if (!workspace.setDesktopImageURLForScreenOptionsError(url, screen, $.NSDictionary.dictionary, null)) { return "the system refused the picture"; }
      answer = "set";
    }
    return answer;
  }' "$picture" 2>"$WALLPAPERS/said")"
  # The answer is what the program returned; what the system printed beside it (it prints
  # warnings of its own) is only looked at when there is no answer to go by.
  case "$answer" in
    set|kept) wallpaper_state=set ;;
    *)
      wallpaper_state=failed
      [ -n "$answer" ] || answer="$(/usr/bin/head -n 3 "$WALLPAPERS/said" 2>/dev/null)"
      wallpaper_note="$(printf '%s' "$answer" | /usr/bin/tr '\n' ' ' | /usr/bin/tr -cd 'A-Za-z0-9 .,:()_/-' | /usr/bin/cut -c 1-110)"
      [ -n "$wallpaper_note" ] || wallpaper_note="no answer from the system"
      log "wallpaper: $wallpaper_note" ;;
  esac
}

# Apply the layout in the guest's signed-in session and save it for future logins.
# Only do this when the profile's choice changes so later guest edits survive.
keyboard_state=""
menu_bar_state=""
# What came of Lumen's word to put the display to sleep (tools 14): asleep, awake, or locks (left
# on: the screen lock is on); with locks, what the system said of its lock.
screen_sleep=""
screen_sleep_note=""
screen_asleep=0
screen_asked=0
set_keyboard() {
  [ -n "$keyboard" ] || return 0
  if [ "$(as_user /usr/bin/defaults read io.lumenbrowser.guest keyboard 2>/dev/null)" = "$keyboard" ]; then
    keyboard_state=set
    return 0
  fi
  set --
  first_source=""
  sources=""
  old_ifs="$IFS"
  IFS=,
  for name in $keyboard; do
    IFS="$old_ifs"
    layout "$name" || return 0
    [ -n "$first_source" ] || first_source="$layout_source"
    sources="${sources:+$sources,}$layout_source"
    set -- "$@" "<dict><key>InputSourceKind</key><string>Keyboard Layout</string><key>KeyboardLayout ID</key><integer>$layout_id</integer><key>KeyboardLayout Name</key><string>$layout_name</string></dict>"
  done
  IFS="$old_ifs"
  [ "$#" -gt 0 ] || return 0
  as_user /usr/bin/defaults write com.apple.HIToolbox AppleEnabledInputSources -array "$@" 2>/dev/null || return 0
  as_user /usr/bin/defaults write com.apple.HIToolbox AppleSelectedInputSources -array "$1" 2>/dev/null || return 0
  as_user /usr/bin/defaults write com.apple.HIToolbox AppleInputSourceHistory -array "$1" 2>/dev/null
  as_user /usr/bin/defaults write com.apple.HIToolbox AppleCurrentKeyboardLayoutInputSourceID -string "$first_source" 2>/dev/null || return 0
  # TIS operates in the console user's login session. Read the active source back before
  # reporting success. If the session is not ready, the saved settings take effect on login.
  live_keyboard="$(as_user /usr/bin/osascript -l JavaScript -e 'function run(argv) {
    ObjC.import("Carbon");
    ObjC.bindFunction("TISCreateInputSourceList", ["id", ["id", "bool"]]);
    ObjC.bindFunction("TISCopyCurrentKeyboardInputSource", ["id", []]);
    ObjC.bindFunction("TISGetInputSourceProperty", ["id", ["id", "id"]]);
    ObjC.bindFunction("TISEnableInputSource", ["int", ["id"]]);
    ObjC.bindFunction("TISSelectInputSource", ["int", ["id"]]);
    var idKey = ObjC.castRefToObject($.kTISPropertyInputSourceID);
    var enabledKey = ObjC.castRefToObject($.kTISPropertyInputSourceIsEnabled);
    function currentID() {
      var current = $.TISCopyCurrentKeyboardInputSource();
      return current && !current.isNil() ? ObjC.unwrap($.TISGetInputSourceProperty(current, idKey)) : "";
    }
    var ids = argv[0].split(","), sources = [];
    for (var i = 0; i < ids.length; i++) {
      var filter = $.NSMutableDictionary.alloc.init;
      filter.setObjectForKey($(ids[i]), idKey);
      var matches = $.TISCreateInputSourceList(filter, true);
      if (Number(matches.count) !== 1) return "";
      var input = matches.objectAtIndex(0);
      if (!ObjC.unwrap($.TISGetInputSourceProperty(input, enabledKey)) && Number($.TISEnableInputSource(input)) !== 0) return "";
      sources.push(input);
    }
    if (currentID() !== ids[0] && Number($.TISSelectInputSource(sources[0])) !== 0) return "";
    var enabled = sources.every(function(s) { return ObjC.unwrap($.TISGetInputSourceProperty(s, enabledKey)); });
    return enabled && currentID() === ids[0] ? "active" : "";
  }' "$sources" 2>/dev/null)"
  as_user /usr/bin/defaults write io.lumenbrowser.guest keyboard -string "$keyboard" 2>/dev/null
  if [ "$live_keyboard" = active ]; then keyboard_state=set; else keyboard_state=next; fi
}

# The person's side — the language Safari tells sites, and Safari itself — once someone is signed
# in (automatic sign-in: at once; otherwise when the person has typed the password).
# The two transfer folders belong to this machine and are presented only when enabled.
# Finder shortcuts are created as the signed-in user, never by root in a user's home.
setup_file_transfer() {
  transfer_volume="$share"
  if [ "$file_transfer" = 1 ]; then
    for folder in "From Mac" "To Mac"; do
      [ -d "$transfer_volume/$folder" ] && [ ! -L "$transfer_volume/$folder" ] || return 1
    done
  fi
  as_user /usr/bin/perl -e '
    use strict;
    use Errno qw(EEXIST EACCES EPERM);
    my ($volume, $enabled, $language, @mounts) = @ARGV;
    my $home = (getpwuid($<))[7];
    my $desktop = "$home/Desktop";
    my $support = "$home/Library/Application Support";
    my $bridge = "$support/Lumen File Exchange";
    my $on = $enabled eq "1";
    exit 0 if !$on && !-d $bridge;
    if ($on && !mkdir($bridge, 0700)) { exit 1 unless $! == EEXIST; }
    exit 1 unless -d $bridge && !-l $bridge && -o $bridge;
    my @names = ("From Mac", "To Mac");
    my @ru = ("Файлы с Mac", "На Mac");
    for my $i (0, 1) {
      # macOS can protect Desktop shortcuts from deletion by a background tool.
      # Turn their destination into a read-only, guest-local folder when disconnected.
      my $target = "$bridge/$names[$i]";
      my $next = $on ? "$volume/$names[$i]" : "/var/empty";
      my %legacy = map { ("$_/$names[$i]", 1) } @mounts;
      my $prior = readlink($target);
      if (!defined($prior)) {
        symlink($next, $target) or exit 1;
      } elsif ($prior ne $next) {
        exit 1 unless $prior eq "/var/empty" || exists $legacy{$prior};
        unlink($target) && symlink($next, $target) or exit 1;
      }
      my $chosen = $language =~ /^ru(?:-|$)/i ? $ru[$i] : $names[$i];
      for my $base ($names[$i], $ru[$i]) {
        my $wanted = $on && $base eq $chosen;
        my $free;
        my $found = 0;
        for my $n (1..99) {
          my $link = "$desktop/$base" . ($n == 1 ? "" : " ($n)");
          my $previous = readlink($link);
          if (defined($previous) && ($previous eq $target || exists $legacy{$previous})) {
            if ($wanted && $previous eq $target && !$found) { $found = 1; next; }
            if (unlink($link)) { $free //= $link if $wanted; }
            elsif ($! != EACCES && $! != EPERM) { exit 1; }
          } elsif ($wanted && !defined($free) && !-e $link && !-l $link) {
            $free = $link;
          }
        }
        if ($wanted && !$found) {
          defined($free) && symlink($target, $free) or exit 1;
        }
      }
    }
  ' "$transfer_volume" "$file_transfer" "${language:-${language_now:-}}" "$SHARE" "$SHARE 1" "$OWN_MOUNT" || return 1
  if [ "$file_transfer" = 1 ]; then transfer_mounted=1; fi
}
user_done=0
apply_for_user() {
  user="$(/usr/bin/stat -f %Su /dev/console 2>/dev/null)"
  case "$user" in
    ""|root|loginwindow|_mbsetupuser) user=""; return 1 ;;
  esac
  uid="$(/usr/bin/id -u "$user" 2>/dev/null)"
  [ -n "$uid" ] || { user=""; return 1; }
  # Signed in: the person's language and region, and the keyboard, first.
  stage=locale
  write_status ""
  if [ -n "$language" ]; then
    as_user /usr/bin/defaults write -g AppleLanguages -array "$language"
    if [ -n "$locale" ]; then
      # A machine that comes to another region — the base's person chose theirs in macOS's setup,
      # and this machine's language follows its proxy to another — leaves behind what macOS wrote
      # down for the old one: its units, its temperature scale, its own formats of dates and
      # numbers, its clock and week. They are removed once for each region the machine is given
      # (which one was last is noted beside the person's settings) — System Settings does the same
      # as the region changes —, so that the new region's own stand; what the profile sets of them
      # is written below, and what the person changes in the machine afterwards is kept.
      as_user /usr/bin/defaults write -g AppleLocale -string "$locale"
      if [ "$(as_user /usr/bin/defaults read io.lumenbrowser.guest locale 2>/dev/null)" != "$locale" ]; then
        for key in AppleMeasurementUnits AppleMetricUnits AppleTemperatureUnit AppleICUDateFormatStrings \
            AppleICUTimeFormatStrings AppleICUNumberFormatStrings AppleICUNumberSymbols AppleICUForce12HourTime \
            AppleICUForce24HourTime AppleFirstWeekday; do
          as_user /usr/bin/defaults delete -g "$key" 2>/dev/null
        done
        as_user /usr/bin/defaults write io.lumenbrowser.guest locale -string "$locale" 2>/dev/null
      fi
    fi
  fi
  set_keyboard
  stage=look
  write_status ""
  # The system's look, which a page can read: set before Safari is opened, which takes it then.
  case "$appearance" in
    dark)
      as_user /usr/bin/defaults write -g AppleInterfaceStyle -string Dark
      as_user /usr/bin/defaults delete -g AppleInterfaceStyleSwitchesAutomatically 2>/dev/null ;;
    light)
      as_user /usr/bin/defaults delete -g AppleInterfaceStyle 2>/dev/null
      as_user /usr/bin/defaults delete -g AppleInterfaceStyleSwitchesAutomatically 2>/dev/null ;;
    auto)
      as_user /usr/bin/defaults delete -g AppleInterfaceStyle 2>/dev/null
      as_user /usr/bin/defaults write -g AppleInterfaceStyleSwitchesAutomatically -bool true ;;
  esac
  case "$accent" in
    "") ;;
    multi)
      as_user /usr/bin/defaults delete -g AppleAccentColor 2>/dev/null
      as_user /usr/bin/defaults delete -g AppleHighlightColor 2>/dev/null ;;
    *)
      as_user /usr/bin/defaults write -g AppleAccentColor -int "$accent"
      as_user /usr/bin/defaults write -g AppleHighlightColor -string "$(highlight "$accent")" ;;
  esac
  # The clock and the week, as Date & Time and Language & Region set them.
  case "$hours" in
    24)
      as_user /usr/bin/defaults write -g AppleICUForce24HourTime -bool true
      as_user /usr/bin/defaults delete -g AppleICUForce12HourTime 2>/dev/null ;;
    12)
      as_user /usr/bin/defaults write -g AppleICUForce12HourTime -bool true
      as_user /usr/bin/defaults delete -g AppleICUForce24HourTime 2>/dev/null ;;
  esac
  [ -z "$first_weekday" ] || as_user /usr/bin/defaults write -g AppleFirstWeekday -dict gregorian -int "$first_weekday"
  # When scroll bars show: an app takes it as it starts, so before Safari.
  [ -z "$scrollbars" ] || as_user /usr/bin/defaults write -g AppleShowScrollBars -string "$scrollbars"
  # The Dock: what it leaves of the screen is what a page is told is free. It is started again
  # only when something of it was changed — it takes its settings as it starts.
  # A machine shown as a browser: the menu bar and the Dock stay out of sight, whatever is in
  # front (Safari full screen hides both by itself; this is for the moments it is not). The menu
  # bar takes it at the next sign-in, which the status says (a machine with instant wake is woken,
  # not started: Lumen shuts it down once for it). Noted beside the person's settings, so that a
  # machine no longer shown so gets its menu bar back, and its Dock unless the profile hides it.
  browser_was="$(as_user /usr/bin/defaults read io.lumenbrowser.guest browser 2>/dev/null)"
  if [ "$browser_mode" = 1 ]; then
    dock_autohide=1
    if [ "$browser_was" != 1 ]; then
      as_user /usr/bin/defaults write -g _HIHideMenuBar -bool true
      as_user /usr/bin/defaults write io.lumenbrowser.guest browser -string 1 2>/dev/null
      menu_bar_state=next
    fi
  elif [ "$browser_was" = 1 ]; then
    as_user /usr/bin/defaults delete -g _HIHideMenuBar 2>/dev/null
    as_user /usr/bin/defaults delete io.lumenbrowser.guest browser 2>/dev/null
    [ -n "$dock_autohide" ] || dock_autohide=0
    menu_bar_state=next
  fi
  dock_changed=0
  if [ -n "$dock_position" ] && [ "$(as_user /usr/bin/defaults read com.apple.dock orientation 2>/dev/null)" != "$dock_position" ]; then
    as_user /usr/bin/defaults write com.apple.dock orientation -string "$dock_position"
    dock_changed=1
  fi
  if [ -n "$dock_autohide" ] && [ "$(as_user /usr/bin/defaults read com.apple.dock autohide 2>/dev/null)" != "$dock_autohide" ]; then
    as_user /usr/bin/defaults write com.apple.dock autohide -bool "$([ "$dock_autohide" = 1 ] && echo true || echo false)"
    dock_changed=1
  fi
  if [ -n "$dock_size" ] && [ "$(as_user /usr/bin/defaults read com.apple.dock tilesize 2>/dev/null)" != "$dock_size" ]; then
    as_user /usr/bin/defaults write com.apple.dock tilesize -int "$dock_size"
    dock_changed=1
  fi
  [ "$dock_changed" = 0 ] || /usr/bin/killall Dock 2>/dev/null
  # Kept per machine by macOS (by its hardware identifier), so not what the base system had: no
  # screen saver, which would lock a machine left alone behind a password nobody types here.
  as_user /usr/bin/defaults -currentHost write com.apple.screensaver idleTime -int 0 2>/dev/null
  # The desktop first: Safari opened before the Dock is there opens behind it. The picture
  # before the wait, so that the desktop appears with it — and after, for a session that was not
  # ready to take it.
  if [ "$wallpaper" = 1 ]; then
    stage=wallpaper
    write_status ""
  fi
  set_wallpaper
  /bin/sleep 4
  set_wallpaper
  # This start's settings are in — the language and region, the look, the Dock, the picture —
  # and Lumen may give the person the screen: said before Safari is opened (it starts in them),
  # not after the picture's later looks.
  ready_revision="$revision"
  opens=0
  if [ -n "$share" ] && [ -f "$settings" ] && [ "$open_safari" = 1 ]; then opens=1; fi
  if [ "$opens" = 1 ]; then stage=safari; else stage=ready; fi
  write_status ""
  if [ "$opens" = 1 ]; then
    if [ -n "$start_url" ]; then
      # The first page, and those after it: each in a tab of its own.
      set -- "$start_url"
      for more in "$start_url_2" "$start_url_3" "$start_url_4" "$start_url_5" "$start_url_6"; do
        [ -z "$more" ] || set -- "$@" "$more"
      done
      as_user /usr/bin/open -a Safari "$@" 2>/dev/null
    else
      as_user /usr/bin/open -a Safari 2>/dev/null
    fi
  fi
  setup_file_transfer
  stage=ready
  write_status "$revision"
  user_done=1
  return 0
}

quit_safari() {
  [ -n "$user" ] || return 0
  /usr/bin/pgrep -x Safari >/dev/null 2>&1 || return 0
  as_user /usr/bin/osascript -e 'tell application "Safari" to quit' >/dev/null 2>&1 &
  waited=0
  while [ "$waited" -lt 10 ] && /usr/bin/pgrep -x Safari >/dev/null 2>&1; do
    /bin/sleep 1
    waited=$((waited + 1))
  done
}

# The display, asleep while Lumen's word for it is in the shared folder: the machine's window on
# the Mac has been out of sight for a while (tools 14). Nobody sees it, and a Mac's display that
# sleeps draws nothing — nor do the pages in it, which are hidden meanwhile, as on any Mac whose
# display slept. Not where the person's screen lock is on (or the system does not say it is off):
# waking the display would then ask for the account's password, which is the installer's to
# turn off. Woken by a person's activity said to the system (caffeinate -u): no key or click
# reaches anything in the machine.
sleep_screen() {
  said="$(as_user /usr/sbin/sysadminctl -screenLock status 2>&1)"
  case "$said" in
    *screenLock*" off"*) ;;
    *)
      screen_sleep=locks
      screen_sleep_note="$(printf '%s' "$said" | /usr/bin/tr '\n' ' ' | /usr/bin/tr -cd 'A-Za-z0-9 .,:()_/-' | /usr/bin/cut -c 1-110)"
      log "the display is left on: the screen lock is not off"
      write_status "$revision"
      return 0 ;;
  esac
  /usr/bin/pmset displaysleepnow >/dev/null 2>&1
  screen_asleep=1
  screen_sleep=asleep
  screen_sleep_note=""
  write_status "$revision"
}
wake_screen() {
  /usr/bin/caffeinate -u -t 1 >/dev/null 2>&1
  screen_asleep=0
  screen_sleep=awake
  write_status "$revision"
}

# The share is guest-writable. Its offer is opened by the signed-in user without following
# links or blocking on a pipe. Only plain text can reach that user's local pasteboard.
last_clipboard_id=""
pending_clipboard_receipt=""
receive_clipboard() {
  transfer="$(as_user /usr/bin/perl -MFcntl=:DEFAULT -e '
    sysopen(my $in, $ARGV[0], O_RDONLY | O_NONBLOCK | O_NOFOLLOW) or exit 1;
    exit 1 unless -f $in;
    my $bytes = "";
    while (length($bytes) < 65574) {
      my $n = sysread($in, $bytes, 65574 - length($bytes), length($bytes));
      exit 1 unless defined $n;
      last unless $n;
    }
    print $bytes if length($bytes) <= 65573;
  ' "$share/lumen-clipboard" 2>/dev/null | as_user /usr/bin/osascript -l JavaScript -e '
    ObjC.import("AppKit")
    function run(args) {
      const data = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile
      const value = $.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding).js
      if (!value || value.length <= 37 || value[36] !== "\n") return ""
      const id = value.slice(0, 36)
      if (!/^[A-F0-9]{8}(-[A-F0-9]{4}){3}-[A-F0-9]{12}$/.test(id) || id === args[0]) return ""
      const board = $.NSPasteboard.generalPasteboard
      const item = $.NSPasteboardItem.alloc.init
      if (!item.setStringForType($(value.slice(37)), $.NSPasteboardTypeString) ||
          !item.setStringForType($(id), $("io.lumenbrowser.vm-clipboard-origin"))) return ""
      board.prepareForNewContentsWithOptions($.NSPasteboardContentsCurrentHostOnly)
      return board.writeObjects($.NSArray.arrayWithObject(item)) ? id : ""
    }
  ' "$last_clipboard_id" 2>/dev/null)"
  if [ "${#transfer}" -eq 36 ] && only 'A-F0-9-' "$transfer"; then
    # The paste succeeded even if writing its receipt fails. A retry must leave newly copied text alone.
    last_clipboard_id="$transfer"
    pending_clipboard_receipt="$transfer"
  fi
  [ -n "$pending_clipboard_receipt" ] || return
  # Keep the descriptor until the receipt is complete; the guest can rename entries in this folder.
  /usr/bin/perl -MFile::Temp=tempfile -e '
    my ($dir, $id) = @ARGV;
    my ($out, $path) = tempfile(".lumen-clipboard-receipt.XXXXXX", DIR => $dir, UNLINK => 1);
    chmod 0644, $out or exit 1;
    print {$out} $id or exit 1;
    close $out or exit 1;
    rename $path, "$dir/lumen-clipboard-receipt" or exit 1;
  ' "$share" "$pending_clipboard_receipt" && pending_clipboard_receipt=""
}

# One observer in the signed-in GUI session. Only a new user copy is exported. Imported
# items carry our origin type, so they cannot echo. The host renews its grant at each start.
watch_guest_clipboard() {
  umask 077
  as_user /usr/bin/osascript -l JavaScript - "$share" "$$" <<'LUMEN_CLIPBOARD_JS'
ObjC.import("AppKit")
ObjC.bindFunction("open", ["int", ["string", "int"]])
ObjC.bindFunction("getpgid", ["int", ["int"]])

function sessionAt(path) {
    const fd = $.open(path, 0x104) // Darwin O_NOFOLLOW | O_NONBLOCK
    if (fd < 0) return null
    const file = $.NSFileHandle.alloc.initWithFileDescriptorCloseOnDealloc(fd, true)
    try {
        const data = file.readDataOfLength(37)
        if (Number(data.length) !== 36) return null
        const id = ObjC.unwrap($.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding))
        return /^[A-F0-9]{8}(-[A-F0-9]{4}){3}-[A-F0-9]{12}$/.test(id) ? id : null
    } finally { file.closeFile }
}

function run(args) {
    const board = $.NSPasteboard.generalPasteboard
    const blocked = $(["public.file-url", "org.nspasteboard.ConcealedType",
                       "org.nspasteboard.TransientType", "io.lumenbrowser.vm-clipboard-origin"])
    const path = args[0] + "/lumen-clipboard-from-guest"
    let previous = board.changeCount
    let expires = 0
    while ($.getpgid(Number(args[1])) >= 0) {
        $.NSThread.sleepForTimeInterval(0.2)
        try {
            const change = board.changeCount
            if (change === previous && (!expires || Date.now() < expires)) continue
            if (expires) {
                $.NSFileManager.defaultManager.removeItemAtPathError($(path), null)
                expires = 0
            }
            if (change === previous) continue
            previous = change
            const session = sessionAt(args[0] + "/lumen-clipboard-session")
            if (!session || !board.availableTypeFromArray(blocked).isNil()) continue
            const text = board.stringForType($.NSPasteboardTypeString)
            if (text.isNil() || Number(text.length) === 0 || Number(text.length) > 65536 ||
                text.lengthOfBytesUsingEncoding($.NSUTF8StringEncoding) > 65536 || board.changeCount !== change) continue
            const data = $(session + "\n" + ObjC.unwrap(text)).dataUsingEncoding($.NSUTF8StringEncoding)
            if (data.writeToFileOptionsError($(path), $.NSDataWritingAtomic, null)) expires = Date.now() + 10000
        } catch (_) {
            // The pasteboard provider or the private share can disappear during a copy.
        }
    }
}
LUMEN_CLIPBOARD_JS
}

# One short sample on request from the inspector. Run in a separate process
# so the one-second CPU interval never delays shutdown or clipboard updates.
# No process names, file names or command lines are collected. The request is
# an opaque correlation ID, never a command or a path.
sample_usage() {
  export LC_ALL=C
  sample_id="$(as_user /usr/bin/head -c 33 "$share/lumen-usage-request" 2>/dev/null)"
  /bin/rm -f "$share/lumen-usage-request" 2>/dev/null
  [ "${#sample_id}" -eq 32 ] || return 0
  case "$sample_id" in *[!A-F0-9]*) return 0 ;; esac
  # iostat reports the average since boot first. Only the second line of
  # numbers describes this interval. The idle column is for all vCPUs.
  cpu="$(/usr/sbin/iostat -C -n 0 -c 2 -w 1 2>/dev/null | /usr/bin/awk '
    $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ { n++; idle=$3 }
    END { if (n == 2 && idle <= 100) print 100-idle }')"
  [ -n "$cpu" ] || return 0
  # Report the three page counts separately. They do not equal the host
  # process footprint or macOS Activity Monitor’s total memory used.
  memory="$(/usr/bin/vm_stat 2>/dev/null | /usr/bin/awk '
    /page size of [0-9]+ bytes/ { size=$(NF-1) }
    /^Pages active:/ { active=$NF }
    /^Pages wired down:/ { wired=$NF }
    /^Pages occupied by compressor:/ { compressed=$NF }
    END {
      if (size !~ /^[0-9]+$/ || active !~ /^[0-9]+[.]?$/ ||
          wired !~ /^[0-9]+[.]?$/ || compressed !~ /^[0-9]+[.]?$/) exit
      printf "%.0f %.0f %.0f", size*active, size*wired, size*compressed
    }')"
  [ -n "$memory" ] || return 0
  sample_file="$(/usr/bin/mktemp "$share/.lumen-usage.XXXXXX" 2>/dev/null)" || return 0
  if printf '%s %s %s\n' "$sample_id" "$cpu" "$memory" > "$sample_file"; then
    put "$sample_file" "$share/lumen-usage" 2>/dev/null && return 0
  fi
  /bin/rm -f "$sample_file" 2>/dev/null
}

usage_worker=""
clipboard_watcher=""
write_status ""
ticks=0
woke_word=""
while :; do
  [ "$user_done" = 1 ] || apply_for_user
  # Lumen woke this machine from a saved state (it leaves a word of its own in the shared folder
  # each time): this script went on where it was, and so did the clock — at the moment the
  # machine was put to sleep. The time is asked for; the machine's network answers with the
  # Mac's clock, whoever is asked, and nothing leaves.
  if [ -n "$share" ] && [ -f "$share/lumen-woke" ] && [ ! -L "$share/lumen-woke" ]; then
    word="$(/usr/bin/head -c 64 "$share/lumen-woke" 2>/dev/null)"
    /bin/rm -f "$share/lumen-woke" 2>/dev/null
    if only 'A-Za-z0-9' "$word" && [ "$word" != "$woke_word" ]; then
      woke_word="$word"
      retry_tools=1
      log "woken from a saved state: asking for the time"
      # Answered at once by the machine's own network; waited for, so that the clock is right
      # before anything else here goes on.
      /usr/bin/sntp -sS time.apple.com >/dev/null 2>&1
    fi
  fi
  requested_tools=0
  if [ "$user_done" = 1 ] && [ -n "$share" ] && [ -f "$share/lumen-check-tools" ]; then
    /bin/rm -f "$share/lumen-check-tools"
    retry_tools=1
    requested_tools=1
  fi
  if [ "$user_done" = 1 ] && [ "$retry_tools" -gt 0 ]; then
    retry_tools=$((retry_tools - 1))
    if [ "$retry_tools" = 0 ]; then
      if ! check_tools session; then
        retry_tools=30
        if [ "$requested_tools" = 1 ] && mounted "$TOOLS_MOUNT"; then
          as_user /usr/bin/open -R "$TOOLS_MOUNT/Update Lumen Tools.command" >/dev/null 2>&1
        fi
      fi
      write_status "$revision"
    fi
  fi
  # The picture again at about 10, 20, 40 and 80 seconds after sign-in; then it is left for good.
  if [ "$user_done" = 1 ] && [ "$wallpaper_looks" -lt 4 ]; then
    ticks=$((ticks + 1))
    case "$ticks" in
      5|10|20|40)
        set_wallpaper
        wallpaper_looks=$((wallpaper_looks + 1))
        if [ "$wallpaper_looks" -ge 4 ] && [ "$wallpaper_state" = set ] && [ -n "$picture" ]; then
          : > "$picture.set" 2>/dev/null
        fi
        write_status "$revision" ;;
    esac
  fi
  if [ -n "$share" ] && [ -e "$share/lumen-shutdown" ]; then
    log "Lumen asked for a shutdown"
    /bin/rm -f "$share/lumen-shutdown" 2>/dev/null
    quit_safari
    /sbin/shutdown -h now
    exit 0
  fi
  # Lumen's word to put the display to sleep: taken once each time it is left; the display is
  # woken once it is gone — as soon as the window is seen, so looked for every second meanwhile.
  if [ "$user_done" = 1 ] && [ -n "$share" ] && [ -f "$share/lumen-screen-sleep" ] && [ ! -L "$share/lumen-screen-sleep" ]; then
    if [ "$screen_asked" = 0 ]; then
      screen_asked=1
      sleep_screen
    fi
  else
    screen_asked=0
    [ "$screen_asleep" = 0 ] || wake_screen
  fi
  if [ "$user_done" = 1 ] && [ -n "$share" ] && [ -f "$share/lumen-usage-request" ] && [ ! -L "$share/lumen-usage-request" ] &&
     { [ -z "$usage_worker" ] || ! kill -0 "$usage_worker" 2>/dev/null; }; then
    sample_usage >/dev/null 2>&1 &
    usage_worker=$!
  fi
  if [ "$clipboard_import" = 1 ] && [ "$user_done" = 1 ] && [ -n "$share" ]; then
    if [ "$clipboard_sync" = 1 ] && { [ -z "$clipboard_watcher" ] || ! kill -0 "$clipboard_watcher" 2>/dev/null; }; then
      watch_guest_clipboard >/dev/null 2>&1 &
      clipboard_watcher=$!
    fi
    # Look for new text during the existing wait, without speeding up the rest of the guest loop.
    polls=8
    [ "$screen_asleep" != 1 ] || polls=4
    while [ "$polls" -gt 0 ]; do
      if [ -f "$share/lumen-clipboard" ]; then receive_clipboard; fi
      /bin/sleep 0.25
      polls=$((polls - 1))
    done
  elif [ "$screen_asleep" = 1 ]; then /bin/sleep 1; else /bin/sleep 2; fi
done
