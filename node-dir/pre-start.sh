#!/usr/bin/env bash
# Called by systemd ExecStartPre – decide whether data/ can be kept, then prune backups.
#
# data/ is kept across restarts. It is only set aside when the network has restarted
# from a new genesis, which reality-genesis-check.sh detects by comparing our genesis
# snapshot against the live validators. Keeping history avoids resyncing the whole
# chain on every restart and, on 0.40.0+, preserves the vote history that guards
# against double-voting.
NODE_DIR="/root/reality-node"
KEEP=10
CHECK="/usr/local/bin/reality-genesis-check.sh"
# Same marker and log tag as the watchdog, so monitoring that follows the watchdog
# also sees a wipe that happens here.
WIPE_FILE="/var/lib/reality-watchdog/last_wipe"

prune_backups() {
    mapfile -t OLD < <(ls -dt "${NODE_DIR}"/data.bak.* 2>/dev/null | tail -n +$(( KEEP + 1 )))
    for dir in "${OLD[@]}"; do
        rm -rf "$dir"
        echo "[pre-start] Removed old backup: ${dir}"
    done
}

if [[ ! -d "${NODE_DIR}/data" ]]; then
    echo "[pre-start] No data/ directory – starting fresh."
    prune_backups
    exit 0
fi

if [[ ! -x "$CHECK" ]]; then
    echo "[pre-start] WARNING: ${CHECK} missing or not executable – keeping data/ (safe default)."
    prune_backups
    exit 0
fi

RC=0
"$CHECK" || RC=$?

case "$RC" in
    1)
        BACKUP_NAME="${NODE_DIR}/data.bak.$(date +%Y%m%d-%H%M%S)"
        mv "${NODE_DIR}/data" "$BACKUP_NAME"
        echo "[pre-start] Genesis restart detected – data/ set aside as ${BACKUP_NAME}; node will resync from the new genesis."
        mkdir -p "$(dirname "$WIPE_FILE")"
        date +%s > "$WIPE_FILE"
        logger -t reality-watchdog "WIPE: network restarted from a new genesis (at node start) — data/ set aside as ${BACKUP_NAME}"
        ;;
    0)
        echo "[pre-start] Genesis matches the network – keeping data/ (history preserved, no resync)."
        ;;
    *)
        echo "[pre-start] Genesis state undetermined – keeping data/ (safe default)."
        ;;
esac

prune_backups
