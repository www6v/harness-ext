#!/usr/bin/env bash
# =============================================================================
# Hermes + OpenViking 集成安装脚本
# =============================================================================
# 作用：
#   1. 检查 OpenViking Server 可达（默认 http://127.0.0.1:1933）
#   2. 用 ROOT API Key 确保 account / user 存在，并取得 user 级 API Key
#      （OpenViking 的 ROOT key 不能访问租户数据，必须用 user key）
#   3. 把连接参数写入 $HERMES_HOME/.env
#        OPENVIKING_ENDPOINT / OPENVIKING_API_KEY / OPENVIKING_ACCOUNT /
#        OPENVIKING_USER / OPENVIKING_AGENT
#   4. 把 config.yaml 的 memory.provider 设为 openviking
#   5. 重启 hermes-gateway 并验证
#
# 用法:
#   ./install-integration.sh                 # 使用下方默认值
#   OV_ACCOUNT=hermes OV_USER=admin ./install-integration.sh
#   ./install-integration.sh --rotate-key    # 强制重新签发 user key
#
# 可覆盖的环境变量：
#   OV_ENDPOINT      默认 http://127.0.0.1:1933
#   OV_ROOT_API_KEY  OpenViking root key；不设置时自动从容器 ov.conf 读取
#   OV_ACCOUNT       默认 hermes
#   OV_USER          默认 admin（作为该 account 的管理用户）
#   OV_AGENT         Hermes 在 OpenViking 里的 agent 标识，默认 hermes
#   HERMES_HOME      默认 /home/wei/hermes-new
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HERMES_HOME="${HERMES_HOME:-/home/wei/hermes-new}"
OV_ENDPOINT="${OV_ENDPOINT:-http://127.0.0.1:1933}"
OV_ACCOUNT="${OV_ACCOUNT:-hermes}"
OV_USER="${OV_USER:-admin}"
OV_AGENT="${OV_AGENT:-hermes}"
ROTATE=false
[ "${1:-}" = "--rotate-key" ] && ROTATE=true

VENV_PY="$HERMES_HOME/hermes-agent/venv/bin/python"
ENV_FILE="$HERMES_HOME/.env"
CONTAINER="${OV_CONTAINER:-openviking-server}"

log()  { printf '\033[0;34m[INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[0;32m[OK]\033[0m %s\n' "$*"; }
err()  { printf '\033[0;31m[ERR]\033[0m %s\n' "$*" >&2; }

if [ "$(id -u)" -ne 0 ]; then
    err "请用 root 运行（需要重启 systemd 服务）: sudo $0"
    exit 1
fi
if [ ! -x "$VENV_PY" ]; then
    err "找不到 hermes venv: $VENV_PY（先确认 HERMES_HOME=$HERMES_HOME）"
    exit 1
fi

# ---------- 1. OpenViking 可达性 ----------
log "检查 OpenViking Server: $OV_ENDPOINT"
code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' "$OV_ENDPOINT/health" || true)
if [ "$code" != "200" ]; then
    err "OpenViking /health 返回 $code，请先启动服务（docker ps | grep openviking）"
    exit 1
fi
ok "OpenViking 在线"

# ---------- 2. ROOT key ----------
if [ -z "${OV_ROOT_API_KEY:-}" ]; then
    if command -v docker >/dev/null 2>&1 && docker inspect "$CONTAINER" >/dev/null 2>&1; then
        OV_ROOT_API_KEY="$(docker exec "$CONTAINER" sh -lc \
            "python3 -c \"import json;print(json.load(open('/app/.openviking/ov.conf'))['server']['root_api_key'])\"" 2>/dev/null || true)"
    fi
fi
if [ -z "${OV_ROOT_API_KEY:-}" ]; then
    err "缺少 OV_ROOT_API_KEY（或在容器 $CONTAINER 中读取失败）；请: OV_ROOT_API_KEY=xxx $0"
    exit 1
fi

api() {  # api METHOD PATH [JSON]  -> 打印响应 JSON
    local method="$1" path="$2" body="${3:-}"
    if [ -n "$body" ]; then
        curl -s -m 10 -X "$method" -H "X-API-Key: $OV_ROOT_API_KEY" \
             -H 'Content-Type: application/json' -d "$body" "$OV_ENDPOINT$path"
    else
        curl -s -m 10 -X "$method" -H "X-API-Key: $OV_ROOT_API_KEY" "$OV_ENDPOINT$path"
    fi
}

json_get() {  # json_get '<json>' <python-expr on d>
    python3 -c "import json,sys;d=json.loads(sys.argv[1]);print($2)" "$1" 2>/dev/null || true
}

data_ok() {  # data_ok <user-key> -> 0 表示可用
    local key="$1" code
    code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "X-API-Key: $key" \
        "$OV_ENDPOINT/api/v1/fs/ls?uri=viking://" || true)
    [ "$code" = "200" ]
}

# ---------- 3. 确保 account / user，取得 user key ----------
USER_KEY=""

# 复用 $HERMES_HOME/.env 里已有的 key（除非 --rotate-key）
if [ "$ROTATE" = false ] && [ -f "$ENV_FILE" ]; then
    EXISTING_KEY="$(grep -E '^OPENVIKING_API_KEY=' "$ENV_FILE" | head -1 | cut -d= -f2- || true)"
    EXISTING_ACC="$(grep -E '^OPENVIKING_ACCOUNT=' "$ENV_FILE" | head -1 | cut -d= -f2- || true)"
    EXISTING_USER="$(grep -E '^OPENVIKING_USER=' "$ENV_FILE" | head -1 | cut -d= -f2- || true)"
    if [ -n "$EXISTING_KEY" ] && [ "$EXISTING_ACC" = "$OV_ACCOUNT" ] && [ "$EXISTING_USER" = "$OV_USER" ] && data_ok "$EXISTING_KEY"; then
        USER_KEY="$EXISTING_KEY"
        log ".env 中已有可用的 OpenViking user key，复用（--rotate-key 可强制轮换）"
    fi
