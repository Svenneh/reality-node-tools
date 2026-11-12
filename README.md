# Reality node tools

A watchdog and auto-updater for a [Reality Network](https://github.com/reality-foundation/linux-server) validator node. They keep a node in the cluster without babysitting: they restart it when it gets stuck, rejoin it when it drops out, and follow new releases.

The main rule: **chain data is never deleted unless the network has actually restarted from a new genesis.** Every other problem (stuck ordinal, stuck state, stalled download) is fixed with a restart. Wiping on those would cost a full resync and, on 0.40.0+, the vote history that guards against double-voting.

## What's included

| File | Runs | What it does |
|---|---|---|
| `bin/reality-node-watchdog.sh` | every 15 min | Checks node state and recovers: restart when unreachable/offline (after a 45 min startup grace, extended up to 6h while the node is still logging, since a restart with `data/` kept replays every stored snapshot before the API opens), smart rejoin via a `Ready` validator, restart when the ordinal is stuck for 1h while `Ready` and the bootstrap validator is past it, when `Observing` lasts 2h (unless >25% of the network is also Observing), or when a `WaitingFor*` state lasts 6h |
| `bin/reality-genesis-check.sh` | called by the others | Compares the local genesis snapshot with the validators. Exit `0` = match (keep data), `1` = network restarted from a new genesis (purge), `2` = undetermined (keep data) |
| `bin/reality-node-upgrade.sh` | hourly | Follows the `latest` GitHub release (including rollbacks), archives the old JARs, backs up the keystore and rejoins after the upgrade |
| `bin/reality-log-prune.sh` | daily | The node never removes its rotated logs (~2.4 GB/day). Deletes `json_logs` older than 7 days and archives older than 30 days |
| `node-dir/update-jar.sh` | before node start | Points `reality-core-current.jar` at the current core JAR |
| `node-dir/auto-rejoin.sh` | at boot | Waits for `ReadyToJoin`, then joins via the genesis node or a validator |
| `node-dir/pre-start.sh` | optional, before node start | Sets `data/` aside only on a genesis restart and keeps the last 10 backups |
| `needrestart/reality-node.conf` | | Stops apt/needrestart from restarting the node after a JDK or library update |
| `systemd/*` | | Services and timers for the above |

## Requirements

- A node installed at `/root/reality-node` with the standard layout (`reality-core.jar`, `node.p12`, `data/`, `logs/`), running as `reality-node.service`.
- Node API on `127.0.0.1:9000` and the cluster join endpoint on `127.0.0.1:9002` (the defaults).
- `curl`, `jq`, `systemd`.

## Install

```bash
git clone <this repo> && cd reality-node-tools
sudo ./install.sh
```

To also use `pre-start.sh`, add it to your node's unit:

```ini
# /etc/systemd/system/reality-node.service, under [Service]
ExecStartPre=/root/reality-node/pre-start.sh
```

then run `systemctl daemon-reload`.

## Watching it

Everything logs to the journal:

```bash
journalctl -t reality-watchdog -f        # watchdog decisions
journalctl -t reality-genesis-check      # genesis comparisons
journalctl -t reality-updater            # upgrades
```

Watchdog recoveries are logged as `RESTART: <reason> — … data/ kept` or, only on a confirmed genesis restart, `WIPE: <reason> — … removing data/`. A 2-hour cooldown sits between recoveries. When `pre-start.sh` or the upgrader discards `data/` after a genesis restart, it also logs a `WIPE:` line under `reality-watchdog` and updates `last_wipe`, so `journalctl -t reality-watchdog` shows every wipe, wherever it happened.

State lives in `/var/lib/reality-watchdog/`:
- `last_recovery`: time of the last recovery (restart or wipe). Drives the cooldown.
- `last_wipe`: time of the last actual data wipe.
- `state.json` / `ordinal.json`: how long the current state or ordinal has been unchanged.

## Configuration

Thresholds sit at the top of `reality-node-watchdog.sh`:
- `ORDINAL_STUCK_SECONDS`: default 3600.
- `OBSERVING_MAX_SECONDS`: default 7200.
- `WAITINGFOR_WIPE_SECONDS`: default 21600.
- `WIPE_COOLDOWN_SECONDS`: default 7200.

The stuck-ordinal check reads your wallet address from `/root/reality-node/install-info.txt` (the first `NET…` address in it). Without that file the check is skipped.

The validator IDs and IPs in the scripts are the network's public genesis node and validators, as listed in the upstream README. Update them if the network publishes new ones.

## License

MIT, see [LICENSE](LICENSE).
