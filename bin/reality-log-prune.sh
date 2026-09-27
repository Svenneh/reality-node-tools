#!/usr/bin/env bash
# reality-log-prune.sh — bound node log growth.
#
# The node rotates its own logs but never removes the rotations: json_logs/ grows
# roughly 2.4 GB/day. That used to be masked by the updater wiping logs/ on every
# version change; since that now only happens on a genuine genesis restart, the
# rotations have to be pruned explicitly.
#
# Retention is age-based, so the file currently being written is never touched.
set -uo pipefail

NODE_DIR="${NODE_DIR:-/root/reality-node}"
LOG_DIR="${NODE_DIR}/logs"
JSON_RETENTION_DAYS="${JSON_RETENTION_DAYS:-7}"
ARCHIVE_RETENTION_DAYS="${ARCHIVE_RETENTION_DAYS:-30}"
LOG_TAG="reality-log-prune"

log() { logger -t "$LOG_TAG" "$1" 2>/dev/null || true; echo "[log-prune] $1"; }

if [[ ! -d "$LOG_DIR" ]]; then
    log "no ${LOG_DIR} - nothing to prune"
    exit 0
fi

BEFORE_MB="$(du -sm "$LOG_DIR" 2>/dev/null | cut -f1)"

N_JSON=0
if [[ -d "${LOG_DIR}/json_logs" ]]; then
    N_JSON="$(find "${LOG_DIR}/json_logs" -maxdepth 1 -type f -name '*.log' \
                -mtime "+${JSON_RETENTION_DAYS}" -print -delete 2>/dev/null | wc -l)"
fi

N_ARCH=0
if [[ -d "${LOG_DIR}/archived" ]]; then
    N_ARCH="$(find "${LOG_DIR}/archived" -maxdepth 1 -type f \( -name '*.gz' -o -name '*.log' \) \
                -mtime "+${ARCHIVE_RETENTION_DAYS}" -print -delete 2>/dev/null | wc -l)"
fi

AFTER_MB="$(du -sm "$LOG_DIR" 2>/dev/null | cut -f1)"

log "pruned ${N_JSON} json_logs (>${JSON_RETENTION_DAYS}d) + ${N_ARCH} archived (>${ARCHIVE_RETENTION_DAYS}d); ${BEFORE_MB}MB -> ${AFTER_MB}MB"
