#!/usr/bin/env bash
set -euo pipefail

LOG_TAG="reality-updater"
log(){
  logger -t "$LOG_TAG" "$1"
  [[ "$1" == ERROR:* ]] && record_error "$1"
  return 0
}

# Failure state for the dashboard reporter (reality-node-report.sh), which raises a
# Telegram alert when the same run keeps failing. Cleared by every successful run.
ERROR_FILE="/var/lib/reality-updater/error.json"
record_error(){
  local since=0 count=0
  if [[ -f "$ERROR_FILE" ]]; then
    since="$(jq -r '.since // 0' "$ERROR_FILE" 2>/dev/null || echo 0)"
    count="$(jq -r '.count // 0' "$ERROR_FILE" 2>/dev/null || echo 0)"
  fi
  [[ "$since" =~ ^[0-9]+$ && "$since" -gt 0 ]] || since="$(date +%s)"
  [[ "$count" =~ ^[0-9]+$ ]] || count=0
  jq -n --arg msg "${1#ERROR: }" --argjson since "$since" --argjson count "$((count + 1))" \
    '{msg: $msg, since: $since, count: $count}' > "${ERROR_FILE}.tmp" 2>/dev/null \
    && mv -f "${ERROR_FILE}.tmp" "$ERROR_FILE"
}
clear_error(){ rm -f "$ERROR_FILE"; }

# Under set -e a failing command (e.g. a curl download) would end the run without a
# log line; record it so the failure still reaches the dashboard.
trap 'rc=$?; log "ERROR: unexpected failure (exit $rc) at line $LINENO: $BASH_COMMAND"' ERR

NODE_DIR="/root/reality-node"
KEYSTORE="${NODE_DIR}/node.p12"
BACKUP_DIR="${NODE_DIR}/backups"
ARCHIVE_BASE="${NODE_DIR}/jars-archive"
STATE_DIR="/var/lib/reality-updater"
LAST_TAG_FILE="${STATE_DIR}/last_tag"
REPO_API="https://api.github.com/repos/reality-foundation/linux-server/releases/latest"

mkdir -p "$BACKUP_DIR" "$ARCHIVE_BASE" "$STATE_DIR"

JSON="$(curl -fsSL "$REPO_API" || true)"
if [[ -z "$JSON" ]]; then
  log "ERROR: cannot reach GitHub API"
  exit 0
fi

LATEST_TAG="$(echo "$JSON" | jq -r '.tag_name // empty')"
if [[ -z "$LATEST_TAG" || "$LATEST_TAG" == "null" ]]; then
  log "ERROR: cannot parse latest tag"
  exit 0
fi

PRERELEASE="$(echo "$JSON" | jq -r '.prerelease // false')"
if [[ "$PRERELEASE" == "true" ]]; then
  log "INFO: latest release is prerelease ($LATEST_TAG) -> skipping"
  clear_error
  exit 0
fi

CURRENT_TAG=""
if [[ -f "$LAST_TAG_FILE" ]]; then
  CURRENT_TAG="$(cat "$LAST_TAG_FILE" 2>/dev/null || true)"
fi

if [[ "$LATEST_TAG" == "$CURRENT_TAG" ]]; then
  log "OK: already on latest tag ($LATEST_TAG)"
  clear_error
  exit 0
fi

# Asset names: up to 0.44.0 reality-{core,keytool,wallet}-assembly-X.jar; from 0.45.0
# reality-l0-node-X.jar (same org.reality.Main / run-validator as core) and
# reality-{keytool,wallet}-X.jar. combined-node is a different node type: never match it.
ASSETS="$(echo "$JSON" | jq -r '.assets[]?.browser_download_url')"
CORE_URL="$(echo "$ASSETS" | grep -E '/reality-(core-assembly|l0-node)-[^/]*\.jar$' | head -n 1 || true)"
KEYTOOL_URL="$(echo "$ASSETS" | grep -E '/reality-keytool(-assembly)?-[^/]*\.jar$' | head -n 1 || true)"
WALLET_URL="$(echo "$ASSETS" | grep -E '/reality-wallet(-assembly)?-[^/]*\.jar$' | head -n 1 || true)"

