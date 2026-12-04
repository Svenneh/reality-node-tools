#!/usr/bin/env bash
# Called by reality-node-update.service before reality-node starts.
# Updates the symlink to point to the correct core JAR.
set -euo pipefail
NODE_DIR="/root/reality-node"
SYMLINK="${NODE_DIR}/reality-core-current.jar"

# If reality-core.jar exists (from upgrade script), prefer it
if [[ -f "${NODE_DIR}/reality-core.jar" ]]; then
    ln -sf "${NODE_DIR}/reality-core.jar" "$SYMLINK"
    echo "[update-jar] Symlink updated: reality-core-current.jar → reality-core.jar"
    exit 0
fi

# Fallback: find latest assembly JAR
REPO="reality-foundation/linux-server"
echo "[update-jar] Checking latest release from GitHub…"
RELEASE=$(curl -sf --connect-timeout 10 --max-time 30 \
    "https://api.github.com/repos/${REPO}/releases/latest" 2>/dev/null) || {
    echo "[update-jar] WARNING: Could not reach GitHub – skipping update, using existing JAR."
    exit 0
}

JAR_URL=$(echo "$RELEASE" | grep -oE '"browser_download_url": *"[^"]*reality-(core-assembly|l0-node)-[^"]*\.jar"' \
    | grep -o 'https://[^"]*' | head -1)
JAR_NAME=$(basename "$JAR_URL")
JAR_PATH="${NODE_DIR}/${JAR_NAME}"

if [[ -z "$JAR_URL" ]]; then
    echo "[update-jar] WARNING: No core JAR asset found in release – skipping update."
    exit 0
fi

if [[ -f "$JAR_PATH" ]]; then
    echo "[update-jar] Already up to date: ${JAR_NAME}"
else
    echo "[update-jar] Downloading ${JAR_NAME}…"
    curl -fL --connect-timeout 10 --max-time 300 -o "$JAR_PATH" "$JAR_URL"
    echo "[update-jar] Download complete."
fi

ln -sf "$JAR_PATH" "$SYMLINK"
echo "[update-jar] Symlink updated: reality-core-current.jar → ${JAR_NAME}"
