#!/usr/bin/env bash
set -euo pipefail

NODE_INFO_URL="http://127.0.0.1:9000/node/info"
JOIN_URL="http://127.0.0.1:9002/cluster/join"

# Hardcoded validator IDs (reliable, no API lookup needed)
declare -A VALIDATOR_IDS=(
  ["143.110.227.9"]="0000003264c7c8503da3d03b6021101a57b5eb933d887bb7e3fbf4b2a57c302dfc5008afb522059b1926e8220de1cfa9388183de60b376a7bd93268990d71157"
  ["68.183.10.93"]="1111110d4d295665f6b2083b6bc8463f791cc0903efccafbce0ca5dfe7ff566949a115567c2a14993ef108de4033401ac10142965714c647beb5acaf49a1b24e"
  ["128.199.67.191"]="22222208770d62f27e8cd5b927f9c743ae0acda57f77532bf82be73ed36a59c74240c122dbb725216310f77ade4567d54f2a0361941e27e69571f74cfed326ca"
)
VALIDATOR_IPS=("143.110.227.9" "68.183.10.93" "128.199.67.191")

BOOTSTRAP_IP="143.110.227.9"
SESSIONSTARTED_MAX_SECONDS=600
WAITINGFOR_MAX_SECONDS=600
WAITINGFOR_WIPE_SECONDS=21600  # 6h stuck in WaitingFor* → escalate past rejoin
SMART_JOIN_POLL_SECONDS=60
STARTUP_GRACE_SECONDS=2700   # 45 min: API may be down while stored snapshots are replayed
STARTUP_MAX_SECONDS=21600    # 6h: past the grace, keep waiting only while app.log is still being written
                             # (replay from the network's last full snapshot took 45 min-2h+ in Nov 2026 and grows)

NODE_DIR="/root/reality-node"
STATE_FILE="/var/lib/reality-watchdog/state.json"
ORDINAL_FILE="/var/lib/reality-watchdog/ordinal.json"
WIPE_FILE="/var/lib/reality-watchdog/last_wipe"          # only touched when data/ is actually removed
RECOVERY_FILE="/var/lib/reality-watchdog/last_recovery"  # every recovery (restart or wipe); drives the cooldown
LOG_TAG="reality-watchdog"

ORDINAL_STUCK_SECONDS=3600
WIPE_COOLDOWN_SECONDS=7200
LOG_LOOKBACK_MINUTES=10  # only scan logs from last N minutes
OBSERVING_MAX_SECONDS=7200  # 2h stuck in Observing → wipe + restart
HASH_MISMATCH_THRESHOLD=15  # 15+ mismatches in app.log → fork wipe

log() { logger -t "$LOG_TAG" "$1"; }
now_epoch() { date +%s; }

mkdir -p "$(dirname "$STATE_FILE")"

# Since 0.45.0 the network removes validators that did not vote at a finalized checkpoint
# (release PR #328). The node logs it as "Local validator <id> was removed for inactivity
# at finalized snapshot <ordinal>". Record each new occurrence in REMOVAL_FILE, which the
# dashboard reporter forwards for a Telegram alert. Runs every cycle, whatever the state.
REMOVAL_FILE="/var/lib/reality-watchdog/last_removal.json"
check_inactivity_removal() {
  local app_log="$NODE_DIR/logs/app.log" line key ordinal prev_key
  [[ -f "$app_log" ]] || return 0
  line="$(grep -a "was removed for inactivity at finalized snapshot" "$app_log" 2>/dev/null | tail -n 1 || true)"
  [[ -n "$line" ]] || return 0
  ordinal="$(echo "$line" | grep -oE 'finalized snapshot [0-9]+' | grep -oE '[0-9]+$' || echo 0)"
  key="${line:0:23}|${ordinal}"   # log timestamp + ordinal identifies one removal
  prev_key="$(jq -r '.key // ""' "$REMOVAL_FILE" 2>/dev/null || true)"
  [[ "$key" == "$prev_key" ]] && return 0
  jq -n --arg key "$key" --argjson ordinal "${ordinal:-0}" --argjson ts "$(now_epoch)" \
    '{key: $key, ordinal: $ordinal, ts: $ts}' > "${REMOVAL_FILE}.tmp" && mv -f "${REMOVAL_FILE}.tmp" "$REMOVAL_FILE"
  log "REMOVED: validator removed from the membership for inactivity at finalized snapshot ${ordinal}"
}
check_inactivity_removal || true