if [[ -z "$CORE_URL" || -z "$KEYTOOL_URL" || -z "$WALLET_URL" ]]; then
  log "ERROR: could not find all jar assets in release $LATEST_TAG (core=${CORE_URL:-none} keytool=${KEYTOOL_URL:-none} wallet=${WALLET_URL:-none})"
  exit 0
fi

# Any change to GitHub's "latest" pointer is followed, including a rollback to an
# older tag. Deliberate: the network can roll back, and the node must follow it.
if [[ -n "$CURRENT_TAG" && "$CURRENT_TAG" != "$LATEST_TAG" ]] && \
   [[ "$(printf '%s\n%s\n' "$CURRENT_TAG" "$LATEST_TAG" | sort -V | tail -n 1)" == "$CURRENT_TAG" ]]; then
  log "UPDATE: rollback detected ${CURRENT_TAG} -> $LATEST_TAG (following GitHub 'latest')"
else
  log "UPDATE: new release detected ${CURRENT_TAG:-<none>} -> $LATEST_TAG"
fi
log "UPDATE: stopping reality-node"
systemctl stop reality-node

# Wait for stop, force kill if needed
for i in $(seq 1 30); do
  systemctl is-active --quiet reality-node || break
  sleep 1
done
if systemctl is-active --quiet reality-node; then
  log "UPDATE: force killing reality-node"
  systemctl kill -s KILL reality-node || true
  sleep 2
fi

# Backup keystore
if [[ -f "$KEYSTORE" ]]; then
  TS="$(date -u +%Y%m%d-%H%M%S)"
  cp -f "$KEYSTORE" "${BACKUP_DIR}/node.p12.${TS}.backup"
  log "UPDATE: keystore backup created (${TS})"
fi

cd "$NODE_DIR"

CORE_DST="reality-core.jar"
KEY_DST="reality-keytool.jar"
WALLET_DST="reality-wallet.jar"

# Archive existing jars
TS="$(date -u +%Y%m%d-%H%M%S)"
ARCHIVE_DIR="${ARCHIVE_BASE}/${TS}-${CURRENT_TAG:-unknown}"
mkdir -p "$ARCHIVE_DIR"

for f in "$CORE_DST" "$KEY_DST" "$WALLET_DST"; do
  if [[ -f "$f" ]]; then
    mv -f "$f" "${ARCHIVE_DIR}/"
  fi
done
log "UPDATE: archived previous jars to ${ARCHIVE_DIR}"

