#!/usr/bin/env bash
set -euo pipefail

red='\e[91m'
green='\e[92m'
yellow='\e[93m'
magenta='\e[95m'
cyan='\e[96m'
none='\e[0m'

error() {
  echo -e "\n${red}输入错误!${none}\n"
}

warn() {
  echo -e "\n${yellow}$1${none}\n"
}

pause() {
  read -rsp "$(echo -e "按 ${green}Enter 回车键${none} 继续....或按 ${red}Ctrl + C${none} 取消.")" -d $'\n'
  echo
}

require_root() {
  if [[ $EUID -ne 0 ]]; then
    echo -e "${red}请以 root 用户运行本脚本${none}"
    exit 1
  fi
}

require_apt() {
  if ! command -v apt-get >/dev/null 2>&1; then
    echo -e "${red}当前系统不支持 apt，请使用 Debian / Ubuntu 系统${none}"
    exit 1
  fi
}

banner() {
  echo -e "${cyan}Xray VLESS Reality 一键安装脚本 (改进版)${none}"
  echo "------------------------------------------------------------"
  echo -e "${yellow}本脚本仅在 Debian 10+ / Ubuntu 20.04+ 上测试通过。${none}"
  echo -e "如系统不符合，请 Ctrl+C 退出后手动参考配置。\n"
  echo -e "脚本思路参考: ${cyan}https://github.com/crazypeace/xray-vless-reality${none}"
  echo "------------------------------------------------------------"
}

