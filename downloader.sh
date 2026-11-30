#!/usr/bin/env bash
# Boot-time chunked downloader: downloads a small fixed number of files per
# boot/login, silently, with a live log and automatic resume.
#
# Nothing in this script is allowed to fail the boot: every code path exits 0.
set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="${WORK_DIR:-$SCRIPT_DIR}"
# Optional per-install settings. See config.env.example.
if [[ -f "$WORK_DIR/config.env" ]]; then
  . "$WORK_DIR/config.env"
fi
WORK_DIR="${WORK_DIR:-$SCRIPT_DIR}"

URLS_FILE="${URLS_FILE:-$WORK_DIR/urls.txt}"
LOG_FILE="${LOG_FILE:-$WORK_DIR/IGTA5.txt}"
COOKIE_JAR="${COOKIE_JAR:-$WORK_DIR/cookies.txt}"
UA_FILE="${UA_FILE:-$WORK_DIR/ua.txt}"
HELPER="${HELPER:-$WORK_DIR/browser-cookie-helper.js}"
PROFILE_DIR="${PROFILE_DIR:-$WORK_DIR/.firefox-profile}"
MODE="${MODE:-direct}"                 # direct | challenge
PARTS_PER_BOOT="${PARTS_PER_BOOT:-2}"
BASE_URL="${BASE_URL:-}"
DNS_HOST="${DNS_HOST:-}"
COOKIE_NAME="${COOKIE_NAME:-cf_clearance}"
EXPECTED_MAGIC="${EXPECTED_MAGIC:-}"
SYSTEMD_UNIT="${SYSTEMD_UNIT:-daydrop}"
NODE_BIN="${NODE_BIN:-}"
TEST_BYTES="${TEST_BYTES:-${IGTA5_TEST_BYTES:-}}"

if [[ -z "$NODE_BIN" ]]; then
  for candidate in "$HOME"/.local/share/mise/installs/node/latest/bin/node \
                   /usr/bin/node /usr/local/bin/node; do
    if [[ -x "$candidate" ]]; then NODE_BIN="$candidate"; break; fi
  done
  [[ -z "$NODE_BIN" ]] && NODE_BIN=node
fi

UA=$(cat "$UA_FILE" 2>/dev/null || echo 'Mozilla/5.0 (X11; Linux x86_64; rv:161.0) Gecko/20100101 Firefox/161.0')
# Blank lines and full-line comments are ignored; "#filename" after a URL is data.
TOTAL=$(awk '!/^[[:space:]]*(#|$)/ { n++ } END { print n+0 }' "$URLS_FILE" 2>/dev/null || echo 0)
STARTED=$(date '+%Y-%m-%d %H:%M:%S')
EVENTS=()
last=""
done_count=0
FINISHED=0
INTERRUPTED=0
CURL_PID=""

human() {
  local b=${1:-0}
  if (( b >= 1073741824 )); then awk -v b="$b" 'BEGIN { printf "%.2f GiB", b/1073741824 }'
  elif (( b >= 1048576 )); then awk -v b="$b" 'BEGIN { printf "%.1f MiB", b/1048576 }'
  elif (( b >= 1024 )); then awk -v b="$b" 'BEGIN { printf "%.1f KiB", b/1024 }'
  else printf '%s B' "$b"; fi
}

render_log() {
  local live=${1:-} loglast=${2:-none} done=${3:-0}
  local pct=0
  (( TOTAL > 0 )) && pct=$(( done * 100 / TOTAL ))
  {
    echo "=== $SYSTEMD_UNIT ==="
    echo "Started: $STARTED"
    for e in "${EVENTS[@]}"; do echo "[$e]"; done
    [[ -n "$live" ]] && echo "[LIVE] $live"
    echo "--- SUMMARY ---"
    echo "Last completed: $loglast"
    echo "Progress: $done / $TOTAL ($pct%)"
    if (( TOTAL > 0 && done >= TOTAL )); then
      echo "Status: finished"
    else
      echo "Status: next boot -> part $(printf '%03d' $(( done + 1 )))"
    fi
  } > "$LOG_FILE.tmp" 2>/dev/null || return 0
  mv -f "$LOG_FILE.tmp" "$LOG_FILE" 2>/dev/null || true
}

add_event() {
  EVENTS+=("$(date '+%H:%M:%S') $1")
  render_log "" "${2:-${last:-none}}" "${3:-$done_count}"
}

notify() {
  local bin
  bin=$(command -v notify-send 2>/dev/null || true)
  [[ -n "$bin" ]] && "$bin" -u normal "$SYSTEMD_UNIT" "$1" >/dev/null 2>&1 || true
}

