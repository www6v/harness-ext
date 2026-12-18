#!/usr/bin/env bash
# =============================================================================
# Hermes + OpenViking 集成状态检查
# =============================================================================
set -uo pipefail
HERMES_HOME="${HERMES_HOME:-/home/wei/hermes-new}"
ENV_FILE="$HERMES_HOME/.env"
VENV_PY="$HERMES_HOME/hermes-agent/venv/bin/python"
OV_ENDPOINT="${OV_ENDPOINT:-$(grep -E '^OPENVIKING_ENDPOINT=' "$ENV_FILE" 2>/dev/null | cut -d= -f2-)}"
OV_ENDPOINT="${OV_ENDPOINT:-http://127.0.0.1:1933}"

echo "== OpenViking Server =="
if docker inspect openviking-server >/dev/null 2>&1; then
    docker ps --filter name=openviking-server --format '  container: {{.Names}}  {{.Status}}'
fi
code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' "$OV_ENDPOINT/health" || true)
echo "  health  : $OV_ENDPOINT/health -> ${code:-n/a}"

echo
echo "== hermes .env（脱敏） =="
for k in OPENVIKING_ENDPOINT OPENVIKING_API_KEY OPENVIKING_ACCOUNT OPENVIKING_USER OPENVIKING_AGENT; do
    v="$(grep -E "^${k}=" "$ENV_FILE" 2>/dev/null | head -1 | cut -d= -f2-)"
    if [ "$k" = "OPENVIKING_API_KEY" ] && [ -n "$v" ]; then
        v="${v:0:10}…（长度 ${#v}）"
    fi
    printf '  %-20s : %s\n' "$k" "${v:-（未设置）}"
done

echo
echo "== 数据 API 连通性（用 user key） =="
KEY="$(grep -E '^OPENVIKING_API_KEY=' "$ENV_FILE" 2>/dev/null | head -1 | cut -d= -f2-)"
if [ -n "$KEY" ]; then
    c=$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "X-API-Key: $KEY" "$OV_ENDPOINT/api/v1/fs/ls?uri=viking://" || true)
    echo "  fs/ls viking:// -> ${c:-n/a}"
else
    echo "  未配置 OPENVIKING_API_KEY"
fi

echo
echo "== hermes 记忆配置 =="
grep -A8 '^memory:' "$HERMES_HOME/config.yaml" 2>/dev/null | head -10
echo
HERMES_HOME="$HERMES_HOME" "$VENV_PY" -m hermes_cli.main memory status 2>/dev/null | sed -n '1,8p'

echo
echo "== gateway =="
systemctl is-active hermes-gateway 2>/dev/null | sed 's/^/  service: /'
python3 - "$HERMES_HOME/gateway_state.json" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    raise SystemExit
print(f"  gateway_state: {d.get('gateway_state')} (pid {d.get('pid')})")
for name, p in (d.get("platforms") or {}).items():
    print(f"  platform {name:12s}: {p.get('state')}")
PY