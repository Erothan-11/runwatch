#!/usr/bin/env bash
# Copyright (c) 2026 Fran Rudes (@Erothan-11)
# SPDX-License-Identifier: GPL-3.0-or-later

# =============================================================================
# runwatch.sh — Wrapper for cron and systemd jobs
# Prevents overlapping runs, enforces a timeout, keeps per-run logs and sends
# an alert when a job starts failing or recovers.
#
# Usage: runwatch.sh [OPTIONS] -- COMMAND [ARGS...]
# =============================================================================

set -euo pipefail

readonly VERSION="1.0.0"
readonly PROG="${0##*/}"

# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------
if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
    DEFAULT_LOG_DIR="/var/log/runwatch"
    DEFAULT_STATE_DIR="/var/lib/runwatch"
else
    DEFAULT_LOG_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/runwatch/logs"
    DEFAULT_STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/runwatch/state"
fi

JOB_NAME=""
LOCK_NAME=""
LOCK_WAIT=""
TIMEOUT=""
KILL_AFTER="30s"
LOG_DIR="${RUNWATCH_LOG_DIR:-$DEFAULT_LOG_DIR}"
STATE_DIR="${RUNWATCH_STATE_DIR:-$DEFAULT_STATE_DIR}"
KEEP_LOGS=30
TAIL_LINES=20
NTFY_URL="${RUNWATCH_NTFY:-}"
NTFY_TOKEN="${NTFY_TOKEN:-}"
WEBHOOK_URL="${RUNWATCH_WEBHOOK:-}"
MAIL_TO="${RUNWATCH_MAIL:-}"
PING_URL=""
REPEAT_ALERTS=0
TEE=0
HOST="$(hostname 2>/dev/null || uname -n)"

readonly EXIT_LOCKED=75
readonly EXIT_USAGE=64