# Last line of defence: any crash, signal, or error still exits successfully.
on_exit() {
  local rc=$?
  trap - EXIT TERM INT HUP
  [[ -n "$CURL_PID" ]] && kill "$CURL_PID" 2>/dev/null || true
  if (( INTERRUPTED == 1 )); then
    add_event "ERROR: interrupted by signal; boot continues" 2>/dev/null || true
  elif (( rc != 0 || FINISHED != 1 )); then
    add_event "ERROR: stopped (code $rc); boot continues" 2>/dev/null || true
  fi
  exit 0
}
trap on_exit EXIT
trap 'INTERRUPTED=1; exit 0' TERM INT HUP

url_host() {
  printf '%s' "$1" | sed -E 's#^[a-zA-Z][a-zA-Z0-9+.-]*://([^/:]+).*#\1#'
}

wait_for_network() {
  local host=$1 i
  [[ -z "$host" ]] && return 0
  for i in $(seq 1 60); do
    if /usr/bin/getent hosts "$host" >/dev/null 2>&1; then return 0; fi
    /usr/bin/sleep 5
  done
  return 1
}

refresh_cookie() {
  [[ "$MODE" == "direct" ]] && return 0
  local url=$1 host pattern
  host=$(url_host "$url")
  pattern="%${host#www.}%"
  PROFILE_DIR="$PROFILE_DIR" COOKIE_JAR="$COOKIE_JAR" UA_FILE="$UA_FILE" \
    COOKIE_NAME="$COOKIE_NAME" COOKIE_HOST_PATTERN="$pattern" \
    "$NODE_BIN" "$HELPER" "$url" >> "$WORK_DIR/helper.log" 2>&1 || return 1
  UA=$(cat "$UA_FILE" 2>/dev/null || echo "$UA")
  return 0
}

