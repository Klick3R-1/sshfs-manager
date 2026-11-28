#!/usr/bin/env bash
set -euo pipefail

# Usage: sshfs-watchdog.sh /path/to/mount.conf
CONF="${1:-}"
if [[ -z "$CONF" || ! -f "$CONF" ]]; then
  echo "Usage: $0 /path/to/mount.conf" >&2
  exit 2
fi

# shellcheck disable=SC1090
source "$CONF"

: "${NAME:?missing NAME}"
: "${REMOTE:?missing REMOTE (e.g. host:/path)}"
REVERSE="${REVERSE:-0}"
LOCAL_PATH="${LOCAL_PATH:-}"
SFTP_SERVER="${SFTP_SERVER:-}"
case "${REVERSE,,}" in
  1|true|yes|on) : "${LOCAL_PATH:?missing LOCAL_PATH (local directory to export)}" ;;
  *)             : "${MOUNTPOINT:?missing MOUNTPOINT}" ;;
esac
MOUNTPOINT="${MOUNTPOINT:-}"
SSH_PORT="${SSH_PORT:-}"
IDENTITY_FILE="${IDENTITY_FILE:-}"
# shellcheck disable=SC2088  # matching a literal ~/ prefix
if [[ "$IDENTITY_FILE" == "~/"* ]]; then
  IDENTITY_FILE="${HOME}/${IDENTITY_FILE#\~/}"
fi
if [[ -n "$IDENTITY_FILE" && ! -r "$IDENTITY_FILE" ]]; then
  echo "IDENTITY_FILE '$IDENTITY_FILE' is not readable" >&2
  exit 2
fi
if [[ -n "$SSH_PORT" && ! "$SSH_PORT" =~ ^[0-9]+$ ]]; then
  echo "invalid SSH_PORT '$SSH_PORT'" >&2
  exit 2
fi
RETRY_SECS="${RETRY_SECS:-120}"
CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-10}"
SSHFS_OPTS="${SSHFS_OPTS:-reconnect,ServerAliveInterval=15,ServerAliveCountMax=3,cache=no}"
HEALTHCHECK_ENABLED="${HEALTHCHECK_ENABLED:-0}"
HEALTHCHECK_MODE="${HEALTHCHECK_MODE:-ping}"
HEALTHCHECK_PORT="${HEALTHCHECK_PORT:-22}"
HEALTHCHECK_FAILS="${HEALTHCHECK_FAILS:-3}"
PING_TIMEOUT="${PING_TIMEOUT:-2}"
NOTIFICATIONS_ENABLED="${NOTIFICATIONS_ENABLED:-0}"
SETTINGS_CONF="${HOME}/.config/sshfs-mounts/settings.conf"
# Save per-mount notification setting before settings.conf can override it
MOUNT_NOTIFICATIONS_ENABLED="$NOTIFICATIONS_ENABLED"
if [[ -f "$SETTINGS_CONF" ]]; then
  # shellcheck disable=SC1090
  source "$SETTINGS_CONF"
fi
GLOBAL_NOTIFICATIONS_ENABLED="${NOTIFICATIONS_ENABLED:-0}"
LOCAL_LINK_DIR="${LOCAL_LINK_DIR:-${HOME}/Mounts}"
LOCAL_LINK_PATH="${LOCAL_LINK_DIR}/${NAME}"

log() { echo "[$NAME] $*"; }

notify() {
  if truthy "$GLOBAL_NOTIFICATIONS_ENABLED" && truthy "$MOUNT_NOTIFICATIONS_ENABLED"; then
    notify-send --app-name="sshfs-mountctl" "SSHFS: $NAME" "$1" 2>/dev/null || true
  fi
}

parse_remote_host() {
  local remote="$1"
  local host="${remote%%:*}"

  if [[ "$host" == *"@"* ]]; then
    host="${host##*@}"
  fi

  printf '%s\n' "$host"
}

truthy() {
  case "${1,,}" in
    1|true|yes|on) return 0 ;;
    *) return 1 ;;
  esac
}

HEALTHCHECK_HOST="${HEALTHCHECK_HOST:-$(parse_remote_host "$REMOTE")}"
PING_AVAILABLE=1
NC_AVAILABLE=1
HEALTHCHECK_MISSING_CMD_LOGGED=0

if ! command -v ping >/dev/null 2>&1; then
  PING_AVAILABLE=0
fi
if ! command -v nc >/dev/null 2>&1; then
  NC_AVAILABLE=0
fi

