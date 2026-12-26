# trojan-compose

用 Docker Compose 一键部署 Trojan + TLS 服务端,包含自动签发/续期证书和 BBR 加速。

## 包含的服务

| 服务 | 作用 |
| --- | --- |
| `bbr` | 特权容器,把宿主机 TCP 拥塞控制设为 BBR(会修改宿主机内核参数) |
| `acme` | 用 acme.sh 通过 Let's Encrypt 签发 ec-384 证书,容器内定时自动续期 |
| `trojan` | Trojan 服务端(`trojangfw/trojan`),证书更新后自动重载 |

## 前提

- 一台 Linux 服务器(KVM 虚拟化;OpenVZ/LXC 无法修改 BBR)。
- 一个域名,A 记录已指向这台服务器的公网 IP。
- 云厂商安全组放行入站 TCP **80** 和 **`TROJAN_PORT`(默认 443)**,来源 `0.0.0.0/0`(80 仅用于证书验证与续期)。这一步必须自己在云控制台完成,脚本改不了。
- 80 和 443 端口未被占用。

## 使用

```bash
git clone https://github.com/AI-QL/trojan-compose.git
cd trojan-compose
./setup.sh                      # 交互式
# 或
./setup.sh -d node.example.com -e you@example.com -y
```

脚本会依次:检查/安装 Docker、生成 `.env`(随机密码)、检查域名解析和端口占用、在 ufw 已启用时放行 80/443、开启 BBR 并写入 `/etc/sysctl.d/99-bbr.conf`(开机仍生效)、拉取镜像并启动、输出 Clash Verge 配置(同时保存到 `clash.yaml`),最后输出 `trojan://` 导入链接和终端二维码(供 Shadowrocket 等手机客户端使用)。

也可以手动部署:`cp .env.example .env`,编辑后执行 `docker compose up -d`。

## 客户端配置

### Shadowrocket(小火箭,iOS)

Shadowrocket 原生支持 Trojan。`setup.sh` 部署完成后会在终端打印 `trojan://` 链接和二维码,有两种导入方式:

1. **扫码**:打开 Shadowrocket,点右上角扫描图标,扫描终端里的二维码。
2. **复制链接**:复制终端里的 `trojan://...` 链接,打开 Shadowrocket,它会提示从剪贴板添加节点。

也可以手动添加:点右上角 `+`,类型选 `Trojan`,填入 `.env` 中的域名、端口和密码,SNI(Peer Name)填同一个域名,"允许不安全"保持关闭。

链接格式:`trojan://<URL 编码的密码>@<域名>:<端口>?sni=<域名>#<备注>`。

注意:

- 链接和二维码里包含密码,不要截图外传。
- 终端需使用等宽字体且窗口足够大,否则二维码可能错位无法识别。
- 之后想再显示二维码,重新运行 `./setup.sh`(会沿用已有 `.env`),或手动执行 `qrencode -t ANSIUTF8 '<链接>'`。
- 脚本通过 apt、dnf、yum 或 apk 自动安装 `qrencode`;安装失败时只输出链接,不影响部署。
- 不建议把 `clash.yaml` 直接导入 Shadowrocket,它对 Clash 配置只能部分解析。

### Clash Verge(电脑)

把 `clash.yaml` 下载到本地(`scp 用户名@域名:/路径/clash.yaml ./`),在 Clash Verge 的"订阅"页新建 Local 配置并粘贴内容。

配置同时包含白名单和黑名单:

- 直连名单(`direct-self`、`direct-cn-services`)以及 `GEOIP,CN`:国内服务直连。
- `streaming` 规则集:海外流媒体走 `Streaming` 策略组,默认跟随 `PROXY`,可在界面单独切换。
- 其余流量走 `PROXY`。

规则自上而下匹配,国内服务规则必须放在 `streaming` 之前。增删域名直接编辑 `rule-providers` 下的 `payload`。

### 本地 HTTP / SOCKS5 代理

服务端只提供 Trojan 协议,不提供 HTTP 或 SOCKS5。需要这两种代理时,用 Clash 在本机开放:`clash.yaml` 里的 `mixed-port: 7897` 同时监听 HTTP 和 SOCKS5,两种协议共用这一个端口。