# A node whose stored chain sits on a fork logs "Fork detected at ordinal N, purging and
# re-downloading" while joining, then goes Leaving -> Offline and closes its API, but the
# JVM keeps running. The purge does not reach disk: after a restart it restores the same
# ordinal and forks again, so restarting alone loops forever (vps5-node2, 2026-12-08).
# When the current run shows that fork followed by Offline, set data/ aside (pre-start
# prunes data.bak.* to the newest 10) and restart for a clean download. Rate-limited, so a
# fork that comes back right after a fresh download falls back to the normal handling.
FORK_FILE="/var/lib/reality-watchdog/last_fork_wipe"
FORK_WIPE_COOLDOWN_SECONDS=7200
check_fork_offline() {
  local app_log="$NODE_DIR/logs/app.log" start run fork last prev now bak
  [[ -f "$app_log" && -d "$NODE_DIR/data" ]] || return 1
  start="$(grep -an 'RealityBootstrap.*App version:' "$app_log" | tail -n 1 | cut -d: -f1 || true)"
  [[ -n "$start" ]] || return 1
  run="$(tail -n +"$start" "$app_log" | grep -aoE 'Fork detected at ordinal [0-9]+|Node state changed to=[A-Za-z]+' || true)"
  fork="$(grep -oE 'Fork detected at ordinal [0-9]+' <<<"$run" | tail -n 1 | grep -oE '[0-9]+$' || true)"
  [[ -n "$fork" ]] || return 1
  last="$(grep -oE 'changed to=[A-Za-z]+' <<<"$run" | tail -n 1 || true)"
  [[ "$last" == "changed to=Offline" ]] || return 1

  now="$(now_epoch)"
  prev="$(cat "$FORK_FILE" 2>/dev/null || echo 0)"
  if (( now - prev < FORK_WIPE_COOLDOWN_SECONDS )); then
    log "fork at ordinal $fork and Offline, but data/ was set aside $(( now - prev ))s ago (cooldown ${FORK_WIPE_COOLDOWN_SECONDS}s) — normal handling"
    return 1
  fi

  bak="data.bak.$(date +%Y%m%d-%H%M%S)-fork$fork"
  log "WIPE: stored chain forked at ordinal $fork and the node went Offline — moving data/ to $bak and restarting"
  systemctl stop reality-node 2>/dev/null || true
  for _ in $(seq 1 30); do systemctl is-active --quiet reality-node 2>/dev/null || break; sleep 1; done
  if systemctl is-active --quiet reality-node 2>/dev/null; then
    systemctl kill -s KILL reality-node 2>/dev/null || true
    sleep 2
  fi
  mv "$NODE_DIR/data" "$NODE_DIR/$bak"
  rm -f "$ORDINAL_FILE" 2>/dev/null
  echo "$now" > "$FORK_FILE"
  echo "$now" > "$WIPE_FILE"
  echo "$now" > "$RECOVERY_FILE"
  systemctl start reality-node
  log "WIPE: complete"
  return 0
}

# Seconds since the node's main process started (0 if it is not running).
# Uses the monotonic clock, so it is independent of timezone/date parsing, and
# ExecMainStart rather than ActiveEnter so an ExecStartPost still running counts too.
node_uptime() {
  local start_us now_s
  start_us="$(systemctl show reality-node -p ExecMainStartTimestampMonotonic --value 2>/dev/null || echo 0)"
  [[ "$start_us" =~ ^[0-9]+$ ]] && (( start_us > 0 )) || { echo 0; return; }
  now_s="$(cut -d. -f1 /proc/uptime)"
  echo $(( now_s - start_us / 1000000 ))
}