healthcheck_enabled() {
  if ! truthy "$HEALTHCHECK_ENABLED" || [[ -z "$HEALTHCHECK_HOST" ]]; then
    return 1
  fi
  if [[ "$HEALTHCHECK_MODE" == "tcp" ]]; then
    (( NC_AVAILABLE == 1 ))
  else
    (( PING_AVAILABLE == 1 ))
  fi
}

host_reachable() {
  if [[ "$HEALTHCHECK_MODE" == "tcp" ]]; then
    nc -z -w "$PING_TIMEOUT" "$HEALTHCHECK_HOST" "$HEALTHCHECK_PORT" >/dev/null 2>&1
  else
    ping -c 1 -W "$PING_TIMEOUT" "$HEALTHCHECK_HOST" >/dev/null 2>&1
  fi
}

lazy_unmount() {
  /usr/bin/fusermount3 -uz "$MOUNTPOINT" >/dev/null 2>&1 || true
}

ensure_local_link() {
  mkdir -p "$LOCAL_LINK_DIR"
  ln -sfn "$MOUNTPOINT" "$LOCAL_LINK_PATH"
}

remove_local_link() {
  local target=""

  [[ -L "$LOCAL_LINK_PATH" ]] || return 0

  target="$(readlink "$LOCAL_LINK_PATH" 2>/dev/null || true)"
  if [[ -n "$target" && "$target" != "$MOUNTPOINT" ]]; then
    return 0
  fi

  rm -f "$LOCAL_LINK_PATH"
}

# ── Reverse mount ────────────────────────────────────────────────────────────────
# Exports LOCAL_PATH to the remote host and mounts it there at the path given in
# REMOTE (host:/remote/mountpoint). The local sftp-server is piped over a single
# outbound ssh connection into `sshfs -o passive` running on the remote, so the
# remote never needs network access or SSH credentials back to this machine.

find_sftp_server() {
  local c
  for c in /usr/lib/openssh/sftp-server /usr/lib/ssh/sftp-server \
           /usr/libexec/openssh/sftp-server /usr/libexec/sftp-server \
           /usr/lib/sftp-server; do
    if [[ -x "$c" ]]; then
      printf '%s\n' "$c"
      return 0
    fi
  done
  return 1
}

# Quote a path for the remote shell, keeping a leading ~ expandable.
# shellcheck disable=SC2088  # the ~ is meant to be expanded remotely
remote_path_quote() {
  local p="$1"
  if [[ "$p" == "~" ]]; then
    printf '~'
  elif [[ "$p" == "~/"* ]]; then
    printf '~/%q' "${p#\~/}"
  else
    printf '%q' "$p"
  fi
}

REVERSE_SESSION_PID=""
SESSION_RC=0
IDLE_FD=""
# bash >= 5.1: `wait -n -p` wakes up as soon as the session or a timer exits
HAVE_WAIT_P=0
if (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1) )); then
  HAVE_WAIT_P=1
fi

# Block until the reverse session exits or $1 seconds pass (0 = no timeout),
# without polling. Returns 0 when the session has ended (status in SESSION_RC),
# non-zero on timeout or when interrupted by a signal.
wait_session() {
  local secs="$1" timer="" done_pid="" st=0 i=0

  if (( HAVE_WAIT_P )); then
    if (( secs > 0 )); then
      sleep "$secs" &
      timer=$!
    fi
    wait -n -p done_pid "$REVERSE_SESSION_PID" ${timer:+"$timer"} || st=$?
    if [[ -n "$timer" ]]; then
      kill "$timer" 2>/dev/null || true
      wait "$timer" 2>/dev/null || true
    fi
    if [[ "$done_pid" == "$REVERSE_SESSION_PID" ]]; then
      SESSION_RC=$st
      return 0
    fi
    return 1
  fi

  # Older bash: check once a second, sleeping with a builtin (no fork)
  while kill -0 "$REVERSE_SESSION_PID" 2>/dev/null; do
    if (( secs > 0 && i >= secs )); then
      return 1
    fi
    read -r -t 1 -u "$IDLE_FD" _ || true
    ((i += 1))
  done
  SESSION_RC=0
  wait "$REVERSE_SESSION_PID" 2>/dev/null || SESSION_RC=$?
  return 0
}

reverse_cleanup() {
  if [[ -n "$REVERSE_SESSION_PID" ]]; then
    kill "$REVERSE_SESSION_PID" 2>/dev/null || true
  fi
  # shellcheck disable=SC2046
  kill $(jobs -p) 2>/dev/null || true
  rm -f "$STATE_FILE" "$FIFO"
}

