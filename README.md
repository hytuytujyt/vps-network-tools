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

### FlClash / Mihomo 的 REALITY 兼容性

Clash.Meta / Mihomo / FlClash 的 REALITY YAML 显式输出以下字段（其余节点参数不变）：

```yaml
client-fingerprint: chrome
reality-opts:
  public-key: "原有公钥"
  short-id: "00123456"
  support-x25519mlkem768: true
```

某些新版 REALITY 服务端要求 ClientHello 支持 X25519MLKEM768，而 Mihomo 的相关选项默认关闭；客户端已更新也不代表自动启用，仍可能需要显式配置。参见 FlClash [#2877](https://github.com/concord-net/FlClash/issues/2877)、[#2903](https://github.com/concord-net/FlClash/issues/2903)。这是 **REALITY 握手**兼容性问题；`sniffing.routeOnly` 控制嗅探结果用于路由的方式，不能代替握手选项。该设置仅解决一种已知兼容性问题，不保证消除所有连接超时，也不应与其他后量子配置混用。

安装器默认使用 `chrome` 指纹。动态 `shownode` 导出的已有自选指纹会保留；若不是 `chrome`，会提示检查该指纹在客户端中的 X25519MLKEM768 兼容性。`short-id` 始终作为带引号字符串输出，不能去掉前导零。这个字段仅用于 Mihomo YAML，不加入 Xray 或 sing-box JSON，也不会由普通 VLESS 分享 URI 自动携带。

**已安装用户无需重装或修改服务端：**在客户端当前使用的 REALITY YAML 的 `reality-opts` 中添加 `support-x25519mlkem768: true`，保留原有 UUID、地址、端口、SNI、flow、公钥和 short-id，再重新加载配置。使用订阅或扩展脚本时，应在对应的持久化配置来源修改，避免下次更新覆盖。

新安装会生成修复后的 `node_output.txt`。仓库更新不会自动刷新旧文件；轻量 Xray 和无 Python 环境的 `shownode` 只是读取该文件，因此直接运行旧 `shownode` 不会重新生成它。**不要只为刷新 YAML 重跑安装器**：重跑会轮换所选协议的凭据。

sing-box 内核使用动态 Python `shownode` 时，可在下载并检查本修复版本的源码后，仅更新辅助脚本，再运行原来的 `shownode` 重新展示已验证节点（以下命令在源码目录执行，不运行安装器）：

```sh
# 仅适用于已安装动态 shownode 的 sing-box 环境；不是轻量 Xray 的静态打印命令。
install -m 700 tools/shownode.py /usr/local/libexec/vps-network-tools/shownode.py
shownode
```

这不会改服务端、已有客户端 JSON、注册表或旧 `node_output.txt`。如果提示缺少已验证的客户端设置，只能用原有客户端 JSON 经 `shownode --import INBOUND_TAG CLIENT_JSON [OUTBOUND_TAG]` 绑定正确入站后再导出；不要从服务端盲猜公网参数。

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

---

如需修改或二次开发脚本，请参阅 [开发与打包说明](docs/DEVELOPMENT.md)。
