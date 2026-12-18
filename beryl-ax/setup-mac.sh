#!/bin/sh
# Run on a Mac connected to the second GL-MT3000.
set -eu
umask 077
die() { printf '%s\n' "$*" >&2; exit 1; }
ip=${1:-192.168.8.1}
mode=${2:-install}
case "$mode" in install|--check) ;; *) die "sh setup-mac.sh [LAN_IP] [--check]";; esac
case "$ip" in *[!0-9.]*|'') die 'Введите IPv4-адрес LAN без https:// и порта.';; esac
printf '%s\n' "$ip" | awk -F. 'NF!=4{exit 1} {for(i=1;i<=4;i++)if($i==""||$i>255||$i~/^0[0-9]/)exit 1}' || die 'Неверный IPv4.'
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
base=$(cd "$(dirname "$0")" && pwd)
file=install-openwrt25.sh
sha=263601444d1e38e83f38a5567e60851230a369f91313d7e4df86a90733d4fa3c
if [ -f "$base/$file" ]; then
 cp "$base/$file" "$tmp/$file"
else
 curl --proto '=https' --proto-redir '=https' --retry 2 -fsSL "https://raw.githubusercontent.com/kolynchek/UltimaVPNandFirewall/cf0c0365bc82620fcf1d679bcd341c35a680a9a2/beryl-ax/$file" -o "$tmp/$file"
fi
(cd "$tmp" && printf '%s  %s\n' "$sha" "$file" | shasum -a 256 -c -) || die 'Не совпадает SHA-256 установщика.'
mkdir -p "$HOME/.ssh"
remote() {
 ssh -o ConnectTimeout=12 -o ServerAliveInterval=20 -o StrictHostKeyChecking=ask \
 -o HostKeyAlias="beryl-second-$ip" -o UserKnownHostsFile=~/.ssh/known_hosts_beryl_second \
 -o ControlMaster=auto -o ControlPersist=30 -o ControlPath="$tmp/ssh" "root@$ip" "$@"
}
trap 'ssh -S "$tmp/ssh" -O exit "root@$ip" >/dev/null 2>&1 || :; rm -rf "$tmp"' EXIT
echo "Проверка второго Beryl по адресу $ip. Убедитесь, что Mac подключён именно к нему."
remote 'sh -s' <<'CHECK'
set -eu
fail() { echo "$*" >&2; exit 1; }
board=$(cat /tmp/sysinfo/board_name)
echo "$board"
case "$board" in glinet,mt3000-snand|glinet,gl-mt3000) ;; *) fail "Нужен GL-MT3000";; esac
. /etc/openwrt_release
echo "$DISTRIB_RELEASE"
case "$DISTRIB_RELEASE" in 25.12.*) ;; *) fail "Нужна ветка OpenWrt 25.12 с apk. См. README.md";; esac
command -v apk >/dev/null || fail "apk не найден"
[ "$(uci -q get network.lan.device)" = br-lan ] || fail "Проверьте мост LAN. Ожидается br-lan."
lan=$(uci get network.lan.ipaddr)
case "$lan" in */*) fail "Для этой версии нужен отдельный адрес LAN без /маски";; esac
df -h /overlay
ip -4 route show default | grep -q '^default' || fail "Сначала настройте интернет на Beryl"
if [ ! -e /etc/init.d/beryl ]; then
 if ip -4 rule show | grep -Eq '^700:|lookup 12345([[:space:]]|$)'; then fail "Конфликт правил маршрутизации"; fi
 if netstat -ln | grep -Eq ':(9443|12345)[[:space:]]'; then fail "Занят порт 9443 или 12345"; fi
fi
echo "Проверка завершена. LAN $lan"
CHECK
[ "$mode" = --check ] && exit 0
remote 'sh -s' < "$tmp/$file"
remote 'sh -s' <<'VERIFY'
set -eu
test -L /etc/rc.d/S99beryl
test ! -L /etc/rc.d/S21beryl
apk info -e beryl-vpn luci-app-beryl
ubus call beryl state | grep -E '"enabled"|"message"'
echo "Network → Kolynchek VPN"
echo "https://$(uci get network.lan.ipaddr):8443/cgi-bin/luci/admin/network/beryl"
VERIFY
