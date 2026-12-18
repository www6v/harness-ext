# Hermes Agent 远程部署脚本（deploy-remote）

针对本机（111.229.26.170）上 **Hermes Agent v0.16.0** 实例的启动/运维脚本。
该实例自 124.221.28.203 迁移而来，`HERMES_HOME=/home/wei/hermes-new`，
由 systemd 单元 `hermes-gateway` 托管（钉钉机器人跑在这个网关上）。

## 文件

| 文件 | 说明 |
| --- | --- |
| `start.sh` | 启动网关（有 systemd 单元走 `systemctl start`，否则 ubuntu 用户 nohup 兜底） |
| `stop.sh` | 停止网关（systemd 或按进程停止） |
| `restart.sh` | 重启（stop + start） |
| `status.sh` | 状态总览：服务、版本、各平台（dingtalk 等）连接状态、通道目标 |
| `logs.sh` | 查看日志：`logs.sh [行数] [-f]` |
| `install-service.sh` | 安装/刷新 systemd 单元并 enable + 启动 |
| `hermes-gateway.service` | systemd 单元定义（部署用模板，绝对路径与 HERMES_HOME 见文件内容） |

## 常用命令

```bash
cd /home/wei/harness-ext/hermes-agent-ext/deploy-remote

sudo ./start.sh        # 启动
sudo ./stop.sh         # 停止
sudo ./restart.sh      # 重启（会自动重连钉钉，数秒）
./status.sh            # 看状态（不需要 root）
./logs.sh 200          # 最近 200 行日志
./logs.sh 100 -f       # 跟随日志
sudo ./install-service.sh   # 安装/刷新 systemd 单元（已安装即可跳过）
```

## 环境约定

- `HERMES_HOME=/home/wei/hermes-new`（= 迁移后的 .hermes 目录）
- 解释器：`$HERMES_HOME/hermes-agent/venv/bin/python`（依赖 UV 托管的
  Python 3.11.15 运行时 `/home/ubuntu/.local/share/uv/python/...`，勿删）
- 运行用户：`ubuntu`（服务单元 `User=ubuntu`）
- 钉钉：流模式，CLIENT_ID 在 `$HERMES_HOME/.env`（`DINGTALK_CLIENT_ID`），
  同一应用只应有一个网关在线；迁移后旧机（124.221.28.203）的单元已 stop+disable。

## 提示

- `status.sh` 中 platform 行显示 `dingtalk: connected` 即钉钉在线。
- 升级/换目录时同步修改 `hermes-gateway.service` 与本目录脚本的默认值
  （均支持用 `HERMES_HOME`、`HERMES_USER`、`SERVICE` 环境变量覆盖）。
- 若 systemd 单元已被删除，`start.sh` 会自动用 nohup 方式启动，
  日志追加到 `$HERMES_HOME/logs/gateway.out`。