# --- Fetch node info ---
INFO="$(curl -sf --max-time 10 "$NODE_INFO_URL" || true)"
if [[ -z "$INFO" ]]; then
  if ! systemctl is-active --quiet reality-node && [[ "$(systemctl show reality-node -p ActiveState --value)" != "activating" ]]; then
    log "node/info unreachable and reality-node not running → starting reality-node"
    systemctl start reality-node
    exit 0
  fi

  check_fork_offline && exit 0

  # With data/ kept, the node replays every stored snapshot before it opens the API.
  # With thousands of snapshots on disk that takes well over 15 minutes, so restarting
  # on the first unreachable check kills every startup and the node never comes up.
  UPTIME="$(node_uptime)"
  if (( UPTIME < STARTUP_GRACE_SECONDS )); then
    log "node/info unreachable, node started ${UPTIME}s ago — still starting up (grace ${STARTUP_GRACE_SECONDS}s)"
    exit 0
  fi
  APP_LOG="$NODE_DIR/logs/app.log"
  if (( UPTIME < STARTUP_MAX_SECONDS )) && [[ -f "$APP_LOG" ]] \
     && (( $(now_epoch) - $(stat -c %Y "$APP_LOG") < 120 )); then
    log "node/info unreachable, node started ${UPTIME}s ago but still logging — assuming slow startup (max ${STARTUP_MAX_SECONDS}s)"
    exit 0
  fi

  log "node/info unreachable for ${UPTIME}s since start → restarting reality-node"
  systemctl restart reality-node
  exit 0
fi

STATE="$(echo "$INFO" | jq -r '.state // empty')"
if [[ -z "$STATE" ]]; then
  log "state missing → restarting reality-node"
  systemctl restart reality-node
  exit 0
fi

# --- Load previous state ---
PREV_STATE=""
PREV_SINCE=0
if [[ -f "$STATE_FILE" ]]; then
  PREV_STATE="$(jq -r '.state // empty' "$STATE_FILE" 2>/dev/null || true)"
  PREV_SINCE="$(jq -r '.since // 0' "$STATE_FILE" 2>/dev/null || echo 0)"
fi

NOW="$(now_epoch)"

if [[ "$STATE" != "$PREV_STATE" || "$PREV_SINCE" -le 0 ]]; then
  PREV_SINCE="$NOW"
  printf '{"state":"%s","since":%s}\n' "$STATE" "$PREV_SINCE" > "$STATE_FILE"
fi

DURATION=$(( NOW - PREV_SINCE ))
log "check: state=$STATE duration=${DURATION}s"

# --- Helper: smart join with short polling ---
do_smart_join() {
  local deadline=$(( $(now_epoch) + SMART_JOIN_POLL_SECONDS ))

  while (( $(now_epoch) < deadline )); do
    for VIP in "${VALIDATOR_IPS[@]}"; do
      VSTATE="$(curl -sf --max-time 3 "http://$VIP:9000/node/info" 2>/dev/null | jq -r '.state // empty' || true)"
      if [[ "$VSTATE" == "Ready" ]]; then
        VID="${VALIDATOR_IDS[$VIP]}"
        curl -sf -X POST "$JOIN_URL" \
          -H 'Content-Type: application/json' \
          -d "{\"id\":\"$VID\",\"ip\":\"$VIP\",\"p2pPort\":9001}" >/dev/null 2>&1
        log "smart join via $VIP (Ready) — ID hardcoded"
        return 0
      fi
    done
    sleep 5
  done

  log "no Ready validator found after ${SMART_JOIN_POLL_SECONDS}s polling"
  return 1
}

