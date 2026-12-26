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
- 云厂商安全组放行 TCP **80** 和 **443**(80 仅用于证书验证与续期)。
- 80 和 443 端口未被占用。

## 使用

```bash
git clone https://github.com/AI-QL/trojan-compose.git
cd trojan-compose
./setup.sh                      # 交互式
# 或
./setup.sh -d node.example.com -e you@example.com -y
```

脚本会依次:检查/安装 Docker、生成 `.env`(随机密码)、检查域名解析和端口占用、在 ufw 已启用时放行 80/443、拉取镜像并启动、最后输出 Clash Verge 配置(同时保存到 `clash.yaml`)。

也可以手动部署:`cp .env.example .env`,编辑后执行 `docker compose up -d`。

## 失败后重试

如果忘了配 DNS 或云安全组,脚本会停掉容器并退出。修复后直接重新运行 `./setup.sh`:`.env` 和密码会沿用,已有容器会被复用。

注意 Let's Encrypt 对同一域名每小时最多允许 5 次验证失败,不要在没修好之前反复重试。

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
