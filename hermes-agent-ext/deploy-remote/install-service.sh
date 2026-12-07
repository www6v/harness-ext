#!/usr/bin/env bash
# =============================================================================
# Hermes Agent v0.16.0 - 安装/刷新 systemd 服务
# =============================================================================
# 把本目录的 hermes-gateway.service 安装到 /etc/systemd/system/ 并
# enable + 启动。已安装时相当于“刷新单元定义”。
# =============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVICE="${SERVICE:-hermes-gateway}"
UNIT_SRC="$SCRIPT_DIR/${SERVICE}.service"
UNIT_DST="/etc/systemd/system/${SERVICE}.service"

if [ "$(id -u)" -ne 0 ]; then
    echo "[ERROR] 请用 root 运行: sudo $0" >&2
    exit 1
fi
if [ ! -f "$UNIT_SRC" ]; then
    echo "[ERROR] 找不到单元文件: $UNIT_SRC" >&2
    exit 1
fi

install -m 0644 "$UNIT_SRC" "$UNIT_DST"
systemctl daemon-reload
systemctl enable "$SERVICE"
systemctl restart "$SERVICE"
sleep 2
systemctl is-active --quiet "$SERVICE" \
    && echo "[OK] $SERVICE 已安装并启动" \
    || { echo "[ERROR] 启动失败，查看: journalctl -u $SERVICE -n 50" >&2; exit 1; }