# --- Helper: check genesis reconnect ---
check_genesis_reconnect() {
  if [[ "$STATE" != "Ready" && "$STATE" != "Observing" && "$STATE" != "RedownloadInProgress" && "$STATE" != "DownloadInProgress" ]]; then
    return
  fi

  GEN_STATE="$(curl -sf --max-time 3 "http://$BOOTSTRAP_IP:9000/node/info" 2>/dev/null | jq -r '.state // empty' || true)"
  if [[ "$GEN_STATE" != "Ready" ]]; then
    return
  fi

  MY_IP="$(curl -4 -s --max-time 3 ifconfig.me || true)"
  [[ -z "$MY_IP" ]] && return

  VISIBLE="$(curl -sf --max-time 5 "http://$BOOTSTRAP_IP:9000/cluster/info" 2>/dev/null | jq -r "map(select(.ip == \"$MY_IP\")) | length" 2>/dev/null || echo 0)"
  if [[ "$VISIBLE" == "0" ]]; then
    VID="${VALIDATOR_IDS[$BOOTSTRAP_IP]}"
    curl -sf -X POST "$JOIN_URL" \
      -H 'Content-Type: application/json' \
      -d "{\"id\":\"$VID\",\"ip\":\"$BOOTSTRAP_IP\",\"p2pPort\":9001}" >/dev/null 2>&1 \
      && log "genesis reconnect sent (was not visible)" || log "genesis reconnect failed"
  fi
}

# --- Helper: recovery (restart, plus wipe only on a confirmed genesis restart) ---
do_full_wipe() {
  local reason="$1"

  local last_recovery=0
  if [[ -f "$RECOVERY_FILE" ]]; then
    last_recovery=$(cat "$RECOVERY_FILE" 2>/dev/null || echo 0)
  elif [[ -f "$WIPE_FILE" ]]; then
    last_recovery=$(cat "$WIPE_FILE" 2>/dev/null || echo 0)  # pre-split installs
  fi
  local since_recovery=$(( NOW - last_recovery ))
  if (( since_recovery < WIPE_COOLDOWN_SECONDS )); then
    log "recovery skipped: cooldown ${since_recovery}s < ${WIPE_COOLDOWN_SECONDS}s (reason: $reason)"
    return
  fi

  # Chain data is only destroyed when the network has actually restarted from a new
  # genesis. Every other trigger above (stuck ordinal, stuck Observing, stalled
  # download, hash mismatches) is a liveness problem, not a genesis change: those are
  # fixed by the restart below, and forks are resolved by the node's own redownload.
  # Wiping them would cost a full resync and, on 0.40.0+, the vote history that
  # guards against double-voting.
  # The check only reads data/snapshot/0 and queries peers, so it runs before the stop
  # and the log prefix (RESTART: / WIPE:) says what is actually going to happen.
  local genesis_rc=0
  /usr/local/bin/reality-genesis-check.sh >/dev/null || genesis_rc=$?

  local action="RESTART"
  (( genesis_rc == 1 )) && action="WIPE"

  case "$genesis_rc" in
    0) log "$action: $reason — genesis matches network, data/ kept" ;;
    1) log "$action: $reason — network restarted from a new genesis, removing data/" ;;
    *) log "$action: $reason — genesis state undetermined, data/ kept" ;;
  esac

  systemctl stop reality-node 2>/dev/null || true

  for i in $(seq 1 30); do
    systemctl is-active --quiet reality-node 2>/dev/null || break
    sleep 1
  done
  if systemctl is-active --quiet reality-node 2>/dev/null; then
    systemctl kill -s KILL reality-node 2>/dev/null || true
    sleep 2
  fi

  if [[ "$action" == "WIPE" ]]; then
    rm -rf "$NODE_DIR/data" 2>/dev/null
    rm -rf "$NODE_DIR/logs" 2>/dev/null
    # Symlink-safe assembly JAR cleanup
    if [[ -L "$NODE_DIR/reality-core.jar" ]]; then
      : # Symlink install — assembly JARs are the actual files, skip
    else
      rm -f "$NODE_DIR"/reality-*-assembly-*.jar 2>/dev/null
    fi
    echo "$NOW" > "$WIPE_FILE"
  fi

  rm -f "$ORDINAL_FILE" 2>/dev/null
  echo "$NOW" > "$RECOVERY_FILE"

  systemctl start reality-node
  sleep 30

  do_smart_join || true

  log "$action: complete"
}

