# runwatch

![Bash](https://img.shields.io/badge/Bash-4EAA25?style=flat-square&logo=gnu-bash&logoColor=white)
![Linux](https://img.shields.io/badge/Linux-FCC624?style=flat-square&logo=linux&logoColor=black)
![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue?style=flat-square)

A wrapper for cron and systemd jobs that prevents overlapping runs, enforces a timeout, keeps a log of every run and tells you when a job breaks or comes back.

**Author:** Fran Rudes ([@Erothan-11](https://github.com/Erothan-11))

---

## Features

- Exclusive locking with `flock(1)`: skip the run if the previous one is still going, or wait up to N seconds
- Hard timeout through `timeout(1)` (SIGTERM, then SIGKILL 30 seconds later)
- One log file per run with start time, command, duration and exit code; old logs are rotated (`--keep N`)
- Alerts only when something changes: the first failed run and the first successful run after a failure. `--repeat-alerts` sends one for every failed run
- Each alert includes the last 20 lines of output (configurable with `--tail`)
- Notification channels: [ntfy](https://ntfy.sh), generic JSON webhook, and email through `mail(1)` or `sendmail(8)`
- Dead man's switch support (`--ping-url`), compatible with healthchecks.io and similar services
- Exits with the wrapped command's exit status, so cron, systemd and your own scripts see the real result

## Requirements

- Bash 4.0+
- GNU coreutils (`timeout`, `date`, `tail`)
- `flock` from util-linux (falls back to a `mkdir` lock if missing)
- `curl` for ntfy, webhook and ping alerts
- `mail` (mailutils / s-nail) or a local MTA providing `sendmail` for email alerts

Works on Debian/Ubuntu and RHEL-family systems (Rocky, Alma, CentOS Stream).

## Installation

```bash
git clone https://github.com/Erothan-11/runwatch.git
cd runwatch
sudo install -m 0755 runwatch.sh /usr/local/bin/runwatch
```

## Usage

```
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
```

Everything after `--` is run as-is, without a shell. If you need pipes or redirections, wrap them in `sh -c '...'` or put them in a script.

### Examples

Run a nightly database dump, never two at once, killed after two hours:

```bash
runwatch -n db-dump -l db-dump -t 2h --ntfy https://ntfy.sh/my-alerts -- /usr/local/sbin/db-dump.sh
```

Wait up to five minutes for a shared lock instead of skipping (two jobs that must not touch the same disk at the same time):

```bash
runwatch -n reindex -l disk-heavy -w 300 -- /usr/local/bin/reindex
runwatch -n rsync-mirror -l disk-heavy -w 300 -- rsync -a /srv/data/ backup.example.com:/srv/data/
```

Send alerts to a webhook and by email, and report to a dead man's switch:

```bash
runwatch -n certbot \
    --webhook https://hooks.example.com/runwatch \
    --mail ops@example.com \
    --ping-url https://hc.example.com/ping/your-check-uuid \
    -- certbot renew --quiet
```

A protected ntfy topic on a self-hosted server:

```bash
export NTFY_TOKEN=tk_yourtokenhere
runwatch --ntfy https://ntfy.example.com/backups -- /usr/local/sbin/backup.sh
```

### Cron

runwatch writes nothing to stdout unless `--tee` is used, so cron only sends mail when runwatch itself has something to say on stderr.

```cron
# /etc/cron.d/backup
RUNWATCH_NTFY=https://ntfy.sh/my-alerts
30 2 * * * root /usr/local/bin/runwatch -n backup -l backup -t 3h -- /usr/local/sbin/backup.sh
*/5 * * * * www-data /usr/local/bin/runwatch -n queue -l queue -- php /var/www/app/artisan queue:work --stop-when-empty
```

### systemd timer

`/etc/systemd/system/backup.service`:

```ini
[Unit]
Description=Nightly backup
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
Environment=RUNWATCH_NTFY=https://ntfy.sh/my-alerts
ExecStart=/usr/local/bin/runwatch --tee -n backup -l backup -t 3h -- /usr/local/sbin/backup.sh
```

`/etc/systemd/system/backup.timer`:

```ini
[Unit]
Description=Run backup.service every night

[Timer]
OnCalendar=*-*-* 02:30:00
RandomizedDelaySec=10m
Persistent=true

[Install]
WantedBy=timers.target
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now backup.timer
```

With `--tee` the output also lands in the journal (`journalctl -u backup.service`).

## Files

| Path | Content |
|---|---|
| `LOG_DIR/<job>/YYYYmmdd-HHMMSS.<pid>.log` | Output of one run, with `# runwatch:` header and footer lines |
| `STATE_DIR/<job>.state` | Last status (`ok`/`fail`), failing since, number of consecutive failures, last exit code |
| `STATE_DIR/<lock>.lock` | Lock file used by `flock` |

The lock is taken on a file descriptor that the wrapped command inherits, so it stays held until the command exits, even if runwatch itself is killed.

## Sample output

A run log:

```
# runwatch: job=backup host=web01 pid=48211
# runwatch: command=/usr/local/sbin/backup.sh
# runwatch: started=2026-11-14 02:30:04 +0100
tar: /srv/data/cache/sess_8f2c: file changed as we read it
rsync: [sender] write error: Broken pipe (32)
rsync error: error in rsync protocol data stream (code 12) at io.c(848)
# runwatch: finished=2026-11-14 02:41:37 +0100 duration=693s exit=12
```

The failure alert (ntfy title and body):

```
backup failed on web01 (exit 12)

Job:      backup
Host:     web01
Command:  /usr/local/sbin/backup.sh
Started:  2026-11-14 02:30:04 +0100
Duration: 11m 33s
Exit:     12
Log:      /var/log/runwatch/backup/20261114-023004.48211.log

Last 20 lines of output:
tar: /srv/data/cache/sess_8f2c: file changed as we read it
rsync: [sender] write error: Broken pipe (32)
rsync error: error in rsync protocol data stream (code 12) at io.c(848)
```

The recovery alert the next night:

```
backup recovered on web01

Job:      backup
...
Failing since 2026-11-14 02:30:04 +0100 (down for 24h 00m 02s, failed runs: 1)
```

The webhook receives a JSON document:

```json
{
  "job": "backup",
  "host": "web01",
  "event": "failure",
  "exit_code": 12,
  "started": "2026-11-14 02:30:04 +0100",
  "duration_seconds": 693,
  "command": "/usr/local/sbin/backup.sh",
  "log_file": "/var/log/runwatch/backup/20261114-023004.48211.log",
  "output_tail": "tar: /srv/data/cache/sess_8f2c: file changed as we read it\nrsync: ..."
}
```

`event` is `failure` or `recovery`.

## Exit Codes

| Code | Meaning |
|---|---|
| any | Exit status of the wrapped command |
| `124` | Command killed by `--timeout` (from `timeout(1)`) |
| `0` | Run skipped because the lock was held (a message is printed on stderr) |
| `64` | Usage error |
| `75` | `--wait` expired before the lock became free |

A failure to deliver an alert is logged on stderr but never changes the exit status.

## License

This project is licensed under the [GNU General Public License v3.0](https://www.gnu.org/licenses/gpl-3.0.en.html).

```
Copyright (c) 2026 Fran Rudes (@Erothan-11)
SPDX-License-Identifier: GPL-3.0-or-later
```