run_reverse() {
  local rhost rpath q_rpath q_lpath remote_opts remote_cmd o
  local -a ssh_args parts

  if [[ "$REMOTE" != *:* ]]; then
    log "REMOTE must be host:/remote/mountpoint for reverse mounts (got '$REMOTE')"
    exit 2
  fi
  rhost="${REMOTE%%:*}"
  rpath="${REMOTE#*:}"
  if [[ -z "$rhost" || -z "$rpath" ]]; then
    log "REMOTE must be host:/remote/mountpoint for reverse mounts (got '$REMOTE')"
    exit 2
  fi
  if [[ ! -d "$LOCAL_PATH" ]]; then
    log "LOCAL_PATH '$LOCAL_PATH' is not a directory"
    exit 2
  fi
  if [[ -z "$SFTP_SERVER" ]] && ! SFTP_SERVER="$(find_sftp_server)"; then
    log "sftp-server not found; install openssh-server/openssh-sftp-server or set SFTP_SERVER"
    exit 2
  fi

  # Split SSHFS_OPTS: capitalised keys are ssh options for the outer connection,
  # port= becomes ssh -p, connection-related sshfs options are meaningless in
  # passive mode, and everything else is passed to the remote sshfs.
  ssh_args=(-T -x -a -o BatchMode=yes -o "ConnectTimeout=${CONNECT_TIMEOUT}")
  if [[ -n "$SSH_PORT" ]]; then
    ssh_args+=(-p "$SSH_PORT")
  fi
  if [[ -n "$IDENTITY_FILE" ]]; then
    ssh_args+=(-i "$IDENTITY_FILE" -o IdentitiesOnly=yes)
  fi
  remote_opts="passive,idmap=user"
  IFS=',' read -ra parts <<< "$SSHFS_OPTS"
  for o in "${parts[@]}"; do
    case "$o" in
      ""|passive|reconnect|reconnect=*|ssh_command=*|ssh_protocol=*|sftp_server=*|directport=*) ;;
      port=*) ssh_args+=(-p "${o#port=}") ;;
      [A-Z]*) ssh_args+=(-o "$o") ;;
      *)      remote_opts+=",$o" ;;
    esac
  done

  q_rpath="$(remote_path_quote "$rpath")"
  q_lpath="$(printf '%q' ":$LOCAL_PATH")"
  remote_cmd="fusermount3 -uz $q_rpath >/dev/null 2>&1 || fusermount -uz $q_rpath >/dev/null 2>&1; "
  remote_cmd+="mkdir -p $q_rpath && exec sshfs -f -o $(printf '%q' "$remote_opts") $q_lpath $q_rpath"

  STATE_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/sshfs-mountctl"
  STATE_FILE="$STATE_DIR/${NAME}.mounted"
  FIFO="$STATE_DIR/${NAME}.fifo"
  mkdir -p "$STATE_DIR"
  rm -f "$STATE_FILE"
  trap reverse_cleanup EXIT
  trap 'exit 0' TERM INT HUP
  if (( ! HAVE_WAIT_P )); then
    # A pipe nobody writes to: `read -t` on it is a fork-free sleep
    exec {IDLE_FD}<> <(:)
  fi

  local consecutive_failures=0 mounted check_delay secs rc

  while true; do
    if healthcheck_enabled && ! host_reachable; then
      if (( consecutive_failures < HEALTHCHECK_FAILS )); then
        ((consecutive_failures += 1))
      fi
      log "host ${HEALTHCHECK_HOST} unreachable; skipping mount attempt (${consecutive_failures}/${HEALTHCHECK_FAILS})"
      sleep "$RETRY_SECS"
      continue
    fi
    consecutive_failures=0

    log "reverse-mounting $LOCAL_PATH -> $REMOTE"
    rm -f "$FIFO"
    mkfifo -m 600 "$FIFO"
    # The fifo closes the loop: ssh stdout -> sftp-server stdin. Remote cmd is pre-quoted.
    # shellcheck disable=SC2094,SC2029
    "$SFTP_SERVER" < "$FIFO" | ssh "${ssh_args[@]}" "$rhost" "$remote_cmd" > "$FIFO" &
    REVERSE_SESSION_PID=$!

    mounted=0
    check_delay=2
    while true; do
      if (( mounted == 1 )) && ! healthcheck_enabled; then
        # Nothing to do until the session ends
        wait_session 0 && break
        continue
      fi
      if (( mounted == 0 )); then
        secs=$check_delay
      else
        secs=$RETRY_SECS
      fi
      if wait_session "$secs"; then
        break
      fi

      if (( mounted == 0 )); then
        # Confirm the remote mount. Back off so a mount that can't be confirmed
        # doesn't open a new ssh connection every few seconds forever.
        # shellcheck disable=SC2029
        if ssh "${ssh_args[@]}" "$rhost" "mountpoint -q $q_rpath" </dev/null >/dev/null 2>&1; then
          mounted=1
          touch "$STATE_FILE"
          log "mounted on $REMOTE"
          notify "Reverse-mounted $LOCAL_PATH → $REMOTE"
        else
          check_delay=$(( check_delay * 2 > RETRY_SECS ? RETRY_SECS : check_delay * 2 ))
        fi
      elif host_reachable; then
        consecutive_failures=0
      else
        ((consecutive_failures += 1))
        log "healthcheck failed (${consecutive_failures}/${HEALTHCHECK_FAILS}) for ${HEALTHCHECK_HOST}"
        if (( consecutive_failures >= HEALTHCHECK_FAILS )); then
          log "host unreachable, dropping reverse mount session"
          kill "$REVERSE_SESSION_PID" 2>/dev/null || true
          consecutive_failures=0
        fi
      fi
    done

    rc=$SESSION_RC
    REVERSE_SESSION_PID=""
    rm -f "$STATE_FILE" "$FIFO"
    log "reverse mount session ended (rc=$rc)"
    if (( mounted == 1 )); then
      notify "Reverse mount disconnected"
    fi

    sleep "$RETRY_SECS"
  done
}

