#!/usr/bin/env bash
# =============================================================================
# Hermes Agent v0.16.0 - 状态查看
# =============================================================================
# 输出：服务状态、进程、版本、各平台（钉钉等）连接状态、通道目录目标数。
# =============================================================================
set -uo pipefail

HERMES_HOME="${HERMES_HOME:-/home/wei/hermes-new}"
SERVICE="${SERVICE:-hermes-gateway}"
VENV_PY="${VENV_PY:-$HERMES_HOME/hermes-agent/venv/bin/python}"

echo "== systemd ($SERVICE) =="
if [ -f "/etc/systemd/system/${SERVICE}.service" ]; then
    systemctl status "$SERVICE" --no-pager -n 0 2>/dev/null | head -6
else
    echo "(未安装 systemd 单元，使用 nohup 模式)"
    pgrep -af 'hermes_cli.main gateway run' || echo "网关进程未运行"
fi

echo
echo "== 版本 =="
HERMES_HOME="$HERMES_HOME" "$VENV_PY" -m hermes_cli.main --version 2>/dev/null | head -2 || echo "无法执行 $VENV_PY"

echo
echo "== 网关 / 平台状态 ($HERMES_HOME/gateway_state.json) =="
if [ -f "$HERMES_HOME/gateway_state.json" ]; then
    python3 - "$HERMES_HOME/gateway_state.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print(f"gateway_state : {d.get('gateway_state')}  (pid {d.get('pid')})")
print(f"updated_at    : {d.get('updated_at')}")
for name, p in (d.get("platforms") or {}).items():
    print(f"platform {name:12s}: {p.get('state')}  {p.get('error_message') or ''}")
PY
else
    echo "gateway_state.json 不存在（网关未启动过）"
fi

echo
echo "== 通道目录目标 =="
if [ -f "$HERMES_HOME/channel_directory.json" ]; then
    python3 - "$HERMES_HOME/channel_directory.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
for name, targets in (d.get("platforms") or {}).items():
    if targets:
        print(f"{name}: " + ", ".join(f"{t.get('name')}({t.get('type')})" for t in targets))
PY
fi