| 协议 | 地址 |
| --- | --- |
| HTTP | `http://127.0.0.1:7897` |
| SOCKS5 | `socks5://127.0.0.1:7897` |

终端、浏览器等不支持 Trojan 的软件填上面的地址即可。流量先经过 Clash 的分流规则,再通过 Trojan 连到服务器。

```bash
# 终端临时使用
export http_proxy=http://127.0.0.1:7897 https_proxy=http://127.0.0.1:7897
# 或者让 curl 走 SOCKS5
curl -x socks5h://127.0.0.1:7897 https://example.com
```

注意:

- `allow-lan: false` 表示只有本机能用。要让局域网内其他设备使用,改为 `true`,并把这些设备的代理地址换成本机局域网 IP。开启后同一网络内的人都能连,请只在可信网络中使用。
- 端口号被占用时,改 `mixed-port`;Clash Verge 的"设置"里也能修改。
- 不建议在服务器上另开 HTTP 或 SOCKS5 代理:它们没有加密,或只靠明文账号认证,暴露在公网容易被扫描滥用。

## 防火墙说明

流量要经过两层防火墙,两层都放行才能连通:

| 位置 | 谁来放行 |
| --- | --- |
| 服务器上的 ufw | `setup.sh` 自动处理。ufw 已启用时会执行 `ufw allow 80/tcp` 和 `ufw allow 443/tcp`;ufw 未启用时脚本不会动它,此时本机没有这层限制。 |
| 云厂商的安全组 | 用户自己在云控制台配置。它在服务器之外,脚本无法修改。 |

## 失败后重试

如果忘了配 DNS 或云安全组,脚本会输出日志、停掉容器并退出。修复后直接重新运行 `./setup.sh` 即可:

- `.env` 已存在,会沿用里面的域名和密码,Clash 里的密码不用改。
- 脚本会重新检查域名解析。如果已有容器在运行,80/443 被占用会被视为重复运行,不会报错。
- `docker compose up -d` 是幂等的,已有容器会被复用或重新创建。
- 只想让 acme 再试一次时,也可以直接执行 `docker compose up -d`。

注意事项:

- Let's Encrypt 对同一域名每小时最多允许 5 次验证失败。在修好之前不要反复重试;脚本失败时会停掉容器,就是为了避免 acme 在后台反复重试触发限流。
- 日志里出现 `too many failed authorizations` 说明已被限流,等一小时再运行。
- 域名解析刚修改时,本地和 Let's Encrypt 看到的记录可能暂时不一致。脚本提示"解析不一致"但你确认已改好时,等几分钟再运行。
- 脚本只处理服务器上的 ufw,不会修改云厂商安全组。启动前会临时监听 80 并从本机经公网 IP 探测(80 平时没有进程监听,签发/续期时才由 acme 占用),部署结束时再探测 `TROJAN_PORT`:连不上会提醒你放行,80 不通时会先询问是否继续;能连上只说明大概率没问题,因为部分云厂商的自检流量不经过安全组(见上方"防火墙说明")。

## 配置项(`.env`)

| 变量 | 说明 |
| --- | --- |
| `DOMAIN` | 域名,必填 |
| `PASSWORD` | Trojan 密码,必填 |
| `EMAIL` | 证书到期提醒邮箱,可选 |
| `TROJAN_PORT` | 监听端口,默认 443 |
| `ACME_SERVER` | 默认 `letsencrypt`;调试可用 `letsencrypt_test` 避免触发正式额度限制 |

## 日常操作

```bash
docker compose logs -f      # 查看日志
docker compose down         # 停止
docker compose pull && docker compose up -d   # 更新镜像
```

证书与 acme 数据保存在 `data/`,删除该目录会重新签发证书。

## 注意

- 使用 `network_mode: host`,无需配置端口映射。
- 如果主机上已有 systemd 版 trojan 或其他程序占用 80/443,请先停掉。
- `bbr` 服务使用 `privileged: true`,只在你信任的主机上使用。
- 密码和证书不要提交到 Git,`.gitignore` 已排除 `.env` 和 `data/`。
