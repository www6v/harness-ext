#!/usr/bin/env bash
# =============================================================================
# Hermes + OpenViking 集成卸载脚本
# =============================================================================
# 用法:
#   ./uninstall-integration.sh           # 仅关闭 provider（恢复内置 memory），保留 .env
#   ./uninstall-integration.sh --purge   # 同时删除 .env 中的 OPENVIKING_* 配置
#
# 不会删除 OpenViking 服务端数据（account/user/记忆仍保留在服务中）。
# =============================================================================
set -euo pipefail
HERMES_HOME="${HERMES_HOME:-/home/wei/hermes-new}"
VENV_PY="$HERMES_HOME/hermes-agent/venv/bin/python"
ENV_FILE="$HERMES_HOME/.env"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PURGE=false
[ "${1:-}" = "--purge" ] && PURGE=true

if [ "$(id -u)" -ne 0 ]; then
    echo "[ERR] 请用 root 运行: sudo $0" >&2
    exit 1
fi

echo "[INFO] 关闭 memory.provider（恢复内置 memory）"
HERMES_HOME="$HERMES_HOME" "$VENV_PY" - <<'PY'
from hermes_cli.config import load_config, save_config
cfg = load_config()
cfg.setdefault("memory", {})["provider"] = ""
save_config(cfg)
print("memory.provider = ''")
PY

if [ "$PURGE" = true ]; then
    echo "[INFO] 清理 $ENV_FILE 中的 OPENVIKING_* 配置"
    "$VENV_PY" - "$ENV_FILE" <<'PY'
import os, re, sys
path = sys.argv[1]
keys = {"OPENVIKING_ENDPOINT", "OPENVIKING_API_KEY", "OPENVIKING_ACCOUNT",
        "OPENVIKING_USER", "OPENVIKING_AGENT"}
out = []
with open(path, encoding="utf-8") as f:
    for line in f:
        m = re.match(r"\s*([A-Za-z_][A-Za-z0-9_]*)\s*=", line)
        if m and m.group(1) in keys:
            continue
        out.append(line)
with open(path, "w", encoding="utf-8") as f:
    f.writelines(out)
os.chmod(path, 0o600)
print("env cleaned")
PY
fi

RESTART="$SCRIPT_DIR/../deploy-remote/restart.sh"
if [ -x "$RESTART" ]; then
    "$RESTART"
else
    systemctl restart hermes-gateway
fi
echo "[OK] 已卸载集成（gateway 已重启）"