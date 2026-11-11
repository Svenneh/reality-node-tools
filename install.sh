#!/usr/bin/env bash
# install.sh — install the Reality node watchdog + updater on this machine.
# Run as root from the repository directory. Safe to re-run.
set -euo pipefail

NODE_DIR="/root/reality-node"
SRC="$(cd "$(dirname "$0")" && pwd)"

if [[ $EUID -ne 0 ]]; then
  echo "run as root" >&2
  exit 1
fi

for bin in curl jq logger systemctl; do
  command -v "$bin" >/dev/null || { echo "missing dependency: $bin" >&2; exit 1; }
done

if [[ ! -d "$NODE_DIR" ]]; then
  echo "no node found at $NODE_DIR — install the Reality node first" >&2
  exit 1
fi

install -m 755 "$SRC"/bin/*.sh /usr/local/bin/
install -m 755 "$SRC"/node-dir/*.sh "$NODE_DIR"/
install -m 644 "$SRC"/systemd/* /etc/systemd/system/
mkdir -p /var/lib/reality-watchdog /var/lib/reality-updater
if [[ -d /etc/needrestart/conf.d ]]; then
  install -m 644 "$SRC"/needrestart/reality-node.conf /etc/needrestart/conf.d/
fi

systemctl daemon-reload
systemctl enable reality-node-update.service reality-node-autojoin.service
systemctl enable --now reality-node-watchdog.timer reality-node-upgrade.timer reality-log-prune.timer

echo "installed. timers:"
systemctl list-timers --no-pager 'reality-*'