fi

if [ -z "$USER_KEY" ]; then
    ACC_LIST="$(api GET /api/v1/admin/accounts)"
    ACC_EXISTS="$(json_get "$ACC_LIST" "any(a.get('account_id')=='$OV_ACCOUNT' for a in d.get('result') or [])")"
    if [ "$ACC_EXISTS" != "True" ]; then
        log "创建 account: $OV_ACCOUNT（管理用户: $OV_USER）"
        RESP="$(api POST /api/v1/admin/accounts "{\"account_id\":\"$OV_ACCOUNT\",\"admin_user_id\":\"$OV_USER\"}")"
        USER_KEY="$(json_get "$RESP" "d['result']['user_key']")"
        [ -n "$USER_KEY" ] || { err "创建 account 失败: $RESP"; exit 1; }
    fi

    if [ -z "$USER_KEY" ]; then
        log "查询用户 $OV_ACCOUNT/$OV_USER"
        URESP="$(api GET "/api/v1/admin/accounts/$OV_ACCOUNT/users/$OV_USER")"
        USER_KEY="$(json_get "$URESP" "d['result'].get('api_key') or ''")"
        if [ -z "$USER_KEY" ]; then
            log "用户不存在则创建"
            CRESP="$(api POST "/api/v1/admin/accounts/$OV_ACCOUNT/users" "{\"user_id\":\"$OV_USER\",\"role\":\"admin\"}")"
            USER_KEY="$(json_get "$CRESP" "d['result'].get('api_key') or d['result'].get('user_key') or ''")"
        fi
        if [ -z "$USER_KEY" ] || ! data_ok "$USER_KEY"; then
            log "重新签发 user key"
            KRESP="$(api POST "/api/v1/admin/accounts/$OV_ACCOUNT/users/$OV_USER/key" '{}')"
            USER_KEY="$(json_get "$KRESP" "d['result'].get('user_key') or ''")"
        fi
    fi

    if [ -z "$USER_KEY" ] || ! data_ok "$USER_KEY"; then
        err "无法获得可用的 OpenViking user key（检查 account=$OV_ACCOUNT user=$OV_USER）"
        exit 1
    fi
    ok "user key 可用（$OV_ACCOUNT/$OV_USER）"
fi

# ---------- 4. 写入 $HERMES_HOME/.env ----------
log "写入 $ENV_FILE"
"$VENV_PY" - "$ENV_FILE" \
    "OPENVIKING_ENDPOINT=$OV_ENDPOINT" \
    "OPENVIKING_API_KEY=$USER_KEY" \
    "OPENVIKING_ACCOUNT=$OV_ACCOUNT" \
    "OPENVIKING_USER=$OV_USER" \
    "OPENVIKING_AGENT=$OV_AGENT" <<'PY'
import os, re, sys
path, *pairs = sys.argv[1:]
updates = dict(p.split("=", 1) for p in pairs)
lines, seen = [], set()
if os.path.exists(path):
    with open(path, encoding="utf-8") as f:
        for line in f:
            m = re.match(r"\s*([A-Za-z_][A-Za-z0-9_]*)\s*=", line)
            if m and m.group(1) in updates:
                lines.append(f"{m.group(1)}={updates[m.group(1)]}\n")
                seen.add(m.group(1))
            else:
                lines.append(line)
for k, v in updates.items():
    if k not in seen:
        lines.append(f"{k}={v}\n")
with open(path, "w", encoding="utf-8") as f:
    f.writelines(lines)
os.chmod(path, 0o600)
print("env updated:", ", ".join(updates))
PY

# ---------- 5. config.yaml: memory.provider = openviking ----------
log "设置 config.yaml memory.provider=openviking"
HERMES_HOME="$HERMES_HOME" "$VENV_PY" - <<'PY'
from hermes_cli.config import load_config, save_config
cfg = load_config()
cfg.setdefault("memory", {})["provider"] = "openviking"
save_config(cfg)
print("memory.provider =", cfg["memory"]["provider"])
PY

# ---------- 6. 重启网关并验证 ----------
RESTART="$SCRIPT_DIR/../deploy-remote/restart.sh"
if [ -x "$RESTART" ]; then
    log "重启 hermes-gateway"
    "$RESTART"
else
    log "重启 hermes-gateway (systemctl)"
    systemctl restart hermes-gateway
fi

sleep 8
SVC_STATE="$(systemctl is-active hermes-gateway 2>/dev/null || true)"
DT="$(python3 -c "import json;d=json.load(open('$HERMES_HOME/gateway_state.json'));print(d.get('platforms',{}).get('dingtalk',{}).get('state'))" 2>/dev/null || echo unknown)"
[ "$SVC_STATE" = "active" ] || { err "gateway 未运行（systemctl status hermes-gateway）"; exit 1; }

echo
ok "集成完成"
echo "   OpenViking : $OV_ENDPOINT  (account=$OV_ACCOUNT user=$OV_USER agent=$OV_AGENT)"
echo "   hermes     : $HERMES_HOME  (memory.provider=openviking)"
echo "   gateway    : $SVC_STATE   dingtalk: $DT"
echo "   状态检查   : $SCRIPT_DIR/status.sh"