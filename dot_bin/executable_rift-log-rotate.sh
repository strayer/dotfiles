#!/usr/bin/env bash
# dot-services runs this every five minutes. Rift owns its plist and log level.
set -euo pipefail
umask 077

case "${1:-rotate}" in
rotate) ;;
-h | --help)
  echo "Usage: $(basename "$0") [rotate]"
  echo "Rotate Rift logs at 20 MiB and keep ten compressed copies per log."
  exit 0
  ;;
*)
  echo "Usage: $(basename "$0") [rotate]" >&2
  exit 2
  ;;
esac

if [[ $EUID -eq 0 || -n "${SUDO_USER:-}" ]]; then
  echo "Run without sudo as the user running Rift." >&2
  exit 1
fi

SIZE_THRESHOLD=$((20 * 1024 * 1024))
MAX_GENERATIONS=10
STATE_DIR="$HOME/.cache/rift-log-rotate"
mkdir -p "$STATE_DIR"
# The kernel releases this lock even when a run is killed.
exec 9>"$STATE_DIR/lock"
lockf -t 0 9

archive_pending() {
  local f="$1" i
  # Keep the snapshot until compression and publication both succeed.
  gzip -c "$f.1" >"$tmp/archive" || return 1
  for ((i = MAX_GENERATIONS - 1; i >= 1; i--)); do
    if [[ -f "$f.$i.gz" ]]; then
      mv -f "$f.$i.gz" "$f.$((i + 1)).gz" || return 1
    fi
  done
  mv -f "$tmp/archive" "$f.1.gz" || return 1
  rm -f "$f.1"
}

rotate_one() (
  local f="$1" size tmp
  [[ -f "$f.1" || -f "$f" ]] || return 0
  [[ ! -L "$f" && ! -L "$f.1" ]] || return 1
  size=0
  if [[ -f "$f" ]]; then
    size=$(stat -f %z "$f") || return 1
  fi
  [[ -f "$f.1" ]] || ((size >= SIZE_THRESHOLD)) || return 0
  tmp=$(mktemp -d "$f.XXXXXXXX") || return 1
  trap 'rm -f "$tmp/archive" "$tmp/copy"; rmdir "$tmp"' EXIT

  if [[ -f "$f.1" ]]; then
    archive_pending "$f" || return 1
  fi
  ((size >= SIZE_THRESHOLD)) || return 0

  # launchd holds the file open. Clone before truncating in place to keep
  # the window for lost writes short. Never publish a partial copy.
  cp -c "$f" "$tmp/copy" 2>/dev/null || cp "$f" "$tmp/copy" || return 1
  mv -f "$tmp/copy" "$f.1" || return 1
  : >"$f" || return 1
  archive_pending "$f" || return 1
  osascript -e "display notification \"Rotated log: ${f##*/}\" with title \"rift log rotate\"" >/dev/null 2>&1 || true
)

result=0
for stream in out err; do
  log="/tmp/rift_${USER:-$(id -un)}.$stream.log"
  if ! rotate_one "$log"; then
    echo "Failed to rotate $log" >&2
    logger -t rift-log-rotate "Failed to rotate $log" || true
    result=1
  fi
done
exit "$result"
