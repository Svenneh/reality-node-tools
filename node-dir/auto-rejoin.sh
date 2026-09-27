#!/usr/bin/env bash
# Called by reality-node-autojoin.service – waits for ReadyToJoin then joins.
# Retries all peers every 30s until one accepts or JOIN_TIMEOUT is reached.
MAX_WAIT=300
JOIN_TIMEOUT=600
POLL=5
ELAPSED=0
NODE_STATE=""

PEERS=(
  "Genesis|0000003264c7c8503da3d03b6021101a57b5eb933d887bb7e3fbf4b2a57c302dfc5008afb522059b1926e8220de1cfa9388183de60b376a7bd93268990d71157|143.110.227.9|9001"
  "Validator1|1111110d4d295665f6b2083b6bc8463f791cc0903efccafbce0ca5dfe7ff566949a115567c2a14993ef108de4033401ac10142965714c647beb5acaf49a1b24e|68.183.10.93|9001"
  "Validator2|22222208770d62f27e8cd5b927f9c743ae0acda57f77532bf82be73ed36a59c74240c122dbb725216310f77ade4567d54f2a0361941e27e69571f74cfed326ca|128.199.67.191|9001"
)

echo "[auto-rejoin] Waiting for node to reach ReadyToJoin…"
while [[ $ELAPSED -lt $MAX_WAIT ]]; do
    NODE_STATE=$(curl -s --connect-timeout 3 --max-time 5 \
        "http://127.0.0.1:9000/node/info" 2>/dev/null \
        | grep -o '"state":"[^"]*"' | cut -d'"' -f4 || true)

    if [[ "$NODE_STATE" == "ReadyToJoin" ]]; then
        echo "[auto-rejoin] ReadyToJoin reached after ${ELAPSED}s."
        break
    fi

    echo "[auto-rejoin] State: '${NODE_STATE:-starting}' – waiting ${POLL}s… (${ELAPSED}/${MAX_WAIT}s)"
    sleep "$POLL"
    ELAPSED=$(( ELAPSED + POLL ))
done

if [[ "$NODE_STATE" != "ReadyToJoin" ]]; then
    echo "[auto-rejoin] ERROR: did not reach ReadyToJoin within ${MAX_WAIT}s (state: '${NODE_STATE:-unknown}')" >&2
    exit 1
fi

# Retry join across all peers until one accepts or JOIN_TIMEOUT expires
JOIN_ELAPSED=0
JOIN_OK=false

while [[ $JOIN_ELAPSED -lt $JOIN_TIMEOUT && "$JOIN_OK" == "false" ]]; do
    for PEER in "${PEERS[@]}"; do
        IFS='|' read -r LABEL PEER_ID PEER_IP PEER_PORT <<< "$PEER"
        echo "[auto-rejoin] Trying ${LABEL} (${PEER_IP}:${PEER_PORT})… (${JOIN_ELAPSED}s elapsed)"
        HTTP=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 5 --max-time 10 \
            -X POST "http://127.0.0.1:9002/cluster/join" \
            -H 'Content-Type: application/json' \
            -d "{\"id\":\"${PEER_ID}\",\"ip\":\"${PEER_IP}\",\"p2pPort\":${PEER_PORT}}" \
            2>/dev/null || echo "000")
        if [[ "$HTTP" == "200" || "$HTTP" == "201" || "$HTTP" == "204" ]]; then
            echo "[auto-rejoin] Join accepted by ${LABEL} (HTTP ${HTTP})."
            JOIN_OK=true
            break
        fi
        echo "[auto-rejoin] ${LABEL} returned HTTP ${HTTP}."
    done
    [[ "$JOIN_OK" == "true" ]] && break
    echo "[auto-rejoin] All peers unreachable – retrying in 30s…"
    sleep 30
    JOIN_ELAPSED=$(( JOIN_ELAPSED + 30 ))
done

if [[ "$JOIN_OK" == "false" ]]; then
    echo "[auto-rejoin] ERROR: could not join any peer within ${JOIN_TIMEOUT}s." >&2
    exit 1
fi