# --- Ordinal stuck detection (only when Ready) ---
check_ordinal_stuck() {
  if [[ "$STATE" != "Ready" ]]; then
    return
  fi

  WALLET=""
  if [[ -f "$NODE_DIR/install-info.txt" ]]; then
    WALLET="$(grep -oE 'NET[A-Za-z0-9]+' "$NODE_DIR/install-info.txt" 2>/dev/null | head -1 || true)"
  fi
  [[ -z "$WALLET" ]] && return

  BAL_JSON="$(curl -sf --max-time 5 "http://127.0.0.1:9000/net/$WALLET/balance" 2>/dev/null || true)"
  CURRENT_ORD="$(echo "$BAL_JSON" | jq -r '.ordinal // empty' 2>/dev/null || true)"
  [[ -z "$CURRENT_ORD" || "$CURRENT_ORD" == "null" ]] && return

  PREV_ORD=""
  ORD_SINCE=0
  if [[ -f "$ORDINAL_FILE" ]]; then
    PREV_ORD="$(jq -r '.ordinal // empty' "$ORDINAL_FILE" 2>/dev/null || true)"
    ORD_SINCE="$(jq -r '.since // 0' "$ORDINAL_FILE" 2>/dev/null || echo 0)"
  fi

  if [[ "$CURRENT_ORD" != "$PREV_ORD" || -z "$PREV_ORD" ]]; then
    printf '{"ordinal":"%s","since":%s}\n' "$CURRENT_ORD" "$NOW" > "$ORDINAL_FILE"
    [[ -n "$PREV_ORD" && "$PREV_ORD" != "$CURRENT_ORD" ]] && log "ordinal: $PREV_ORD → $CURRENT_ORD"
  else
    ORD_STUCK_DUR=$(( NOW - ORD_SINCE ))
    if (( ORD_STUCK_DUR > ORDINAL_STUCK_SECONDS )); then
      # A restart costs hours of snapshot replay, so only restart when the network has
      # actually moved past us. If the bootstrap validator reports the same (or a lower)
      # ordinal, or cannot be asked, the whole network is stalled and a restart won't help.
      NET_ORD="$(curl -sf --max-time 5 "http://$BOOTSTRAP_IP:9000/net/$WALLET/balance" 2>/dev/null | jq -r '.ordinal // empty' 2>/dev/null || true)"
      if [[ ! "$NET_ORD" =~ ^[0-9]+$ ]] || (( NET_ORD <= CURRENT_ORD + 1 )); then
        log "ordinal: $CURRENT_ORD unchanged for ${ORD_STUCK_DUR}s, but network is at ${NET_ORD:-unknown} — not restarting"
        return
      fi
      do_full_wipe "ordinal stuck at $CURRENT_ORD for ${ORD_STUCK_DUR}s while Ready (network at $NET_ORD)"
    else
      log "ordinal: $CURRENT_ORD unchanged for ${ORD_STUCK_DUR}s (tolerance: ${ORDINAL_STUCK_SECONDS}s)"
    fi
  fi
}

# --- Log-based problem detection (only recent logs) ---
check_logs_for_problems() {
  # Skip if node just started
  (( DURATION < 300 )) && return

  # Only scan logs from the last N minutes to avoid re-triggering on old entries
  RECENT_LOGS="$(journalctl -u reality-node --since="${LOG_LOOKBACK_MINUTES} min ago" --no-pager 2>/dev/null || true)"

  # Covers the upstream spelling, its known typo, and the remote-tip variant.
  if echo "$RECENT_LOGS" | grep -qiE "divergence at genesis|diveregence at genesis|divergence at remote tip"; then
    do_full_wipe "genesis divergence detected in recent logs"
    exit 0
  fi

  if echo "$RECENT_LOGS" | grep -qi "download stalled"; then
    do_full_wipe "download stalled detected in recent logs"
    exit 0
  fi

  # Hash mismatch fork detection: if many hash mismatches occur on the same ordinal,
  # the node has a corrupted local snapshot and needs a full wipe to resync cleanly
  if [[ "$STATE" == "DownloadInProgress" ]]; then
    MISMATCH_COUNT=$(tail -300 "$NODE_DIR/logs/app.log" 2>/dev/null | grep -c "hash mismatch" 2>/dev/null)
    MISMATCH_COUNT=${MISMATCH_COUNT:-0}
    if (( MISMATCH_COUNT > HASH_MISMATCH_THRESHOLD )); then
      do_full_wipe "hash mismatch fork detected: ${MISMATCH_COUNT} mismatches in recent app.log"
      exit 0
    fi
  fi
}