# In direct mode the URL is already the file. In challenge mode we solve the
# HTMX-style "go" step and follow the Hx-Redirect header to the real file.
resolve_url() {
  local url=$1 page hx post hdr code dl base
  if [[ "$MODE" == "direct" ]]; then
    printf '%s' "${url%%#*}"
    return 0
  fi

  base=$BASE_URL
  [[ -z "$base" ]] && base=$(printf '%s' "$url" | sed -E 's#^(https?://[^/]+).*#\1#')

  page=$(curl -sS -L --compressed --http1.1 --connect-timeout 15 --max-time 60 \
    --retry 3 --retry-delay 3 --retry-all-errors -b "$COOKIE_JAR" -A "$UA" \
    -H 'Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8' \
    -H 'Accept-Language: en-US,en;q=0.9' \
    -H 'Sec-Fetch-Dest: document' -H 'Sec-Fetch-Mode: navigate' \
    -H 'Sec-Fetch-Site: none' -H 'Sec-Fetch-User: ?1' \
    -H 'Upgrade-Insecure-Requests: 1' "$url") || return 1

  hx=$(printf '%s' "$page" | grep -o 'hx-post="/f/[^"]*/go"' | head -1)
  [[ -n "$hx" ]] || return 2
  post=${hx#hx-post=\"}; post=${post%\"}

  hdr="$WORK_DIR/.go.headers"
  code=$(curl -sS --compressed --http1.1 --connect-timeout 15 --max-time 60 \
    --retry 3 --retry-delay 3 --retry-all-errors -X POST -b "$COOKIE_JAR" -A "$UA" \
    -H 'Accept: */*' -H 'Accept-Language: en-US,en;q=0.9' \
    -H 'HX-Request: true' -H "Referer: ${url%%#*}" \
    -D "$hdr" -o /dev/null -w '%{http_code}' "$base$post") || return 3
  [[ "$code" == "200" ]] || return 3

  dl=$(grep -i '^Hx-Redirect:' "$hdr" | tail -1 | sed 's/^[^:]*: //' | tr -d '\r')
  [[ "$dl" == http* ]] || return 4
  printf '%s' "$dl"
}

download_one() {
  local name=$1 dl=$2 tmp="$WORK_DIR/$name.part"
  local -a args=(-sS -L --http1.1 -b "$COOKIE_JAR" -A "$UA"
                 -H "Referer: ${dl%%/dl/*}/"
                 --retry 5 --retry-delay 3 --speed-limit 1024 --speed-time 60
                 -o "$tmp")
  if [[ -n "$TEST_BYTES" ]]; then
    args+=(-r "0-$((TEST_BYTES - 1))")
  else
    args+=(-C -)
  fi

  curl "${args[@]}" "$dl" &
  CURL_PID=$!
  while kill -0 "$CURL_PID" 2>/dev/null; do
    local sz
    sz=$(stat -c %s "$tmp" 2>/dev/null || echo 0)
    render_log "Downloading $name - $(human "$sz")" "$last" "$done_count"
    /usr/bin/sleep 2
  done
  wait "$CURL_PID"
  local rc=$?
  CURL_PID=""
  return "$rc"
}

main() {
  if [[ ! -f "$URLS_FILE" || "$TOTAL" -lt 1 ]]; then
    add_event "ERROR: $URLS_FILE is missing or empty; boot continues"
    notify "No URLs configured"
    return 0
  fi

  last=$(awk -F': ' '/^Last completed: / { print $2; exit }' "$LOG_FILE" 2>/dev/null || true)
  [[ "$last" == "none" ]] && last=""
  done_count=0
  if [[ -n "$last" ]]; then
    done_count=$(awk -v want="#$last" '
      /^[[:space:]]*(#|$)/ { next }
      { n++; if (substr($0, length($0) - length(want) + 1) == want) { print n; exit } }
    ' "$URLS_FILE" 2>/dev/null || true)
    [[ -z "$done_count" ]] && done_count=0
  fi
  add_event "Boot started, resuming after $done_count/$TOTAL files"

  local first_url line url name dl rc tmp attempt
  first_url=$(awk '!/^[[:space:]]*(#|$)/ { print; exit }' "$URLS_FILE" 2>/dev/null)
  [[ -z "$DNS_HOST" ]] && DNS_HOST=$(url_host "$first_url")
  if ! wait_for_network "$DNS_HOST"; then
    add_event "ERROR: network/DNS not ready after 5 minutes"
    notify "Network not ready - skipped"
    return 0
  fi

  if [[ "$MODE" != "direct" ]] && ! refresh_cookie "$first_url"; then
    add_event "ERROR: browser could not refresh the cookie jar"
    notify "Cookie refresh failed - see $WORK_DIR/helper.log"
    return 0
  fi

  for ((round = 1; round <= PARTS_PER_BOOT; round++)); do
    (( done_count >= TOTAL )) && break
    line=$((done_count + 1))
    url=$(awk -v want="$line" '
      /^[[:space:]]*(#|$)/ { next }
      { n++; if (n == want) { print; exit } }
    ' "$URLS_FILE" 2>/dev/null)
    [[ -z "$url" ]] && break
    name=${url##*#}
    [[ -z "$name" ]] && name=$(basename "${url%%#*}")

    add_event "START $name"
    dl=""
    for attempt in 1 2 3; do
      dl=$(resolve_url "$url"); rc=$?
      (( rc == 0 )) && break
      if (( attempt < 3 )) && [[ "$MODE" != "direct" ]]; then
        add_event "Retry $attempt/3 for $name (code $rc)"
        refresh_cookie "$url" || true
        /usr/bin/sleep 5
      elif (( attempt < 3 )); then
        add_event "Retry $attempt/3 for $name (code $rc)"
        /usr/bin/sleep 5
      fi
    done
    if (( rc != 0 )); then
      add_event "ERROR: could not resolve $name (code $rc)"
      notify "Could not resolve $name"
      return 0
    fi

    if ! download_one "$name" "$dl"; then
      add_event "ERROR: download interrupted for $name (resume file kept)"
      notify "Download interrupted for $name"
      return 0
    fi

    tmp="$WORK_DIR/$name.part"
    if [[ ! -s "$tmp" ]]; then
      add_event "ERROR: $name came back empty"
      notify "Empty file for $name"
      return 0
    fi
    if [[ -n "$EXPECTED_MAGIC" && "$(head -c "${#EXPECTED_MAGIC}" "$tmp")" != "$EXPECTED_MAGIC" ]]; then
      add_event "ERROR: $name failed the signature check"
      notify "Bad file for $name"
      return 0
    fi

    mv -f "$tmp" "$WORK_DIR/$name"
    done_count=$line
    last=$name
    add_event "DONE $name ($(human "$(stat -c %s "$WORK_DIR/$name")"))"
    notify "Finished $name"
  done

  if (( done_count >= TOTAL )); then
    add_event "ALL FILES COMPLETE - disabling autostart"
    notify "All $TOTAL files finished. Autostart disabled."
    systemctl --user disable "$SYSTEMD_UNIT.timer" "$SYSTEMD_UNIT.service" >/dev/null 2>&1 || true
  else
    add_event "Finished this boot's chunk. Next boot continues automatically."
  fi
  return 0
}

main || true
FINISHED=1
exit 0
