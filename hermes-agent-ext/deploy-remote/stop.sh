#!/usr/bin/env bash
# =============================================================================
# Hermes Agent v0.16.0 - 停止脚本
# =============================================================================
# systemd 单元存在时走 systemctl stop；否则按 nohup 进程停止。
# =============================================================================
set -euo pipefail

HERMES_HOME="${HERMES_HOME:-/home/wei/hermes-new}"
SERVICE="${SERVICE:-hermes-gateway}"
GATEWAY_CMD="hermes_cli.main gateway run --replace"

if [ "$(id -u)" -ne 0 ]; then
    echo "[ERROR] 请用 root 运行: sudo $0" >&2
    exit 1
fi

if [ -f "/etc/systemd/system/${SERVICE}.service" ]; then
    systemctl stop "$SERVICE"
    if systemctl is-active --quiet "$SERVICE"; then
        echo "[ERROR] $SERVICE 仍在运行" >&2
        exit 1
    fi
    echo "[OK] $SERVICE 已停止"
else
    pids="$(pgrep -f "$GATEWAY_CMD" || true)"
    if [ -z "$pids" ]; then
        echo "[OK] 网关未在运行"
        exit 0
    fi
    # shellcheck disable=SC2086
    kill $pids 2>/dev/null || true
    for _ in $(seq 1 15); do
        pgrep -f "$GATEWAY_CMD" >/dev/null 2>&1 || break
        sleep 1
    done
    if pgrep -f "$GATEWAY_CMD" >/dev/null 2>&1; then
        pgrep -f "$GATEWAY_CMD" | xargs -r kill -9
        echo "[WARN] 强制结束了网关进程"
    else
        echo "[OK] 网关已停止 (nohup)"
    fi
fi