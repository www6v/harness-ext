# Hermes × OpenViking 集成（deploy-openviking）

把本机自建的 [OpenViking](https://github.com/volcengine/OpenViking)（context database）
接入 Hermes Agent v0.16.0（`HERMES_HOME=/home/wei/hermes-new`，钉钉网关在跑的那个实例）。

Hermes 自带 `openviking` 记忆插件（`plugins/memory/openviking`，v2.0.0，带
`on_session_end` 钩子，可做会话记忆抽取 + 检索）。集成只需把连接信息写进
`$HERMES_HOME/.env` 并设置 `config.yaml` 的 `memory.provider`，然后重启网关。

## 本机现状（本次已配置）

| 项目 | 值 |
| --- | --- |
| OpenViking Server | `http://127.0.0.1:1933`（docker 容器 `openviking-server`，auth_mode=api_key） |
| 租户 | account=`hermes`，user=`admin`（account 的 admin 用户），agent=`hermes` |
| Hermes 侧 | `$HERMES_HOME/.env` 里的 `OPENVIKING_*` + `config.yaml: memory.provider=openviking` |

> 注意：OpenViking 在 `api_key` 模式下 **ROOT key 不能直接访问租户数据 API**，
> 必须用 Admin API 签发 user key。本脚本自动完成：建 account/user → 取 user key →
> 写入 Hermes。

## 文件

| 文件 | 说明 |
| --- | --- |
| `install-integration.sh` | 一键集成：建/复用 account+user、写 .env、设 provider、重启网关并验证 |
| `status.sh` | 检查 OpenViking 健康、Hermes 侧配置、数据 API 连通性、网关状态 |
| `uninstall-integration.sh` | 关闭集成（`--purge` 同时清除 .env 中的 OPENVIKING_* 配置） |

## 用法

```bash
cd /home/wei/harness-ext/hermes-agent-ext/deploy-openviking

sudo ./install-integration.sh            # 安装/修复集成（幂等）
sudo ./install-integration.sh --rotate-key   # 强制重新签发 user key
./status.sh                              # 查看状态
sudo ./uninstall-integration.sh          # 只关 provider
sudo ./uninstall-integration.sh --purge  # 关 provider 并清 .env
```

可覆盖参数（环境变量）：

```bash
OV_ENDPOINT=http://127.0.0.1:1933 \
OV_ROOT_API_KEY=xxxx \
OV_ACCOUNT=hermes OV_USER=admin OV_AGENT=hermes \
HERMES_HOME=/home/wei/hermes-new \
sudo -E ./install-integration.sh
```

- `OV_ROOT_API_KEY` 不传时，脚本会尝试从容器
  `openviking-server:/app/.openviking/ov.conf` 读取 `server.root_api_key`。
- 脚本把 **user key** 写入 `$HERMES_HOME/.env`（0600），不会把 ROOT key 落盘到 Hermes。

## 工作机制

- `.env` 由 systemd 单元 `hermes-gateway` 的 `EnvironmentFile` 加载，网关进程可见；
  CLI 会话同样从 `HERMES_HOME/.env` 读取。
- 记忆插件读取的环境变量：`OPENVIKING_ENDPOINT`（必需）、`OPENVIKING_API_KEY`、
  `OPENVIKING_ACCOUNT`、`OPENVIKING_USER`、`OPENVIKING_AGENT`。
- `config.yaml`：
  ```yaml
  memory:
    provider: openviking   # 空字符串 = 只用内置 MEMORY.md/USER.md
  ```
- 生效范围：`config.yaml` 是默认 profile；如需给 `profiles/coding`、`profiles/research`
  单独开启，可在对应 profile 的 config.yaml 里同样设置 `memory.provider`。

## 验证

1. `./status.sh`：`/health -> 200`、`fs/ls viking:// -> 200`、`memory.provider: openviking`、
   gateway active、dingtalk connected。
2. 在 Hermes 里（CLI 或钉钉）问一个需要记忆的问题，观察 OpenViking 中出现
   `viking://user/admin/...` 下的记忆条目；或直接浏览
   `http://111.229.26.170:1933`（OpenViking Studio）。

## 回滚

```bash
sudo ./uninstall-integration.sh --purge   # 恢复内置记忆，清除连接配置
```
OpenViking 服务端数据（account/user/记忆）不会被删除。