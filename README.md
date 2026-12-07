# REALITY / HY2 一键安装

sing-box 节点安装脚本，root 交互式执行，取消则不做任何修改。只提供 Reality 和 HY2 两种协议。

```sh
curl -fsSL https://raw.githubusercontent.com/hytuytujyt/vps-network-tools/main/install_reality.sh -o /tmp/install_reality.sh
bash /tmp/install_reality.sh
```

两次命令，没有别的步骤。以后改了脚本，在仓库页面 `Add file → Upload files` 覆盖，raw 地址不变，下次跑到的就是新版。

## 端口规则

HY2 端口：

- **本机 UDP 端口**：本机实际监听的唯一 UDP 端口。固定填443！
- **对外 UDP 端口或跳跃范围**：手机连接的公网 UDP 端口，可以填单个端口（如 `443`）、范围（如 `30000-30005`）或逗号列表。
- **跳跃处理方式**（仅填范围时询问）：
  - `1` 本机 nftables：普通公网 VPS 选这个，脚本在本机建转发。
  - `2` 外部 NAT 映射：商家面板已经把端口映射好，脚本不改网络规则。

## 安装后

```sh
shownode
```

`shownode` 按当前服务端配置列出可以导出的 VLESS、HY2 出站片段，或直接在文件中查看

```sh
cat /etc/sing-box/node_output.txt
```

### 节点开关

```sh
vless off   # 关闭 VLESS / Reality
vless on    # 恢复 VLESS / Reality
hy2 off     # 关闭 HY2（包括端口跳跃）
hy2 on      # 恢复 HY2
```

用 `vless status` 或 `hy2 status` 检查状态。按协议识别入站，不看 tag；不重启 sing-box，不换客户端配置。`off` 只拦外部访问，`on` 不改云安全组。

安装时自动添加命令。缺少 `CAP_NET_ADMIN` 时会提示并跳过。已装节点可运行 `sh /tmp/install_reality.sh --install-switches` 补装。开机会尝试恢复关闭状态；重启或防火墙重载后请用 `status` 检查。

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

停用并删除 sing-box、HY2 转发、节点开关三个服务，删掉脚本自己建的文件、证书、client 配置、cron/timer、logrotate 配置和 PATH 下的命令，并清掉 `.bashrc`/`.profile` 里它加的那四行 alias。需要输入大写的 `UNINSTALL` 确认。

默认保留 `/usr/local/bin/sing-box`、`/root/.acme.sh` 和 `/root/.secrets`，因为二进制可能不是脚本装的，令牌也可能还想留着。要一起删：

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
