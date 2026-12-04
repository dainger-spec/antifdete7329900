#!/bin/sh
set -eu
cd -P "$(dirname "$0")"
exec /usr/bin/sudo /bin/sh "$PWD/update.sh"
