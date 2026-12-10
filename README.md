# REALITY / HY2 一键安装

root 交互式脚本，取消则不做任何修改。

```sh
curl -fsSL https://raw.githubusercontent.com/hytuytujyt/vps-network-tools/main/install_reality.sh -o /tmp/install_reality.sh
bash /tmp/install_reality.sh
```


## 内核选择注意事项

| 机器内存 | 选哪个 | Reality 用什么 | HY2 用什么 |
|---|---|---|---|
| 64 MB 这类小机器 | `轻量内核` | Xray | 独立 Hysteria |

## 安装后

 Xray 或 sing-box 核心最近一次安装生成的节点信息

```sh
cat /etc/sing-box/node_output.txt
```
或直接输入
```sh
shownode
```
sing-box内核的服务器端节点信息位于

```sh
cat /etc/sing-box/config.json
```


轻量内核xray的服务器端节点信息位于

```sh
cat /etc/sing-box/xray.json
```

### 节点开关

只在 sing-box 内核下可用。轻量内核没有 nftables 那套实现，`vless` / `hy2` 命令不会安装。

```sh
vless off   # 关闭 VLESS / Reality
vless on    # 恢复 VLESS / Reality
hy2 off     # 关闭 HY2（包括端口跳跃）
hy2 on      # 恢复 HY2
```

用 `vless status` 或 `hy2 status` 检查状态。

已装节点可运行 `sh /tmp/install_reality.sh --install-switches` 补装。重启或防火墙重载后请用 `status` 检查。

### 安装检查

自检默认关闭。SELF_CHECK=1 代表开启自检。自检从 VPS 本机发起，检查节点能否连通并访问外网 HTTPS；手机能否从公网连入，需用手机实测。

```sh
SELF_CHECK=1 bash /tmp/install_reality.sh
```

诊断路径会打印在终端，默认在 `/etc/sing-box/install-diagnostics.*`。

## Let's Encrypt 证书（HY2，推荐）

1. 安装脚本选择 HY2 + Let’s Encrypt，并提供自定义域名和 Cloudflare API 令牌。
2. 如果没有可复用的有效证书，脚本调用 acme.sh，向 Let’s Encrypt 申请这个域名的证书。
3. Let’s Encrypt 发起一次 DNS-01 挑战，要求在指定名称下发布本次挑战对应的 TXT 内容，例如 _acme-challenge.hy2.example.com。
4. acme.sh 按 ACME 规则计算 TXT 值，通过 Cloudflare API 添加记录。脚本设置的 --dnssleep 30 会在验证前等待 30 秒，让 DNS 记录有时间传播。
5. Let’s Encrypt 查询 TXT 记录并检查内容。匹配后，说明申请方当时能够控制该域名的 DNS，Let’s Encrypt 随后签发证书。验证结束后，acme.sh 通常会清理挑战记录。
6. 之后用户端连接 VPS 时，VPS 在 TLS 握手中发送证书链，并证明自己持有对应的私钥。用户端在本地检查证书链是否能追溯到自己信任的 CA、证书是否有效，以及证书上的域名是否匹配配置的 SNI。
7. 检查通过后，用户端和 VPS 建立加密连接。这证明连接对端持有一张适用于该域名的有效证书，不代表 VPS 本身没有恶意软件或其他风险。

Cloudflare 令牌建议只授权单个 zone（Zone → DNS → Edit，Zone Resources 选 Include → 指定域名），不要用 All zones。acme.sh 会把令牌存进 `/root/.acme.sh/account.conf`，脚本自己也写一份到 `/root/.secrets/cloudflare.ini`，两个文件都是 600。

## 关闭 SSH 密码登录（可选，脚本不会自动做）

先执行 `sshkey` 保存私钥，并在另一个窗口确认能用它登录，同时保留当前会话和服务商救援控制台。然后：

```sh
closepwd
```

阅读提示后输入大写的 `CLOSE` 确认。命令会备份 SSH 主配置、关闭 `PasswordAuthentication` 和 `KbdInteractiveAuthentication` 并重启 SSH，失败自动恢复；未启用公钥认证、配置检查失败或检测到 `Match` 规则时拒绝执行。

## 卸载

```sh
bash install_reality.sh --uninstall
```

停用并删除 sing-box、HY2 转发、节点开关三个服务，删掉脚本自己建的文件、证书、client 配置、cron/timer、logrotate 配置和 PATH 下的命令，并清掉 `.bashrc`/`.profile` 里它加的那四行 alias。轻量内核装的 `xray`、`hysteria` 服务会一起停用删除。需要输入大写的 `UNINSTALL` 确认。

默认保留 `/usr/local/bin/sing-box`、`/usr/local/bin/xray`、`/usr/local/bin/hysteria`、`/root/.acme.sh` 和 `/root/.secrets`，因为二进制可能不是脚本装的，令牌也可能还想留着。要一起删：

```sh
bash install_reality.sh --uninstall --purge-core --purge-acme
```

卸载**不会**改 `sshd_config`，也**不会**删 `authorized_keys` 里的条目。如果当初是脚本生成并追加的公钥，卸载后需要手动去掉。

## 注意事项

- 重跑会重新生成所选协议的凭据（Reality 的 UUID / 密钥对、HY2 的密码），客户端必须重新导入。`shownode` 显示的就是本次生成的节点。
- 按 tag 覆盖：重跑选 Reality 只会替换 `hytvless`，其他入站原样保留。
- 客户端不支持 gecko 混淆时，重跑时选择 `2` salamander 并使用新配置。
- 默认最低核心版本为 **1.12.0**；HY2 需要支持 QUIC 的核心，选择 Gecko 时最低版本升为 **1.14.0**。
- 每次重装前会备份服务端配置为 `config.json.bak.*`（含全部节点凭据，权限 600），只保留最近 3 份。
- 云安全组需自行放行。

## 目录结构与开发打包

仓库根目录的 `install_reality.sh` 保留为可直接一键执行的单文件脚本，日常开发按职责拆分在以下目录：

- `src/`：按功能拆分的安装脚本模块（按数字前缀顺序拼接）
- `tools/`：独立拆出的 Python 与辅助脚本（如 `shownode.py`、`node-switch.py`、`hy2-hop.sh` 等）
- `scripts/build.sh`：将 `src/` 与 `tools/` 打包生成 `install_reality.sh`（支持 `--check` 校验是否一致）
- `tests/unit_tests.sh`：基于 `INSTALLER_SOURCE_ONLY=1` 的核心函数单元测试
- `.github/workflows/build-and-check.yml`：每次推送到 `main` 时自动检查语法、运行单测，并在源码改动后自动重打 `install_reality.sh`

本地修改 `src/` 或 `tools/` 后，可执行：

```sh
bash scripts/build.sh
bash tests/unit_tests.sh
```