# Keep only last 2 archives
mapfile -t ADIRS < <(find "$ARCHIVE_BASE" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | sort)
if (( ${#ADIRS[@]} > 2 )); then
  for ((i=0; i<${#ADIRS[@]}-2; i++)); do rm -rf "${ADIRS[$i]}"; done
  log "UPDATE: cleaned old jar archives"
fi

# Download new jars
log "UPDATE: downloading jars"
TMP_CORE="core.${LATEST_TAG}.jar.tmp"
TMP_KEY="keytool.${LATEST_TAG}.jar.tmp"
TMP_WALLET="wallet.${LATEST_TAG}.jar.tmp"

curl -fL --retry 3 --retry-delay 2 -o "$TMP_CORE" "$CORE_URL"
curl -fL --retry 3 --retry-delay 2 -o "$TMP_KEY" "$KEYTOOL_URL"
curl -fL --retry 3 --retry-delay 2 -o "$TMP_WALLET" "$WALLET_URL"

if [[ ! -s "$TMP_CORE" || ! -s "$TMP_KEY" || ! -s "$TMP_WALLET" ]]; then
  log "ERROR: one or more downloaded jar files are empty, aborting"
  rm -f "$TMP_CORE" "$TMP_KEY" "$TMP_WALLET"
  for f in "${ARCHIVE_DIR}/"*.jar; do
    [[ -e "$f" ]] || continue
    mv -f "$f" "$NODE_DIR/" || true
  done
  log "RECOVER: restored jars from archive after failed download"
  systemctl start reality-node || true
  exit 0
fi

mv -f "$TMP_CORE" "$CORE_DST"
mv -f "$TMP_KEY" "$KEY_DST"
mv -f "$TMP_WALLET" "$WALLET_DST"

# Update symlink used by start-node.sh
ln -sf "${NODE_DIR}/reality-core.jar" "${NODE_DIR}/reality-core-current.jar"
log "UPDATE: updated reality-core-current.jar symlink"

# Remove old assembly JARs
OLD_JARS=$(find "$NODE_DIR" -maxdepth 1 -name "reality-*-assembly-*.jar" 2>/dev/null | wc -l)
if (( OLD_JARS > 0 )); then
  if [[ -L "$NODE_DIR/reality-core.jar" ]]; then
  : # Symlink install — skip assembly cleanup
else
  rm -f "$NODE_DIR"/reality-*-assembly-*.jar 2>/dev/null || true
fi
  log "UPDATE: removed $OLD_JARS old assembly JARs"
fi

# Discard chain data only on a genesis restart, never merely because the version
# changed. Keeping history across upgrades avoids a full resync and, on 0.40.0+,
# preserves the vote history that guards against double-voting.
GENESIS_RC=0
/usr/local/bin/reality-genesis-check.sh || GENESIS_RC=$?
case "$GENESIS_RC" in
  1)
    if [[ -d "$NODE_DIR/data" ]]; then
      rm -rf "$NODE_DIR/data"
      log "UPDATE: genesis restart detected -> purged data/ directory"
      # Same marker and log tag as the watchdog, so monitoring sees this wipe too
      mkdir -p /var/lib/reality-watchdog
      date +%s > /var/lib/reality-watchdog/last_wipe
      logger -t reality-watchdog "WIPE: network restarted from a new genesis (upgrade to $LATEST_TAG) — data/ deleted"
    fi
    if [[ -d "$NODE_DIR/logs" ]]; then
      rm -rf "$NODE_DIR/logs"
      log "UPDATE: genesis restart detected -> purged logs/ directory"
    fi
    ;;
  0)
    log "UPDATE: genesis matches network -> keeping data/ and logs/ (no resync)"
    ;;
  *)
    log "UPDATE: genesis state undetermined -> keeping data/ and logs/ (safe default)"
    ;;
esac

log "UPDATE: starting reality-node"
systemctl start reality-node

if systemctl is-active --quiet reality-node; then
  echo "$LATEST_TAG" > "$LAST_TAG_FILE"
  echo "$LATEST_TAG" > "${NODE_DIR}/.current-version"
  log "UPDATE: success, now on $LATEST_TAG"
  clear_error

  # Auto cluster join after upgrade
  sleep 30
  BOOTSTRAP_ID="0000003264c7c8503da3d03b6021101a57b5eb933d887bb7e3fbf4b2a57c302dfc5008afb522059b1926e8220de1cfa9388183de60b376a7bd93268990d71157"
  BOOTSTRAP_IP="143.110.227.9"
  curl -sf -X POST http://127.0.0.1:9002/cluster/join \
    -H 'Content-Type: application/json' \
    -d "{\"id\":\"$BOOTSTRAP_ID\",\"ip\":\"$BOOTSTRAP_IP\",\"p2pPort\":9001}" >/dev/null 2>&1 \
    && log "UPDATE: cluster join sent" || log "UPDATE: cluster join failed (watchdog will retry)"
else
  log "ERROR: reality-node did not become active after update"
  log "HINT: previous jars are archived in ${ARCHIVE_DIR}"
fi

exit 0