# ---------------------------------------------------------------------------
# Usage
# ---------------------------------------------------------------------------
usage() {
    cat <<'USAGE'
Usage: runwatch.sh [OPTIONS] -- COMMAND [ARGS...]

Job control:
  -n, --name NAME       Job name used for logs, state and alerts
                        (default: basename of COMMAND)
  -l, --lock NAME       Take an exclusive lock; skip the run if it is held
  -w, --wait SECONDS    With --lock, wait up to SECONDS for the lock instead
                        of skipping
  -t, --timeout DUR     Kill the command after DUR (timeout(1) syntax: 90,
                        30m, 2h). SIGTERM first, SIGKILL 30s later
      --tee             Also copy command output to stdout

Logging and state:
      --log-dir DIR     Per-run log directory (default: /var/log/runwatch as
                        root, ~/.local/state/runwatch/logs otherwise)
      --keep N          Keep the last N run logs per job (default: 30)
      --state-dir DIR   Lock and state file directory (default:
                        /var/lib/runwatch or ~/.local/state/runwatch/state)

Alerts (sent on failure and on recovery):
      --ntfy URL        ntfy topic URL, e.g. https://ntfy.sh/my-alerts
                        (a bare topic name is sent to https://ntfy.sh)
      --webhook URL     POST a JSON document to URL
      --mail ADDR       Send mail with mail(1) or sendmail(8)
      --tail N          Output lines included in alerts (default: 20)
      --repeat-alerts   Alert on every failed run, not only the first one
      --ping-url URL    Dead man's switch: GET URL on success, URL/fail on
                        failure (healthchecks.io compatible)

Other:
  -h, --help            Show this help and exit
  -V, --version         Show version and exit

Environment:
  NTFY_TOKEN            Bearer token for protected ntfy topics
  RUNWATCH_NTFY, RUNWATCH_WEBHOOK, RUNWATCH_MAIL, RUNWATCH_LOG_DIR,
  RUNWATCH_STATE_DIR    Defaults for the matching options

Exit status is the exit status of COMMAND. runwatch itself returns 64 on a
usage error, 75 when --wait expires before the lock is free, and 0 when a run
is skipped because the lock is held.
USAGE
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log()  { printf '%s %s: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$PROG" "$*" >&2; }
die()  { log "error: $*"; exit "$EXIT_USAGE"; }

need_arg() {
    [[ $# -ge 2 && -n $2 ]] || die "option $1 requires an argument"
}

is_uint() { [[ $1 =~ ^[0-9]+$ ]]; }

fmt_duration() {
    local s=$1
    if (( s >= 3600 )); then
        printf '%dh %02dm %02ds' $((s / 3600)) $((s % 3600 / 60)) $((s % 60))
    elif (( s >= 60 )); then
        printf '%dm %02ds' $((s / 60)) $((s % 60))
    else
        printf '%ds' "$s"
    fi
}

fmt_epoch() {
    date -d "@$1" '+%Y-%m-%d %H:%M:%S %z' 2>/dev/null || printf '%s' "$1"
}

# Escape a string for use inside a JSON string literal.
json_escape() {
    local s
    s=$(printf '%s' "$1" | LC_ALL=C tr -d '\000-\010\013\014\016-\037')
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\t'/\\t}
    s=${s//$'\r'/\\r}
    s=${s//$'\n'/\\n}
    printf '%s' "$s"
}

# Quote the wrapped command for display.
command_string() {
    local out="" arg q="'"
    for arg in "$@"; do
        if [[ $arg =~ ^[A-Za-z0-9_./=:@%+,-]+$ ]]; then
            out+="$arg "
        else
            out+="'${arg//$q/$q\\$q$q}' "
        fi
    done
    printf '%s' "${out% }"
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
parse_args() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            -n|--name)        need_arg "$@"; JOB_NAME=$2; shift 2 ;;
            -l|--lock)        need_arg "$@"; LOCK_NAME=$2; shift 2 ;;
            -w|--wait)        need_arg "$@"; LOCK_WAIT=$2; shift 2 ;;
            -t|--timeout)     need_arg "$@"; TIMEOUT=$2; shift 2 ;;
            --tee)            TEE=1; shift ;;
            --log-dir)        need_arg "$@"; LOG_DIR=$2; shift 2 ;;
            --keep)           need_arg "$@"; KEEP_LOGS=$2; shift 2 ;;
            --state-dir)      need_arg "$@"; STATE_DIR=$2; shift 2 ;;
            --ntfy)           need_arg "$@"; NTFY_URL=$2; shift 2 ;;
            --webhook)        need_arg "$@"; WEBHOOK_URL=$2; shift 2 ;;
            --mail)           need_arg "$@"; MAIL_TO=$2; shift 2 ;;
            --tail)           need_arg "$@"; TAIL_LINES=$2; shift 2 ;;
            --repeat-alerts)  REPEAT_ALERTS=1; shift ;;
            --ping-url)       need_arg "$@"; PING_URL=${2%/}; shift 2 ;;
            -h|--help)        usage; exit 0 ;;
            -V|--version)     printf '%s %s\n' "$PROG" "$VERSION"; exit 0 ;;
            --)               shift; break ;;
            -*)               die "unknown option: $1 (see --help)" ;;
            *)                break ;;
        esac
    done

    [[ $# -gt 0 ]] || die "no command given (use: $PROG [OPTIONS] -- COMMAND)"
    CMD=("$@")

    if ! is_uint "$KEEP_LOGS" || (( KEEP_LOGS < 1 )); then
        die "--keep must be a positive integer"
    fi
    is_uint "$TAIL_LINES" || die "--tail must be a non-negative integer"
    if [[ -n $LOCK_WAIT ]]; then
        is_uint "$LOCK_WAIT" || die "--wait must be a number of seconds"
        [[ -n $LOCK_NAME ]] || die "--wait requires --lock"
    fi
    if [[ -n $TIMEOUT ]]; then
        [[ $TIMEOUT =~ ^[0-9]+(\.[0-9]+)?[smhd]?$ ]] || die "invalid --timeout: $TIMEOUT"
        command -v timeout >/dev/null 2>&1 || die "--timeout needs timeout(1) from coreutils"
    fi
    if [[ -n $NTFY_URL$WEBHOOK_URL$PING_URL ]]; then
        command -v curl >/dev/null 2>&1 || die "--ntfy, --webhook and --ping-url need curl"
    fi
    if [[ -n $NTFY_URL && $NTFY_URL != http://* && $NTFY_URL != https://* ]]; then
        NTFY_URL="https://ntfy.sh/$NTFY_URL"
    fi

    if [[ -z $JOB_NAME ]]; then
        JOB_NAME=${CMD[0]##*/}
    fi
    JOB_NAME=${JOB_NAME//[^A-Za-z0-9._-]/_}
    [[ -n $LOCK_NAME ]] && LOCK_NAME=${LOCK_NAME//[^A-Za-z0-9._-]/_}
    return 0
}

# ---------------------------------------------------------------------------
# Locking
# ---------------------------------------------------------------------------
# Uses flock(1) when present. The lock descriptor is inherited by the wrapped
# command, so the lock is held until the command exits even if runwatch is
# killed. Systems without flock fall back to an atomic mkdir lock.
LOCK_DIR_FALLBACK=""

acquire_lock() {
    local lockfile="$STATE_DIR/$LOCK_NAME.lock"

    if command -v flock >/dev/null 2>&1; then
        exec {LOCK_FD}>>"$lockfile"
        if [[ -n $LOCK_WAIT ]]; then
            flock -w "$LOCK_WAIT" "$LOCK_FD" && return 0
            return 2
        fi
        flock -n "$LOCK_FD" && return 0
        return 1
    fi

    local dir="$lockfile.d" waited=0 pid
    while ! mkdir "$dir" 2>/dev/null; do
        pid=$(cat "$dir/pid" 2>/dev/null || true)
        if [[ -n $pid ]] && ! kill -0 "$pid" 2>/dev/null; then
            log "removing stale lock left by pid $pid"
            rm -rf "$dir"
            continue
        fi
        if [[ -z $LOCK_WAIT ]]; then
            return 1
        fi
        if (( waited >= LOCK_WAIT )); then
            return 2
        fi
        sleep 1
        waited=$((waited + 1))
    done
    printf '%s\n' "$$" > "$dir/pid"
    LOCK_DIR_FALLBACK=$dir
    trap 'rm -rf "$LOCK_DIR_FALLBACK"' EXIT
    return 0
}

# ---------------------------------------------------------------------------
# State file (key=value, never sourced)
# ---------------------------------------------------------------------------
PREV_STATUS="unknown"
PREV_SINCE=""
PREV_FAILURES=0

read_state() {
    local file="$STATE_DIR/$JOB_NAME.state" key value
    [[ -f $file ]] || return 0
    while IFS='=' read -r key value; do
        case $key in
            status)   PREV_STATUS=$value ;;
            since)    PREV_SINCE=$value ;;
            failures) is_uint "$value" && PREV_FAILURES=$value ;;
        esac
    done < "$file"
    return 0
}

write_state() {
    local status=$1 since=$2 failures=$3 rc=$4 file="$STATE_DIR/$JOB_NAME.state"
    local tmp="$file.tmp.$$"
    {
        printf 'status=%s\n' "$status"
        printf 'since=%s\n' "$since"
        printf 'failures=%s\n' "$failures"
        printf 'last_exit=%s\n' "$rc"
        printf 'last_run=%s\n' "$START"
        printf 'last_log=%s\n' "$LOG_FILE"
    } > "$tmp"
    mv -f "$tmp" "$file"
}

# ---------------------------------------------------------------------------
# Log rotation
# ---------------------------------------------------------------------------
rotate_logs() {
    local dir=$1 count i
    local -a logs=()
    shopt -s nullglob
    logs=("$dir"/*.log)
    shopt -u nullglob
    count=${#logs[@]}
    (( count > KEEP_LOGS )) || return 0
    # Glob results are sorted, and log names start with a timestamp.
    for (( i = 0; i < count - KEEP_LOGS; i++ )); do
        rm -f -- "${logs[i]}"
    done
}

# ---------------------------------------------------------------------------
# Notifications
# ---------------------------------------------------------------------------
send_ntfy() {
    local title=$1 body=$2 priority=$3 tags=$4
    local -a args=(-fsS -m 15 --retry 2 -o /dev/null
                   -H "Title: $title" -H "Priority: $priority" -H "Tags: $tags")
    [[ -n $NTFY_TOKEN ]] && args+=(-H "Authorization: Bearer $NTFY_TOKEN")
    printf '%s\n' "$body" | curl "${args[@]}" --data-binary @- "$NTFY_URL" \
        || log "warning: ntfy notification to $NTFY_URL failed"
}

send_webhook() {
    local event=$1 rc=$2 tail_text=$3 json
    json=$(printf '{"job":"%s","host":"%s","event":"%s","exit_code":%d,"started":"%s","duration_seconds":%d,"command":"%s","log_file":"%s","output_tail":"%s"}' \
        "$(json_escape "$JOB_NAME")" "$(json_escape "$HOST")" "$event" "$rc" \
        "$(fmt_epoch "$START")" "$DURATION" "$(json_escape "$CMD_STR")" \
        "$(json_escape "$LOG_FILE")" "$(json_escape "$tail_text")")
    printf '%s' "$json" | curl -fsS -m 15 --retry 2 -o /dev/null \
        -H 'Content-Type: application/json' --data-binary @- "$WEBHOOK_URL" \
        || log "warning: webhook POST to $WEBHOOK_URL failed"
}

send_mail() {
    local subject=$1 body=$2 sendmail_bin=""
    if command -v mail >/dev/null 2>&1; then
        printf '%s\n' "$body" | mail -s "$subject" "$MAIL_TO" \
            || log "warning: mail to $MAIL_TO failed"
        return 0
    fi
    for sendmail_bin in "$(command -v sendmail 2>/dev/null || true)" /usr/sbin/sendmail /usr/lib/sendmail; do
        [[ -n $sendmail_bin && -x $sendmail_bin ]] && break
        sendmail_bin=""
    done
    if [[ -z $sendmail_bin ]]; then
        log "warning: --mail given but neither mail nor sendmail is installed"
        return 0
    fi
    printf 'To: %s\nSubject: %s\nContent-Type: text/plain; charset=UTF-8\n\n%s\n' \
        "$MAIL_TO" "$subject" "$body" | "$sendmail_bin" -t \
        || log "warning: sendmail to $MAIL_TO failed"
}

notify() {
    local event=$1 rc=$2 title body tail_text="" priority tags
    if (( TAIL_LINES > 0 )); then
        tail_text=$(grep -v '^# runwatch:' "$LOG_FILE" 2>/dev/null | tail -n "$TAIL_LINES" || true)
    fi

    if [[ $event == failure ]]; then
        if (( rc == 124 )) && [[ -n $TIMEOUT ]]; then
            title="$JOB_NAME timed out on $HOST after $TIMEOUT"
        else
            title="$JOB_NAME failed on $HOST (exit $rc)"
        fi
        priority=high
        tags=warning
    else
        title="$JOB_NAME recovered on $HOST"
        priority=default
        tags=white_check_mark
    fi

    body="Job:      $JOB_NAME
Host:     $HOST
Command:  $CMD_STR
Started:  $(fmt_epoch "$START")
Duration: $(fmt_duration "$DURATION")
Exit:     $rc
Log:      $LOG_FILE"
    if [[ $event == recovery && -n $PREV_SINCE ]] && is_uint "$PREV_SINCE"; then
        body+="
Failing since $(fmt_epoch "$PREV_SINCE") (down for $(fmt_duration $((END - PREV_SINCE))), failed runs: $PREV_FAILURES)"
    fi
    if [[ -n $tail_text ]]; then
        body+="

Last $TAIL_LINES lines of output:
$tail_text"
    fi

    log "sending $event alert: $title"
    [[ -n $NTFY_URL ]]    && send_ntfy "$title" "$body" "$priority" "$tags"
    [[ -n $WEBHOOK_URL ]] && send_webhook "$event" "$rc" "$tail_text"
    [[ -n $MAIL_TO ]]     && send_mail "[runwatch] $title" "$body"
    return 0
}

ping_check() {
    local rc=$1 url=$PING_URL
    [[ -n $PING_URL ]] || return 0
    (( rc != 0 )) && url="$PING_URL/fail"
    curl -fsS -m 10 --retry 3 -o /dev/null "$url" \
        || log "warning: ping to $url failed"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    parse_args "$@"

    mkdir -p -- "$STATE_DIR" "$LOG_DIR/$JOB_NAME" \
        || die "cannot create $STATE_DIR or $LOG_DIR/$JOB_NAME"

    if [[ -n $LOCK_NAME ]]; then
        local lrc=0
        acquire_lock || lrc=$?
        if (( lrc == 1 )); then
            log "lock '$LOCK_NAME' is held by another run, skipping $JOB_NAME"
            exit 0
        elif (( lrc == 2 )); then
            log "gave up waiting ${LOCK_WAIT}s for lock '$LOCK_NAME', $JOB_NAME not run"
            exit "$EXIT_LOCKED"
        fi
    fi

    CMD_STR=$(command_string "${CMD[@]}")
    START=$(date +%s)
    LOG_FILE="$LOG_DIR/$JOB_NAME/$(date -d "@$START" '+%Y%m%d-%H%M%S').$$.log"

    local -a run=("${CMD[@]}")
    if [[ -n $TIMEOUT ]]; then
        run=(timeout -k "$KILL_AFTER" "$TIMEOUT" "${CMD[@]}")
    fi

    {
        printf '# runwatch: job=%s host=%s pid=%s\n' "$JOB_NAME" "$HOST" "$$"
        printf '# runwatch: command=%s\n' "$CMD_STR"
        printf '# runwatch: started=%s\n' "$(fmt_epoch "$START")"
    } > "$LOG_FILE"

    local rc=0
    set +e
    if (( TEE )); then
        "${run[@]}" 2>&1 < /dev/null | tee -a "$LOG_FILE"
        rc=${PIPESTATUS[0]}
    else
        "${run[@]}" >> "$LOG_FILE" 2>&1 < /dev/null
        rc=$?
    fi
    set -e

    END=$(date +%s)
    DURATION=$((END - START))
    {
        if (( rc == 124 )) && [[ -n $TIMEOUT ]]; then
            printf '# runwatch: killed after timeout of %s\n' "$TIMEOUT"
        fi
        printf '# runwatch: finished=%s duration=%ss exit=%s\n' \
            "$(fmt_epoch "$END")" "$DURATION" "$rc"
    } >> "$LOG_FILE"

    rotate_logs "$LOG_DIR/$JOB_NAME"
    read_state

    if (( rc == 0 )); then
        if [[ $PREV_STATUS == fail ]]; then
            notify recovery "$rc"
        fi
        write_state ok "$START" 0 "$rc"
    else
        local since=$START failures=1
        if [[ $PREV_STATUS == fail ]]; then
            since=${PREV_SINCE:-$START}
            failures=$((PREV_FAILURES + 1))
        fi
        if [[ $PREV_STATUS != fail ]] || (( REPEAT_ALERTS )); then
            notify failure "$rc"
        fi
        write_state fail "$since" "$failures" "$rc"
        log "$JOB_NAME exited with status $rc after $(fmt_duration "$DURATION"), log: $LOG_FILE"
    fi

    ping_check "$rc"
    exit "$rc"
}

main "$@"
