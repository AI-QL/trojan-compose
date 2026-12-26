#!/usr/bin/env bash
# 一键部署 Trojan + TLS 服务端(docker compose)
# 用法: ./setup.sh [-d 域名] [-e 邮箱] [-p 密码] [-y]
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

DOMAIN="${DOMAIN:-}"; EMAIL="${EMAIL:-}"; PASSWORD="${PASSWORD:-}"; ASSUME_YES=0
while getopts "d:e:p:yh" opt; do
  case $opt in
    d) DOMAIN=$OPTARG ;;
    e) EMAIL=$OPTARG ;;
    p) PASSWORD=$OPTARG ;;
    y) ASSUME_YES=1 ;;
    *) sed -n '2,3p' "$0"; exit 0 ;;
  esac
done

info() { printf '\033[1;34m[*]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
# 醒目的分区标题:白字反色块,标明适用的客户端
banner() { printf '\n\033[1;97;44m %s \033[0m\n' "$*"; }
confirm() {
  [ "$ASSUME_YES" = 1 ] && return 0
  read -r -p "$1 [y/N] " a; [[ $a =~ ^[Yy]$ ]]
}
SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo"

# 1. Docker
if ! command -v docker >/dev/null; then
  warn "未检测到 Docker"
  confirm "是否用官方脚本 get.docker.com 安装 Docker?" || die "需要 Docker,已退出"
  curl -fsSL https://get.docker.com | $SUDO sh
fi
DC="docker compose"
if ! docker info >/dev/null 2>&1; then DC="$SUDO docker compose"; fi
$DC version >/dev/null 2>&1 || die "需要 Docker Compose v2.23.1 或更高版本"

# 2. 参数(已有 .env 则直接复用)
if [ -f .env ]; then
  info "发现已有 .env,沿用其中的配置"
  set -a; . ./.env; set +a
else
  [ -n "$DOMAIN" ] || read -r -p "域名(A 记录需已指向本机): " DOMAIN
  [ -n "$DOMAIN" ] || die "域名不能为空"
  if [ -z "$EMAIL" ] && [ "$ASSUME_YES" = 0 ]; then read -r -p "邮箱(可选,用于证书到期提醒): " EMAIL; fi
  [ -n "$PASSWORD" ] || PASSWORD=$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-24)
  umask 077
  cat > .env <<EOT
DOMAIN=$DOMAIN
EMAIL=$EMAIL
PASSWORD=$PASSWORD
TROJAN_PORT=443
ACME_SERVER=letsencrypt
EOT
  info "已生成 .env(权限 600)"
fi
TROJAN_PORT="${TROJAN_PORT:-443}"

