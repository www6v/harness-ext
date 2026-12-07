#!/usr/bin/env bash
# =============================================================================
# Hermes Agent v0.16.0 - 启动脚本
# =============================================================================
# 优先通过 systemd 单元 hermes-gateway 启动；单元不存在时以 ubuntu 用户
# nohup 后台启动（等价于 systemd ExecStart 的命令行）。
#
# 可用环境变量覆盖：
#   HERMES_HOME   默认 /home/wei/hermes-new（迁移后的 HERMES_HOME）
#   HERMES_USER   默认 ubuntu
#   SERVICE       默认 hermes-gateway（systemd 单元名）
# =============================================================================
set -euo pipefail

HERMES_HOME="${HERMES_HOME:-/home/wei/hermes-new}"
HERMES_USER="${HERMES_USER:-ubuntu}"
SERVICE="${SERVICE:-hermes-gateway}"
VENV_PY="${VENV_PY:-$HERMES_HOME/hermes-agent/venv/bin/python}"
GATEWAY_CMD="hermes_cli.main gateway run --replace"

if [ "$(id -u)" -ne 0 ]; then
    echo "[ERROR] 请用 root 运行（systemd 控制需要权限）: sudo $0" >&2
    exit 1
fi

if [ -f "/etc/systemd/system/${SERVICE}.service" ]; then
    systemctl start "$SERVICE"
    sleep 1
    if systemctl is-active --quiet "$SERVICE"; then
        echo "[OK] $SERVICE 已启动 (systemd, pid $(systemctl show -p MainPID --value "$SERVICE"))"
    else
        echo "[ERROR] $SERVICE 启动失败，查看: journalctl -u $SERVICE -n 50" >&2
        exit 1
    fi
else
    if pgrep -f "$GATEWAY_CMD" >/dev/null 2>&1; then
        echo "[OK] 网关已在运行 (nohup)，无需重复启动"
        exit 0
    fi
    mkdir -p "$HERMES_HOME/logs"
    chown "$HERMES_USER":"$HERMES_USER" "$HERMES_HOME/logs" 2>/dev/null || true
    su - "$HERMES_USER" -c \
        "HERMES_HOME='$HERMES_HOME' VIRTUAL_ENV='$HERMES_HOME/hermes-agent/venv' \
         nohup '$VENV_PY' -m $GATEWAY_CMD >> '$HERMES_HOME/logs/gateway.out' 2>&1 &"
    sleep 3
    if pgrep -f "$GATEWAY_CMD" >/dev/null 2>&1; then
        echo "[OK] 网关已启动 (nohup, pid $(pgrep -f "$GATEWAY_CMD" | head -1))"
    else
        echo "[ERROR] 启动失败，查看 $HERMES_HOME/logs/gateway.out" >&2
        exit 1
    fi
fi