# --- Network health check ---
network_mostly_observing() {
  local cluster
  cluster="$(curl -sf --max-time 5 "http://127.0.0.1:9000/cluster/info" 2>/dev/null || true)"
  [[ -z "$cluster" ]] && return 1  # can't reach API → allow wipe

  local total observing
  total="$(echo "$cluster" | jq 'length' 2>/dev/null || echo 0)"
  observing="$(echo "$cluster" | jq '[.[] | select(.state == "Observing")] | length' 2>/dev/null || echo 0)"

  [[ "$total" -le 0 ]] && return 1
  # Return 0 (true) if >25% of known peers are Observing
  (( observing * 100 / total > 25 ))
}

# --- Decision logic ---
case "$STATE" in

  Ready)
    check_ordinal_stuck
    check_genesis_reconnect
    exit 0
    ;;

  Observing)
    # Observing for too long means node can't transition to Ready
    if (( DURATION > OBSERVING_MAX_SECONDS )); then
      if network_mostly_observing; then
        log "state=Observing stuck >${OBSERVING_MAX_SECONDS}s but >25% of network is Observing — skipping recovery"
      else
        log "state=Observing stuck >${OBSERVING_MAX_SECONDS}s → recovery"
        do_full_wipe "Observing stuck for ${DURATION}s (max ${OBSERVING_MAX_SECONDS}s)"
      fi
    else
      check_logs_for_problems
      check_genesis_reconnect
    fi
    exit 0
    ;;

  Waiting|RedownloadInProgress|DownloadInProgress)
    check_logs_for_problems
    check_genesis_reconnect
    exit 0
    ;;

  ReadytoJoin|ReadyToJoin|ReadyToJoin*)
    log "state=$STATE → smart join (polling ${SMART_JOIN_POLL_SECONDS}s)"
    do_smart_join || log "will retry next cycle"
    exit 0
    ;;

  WaitingFor*)
    if (( DURATION > WAITINGFOR_WIPE_SECONDS )); then
      log "state=$STATE stuck >${WAITINGFOR_WIPE_SECONDS}s → escalating past rejoin"
      do_full_wipe "state=$STATE stuck for ${DURATION}s (max ${WAITINGFOR_WIPE_SECONDS}s)"
    elif (( DURATION > WAITINGFOR_MAX_SECONDS )); then
      log "state=$STATE stuck >${WAITINGFOR_MAX_SECONDS}s → smart rejoin"
      do_smart_join || log "will retry next cycle"
    fi
    check_logs_for_problems
    exit 0
    ;;

  SessionStarted)
    if (( DURATION > SESSIONSTARTED_MAX_SECONDS )); then
      log "state=SessionStarted >${SESSIONSTARTED_MAX_SECONDS}s → restart + smart join"
      systemctl restart reality-node
      sleep 30
      do_smart_join || true
    fi
    exit 0
    ;;

  Offline)
    check_fork_offline && exit 0
    log "state=Offline → restart"
    systemctl restart reality-node
    exit 0
    ;;

  *)
    log "unknown state=$STATE duration=${DURATION}s — monitoring"
    if (( DURATION > 3600 )); then
      log "unknown state=$STATE stuck >60min → restart"
      systemctl restart reality-node
    fi
    exit 0
    ;;

esac