if truthy "$REVERSE"; then
  run_reverse
  exit 0
fi

# ── Forward mount ────────────────────────────────────────────────────────────────

key_opts=()
if [[ -n "$IDENTITY_FILE" ]]; then
  key_opts=(-o "IdentityFile=${IDENTITY_FILE}" -o IdentitiesOnly=yes)
fi

/usr/bin/fusermount3 -uz "$MOUNTPOINT" >/dev/null 2>&1 || true
mkdir -p "$MOUNTPOINT"

consecutive_failures=0

while true; do
  if /usr/bin/mountpoint -q "$MOUNTPOINT"; then
    ensure_local_link

    if healthcheck_enabled; then
      if host_reachable; then
        consecutive_failures=0
      else
        ((consecutive_failures += 1))
        log "healthcheck failed (${consecutive_failures}/${HEALTHCHECK_FAILS}) for ${HEALTHCHECK_HOST}"

        if (( consecutive_failures >= HEALTHCHECK_FAILS )); then
          log "host unreachable, lazy-unmounting stale mount $MOUNTPOINT"
          lazy_unmount

          if /usr/bin/mountpoint -q "$MOUNTPOINT"; then
            log "lazy unmount did not clear $MOUNTPOINT"
          else
            remove_local_link
            consecutive_failures=0
            notify "Disconnected — host unreachable"
          fi
        fi
      fi
    elif truthy "$HEALTHCHECK_ENABLED" && (( HEALTHCHECK_MISSING_CMD_LOGGED == 0 )); then
      if [[ "$HEALTHCHECK_MODE" == "tcp" ]] && (( NC_AVAILABLE == 0 )); then
        log "healthcheck requested (tcp) but nc is not available; skipping offline checks"
        HEALTHCHECK_MISSING_CMD_LOGGED=1
      elif [[ "$HEALTHCHECK_MODE" != "tcp" ]] && (( PING_AVAILABLE == 0 )); then
        log "healthcheck requested (ping) but ping is not available; skipping offline checks"
        HEALTHCHECK_MISSING_CMD_LOGGED=1
      fi
    fi

    sleep "$RETRY_SECS"
    continue
  fi

  remove_local_link

  if healthcheck_enabled && ! host_reachable; then
    if (( consecutive_failures < HEALTHCHECK_FAILS )); then
      ((consecutive_failures += 1))
    fi
    log "host ${HEALTHCHECK_HOST} unreachable; skipping mount attempt (${consecutive_failures}/${HEALTHCHECK_FAILS})"
    sleep "$RETRY_SECS"
    continue
  fi

  consecutive_failures=0
  log "mounting $REMOTE -> $MOUNTPOINT"
  /usr/bin/sshfs "$REMOTE" "$MOUNTPOINT" \
    ${SSH_PORT:+-p "$SSH_PORT"} \
    "${key_opts[@]}" \
    -o "ConnectTimeout=${CONNECT_TIMEOUT},${SSHFS_OPTS}" \
    -o "idmap=user,uid=$(id -u),gid=$(id -g),umask=022" || true
  if /usr/bin/mountpoint -q "$MOUNTPOINT"; then
    ensure_local_link
    notify "Connected → $REMOTE"
  fi

  sleep "$RETRY_SECS"
done