# 3. 检查域名解析
PUBLIC_IP=$(curl -fsS -m 8 https://api.ipify.org 2>/dev/null || true)
DNS_IP=$(getent ahostsv4 "$DOMAIN" 2>/dev/null | awk 'NR==1{print $1}' || true)
if [ -n "$PUBLIC_IP" ] && [ "$DNS_IP" != "$PUBLIC_IP" ]; then
  warn "域名 $DOMAIN 解析到 '${DNS_IP:-无}',本机公网 IP 是 $PUBLIC_IP"
  confirm "解析不一致会导致证书签发失败,仍要继续吗?" || die "请先修改 DNS 解析"
fi

# 4. 检查端口占用
for p in 80 "$TROJAN_PORT"; do
  if [ -n "$($SUDO ss -ltnH "sport = :$p" || true)" ]; then
    $SUDO ss -ltnp "sport = :$p" || true
    if [ -n "$($DC ps -q 2>/dev/null || true)" ]; then
      info "端口 $p 被本项目的容器占用,视为重复运行"
    else
      die "端口 $p 已被占用。如果是旧的 systemd trojan,请先: sudo systemctl disable --now trojan"
    fi
  fi
done

# 5. 防火墙(仅在 ufw 已启用时放行)
if command -v ufw >/dev/null && [ -n "$($SUDO ufw status | grep "Status: active" || true)" ]; then
  info "ufw 已启用,放行 80/tcp 与 $TROJAN_PORT/tcp"
  $SUDO ufw allow 80/tcp >/dev/null
  $SUDO ufw allow "$TROJAN_PORT"/tcp >/dev/null
else
  info "ufw 未启用,本机防火墙不会拦截 80/$TROJAN_PORT,无需配置"
fi

# 5.2 开启 BBR 并持久化(写入 /etc/sysctl.d,重复运行结果相同,不会像追加 sysctl.conf 那样产生重复行)
# compose 里的 bbr 容器只在运行时设置,不保证重启后的状态,这里写入配置文件让它开机即生效
if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || $SUDO modprobe tcp_bbr 2>/dev/null; then
  printf 'net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n' | $SUDO tee /etc/sysctl.d/99-bbr.conf >/dev/null
  if $SUDO sysctl -p /etc/sysctl.d/99-bbr.conf >/dev/null 2>&1; then
    info "已开启 BBR 并写入 /etc/sysctl.d/99-bbr.conf(重启后仍生效)"
  else
    warn "写入了 BBR 配置,但当前无法应用(容器虚拟化如 OpenVZ/LXC 不支持修改内核参数)"
  fi
else
  warn "当前内核不支持 BBR,已跳过"
fi

# 5.5 签发前探测 80:证书签发(及续期)由 Let's Encrypt 从公网访问 80,不通会白白消耗失败次数
# 80 平时没有进程监听,这里临时监听一下再探测。注意:部分云厂商从本机访问自己的公网 IP 不经过安全组,
# 所以"通"只是大概率没问题;"不通"则基本是安全组或本机防火墙拦了。
tcp_probe() { timeout 5 bash -c "exec 3<>/dev/tcp/$1/$2" >/dev/null 2>&1; }
if [ -n "$PUBLIC_IP" ]; then
  LISTENER=""
  if [ -z "$($SUDO ss -ltnH "sport = :80" || true)" ]; then
    if command -v python3 >/dev/null; then
      $SUDO python3 -c 'import socket,time
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
s.bind(("0.0.0.0",80)); s.listen(8); s.settimeout(1); end=time.time()+15
while time.time()<end:
    try: s.accept()[0].close()
    except socket.timeout: pass' &
      LISTENER=$!
      sleep 1
    else
      warn "未安装 python3,跳过 TCP 80 探测"
    fi
  fi
  if [ -n "$($SUDO ss -ltnH "sport = :80" || true)" ]; then
    if tcp_probe "$PUBLIC_IP" 80; then
      info "TCP 80 经公网 IP 自检可连通(证书签发/续期需要它)"
    else
      warn "从本机经公网 IP $PUBLIC_IP 无法连接 TCP 80。证书签发需要从公网访问 80,请检查云安全组入站 TCP 80(来源 0.0.0.0/0)"
      [ -z "$LISTENER" ] || { $SUDO kill "$LISTENER" 2>/dev/null || true; wait "$LISTENER" 2>/dev/null || true; }
      confirm "80 端口自检不通,继续签发可能失败并消耗 Let's Encrypt 失败次数,仍要继续吗?" || die "请先放行 TCP 80 后重新运行"
      LISTENER=""
    fi
  fi
  [ -z "$LISTENER" ] || { $SUDO kill "$LISTENER" 2>/dev/null || true; wait "$LISTENER" 2>/dev/null || true; }
fi

# 6. 启动
info "拉取镜像并启动"
$DC pull
if ! $DC up -d; then
  $DC logs --tail 40 acme || true
  # 停掉容器,避免 acme 反复失败重试触发 Let's Encrypt 的失败次数限制
  $DC stop
  die "启动失败(多半是域名解析或 80 端口/安全组未放行)。修复后重新运行 ./setup.sh 即可"
fi

info "等待证书签发与 trojan 启动(最长 3 分钟)"
for _ in $(seq 1 36); do
  state=$($DC ps --format '{{.Service}} {{.State}}' | awk '$1=="trojan"{print $2}')
  [ "$state" = "running" ] && break
  sleep 5
done
[ "${state:-}" = "running" ] || { $DC logs --tail 40 acme trojan; die "启动失败,请检查上方日志"; }

# 7. 输出 Clash 配置
umask 077
cat > clash.yaml <<EOT
mixed-port: 7897
allow-lan: false
mode: rule
log-level: info

proxies:
  - name: trojan-node
    type: trojan
    server: $DOMAIN
    port: $TROJAN_PORT
    password: $PASSWORD
    sni: $DOMAIN
    udp: true
    skip-cert-verify: false

proxy-groups:
  - name: PROXY
    type: select
    proxies:
      - trojan-node
      - DIRECT

  - name: Streaming
    type: select
    proxies:
      - PROXY
      - trojan-node
      - DIRECT

rule-providers:
  direct-self:
    type: inline
    behavior: domain
    payload:
      - "+.$DOMAIN"

  direct-cn-services:
    type: inline
    behavior: domain
    payload:
      - "+.tencent.com"
      - "+.deepseek.com"
      - "+.qq.com"
      - "+.baidu.com"
      - "+.aliyun.com"
      - "+.bilibili.com"
      - "+.bilivideo.com"
      - "+.biliapi.net"
      - "+.iqiyi.com"
      - "+.youku.com"
      - "+.mgtv.com"

  streaming:
    type: inline
    behavior: domain
    payload:
      - "+.netflix.com"
      - "+.nflxvideo.net"
      - "+.nflximg.net"
      - "+.nflxso.net"
      - "+.disneyplus.com"
      - "+.disney-plus.net"
      - "+.dssott.com"
      - "+.hbomax.com"
      - "+.max.com"
      - "+.hulu.com"
      - "+.huluim.com"
      - "+.primevideo.com"
      - "+.aiv-cdn.net"
      - "+.youtube.com"
      - "+.googlevideo.com"
      - "+.ytimg.com"

# 规则自上而下,首条匹配生效
rules:
  # 1) 自建域名直连
  - RULE-SET,direct-self,DIRECT
  # 2) 国内服务/流媒体直连(必须先于 streaming)
  - RULE-SET,direct-cn-services,DIRECT
  # 3) 海外流媒体走 Streaming 组
  - RULE-SET,streaming,Streaming
  # 4) 局域网、国内 IP 直连
  - GEOIP,LAN,DIRECT
  - GEOIP,CN,DIRECT
  # 5) 其余走代理
  - MATCH,PROXY
EOT

banner "💻 电脑端 · Clash Verge"
info "部署完成。Clash Verge 配置已保存到 $PWD/clash.yaml:"
echo "------------------------------------------------------------"
cat clash.yaml
echo "------------------------------------------------------------"
banner "💻 电脑端 · Clash Verge(配置在上方,也保存在 $PWD/clash.yaml)"
info "把 clash.yaml 下载到本地: scp 用户名@$DOMAIN:$PWD/clash.yaml ./  ,在 Clash Verge「订阅」页新建 Local 配置并粘贴内容"

# 7.5 生成 Shadowrocket 等客户端可扫码导入的 trojan:// 链接,并在终端显示二维码
urlencode() {
  local LC_ALL=C
  local s=$1 i c out=""
  for ((i=0; i<${#s}; i++)); do
    c=${s:i:1}
    case $c in [A-Za-z0-9._~-]) out+=$c ;; *) out+=$(printf '%%%02X' "'$c") ;; esac
  done
  printf '%s' "$out"
}
TROJAN_URI="trojan://$(urlencode "$PASSWORD")@$DOMAIN:$TROJAN_PORT?sni=$DOMAIN#$(urlencode "trojan-$DOMAIN")"
if ! command -v qrencode >/dev/null; then
  if command -v apt-get >/dev/null; then
    info "安装 qrencode 以便在终端显示二维码"
    $SUDO apt-get install -y qrencode >/dev/null 2>&1 || true
  elif command -v dnf >/dev/null; then
    $SUDO dnf install -y qrencode >/dev/null 2>&1 || true
  elif command -v yum >/dev/null; then
    $SUDO yum install -y qrencode >/dev/null 2>&1 || true
  elif command -v apk >/dev/null; then
    $SUDO apk add qrencode >/dev/null 2>&1 || true
  fi
fi
banner "📱 手机端 · Shadowrocket(小火箭)等"
info "Shadowrocket 导入链接(含密码,请勿外传):"
echo "$TROJAN_URI"
if command -v qrencode >/dev/null; then
  info "用 Shadowrocket 扫描下方二维码添加节点:"
  qrencode -t ANSIUTF8 -m 2 "$TROJAN_URI"
else
  warn "未能安装 qrencode,无法显示二维码。可手动安装后执行: qrencode -t ANSIUTF8 '<上面的链接>'"
fi

# 8. 连通性自检(从本机访问自己的公网 IP;80 已在启动前探测)
if [ -n "$PUBLIC_IP" ]; then
  if tcp_probe "$PUBLIC_IP" "$TROJAN_PORT"; then
    info "TCP $TROJAN_PORT 经公网 IP 自检可连通(自检可能不经过安全组,若客户端仍连不上,请核对云安全组入站规则)"
  else
    warn "从本机经公网 IP $PUBLIC_IP 无法连接 TCP $TROJAN_PORT。请在云控制台安全组放行入站 TCP $TROJAN_PORT(来源 0.0.0.0/0)"
  fi
else
  warn "未能获取本机公网 IP,无法自检,请在云控制台确认安全组已放行 TCP 80 和 $TROJAN_PORT"
fi
info "查看日志: $DC logs -f    停止: $DC down"
