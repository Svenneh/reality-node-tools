#!/usr/bin/env bash
# reality-genesis-check.sh — is the local chain data still on the network's genesis?
#
# Exit codes:
#   0  MATCH         local genesis == network genesis (or nothing to compare)  -> KEEP data
#   1  MISMATCH      the network has restarted from a new genesis              -> PURGE data
#   2  UNDETERMINED  no peer reachable / no usable reference                   -> KEEP data
#
# Bias is deliberate: only a definitive disagreement returns 1. Anything ambiguous
# keeps the data, because an unnecessary purge costs a full resync from genesis and,
# on 0.40.0+, throws away the vote history that guards against double-voting.
#
# Two independent references are compared; agreement on either one means MATCH:
#   a) content hash  — local ordinal-0 hardlink name vs peer's snapshot 1 .lastSnapshotHash
#   b) raw bytes     — sha256 of local data/snapshot/0 vs peer's /global-snapshots/0

set -uo pipefail

NODE_DIR="${NODE_DIR:-/root/reality-node}"
SNAP0="${NODE_DIR}/data/snapshot/0"
LOG_TAG="reality-genesis-check"

PEERS=("143.110.227.9" "68.183.10.93" "128.199.67.191")
PORT=9000
CONNECT_TIMEOUT=5
MAX_TIME=20

log() { logger -t "$LOG_TAG" "$1" 2>/dev/null || true; echo "[genesis-check] $1"; }

if [[ ! -f "$SNAP0" ]]; then
    log "no local genesis snapshot at ${SNAP0} - nothing to compare, keeping data"
    exit 0
fi

# --- local references -------------------------------------------------------
LOCAL_RAW="$(sha256sum "$SNAP0" 2>/dev/null | cut -d' ' -f1)"
LOCAL_CONTENT=""
INO="$(stat -c %i "$SNAP0" 2>/dev/null || true)"
if [[ -n "$INO" ]]; then
    LOCAL_CONTENT="$(find "$(dirname "$SNAP0")" -maxdepth 1 -inum "$INO" -printf '%f\n' 2>/dev/null \
                      | grep -Ex '[0-9a-f]{64}' | head -1)"
fi

if [[ -z "$LOCAL_RAW" && -z "$LOCAL_CONTENT" ]]; then
    log "could not derive any local genesis reference - keeping data"
    exit 2
fi

# --- compare against peers --------------------------------------------------
TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT

COMPARED=0

for IP in "${PEERS[@]}"; do
    BASE="http://${IP}:${PORT}"

    # (a) content hash via snapshot 1's lastSnapshotHash
    if [[ -n "$LOCAL_CONTENT" ]]; then
        PEER_CONTENT="$(curl -sf --connect-timeout "$CONNECT_TIMEOUT" --max-time "$MAX_TIME" \
                          "${BASE}/global-snapshots/1" 2>/dev/null \
                        | jq -r '.value.lastSnapshotHash // empty' 2>/dev/null || true)"
        if [[ -n "$PEER_CONTENT" ]]; then
            COMPARED=1
            if [[ "$PEER_CONTENT" == "$LOCAL_CONTENT" ]]; then
                log "MATCH via content hash against ${IP} (${LOCAL_CONTENT:0:16}...) - keeping data"
                exit 0
            fi
            log "content hash differs against ${IP}: local=${LOCAL_CONTENT:0:16}... peer=${PEER_CONTENT:0:16}..."
        fi
    fi

    # (b) raw bytes of genesis snapshot
    if [[ -n "$LOCAL_RAW" ]]; then
        if curl -sf --connect-timeout "$CONNECT_TIMEOUT" --max-time "$MAX_TIME" \
               -o "$TMP" "${BASE}/global-snapshots/0" 2>/dev/null && [[ -s "$TMP" ]]; then
            PEER_RAW="$(sha256sum "$TMP" | cut -d' ' -f1)"
            COMPARED=1
            if [[ "$PEER_RAW" == "$LOCAL_RAW" ]]; then
                log "MATCH via raw genesis snapshot against ${IP} (${LOCAL_RAW:0:16}...) - keeping data"
                exit 0
            fi
            log "raw genesis differs against ${IP}: local=${LOCAL_RAW:0:16}... peer=${PEER_RAW:0:16}..."
        fi
    fi
done

if [[ "$COMPARED" -eq 0 ]]; then
    log "no peer returned a usable genesis reference - keeping data (safe default)"
    exit 2
fi

log "MISMATCH - every reachable peer reports a different genesis; treating as genesis restart"
exit 1