detect_ip() {
  local interfaces
  interfaces=($(ls /sys/class/net/ | grep -E '^(eth|ens|eno|esp|enp|venet|vif)')) || true
  IPv4=""
  IPv6=""

  for i in "${interfaces[@]}"; do
    # 超时 2 秒，避免在没有 IPv6 时卡住
    local p4 p6
    p4=$(curl -4s --interface "$i" -m 2 https://www.cloudflare.com/cdn-cgi/trace | grep -oP 'ip=\K.*') || true
    p6=$(curl -6s --interface "$i" -m 2 https://www.cloudflare.com/cdn-cgi/trace | grep -oP 'ip=\K.*') || true
    [[ -n "$p4" ]] && IPv4="$p4"
    [[ -n "$p6" ]] && IPv6="$p6"
  done

  if [[ -z "${IPv4:-}" && -z "${IPv6:-}" ]]; then
    warn "无法自动获取公网 IP，请稍后在客户端中手动填写。\n脚本仍会继续运行。"
  fi
}

init_defaults() {
  # 默认 UUID 使用本地 /proc 随机源，不再把机器信息发到 uuidtools.com，避免隐私泄露
  default_uuid=$(cat /proc/sys/kernel/random/uuid)
  netstack=""
  port=""
  domain=""
  uuid=""
  private_key=""
  public_key=""
  shortid=""
  ip=""
}

parse_args() {
  # 支持：install.sh <netstack> [port] [domain] [UUID]
  if [[ $# -ge 1 ]]; then
    case "$1" in
      4)
        netstack=4
        ip="${IPv4:-}"
        ;;
      6)
        netstack=6
        ip="${IPv6:-}"
        ;;
      *)
        warn "netstack 参数只能为 4 或 6，将自动选择可用 IP"
        ;;
    esac
  fi

  if [[ $# -ge 2 ]]; then
    port="$2"
  fi

  if [[ $# -ge 3 ]]; then
    domain="$3"
  fi

  if [[ $# -ge 4 ]]; then
    uuid="$4"
  fi
}

print_summary_if_non_interactive() {
  if [[ -n "${netstack:-}" ]]; then
    echo -e "${yellow}已使用传入参数跳过部分交互:${none}"
    echo -e "  netstack = ${cyan}${netstack}${none}"
    [[ -n "${ip:-}" ]] && echo -e "  本机 IP = ${cyan}${ip}${none}"
    [[ -n "${port:-}" ]] && echo -e "  端口 (Port) = ${cyan}${port}${none}"
    [[ -n "${uuid:-}" ]] && echo -e "  用户 ID (UUID) = ${cyan}${uuid}${none}"
    [[ -n "${domain:-}" ]] && echo -e "  SNI = ${cyan}${domain}${none}"
    echo "------------------------------------------------------------"
  fi
}

install_deps() {
  pause
  apt-get update
  apt-get install -y curl sudo jq qrencode net-tools lsof
}

install_xray() {
  echo
  echo -e "${yellow}通过官方脚本安装 / 更新 Xray${none}"
  echo "------------------------------------------------------------"
  bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install
  bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install-geodata

  if ! command -v xray >/dev/null 2>&1; then
    echo -e "${red}Xray 安装失败，请检查网络或稍后重试${none}"
    exit 1
  fi
}

gen_keys_from_uuid() {
  # 使用 UUID 作为种子生成 x25519 私钥、公钥和默认 ShortID
  local seed tmp_key
  seed=$(echo -n "${uuid}" | md5sum | head -c 32 | base64 -w 0 | tr '+/' '-_' | tr -d '=')
  tmp_key=$(echo -n "${seed}" | xargs xray x25519 -i)
  default_private_key=$(echo "${tmp_key}" | awk '{print $2}')
  default_public_key=$(echo "${tmp_key}" | awk '{print $4}')
  default_shortid=$(echo -n "${uuid}" | sha1sum | head -c 16)
}

config_bbr() {
  echo
  echo -e "${yellow}开启 BBR 拥塞控制算法${none}"
  echo "------------------------------------------------------------"
  sed -i '/net.ipv4.tcp_congestion_control/d' /etc/sysctl.conf || true
  sed -i '/net.core.default_qdisc/d' /etc/sysctl.conf || true
  echo "net.ipv4.tcp_congestion_control = bbr" >> /etc/sysctl.conf
  echo "net.core.default_qdisc = fq" >> /etc/sysctl.conf
  sysctl -p >/dev/null 2>&1 || true
}

ask_netstack() {
  if [[ -n "${netstack:-}" ]]; then
    # 已经通过参数指定
    :
  else
    echo
    echo -e "如果你的 VPS 是 ${magenta}双栈 (同时有 IPv4 和 IPv6)${none}，请选择要使用的入站网络栈。"
    echo "如果不懂含义，可以直接回车使用自动选择。"
    read -rp "Input ${cyan}4${none} for IPv4, ${cyan}6${none} for IPv6: " netstack

    if [[ "${netstack}" == "4" ]]; then
      netstack=4
      ip="${IPv4:-}"
    elif [[ "${netstack}" == "6" ]]; then
      netstack=6
      ip="${IPv6:-}"
    else
      if [[ -n "${IPv4:-}" ]]; then
        netstack=4
        ip="${IPv4}"
      elif [[ -n "${IPv6:-}" ]]; then
        netstack=6
        ip="${IPv6}"
      else
        warn "没有检测到公网 IP，后续请在客户端中自行填写。"
        netstack=4
      fi
    fi
  fi
}

ask_port() {
  if [[ -z "${port:-}" ]]; then
    local default_port=443
    while :; do
      read -rp "请输入端口 [1-65535]，默认 ${default_port}: " port
      [[ -z "${port}" ]] && port=${default_port}
      case ${port} in
        [1-9]|[1-9][0-9]|[1-9][0-9][0-9]|[1-9][0-9][0-9][0-9]|[1-5][0-9][0-9][0-9][0-9]|6[0-4][0-9][0-9][0-9]|65[0-4][0-9][0-9]|655[0-2][0-9]|6553[0-5])
          echo
          echo -e "${yellow}端口 (Port) = ${cyan}${port}${none}"
          echo "------------------------------------------------------------"
          break
          ;;
        *)
          error
          ;;
      esac
    done
  fi
}

ask_uuid() {
  if [[ -z "${uuid:-}" ]]; then
    while :; do
      echo -e "请输入 ${yellow}UUID${none}"
      read -rp "(默认: ${default_uuid}): " uuid
      [[ -z "${uuid}" ]] && uuid="${default_uuid}"
      if [[ -z "$(echo -n "${uuid}" | sed -E 's/[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}//g')" ]]; then
        echo
        echo -e "${yellow}UUID = ${cyan}${uuid}${none}"
        echo "------------------------------------------------------------"
        break
      else
        error
      fi
    done
  fi
}

ask_keys() {
  if [[ -z "${private_key:-}" ]]; then
    gen_keys_from_uuid

    echo -e "请输入 ${yellow}x25519 Private Key${none} (留空则使用基于 UUID 的默认值)"
    read -rp "(默认 Private Key: ${default_private_key}): " private_key

    if [[ -z "${private_key}" ]]; then
      private_key="${default_private_key}"
      public_key="${default_public_key}"
    else
      local tmp_key
      tmp_key=$(echo -n "${private_key}" | xargs xray x25519 -i)
      private_key=$(echo "${tmp_key}" | awk '{print $2}')
      public_key=$(echo "${tmp_key}" | awk '{print $4}')
    fi

    echo
    echo -e "${yellow}私钥 (PrivateKey) = ${cyan}${private_key}${none}"
    echo -e "${yellow}公钥 (PublicKey)  = ${cyan}${public_key}${none}"
    echo "------------------------------------------------------------"
  fi
}

ask_shortid() {
  if [[ -z "${shortid:-}" ]]; then
    gen_keys_from_uuid
    shortid=""
    while :; do
      echo -e "请输入 ${yellow}ShortID${none} (长度 0-16 的偶数个十六进制字符，可留空使用默认)"
      read -rp "(默认 ShortID: ${default_shortid}): " shortid
      [[ -z "${shortid}" ]] && shortid="${default_shortid}"

      if [[ ${#shortid} -gt 16 ]]; then
        error
        continue
      elif [[ $(( ${#shortid} % 2 )) -ne 0 ]]; then
        error
        continue
      else
        echo
        echo -e "${yellow}ShortID = ${cyan}${shortid}${none}"
        echo "------------------------------------------------------------"
        break
      fi
    done
  fi
}

ask_domain() {
  if [[ -z "${domain:-}" ]]; then
    echo -e "请输入一个 ${magenta}合适的域名 (SNI)${none}，例如: learn.microsoft.com"
    read -rp "SNI 域名: " domain
    [[ -z "${domain}" ]] && domain="learn.microsoft.com"
    echo
    echo -e "${yellow}SNI = ${cyan}${domain}${none}"
    echo "------------------------------------------------------------"
  fi
}

write_config() {
  echo
  echo -e "${yellow}写入 /usr/local/etc/xray/config.json${none}"
  echo "------------------------------------------------------------"

  cat > /usr/local/etc/xray/config.json <<EOF
{
  "log": {
    "access": "/var/log/xray/access.log",
    "error": "/var/log/xray/error.log",
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "listen": "0.0.0.0",
      "port": ${port},
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${uuid}",
            "flow": "xtls-rprx-vision"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "${domain}:443",
          "xver": 0,
          "serverNames": ["${domain}"],
          "privateKey": "${private_key}",
          "shortIds": ["${shortid}"]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"]
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom",
      "tag": "direct"
    },
    {
      "protocol": "freedom",
      "settings": {
        "domainStrategy": "UseIPv4"
      },
      "tag": "force-ipv4"
    },
    {
      "protocol": "freedom",
      "settings": {
        "domainStrategy": "UseIPv6"
      },
      "tag": "force-ipv6"
    },
    {
      "protocol": "socks",
      "settings": {
        "servers": [
          {
            "address": "127.0.0.1",
            "port": 40000
          }
        ]
      },
      "tag": "socks5-warp"
    },
    {
      "protocol": "blackhole",
      "tag": "block"
    }
  ],
  "dns": {
    "servers": [
      "8.8.8.8",
      "1.1.1.1",
      "2001:4860:4860::8888",
      "2606:4700:4700::1111",
      "localhost"
    ]
  },
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      {
        "type": "field",
        "ip": ["geoip:private"],
        "outboundTag": "block"
      }
    ]
  }
}
EOF
}

restart_xray() {
  echo
  echo -e "${yellow}重启 Xray 服务${none}"
  echo "------------------------------------------------------------"
  if command -v systemctl >/dev/null 2>&1; then
    systemctl restart xray || service xray restart || true
  else
    service xray restart || true
  fi
}

print_result() {
  local fingerprint spiderx url ip_show
  fingerprint="random"
  spiderx=""

  # IPv6 地址需要方括号
  ip_show="${ip:-${IPv4:-${IPv6:-127.0.0.1}}}"
  if [[ "${netstack}" == "6" && -n "${ip_show}" ]]; then
    ip_show="[${ip_show}]"
  fi

  echo
  echo "---------- Xray 配置信息 -------------"
  echo -e "${green}--- 这是 VLESS Reality 服务器配置 ---${none}"
  echo -e "${yellow}地址 (Address)              = ${cyan}${ip_show}${none}"
  echo -e "${yellow}端口 (Port)                 = ${cyan}${port}${none}"
  echo -e "${yellow}用户 ID (UUID)             = ${cyan}${uuid}${none}"
  echo -e "${yellow}流控 (Flow)                 = ${cyan}xtls-rprx-vision${none}"
  echo -e "${yellow}加密 (Encryption)           = ${cyan}none${none}"
  echo -e "${yellow}传输协议 (Network)          = ${cyan}tcp${none}"
  echo -e "${yellow}伪装类型 (header type)      = ${cyan}none${none}"
  echo -e "${yellow}底层传输安全 (TLS / Reality) = ${cyan}reality${none}"
  echo -e "${yellow}SNI                         = ${cyan}${domain}${none}"
  echo -e "${yellow}指纹 (Fingerprint)          = ${cyan}${fingerprint}${none}"
  echo -e "${yellow}公钥 (PublicKey)            = ${cyan}${public_key}${none}"
  echo -e "${yellow}ShortId                     = ${cyan}${shortid}${none}"
  echo -e "${yellow}SpiderX                     = ${cyan}${spiderx}${none}"
  echo

  url="vless://${uuid}@${ip_show}:${port}?flow=xtls-rprx-vision&encryption=none&type=tcp&security=reality&sni=${domain}&fp=${fingerprint}&pbk=${public_key}&sid=${shortid}&spx=${spiderx}#VLESS_R_${ip_show}"

  echo "---------- VLESS Reality URL ----------"
  echo -e "${cyan}${url}${none}"
  echo

  if command -v qrencode >/dev/null 2>&1; then
    echo "以下两个二维码内容完全一致:"
    qrencode -t UTF8 "${url}"
    qrencode -t ANSI "${url}"
  else
    warn "系统未安装 qrencode，跳过二维码生成。"
  fi

  echo
  echo "节点信息保存在 ~/_vless_reality_url_ 中"
  {
    echo "${url}"
    echo
    echo "以下两个二维码内容完全一致:"
    if command -v qrencode >/dev/null 2>&1; then
      qrencode -t UTF8 "${url}"
      qrencode -t ANSI "${url}"
    fi
  } > "${HOME}/_vless_reality_url_"
}

install_warp_if_needed() {
  if [[ "${netstack}" == "6" ]]; then
    echo
    echo -e "${yellow}检测到为 IPv6 only VPS，如需访问 IPv4 站点，推荐使用 WARP 添加 IPv4 出站能力。${none}"
    read -rp "是否自动安装 WARP IPv4 出站? [Y/n]: " ans
    ans=${ans:-Y}
    if [[ "${ans}" =~ ^[Yy]$ ]]; then
      curl -fsSLo /tmp/warp-menu.sh https://gitlab.com/fscarmen/warp/-/raw/main/menu.sh
      chmod +x /tmp/warp-menu.sh
      yes "" | bash /tmp/warp-menu.sh 4 || warn "WARP 安装过程出现问题，请检查日志。"
      restart_xray
    fi
  elif [[ "${netstack}" == "4" ]]; then
    echo
    echo -e "${yellow}检测到为 IPv4 only VPS，如需更好的 Google / IPv6 访问体验，可考虑使用 WARP 添加 IPv6 出站能力。${none}"
    read -rp "是否自动安装 WARP IPv6 出站? [Y/n]: " ans
    ans=${ans:-Y}
    if [[ "${ans}" =~ ^[Yy]$ ]]; then
      curl -fsSLo /tmp/warp-menu.sh https://gitlab.com/fscarmen/warp/-/raw/main/menu.sh
      chmod +x /tmp/warp-menu.sh
      yes "" | bash /tmp/warp-menu.sh 6 || warn "WARP 安装过程出现问题，请检查日志。"
      restart_xray
    fi
  fi
}

main() {
  require_root
  require_apt
  banner
  detect_ip
  init_defaults
  parse_args "$@"
  print_summary_if_non_interactive
  install_deps
  install_xray
  config_bbr

  ask_netstack
  ask_port
  ask_uuid
  ask_keys
  ask_shortid
  ask_domain

  write_config
  restart_xray
  print_result
  install_warp_if_needed

  echo
  echo "---------- END -------------"
}

main "$@"
