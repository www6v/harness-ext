#!/usr/bin/env bash
# =============================================================================
# Hermes Agent v0.16.0 - 日志查看
# =============================================================================
# 用法: logs.sh [行数] [-f]
#   logs.sh            # 最近 100 行 systemd 日志
#   logs.sh 200        # 最近 200 行
#   logs.sh 100 -f     # 跟随输出（Ctrl+C 退出）
# 无 systemd 单元时回退到 $HERMES_HOME/logs/gateway.log 与 gateway.out
# =============================================================================
set -uo pipefail

HERMES_HOME="${HERMES_HOME:-/home/wei/hermes-new}"
SERVICE="${SERVICE:-hermes-gateway}"
LINES="${1:-100}"
FOLLOW=""
[ "${2:-}" = "-f" ] && FOLLOW="-f"

if [ -f "/etc/systemd/system/${SERVICE}.service" ]; then
    exec journalctl -u "$SERVICE" -n "$LINES" --no-pager $FOLLOW
fi

LOGFILE="$HERMES_HOME/logs/gateway.log"
[ -f "$LOGFILE" ] || LOGFILE="$HERMES_HOME/logs/gateway.out"
if [ ! -f "$LOGFILE" ]; then
    echo "[ERROR] 未找到日志文件（$HERMES_HOME/logs/）" >&2
    exit 1
fi
if [ -n "$FOLLOW" ]; then
    exec tail -n "$LINES" -f "$LOGFILE"
fi
tail -n "$LINES" "$LOGFILE"