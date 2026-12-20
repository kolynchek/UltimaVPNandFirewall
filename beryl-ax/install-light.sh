#!/bin/sh
# Kolynchek VPN | OpenWrt 24.10 (opkg) and 25.12 (apk)
set -eu
umask 077
die() { echo "$*" >&2; exit 1; }
mode=install
edition=
force=0
compact=0
with_ts=0
with_nas=0
for arg in "$@"; do
 case "$arg" in
  --with-nas) with_nas=1 ;;
  --with-tailscale) with_ts=1 ;;
  --full|--light) [ -z "$edition" ] || die 'Выберите только один вариант.'; edition=$arg ;;
  --force) force=1 ;;
  --check|--verify|--build-only) mode=$arg ;;
  install) : ;;
  -h|--help) echo 'sh install-openwrt25.sh [--check | --verify | --build-only] [--force] [--light|--full] [--with-tailscale] [--with-nas]'; exit 0 ;;
  *) die "Неизвестный параметр $arg" ;;
 esac
done
[ "$(id -u)" = 0 ] || die 'Войдите на роутер как root.'
[ -r /etc/openwrt_release ] || die 'Для установки требуется OpenWrt.'
build=light
[ "$edition" != --full ] || die 'Для полной версии запустите install-openwrt25.sh'
[ "$with_nas" = 0 ] || die 'В Light нет службы NAS'

board=$(cat /tmp/sysinfo/board_name 2>/dev/null || echo unknown)
release=$(sed -n "s/^DISTRIB_RELEASE=//p" /etc/openwrt_release | tr -d "\042\047")
echo "Устройство $board, OpenWrt $release"
compat() {
 if [ "$force" = 1 ]; then echo "Внимание: $1. Продолжаю с --force." >&2
 else die "$1. Для принудительной установки добавьте --force."; fi
}
case "$board" in
 cudy,tr3000-v1)
  model='Cudy TR3000 V1'
  case "$release" in
   25.12.*) case "${release#25.12.}" in ''|*[!0-9]*) die 'Cudy: требуется стабильная 25.12.x' ;; esac ;;
   *) die 'Cudy: требуется OpenWrt 25.12.x' ;;
  esac
  compact=1
  echo 'Cudy Lite · NAS и Tailscale по запросу, существующие пакеты сохраняются'
  ;;
 glinet,mt3000-snand|glinet,gl-mt3000|glinet,mt3000) model='Beryl AX (GL-MT3000)' ;;
 glinet,gl-mt3600be) model='Beryl 7 (GL-MT3600BE)' ;;
 *) model='OpenWrt'; compat 'Модель не проверена на совместимость' ;;
esac
if [ "$with_ts" = 1 ] && [ "$compact" != 1 ]; then die '--with-tailscale применяется только на Cudy'; fi
echo "Модель: $model"
pm=apk
python_deps=python3
case "$board:$release" in
 glinet,mt3000-snand:25.12.*|glinet,gl-mt3000:25.12.*|glinet,mt3000:25.12.*)
  python_deps='python3-light python3-codecs python3-decimal python3-logging python3-lzma python3-openssl python3-urllib python3-uuid' ;;
esac
case "$release" in
 24.10.*)
  [ "$model" = 'Beryl AX (GL-MT3000)' ] || compat 'Ветка 24.10 проверялась только для Beryl AX'
  case "${release#24.10.}" in ''|*[!0-9]*) compat 'Нужен стабильный выпуск 24.10.x' ;; esac
  pm=opkg ;;
 25.12.*) ;;
 25.12-SNAPSHOT) [ "$board" = glinet,gl-mt3600be ] || compat 'SNAPSHOT вне проверенных моделей' ;;
 *) compat 'Версия вне поддерживаемых веток OpenWrt 24.10 и 25.12' ;;
esac
command -v "$pm" >/dev/null || die "Для OpenWrt $release нужен $pm."
echo "Пакетный менеджер: $pm"
installed() {
 if [ "$pm" = opkg ]; then
  opkg status "$1" 2>/dev/null | grep -q '^Status: .* installed$'
 else apk info -e "$1" >/dev/null 2>&1; fi
}
if [ "$mode" = --verify ]; then
 /etc/init.d/beryl enabled || die 'Автозапуск VPN не включён или пакет отсутствует.'
 for pkg in beryl-vpn luci-app-beryl; do installed "$pkg" || die "Отсутствует пакет $pkg"; done
 python3 -B - <<'VERIFY'
import json,subprocess,sys
try:
    state=json.loads(subprocess.check_output(['ubus','call','beryl','state'],timeout=20))
    if type(state.get('enabled'))!=bool:raise ValueError()
except Exception:sys.exit('Панель VPN не отвечает.')
print('Пакеты, автозапуск и панель OK',state.get('update',{}).get('version',''))
if not state['enabled']:
    print('VPN выключен в настройках. Туннель не проверялся.')
    sys.exit(0)
if not state.get('ready'):sys.exit('Туннель пока не готов. Проверьте этапы запуска в LuCI.')
sys.path.insert(0,'/usr/libexec')
import beryl_diag as diag
failed=False
for title,fn in [('Xray',diag.xray),('TPROXY',diag.routing),('Quad9 DoH',diag.dnsroute),('HTTPS',lambda:diag.internet(True)),('IPv6',diag.ipv6)]:
    try:ok=fn()[0] is True
    except Exception:ok=False
    print(title,'OK' if ok else 'не подтверждено')
    failed |= not ok
sys.exit(int(failed))
VERIFY
 exit 0
fi
cudy_space() {
 space=$(df -k /overlay | awk 'END {print $4}')
 [ "${space:-0}" -ge "$1" ] || die "Cudy: требуется $1 КиБ в /overlay, доступно ${space:-0} КиБ."
}
cudy_prepare() {
 # The stock APK client verifies the repository index and packages. Only
 # extract the two executables to tmpfs, without package hooks on the host.
 [ ! -e /etc/init.d/cudy-vpn-bin ] || return 0
 apk update
 stage=$(mktemp -d /tmp/kol-cudy.XXXXXX)
 trap 'rm -rf "$stage"' EXIT
 root="$stage/root"
 mkdir -p "$root/etc" "$root/lib/apk/db" "$root/var/cache"
 cp -a /etc/apk "$root/etc/"
 cp /lib/apk/db/installed "$root/lib/apk/db/"
 cp -a /var/cache/apk "$root/var/cache/"
 apk --root "$root" --no-scripts add xray-core dnscrypt-proxy2
 for file in /usr/bin/xray /usr/sbin/dnscrypt-proxy; do
  [ -x "$root$file" ] && [ ! -L "$root$file" ] || die "Cudy: нет $file в пакете"
  xz -T1 -5 -c "$root$file" >"$stage/${file##*/}.xz"
  xz -t "$stage/${file##*/}.xz"
 done
 size=$(du -k "$stage"/*.xz | awk '{n+=$1} END{print n}')
 cudy_space "$((10240 + size))"
 mkdir -p /usr/lib/cudy-vpn
 cp "$stage"/*.xz /usr/lib/cudy-vpn/
 cat >"$stage/cudy-vpn-bin" <<'CUDY_INIT'
#!/bin/sh /etc/rc.common
START=17
start() {
 local n d=/tmp/cudy-vpn-bin
 umask 077
 mkdir -p "$d" || return 1
 [ ! -L "$d" ] && [ -O "$d" ] || return 1
 chmod 700 "$d" || return 1
 for n in xray dnscrypt-proxy; do
  [ -x "$d/$n" ] && continue
  xz -dc "/usr/lib/cudy-vpn/$n.xz" >"$d/$n.new" || return 1
  chmod 755 "$d/$n.new" && mv "$d/$n.new" "$d/$n" || return 1
 done
}
CUDY_INIT
 chmod 755 "$stage/cudy-vpn-bin"
 cp "$stage/cudy-vpn-bin" /etc/init.d/cudy-vpn-bin
 /etc/init.d/cudy-vpn-bin start
 for file in /usr/bin/xray /usr/sbin/dnscrypt-proxy; do
  cmp "$root$file" "/tmp/cudy-vpn-bin/${file##*/}"
  ln -s "/tmp/cudy-vpn-bin/${file##*/}" "$file"
 done
 /etc/init.d/cudy-vpn-bin enable
 rm -rf "$stage"
 trap - EXIT
}
lan=br-lan
if [ "$mode" != --build-only ]; then
 for cmd in uci ubus jsonfilter ip netstat; do command -v "$cmd" >/dev/null || die "Нет команды $cmd"; done
 lan=$(ubus call network.interface.lan status | jsonfilter -e '@.l3_device') || die 'Не удалось определить интерфейс LAN.'
 case "$lan" in ''|lo|*[!a-zA-Z0-9._-]*) die 'Нет подходящего интерфейса LAN.' ;; esac
 [ -d "/sys/class/net/$lan" ] || die 'Интерфейс LAN не найден.'
 [ "$lan" = br-lan ] || compat "Вместо br-lan используется $lan"
 ip=$(uci -q get network.lan.ipaddr | cut -d/ -f1)
 case "$ip" in ''|*[!0-9.]*) die 'Нужен IPv4-адрес network.lan.ipaddr.' ;; esac
 ip -4 addr show dev "$lan" | grep -Fq "inet $ip/" || die 'Адрес LAN не совпадает с активным.'
 ip -4 route show default | grep -q '^default' || die 'Сначала подключите роутер к интернету.'
 if [ ! -x /etc/init.d/beryl-doh ] && netstat -ln | grep -Eq ':(15353|15354)[[:space:]]'; then die 'Порты DNS 15353 или 15354 уже заняты.'; fi
 if [ ! -x /etc/init.d/beryl ]; then
  if ip -4 rule show | grep -Eq '^700:|lookup 12345([[:space:]]|$)'; then die 'Занято правило 700 или таблица 12345.'; fi
  if netstat -ln | grep -Eq ':(9443|10085|10809|12345)[[:space:]]'; then die 'Занят один из портов 9443, 10085, 10809, 12345.'; fi
 fi
 if [ "$compact" = 1 ]; then
  available=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
  if [ -e /etc/init.d/cudy-vpn-bin ]; then
   [ -x /usr/bin/xray ] && [ -x /usr/sbin/dnscrypt-proxy ] && /etc/init.d/cudy-vpn-bin enabled || die 'Cudy: проверьте службу cudy-vpn-bin'
   for n in xray dnscrypt-proxy; do
    [ ! -s "/usr/lib/cudy-vpn/$n.xz" ] || continue
    image="/usr/lib/cudy-vpn/$n.sqfs"
    [ -s "$image" ] && [ -s "$image.sha256" ] && command -v unsquashfs >/dev/null && grep -q 'Kolynchek Cudy dual loader' /etc/init.d/cudy-vpn-bin || die "Cudy: отсутствует архив или загрузчик $n"
    [ "$(sha256sum "$image" | cut -d' ' -f1)" = "$(cat "$image.sha256")" ] || die "Cudy: повреждён образ $n"
   done
   cudy_space 6144
   [ "${available:-0}" -ge 65536 ] || die 'Cudy: требуется 64 МиБ свободной ОЗУ'
  else
   for file in /usr/bin/xray /usr/sbin/dnscrypt-proxy; do
    [ ! -e "$file" ] && [ ! -L "$file" ] || die "Cudy: уже установлен $file, замена отменена"
   done
   cudy_space 40000
   [ "${available:-0}" -ge 270000 ] || die 'Cudy: требуется 270000 КиБ свободной ОЗУ'
  fi
 fi
 echo "LAN $lan ($ip). Проверка пройдена."
 [ "$mode" != --check ] || exit 0
 deps="$python_deps xray-core dnscrypt-proxy2 curl ca-bundle openssl-util ip-full kmod-nft-tproxy firewall4 luci-base luci-mod-admin-full luci-theme-bootstrap rpcd-mod-file"
 if [ "$compact" = 1 ]; then deps=$(echo "$deps" | sed 's/xray-core dnscrypt-proxy2/xz/'); fi
 if [ "$build" = full ] && { [ "$compact" != 1 ] || [ "$with_nas" = 1 ] || [ -s /etc/beryl/nas.json ]; }; then
  deps="$deps openssh-client openssh-keygen openssh-sftp-client"
 fi
 if [ "$pm" = opkg ] && [ ! -f /usr/share/zoneinfo/Europe/Moscow ]; then deps="$deps zoneinfo-europe"; fi
 missing=''
 for dep in $deps; do
  installed "$dep" || missing="$missing $dep"
 done
 if [ -n "$missing" ]; then
  echo "Установка зависимостей:$missing"
  if [ "$pm" = opkg ]; then
   opkg update
   opkg --noaction install $missing
   opkg install $missing
   for dep in $missing; do installed "$dep" || die "Не установлен $dep"; done
  else
   apk update
   apk add $missing
  fi
 fi
 if [ "$compact" = 1 ]; then cudy_prepare; fi

fi
command -v python3 >/dev/null || die 'Не найден Python 3.'
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/."
cat > "$W/apk-builder.py" <<'BERYL_FILE'
"""Build IPK or APK v2 archives on the router from the embedded source trees."""
import gzip, hashlib, io, pathlib, sys, tarfile
base=pathlib.Path(sys.argv[1])
ipk=sys.argv[2:3]==['opkg']
compact=sys.argv[3:4]==['1'] and not ipk
python_deps=sys.argv[4] if not ipk and len(sys.argv)>4 else 'python3'
version='3.2.7-r2'
def archive(items):
    buf=io.BytesIO()
    with tarfile.open(fileobj=buf,mode='w',format=tarfile.USTAR_FORMAT) as tar:
        for name,raw in items.items():
            meta=tarfile.TarInfo('./'+name)
            meta.size=len(raw)
            tar.addfile(meta,io.BytesIO(raw))
    return gzip.compress(buf.getvalue(),mtime=0)

def build(name,tree,deps):
    if compact:deps=deps.replace('xray-core dnscrypt-proxy2','xz')
    root=base/tree
    files=[p for p in sorted(root.rglob('*')) if p.is_file() and p.suffix != '.pyc']
    data=io.BytesIO()
    with tarfile.open(fileobj=data, mode='w',format=tarfile.USTAR_FORMAT if ipk else tarfile.PAX_FORMAT) as tar:
        dirs={p.parent for p in files}
        if ipk:dirs={p for p in root.rglob("*") if p.is_dir() and p.name!="__pycache__"}
        for directory in sorted(dirs):
            meta=tarfile.TarInfo(("./" if ipk else "")+str(directory.relative_to(root))+'/')
            meta.type=tarfile.DIRTYPE
            meta.mode=0o755
            tar.addfile(meta)
        for f in files:
            meta=tar.gettarinfo(str(f),('./' if ipk else '')+str(f.relative_to(root)))
            meta.uid=meta.gid=0
            meta.uname=meta.gname='root'
            meta.mode=0o755 if f.name in ['beryl-core','beryl','beryl-fw','beryl-doh','beryl-guard'] and f.suffix=='' else 0o644
            if ipk:meta.mtime=0
            else:meta.pax_headers={'APK-TOOLS.checksum.SHA1':hashlib.sha1(f.read_bytes()).hexdigest()}
            with f.open('rb') as src: tar.addfile(meta,src)
    payload=gzip.compress(data.getvalue(),mtime=0)
    if ipk:
        control=f"""Package: {name}
Version: {version}
Architecture: all
Maintainer: Kolynchek
Section: net
Depends: {', '.join(deps.split())}
Installed-Size: {sum(f.stat().st_size for f in files)}
Description: Kolynchek VPN for OpenWrt
"""
        (base/f'{name}_{version}_all.ipk').write_bytes(archive({'debian-binary':b'2.0\n','control.tar.gz':archive({'control':control.encode()}),'data.tar.gz':payload}))
        return
    info=f"""pkgname = {name}
pkgver = 3.2.7-r2
pkgdesc = Kolynchek VPN for OpenWrt 25
arch = noarch
license = custom
size = {sum((f.stat().st_size+4095)//4096*4096 for f in files)}
"""
    for dep in deps.split(): info+=f'depend = {dep}\n'
    info+='datahash = '+hashlib.sha256(payload).hexdigest()+'\n'
    buf=io.BytesIO()
    with tarfile.open(fileobj=buf,mode='w',format=tarfile.USTAR_FORMAT) as tar:
        meta=tarfile.TarInfo('.PKGINFO')
        meta.size=len(info.encode())
        tar.addfile(meta,io.BytesIO(info.encode()))
        end=buf.tell()
    (base/(name+'-3.2.7-r2.apk')).write_bytes(gzip.compress(buf.getvalue()[:end],mtime=0)+payload)
build('beryl-vpn','root',python_deps+' xray-core dnscrypt-proxy2 curl ca-bundle openssl-util ip-full firewall4 kmod-nft-tproxy')
build('luci-app-beryl','luci','beryl-vpn luci-base')
BERYL_FILE
mkdir -p "$W/root/etc/init.d"
cat > "$W/root/etc/init.d/beryl" <<'BERYL_FILE'
#!/bin/sh /etc/rc.common
START=99
STOP=10
start() {
 /etc/init.d/beryl-doh start
 start-stop-daemon -S -b -m -p /var/run/beryl.pid -x /usr/bin/python3 -- -B /usr/libexec/beryl-panel.py
}
stop() {
 # Keep the encrypted resolvers and dnsmasq's no-resolv file across upgrades.
 if [ "${1:-}" != upgrade ]; then
  /etc/init.d/beryl-doh stop 2>/dev/null || :
 fi
 start-stop-daemon -K -p /var/run/beryl.pid
 sleep 2
 /usr/libexec/beryl-fw stop
}
BERYL_FILE
mkdir -p "$W/root/etc/init.d"
cat > "$W/root/etc/init.d/beryl-doh" <<'BERYL_FILE'
#!/bin/sh /etc/rc.common
USE_PROCD=1
start_service() {
 for name in bootstrap doh; do
  procd_open_instance "$name"
  procd_set_param env GOGC=55 GOMEMLIMIT=20MiB
  procd_set_param command /usr/sbin/dnscrypt-proxy -config "/usr/libexec/beryl-$name.toml"
  procd_set_param respawn 3600 10 0
  procd_close_instance
 done
 procd_open_instance policy
 procd_set_param command /usr/bin/python3 -B /usr/libexec/beryl_dns.py
 procd_set_param respawn 3600 5 0
 procd_close_instance
}
stop_service() {
 if [ -f /tmp/dnsmasq.d/beryl-doh.conf ]; then
  rm -f /tmp/dnsmasq.d/beryl-doh.conf
  /etc/init.d/dnsmasq restart
 fi
}
BERYL_FILE
mkdir -p "$W/root/etc/init.d"
cat > "$W/root/etc/init.d/beryl-guard" <<'BERYL_FILE'
#!/bin/sh /etc/rc.common
# Never wait for WAN or start VPN here.
START=18
start() {
 [ -f /etc/beryl/protection.json ] || return 0
 [ "$(jsonfilter -i /etc/beryl/protection.json -e '@.mode' 2>/dev/null)" = strict ] || return 0
 [ "$(jsonfilter -i /etc/beryl/settings -e '@.enabled' 2>/dev/null)" != false ] || return 0
 /usr/libexec/beryl-fw lock || { logger -t beryl 'Cannot install early LAN guard'; return 1; }
 if [ "$(cat /tmp/sysinfo/board_name)" = cudy,tr3000-v1 ]; then
  # The policy service takes over the same file when the tunnel is ready.
  mkdir -p /tmp/dnsmasq.d || return 1
  if [ ! -s /tmp/dnsmasq.d/beryl-doh.conf ]; then
   printf '%s\n' no-resolv 'server=127.0.0.1#15353' >/tmp/dnsmasq.d/.beryl-early &&
    mv /tmp/dnsmasq.d/.beryl-early /tmp/dnsmasq.d/beryl-doh.conf || return 1
  fi
 fi
}
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl-bootstrap.toml" <<'BERYL_FILE'
server_names = ['quad-a','quad-b']
listen_addresses = ['127.0.0.1:15353']
force_tcp = true
ignore_system_dns = true
netprobe_timeout = 0
bootstrap_resolvers = []
timeout = 4500
cache = false
[static]
[static.'quad-a']
stamp = 'sdns://AgAAAAAAAAAABzkuOS45LjkADWRucy5xdWFkOS5uZXQKL2Rucy1xdWVyeQ'
[static.'quad-b']
stamp = 'sdns://AgAAAAAAAAAADzE0OS4xMTIuMTEyLjExMgANZG5zLnF1YWQ5Lm5ldAovZG5zLXF1ZXJ5'
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl-doh.toml" <<'BERYL_FILE'
server_names = ['quad-a','quad-b']
listen_addresses = ['127.0.0.1:15354']
proxy = 'socks5://127.0.0.1:10809'
force_tcp = true
ignore_system_dns = true
netprobe_timeout = 0
bootstrap_resolvers = []
timeout = 4500
cache = false
[static]
[static.'quad-a']
stamp = 'sdns://AgAAAAAAAAAABzkuOS45LjkADWRucy5xdWFkOS5uZXQKL2Rucy1xdWVyeQ'
[static.'quad-b']
stamp = 'sdns://AgAAAAAAAAAADzE0OS4xMTIuMTEyLjExMgANZG5zLnF1YWQ5Lm5ldAovZG5zLXF1ZXJ5'
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl-fw" <<'BERYL_FILE'
#!/bin/sh
set -eu
case "$1" in
 lock)
  # Atomic recreation keeps the previous table on a failed transaction.
  output_guard=''
  if [ "$(cat /tmp/sysinfo/board_name 2>/dev/null)" = cudy,tr3000-v1 ]; then
   output_guard='chain router_dns {
    type filter hook output priority -10; policy accept;
    oifname != "lo" meta l4proto { tcp, udp } th dport { 53, 853 } counter drop
   }'
  fi
  nft -f - <<LOCK
add table inet beryl_lock
delete table inet beryl_lock
table inet beryl_lock {
 $output_guard
 chain localdns {
  type filter hook input priority -10; policy accept;
  iifname "br-lan" meta l4proto { tcp, udp } th dport 53 counter drop
 }
 chain dns {
  type filter hook prerouting priority -151; policy accept;
  iifname != "br-lan" return
  fib daddr type local return
  meta l4proto { tcp, udp } th dport { 53, 853 } counter drop
 }
 chain guard {
  type filter hook forward priority -10; policy accept;
  iifname != "br-lan" return
  ip daddr { 10.0.0.0/8, 100.64.0.0/10, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 } return
  counter drop
 }
}
LOCK
  exit ;;
 dns-on)
  nft flush chain inet beryl_lock localdns
  exit ;;
 dns-off)
  nft -f - <<'DNS'
flush chain inet beryl_lock localdns
add rule inet beryl_lock localdns iifname "br-lan" meta l4proto { tcp, udp } th dport 53 counter drop
DNS
  exit ;;
 unlock)
  if nft list table inet beryl_lock >/dev/null 2>&1; then nft delete table inet beryl_lock; fi
  exit ;;
esac
# Only fall through for connected, private LAN prefixes. Never the WAN.
lan_return() {
 [ "$(cat /tmp/sysinfo/board_name 2>/dev/null)" = cudy,tr3000-v1 ] || return 0
 ip -4 route show dev br-lan scope link proto kernel | awk '
 $1 ~ /^(192[.]168[.]|10[.]|172[.](1[6-9]|2[0-9]|3[01])[.])/ && $1 ~ /\/[0-9]+$/ {
  split($1,p,"/"); minbits=($1 ~ /^10[.]/ ? 8 : ($1 ~ /^172[.]/ ? 12 : 16))
  if (p[2]+0>=minbits && p[2]+0<=32) print $1
 }' | while read -r net; do
  if [ "$1" = start ]; then
   ip -4 route add throw "$net" table 12345 proto 99 2>/dev/null || ip -4 route show table 12345 | awk -v net="$net" '$1=="throw" && $2==net {found=1} END{exit !found}'
  else
   ip -4 route del throw "$net" table 12345 proto 99 2>/dev/null || :
  fi
 done
}
clean() {
 nft list table inet beryl_vpn >/dev/null 2>&1 || return 0
 nft delete table inet beryl_vpn 2>/dev/null || :
 lan_return stop
 ip -4 rule del pref 700 fwmark 0x4000000/0x4000000 lookup 12345 2>/dev/null || :
 ip -4 route del local default dev lo table 12345 2>/dev/null || :
}
if [ "$1" = stop ]; then clean; exit; fi
clean
lan_return start
ip -4 route add local default dev lo table 12345
ip -4 rule add pref 700 fwmark 0x4000000/0x4000000 lookup 12345
nft -f - <<'NFT'
table inet beryl_vpn {
 chain clients { }
 chain guest_in { }
 chain guest_guard { }
 chain intercept {
  type filter hook prerouting priority -140; policy accept;
  iifname "br-guest" jump guest_in
  iifname != "br-lan" return
  fib daddr type local return
  ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 } return
  jump clients
  meta nfproto ipv4 meta l4proto { tcp, udp } tproxy ip to 127.0.0.1:12345 meta mark set meta mark | 0x04000000 accept
 }
 chain guard {
  type filter hook forward priority -5; policy accept;
  iifname "br-guest" jump guest_guard
  iifname "br-lan" meta nfproto ipv6 drop
  iifname "br-lan" ip daddr != { 10.0.0.0/8, 100.64.0.0/10, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 } drop
 }
 chain protect {
  type filter hook input priority -5; policy accept;
  iifname != "lo" meta mark & 0x04000000 == 0 meta l4proto { tcp, udp } th dport { 12345, 16400-16464 } drop
 }
}
NFT
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl-panel.py" <<'BERYL_FILE'
from beryl_build import LIGHT
import hashlib
from beryl_countries import options,resolve
import os,ssl,json,hmac,time,subprocess,signal,base64,threading
from pathlib import Path
from socketserver import TCPServer
from urllib.parse import urlsplit
os.umask(0o077)
P=Path('/etc/beryl')
D=Path('/tmp/beryl-vpn')
D.mkdir(mode=0o700,exist_ok=True)
F=P/'settings'
cfg=json.loads(F.read_text()) if F.exists() else dict(profiles={},current='',server='1',interval='24',enabled=False)
auth='Basic '+base64.b64encode(b'admin:'+(P/'password').read_bytes().strip()).decode()
worker=None
monitor=None
fails=offset=0
next_test=restart_at=0
cool={}
gate=True
stable_since=None
recoveries=0
probe_at=0
health_status=''
event=''
def cancel():
    global monitor
    if monitor:
        if monitor.poll() is None:
            try: os.killpg(monitor.pid,signal.SIGKILL)
            except ProcessLookupError: pass
        monitor.wait()
        monitor.stdout.close()
        monitor=None

def commit(new):
    global cfg
    (P/'new').write_text(json.dumps(new))
    (P/'new').replace(F)
    cfg=new

import beryl_plus as plus
import beryl_safety as safety
import beryl_handover as handover,beryl_link as link
pending=False
def queue27(new,reason):
    global pending,health_status
    if not cfg.get('enabled') or not worker or worker.poll()!=None:return False
    if new.get('current')!=cfg.get('current') and any(v.startswith('pin:') for v in plus.read(P/'devices',{}).values()):return False
    if not handover.queue(new,reason):return False
    cancel()
    pending=True
    health_status='Подготовка маршрута'
    return True

def remote_pick(profile,server):
    if pending or profile not in cfg['profiles']:return False
    new=dict(cfg,current=profile,server=server,enabled=True)
    new.pop('preferred',None)
    new.pop('home',None)
    return queue27(new,'manual')

def finish27():
    global pending,cfg,next_test,fails,offset,health_status,recoveries,probe_at
    if not pending:return False
    if handover.QUEUE.exists() and worker and worker.poll()==None:return True
    pending=False
    handover.QUEUE.unlink(missing_ok=True)
    state=plus.read(handover.STATE,{})
    if state.get('busy'):plus.write(handover.STATE,dict(ok=False,busy=False))
    cfg=json.loads(F.read_text())
    next_test=time.monotonic()+3
    fails=offset=recoveries=0
    probe_at=time.monotonic()+120
    health_status='Ожидание проверки' if state.get('ok') else 'Сервер не прошёл проверку'
    return False

repair_at=0
def emergency():
    global event
    if safety.mode()!='emergency':return False
    commit(dict(cfg,enabled=False))
    apply()
    event='Аварийный выход напрямую · VPN выключен'
    plus.write(D/'emergency',time.strftime('%d.%m %H:%M:%S'))
    plus.log(event)
    return True

def allow_repair(now):
    global health_status
    if safety.permit(now):return True
    health_status='Лимит перезапусков · пауза'
    if not emergency():plus.log(health_status)
    return False

def start_monitor(request, size=0):
    import beryl_native
    opts=dict(stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,start_new_session=True)
    # Rust preserves stdin for recovery until probes complete. Keep the write
    # within a single OpenWrt pipe page so the panel cannot block on a long list.
    if size<=4096 and beryl_native.available() and not request.get('probe'):
        import beryl_link
        if request['gate'] or not beryl_link.config().get('adaptive',True):
            try:
                return subprocess.Popen([str(beryl_native.CORE),'health','wan' if request['gate'] else 'vpn'],**opts)
            except OSError:pass
    return subprocess.Popen(['python3','-B','/usr/libexec/beryl_health.py'],**opts)

def supervise():
    global repair_at
    global gate,stable_since,recoveries,probe_at
    global monitor,next_test,fails,offset,health_status,event,deadline,restart_at
    if not cfg['enabled']: return
    now=time.monotonic()
    if not worker or worker.poll()!=None:
        if now>=restart_at:
            restart_at=now+60
            if not allow_repair(now):return
            if len(safety.attempts(now))>=2:safety.recover()
            apply()
            event='Перезапуск после остановки процесса'
        return
    if not cfg.get('auto',True): return
    if monitor is None:
        if now<next_test: return
        try: live=json.loads((D/'status').read_text())
        except Exception: live={}
        current=live.get('country') or cfg['server']
        if not (D/'armed').exists() and not live.get('message','').startswith('Ошибка'): return
        for k in list(cool):
            if cool[k]<=now:del cool[k]
        request=dict(fails=fails,current=current,offset=offset,cool=list(cool))
        request['gate']=gate
        preferred=cfg.get('preferred')
        request['home']=cfg.get('home')
        if now>=plus.read(D/'hold',0) and preferred and (preferred!=current or request['home']!=None) and now>=probe_at and not gate:
            request['probe']=preferred
        payload=json.dumps(request).encode()
        monitor=start_monitor(request,len(payload))
        deadline=now+190
        try:
            with monitor.stdin as pipe:pipe.write(payload)
        except BrokenPipeError:
            recoveries=0
            cancel()
            next_test=now+15
            health_status='Ошибка проверки · повтор через 15 с'
        return
    if monitor.poll() is None:
        if now<deadline: return
        recoveries=0
        cancel()
        next_test=now+15
        health_status='Истекло время проверки'
        return
    raw=monitor.stdout.read()
    cancel()
    next_test=now+30
    try:result=json.loads(raw)
    except ValueError:result={'error':True}
    if not isinstance(result,dict) or not result:result={'error':True}
    if 'wan' in result:
        fails=offset=recoveries=0
        gate=True
        if not result['wan']:
            stable_since=None
            health_status='Ожидание интернета'
            next_test=now+10
        elif stable_since is None:
            stable_since=now
            health_status='Интернет доступен · ждём 20 с'
            next_test=now+20
        else:
            gate=False
            stable_since=None
            health_status='Ожидание проверки'
            next_test=now
        return
    if gate or result.get('error'):
        stable_since=None
        recoveries=0
        health_status='Ошибка проверки · повтор через 15 с'
        next_test=now+15
        return
    if result.get('ok'):
        fails=offset=0
        if not (D/'confirmed').exists() and (D/'startup').exists():
            try:plus.write(D/'confirmed',now)
            except OSError:pass
        health_status='Туннель доступен · '+time.strftime('%H:%M:%S')
        if 'recovered' in result:
            recoveries=recoveries+1 if result['recovered'] else 0
            probe_at=now+(30 if recoveries else 120)
            if recoveries==1:health_status+=' · возврат 1 из 2'
        if recoveries<2:return
        result={'switch':cfg['preferred'],'profile':cfg.get('home',cfg.get('current'))}
    else:
        recoveries=0
        fails=min(fails+1,3)
    if 'switch' in result:
        target=result['switch']
        import beryl_health as health
        entries=health.load()
        names=[e['name'] for e in entries]
        old=resolve(names,cfg['server'])
        owner=result.get('profile',cfg.get('current'))
        cross=owner!=cfg.get('current')
        if cross:
            import beryl_catalog as c
            names=[e['name'] for e in c.read(cfg['profiles'][owner])['entries']]
        if (target==old and not cross) or target not in options(names):return
        new=dict(cfg,server=target,preferred=cfg.get('preferred') or old)
        if cross:
            new.setdefault('home',cfg['current'])
            new['current']=owner
        if target==new['preferred'] and owner==new.get('home',owner):
            new.pop('preferred')
            new.pop('home',None)
        if cfg.get('current') and not safety.permit(now):
            health_status='Лимит перезапусков · пауза'
            next_test=now+30
            return
        previous_profile=cfg.get('current')
        if queue27(new,'quality' if result.get('degraded') else 'reserve'):
            cool[(previous_profile,old)]=now+600
            return
        commit(new)
        cool[(previous_profile,old)]=now+600
        event=time.strftime('%H:%M')+' · '+old+' → '+target
        plus.log('Авторезерв · '+str(owner)+' · '+target)
        if cross:apply(pick=True)
        else:apply(True)
        return
    if fails==1 and now>=repair_at and cfg.get('current'):
        (D/'repair-done').unlink(missing_ok=True)
        repair_at=now+600
        if result.get('dns_failed'):
            plus.log('Восстановление · перезапуск DoH')
            subprocess.Popen(['/etc/init.d/beryl-doh','restart'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    if fails==2 and repair_at-600<=now<repair_at and not (D/'repair-done').exists() and cfg.get('current'):
        if not allow_repair(now):
            next_test=now+30
            return
        safety.recover()
        plus.log('Восстановление · перезапуск Xray')
        (D/'repair-done').touch()
        apply(True)
        return
    if fails<3:
        health_status='Туннель не отвечает · '+str(fails)+' из 3'
        next_test=now+5
    else:
        offset=result.get('offset',offset+2)
        if (P/'fleet-exit').exists():
            plus.write(D/'exit-needed',time.monotonic())
        elif (result.get('empty') or result.get('unavailable') and offset==0) and emergency():return
        health_status=('Нет других серверов' if result.get('empty') else
            'Резерв не загружен' if result.get('error') else 'Нет ответа от резервных узлов')+' · повтор через 15 с'
        next_test=now+15

class Panel(TCPServer):
    allow_reuse_address=True
    request_queue_size=5
    def finish_request(self,request,client_address):
        # LuCI uses the local snapshot socket. Load HTTP only for the LAN UI.
        if self.RequestHandlerClass is Handler:
            from http.server import BaseHTTPRequestHandler
            class HTTPSHandler(Handler,BaseHTTPRequestHandler):
                pass
            self.RequestHandlerClass=HTTPSHandler
        super().finish_request(request,client_address)

    next_catalog=0
    next_guard=0
    next_audit=0
    previous_dns=''
    def protect(self):
        global restart_at
        if not cfg['enabled']:return
        now=time.monotonic()
        if now<getattr(self,'next_protect',0):return
        self.next_protect=now+5
        if now>=self.next_guard:
            self.next_guard=now+15
            if safety.mode()=='strict' and not safety.locked():
                safety.enforce(True)
                plus.log('Kill Switch · восстановлены правила')
            dns=safety.dns_status()
            if safety.mode()=='strict':safety.lan_dns(dns=='vpn')
            if dns!=self.previous_dns:
                self.previous_dns=dns
                if dns!='vpn':plus.log('Контроль DNS · '+{'direct':'прямой DoH','missing':'нет правил','mismatch':'правила отличаются'}[dns])
                else:plus.log('Контроль DNS · через VPN')
        generation=plus.read(D/'generation',0)
        if not generation:return
        age=now-generation/1e9
        if age>=30 and now>=self.next_audit:
            if safety.launch():self.next_audit=now+300
            else:self.next_audit=now+15
        status=plus.read(D/'status',{})
        if age>=180 and not status.get('ready') and status.get('message','').startswith('Ошибка') and now>=restart_at:
            restart_at=now+60
            if allow_repair(now):
                safety.recover()
                apply()

    def service_actions(self):
        global next_test,health_status,recoveries
        if finish27():return
        if (D/'fleet-restart').exists():
            until=plus.read(D/'fleet-restart',0)
            (D/'fleet-restart').unlink(missing_ok=True)
            if time.monotonic()<until and cfg.get('enabled'):
                (D/'retries').unlink(missing_ok=True)
                apply()
        if not LIGHT:beryl_fleet.tick(lambda profiles:commit(dict(cfg,profiles=profiles)),remote_pick,lambda patch:commit(dict(cfg,**patch)))
        # Run the existing locked catalogue worker even when LuCI is closed.
        if time.monotonic()>=self.next_catalog:
            self.next_catalog=time.monotonic()+60
            try:plus.schedule()
            except Exception:pass
            if cfg.get('enabled') and int(cfg.get('interval') or 0)>0 and len(cfg['profiles'])>1:
                try:
                    import beryl_catalog
                    beryl_catalog.state({'current':cfg['current']})
                except (OSError,ValueError,KeyError):pass
        try:self.protect()
        except Exception:plus.log('Ошибка контроля защиты')
        try: supervise()
        except Exception:
            recoveries=0
            cancel()
            next_test=time.monotonic()+30
            health_status='Ошибка проверки · повтор через 30 с'

def reset_checks():
    global gate,stable_since,recoveries,probe_at
    gate=True
    stable_since=None
    recoveries=0
    probe_at=time.monotonic()+120

def apply(reserve=False,pick=False,shutdown=False):
    global fails,offset,next_test,health_status,event
    cancel()
    fails=offset=0
    reset_checks()
    next_test=time.monotonic()+2
    health_status='Ожидание проверки'
    if not reserve: event=''

    global worker
    if cfg['enabled'] and safety.mode()=='strict':safety.enforce(True)
    if worker and worker.poll() is None:
        worker.terminate()
        worker.wait()
    plus.write(D/'generation',time.monotonic_ns())
    if 'server' in globals():server.next_audit=0
    handover.QUEUE.unlink(missing_ok=True)
    handover.STATE.unlink(missing_ok=True)
    (D/'hold').unlink(missing_ok=True)
    (D/'trend').unlink(missing_ok=True)
    (D/'status').unlink(missing_ok=True)
    (D/'startup').unlink(missing_ok=True)
    (D/'confirmed').unlink(missing_ok=True)
    if cfg['enabled']:
        (D/'emergency').unlink(missing_ok=True)
        if safety.mode()!='strict':safety.enforce(True)
        worker=subprocess.Popen(['python3','-B','/usr/libexec/beryl.py'],env=dict(os.environ,BERYL_PICK='1' if pick else '',BERYL_RESERVE='1' if reserve else '0'))
    else:
        subprocess.run(['/usr/libexec/beryl-fw','stop'])
        if not shutdown:safety.enforce(False)
        if not cfg['profiles']:
            (P/'last-good.gz').unlink(missing_ok=True)
        for f in D.glob('*.json'): f.unlink()
        (D/'armed').unlink(missing_ok=True)
# Only cache the two atomic files. Worker liveness, event and health are live.
from functools import lru_cache
@lru_cache(maxsize=1)
def server_labels(names):
    return options(names)

_state_files={}
def state_file(name):
    path=D/name
    try:
        st=path.stat()
        key=(path,st.st_dev,st.st_ino,st.st_mtime_ns,st.st_ctime_ns,st.st_size)
        cached=_state_files.get(name)
        if cached and cached[0]==key:return cached[1]
        data=json.loads(path.read_bytes())
    except FileNotFoundError:
        _state_files.pop(name,None)
        return {}
    if st.st_size<=131072:_state_files[name]=(key,data)
    else:_state_files.pop(name,None)
    return data

def panel_state(cfg,worker):
    state=dict(cfg,profiles=list(cfg['profiles']),names=[],message='Запуск…' if cfg['enabled'] else 'Выключено')
    if cfg['enabled']: state.update(state_file('status'))
    names=state.pop('names',[])
    if not names and cfg['current']:
        stored=state_file('choices')
        if stored.get('key')==hashlib.sha256(cfg['profiles'][cfg['current']].encode()).hexdigest():
            names=stored['names']
    if names:
        labels=server_labels(tuple(names))
        state['countries']=list(labels)
        state['country']=state.get('country') or resolve(names,cfg['server'],labels)
    else:
        state['country']='' if cfg['server'].isdecimal() else cfg['server']
        state['countries']=[state['country']] if state['country'] else []
    state.pop('server',None)
    state.update(auto=cfg.get('auto',True),health=health_status,event=event)
    alive=bool(cfg['enabled'] and worker and worker.poll() is None)
    if cfg['enabled'] and not alive: state['message']='Процесс остановлен. Проверьте настройки'
    state['ready']=not cfg['enabled'] or bool(alive and (D/'armed').exists() and (D/'active.json').exists() and state.get('ready'))
    return state

class Handler:
    def log_message(self,*args): pass
    def respond(self,data,kind='application/json'):
        self.send_response(200)
        self.send_header('Content-Type',kind+'; charset=utf-8')
        self.send_header('Cache-Control','no-store')
        self.send_header('X-Frame-Options','DENY')
        self.end_headers()
        self.wfile.write(data)
    def allowed(self):
        if hmac.compare_digest(self.headers.get('Authorization','').encode(),auth.encode()): return True
        self.send_response(401)
        self.send_header('WWW-Authenticate','Basic realm="Kolynchek VPN"')
        self.end_headers()
        return False
    def do_GET(self):
        if not self.allowed(): return
        if self.path=='/':
            return self.respond(Path('/usr/libexec/beryl.html').read_bytes(),'text/html')
        state=panel_state(cfg,worker)
        self.respond(json.dumps(state).encode())
    def do_POST(self):
        global cfg
        if not self.allowed(): return
        if self.headers.get('X-Beryl')!='1': return self.send_error(403)
        try:
            n=int(self.headers['Content-Length'])
            if not 0<n<8192: raise ValueError()
            x=json.loads(self.rfile.read(n))
            action=x['action']
            if finish27():raise ValueError()
            if action=='protection':
                safety.change(x['name'],cfg['enabled'])
                return self.respond(b'{}')
            if action=='audit':
                if not cfg['enabled'] or not safety.launch():raise ValueError()
                return self.respond(b'{}')
            if action in ('auto_on','auto_off'):
                global next_test,fails,offset,health_status
                commit(dict(cfg,auto=action=='auto_on'))
                cancel()
                fails=offset=0
                reset_checks()
                next_test=time.monotonic()+1
                health_status='Ожидание проверки'
                return self.respond(b'{}')
            if action=='refresh':
                if not worker or worker.poll()!=None: raise ValueError()
                Path('/tmp/beryl.refresh').touch()
                return self.respond(b'{}')
            new=json.loads(json.dumps(cfg))
            if action=='restart':
                if not cfg['enabled'] or not cfg['current']: raise ValueError()
                (D/'retries').unlink(missing_ok=True)
                apply()
                return self.respond(b'{}')
            pick=action=='pick'
            if pick:
                import beryl_catalog as catalog
                entries=catalog.read(cfg['profiles'][x['name']]).get('entries',[])
                if x['country'] not in catalog.labels(entries):raise ValueError()
                x.update(url='',interval=cfg['interval'])
                action='start'
            if action not in ('start','save','stop','delete'): raise ValueError()
            if action=='stop': new['enabled']=False
            elif action=='delete':
                del new['profiles'][x['name']]
                if new.get('home')==x['name'] or x['name']==new['current']:
                    new.pop('home',None)
                    new.pop('preferred',None)
                if x['name']==new['current']:
                    new.pop('preferred',None)
                    new.update(current='',enabled=False)
            else:
                name=x['name'].strip()
                if not 1<=len(name)<=60: raise ValueError()
                u=x['url'].strip()
                if u:
                    v=urlsplit(u)
                    if v.scheme!='https' or not v.hostname or v.username or not u.isascii() or min(map(ord,u))<33: raise ValueError()
                    new['profiles'][name]=u
                if name not in new['profiles'] or not 0<=int(x['interval'])<=720: raise ValueError()
                choice=x.get('country','')
                if not isinstance(choice,str) or len(choice)>200: raise ValueError()
                if not choice and not u and name==cfg['current']: choice=cfg['server']
                new.pop("home",None)
                new.pop("preferred",None)
                new.update(current=name,server=choice,interval=str(int(x['interval'])),enabled=action=='start')
            if pick and queue27(new,'manual'):return self.respond(b'{"queued":true}')
            removed=set(cfg['profiles'].values())-set(new['profiles'].values())
            previous=cfg['profiles'].get(cfg['current'])
            commit(new)
            if removed:(P/'verified.gz').unlink(missing_ok=True)
            for old_url in removed:
                (D/('catalog-'+hashlib.sha256(old_url.encode()).hexdigest())).unlink(missing_ok=True)
            if previous!=cfg['profiles'].get(cfg['current']):
                (P/'reserve').unlink(missing_ok=True)
        except Exception: return self.send_error(400)
        apply(pick=pick)
        self.respond(b'{}')
if not LIGHT:import beryl_metrics
def stop(*args):
    try:
        if not LIGHT:beryl_metrics.save('monitor28',beryl_metrics.load('monitor28'),True)
    except Exception:pass
    cfg['enabled']=False
    apply(shutdown=True)
    raise SystemExit
signal.signal(signal.SIGTERM,stop)
ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(P/'cert',P/'key')
apply()
while True:
    addr=subprocess.getoutput('uci -q get network.lan.ipaddr').split('/')[0]
    if addr and addr!='0.0.0.0':
        try:
            server=Panel((addr,9443),Handler)
            break
        except OSError: pass
    time.sleep(5)
server.socket=ctx.wrap_socket(server.socket,server_side=True,do_handshake_on_connect=False)
Handler.timeout=8
try:
    import beryl_ts
    threading.Thread(target=beryl_ts.watchdog,daemon=True).start()
except ImportError: pass
if not LIGHT:
    threading.Thread(target=beryl_metrics.monitor,daemon=True).start()
    import beryl_history211,beryl_fleet,beryl_vendor,beryl_jobs
    for work in (beryl_history211.worker,beryl_fleet.worker,beryl_vendor.worker,beryl_jobs.worker):
        threading.Thread(target=work,daemon=True).start()
# The local read-only endpoint avoids cold imports and LAN TLS on every LuCI poll.
import beryl_snapshot
threading.Thread(target=beryl_snapshot.serve,args=(lambda:panel_state(cfg,worker),),daemon=True).start()
server.serve_forever()
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl.html" <<'BERYL_FILE'
<!doctype html><html lang="ru"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Kolynchek VPN</title>
<style>
*{box-sizing:border-box}body{background:#0d1621;color:#e5eef9;font:16px/1.5 system-ui;margin:5vh auto;padding:16px;max-width:650px}small,output{color:#6ce5c1}h1{margin:0;font-size:38px;letter-spacing:-1px}section{background:#192736;padding:22px;border-radius:20px;margin:18px 0}label{display:block;font-size:14px;color:#bdd0df}input,select,button{border:1px solid #415366;background:#101a27;color:white;padding:12px;border-radius:10px;font:inherit;margin:6px 0 14px;width:100%}button{width:auto;background:#294157;cursor:pointer;margin:4px}button:first-child{background:#6ce5c1;color:#102936;font-weight:700}div{display:flex;gap:12px}div label{flex:1;min-width:0}p{color:#adc1d3;font-size:14px}#del{color:#ffb2a8}
</style>
<small>@BERYL_MODEL@　 /　 OPENWRT</small><h1>Kolynchek VPN</h1>
<section><output id="status">Загрузка…</output><p>Белый список идёт напрямую. Остальной TCP и UDP из основной сети идёт через Xray. При активной фильтрации пересылка IPv6 заблокирована.</p>
<button data-a="refresh">Обновить списки и подписку</button><button id="restart" data-a="restart">Перезапустить VPN</button><button data-a="stop">Выключить VPN</button></section>
<section><label>Подписка<select id="profiles"></select></label>
<label>Название<input id="profile" maxlength="60" placeholder="Основная"></label>
<label>Ссылка на подписку<input type="password" autocomplete="new-password" id="url" placeholder="https://…"></label>
<p>Для сохранённой подписки оставьте ссылку пустой. Сохранение без запуска отключает VPN.</p>
<label>Сервер<select id="nodes"></select></label>
<div><label>Обновление, ч<input type="number" min="0" max="720" id="interval"></label></div>
<p>0 отключает обновление по расписанию. Первый запуск загрузит списки и подключит всю сеть br-lan.</p>
<footer><button data-a="start">Сохранить и запустить</button><button data-a="save">Сохранить</button><button id="del" data-a="delete">Удалить</button></footer></section>
<script>
const $=id=>document.getElementById(id)
let last;async function load(init){
 const s=await (await fetch('/state')).json()
 $('status').textContent=[s.time,s.message].join(' ')
 if(init){
 $('profiles').replaceChildren(new Option('＋ Новая подписка',''),...s.profiles.map(n=>new Option(n,n)))
 $('profiles').value=$('profile').value=s.current
 $('url').value=''
 $('interval').value=s.interval
 }
 last=s
 $('restart').disabled=!s.enabled
 countries(init)
}
function countries(init){
 const nodes=$('nodes')
 const a=$('profiles').value===last.current&&!$('url').value?last.countries:[]
 if(init||nodes.dataset.list!==JSON.stringify(a)){
 nodes.dataset.list=JSON.stringify(a)
 nodes.replaceChildren(...a.map(n=>new Option(n,n)))
 if(!a.length)nodes.add(new Option('Автовыбор при первом запуске',''))
 nodes.disabled=!a.length
 if(a.includes(last.country))nodes.value=last.country
 }
}
$('profiles').onchange=()=>{$('profile').value=$('profiles').value;$('url').value='';countries(true)}
$('url').oninput=()=>countries(true)
for(const b of document.querySelectorAll('button')) b.onclick=async()=>{
 const action=b.dataset.a
 if(action==='delete'&&!confirm('Удалить подписку?'))return
 b.disabled=true
 try{
 const r=await fetch('/',{method:'POST',headers:{'X-Beryl':'1'},body:JSON.stringify({action,name:$('profile').value,url:$('url').value,country:$('nodes').value,interval:$('interval').value})})
 if(!r.ok) return alert('Проверьте название, HTTPS-ссылку, сервер и интервал. Для обновления запустите VPN.')
 await load(action!=='refresh')
 }finally{b.disabled=false}
}
load(true);setInterval(()=>load(false),5000)
</script></html>
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl.py" <<'BERYL_FILE'
from beryl_countries import options,resolve
from beryl_build import LIGHT
import io, socket, beryl_stream
import base64, ipaddress, json, os, re, subprocess, sys, tempfile, uuid
from pathlib import Path
from urllib.parse import urlsplit, parse_qs, unquote_plus
D=Path('/tmp/beryl-vpn')
os.umask(0o077)
def has_listener(path):
    # Skip established connections and remote ports during Xray startup.
    with path.open('rb',buffering=4096) as lines:
        for line in lines:
            fields=line.split(None,4)
            if len(fields)>=4 and fields[3]==b'0A' and fields[1].endswith(b':3039'):return True
    return False

def save(name,obj):
    fd,p=tempfile.mkstemp(dir=D)
    try:
        with os.fdopen(fd,'wb') as f:
            if name in ('next.json','active.json','routing.json'):
                for block in beryl_stream.chunks(obj,True):f.write(block)
            else:f.write(json.dumps(obj).encode())
            f.flush()
            os.fsync(f.fileno())
        os.replace(p,D/name)
    finally:
        try:os.unlink(p)
        except FileNotFoundError:pass
    if name=='active.json':dns_metadata(obj)

def dns_metadata(cfg):
    # Avoid loading the entire IP database into the DNS watchdog.
    try:
        st=(D/'active.json').stat()
        import beryl_dns
        save('dns-hosts',dict(stamp=[st.st_ino,st.st_mtime_ns],names=beryl_dns.names_for(cfg['outbounds'])))
    except (OSError,ValueError,KeyError):pass
def read(name): return json.loads((D/name).read_text())
def fetch(u):
    v=urlsplit(u)
    if v.scheme!='https' or not v.hostname or v.username or v.password: raise ValueError('HTTPS required')
    return subprocess.check_output(['curl','-fsS','--proto','=https','--max-time','120','--max-filesize','20000000','--config','-'],input=('url = '+json.dumps(u)+'\n').encode())
def json_subscription(raw):
    import beryl_native
    # Large arrays can expand to several times their wire size in Python.
    if len(raw)>=1024*1024 and beryl_native.available():
        entries=beryl_native.json_entries(raw)
    else:
        entries=json.loads(raw)
        if not isinstance(entries,list) or not 1<=len(entries)<=100:
            raise ValueError('Expected JSON array of server configurations')
    result=[]
    for i,entry in enumerate(entries):
        try:
            proxy,=[o for o in entry['outbounds'] if o.get('tag')=='proxy']
            if set(proxy)!={'tag','protocol','settings','streamSettings'}: raise ValueError('schema check 9')
            stream=proxy['streamSettings']
            proto=proxy['protocol']
            net=stream['network']; sec=stream['security']
            if (proto,net,sec) not in [('vless','grpc','reality'),('vless','tcp','reality'),('vless','grpc','tls'),('hysteria','hysteria','tls')]: raise ValueError('schema check 13')
            settings=proxy['settings']
            if proto=='vless':
                if set(settings)!={'vnext'}: raise ValueError('schema check 16')
                e,=settings['vnext']
                if set(e)!={'address','port','users'}: raise ValueError('schema check 18')
                user,=e['users']
                if set(user)-{'id','encryption','flow'}: raise ValueError('unexpected user fields')
                if not isinstance(user.get('encryption'),str): raise ValueError('invalid encryption type')
                uuid.UUID(user['id'])
            else:
                e=settings
                if set(e)!={'address','port','version'}: raise ValueError('schema check 25')
            if type(e['port']) is not int or not 1<=e['port']<=65535 or not re.fullmatch(r'[A-Za-z0-9.:-]{1,253}',e['address']): raise ValueError('schema check 26')
            try: addr=ipaddress.ip_address(e['address'])
            except ValueError:
                if '.' not in e['address'] or e['address'].lower().rstrip('.').endswith(('.local','.lan','.localhost','.internal')) or re.fullmatch(r'[0-9.]+',e['address']): raise ValueError('schema check 29')
            else:
                if not addr.is_global or addr.is_multicast: raise ValueError('schema check 31')
            transport={'grpc':'grpcSettings','tcp':'tcpSettings','hysteria':'hysteriaSettings'}[net]
            security=sec+'Settings'
            if set(stream)-{'network','security',transport,security,'finalmask'}: raise ValueError('schema check 34')
            allowed={'grpcSettings':{'serviceName','authority','mode'},'tcpSettings':set(),'hysteriaSettings':{'version','auth'},'realitySettings':{'serverName','publicKey','shortId','fingerprint'},'tlsSettings':{'serverName','fingerprint','alpn','verifyPeerCertByName'}}
            for k in (transport,security):
                if set(stream.get(k,{}))-allowed[k]: raise ValueError('schema check 37')
            if not stream[security].get('serverName'): raise ValueError('schema check 38')
            if sec=='reality' and not all(stream[security].get(k) for k in ('publicKey','fingerprint')): raise ValueError('schema check 39')
            if 'finalmask' in stream and set(stream['finalmask'])-({'quicParams'} if proto=='hysteria' else {'tcp'}): raise ValueError('schema check 40')
            if len(json.dumps(proxy))>16000: raise ValueError('schema check 41')
            result.append({'name':str(entry.get('remarks','Server '+str(i+1)))[:200],'proxy':proxy})
        except (ValueError,KeyError,TypeError,AttributeError) as exc:
            result.append({'name':'Недоступен — несовместимый формат','proxy':None})
    return result
def subscription(u):
    import beryl_groups
    return beryl_groups.load(u,parse_subscription)

def parse_subscription(raw):
    raw=raw.strip()
    if raw.startswith(b'\xef\xbb\xbf'): raw=raw[3:].strip()
    if raw.startswith(b'['): return json_subscription(raw)
    if raw.startswith(b'vless://'):
        decoded=raw.decode('utf-8')
    else:
        b=raw.translate(bytes.maketrans(b'-_',b'+/'),b' \t\n\r\v\f')
        try:
            decoded=base64.b64decode(b+b'='*(-len(b)%4),validate=True).decode('utf-8')
        except (ValueError, UnicodeError):
            kind='HTML' if raw.startswith(b'<') else 'JSON' if raw.startswith((b'{',b'[')) else 'unknown'
            raise ValueError('Unsupported subscription response: '+kind+'; expected VLESS lines or Base64') from None
    result=[]
    for line in decoded.splitlines():
        if not line.strip(): continue
        if len(result)>=100:raise ValueError("Invalid server count")
        v=urlsplit(line.strip()); q=parse_qs(v.query,keep_blank_values=True,strict_parsing=True)
        def g(k,d=''): return q.get(k,[d])[0]
        if v.scheme!='vless' or v.password or not v.hostname or not v.port or any(len(x)!=1 for x in q.values()) or set(q)-set('type security encryption flow fp pbk sni sid spx'.split()): raise ValueError('Unsupported subscription')
        if [g(k) for k in ('type','security','flow','encryption')]!=['tcp','reality','xtls-rprx-vision','none'] or not all(g(k) for k in ('fp','pbk','sni')): raise ValueError('Unsupported transport')
        result.append({'name':unquote_plus(v.fragment),'proxy':{'tag':'proxy','protocol':'vless','settings':{'vnext':[{'address':v.hostname,'port':v.port,'users':[{'id':str(uuid.UUID(v.username)),'encryption':'none','flow':g('flow')}]}]},'streamSettings':{'network':'tcp','security':'reality','realitySettings':{'fingerprint':g('fp'),'serverName':g('sni'),'publicKey':g('pbk'),'shortId':g('sid'),'spiderX':g('spx','/')}}}})
    if not 1<=len(result)<=100: raise ValueError('Invalid server count')
    return result
def whitelist():
    root='https://raw.githubusercontent.com/'
    def lines(path):
        with io.TextIOWrapper(io.BytesIO(fetch(root+path)),encoding='utf-8') as stream:
            for raw in stream:
                item=raw.partition('#')[0].strip()
                if item:yield item
    import beryl_native
    domains=beryl_native.domains(fetch(root+'hxehex/russia-mobile-internet-whitelist/HEAD/whitelist.txt'))
    sources=['hxehex/russia-mobile-internet-whitelist/HEAD/ipwhitelist.txt','escapingworm/russia-whitelist/HEAD/ru-whitelist-cidr.txt']
    def intervals():
        for path in sources:
            for s in lines(path):
                n=ipaddress.ip_network(s)
                if n.version!=4 or not n.is_global or n.is_multicast or n.prefixlen<16: raise ValueError('Invalid network')
                # A single packed integer per range, sorted in place.
                yield (int(n.network_address)<<32)|int(n.broadcast_address)
    if beryl_native.available():
        ips,count=beryl_native.ranges((fetch(root+path) for path in sources),text=True)
    else:
        ips,count=collapse(list(intervals()),bare=True,with_count=True)
    if not (500<=len(domains)<=5000 and 70000<=len(ips)<=250000 and 150000<=count<=750000): raise ValueError('Whitelist bounds')
    return {'domains':domains,'ip':ips,'addresses':count}

def collapse(nets,bare=False,with_count=False):
    count=0
    nets.sort(reverse=True)
    ips=[]
    while nets:
        a,b=divmod(nets.pop(),1<<32)
        while nets and nets[-1]>>32<=b+1:
            b=max(b,nets.pop()&0xffffffff)
        # Count each merged range once, before formatting the CIDRs.
        if with_count:count+=b-a+1
        if bare and a==b:
            ips.append(socket.inet_ntoa(a.to_bytes(4,'big')))
            continue
        # Emit the largest aligned block that fits the remaining interval.
        while a<=b:
            bits=min((a & -a).bit_length()-1 if a else 32,(b-a+1).bit_length()-1)
            if bits>16:raise ValueError()
            addr=socket.inet_ntoa(a.to_bytes(4,'big'))
            ips.append(addr if bare and not bits else addr+'/'+str(32-bits))
            a+=1<<bits
    return (ips,count) if with_count else ips

def config(db,server):
    return {'log':{'loglevel':'warning'},'inbounds':[{'listen':'127.0.0.1','port':10808,'protocol':'socks','settings':{'udp':True}},{'listen':'127.0.0.1','port':12345,'protocol':'dokodemo-door','settings':{'network':'tcp,udp','followRedirect':True},'streamSettings':{'sockopt':{'tproxy':'tproxy'}},'sniffing':{'enabled':True,'destOverride':['http','tls','quic'],'routeOnly':True}}],'outbounds':[server['proxy'],{'tag':'direct','protocol':'freedom'},{'tag':'block','protocol':'blackhole'}],'routing':{'domainStrategy':'IPOnDemand','rules':[{'type':'field','domain':['domain:max.ru','domain:oneme.ru'],'outboundTag':'direct'},{'type':'field','domain':['full:'+d for d in db['domains']],'outboundTag':'direct'},{'type':'field','ip':db['ip'],'outboundTag':'direct'},{'type':'field','network':'tcp,udp','outboundTag':'proxy'}]}}
import time, signal, gzip, hashlib
def setting(key):
    cfg=json.loads(Path('/etc/beryl/settings').read_text())
    return cfg['profiles'][cfg['current']] if key=='url' else cfg[key]

def status(message,names,ready=False):
    if names:
        save('choices',{'key':hashlib.sha256(setting('url').encode()).hexdigest(),'names':names})
    save('status',dict(ready=ready,time=time.strftime('%d.%m %H:%M'),message=message,names=names,country=message.split(' · ')[1] if message.startswith('Работает · ') else ''))
    (D/'status').chmod(0o600)

cache=Path('/etc/beryl/last-good.gz')
def identity():
    import beryl_via
    parts=[setting('url'),setting('server')]
    parts.extend(beryl_via.cache_context(setting('current')))
    return hashlib.sha256(json.dumps(parts).encode()).hexdigest()

def persist(names,summary,next_boot):
    packed=beryl_stream.pack([identity(),names,summary,next_boot])
    if cache.exists() and cache.read_bytes()==packed:
        return
    tmp=cache.with_suffix('.new')
    with tmp.open('wb') as f:
        f.write(packed)
        f.flush()
        os.fsync(f.fileno())
    tmp.replace(cache)

API='127.0.0.1:10085'

import beryl_sites as sites
import beryl_devices as devices
import beryl_features as features
import beryl_link as link,beryl_handover as handover

def prepare(cfg,personal=None,choices=None):
    handover.canonical(cfg)
    cfg['outbounds']=[link.tune(o) if o.get('tag') in ('proxy','beryl-relay') else o for o in cfg['outbounds']]
    # Explicit listener survives a complete replacement of routing rules.
    cfg['api']={'listen':API,'tag':'beryl-api','services':['RoutingService']}
    cfg['inbounds']=[{'tag':'health','listen':'127.0.0.1','port':10809,'protocol':'socks','settings':{'auth':'noauth'}},cfg['inbounds'][-1]]
    rules=cfg['routing']['rules']
    # SOCKS inbound and proxy outbound count different framing bytes.
    # Rebuild the isolated probe outbound even when loading an older cached route.
    cfg['outbounds']=[o for o in cfg['outbounds'] if o.get('tag')!='health-out']
    cfg['outbounds'].append(dict(cfg['outbounds'][0],tag='health-out'))
    rules[:]=[r for r in rules if r.get('inboundTag')!=['health']]
    rules.insert(0,{'type':'field','inboundTag':['health'],'outboundTag':'health-out'})
    rules[:]=[r for r in rules if not (r.get('outboundTag','').startswith('pin-auto-') or (r.get('domain') and r.get('outboundTag')=='proxy' and not r.get('inboundTag')))]
    # Xray treats bare IPv4 literals as /32. Keep all wider masks.
    for rule in rules:
        if rule.get('outboundTag')=='direct':
            addresses=rule.get('ip',[])
            for i,addr in enumerate(addresses):
                if addr.endswith('/32') and ':' not in addr:
                    addresses[i]=addr[:-3]
    sites.merge(rules,sites.load() if personal is None else personal)
    devices.prepare(cfg,devices.config() if choices is None else choices)
    group_signature=features.signature()
    items=features.groups()
    missing=features.prepare(cfg,items)
    import beryl_balance
    if not LIGHT:beryl_balance.prepare(cfg)
    if D.is_dir():save('group-next',dict(key=group_signature,missing=missing))
    for rule in rules:
        rule.pop('ruleTag',None)
    revision=beryl_stream.revision(cfg['routing'])
    for i,rule in enumerate(rules):
        rule['ruleTag']=f'beryl-{revision}-{i}'
    return cfg

def rpc(method,*args):
    return subprocess.check_output(['xray','api',method,'-s',API,'-t','45',*args],
                                   stderr=subprocess.DEVNULL,timeout=60)

def legacy_api():
    if not Path('/bin/opkg').exists() and not Path('/usr/bin/opkg').exists():return False
    result=subprocess.run(['xray','api'],capture_output=True,timeout=5,text=True)
    commands={line.split()[0] for line in (result.stdout+result.stderr).splitlines() if line.strip()}
    return 'lsrules' not in commands and {'adrules','statssys','ado'}<=commands

def legacy_health():
    return 'NumGoroutine' in json.loads(rpc('statssys'))

def verify_rules(routing):
    if legacy_api():
        if not legacy_health():raise RuntimeError('No Xray API')
        return
    expected=[(r['ruleTag'],r['outboundTag']) for r in routing['rules']]
    actual=[(r['ruleTag'],r['tag']) for r in json.loads(rpc('lsrules'))['rules']]
    if actual!=expected:
        raise RuntimeError('Unexpected routing version')

def replace_rules(routing):
    import beryl_exit
    routing=beryl_exit.routing(routing)
    path=D/'routing.json'
    save(path.name,{'routing':routing})
    try:
        result=rpc('adrules',str(path))
        if legacy_api() and json.loads(result)!={}:raise RuntimeError('Xray did not acknowledge routing')
        verify_rules(routing)
    finally:
        path.unlink(missing_ok=True)

def update_live(current,routing):
    handover.remap(routing,current['outbounds'][0]['tag'])
    old=current['routing']
    if old==routing:
        import beryl_exit
        verify_rules(beryl_exit.routing(old))
        return False
    try:
        replace_rules(routing)
        save('active.json',dict(current,routing=routing))
    except Exception:
        replace_rules(old)
        raise
    return True

def arm():
    if not (D/'armed').exists():
        subprocess.run(['/usr/libexec/beryl-fw','start'],check=True)
        (D/'armed').write_text(Path('/proc/uptime').read_text().split()[0])

def main():
    import beryl_exit
    for path in (beryl_exit.STATE,beryl_exit.FAULT):path.unlink(missing_ok=True)
    D.mkdir(mode=0o755,exist_ok=True)
    D.chmod(0o700)
    started=time.monotonic()
    steps=[]
    def stage(key):
        try:
            steps.append([key,round(time.monotonic()-started,1)])
            save('startup',dict(start=started,steps=steps[-16:]))
        except OSError:pass
    stage('cache')
    refresh=Path('/tmp/beryl.refresh')
    child=None
    names=[]
    due=0
    interval=int(setting('interval') or 24)*3600
    def stop(*args):
        raise SystemExit
    signal.signal(signal.SIGTERM,stop)
    def run():
        devices.identify28('proxy',setting('current'),wanted)
        return subprocess.Popen(['xray','run','-config',str(D/'active.json')],env=dict(os.environ,GOGC='55',GOMEMLIMIT='48MiB'),stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    summary=''
    applied=None
    retry_sites=0
    import threading
    usage={}
    stop_stats=threading.Event()
    sampler=threading.Thread(target=devices.collect,args=(lambda:child,stop_stats),daemon=True)
    if not LIGHT:sampler.start()
    applied_devices=None
    group_key=None
    group_retry=0
    def mark_groups():
        nonlocal group_key,group_retry
        result=read('group-next')
        group_key=result['key']
        group_retry=time.monotonic()+30 if result['missing'] else float('inf')
        save('group-status',result)
    choices=devices.config()
    (D/'sites-state').unlink(missing_ok=True)
    wanted=setting('server')
    template=None
    try:
        import beryl_safety
        if not cache.exists():beryl_safety.recover()
        if cache.exists():
            try:
                key,oldnames,description,cached=json.loads(gzip.decompress(cache.read_bytes()))
                template=cached
                if key==identity():
                    wanted=resolve(oldnames,wanted)
                    if ' · ' in description and '№' not in description:
                        wanted=description.split(' · ')[1]
                    description=re.sub(r'№[0-9]+',lambda _:wanted,description)
                    template=None
                    personal=sites.load()
                    stage('cached')
                    save('active.json',prepare(cached,personal,choices))
                    stage('xray')
                    child=run()
                    for attempt in range(100):
                        if child.poll() is not None:
                            child=None
                            raise RuntimeError()
                        if any(has_listener(Path('/proc/net/'+proto)) for proto in ('tcp','tcp6')):
                            break
                        time.sleep(.1)
                    stage('routes')
                    arm()
                    devices.install(choices)
                    applied_devices=choices
                    mark_groups()
                    applied=personal
                    save('sites-state',dict(applied=applied))
                    try: devices.switched(wanted)
                    except OSError: pass
                    names,summary=oldnames,description
                    stage('ready')
                    status(summary+' · из памяти',names,bool(child and child.poll() is None))
                    due=time.monotonic()+60 if interval else float('inf')
                del cached
            except Exception:
                if not child and beryl_safety.recover():
                    raise RuntimeError('restored verified cache')
                due=0
        while True:
            if child and child.poll() is not None:
                status('Xray остановился',names)
                sys.exit(1)
            if child:
                try:beryl_exit.tick(sys.modules[__name__])
                except Exception:pass
                result27=handover.handle(sys.modules[__name__],summary)
                if result27:
                    wanted,names,summary=result27
                    due=time.monotonic()+interval if interval else float('inf')
                try:
                    if not LIGHT:devices.refresh_clients(usage)
                except Exception: pass
            if child and time.monotonic()>=retry_sites:
                try:
                    personal=sites.load()
                    choices=devices.config()
                    if personal!=applied or choices!=applied_devices or group_key!=features.signature() or time.monotonic()>=group_retry:
                        current=read('active.json')
                        updated=prepare(dict(current,routing=dict(current['routing'],rules=[dict(r) for r in current['routing']['rules']]),inbounds=[dict(current['inbounds'][-1])]),personal,choices)
                        devices.add_servers(current,updated,rpc)
                        update_live(current,updated['routing'])
                        devices.install(choices)
                        applied_devices=choices
                        mark_groups()
                        del current,updated
                        applied=personal
                        save('sites-state',dict(applied=applied))
                except Exception:
                    retry_sites=time.monotonic()+15
                    if group_key!=features.signature():save('group-status',dict(error=True))
                    if choices!=applied_devices: save('clients-state',dict(error=True))
                    if personal!=applied:save('sites-state',dict(error=True))
                finally:current=updated=None
            if time.monotonic()>=due or refresh.exists():
                import beryl_plus
                guard=beryl_plus.guard('work.lock',False) if child else None
                if child and not guard:
                    time.sleep(2)
                    continue
                refresh.unlink(missing_ok=True)
                phase='подписка'
                try:
                    if not child:stage('feed')
                    status(summary+' · обновление подписки' if child else 'Загрузка подписки',names,bool(child and child.poll() is None))
                    current=None
                    note=''
                    try:
                        import beryl_health as health
                        if not child and template is not None and os.environ.get('BERYL_RESERVE')=='1':
                            entries=health.load()
                        else:
                            try:
                                source=setting('url')
                                import beryl_catalog as catalog
                                cached_entries=catalog.read(source).get('entries') if not child and os.environ.pop('BERYL_PICK','') else None
                                entries=cached_entries or subscription(source)
                                if not cached_entries:
                                    try:catalog.remember(source,entries)
                                    except (OSError,ValueError):pass
                                if source!=setting('url'): raise ValueError()
                                try: health.store(entries)
                                except OSError: pass
                            except Exception:
                                entries=health.load()
                                note=' · подписка из памяти'
                        names=[e['name'] for e in entries]
                        phase='сервер недоступен'
                        wanted=resolve(names,wanted)
                        index=options(names).get(wanted,-1)
                        if not 0<=index<len(entries) or not entries[index]['proxy']:
                            raise ValueError()
                        selected=entries[index]
                    except Exception:
                        if not child: raise
                        selected={'proxy':read('active.json')['outbounds'][0]}
                        note=' · '+phase+' — текущий узел сохранён'
                    phase='белый список'
                    if not child:stage('lists')
                    status(summary+' · фоновое обновление списков' if child else 'Подключение · '+wanted,names,bool(child and child.poll() is None))
                    personal=sites.load()
                    choices=devices.config()
                    fast=not child and template is not None
                    import beryl_via
                    if fast:
                        cfg=prepare(beryl_via.attach(dict(template,outbounds=[selected['proxy'],*template['outbounds'][1:]]),setting('current'),wanted),personal,choices)
                        counts=description.split(' · ',2)[-1]
                        db=None
                    else:
                        db=whitelist()
                        cfg=prepare(beryl_via.attach(config(db,selected),setting('current'),wanted),personal,choices)
                        counts=f"{len(db['domains'])} доменов · {db['addresses']} IP"

                    cfg['inbounds'][-1]['streamSettings']={'sockopt':{'tproxy':'tproxy'}}
                    db=None
                    save('next.json',cfg)
                    if not child:stage('validate')
                    phase='проверка Xray'
                    subprocess.run(['xray','run','-test','-config',str(D/'next.json')],check=True,timeout=90,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
                    if child:
                        # Both scheduled and manual refresh preserve the running outbound.
                        phase='применение правил Xray'
                        (D/'next.json').unlink(missing_ok=True)
                        current=read('active.json')
                        devices.add_servers(current,cfg,rpc)
                        changed=update_live(current,cfg['routing'])
                        result='правила обновлены' if changed else 'правила без изменений'
                        if current['outbounds'][0]!=cfg['outbounds'][0]:
                            note=' · новые параметры узла при следующем запуске'
                    else:
                        if not child:stage('xray')
                        phase='запуск Xray'
                        (D/'next.json').replace(D/'active.json')
                        dns_metadata(cfg)
                        child=run()
                        time.sleep(2)
                        if child.poll() is not None:
                            child=None
                            raise RuntimeError()
                        result='обновлено'
                    phase='маршрутизация'
                    if result=='обновлено':stage('routes')
                    arm()
                    devices.install(choices)
                    applied_devices=choices
                    mark_groups()
                    applied=personal
                    save('sites-state',dict(applied=applied))
                    summary=f"Работает · {wanted} · {counts}"
                    if result=='обновлено':
                        stage('ready')
                        try: devices.switched(wanted)
                        except OSError: pass
                    phase='сохранение на следующий запуск'
                    current=None
                    persist(names,summary,cfg)
                    if not fast: save("lists-ok",time.time())
                    status(summary+' · '+result+note,names,bool(child and child.poll() is None))
                    template=cached=None
                    del cfg,db,current
                    due=time.monotonic()+(60 if fast or note==' · подписка из памяти' else interval) if interval else float('inf')
                except Exception:
                    if not child:
                        stage('failed')
                        if beryl_safety.recover():raise RuntimeError('restored verified cache')
                    status('Ошибка — '+phase+(' · сохранён прежний процесс' if child else ' · VPN не запущен'),names)
                    due=time.monotonic()+60 if interval else float('inf')
                finally:
                    try:(D/'next.json').unlink(missing_ok=True)
                    except OSError:pass
                    if guard:guard.close()
                    cfg=db=current=entries=cached_entries=selected=None
                    import gc
                    gc.collect()
            time.sleep(2)
    finally:
        stop_stats.set()
        if not LIGHT:sampler.join(timeout=5)
        try:link.sync()
        except Exception:pass
        try:
            if not LIGHT:devices.sync()
        except Exception: pass
        if child and child.poll() is None:
            child.terminate()
            child.wait()
if __name__=='__main__':
    main()
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_archive.py" <<'BERYL_FILE'
"""Portable settings only. No shell, system secrets, tar paths or Xray configs."""
import base64,gzip,hashlib,hmac,io,json,os,secrets,subprocess as sp,sys,tempfile,time
from datetime import date
import beryl_devices as dev,beryl_plus as plus,beryl_groups,beryl_sites
from beryl_devices import D,P,read,write,atomic
FILES=('settings','preferences','sites','devices','switches','ts-history.json','via.json','groups.json','protection.json','link.json','balance.json','usage.gz')
LIMIT=4194304
SIZE=12000

def snapshot():
    data={n:json.loads((P/n).read_bytes()) for n in FILES if n not in ('sites','usage.gz') and (P/n).exists()}
    data.update(sites=beryl_sites.load())
    data['usage.gz']=dev.history().get('days',{})
    return data

def validate(data):
    if set(data)-set(FILES):raise ValueError()
    c=data['settings']
    if set(c)-{'profiles','current','server','interval','enabled','auto','preferred','home'}:raise ValueError()
    if type(c['enabled'])!=bool or type(c.get('auto',True))!=bool or not 0<=int(c['interval'])<=720:raise ValueError()
    if not isinstance(c['server'],str) or not isinstance(c['current'],str) or (c['enabled'] or c['current']) and c['current'] not in c['profiles']:raise ValueError()
    for name,url in c['profiles'].items():
        if not 0<len(name)<=60:raise ValueError()
        beryl_groups.origin(url)
    if data.get('protection.json',{'mode':'normal'}).get('mode') not in ('normal','strict','emergency'):raise ValueError()
    import beryl_features
    beryl_features.validate(data.get('groups.json',[]))
    import beryl_link
    if 'balance.json' in data:
        import beryl_balance
        beryl_balance.validate(data['balance.json'])
    if 'link.json' in data:beryl_link.validate(data['link.json'])
    if 'preferences' in data:plus.validate(data['preferences'])
    if beryl_sites.normalize('\n'.join(data['sites']))!=data['sites']:raise ValueError()
    for k,v in data.get('devices',{}).items():
        if k!='guest' and not dev.macpat.fullmatch(k):raise ValueError()
        if v not in ('list','direct','proxy') and not v.startswith('pin:'):raise ValueError()
    if 'via.json' in data:
        r=data['via.json']
        if r['profile']==r['via_profile'] or not all(n in c['profiles'] for n in (r['profile'],r['via_profile'])):raise ValueError()
        if not all(isinstance(n,str) and n.strip() for n in [r['server'],r['via_server']]+r.get('extra_servers',[])):raise ValueError()
    for day,counts in data['usage.gz'].items():
        date.fromisoformat(day)
        for pair in counts.values():
            if not isinstance(pair,list) or len(pair)!=2 or not all(type(v)==int and v>=0 for v in pair):raise ValueError()
    for e in data.get('switches',{}).get('events',[]):
        if len(e)!=4 or not all(isinstance(v,str) for v in e[:3]):raise ValueError()
    for e in data.get('ts-history.json',{}).get('events',[]):
        if not all(isinstance(e[k],str) for k in ('start','end','reason')) or type(e['seconds'])!=int:raise ValueError()

def crypt(password,raw,decrypt=False):
    key=password.encode()
    if not 12<=len(password)<=256 or any(v in key for v in (0,10,13)):raise ValueError()
    def mac(body):
        derived=hashlib.pbkdf2_hmac('sha256',key,b'KVPN1-mac'+body[5:21],200000)
        return hmac.digest(derived,body,'sha256')
    if decrypt:
        if not raw.startswith(b'KVPN1') or not hmac.compare_digest(mac(raw[:-32]),raw[-32:]):raise ValueError()
        raw=raw[21:-32]
    with tempfile.NamedTemporaryFile(dir=D) as tmp:
        tmp.write(key+b'\n')
        tmp.flush()
        out=sp.run(['openssl','enc','-aes-256-cbc','-pbkdf2','-iter','200000','-md','sha256','-pass','file:'+tmp.name,'-d' if decrypt else '-e'],input=raw,capture_output=True,check=True,timeout=30).stdout
    if decrypt:return out
    body=b'KVPN1'+secrets.token_bytes(16)+out
    return body+mac(body)

def pack(data,password):
    validate(data)
    raw=json.dumps(data).encode()
    if len(raw)>LIMIT:raise ValueError()
    return base64.b64encode(crypt(password,gzip.compress(raw))).decode()

def unpack(blob,password):
    raw=crypt(password,base64.b64decode(blob,validate=True),True)
    with gzip.GzipFile(fileobj=io.BytesIO(raw)) as z:raw=z.read(LIMIT+1)
    if len(raw)>LIMIT:raise ValueError()
    data=json.loads(raw)
    validate(data)
    return data

def restore(data):
    validate(data)
    import beryl_update
    lock=beryl_update.lock()
    if not lock:raise RuntimeError()
    def service(action):sp.run(['/etc/init.d/beryl',action],check=True,timeout=60)
    with lock,plus.guard('work.lock'):
        service('stop')
        files=FILES+('reserve','last-good.gz','verified.gz')
        try:
            old={n:(P/n).read_bytes() for n in files if (P/n).exists()}
            try:
                for n in files:
                    if n not in data:(P/n).unlink(missing_ok=True)
                    elif n=='sites':atomic(P/n,'\n'.join(data[n]).encode())
                    elif n=='usage.gz':atomic(P/n,gzip.compress(json.dumps(data[n]).encode()))
                    else:write(P/n,data[n])
                for n in ('traffic','probe','choices','quality'):(D/n).unlink(missing_ok=True)
                for f in D.glob('catalog-*'):f.unlink()
            except Exception:
                for n in files:
                    if n in old:atomic(P/n,old[n])
                    else:(P/n).unlink(missing_ok=True)
                raise
        finally:service('start')
    plus.log('Копия · импорт завершён')

def bundle(blob):
    import beryl_update as u,zipfile
    current=u.read(u.ROOT/'current')
    if current['version']!=u.VERSION:raise ValueError()
    script=u.local(current)
    out=io.BytesIO()
    with zipfile.ZipFile(out,'w',compression=zipfile.ZIP_DEFLATED) as z:
        z.writestr('install-openwrt25.sh',script)
        z.writestr('settings.kvpn',blob)
        z.writestr('SHA256SUMS',current['sha256']+'  install-openwrt25.sh\n'+hashlib.sha256(blob.encode()).hexdigest()+'  settings.kvpn\n')
        z.writestr('README.txt','Kolynchek VPN '+u.VERSION+'\nПосле прошивки подключите интернет. Проверьте происхождение архива и контрольные суммы. Скопируйте установщик на Beryl.\nsh install-openwrt25.sh --check\nsh install-openwrt25.sh\nВ LuCI → Kolynchek VPN → Настройки выберите settings.kvpn, проверьте копию и восстановите её с паролем. Затем выполните sh install-openwrt25.sh --verify.\nНастройки OpenWrt, AdGuard Home и авторизация Tailscale настраиваются отдельно.')
    return base64.b64encode(out.getvalue()).decode()

def action(op,x):
    path=D/'transfer'
    with plus.guard('transfer.lock'):
        if op in ('export','bundle'):
            blob=pack(snapshot(),x['password'])
            if op=='bundle':blob=bundle(blob)
            token=secrets.token_hex(16)
            write(path,[token,blob])
            return dict(token=token,size=len(blob))
        if op=='begin':
            token=secrets.token_hex(16)
            write(path,[token,''])
            return dict(token=token)
        token,blob=read(path,[])
        if token!=x['token'] or time.time()-path.stat().st_mtime>900:raise ValueError()
        if op=='read':
            i=int(x['offset'])
            return dict(chunk=blob[i:i+SIZE])
        if op=='append' and len(x['chunk'])<=SIZE and len(blob)==x['offset'] and len(blob)<2*LIMIT:
            write(path,[token,blob+x['chunk']])
            return dict(ok=True)
        if op not in ('verify','restore'):raise ValueError()
        data=unpack(blob,x['password'])
        path.unlink()
        if op=='restore':
            with tempfile.TemporaryFile(dir=D) as f:
                f.write(json.dumps(data).encode())
                f.seek(0)
                sp.Popen([sys.executable,'-B',__file__],stdin=f,stdout=sp.DEVNULL,stderr=sp.DEVNULL,start_new_session=True)
        return dict(ok=True,count=len(data['settings']['profiles']),days=len(data['usage.gz']))
if __name__=='__main__':restore(json.load(sys.stdin))
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_balance.py" <<'BERYL_FILE'
"""Experimental, opt-in TCP distribution with sticky service exits."""
import json,hashlib,time,subprocess as sp
from beryl_devices import D,P,read,write
from beryl_plus import guard
import beryl_sites
FILE=P/'balance.json'
PLAN=D/'balance-plan'
DEFAULT=dict(enabled=False,pool=[],services=[],fixed=[],floor=10,split=True,unknown=False)
SERVICES={
 'YouTube':('https://www.youtube.com/generate_204',['youtube.com','youtu.be','googlevideo.com','ytimg.com','youtube-nocookie.com','youtubei.googleapis.com','youtube.googleapis.com','yt3.ggpht.com']),
 'Netflix':('https://www.netflix.com/',['netflix.com','nflxvideo.net','nflximg.net','nflxso.net','nflxext.com']),
 'Spotify':('https://open.spotify.com/',['spotify.com','scdn.co','spotifycdn.com']),
 'ChatGPT':('https://chatgpt.com/',['chatgpt.com','openai.com','oaistatic.com','oaiusercontent.com']),
 'Instagram':('https://www.instagram.com/',['instagram.com','cdninstagram.com']),
 'Telegram':('https://telegram.org/',['telegram.org','t.me','telegram.me','telesco.pe'])}
FIXED=['paypal.com','stripe.com','apple.com','icloud.com','accounts.google.com','login.live.com','microsoftonline.com','visa.com','mastercard.com','sberbank.ru','tbank.ru','gosuslugi.ru','bank.ru','alfabank.ru']
def config():return read(FILE,DEFAULT)
def validate(x):
    if set(x)!=set(DEFAULT) or any(type(x[k])!=bool for k in ('enabled','split','unknown')):raise ValueError()
    if type(x['floor'])!=int or not 0<=x['floor']<=90:raise ValueError()
    if not all(type(x[k])==list for k in ('pool','fixed','services')):raise ValueError()
    if len(x['pool'])>4 or len(x['services'])>len(SERVICES) or not set(x['services'])<=SERVICES.keys():raise ValueError()
    if len(x['fixed'])>80 or beryl_sites.normalize('\n'.join(x['fixed']))!=x['fixed']:raise ValueError()
    for pair in x['pool']:
        if type(pair)!=list or len(pair)!=2 or not all(isinstance(s,str) and 0<len(s)<=200 for s in pair):raise ValueError()
    if len(set(map(tuple,x['pool'])))!=len(x['pool']):raise ValueError()
    if x['enabled'] and (len(x['pool'])<(2 if x['split'] else 1) or not (x['split'] or x['services'])):raise ValueError()
def digest(x):return hashlib.sha256(json.dumps(x,sort_keys=True).encode()).hexdigest()
def key(x):
    cfg=read(P/'settings',{})
    return digest([x,cfg.get('profiles',{}),read(P/'via.json',{})])
def allowed(q,x,now):
    if q.get('expire') and q['expire']<=now:return 'Срок истёк'
    if not q.get('total') or q.get('download') is None or q.get('upload') is None:
        return '' if x['unknown'] else 'Квота неизвестна'
    return 'Порог квоты' if (q['download']+q['upload'])*100>=q['total']*(100-x['floor']) else ''
def measure(port,service):
    try:
        r=sp.run(['curl','-q','-s','--noproxy','','--proxy','socks5h://127.0.0.1:'+str(port),'-m','5','-o','/dev/null','-w','%{http_code} %{time_starttransfer}',SERVICES[service][0]],capture_output=True,timeout=7,check=True)
        status,delay=r.stdout.split()
        if 200<=int(status)<400:return max(1,round(float(delay)*1000))
    except Exception:pass
def select(x,rows,old):
    good=[i for i,r in enumerate(rows) if r['ok']]
    routes={}
    for service in x['services']:
        options=[i for i in good if rows[i]['ms'].get(service)]
        if not options:continue
        prev=old.get(service)
        routes[service]=prev if prev in options else min(options,key=lambda i:rows[i]['ms'][service])
    return dict(pool=good if x['split'] else [],services=routes)
def scan(x,identity,prev):
    import beryl_catalog as catalog,beryl_health as h,beryl_features as f
    cfg=catalog.config()
    rows=[]
    for profile,name in x['pool']:
        if key(config())!=identity:return
        row=dict(ok=False,ms={},reason='Недоступен')
        rows.append(row)
        try:
            chain=f.resolve(dict(profile=profile,server=name))
            profiles=[profile]
            if len(chain)>1:profiles.append(read(P/'via.json',{})['via_profile'])
            for owner in profiles:
                entries=catalog.read(cfg['profiles'][owner]).get('entries') or [{}]
                reason=allowed(entries[0].get('quota') or {},x,time.time())
                if reason:
                    row['reason']=reason;break
            else:
                def test(port):
                    row['ms']={s:measure(port,s) for s in x['services']}
                    return True
                with guard('work.lock'):
                    if key(config())!=identity:return
                    entries=catalog.read(cfg['profiles'][profile]).get('entries') or (h.load() if profile==cfg['current'] else [])
                    proxy=entries[catalog.b.options([e['name'] for e in entries])[name]]['proxy']
                    if h.candidate(proxy,name,profile,test):
                        row.update(ok=True,reason='HTTPS OK',fingerprint=digest(chain))
        except Exception:continue
    if key(config())!=identity:return
    plan=select(x,rows,prev.get('services',{}))
    write(PLAN,dict(plan,key=identity,rows=rows,time=int(time.time())))
def worker(immediate=False):
    while True:
        if not immediate:time.sleep(5)
        immediate=False
        try:
            x=config()
            if not x.get('enabled'):return
            if not (D/'armed').exists():continue
            k=key(x);old=read(PLAN,{})
            if old.get('key')!=k:old={}
            if time.time()-old.get('time',0)<900 and not (D/'balance-force').exists():continue
            (D/'balance-force').unlink(missing_ok=True)
            with guard('balance.lock'):scan(x,k,old)
        except Exception:time.sleep(30)
def state():
    x=config()
    p=read(PLAN,{}) if x['enabled'] else {}
    if p and (p.get('key')!=key(x) or not 0<=time.time()-p['time']<2100):p={}
    return x,p
def status():
    x,p=state()
    lock=guard('balance.lock',False)
    if lock:lock.close()
    return dict(config=x,plan=p,busy=not lock,services=list(SERVICES))
def signature():
    x,p=state()
    return digest([x,p.get('pool'),p.get('services'),[r.get('fingerprint') for r in p.get('rows',[])]])
def save(x):
    validate(x)
    if x['enabled']:
        import beryl_features as f
        for profile,name in x['pool']:f.resolve(dict(profile=profile,server=name))
    write(FILE,x)
    if x['enabled']:(D/'balance-force').touch()
    else:
        PLAN.unlink(missing_ok=True)
        (D/'balance-force').unlink(missing_ok=True)
def ranges(index,count):
    return ','.join('%d-%d'%(i*256+1,min((i+1)*256,65535)) for i in range(index,256,count))
def prepare(cfg):
    import beryl_features as f,beryl_devices as dev,beryl_link as link
    x,p=state()
    if not p:return
    rules=cfg['routing']['rules']
    pos=next(i for i,r in enumerate(rules) if r.get('network')=='tcp,udp' and r['outboundTag']=='proxy' and not r.get('inboundTag'))
    tags={}
    for i in sorted(set(p['pool'])|set(p['services'].values())):
        owner,name=x['pool'][i]
        try:
            chain=f.resolve(dict(profile=owner,server=name))
            if digest(chain)!=p['rows'][i]['fingerprint']:raise ValueError()
        except Exception:
            (D/'balance-force').touch()
            continue
        tag='pin-auto-'+digest([owner,name,chain])[:20]
        proxy=dict(link.tune(chain[0]),tag=tag)
        if len(chain)>1:
            relay=tag+'-relay'
            cfg['outbounds'].append(dict(link.tune(chain[1]),tag=relay))
            stream=proxy['streamSettings']
            proxy['streamSettings']=dict(stream,sockopt=dict(stream['sockopt'],dialerProxy=relay))
        cfg['outbounds'].append(proxy)
        dev.identify28(tag,owner,name)
        tags[i]=tag
    auto=[]
    def domains(names,target):
        auto.append(dict(type='field',domain=['domain:'+n for n in names],outboundTag=target))
    domains(FIXED+x['fixed'],'proxy')
    for s,(_,names) in SERVICES.items():
        domains(names,tags.get(p['services'].get(s),'proxy'))
    pool=[tags[i] for i in p['pool'] if i in tags]
    for i,tag in enumerate(pool):
        auto.append(dict(type='field',network='tcp',sourcePort=ranges(i,len(pool)),outboundTag=tag))
    rules[pos:pos]=auto
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_bench.py" <<'BERYL_FILE'
import os,subprocess as sp,sys,time,statistics
from pathlib import Path
import beryl_plus as plus
from beryl_devices import D,write
OUT=D/'benchmark'

def cpu():
    data=[]
    for line in Path('/proc/stat').read_text().splitlines():
        if line.startswith('cpu') and line[3].isdigit():
            a=list(map(int,line.split()[1:9]))
            data.append((sum(a),sum(a[3:5])))
    return data

def sample(tunnel):
    route=['--proxy','socks5h://127.0.0.1:10809','--noproxy',''] if tunnel else ['--noproxy','*']
    before=cpu()
    r=sp.run(['curl','-q','-4fsS','-m','15',*route,'-o','/dev/null','-w','%{size_download} %{speed_download}','https://speed.cloudflare.com/__down?bytes=8388608'],capture_output=True,timeout=18,check=True)
    total,rate=map(float,r.stdout.split())
    if total!=8388608:raise ValueError()
    busy=[round(100*(1-(i-j)/(a-b))) for (a,i),(b,j) in zip(cpu(),before) if a>b]
    return [round(rate*8e-6,2),max(busy,default=0)]

def summarize(rows):
    direct=rows[::2];vpn=rows[1::2]
    base=statistics.median(r[0] for r in direct)
    typical=statistics.median(r[0] for r in vpn)
    hint='cpu' if statistics.median(r[1] for r in vpn)>=90 else 'path' if typical<base*.75 else 'similar'
    return dict(direct=base,vpn=typical,peak=max(r[0] for r in vpn),hint=hint)

def start():
    lock=plus.guard('bench.lock',False)
    if not lock:raise ValueError()
    with lock:
        write(OUT,dict(running=True,count=0))
        sp.Popen([sys.executable,'-B',__file__],pass_fds=(lock.fileno(),),stdin=sp.DEVNULL,stdout=sp.DEVNULL,stderr=sp.DEVNULL,start_new_session=True)

def main():
    rows=[]
    try:
        with plus.guard('work.lock'):
            def identity():return (D/'active.json').stat().st_ino
            key=identity()
            for i in range(6):
                rows.append(sample(i%2))
                if key!=identity():raise RuntimeError()
                write(OUT,dict(running=True,count=len(rows)))
            write(OUT,dict(rows=rows,time=time.strftime('%d.%m %H:%M'),**summarize(rows)))
    except Exception:write(OUT,dict(error=True))
if __name__=='__main__':main()
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_build.py" <<'BERYL_FILE'
LIGHT=True
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_catalog.py" <<'BERYL_FILE'
"""Private per-subscription cache in tmpfs. Only labels reach LuCI."""
import fcntl, hashlib, json, subprocess, sys, time
from pathlib import Path
import beryl as b

def config():
    return json.loads(Path('/etc/beryl/settings').read_text())

def key(url):
    return 'catalog-'+hashlib.sha256(url.encode()).hexdigest()

def read(url):
    try:return b.read(key(url))
    except (OSError,ValueError):return {}

def labels(entries):
    return list(b.options([e['name'] for e in entries]))

def remember(url,entries):
    if not any(e['proxy'] for e in entries):raise ValueError()
    b.save(key(url),dict(entries=entries,stamp=int(time.time()),until=time.monotonic()+3600*int(config()['interval'] or 24)))

def refresh():
    cfg=config()
    valid={key(u) for u in cfg['profiles'].values()}
    for p in b.D.glob('catalog-*'):
        if p.name not in valid:p.unlink(missing_ok=True)
    for name,url in cfg['profiles'].items():
        old=read(url)
        if name==cfg['current'] and not old:
            try:
                import beryl_health as h
                if h.key()==key(url)[8:]:
                    remember(url,h.load())
                    continue
            except (OSError,KeyError,ValueError):pass
        if name==cfg['current'] and old and not old.get('error'):continue
        if old.get('until',0)>time.monotonic():continue
        try:
            entries=b.subscription(url)
            if config()['profiles'].get(name)==url:remember(url,entries)
        except Exception:
            old.update(error=True,until=time.monotonic()+120)
            b.save(key(url),old)

def state(s):
    if s.get('error'):return
    try:cfg=config()
    except (OSError,ValueError):return
    groups=[]
    pending=False
    for name,url in cfg['profiles'].items():
        data=read(url)
        names=labels(data.get('entries',[]))
        current=name==s.get('current')
        if current and s.get('countries'):names=s['countries']
        due=not data or (time.monotonic()>=data['until'] and
                         (data.get('error') or (not current and int(cfg['interval'])>0)))
        pending=pending or due
        nested=(data.get('entries') or [{}])[0].get('groups',[])
        groups.append(dict(profile=name,names=names,stamp=data.get("stamp"),quota=(data.get("entries") or [{}])[0].get("quota",{}),nested=nested,loading=bool(due),error=bool(data.get('error'))))
    s['catalog']=groups
    if pending or len(list(b.D.glob('catalog-*')))>len(set(cfg['profiles'].values())):
        with (b.D/'catalog.lock').open('a') as lock:
            try:fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
            except BlockingIOError:return
            subprocess.Popen([sys.executable,'-B',__file__],pass_fds=(lock.fileno(),),
                start_new_session=True,stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)

if __name__=='__main__':refresh()
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_countries.py" <<'BERYL_FILE'
def options(names):
    result={}
    for i,name in enumerate(names):
        if name.startswith('Недоступен —'): continue
        base=' '.join(name.split()).replace(' · ',' — ')[:180] or 'Сервер'
        if base.isdecimal(): base='Сервер '+base
        label=base
        n=1
        while label in result:
            n+=1
            label=f'{base} ({n})'
        result[label]=i
    return result

def resolve(names,choice,choices=None):
    if choices is None:choices=options(names)
    if choice.isdecimal() and 0<int(choice)<=len(names):
        return next((k for k,i in choices.items() if i==int(choice)-1),'')
    return choice or next(iter(choices),'')
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_cudy.py" <<'BERYL_FILE'
"""Opt-in Cudy storage migration. Never change binaries used by running daemons."""
import fcntl, hashlib, os, shutil, subprocess as sp, sys, tempfile
from pathlib import Path
STORE=Path('/usr/lib/cudy-vpn')
BIN=Path('/tmp/cudy-vpn-bin')
INIT=Path('/etc/init.d/cudy-vpn-bin')
PROGRAMS=('xray','dnscrypt-proxy')
BOOT=r'''#!/bin/sh /etc/rc.common
# Kolynchek Cudy dual loader v1
START=17
start() {
 local n d=/tmp/cudy-vpn-bin s=/usr/lib/cudy-vpn m x t result=0
 umask 077
 mkdir -p "$d" || return 1
 [ ! -L "$d" ] && [ -O "$d" ] || return 1
 chmod 700 "$d" || return 1
 for n in xray dnscrypt-proxy; do
  [ -x "$d/$n" ] && continue
  m="$d/.$n-ro"
  x="$s/$n.sqfs"
  t="$d/$n.new"
  rm -f "$t"
  if [ -s "$s/$n.xz" ]; then
   xz -dc "$s/$n.xz" >"$t" || { rm -f "$t"; result=1; continue; }
  else
   [ -s "$x" ] && [ "$(sha256sum "$x" | cut -d' ' -f1)" = "$(cat "$x.sha256")" ] || { result=1; continue; }
   if [ ! -f "$s/force-ram" ] && mkdir -p "$m" && mount -t squashfs -o loop,ro,nosuid,nodev "$x" "$m"; then
    if [ -x "$m/$n" ] && ln -s "$m/$n" "$d/$n"; then continue; fi
    umount "$m"
   fi
   logger -t kolynchek "Cudy: RAM fallback $n"
   unsquashfs -processors 1 -mem 16M -cat "$x" "$n" >"$t" || { rm -f "$t"; result=1; continue; }
  fi
  chmod 755 "$t" && mv "$t" "$d/$n" || result=1
 done
 return "$result"
}
'''

def require(ok,reason):
    if not ok:raise RuntimeError(reason)

def sha(p):
    with p.open('rb') as src:return hashlib.file_digest(src,'sha256').hexdigest()

def check_stream(cmd,source):
    with sp.Popen(cmd,stdout=sp.PIPE) as proc:
        digest=hashlib.file_digest(proc.stdout,'sha256')
        require(proc.wait()==0 and digest.hexdigest()==sha(source),'Распакованный файл отличается от оригинала')

def atomic(path,raw,mode=0o600):
    tmp=path.with_name(path.name+'.new')
    try:
        with tmp.open('xb') as f:
            os.fchmod(f.fileno(),mode)
            f.write(raw)
            f.flush()
            os.fsync(f.fileno())
        tmp.replace(path)
        os.sync()
    finally:tmp.unlink(missing_ok=True)

def space(free,image,old):
    return free-image>=2*1024**2 and free-image+old>=7*1024**2

def convert(n,restore=False):
    old=STORE/(n+('.sqfs' if restore else '.xz'))
    dst=STORE/(n+('.xz' if restore else '.sqfs'))
    src=BIN/n
    if not old.exists():
        require(dst.is_file(),'Отсутствуют файлы '+n)
        return
    if dst.exists():
        # Both can survive an interrupted rename. The old file remains authoritative.
        require(not dst.is_symlink() and dst.is_file(),'Некорректный файл '+n)
    if restore:
        require(not src.is_symlink(),'Сначала выполните ram и перезагрузите Cudy')
    cat=['unsquashfs','-processors','1','-mem','16M','-cat']
    def verify(path,is_xz):
        check_stream(['xz','-dc',path] if is_xz else cat+[path,n],src)
    verify(old,not restore)
    if dst.exists():
        verify(dst,restore)
        if not restore:
            require((STORE/(n+'.sqfs.sha256')).read_text().strip()==sha(dst),'Неверный хеш образа')
        old.unlink()
        os.sync()
        return
    print('Подготовка',n,flush=True)
    with tempfile.TemporaryDirectory(dir='/tmp',prefix='kol-image-') as name:
        work=Path(name)
        candidate=work/dst.name
        if restore:
            with candidate.open('wb') as out:sp.run(['xz','-T1','-4','-c',src],stdout=out,check=True)
        else:
            sp.run(['mksquashfs',src,candidate,'-noappend','-comp','xz','-b','256K','-processors','1','-mem','24M','-single-reader','-no-progress','-no-xattrs'],check=True,stdout=sp.DEVNULL)
        require(space(shutil.disk_usage(STORE).free,candidate.stat().st_size,old.stat().st_size),'Недостаточно места для безопасной замены '+n)
        stage=STORE/(dst.name+'.part')
        try:
            with stage.open('xb') as out,candidate.open('rb') as inp:
                shutil.copyfileobj(inp,out)
                out.flush()
                os.fsync(out.fileno())
            require(sha(candidate)==sha(stage),'Ошибка записи образа')
            verify(stage,restore)
            if not restore:
                mount=work/'test'
                mount.mkdir()
                sp.run(['mount','-t','squashfs','-o','loop,ro,nosuid,nodev',stage,mount],check=True)
                try:
                    require(sha(mount/n)==sha(src),'Файл в образе отличается')
                    sp.run([mount/n,'version' if n=='xray' else '-version'],check=True,timeout=15,stdout=sp.DEVNULL)
                finally:sp.run(['umount',mount],check=True)
                atomic(STORE/(n+'.sqfs.sha256'),(sha(stage)+'\n').encode())
            stage.replace(dst)
            os.sync()
            old.unlink()
            os.sync()
            print(n,'готово',dst.stat().st_size,'байт')
        finally:stage.unlink(missing_ok=True)

def main(mode):
    os.umask(0o077)
    require(mode in ('enable','ram','restore'),'Команды: enable | ram | restore')
    require(os.getuid()==0 and Path('/tmp/sysinfo/board_name').read_text().strip()=='cudy,tr3000-v1','Только Cudy TR3000 v1')
    require(INIT.is_file() and not INIT.is_symlink() and STORE.is_dir() and not STORE.is_symlink(),'Требуется Cudy Lite')
    require(not BIN.is_symlink() and BIN.stat().st_uid==0,'Проверьте каталог программ')
    for n,path in zip(PROGRAMS,('/usr/bin/xray','/usr/sbin/dnscrypt-proxy')):
        require(Path(path).readlink()==BIN/n and os.access(BIN/n,os.X_OK),'Неизвестный путь '+n)
    flag=STORE/'force-ram'
    if mode=='ram':
        atomic(flag,b'1')
        print('После перезагрузки программы будут распакованы в ОЗУ.')
        return
    mem=next(int(s.split()[1]) for s in Path('/proc/meminfo').read_text().splitlines() if s.startswith('MemAvailable:'))
    require(mem>=98304 and shutil.disk_usage('/tmp').free>=24*1024**2,'Нужно 96 МиБ доступной ОЗУ и 24 МиБ в /tmp')
    require(shutil.which('unsquashfs') and shutil.which('xz'),'Нужны unsquashfs и xz')
    if mode=='enable':
        require(shutil.which('mksquashfs') and 'squashfs' in Path('/proc/filesystems').read_text() and Path('/dev/loop-control').exists(),'Проверьте поддержку SquashFS и loop')
    if INIT.read_text()!=BOOT:
        require('cudy-vpn-bin' in INIT.read_text() and 'xz -dc' in INIT.read_text(),'Неизвестный загрузчик')
        require(all((STORE/(n+'.xz')).is_file() for n in PROGRAMS),'Неизвестный загрузчик')
        atomic(STORE/'original-init',INIT.read_bytes())
        atomic(INIT,BOOT.encode(),0o755)
    for n in PROGRAMS:convert(n,mode=='restore')
    flag.unlink(missing_ok=True)
    os.sync()
    print('Готово. Перезагрузите роутер для применения.')

if __name__=='__main__':
    try:
        with open('/var/lock/kolynchek-cudy.lock','a') as lock:
            fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
            main(sys.argv[1] if len(sys.argv)==2 else '')
    except Exception as exc:sys.exit('Cudy: '+str(exc))
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_devices.py" <<'BERYL_FILE'
"""MAC-based interception, routing and usage for Beryl LAN clients."""
from beryl_build import LIGHT
import json, os, re, time, subprocess as sp, hashlib, gzip, tempfile, fcntl
from pathlib import Path
from datetime import date,timedelta
from beryl_countries import options
D=Path('/tmp/beryl-vpn')
P=Path('/etc/beryl')
LIMIT=64
BASE=16400
LAN='br-lan'
GUEST='br-guest'
API='127.0.0.1:10085'
macpat=re.compile('(?:[0-9a-f]{2}:){5}[0-9a-f]{2}')
def cpu_totals(path=Path('/proc/stat')):
    with path.open('rb',buffering=512) as f:
        values=list(map(int,f.readline().split()[1:9]))
    return sum(values),sum(values[3:5])

def ram_percent(path=Path('/proc/meminfo')):
    total=available=None
    with path.open('rb',buffering=512) as f:
        for line in f:
            if line.startswith(b'MemTotal:'):total=int(line.split()[1])
            elif line.startswith(b'MemAvailable:'):available=int(line.split()[1])
            if total and available is not None:return 100*(1-available/total)
    raise ValueError('Missing RAM counters')

def read(p,default):
    try:return json.loads(p.read_bytes())
    except (OSError,ValueError):return default

def atomic(p,data):
    f,tmp=tempfile.mkstemp(dir=p.parent)
    try:
        with os.fdopen(f,'wb') as out:
            if isinstance(data,tuple):out.writelines(data)
            else:out.write(data)
            if p.parent==P:
                out.flush()
                os.fsync(out.fileno())
        os.replace(tmp,p)
    finally:Path(tmp).unlink(missing_ok=True)

def write(p,x):
    atomic(p,json.dumps(x,ensure_ascii=False,separators=(',',':')).encode())

def discover():
    result={}
    def add(mac,ip,name='',online=False):
        mac=mac.lower()
        if not macpat.fullmatch(mac) or mac=='00:00:00:00:00:00' or int(mac[:2],16)&1:return
        old=result.get(mac,{})
        result[mac]=dict(ip=ip,name=name or old.get('name',''),online=online)
    try:
        import ipaddress
        nets=json.loads(sp.check_output(['ip','-j','-4','addr','show','dev',LAN],timeout=2))[0]['addr_info']
        nets=[ipaddress.ip_interface(a['local']+'/'+str(a['prefixlen'])).network for a in nets]
        for l in Path('/tmp/dhcp.leases').read_text(errors='replace').splitlines():
            parts=l.split()
            if len(parts)<4:continue
            exp,mac,ip,name=parts[:4]
            if exp.isdecimal() and int(exp) and int(exp)<time.time():continue
            if any(ipaddress.ip_address(ip) in n for n in nets):
                add(mac,ip,'' if name=='*' else re.sub('[^a-zA-Z0-9_.-]','',name)[:63])
    except Exception:pass
    for l in Path('/proc/net/arp').read_text().splitlines()[1:]:
        a=l.split()
        if len(a)==6 and a[5]==LAN and a[2]=='0x2':add(a[3],a[0],online=True)
    return result

def config():
    return read(P/'devices',{})

def catalog():
    import beryl_health as h
    try:
        entries=h.load()
        return {name:entries[i]['proxy'] for name,i in options([e['name'] for e in entries]).items() if entries[i].get('proxy')}
    except Exception:return {}

def store(raw):
    obj=json.loads(raw)
    if not isinstance(obj,dict) or len(obj)>LIMIT+1:raise ValueError()
    names=catalog()
    with (D/'devices.lock').open('a') as f:
        fcntl.flock(f,fcntl.LOCK_EX)
        prev=config()
        slots=read(D/'slots',[])
        for mac,value in obj.items():
            if mac!='guest' and (not macpat.fullmatch(mac) or mac not in slots):raise ValueError()
            if not isinstance(value,str):raise ValueError()
            if value not in ('proxy','direct','list') and not (value.startswith('pin:') and (value[4:] in names or value==prev.get(mac))):raise ValueError()
        if obj!=prev:write(P/'devices',obj)
    return True

def slots():
    with (D/'devices.lock').open('a') as f:
        fcntl.flock(f,fcntl.LOCK_EX)
        old=read(D/'slots',[])
        cur=list(old)
        for mac in list(config())+list(discover()):
            if macpat.fullmatch(mac) and mac not in cur and len(cur)<LIMIT:cur.append(mac)
        if cur!=old:write(D/'slots',cur)
        return cur

def tag(mac,keys):
    return 'guest' if mac=='guest' else 'lan'+str(keys.index(mac))

def identify28(tag,profile,name):
    owners=read(D/'owners28',{})
    owners[tag]=[profile,name]
    write(D/'owners28',owners)

def active_keys(choices):
    if not LIGHT:return slots()
    return sorted(k for k,v in choices.items() if v!='list' and macpat.fullmatch(k))

def prepare(cfg,choices):
    keys=active_keys(choices)
    cfg['stats']={}
    cfg['policy']={'system':{k:True for k in ('statsInboundUplink','statsInboundDownlink','statsOutboundUplink','statsOutboundDownlink')}}
    cfg['api']['services']=['RoutingService','StatsService','HandlerService']
    lan=cfg['inbounds'][-1]
    lan['tag']='other'
    lan['streamSettings']={'sockopt':{'tproxy':'tproxy'}}
    cfg['inbounds'][1:1]=[dict(lan,port=BASE+i,tag='lan'+str(i) if i<LIMIT else 'guest') for i in range(LIMIT+1)]
    if LIGHT:
        cfg.pop('stats',None)
        cfg.pop('policy',None)
        cfg['api']['services']=['RoutingService','StatsService','HandlerService']
        cfg['inbounds']=[x for x in cfg['inbounds'] if x.get('tag') in ('health','other')
                         or x['tag']=='guest' and 'guest' in choices
                         or x['tag'].startswith('lan') and int(x['tag'][3:])<len(keys)]
    cfg['outbounds']=[o for o in cfg['outbounds'] if not o.get('tag','').startswith('pin-')]
    rules=cfg['routing']['rules']
    rules[:]=[r for r in rules if not r.get('inboundTag') or r['inboundTag']==['health']]
    servers=catalog() if any(v.startswith('pin:') for v in choices.values()) else {}
    used=set()
    for mac,mode in sorted(choices.items()):
        if mode=='list':continue
        dest=mode
        if mode.startswith('pin:'):
            proxy=servers.get(mode[4:])
            dest='block'
            if proxy:
                dest='pin-'+hashlib.sha256(json.dumps(proxy,sort_keys=True).encode()).hexdigest()[:20]
                identify28(dest,read(P/'settings',{}).get('current',''),mode[4:])
                if dest not in used:cfg['outbounds'].append(dict(proxy,tag=dest))
                used.add(dest)
        rules.insert(1,dict(type='field',inboundTag=[tag(mac,keys)],outboundTag=dest))

def add_servers(current,new,rpc):
    existing={x['tag'] for x in current['outbounds']}
    for o in new['outbounds']:
        if not o['tag'].startswith('pin-') or o['tag'] in existing:continue
        p=D/'device-out.json'
        write(p,{'outbounds':[o]})
        try:
            rpc('ado',str(p))
            current['outbounds'].append(o)
            write(D/'active.json',current)
        finally:p.unlink(missing_ok=True)

def nft(keys,guest,check=False):
    pre='inet beryl_vpn '
    commands=['flush chain '+pre+chain for chain in ('clients','guest_in','guest_guard')]
    def add(chain,rule):commands.append('add rule '+pre+chain+' '+rule)
    def divert(port):
        return 'meta nfproto ipv4 meta l4proto { tcp, udp } tproxy ip to 127.0.0.1:'+str(port)+' meta mark set meta mark | 0x04000000 accept'
    for i,mac in enumerate(keys):
        if not macpat.fullmatch(mac) or i>=LIMIT:raise ValueError()
        add('clients','ether saddr '+mac+' '+divert(BASE+i))
    if guest:
        local='{ 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 }'
        add('guest_in','fib daddr type local return')
        add('guest_in','ip daddr '+local+' return')
        add('guest_in',divert(BASE+LIMIT))
        add('guest_guard','meta nfproto ipv6 drop')
        add('guest_guard','ip daddr != '+local+' drop')
    sp.run(['nft']+(['-c'] if check else [])+['-f','-'],input='\n'.join(commands)+'\n',text=True,check=True,timeout=5)

def install(choices):
    keys=active_keys(choices)
    nft(keys,'guest' in choices)
    write(D/'clients-state',dict(applied=choices,keys=keys))

def state():
    dev=discover()
    choices=config()
    load=read(D/'clients-state',{})
    known=read(D/'slots',[])
    for mac in choices:
        if mac!='guest':dev.setdefault(mac,dict(ip='',name='',online=False))
    import beryl_vendor
    beryl_vendor.annotate(dev)
    return dict(dev=dev,known=known,modes=choices,servers=list(catalog()),guest=Path('/sys/class/net/'+GUEST).exists(),
                active=load.get('applied')==choices and (D/'armed').exists(),error=load.get('error',False))

HISTORY=P/'usage.gz'
def history():
    data=read(D/'traffic',{})
    if not data:
        try:data={'days':json.loads(gzip.decompress(HISTORY.read_bytes()))}
        except Exception:data={}
    return data

def sync():
    try:
        import beryl_metrics
        beryl_metrics.sync()
    except Exception:pass
    days=history().get('days',{})
    if not days:return
    data=gzip.compress(json.dumps(days,sort_keys=True,separators=(',',':')).encode(),mtime=0)
    if not HISTORY.exists() or HISTORY.read_bytes()!=data:atomic(HISTORY,data)

def sample(data,stats,identity,keys,now,today,flows=None):
    days=data.setdefault('days',{})
    # An NTP correction can make a previously closed day active again.
    if isinstance(days.get(today),bytes):days[today]=json.loads(days[today])
    day=days.setdefault(today,{})
    if data.get('day')!=today:
        cutoff=(date.fromisoformat(today)-timedelta(days=364)).isoformat()
        for k in list(days):
            if k<cutoff:del days[k]
        data['day']=today
    clients={}
    prev=data.get('prev',{}) if data.get('id')==identity else {}
    dt=now-data.get('at',now)
    if flows is None:flows={}
    delta=[0,0]
    for name,val in stats.items():
        fields=name.split('>>>')
        if len(fields)!=4 or fields[2]!='traffic':continue
        side,key,_,flow=fields
        if side=='inbound':
            if key.startswith('lan') and key[3:].isdigit() and int(key[3:])<len(keys):label=keys[int(key[3:])]
            elif key in ('guest','other'):label=key
            else:continue
        elif side=='outbound':
            if key.startswith('pin-') and key.endswith('-relay'):continue
            if key=='direct':label='direct'
            elif key=='proxy' or key.startswith(('pin-','live-')):label='vpn'
            else:continue
        else:continue
        idx=0 if flow=='downlink' else 1
        diff=val-prev.get(name,0)
        if diff<0:diff=val
        if diff:
            day.setdefault(label,[0,0])[idx]+=diff
            if side=='outbound':
                delta[idx]+=diff
                flows[key,idx]=diff
            else:clients.setdefault(label,[0,0])[idx]+=diff
    rate=[int(v/dt) for v in delta] if prev and 0<dt<18 else [0,0]
    rates={k:[int(v/dt) for v in pair] for k,pair in clients.items()} if prev and 0<dt<18 else {}
    data['live']=(data.get('live',[])+[rates])[-60:]
    data.update(id=identity,prev=stats,at=now,series=(data.get('series',[])+[rate])[-60:])

def refresh_clients(data):
    if time.monotonic()-data.get('attempt',-10)<5:return
    data['attempt']=time.monotonic()
    keys=slots()
    current=read(D/'clients-state',{})
    if current.get('keys')!=keys and 'applied' in current:install(current['applied'])
def chart_sample():
    # The first line holds only the live chart in the same atomic JSON file.
    try:
        with (D/'traffic').open('rb') as f:
            line=f.readline(8192)
        if line.startswith(b'{"at":') and line.endswith(b',\n'):
            chart=json.loads(line[:-2]+b'}')
            if 'series' in chart:return chart
    except FileNotFoundError:
        # The flash archive only stores days.
        return {}
    except (OSError,ValueError):pass
    old=history()
    return {k:old[k] for k in ('at','series') if k in old}

def traffic_parts(data):
    # Only the sampler owns this dictionary. Keep closed days serialized
    # between ticks, with the original on-disk JSON format for every reader.
    def encode(obj):
        return json.dumps(obj,ensure_ascii=False,separators=(',',':')).encode()
    days=data['days']
    chart=encode({k:data[k] for k in ('at','series') if k in data})
    parts=[chart[:-1]+b',\n"days":{' if chart!=b'{}' else b'{"days":{']
    for key,day in days.items():
        if len(parts)>1:parts.append(b',')
        if not isinstance(day,bytes):
            day=encode(day)
            if key!=data['day']:days[key]=day
        parts.extend((encode(key),b':',day))
    # Completed client samples never change. Cache each JSON row in the
    # sampler only; readers still receive a normal array of objects.
    if 'live' in data:
        rows=data['live']
        parts.append(b'},"live":[')
        if rows and not isinstance(rows[-1],bytes):
            rows[-1]=b'{}' if rows[-1]=={} else encode(rows[-1])
        try:parts.append(b','.join(rows))
        except TypeError:
            # First pass after restoring a snapshot with decoded rows.
            for i,row in enumerate(rows):
                if not isinstance(row,bytes):rows[i]=b'{}' if row=={} else encode(row)
            parts.append(b','.join(rows))
        parts.append(b']')
    else:parts.append(b'}')
    rest={k:v for k,v in data.items() if k not in ('days','at','series','live')}
    tail=encode(rest) if rest else b'{}'
    parts.append(b','+tail[1:] if tail!=b'{}' else b'}')
    return tuple(parts)

def collect(get_child,stop):
    data=history()
    while not stop.is_set():
        child=get_child()
        if child is None:
            stop.wait(1)
            continue
        try: tick(child,data)
        except Exception: pass
        stop.wait(5)

def tick(child,data):
    keys=read(D/'slots',[])
    raw=sp.check_output(['xray','api','statsquery','-s',API,'-t','2'],timeout=4,stderr=sp.DEVNULL)
    stats={e['name']:int(e.get('value',0)) for e in json.loads(raw).get('stat',[])}
    flows={}
    today=date.today().isoformat()
    sample(data,stats,str(child.pid)+'-'+Path('/proc/%d/stat'%child.pid).read_text().split()[21],keys,time.monotonic(),today,flows)
    try:
        import beryl_metrics
        beryl_metrics.account(flows)
    except Exception:pass
    due=data['at']-data.setdefault('flush',data['at'])>=3600
    atomic(D/'traffic',traffic_parts(data))
    if due:
        sync()
        data['flush']=data['at']

def switched(name,automatic=None):
    if not name:return
    path=P/'switches'
    log=read(path,{})
    old=log.get('current')
    if old==name:return
    events=log.get('events',[])
    if old:
        events.insert(0,[time.strftime('%Y-%m-%d %H:%M:%S'),old,name,os.getenv('BERYL_RESERVE')=='1' if automatic is None else automatic])
    write(path,dict(current=name,events=events[:100]))

def report(client=''):
    data=history()
    days=data.get('days',{})
    start=date.today()
    totals={}
    period={}
    timeline=[]
    detail=[]
    for i in range(365):
        key=(start-timedelta(days=i)).isoformat()
        day=days.get(key,{})
        for k,vals in day.items():
            t=period.setdefault(k,[0,0])
            for j in (0,1):t[j]+=vals[j]
        if i+1 in (1,7,30,365):
            totals[str(i+1)]={k:v[:] for k,v in period.items()}
        timeline.append([key,sum(day.get('vpn',[])),sum(day.get('direct',[]))])
        if client:detail.append([key,*day.get(client,[0,0])])
    return dict(periods=totals,timeline=timeline[::-1],detail=detail[::-1],client=client,
                live=[row.get(client,[0,0]) for row in data.get('live',[])],
                events=read(P/'switches',{}).get('events',[]),
                series=data.get('series',[]),fresh=0<=time.monotonic()-data.get('at',-60)<18,
                first=min(days,default=''),sample=data.get('at',0))
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_dhcp.py" <<'BERYL_FILE'
"""Advertise the LAN router as DNS, respecting custom DHCP settings."""
from pathlib import Path
import re,subprocess as sp
from beryl_lan import get,run

KEY='dhcp.lan.dhcp_option_force'
VALUE='6,0.0.0.0'

def custom(text):
    return any(re.search(r'(?:^|[,=\s\x27"])(?:6|option:dns-server)(?=[,\s\x27"]|$)',line)
               for line in text.splitlines() if 'dhcp_option' in line or line.strip().startswith('dhcp-option'))

def install():
    if get('dhcp.lan.interface')!='lan' or get('dhcp.lan.ignore') in ('1','true','on','yes') or get('dhcp.lan.dhcpv4') not in ('','server'):
        return 'DHCP LAN inactive, unchanged'
    if get('passthrough.passthrough.enable')=='1' or get('dhcp.@dnsmasq[0].port') not in ('','53') or get('dhcp.@dnsmasq[1]'):
        return 'Custom DNS service, unchanged'
    if 'dhcp_option_force' not in Path('/etc/init.d/dnsmasq').read_text():
        return 'No dhcp_option_force support'
    if VALUE in get(KEY).split():return 'DHCP DNS already enabled'
    cfg=run('uci','show','dhcp')
    files=[Path('/etc/dnsmasq.conf'),*Path('/tmp/dnsmasq.d').glob('*.conf'),*Path('/etc/dnsmasq.d').glob('*.conf')]
    if custom(cfg) or any(custom(p.read_text(errors='replace')) for p in files if p.is_file()):
        return 'Existing DHCP DNS preserved'
    if run('uci','changes','dhcp'):raise RuntimeError('Uncommitted DHCP edits')
    run('uci','add_list',KEY+'='+VALUE)
    try:
        run('uci','commit','dhcp')
        run('/etc/init.d/dnsmasq','restart')
        if VALUE not in get(KEY).split():raise RuntimeError('DHCP option 6 missing')
    except Exception:
        sp.run(['uci','-q','del_list',KEY+'='+VALUE])
        run('uci','commit','dhcp')
        run('/etc/init.d/dnsmasq','restart')
        raise
    return 'DHCP LAN option 6 enabled'


def ddr():
    """RFC 9462 section 6.1. Do not advertise a forwarded resolver as local."""
    key='dhcp.@dnsmasq[0].server'
    value='/resolver.arpa/'
    if get('dhcp.@dnsmasq[0]')!='dnsmasq' or get('dhcp.@dnsmasq[1]') or get('dhcp.@dnsmasq[0].port') not in ('','53') or get('passthrough.passthrough.enable')=='1':
        return 'Custom DNS service, unchanged'
    files=[Path('/etc/dnsmasq.conf'),*Path('/tmp/dnsmasq.d').glob('*.conf'),*Path('/etc/dnsmasq.d').glob('*.conf')]
    if 'resolver.arpa' in run('uci','show','dhcp').lower() or any('resolver.arpa' in p.read_text(errors='replace').lower() for p in files if p.is_file()):
        return 'Existing DDR config preserved'
    if run('uci','changes','dhcp'):raise RuntimeError('Uncommitted DHCP edits')
    run('uci','add_list',key+'='+value)
    try:
        run('/etc/init.d/dnsmasq','restart')
        if value not in get(key).split():raise RuntimeError('Missing local DDR zone')
        run('uci','commit','dhcp')
    except Exception:
        sp.run(['uci','-q','revert',key])
        run('/etc/init.d/dnsmasq','restart')
        raise
    return 'Local resolver.arpa enabled'

if __name__=='__main__':print(install(),ddr())
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_dns.py" <<'BERYL_FILE'
"""Activate loopback-only encrypted DNS after testing the upstream."""
import ipaddress,json,re,subprocess as sp,time
from pathlib import Path
D=Path('/tmp/beryl-vpn')
CONF=Path('/tmp/dnsmasq.d/beryl-doh.conf')
DIRECT='127.0.0.1#15353'
VPN='127.0.0.1#15354'

def txt(name,server='127.0.0.1'):
    try:
        p=sp.run(['nslookup','-retry=1','-timeout=3','-type=TXT',name,server.replace('#',':')],capture_output=True,timeout=6,text=True)
        return re.findall(r'text\s*=\s*"([^"]+)"',p.stdout)
    except (OSError,sp.SubprocessError):return []

_cache=None
def hosts():
    global _cache
    try:
        st=(D/'active.json').stat()
        stamp=[st.st_ino,st.st_mtime_ns]
    except OSError:return []
    if _cache and _cache[0]==stamp:return _cache[1]
    try:
        meta=json.loads((D/'dns-hosts').read_bytes())
        if meta['stamp']==stamp and isinstance(meta['names'],list):
            _cache=(stamp,meta['names'])
            return _cache[1]
    except (ValueError,OSError,KeyError,TypeError):pass
    try:out=json.loads((D/'active.json').read_bytes())['outbounds']
    except (ValueError,OSError,KeyError):return []
    _cache=(stamp,names_for(out))
    return _cache[1]

def names_for(out):
    names=set()
    for o in out:
        s=o.get('settings',{})
        for item in [s]+s.get('vnext',[])+s.get('servers',[]):
            if not isinstance(item,dict):continue
            h=str(item.get('address','')).lower().rstrip('.')
            if not re.fullmatch(r'[a-z0-9.-]{1,253}',h):continue
            try:ipaddress.ip_address(h)
            except ValueError:names.add(h)
    return sorted(names)

def config(upstream,adguard=None):
    if adguard is None and upstream==VPN:
        try:adguard=json.loads((D/'agh-active').read_text())
        except (ValueError,OSError):pass
    target='127.0.0.1#'+str(adguard) if upstream==VPN and adguard else upstream
    rules=['no-resolv','server='+target]
    if upstream==VPN:
        rules.extend('server=/'+h+'/'+DIRECT for h in hosts())
    return '\n'.join(rules)+'\n'

def apply(text):
    old=CONF.read_text() if CONF.exists() else ''
    if old==text:return
    def put(value):
        if not value:
            CONF.unlink(missing_ok=True)
            return
        tmp=CONF.with_name('.beryl-doh-new')
        tmp.write_text(value)
        tmp.chmod(0o644)
        tmp.replace(CONF)
    import beryl_plus
    beryl_plus.log('DNS · '+('прямой резерв' if text==config(DIRECT) else 'через VPN' if 'server='+VPN in text else 'AdGuard Home через VPN'))
    import beryl_safety as safety
    strict=safety.mode()=='strict' and safety.locked()
    if strict:safety.lan_dns(False)
    put(text)
    try:
        sp.run(['dnsmasq','--test','-C',str(CONF)],check=True,timeout=5)
        sp.run(['/etc/init.d/dnsmasq','restart'],timeout=20,check=True)
        if strict and text!=config(DIRECT):safety.lan_dns(True)
    except Exception:
        put(old)
        sp.run(['/etc/init.d/dnsmasq','restart'],timeout=20)
        raise

def vpn_available(retry=False):
    if 'doh' in txt('proto.on.quad9.net',VPN):return True
    if not retry:return False
    try:count=int(Path('/etc/beryl/dns-retries').read_text())
    except (ValueError,OSError):count=1
    for _ in range(max(1,min(3,count))):
        time.sleep(.5)
        if 'doh' in txt('proto.on.quad9.net',VPN):return True
    return False

def policy(successes):
    armed=(D/'armed').exists()
    current=CONF.read_text() if CONF.exists() else ''
    import beryl_features as features
    adguard=0
    if armed and vpn_available(current==config(VPN)):
        successes+=1
        if successes>=2 or current and current!=config(DIRECT):
            info=features.adguard()
            if info['status']=='running':
                port=info['port']
                if 'doh' in txt('proto.on.quad9.net','127.0.0.1#'+str(port)):adguard=port
            apply(config(VPN,adguard))
            if features.read(D/'agh-active',0)!=adguard:features.write(D/'agh-active',adguard)
            return 2
        if not current and 'doh' in txt('proto.on.quad9.net',DIRECT):
            apply(config(DIRECT))
        return successes
    if 'doh' in txt('proto.on.quad9.net',DIRECT):
        apply(config(DIRECT))
        (D/'agh-active').unlink(missing_ok=True)
    return 0

AGH=Path('/etc/AdGuardHome/config.yaml')

def monitor_stamp():
    parts=[]
    for path in (D/'armed',D/'active.json',CONF,D/'agh-active',D/'dns-hosts',AGH):
        try:st=path.stat()
        except FileNotFoundError:
            parts.append('-')
            continue
        sec,ns=divmod(st.st_mtime_ns,10**9)
        parts.append(f'{st.st_dev}:{st.st_ino}:{sec}:{ns}')
    if parts[-1]!='-':
        # A stock GL.iNet image includes a config even when the daemon is off.
        # Unknown state or a running daemon keeps the complete policy active.
        try:
            if sp.run(['pidof','AdGuardHome'],capture_output=True,timeout=2).returncode!=1:return None
        except (OSError,sp.SubprocessError):return None
    return ','.join(parts)

def main():
    import os,sys,beryl_native
    successes=2 if sys.argv[1:]==['--resume'] else 0
    previous=None
    while True:
        try:successes=policy(successes)
        except Exception:
            successes=0
            import beryl_plus
            beryl_plus.log('DNS · ошибка настройки DoH')
            sp.run(['logger','-t','beryl','Encrypted DNS setup failed'],timeout=3)
        try:
            if successes==2 and beryl_native.available():
                stamp=monitor_stamp()
                if stamp is not None and previous==stamp and (D/'armed').exists() and CONF.read_text()==config(VPN,0):
                    os.execv(beryl_native.CORE,[str(beryl_native.CORE),'dns-monitor',stamp])
                previous=stamp
            else:previous=None
        except OSError:previous=None
        time.sleep(5 if successes<2 else 10)
if __name__=='__main__':main()
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_exit.py" <<'BERYL_FILE'
"""Light never borrows a peer tunnel."""
from beryl_devices import D
STATE=D/'exit-state'
FAULT=D/'exit-needed'
def routing(base):return base
def tick(b):pass
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_features.py" <<'BERYL_FILE'
"""Named site routes and optional GL.iNet DNS integration."""
import hashlib,json,re,subprocess as sp
from pathlib import Path
import beryl_devices as dev
from beryl_devices import P,D,read,write
import beryl_sites

def groups():
    return read(P/'groups.json',[])

def validate(items):
    if not isinstance(items,list) or len(items)>16:raise ValueError()
    seen=set()
    for x in items:
        if set(x)!={'title','domains','profile','server'}:raise ValueError()
        for k,limit in [('title',48),('profile',60),('server',200)]:
            if not isinstance(x[k],str) or not x[k].strip() or len(x[k])>limit:raise ValueError()
        names=x['domains']
        if not names or beryl_sites.normalize('\n'.join(names))!=names or seen.intersection(names):raise ValueError()
        seen.update(names)
    if len(seen)>200 or len(json.dumps(items,ensure_ascii=False))>12000:raise ValueError()

def resolve(x):
    import beryl_catalog as c,beryl_via
    profile,name=x['profile'],x['server']
    url=c.config()['profiles'][profile]
    entries=c.read(url).get('entries')
    if not entries and profile==c.config()['current']:
        import beryl_health
        entries=beryl_health.load()
    idx=c.b.options([e['name'] for e in entries])[name]
    proxy=entries[idx]['proxy']
    if not proxy:raise ValueError()
    return beryl_via.route(proxy,profile,name)

def signature():
    import beryl_balance
    return hashlib.sha256(json.dumps([groups(),read(P/'via.json',{}),beryl_balance.signature()],sort_keys=True).encode()).hexdigest()

def prepare(cfg,items):
    rules=cfg['routing']['rules']
    rules[:]=[r for r in rules if not (r.get('domain') and (r.get('outboundTag','').startswith('pin-site-') or r.get('outboundTag')=='block'))]
    pos=next(i for i,r in enumerate(rules) if not r.get('inboundTag'))
    tags={o['tag'] for o in cfg['outbounds']}
    missing=[]
    for x in items:
        try:
            chain=resolve(x)
            tag='pin-site-'+hashlib.sha256(json.dumps(chain,sort_keys=True).encode()).hexdigest()[:20]
            if tag not in tags:
                proxy=dict(chain[0],tag=tag)
                if len(chain)>1:
                    relay=tag+'-relay'
                    cfg['outbounds'].append(dict(chain[1],tag=relay))
                    stream=proxy['streamSettings']
                    proxy['streamSettings']=dict(stream,sockopt=dict(stream['sockopt'],dialerProxy=relay))
                cfg['outbounds'].append(proxy)
                tags.add(tag)
        except Exception:
            tag='block'
            missing.append(x['title'])
        rules.insert(pos,dict(type='field',domain=['domain:'+n for n in x['domains']],outboundTag=tag))
        pos+=1
    return missing

AGH=Path('/etc/AdGuardHome/config.yaml')
def inspect(text):
    section=re.search(r'(?ms)^dns:\s*\n((?:^ [^\n]*\n)+)',text+'\n')
    if not section:return None
    body=section[1]
    port=re.search(r'(?m)^  port: (\d+) *$',body)
    line=re.search(r'(?m)^  upstream_dns:\n((?:  - [^\n]+\n)+)',body)
    if body.count('  upstream_dns:')!=1 or body.count('  port:')!=1:return None
    if not port or not line or not 1024<=int(port[1])<=65535 or int(port[1]) in (15353,15354,10809):return None
    if re.search(r'(?m)^  (?:fallback_dns|upstream_dns_file): *(?!\[\]$|""$)(?:[^ \n].*|\n  -)',body):return None
    return int(port[1]),line[1],section.start(1)+line.start(1)

def adguard():
    if not AGH.is_file():return dict(status='absent')
    try:
        info=inspect(AGH.read_text())
        if not info:return dict(status='unsupported')
        port,up,_=info
        running=sp.run(['pidof','AdGuardHome'],capture_output=True,timeout=2).returncode==0
        ready=up.strip()=='- 127.0.0.1:15354'
        return dict(status=('running' if ready else 'external') if running else ('prepared' if ready else 'off'),port=port,
                    saved=(P/'agh-upstream').is_file(),active=read(D/'agh-active',False) and running and ready)
    except Exception:return dict(status='unsupported')

def configure(reset):
    import beryl_plus
    with beryl_plus.guard('adguard.lock'):
        if adguard()['status'] not in ('off','prepared') or AGH.is_symlink():raise ValueError()
        text=AGH.read_text()
        port,up,start=inspect(text)
        backup=P/'agh-upstream'
        new='  - 127.0.0.1:15354\n'
        if reset:
            if up!=new:raise ValueError()
            new=backup.read_text()
        elif up==new:return
        elif backup.exists():raise ValueError()
        import tempfile
        updated=text[:start]+new+text[start+len(up):]
        with tempfile.TemporaryDirectory() as td:
            test=Path(td)/'config.yaml'
            test.write_text(updated)
            sp.run(['/usr/bin/AdGuardHome','--check-config','--no-check-update','-w',td,'-c',str(test)],capture_output=True,timeout=10,check=True)
        if AGH.read_text()!=text or adguard()['status'] not in ('off','prepared'):raise ValueError()
        if not reset:dev.atomic(backup,up.encode())
        dev.atomic(AGH,updated.encode())
        if reset:backup.unlink()

def state():
    import beryl_balance
    bench=read(D/'benchmark',{})
    if bench.get('running'):
        import beryl_plus
        guard=beryl_plus.guard('bench.lock',False)
        if guard:
            guard.close()
            bench=dict(error=True)
    return dict(balance=beryl_balance.status(),groups=groups(),groupStatus=read(D/'group-status',{}),groupKey=signature(),
                agh=adguard(),bench=bench)

def save_groups(items):
    validate(items)
    for x in items:
        try:resolve(x)
        except Exception:
            if x not in groups():raise ValueError()
    write(P/'groups.json',items)
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_groups.py" <<'BERYL_FILE'
"""One level of same-origin subscription links. Never forward cookies or redirects."""
import base64,json,re,subprocess,tempfile
from urllib.parse import urlsplit

def origin(url):
    if not url.isascii() or any(ord(x)<=32 or ord(x)==127 for x in url) or '\\' in url:
        raise ValueError()
    v=urlsplit(url)
    if v.scheme!='https' or v.username is not None or not v.hostname or '%' in v.netloc:
        raise ValueError()
    return v.hostname,v.port or 443

def get(url,child=False):
    origin(url)
    with tempfile.TemporaryDirectory() as tmp:
        path=tmp+'/headers'
        p=subprocess.run(['curl','-q','-fsS','--proto','=https','--max-time','12' if child else '120',
            '--max-filesize','2000000' if child else '20000000','-D',path,'--config','-'],
            input=('url = '+json.dumps(url)+'\n').encode(),capture_output=True,check=True)
        with open(path,'rb') as f:raw=f.read(131073)
    if len(raw)>131072:raise ValueError()
    block=raw.replace(b'\r\n',b'\n').strip().split(b'\n\n')[-1].splitlines()
    if not block or block[0].split()[1:2]!=[b'200']:raise ValueError()
    headers={}
    for line in block[1:]:
        k,_,v=line.partition(b':')
        k=k.lower()
        if k in (b'sub-1',b'sub-2',b'profile-title',b'subscription-userinfo'):
            headers[k]=v.strip() if k not in headers else b''
    return p.stdout,headers

def title(raw):
    try:
        if raw.lower().startswith(b'base64:'):raw=base64.b64decode(raw[7:],validate=True)
        name=' '.join(raw.decode().split())
        if re.fullmatch(r'[\w .|()\-]{1,48}',name) and not re.search(r'[a-zA-Z0-9_-]{20}',name):return name
    except ValueError:pass
    return ''

def load(url,parse):
    raw,headers=get(url)
    entries=parse(raw)
    del raw
    groups=[]
    seen={url}
    for key in (b'sub-1',b'sub-2'):
        if key not in headers:continue
        group=dict(id=key.decode(),count=0,status='invalid')
        groups.append(group)
        try:
            link=headers[key].decode('ascii')
            if origin(link)!=origin(url) or link in seen:continue
            seen.add(link)
            body,meta=get(link,True)
            body=body.strip()
            if len(body)<=64 and body.lower()==b'error: encryption support required':
                group['status']='encrypted'
                continue
            group['status']='unsupported'
            servers=[entry for entry in parse(body) if entry.get('proxy')]
            if not servers:continue
            group.update(status='ok',count=len(servers),title=title(meta.get(b'profile-title',b'')))
            entries.extend(dict(entry,name=group['id']+' / '+entry['name'],group=group['id']) for entry in servers)
        except (OSError,subprocess.SubprocessError):
            group['status']='unavailable'
        except (ValueError,TypeError,KeyError,IndexError,AttributeError):pass
        finally:body=None
    if groups:entries[0]['groups']=groups
    if entries and b'subscription-userinfo' in headers:
        import re
        entries[0]['quota']={k.decode():int(v) for k,v in re.findall(rb'(upload|download|total|expire)=(\d{1,17})',headers[b'subscription-userinfo'])}
    return entries
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_handover.py" <<'BERYL_FILE'
"""One worker owns all live routing changes. Old handlers drain until restart."""
import hashlib,json,time,os
from beryl_devices import D,P,write,read
import beryl_link as link,beryl_plus as plus
QUEUE=D/'handover-job'
STATE=D/'handover'
registered=set()

def queue(new,reason):
    if not (D/'armed').exists() or not read(D/'status',{}).get('ready'):return False
    if QUEUE.exists():raise RuntimeError()
    job=dict(settings=new,reason=reason,start=time.monotonic())
    write(STATE,dict(busy=True,target=new['server'],phase='queue'))
    write(QUEUE,job)
    return True

def remap(routing,tag):
    for rule in routing['rules']:
        old=rule['outboundTag']
        if old=='proxy' or old.startswith('live-'):rule['outboundTag']=tag
        elif old=='health-out' or old.startswith('test-'):
            rule['outboundTag']='health-out' if tag=='proxy' else 'test-'+tag[5:]

def canonical(cfg):
    out=cfg['outbounds']
    remap(cfg['routing'],'proxy')
    if not out[0]['tag'].startswith('live-'):return
    first=dict(out[0],tag='proxy')
    stream=first.get('streamSettings',{})
    sock=stream.get('sockopt',{})
    if sock.get('dialerProxy','').startswith('via-'):
        first['streamSettings']=dict(stream,sockopt=dict(sock,dialerProxy='beryl-relay'))
    cfg['outbounds']=[first]+[dict(o,tag='beryl-relay') if o['tag'].startswith('via-') else o for o in out[1:] if not o['tag'].startswith('test-')]
    remap(cfg['routing'],'proxy')

def add(b,out):
    if out['tag'] in registered:return
    if len(registered)>=96:raise RuntimeError('handler budget')
    path=D/'handover-out.json'
    try:
        write(path,dict(outbounds=[out]))
        b.rpc('ado',str(path))
        registered.add(out['tag'])
    finally:path.unlink(missing_ok=True)

def switch(b,job,summary):
    import beryl_health as h,beryl_catalog as c,beryl_via as via
    new=job['settings']
    name,target=new['current'],new['server']
    url=new['profiles'][name]
    items=c.read(url).get('entries')
    if not items and name==b.setting('current'):items=h.load()
    names=[e['name'] for e in items]
    proxy=items[b.options(names)[target]]['proxy']
    def phase(value):write(STATE,dict(busy=True,phase=value,target=target))
    phase('probe')
    ok=h.candidate(proxy,target,name)
    link.record(name,target,dict(ok=ok))
    if not ok:raise ValueError('preflight')
    phase('route')
    chain=[link.tune(o) for o in via.route(proxy,name,target)]
    suffix=hashlib.sha256(json.dumps([name,target,chain],sort_keys=True).encode()).hexdigest()[:20]
    main=dict(chain[0],tag='live-'+suffix)
    relay=[]
    if len(chain)>1:
        relay=[dict(chain[1],tag='via-'+suffix)]
        stream=main['streamSettings']
        main['streamSettings']=dict(stream,sockopt=dict(stream['sockopt'],dialerProxy=relay[0]['tag']))
        add(b,relay[0])
    health=dict(main,tag='test-'+suffix)
    b.devices.identify28(main['tag'],name,target)
    add(b,main);add(b,health)
    active=b.read('active.json')
    old=active['routing']
    routing=dict(old,rules=[dict(r) for r in old['rules']])
    remap(routing,main['tag'])
    keep=[o for o in active['outbounds'][1:] if o['tag'] not in ('health-out','beryl-relay') and not o['tag'].startswith(('test-','via-'))]
    candidate=dict(active,routing=routing,outbounds=[main,*keep,*relay,health])
    # Existing cross-profile device pins refer to the profile's server catalogue.
    if name!=b.setting('current') and any(v.startswith('pin:') for v in b.devices.config().values()):
        raise RuntimeError('pinned devices require restart')
    changed=False
    try:
        if routing!=old:
            changed=True
            b.replace_rules(routing)
        if not h.online(10809):raise RuntimeError('live check')
        b.save('active.json',candidate)
        write(P/'settings',new)
    except Exception:
        if changed:b.replace_rules(old)
        b.save('active.json',active)
        raise
    title='Работает · '+target+' · '+summary.split(' · ',2)[-1]
    b.status(title+' · маршрут переключён',names,True)
    try:
        h.store(items)
        b.devices.switched(target,job['reason']!='manual')
        canonical(candidate)
        b.persist(names,title,candidate)
    except Exception:plus.log('Смена маршрута · кэш обновится позже')
    return target,names,title

def handle(b,summary):
    if not QUEUE.exists():return
    lock=plus.guard('work.lock',False)
    if not lock:return
    with lock:
        job=read(QUEUE,{})
        start=time.monotonic()
        result=None
        try:
            result=switch(b,job,summary)
            if job['reason']!='manual':
                try:
                    import beryl_telegram
                    beryl_telegram.switched(job['reason'],result[0],not job['settings'].get('preferred'))
                except Exception:pass
            plus.log('Переключение без перезапуска · '+result[0])
            if job['reason']=='quality':write(D/'hold',time.monotonic()+(900 if link.config()['mobile'] else 600))
            else:(D/'hold').unlink(missing_ok=True)
            (D/'trend').unlink(missing_ok=True)
        except Exception as exc:
            plus.log('Переключение отклонено · '+type(exc).__name__)
        finally:
            write(STATE,dict(busy=False,ok=bool(result),target=job['settings']['server'],reason=job['reason'],
                seconds=round(time.monotonic()-start,1),time=time.strftime('%H:%M:%S')))
            QUEUE.unlink(missing_ok=True)
        return result
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_health.py" <<'BERYL_FILE'
"""One bounded health round. No writes to settings or firewall here."""
import subprocess as sp, socket, time, sys, json, os, hashlib
from pathlib import Path
import beryl as b

pool=Path('/etc/beryl/reserve')
def key():
    return hashlib.sha256(b.setting('url').encode()).hexdigest()

def store(entries):
    if not any(e['proxy'] for e in entries): return
    blob=json.dumps(dict(key=key(),entries=entries),sort_keys=True).encode()
    if pool.exists() and pool.read_bytes()==blob: return
    tmp=pool.with_suffix('.tmp')
    with tmp.open('wb') as f:
        f.write(blob)
        f.flush()
        os.fsync(f.fileno())
    tmp.replace(pool)

def load():
    data=json.loads(pool.read_bytes())
    if data['key']!=key(): raise ValueError()
    return data['entries']

def online(port,reverse=False):
    urls=['https://www.google.com/generate_204','https://www.cloudflare.com/cdn-cgi/trace']
    for url in (urls[::-1] if reverse else urls):
        try:
            r=sp.run(['curl','-q','-fsS','--noproxy','','--max-time','5','--proxy',
                      'socks5h://127.0.0.1:'+str(port),'-o','/dev/null','-w','%{http_code}',url],
                      capture_output=True,timeout=7)
            if r.returncode==0 and r.stdout in (b'200',b'204'): return True
        except (OSError,sp.TimeoutExpired): pass
    return False

def candidate(proxy,label=None,profile=None,extra=None):
    import beryl_via
    with socket.socket() as sock:
        sock.bind(('127.0.0.1',0))
        port=sock.getsockname()[1]
    cfg=dict(log={'loglevel':'none'},inbounds=[dict(listen='127.0.0.1',port=port,
             protocol='socks',settings={'auth':'noauth'})],outbounds=beryl_via.route(proxy,profile or b.setting("current"),label) if label else [proxy])
    import beryl_link
    cfg['outbounds']=[beryl_link.tune(o) for o in cfg['outbounds']]
    x=sp.Popen(['xray','run','-config','stdin:'],stdin=sp.PIPE,stdout=sp.DEVNULL,stderr=sp.DEVNULL)
    try:
        x.stdin.write(json.dumps(cfg).encode())
        x.stdin.close()
        time.sleep(.8)
        return x.poll()==None and online(port) and online(port,True) and x.poll()==None and (extra is None or extra(port))
    finally:
        if x.poll()==None:
            x.terminate()
            try: x.wait(timeout=3)
            except sp.TimeoutExpired:
                x.kill()
                x.wait()

def internet():
    for url in ('https://ya.ru/', 'https://www.cloudflare.com/cdn-cgi/trace',
                'https://www.google.com/generate_204'):
        try:
            r=sp.run(['curl','-q','-4','--noproxy','*','--max-time','4','-so','/dev/null',
                      '-w','%{http_code}',url],capture_output=True,timeout=6)
            if r.returncode==0 and r.stdout in (b'200',b'204',b'301',b'302'):return True
        except (OSError,sp.TimeoutExpired):pass
    return False

def reserve_order(keys,rows):
    import beryl_plus as plus
    # Index once. With a 3500-row cap this is cheaper than an extra process.
    groups={}
    history={}
    for row in rows:
        history.setdefault((row[1],row[2]),[]).append(row)
    def priority(i):
        p,n,cooling,rank=keys[i]
        return groups.setdefault(p,len(groups)),cooling,plus.score(history.get((p,n),[]),p,n)-3*rank
    return sorted(range(len(keys)),key=priority)

def reserve_pool(entries,current,cool):
    import beryl_catalog as c,beryl_plus as plus
    cfg=c.config()
    profile=cfg['current']
    rows=plus.read(b.D/'quality',[])
    import beryl_link
    ranks={(x['profile'],x['name']):x['score'] for x in beryl_link.ranking()}
    pool=[]
    keys=[]
    def add(owner,items,skip=None):
        opts=b.options([e['name'] for e in items])
        for n,i in opts.items():
            if n==skip:continue
            keys.append((owner,n,[owner,n] in cool or n in cool,ranks.get((owner,n),50)))
            pool.append((owner,n,items[i]['proxy']))
    add(profile,entries,current)
    if plus.prefs()['cross']:
        for owner,url in cfg['profiles'].items():
            if owner!=profile:add(owner,c.read(url).get('entries',[]))
    return [pool[i] for i in reserve_order(keys,rows)]

def roundtrip(request):
    if request.get('gate'):
        return {'wan':internet()}
    if online(10809):
        import beryl_link as link
        preferred=request.get('probe')
        if not preferred:
            try:
                new=link.degrade(request)
                if new:return new
            except Exception:pass
        if preferred:
            try:
                import beryl_catalog as c
                profile=request.get('home') or b.setting('current')
                entries=load() if profile==b.setting('current') else c.read(c.config()['profiles'][profile])['entries']
                idx=b.options([e['name'] for e in entries])[preferred]
                def stable(port):
                    options=link.config()
                    if not options['adaptive']:return True
                    q=link.sample(port)
                    return bool(q and not link.bad(q,options['mobile']))
                return {'ok':True,'recovered':bool(candidate(entries[idx]['proxy'],preferred,profile,stable))}
            except Exception:return {'ok':True,'recovered':False}
        return {'ok':True}
    if not internet():return {'wan':False}
    return recover(request)

def recover(request):
    if request['fails']<2:
        import beryl_dns as dns
        return {'ok':False,'dns_failed':not dns.vpn_available(True)}
    try: entries=load()
    except (OSError,ValueError,KeyError):
        entries=b.subscription(b.setting('url'))
        store(entries)
    current=b.resolve([e['name'] for e in entries],request['current'])
    import beryl_plus as plus
    pool=reserve_pool(entries,current,request['cool'])
    if not pool:return {'empty':True}
    # Keep one traversal stable even when failed probes change the score.
    start=request['offset']%len(pool)
    if start:
        previous=plus.read(b.D/'round-order',[])
        by_name={item[:2]:item for item in pool}
        if (isinstance(previous,list) and len(previous)==len(pool)
                and all(isinstance(k,list) and len(k)==2 and all(isinstance(v,str) for v in k) for k in previous)
                and set(map(tuple,previous))==set(by_name)):
            pool=[by_name[tuple(k)] for k in previous]
        else:start=0
    if not start:plus.write(b.D/'round-order',[[p,n] for p,n,_ in pool])
    for owner,n,proxy in pool[start:start+2]:
        try:ok=candidate(proxy,n,owner)
        except Exception:ok=False
        plus.measure(owner,n,dict(ok=ok))
        if ok:
            if online(10809):return {'ok':True}
            return {'switch':n,'profile':owner} if internet() else {'wan':False}
    return {'unavailable':True,'offset':(start+2 if start+2<len(pool) else 0)}

if __name__=='__main__':
    try:
        handler=recover if sys.argv[1:]==['--vpn-failed-wan-up'] else roundtrip
        result=handler(json.load(sys.stdin))
    except Exception: result={'error':True}
    print(json.dumps(result))
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_lan.py" <<'BERYL_FILE'
"""Keep GL.iNet MagicDNS forwarding separate from the DHCP search domain."""
import hashlib, json, os, re, shutil, subprocess as sp, tempfile
from pathlib import Path

STOCK='cea699370fbeda760256b6b46f8ebf1286029439405fe3912d2b9c0e0d65f6ab'
PATCHED='f58f7fd8afd87cb1da30f40cb36dc7c53196b286d4cbffd0f5f3a5ea8b36d968'
KEY='dhcp.@dnsmasq[0].domain'

def get(key):
    return sp.run(['uci','-q','get',key],capture_output=True,text=True,timeout=5).stdout.strip()

def run(*a):
    return sp.check_output(a,stderr=sp.DEVNULL,text=True,timeout=20).strip()

def patch(s):
    return s[:s.index('start_dns_poller()')]+'''# Keep the LAN DHCP domain independent of MagicDNS.
modify_dns_resolv()
{
    local rule="server=/ts.net/100.100.100.100"
    if [ "$1" = "1" ]; then
        grep -Fqx "$rule" /etc/dnsmasq.conf && return 0
        echo "$rule" >> /etc/dnsmasq.conf || return 1
    else
        grep -Fqx "$rule" /etc/dnsmasq.conf || return 0
        sed -i '\\|^server=/ts\\.net/100\\.100\\.100\\.100$|d' /etc/dnsmasq.conf || return 1
    fi
    /etc/init.d/dnsmasq restart
}

'''+s[s.index('if [ "$action" = "restart" ];then'):]

def install(root=Path('/')):
    p=root/'usr/bin/gl_tailscale'
    if not p.is_file(): return 'GL.iNet helper absent'
    sha=hashlib.sha256(p.read_bytes()).hexdigest()
    if sha not in (STOCK,PATCHED): return 'WARNING: unknown gl_tailscale; unchanged'
    old=get(KEY)
    orig=get('tailscale.settings.original_domain')
    restore=False
    if old.endswith('.ts.net') and orig and orig!=old and re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9.-]{0,252}',orig):
        try: restore=json.loads(run('tailscale','status','--json')).get('MagicDNSSuffix')==old
        except (ValueError,sp.SubprocessError): pass
    if sha==PATCHED and not restore: return 'LAN domain protection already installed'
    if run('uci','changes','dhcp'): raise RuntimeError('Uncommitted DHCP edits')
    backup=root/'etc/kolynchek-update/lan-backup'
    backup.mkdir(mode=0o700,parents=True,exist_ok=True)
    dhcp=root/'etc/config/dhcp'
    if sha==STOCK:
        data=patch(p.read_text()).encode()
        if hashlib.sha256(data).hexdigest()!=PATCHED: raise ValueError('Unexpected helper output')
        shutil.copy2(p,backup/'gl_tailscale')
    shutil.copy2(dhcp,backup/'dhcp')
    try:
        if sha==STOCK:
            with tempfile.TemporaryDirectory(dir=p.parent) as stage:
                tmp=Path(stage)/p.name
                tmp.write_bytes(data)
                tmp.chmod(0o755)
                run('sh','-n',str(tmp))
                tmp.replace(p)
        if restore:
            run('uci','set',KEY+'='+orig)
            run('uci','commit','dhcp')
            run('/etc/init.d/dnsmasq','restart')
            if get(KEY)!=orig: raise RuntimeError('DHCP verification failed')
    except Exception:
        if sha==STOCK: shutil.copy2(backup/'gl_tailscale',p)
        if restore:
            sp.run(['uci','-q','revert',KEY])
            shutil.copy2(backup/'dhcp',dhcp)
            run('/etc/init.d/dnsmasq','restart')
        raise
    return 'LAN domain protection installed'+('; original domain restored' if restore else '')

if __name__=='__main__':
    os.umask(0o077)
    print(install())
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_link.py" <<'BERYL_FILE'
"""Small daily rollups, path MTU and link-quality policy."""
import gzip,hashlib,ipaddress,json,os,socket,struct,subprocess as sp,sys,time
from pathlib import Path
from beryl_devices import D,P,read,write,atomic
from beryl_plus import guard

DEFAULT=dict(mobile=False,adaptive=False,mtu=0)
DAY=86400
def config():return read(P/'link.json',DEFAULT)

def validate(x):
    if set(x)!=set(DEFAULT) or any(type(x[k])!=bool for k in ('mobile','adaptive')):raise ValueError()
    if type(x['mtu'])!=int or not (x['mtu']==0 or 1280<=x['mtu']<=1500):raise ValueError()

def tune(proxy,options=None):
    opts=options or config()
    mtu=opts['mtu'] or (1400 if opts['mobile'] else 0)
    if proxy.get('protocol')!='vless':return proxy
    stream=proxy.get('streamSettings',{})
    sock=stream.get('sockopt',{})
    if not mtu or sock.get('dialerProxy'):
        if 'tcpMaxSeg' not in sock:return proxy
        return dict(proxy,streamSettings=dict(stream,sockopt={k:v for k,v in sock.items() if k!='tcpMaxSeg'}))
    return dict(proxy,streamSettings=dict(stream,sockopt=dict(sock,tcpMaxSeg=mtu-40)))

def history(now):
    rows=read(D/'rank',None)
    if rows is None:
        try:rows=json.loads(gzip.decompress((P/'rank.gz').read_bytes()))
        except Exception:rows=[]
    return [r for r in rows if now//DAY-29<=r[0]<=now//DAY]

def flush(rows):
    packed=gzip.compress(json.dumps(rows,separators=(',',':')).encode(),mtime=0)
    path=P/'rank.gz'
    if not path.exists() or packed!=path.read_bytes():atomic(path,packed)
    write(D/'rank-sync',time.monotonic())

def sync():
    with guard('rank.lock'):
        if (D/'rank').exists():flush(history(int(time.time())))

def record(profile,name,result):
    now=int(time.time())
    if now<1700000000:return
    with guard('rank.lock'):
        rows=history(now)
        k=[now//DAY,profile,name]
        provider=read(P/'quality-provider','')
        r=next((r for r in reversed(rows) if r[:3]==k and (r[12] if len(r)>12 else '')==provider),None)
        if r is None:
            r=k+[0]*9+[provider]
            rows.append(r)
        r[3]+=1;r[4]+=int(result['ok'])
        for index,field in [(5,'ms'),(7,'speed'),(9,'delay')]:
            if result.get(field)!=None:
                r[index]+=int(result[field]);r[index+1]+=1
        r[11]=now
        rows=rows[-3000:]
        write(D/'rank',rows)
        if time.monotonic()-read(D/'rank-sync',-4000)>3600:flush(rows)

def ranking():
    return aggregate(history(int(time.time())))

def aggregate(rows):
    totals={}
    for r in rows:
        k=tuple(r[1:3])
        v=totals.setdefault(k,[0]*9)
        for i in range(8):v[i]+=r[3+i]
        v[8]=max(v[8],r[11])
    out=[]
    for (profile,name),(cnt,ok,ping,pc,speed,sc,delay,dc,stamp) in totals.items():
        ms=round(ping/pc) if pc else None
        rate=round(speed/sc*8/1e6,2) if sc else None
        latency=round(delay/dc) if dc else None
        score=round(70*ok/cnt+15/(1+(ms if ms!=None else 200)/100)+15*min(1,(rate or 0)/5),1)
        out.append(dict(profile=profile,name=name,count=cnt,success=round(ok*100/cnt,1),ms=ms,speed=rate,delay=latency,score=score,last=stamp))
    return sorted(out,key=lambda r:-r['score'])

def sample(port):
    try:
        r=sp.run(['curl','-q','-fsS','--noproxy','','--max-time','7','--proxy','socks5h://127.0.0.1:'+str(port),
          '-w','%{time_starttransfer} %{speed_download} %{size_download}','-o','/dev/null',
          'https://speed.cloudflare.com/__down?bytes=65536'],capture_output=True,timeout=9,check=True)
        delay,speed,size=map(float,r.stdout.split())
        if size==65536:return dict(ok=True,delay=round(delay*1000),speed=round(speed))
    except Exception:pass
    return None

def bad(q,mobile):
    return q['delay']>(2200 if mobile else 1200) or q['speed']<(32000 if mobile else 64000)

def better(old,new,mobile):
    return bool(new and not bad(new,mobile) and (new['delay']<old['delay']*.70 or new['speed']>old['speed']*1.5))

def streak(prev,owner,now,q,mobile):
    step=300 if mobile else 120
    same=prev.get('owner')==owner and step*.9<=now-prev.get('time',0)<step*2.5
    return dict(owner=owner,time=now,slow=((prev['slow'] if same else 0)+1 if q and bad(q,mobile) else 0),sample=q)

def degrade(request):
    opts=config()
    if not opts['adaptive']:return
    import beryl as b,beryl_health as h,beryl_catalog as c
    cfg=c.config()
    owner=[cfg['current'],request['current']]
    now=time.monotonic()
    p=D/'trend'
    prev=read(p,{})
    mobile=opts['mobile']
    if prev.get('owner')==owner and now-prev['time']<(300 if mobile else 120):return
    with_guard=guard('work.lock',False)
    if not with_guard:return
    with with_guard:
        q=sample(10809)
        state=streak(prev,owner,now,q,mobile)
        write(p,state)
        if not q:return
        record(*owner,q)
        if state['slow']<(4 if mobile else 3) or now<read(D/'hold',0) or cfg.get('preferred'):return
        ranks={(v['profile'],v['name']):v['score'] for v in ranking()}
        entries=h.load()
        opts=b.options([e['name'] for e in entries])
        for n in sorted([n for n in opts if n!=owner[1] and n not in request['cool'] and [owner[0],n] not in request['cool']],key=lambda n:-ranks.get((owner[0],n),0))[:2]:
            try:
                def check(port):
                    alt=sample(port)
                    if alt:record(owner[0],n,alt)
                    if not better(q,alt,mobile):return False
                    return better(q,sample(port),mobile)
                if h.candidate(entries[opts[n]]['proxy'],n,owner[0],check):
                    return dict(switch=n,profile=owner[0],degraded=True)
            except Exception:continue

def echo(sock,ip,mtu,seq):
    token=os.urandom(8)
    packet=struct.pack('!BBHHH',8,0,0,os.getpid()&65535,seq)+token+bytes(mtu-36)
    total=sum(struct.unpack('!%dH'%(len(packet)//2),packet))
    while total>>16:total=(total&65535)+(total>>16)
    packet=packet[:2]+struct.pack('!H',(~total)&65535)+packet[4:]
    try:
        sock.sendto(packet,(ip,0))
        end=time.monotonic()+1
        while time.monotonic()<end:
            sock.settimeout(max(.01,end-time.monotonic()))
            buf,peer=sock.recvfrom(2048)
            offset=(buf[0]&15)*4
            if peer[0]==ip and buf[offset:offset+1]==b'\0' and buf[offset+8:offset+16]==token:return True
    except OSError:pass
    return False

def probe():
    active=read(D/'active.json',{})['outbounds']
    proxy=active[0]
    relay=proxy.get('streamSettings',{}).get('sockopt',{}).get('dialerProxy')
    if relay:proxy=next(x for x in active if x['tag']==relay)
    host=proxy['settings'].get('vnext',[proxy['settings']])[0]['address']
    addr=socket.gethostbyname(host)
    if not ipaddress.IPv4Address(addr).is_global:raise ValueError()
    with socket.socket(socket.AF_INET,socket.SOCK_RAW,socket.IPPROTO_ICMP) as s:
        s.setsockopt(socket.IPPROTO_IP,10,2) # Linux IP_MTU_DISCOVER, IP_PMTUDISC_DO
        for destination,kind in [(addr,'server'),('9.9.9.9','reference')]:
            if not any(echo(s,destination,1280,i) for i in range(2)):continue
            for size in (1500,1492,1460,1420,1400,1360,1320,1280):
                if sum(echo(s,destination,size,i) for i in range(3))>=2:return size,kind
    return 0,'unknown'

def start():
    lock=guard('mtu.lock',False)
    if not lock:raise ValueError()
    with lock:
        write(D/'mtu',dict(running=True))
        sp.Popen([sys.executable,'-B',__file__],pass_fds=(lock.fileno(),),stdin=sp.DEVNULL,stdout=sp.DEVNULL,stderr=sp.DEVNULL,start_new_session=True)

def state():
    import beryl_catalog as c
    profiles=read(P/'settings',{}).get('profiles',{})
    return dict(options=config(),rows=[r for r in ranking() if r['profile'] in profiles][:80],
        mtu=read(D/'mtu',{}),trend=read(D/'trend',{}),switch=read(D/'handover',{}))

if __name__=='__main__':
    try:
        import beryl_catalog as c
        cfg=c.config()
        size,kind=probe()
        write(D/'mtu',dict(size=size,kind=kind,server=cfg['server'],profile=cfg['current']))
    except Exception:write(D/'mtu',dict(size=0))
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_luci.py" <<'BERYL_FILE'
"""Find a local LuCI login page without credentials or redirects."""
import ipaddress,subprocess,sys
PATH='/cgi-bin/luci/admin/network/beryl'

def urls(ip,configured):
    ip=str(ipaddress.IPv4Address(ip))
    ports=['443','8443']+[v.split(':')[-1] for v in configured]
    for port in dict.fromkeys(ports):
        if not port.isdecimal() or len(port)>5 or not 1<=int(port)<=65535:continue
        url='https://'+ip+('' if port=='443' else ':'+port)+PATH
        try:
            r=subprocess.run(['curl','-q','-ks','--noproxy','*','--max-time','2','--max-filesize','262144','-w','\n%{http_code}',url],capture_output=True,timeout=3)
            body,_,code=r.stdout.rpartition(b'\n')
            if not r.returncode and code in (b'200',b'401',b'403') and b'/luci-static/' in body and (b'luci_username' in body or b'luci_password' in body or b'LuCI' in body):
                yield url
        except (OSError,subprocess.TimeoutExpired):continue
if __name__=='__main__':
    found=list(urls(sys.argv[1],sys.argv[2:]))
    print('\n'.join(found) if found else 'Не удалось подтвердить адрес LuCI. Откройте расширенные настройки в панели GL.iNet.')
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_native.py" <<'BERYL_FILE'
"""One-shot ARM64 helpers. Subscription data travels only over anonymous pipes."""
import os, subprocess
from pathlib import Path

CORE=Path('/usr/libexec/beryl-core')

def available():
    return os.access(CORE,os.X_OK) and os.uname().machine in ('aarch64','arm64')

def ranges(items,*,text=False):
    # The helper only writes after input EOF. Keep both pipes bounded.
    with subprocess.Popen([CORE,'whitelist' if text else 'ranges'],stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                          bufsize=65536) as child:
        try:
            with child.stdin as src:
                for item in items:
                    if text:
                        src.write(item)
                        src.write(b'\n')
                        del item  # release this feed before fetching the next one
                    else:src.write(item.to_bytes(8,'big'))
            ips=[]
            for line in child.stdout:
                if line.startswith(b'='):
                    if line.endswith(b'\n') and not child.stdout.read(1) and child.wait()==0:
                        return ips,int(line[1:])
                    break
                ips.append(line[:-1].decode('ascii'))
            raise ValueError('Incomplete native response')
        except BrokenPipeError:
            raise ValueError('Invalid whitelist') from None
        finally:
            if child.poll() is None:child.kill()

def memory():
    keys=['Xray','DNSCrypt','VPN','Панель','Политика DNS']
    values=subprocess.check_output([CORE,'memory'],timeout=3).splitlines()
    if len(values)!=len(keys) or not all(v.isdigit() for v in values):
        raise ValueError('Invalid native metrics')
    return {k:int(v) for k,v in zip(keys,values) if int(v)}

def json_entries(raw):
    import json
    try:
        index=subprocess.check_output([CORE,'subscription-index'],input=raw,
                                      stderr=subprocess.DEVNULL,timeout=15)
    except subprocess.CalledProcessError:
        raise ValueError('Invalid subscription array') from None
    offsets=index.splitlines()
    if not 1<=len(offsets)<=100 or raw[:1]!=b'[' or raw[-1:]!=b']':
        raise ValueError('Invalid subscription index')
    start=1
    for i,offset in enumerate(offsets):
        end=int(offset)
        last=i==len(offsets)-1
        if not start<=end<len(raw) or raw[end]!=(93 if last else 44) or (last and end!=len(raw)-1):
            raise ValueError('Invalid subscription separator')
        yield json.loads(raw[start:end].decode('utf-8'))
        start=end+1

def domains(data):
    if data.isascii() and available():
        result=subprocess.run([CORE,'domains'],input=data,capture_output=True,timeout=30)
        if result.returncode: raise ValueError('Invalid domain')
        return result.stdout.decode('ascii').splitlines()
    import io, re
    names=set()
    with io.TextIOWrapper(io.BytesIO(data),encoding='utf-8') as stream:
        for raw in stream:
            item=raw.partition('#')[0].strip()
            if not item: continue
            name=item.lower().encode('idna').decode()
            if not re.fullmatch(r'[a-z0-9-]+(?:\.[a-z0-9-]+)+',name):
                raise ValueError('Invalid domain')
            names.add(name)
            if len(names)>5000: raise ValueError('Whitelist bounds')
    return sorted(names)
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_plus.py" <<'BERYL_FILE'
import fcntl,json,time,subprocess,sys
from pathlib import Path
from beryl_devices import D,P,ram_percent,cpu_totals,read,write

def guard(name,wait=True):
    f=(D/name).open('a')
    try:fcntl.flock(f,fcntl.LOCK_EX|(0 if wait else fcntl.LOCK_NB))
    except BlockingIOError:
        f.close()
        return None
    return f

def log(msg):
    try:
        with guard('journal.lock'):
            p=D/'journal'
            rows=read(p,[])
            if not rows or rows[0][1]!=msg:
                write(p,[[time.strftime('%Y-%m-%d %H:%M:%S'),msg]]+rows[:69])
    except OSError:pass

def prefs():
    return read(P/'preferences',dict(cross=False,auto=False,hour=4,stars=[]))

def validate(x):
    if set(x)!={'cross','auto','hour','stars'} or type(x['cross'])!=bool or type(x['auto'])!=bool or type(x['hour'])!=int or not 0<=x['hour']<24:raise ValueError()
    if not isinstance(x['stars'],list) or len(x['stars'])>100:raise ValueError()
    for pair in x['stars']:
        if not isinstance(pair,list) or len(pair)!=2 or not all(isinstance(s,str) and 0<len(s)<=200 for s in pair):raise ValueError()

def schedule():
    x=prefs()
    if not x['auto'] or time.localtime().tm_hour!=x['hour'] or time.time()<1700000000:return
    day=time.strftime('%Y-%m-%d')
    if read(P/'checked',None)==day:return
    import beryl_update
    beryl_update.start('daily')
    write(P/'checked',day)

def measure(profile,name,result):
    import beryl_link
    beryl_link.record(profile,name,result)
    with guard('quality.lock'):
        p=D/'quality'
        now=int(time.time())
        rows=[r for r in read(p,[]) if now-86400<r[0]<=now]
        rows.append([now,profile,name,bool(result['ok']),result.get('ms'),result.get('speed')])
        write(p,rows[-3500:])

def score(rows,profile,name):
    samples=[r for r in rows if r[1:3]==[profile,name] and 0<=time.time()-r[0]<86400]
    if not samples:return 500
    ok=[int(r[3]) for r in samples]
    ms=[r[4] for r in samples if r[4]!=None]
    speed=[r[5] for r in samples if r[5]]
    return ((1-sum(ok)/len(ok))*1200+sum(a!=b for a,b in zip(ok,ok[1:]))*400/len(ok)
            +(sum(ms)/len(ms) if ms else 250)-min(200,sum(speed)/max(1,len(speed))/5000))

def startup():
    data=read(D/'startup',{})
    if not data:return []
    steps=data['steps']
    confirmed=read(D/'confirmed',0)
    if confirmed>=data['start']:steps.append(['https',round(confirmed-data['start'],1)])
    return steps

def platform_info():
    import re
    def text(path):
        try:return Path(path).read_text().strip()
        except OSError:return ''
    board=text('/tmp/sysinfo/board_name')
    release=re.search(r"^DISTRIB_RELEASE=['\"]?(\d+\.\d+(?:\.\d+|-SNAPSHOT)?)['\"]?$",text('/etc/openwrt_release'),re.M)
    return dict(model='Cudy TR3000 V1' if board=='cudy,tr3000-v1' else 'GL-MT3600BE' if board=='glinet,gl-mt3600be' else 'GL-MT3000' if board in ('glinet,mt3000-snand','glinet,gl-mt3000','glinet,mt3000') else 'other',
                openwrt=release[1] if release else 'unknown')

def state():
    import beryl_devices as dev
    rows=read(D/'journal',[])
    rows+=[[r[0],'VPN · '+r[1]+' → '+r[2]] for r in read(P/'switches',{}).get('events',[])]
    rows+=[[r['end'],'Tailscale · '+r['reason']+' · '+str(r['seconds'])+' с'] for r in read(P/'ts-history.json',{}).get('events',[])]
    total,idle=cpu_totals()
    a,b=read(D/'cpu',[total,idle])
    write(D/'cpu',[total,idle])
    try:temp=round(int(Path('/sys/class/thermal/thermal_zone0/temp').read_text())/1000,1)
    except (OSError,ValueError):temp=None
    h=dev.chart_sample()
    import beryl_features
    import beryl_safety
    import beryl_link
    return dict(link=beryl_link.state(),safety=beryl_safety.report(),features=beryl_features.state(),startup=startup(),platform=platform_info(),prefs=prefs(),via=read(P/'via.json',{}),events=sorted(rows,reverse=True)[:50],
        cpu=round(100*(1-(idle-b)/(total-a))) if total>a else None,temp=temp,
        ram=round(ram_percent()),clients=sum(d['online'] for d in dev.discover().values()),
        series=h.get('series',[]) if 0<=time.monotonic()-h.get('at',-60)<18 else [])

def action(op,x):
    if op=='fleet':
        import beryl_fleet
        return beryl_fleet.action(x)
    if op=='balance':
        import beryl_balance
        beryl_balance.save(x)
    elif op=='link':
        import beryl_link
        beryl_link.validate(x)
        write(P/'link.json',x)
        (D/'trend').unlink(missing_ok=True)
    elif op=='mtu':
        import beryl_link
        beryl_link.start()
    elif op=='groups':
        import beryl_features
        beryl_features.save_groups(x)
    elif op in ('agh','agh_reset'):
        import beryl_features
        beryl_features.configure(op=='agh_reset')
    elif op=='bench':
        import beryl_bench
        beryl_bench.start()
    elif op=='prefs':
        validate(x)
        write(P/'preferences',x)
    elif op=='via':
        import beryl_catalog as c
        p=P/'via.json'
        if x:
            cfg=c.config()['profiles']
            if x['profile']==x['via_profile']:raise ValueError()
            for k,labels in [('profile',[x['server']]+x['extra_servers']),('via_profile',[x['via_server']])]:
                entries=c.read(cfg[x[k]])['entries']
                ids=c.b.options([e['name'] for e in entries])
                for n in labels:
                    proxy=entries[ids[n]]['proxy']
                    if not proxy or k=='via_profile' and proxy['protocol']!='vless':raise ValueError()
            write(p,x)
        else:p.unlink(missing_ok=True)
    else:
        import beryl_archive
        return beryl_archive.action(op,x)
    return {'ok':True}
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_safety.py" <<'BERYL_FILE'
"""Bounded recovery, verified tunnel cache and independent post-start checks."""
import gzip,json,subprocess as sp,sys,time
from pathlib import Path
from beryl_devices import D,P,read,write,atomic
from beryl_plus import log,guard
POLICY=P/'protection.json'
SAFE=P/'verified.gz'
FW='/usr/libexec/beryl-fw'
MODES=('normal','strict','emergency')
WINDOW=600
LIMIT=3

def mode():
    return read(POLICY,{}).get('mode','normal')

def locked():
    try:
        table=sp.check_output(['nft','list','table','inet','beryl_lock'],stderr=sp.DEVNULL,timeout=3)
        board=Path('/tmp/sysinfo/board_name')
        if board.exists() and board.read_text().strip()=='cudy,tr3000-v1' and b'chain router_dns' not in table:return False
        return all(x in table for x in (b'hook forward',b'hook prerouting',b'chain localdns',b'drop'))
    except (OSError,sp.SubprocessError):return False

def lan_dns(allow):
    sp.run([FW,'dns-on' if allow else 'dns-off'],check=True,capture_output=True,timeout=4)

def enforce(enabled,policy=None):
    need=enabled and (policy or mode())=='strict'
    if need or locked():
        sp.run([FW,'lock' if need else 'unlock'],check=True,capture_output=True,timeout=5)

    if need and dns_status()=='vpn':lan_dns(True)

def change(value,enabled):
    if value not in MODES:raise ValueError()
    old=mode()
    try:
        enforce(enabled,value)
        write(POLICY,dict(mode=value))
    except Exception:
        enforce(enabled,old)
        raise
    log('Защита · '+{'normal':'обычный режим','strict':'Kill Switch','emergency':'разрешён аварийный выход'}[value])

def attempts(now):
    return [t for t in read(D/'retries',[]) if 0<=now-t<WINDOW]

def permit(now):
    recent=attempts(now)
    if len(recent)>=LIMIT:return False
    write(D/'retries',recent+[now])
    return True

def key():
    import beryl as b
    return b.identity()

def snapshot():
    # Keep only the running configuration after successful connectivity checks.
    import beryl as b
    old=b.read('status')
    if not old.get('ready') or not old.get('country'):return
    signature=key()
    stamp=(D/'active.json').stat().st_mtime_ns
    if SAFE.exists() and read(D/'verified-stamp',None)==[signature,stamp]:return
    active=b.read('active.json')
    if not active['routing']['rules'] or not active['outbounds']:return
    title=old['message'].split(' · ')[:4]
    from beryl_stream import pack
    packed=pack([signature,old['names'],' · '.join(title),active])
    if key()!=signature or (D/'active.json').stat().st_mtime_ns!=stamp:return
    if not SAFE.exists() or SAFE.read_bytes()!=packed:atomic(SAFE,packed)
    write(D/'verified-stamp',[signature,stamp])

def recover():
    import beryl as b
    try:
        packed=SAFE.read_bytes()
        ident,names,title,data=json.loads(gzip.decompress(packed))
        if ident!=key() or not names or not data['routing']['rules'] or not data['outbounds']:return False
        if b.cache.exists() and b.cache.read_bytes()==packed:return False
        atomic(b.cache,packed)
        log('Восстановлена проверенная конфигурация Xray')
        write(D/'restored',time.strftime('%d.%m %H:%M:%S'))
        return True
    except Exception:return False

def dns_status():
    import beryl_dns as dns
    try:current=dns.CONF.read_text()
    except OSError:return 'missing'
    if current==dns.config(dns.DIRECT):return 'direct'
    if current!=dns.config(dns.VPN):return 'mismatch'
    return 'vpn'

def full(generation):
    import beryl_diag as diag,beryl_ts
    def test(fn):
        try:return fn()[0] is True
        except Exception:return False
    with guard('work.lock'):
        if read(D/'generation',None)!=generation:return
        tests={n:test(fn) for n,fn in [('xray',diag.xray),('routes',diag.routing),('vpn',lambda:diag.internet(True)),('dns',diag.dnsroute),('resolver',diag.resolver)]}
        try:
            ts=beryl_ts.read()
            tests['tailscale']=bool(ts['connected']) if ts['wanted'] else None
        except Exception:tests['tailscale']=False if Path(beryl_ts.CLI[0]).exists() else None
        if read(D/'generation',None)!=generation:return
        if all(tests[n] for n in ('xray','routes','vpn','dns','resolver')):
            try:snapshot()
            except Exception:log('Не удалось сохранить проверенную конфигурацию')
        if read(D/'generation',None)==generation:
            write(D/'selftest',dict(tests=tests,at=time.strftime('%d.%m %H:%M:%S'),generation=generation))
            log('Самодиагностика · '+('требуется проверка' if False in tests.values() else 'успешно'))

def launch():
    lock=guard('selftest.lock',False)
    if not lock:return False
    with lock:
        generation=read(D/'generation',None)
        if generation is None:return False
        sp.Popen([sys.executable,'-B',__file__,str(generation)],pass_fds=(lock.fileno(),),
             start_new_session=True,stdin=sp.DEVNULL,stdout=sp.DEVNULL,stderr=sp.DEVNULL)
        return True

def report():
    now=time.monotonic()
    recent=attempts(now)
    test=read(D/'selftest',{})
    if test.get('generation')!=read(D/'generation',None):test={}
    f=guard('selftest.lock',False)
    if f:f.close()
    return dict(mode=mode(),locked=locked(),dns=dns_status(),tests=test.get('tests',{}),at=test.get('at',''),
        checking=f is None,attempts=len(recent),pause=max(0,int(recent[0]+WINDOW-now)) if len(recent)>=LIMIT else 0,
        verified=SAFE.exists(),restored=read(D/'restored',''),emergency=read(D/'emergency',''))

if __name__=='__main__':full(int(sys.argv[1]))
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_sites.py" <<'BERYL_FILE'
"""Personal direct domains, shared across subscriptions."""
import os,re,tempfile
from pathlib import Path
from urllib.parse import urlsplit

path=Path('/etc/beryl/sites')
builtins=['domain:max.ru','domain:oneme.ru','domain:ozon.ru','domain:ozone.ru','domain:wildberries.ru','domain:avito.ru','domain:lolomedai.com','domain:vk.com','domain:telemost.yandex.ru']

def normalize(text):
    if not isinstance(text,str) or len(text)>12000: raise ValueError('size')
    result={}
    for i,line in enumerate(text.splitlines(),1):
        raw=line.strip()
        if not raw: continue
        try:
            if any(c.isspace() or ord(c)<32 or c=='\\' for c in raw): raise ValueError()
            u=urlsplit(raw if '://' in raw else 'https://'+raw)
            if u.scheme not in ('http','https') or not u.hostname or u.username is not None or u.port==0:
                raise ValueError()
            host=u.hostname.removeprefix('*.').encode('idna').decode('ascii').lower().removesuffix('.')
            labels=host.split('.')
            if len(host)>253 or len(labels)<2 or labels[-1].isdigit(): raise ValueError()
            if any(not re.fullmatch('[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?',x) for x in labels):
                raise ValueError()
            result[host]=True
        except (ValueError,UnicodeError): raise ValueError(str(i)) from None
    if len(result)>200 or len('\n'.join(result))>12000: raise ValueError('size')
    return list(result)

def load():
    try: return normalize(path.read_text())
    except FileNotFoundError: return []

def store(text):
    names=normalize(text)
    fd,tmp=tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd,'w') as f:
            f.write('\n'.join(names))
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp,path)
    finally:
        Path(tmp).unlink(missing_ok=True)
    return names

def merge(rules,names):
    for r in rules:
        if r.get('outboundTag')=='direct' and 'domain:max.ru' in r.get('domain',[]):
            r['domain']=list(dict.fromkeys(builtins+['domain:'+n for n in names]))
            return
    raise ValueError('Missing service rule')
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_snapshot.py" <<'BERYL_FILE'
"""Read-only local state for rpcd. No commands, credentials or state files."""
import json,socket,struct,os
PATH='/tmp/beryl-vpn/luci.sock'
LIMIT=4*1024*1024

def root_peer(conn):
    pid,uid,gid=struct.unpack('3i',conn.getsockopt(socket.SOL_SOCKET,socket.SO_PEERCRED,12))
    return uid==0 and pid>0

def fetch(compact=False):
    with socket.socket(socket.AF_UNIX) as conn:
        conn.settimeout(4)
        conn.connect(PATH)
        if not root_peer(conn):raise PermissionError()
        conn.sendall(b'L' if compact else b'S')
        with conn.makefile('rb') as stream:
            header=stream.read(4)
            if len(header)!=4:raise EOFError()
            n=int.from_bytes(header,'big')
            if not 0<n<=LIMIT:raise ValueError()
            raw=stream.read(n)
            if len(raw)!=n:raise EOFError()
            return raw.decode()

def serve(snapshot):
    try:
        with socket.socket(socket.AF_UNIX) as listener:
            try:os.unlink(PATH)
            except FileNotFoundError:pass
            listener.bind(PATH)
            os.chmod(PATH,0o600)
            listener.listen(4)
            while True:
                conn,_=listener.accept()
                with conn:
                    try:
                        conn.settimeout(1)
                        if not root_peer(conn):continue
                        mode=conn.recv(1)
                        if mode not in (b'S',b'L'):continue
                        data=snapshot()
                        enrich(data,mode==b'L')
                        raw=json.dumps(data,ensure_ascii=False,separators=(',',':')).encode()
                        conn.sendall(len(raw).to_bytes(4,'big')+raw)
                    except Exception:continue
                    finally:
                        # Do not keep the last LuCI response during idle periods.
                        data=raw=None
    except OSError:return

def enrich(data,compact=False):
  import beryl_probe,beryl_sites,beryl_update
  data['update']=beryl_update.status()
  if not compact and not data['update']['busy']:
      import beryl_diag
      data['diag']=beryl_diag.state()
  data['sites']=beryl_sites.load()
  try: applied=beryl_probe.b.read('sites-state')
  except (OSError,ValueError): applied={}
  data['sites_status']=('off' if not data.get('enabled') else 'error' if applied.get('error')
                        else 'active' if applied.get('applied')==data['sites'] else 'pending')
  import beryl_catalog
  beryl_catalog.state(data)
  beryl_probe.state(data)
  import beryl_ip
  beryl_ip.state(data)
  if beryl_update.LIGHT:
   import beryl_safety
   data['plus']={'safety':beryl_safety.report()}
   return
  try:
   import beryl_plus
   data['plus']=beryl_plus.state()
  except Exception:pass
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_storage.py" <<'BERYL_FILE'
"""Storage diagnostics and pinned SFTP backup."""
import stat,base64,datetime,json,os,re,shutil,subprocess as sp,sys,tempfile,time,secrets
from pathlib import Path
from beryl_devices import D,P,read,write
from beryl_plus import guard
os.umask(0o077)
KEY=P/'nas-key'
CFG=P/'nas.json'
LOG=P/'nas-result'
BOARDS={'glinet,mt3000-snand','glinet,gl-mt3000','glinet,mt3000','glinet,gl-mt3600be'}
def supported(board,release):
    if board=='cudy,tr3000-v1':return bool(re.fullmatch(r'25[.]12[.]\d+',release))
    if release.startswith("24.10."):return board in BOARDS and board!="glinet,gl-mt3600be" and bool(re.fullmatch(r"24[.]10[.]\d+",release))
    return board in BOARDS and (bool(re.fullmatch(r'25\.12\.\d+',release)) or board=='glinet,gl-mt3600be' and release=='25.12-SNAPSHOT')
def platform():
    board=Path('/tmp/sysinfo/board_name').read_text().strip()
    release=next(x for x in Path('/etc/openwrt_release').read_text().splitlines() if x.startswith('DISTRIB_RELEASE=')).split('=',1)[1].strip("'\"")
    return dict(board=board,release=release,compatible=bool(supported(board,release) and shutil.which('opkg' if release.startswith('24.10.') else 'apk')))
def system_memory(info,block):
    result={}
    if 'SUnreclaim' in info:result['slabFixed']=info['SUnreclaim']
    if 'SwapTotal' in info and 'SwapFree' in info and info['SwapTotal']>0:
        result['swapUsed']=max(0,info['SwapTotal']-info['SwapFree'])
    try:
        devices=list(block.glob('zram[0-9]*'))
        raw=used=0
        for device in devices:
            with (device/'mm_stat').open('rb',buffering=512) as f:
                original,compressed,physical=map(int,f.readline().split()[:3])
            if min(original,compressed,physical)<0:return result
            raw+=original
            used+=physical
        if devices:result.update(zramRaw=raw,zramRam=used)
    except (OSError,ValueError):pass
    return result

def memory(proc=Path('/proc'),bins=Path('/tmp/cudy-vpn-bin'),block=Path('/sys/block')):
    try:
        info={x.split(':')[0]:int(x.split()[1])*1024 for x in (proc/'meminfo').read_text().splitlines() if ':' in x}
        total,available=info['MemTotal'],info['MemAvailable']
    except (OSError,ValueError,KeyError,IndexError):return None
    import beryl_native
    parts=None
    if proc==Path('/proc') and beryl_native.available():
        try:parts=beryl_native.memory()
        except (OSError,ValueError,sp.SubprocessError):pass
    if parts is None:
        parts={}
        scripts={b'/usr/libexec/beryl.py':'VPN',b'/usr/libexec/beryl-panel.py':'Панель',b'/usr/libexec/beryl_dns.py':'Политика DNS'}
        for d in proc.glob('[0-9]*'):
            try:
                cmd=(d/'cmdline').read_bytes().split(b'\0')
                name=cmd[0].split(b'/')[-1]
                if name==b'xray' and b'run' in cmd and str(D/'active.json').encode() in cmd:key='Xray'
                elif name==b'dnscrypt-proxy' and any(x.startswith(b'/usr/libexec/beryl-') for x in cmd):key='DNSCrypt'
                elif name==b'beryl-core' and cmd[1:2]==[b'dns-monitor']:key='Политика DNS'
                elif name.startswith(b'python'):key=next((scripts[x] for x in cmd[:4] if x in scripts),None)
                else:continue
                if key:
                    value=next(int(s.split()[1]) for s in (d/'status').read_text().splitlines() if s.startswith('RssAnon:'))
                    parts[key]=parts.get(key,0)+value*1024
            except (OSError,StopIteration,IndexError,ValueError):continue
    tmp=0
    modes={}
    for name in ('xray','dnscrypt-proxy'):
        try:
            path=bins/name
            if path.is_symlink() and path.is_file() and os.path.ismount(path.resolve().parent):
                modes[name]='SquashFS'
            elif path.is_file() and not path.is_symlink():
                tmp+=path.stat().st_blocks*512
                modes[name]='ОЗУ'
        except OSError:pass
    return dict(total=total,available=available,parts=parts,tmp=tmp,modes=modes,anon=sum(parts.values()),**system_memory(info,block))

def measure(paths,seen,allocated=False):
    # Skip symlinks, duplicate inodes, sockets and files vanishing during a refresh.
    size=0
    for p in paths:
        try:
            st=p.lstat()
            key=st.st_dev,st.st_ino
            if key in seen:continue
            seen.add(key)
            if stat.S_ISDIR(st.st_mode):
                size+=measure(p.iterdir(),seen,allocated)
            elif stat.S_ISREG(st.st_mode):
                size+=st.st_blocks*512 if allocated else st.st_size
        except OSError:continue
    return size

def footprint(root=Path('/')):
    seen=set()
    code=[root/p for p in ('usr/libexec/rpcd/beryl','usr/libexec/kolynchek-release.pub',
        'usr/share/luci/menu.d/beryl.json','usr/share/rpcd/acl.d/beryl.json',
        'www/luci-static/resources/view/beryl.js','www/luci-static/resources/kolqr.js',
        'usr/share/luci/menu.d/cudy-travel.json','www/luci-static/resources/view/cudy-travel-v3.js',
        'etc/init.d/cudy-vpn-bin')]
    for d,pattern in [('etc/init.d','beryl*'),('usr/libexec','beryl*'),('usr/libexec/__pycache__','beryl*.pyc')]:
        code.extend((root/d).glob(pattern))
    sizes={'Программы и LuCI':measure(code,seen)}
    for label,path in [('Настройки и статистика','etc/beryl'),('Обновления и резерв','etc/kolynchek-update'),
                       ('База производителей','etc/kolynchek-oui.gz'),('Сжатые программы Cudy','usr/lib/cudy-vpn'),
                       ('Xray · SquashFS','usr/lib/beryl-xray/core.sqfs')]:
        n=measure([root/path],seen)
        if n:sizes[label]=n
    engines=measure([root/'usr/bin/xray',root/'usr/sbin/dnscrypt-proxy'],seen)
    if engines:sizes['Xray и DNSCrypt']=engines
    tmp=measure([root/'tmp'/name for name in ('beryl-vpn','kolynchek-update','cudy-vpn-bin')],set(),True)
    return dict(sizes=sizes,projectFlash=sum(sizes.values()),projectTmp=tmp)

def report():
    fs=shutil.disk_usage('/overlay')
    chips=[]
    for p in Path('/sys/class/ubi').glob('ubi[0-9]*'):
        if '_' in p.name:continue
        row={'name':p.name}
        for key in ('max_ec','bad_peb_count','reserved_for_bad','ro_mode'):
            try:row[key]=int((p/key).read_text())
            except (OSError,ValueError):pass
        chips.append(row)
    return dict(memory=memory(),total=fs.total,free=fs.free,used=fs.used,chips=chips,**footprint(),**platform())
def validate(c):
    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9.-]{0,252}',c['host']):raise ValueError()
    if not re.fullmatch(r'[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}',c['user']):raise ValueError()
    if type(c['port'])!=int or not 1<=c['port']<=65535:raise ValueError()
    if not re.fullmatch(r'/[A-Za-z0-9_./-]{0,220}',c['folder']) or '..' in c['folder'].split('/'):raise ValueError()
    if not re.fullmatch(r'ssh-ed25519 [A-Za-z0-9+/]{68}',c['key']):raise ValueError()
    if not base64.b64decode(c['key'].split()[1],validate=True).startswith(b'\x00\x00\x00\x0bssh-ed25519\x00\x00\x00 '):raise ValueError()
    if type(c['hour'])!=int or not 0<=c['hour']<=23 or type(c['daily'])!=bool:raise ValueError()
    if not 12<=len(c['password'])<=256 or any(x in c['password'] for x in '\r\n\0'):raise ValueError()
def generate():
    if not KEY.exists():
        sp.run(['ssh-keygen','-q','-t','ed25519','-N','','-C','Kolynchek','-f',str(KEY)],check=True,timeout=10,capture_output=True)
def upload(c,data):
    import beryl_archive as archive
    validate(c)
    if not KEY.exists():raise ValueError()
    name=time.strftime('Kolynchek-%Y%m%d-%H%M%S-')+secrets.token_hex(4)+'.kvpn'
    with tempfile.TemporaryDirectory(dir=D) as tmp:
        f=Path(tmp)
        blob=archive.pack(data,c['password'])
        if archive.unpack(blob,c['password'])!=data:raise ValueError()
        (f/'backup').write_text(blob)
        (f/'hosts').write_text('kol-nas '+c['key']+'\n')
        args=['sftp','-F','/dev/null','-b','-','-P',str(c['port']),'-i',str(KEY)]
        for opt in ('HostKeyAlias=kol-nas','UserKnownHostsFile='+str(f/'hosts'),'GlobalKnownHostsFile=/dev/null','StrictHostKeyChecking=yes','UpdateHostKeys=no','IdentitiesOnly=yes','IdentityAgent=none','BatchMode=yes','ConnectTimeout=10','HostKeyAlgorithms=ssh-ed25519','PasswordAuthentication=no'):
            args+=['-o',opt]
        args+=[c['user']+'@'+c['host']]
        steps=f"cd {c['folder']}\nput backup {name}.part\nget {name}.part verify\n"
        def run(script):
            sp.run(args,cwd=tmp,input=script.encode(),capture_output=True,timeout=75,check=True)
        run(steps)
        if (f/'verify').read_text()!=blob:raise ValueError()
        run(f"cd {c['folder']}\nrename {name}.part {name}\n")
        return name
def execute(c):
    try:
        import beryl_archive as archive
        msg='Проверена копия '+upload(c,archive.snapshot())
    except Exception:msg='Ошибка копии. Проверьте ключи, путь, права и доступность NAS.'
    write(LOG,dict(time=time.strftime('%Y-%m-%d %H:%M'),msg=msg))
def worker(immediate=False):
    while True:
        if not immediate:time.sleep(60)
        immediate=False
        try:
            c=read(CFG,{})
            if not c.get('daily'):return
            if time.localtime().tm_hour==c['hour'] and time.time()>1700000000:
                with guard('nas.lock'):
                    today=time.strftime('%Y-%m-%d')
                    if c!=read(CFG,{}) or read(P/'nas-day','')==today:continue
                    execute(c)
                    write(P/'nas-day',today)
        except Exception:pass
def action(op,x):
    import beryl_update as u
    if op=='channel':
        if x not in ('stable','beta','light'):raise ValueError()
        lock=u.lock()
        if not lock:raise RuntimeError()
        with lock:
            write(P/'channel',x)
            for path in (u.RAM/'release',u.RAM/'status',P/'tg-version') :path.unlink(missing_ok=True)
    if op=='clean':
        files={'logs':[D/'journal',D/'diag-history',u.RAM/'updater.log'],'history':[P/'switches',P/'ts-history.json'],'transfer':[D/'transfer'],'cache':[Path('/etc/kolynchek-oui.gz')]}
        with guard('transfer.lock'),guard('journal.lock'):
            for path in files[x]:path.unlink(missing_ok=True)
    lock=guard('nas.lock',False)
    if op in ('key','upload','schedule','disable'):
        if not lock:raise RuntimeError()
        with lock:
            if op=='key':generate()
            elif op=='disable':CFG.unlink(missing_ok=True)
            else:
                x['key']=' '.join(x['key'].split()[:2])
                validate(x)
                if not KEY.exists():raise ValueError()
                if op=='schedule':
                    if not x['daily']:raise ValueError()
                    write(CFG,x)
                else:
                    proc=sp.Popen([sys.executable,'-B',__file__],stdin=sp.PIPE,stdout=sp.DEVNULL,stderr=sp.DEVNULL,start_new_session=True,pass_fds=(lock.fileno(),))
                    with proc.stdin:proc.stdin.write(json.dumps(x).encode())
                    return dict(started=True)
        lock=guard('nas.lock',False)
    busy=not lock
    if lock:lock.close()
    c=read(CFG,{})
    c.pop('password',None)
    pub=KEY.with_suffix('.pub')
    return dict(storage=report(),channel=u.channel(),busy=busy,nas=c,public=pub.read_text().strip() if pub.exists() else '',result=read(LOG,{}),tools=bool(shutil.which('ssh-keygen') and shutil.which('sftp')))
if __name__=='__main__':execute(json.load(sys.stdin))
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_stream.py" <<'BERYL_FILE'
"""Bounded JSON buffers for Xray configurations with large IP lists."""
import hashlib,json,zlib

def chunks(data,compact=False):
    # The cache and routing revision use different JSON whitespace conventions.
    sep=(',',':') if compact else (', ',': ')
    comma,colon=(s.encode() for s in sep)
    encoder=json.JSONEncoder(sort_keys=True,separators=sep)
    def encode(x):
        return encoder.encode(x).encode()
    def walk(x):
        # Only the routing subtree contains the large IP table. Let the
        # standard C encoder handle small settings and outbound objects.
        if isinstance(x,dict) and not ('routing' in x or 'rules' in x or 'ip' in x):
            yield encode(x)
        elif isinstance(x,dict):
            yield b'{'
            for i,k in enumerate(sorted(x)):
                if i:yield comma
                yield encode(k)+colon
                yield from walk(x[k])
            yield b'}'
        elif isinstance(x,(list,tuple)):
            yield b'['
            if len(x)>1024 and isinstance(x[0],str):
                for i in range(0,len(x),1024):
                    if i:yield comma
                    yield encode(x[i:i+1024])[1:-1]
            else:
                for i,v in enumerate(x):
                    if i:yield comma
                    yield from walk(v)
            yield b']'
        else:yield encode(x)
    buf=bytearray()
    for part in walk(data):
        buf.extend(part)
        if len(buf)>=32768:
            yield bytes(buf)
            buf.clear()
    if buf:yield bytes(buf)

def revision(data):
    h=hashlib.sha256()
    for block in chunks(data):h.update(block)
    return h.hexdigest()[:16]

def pack(data):
    compressor=zlib.compressobj(1,zlib.DEFLATED,31)
    out=bytearray()
    for block in chunks(data,True):out.extend(compressor.compress(block))
    out.extend(compressor.flush())
    return bytes(out)
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_ts_ram.py" <<'BERYL_FILE'
"""Cudy Lite: signed OpenWrt feed into a private, volatile APK root."""
import fcntl,os,re,shutil,stat,subprocess as sp,sys,tempfile,time
from pathlib import Path
BASE=Path('/tmp/kolynchek-ts')
INIT=Path('/etc/init.d/beryl-ts-ram')
STATE=Path('/etc/tailscale')
CONFIG=Path('/etc/config/beryl_ts_ram')
STANDARD=('/usr/sbin/tailscale','/usr/sbin/tailscaled','/usr/bin/tailscale','/usr/bin/tailscaled','/etc/init.d/tailscale','/etc/init.d/tailscaled')
SERVICE="""#!/bin/sh /etc/rc.common
START=98
USE_PROCD=1
start_service() {
 [ "$(uci -q get beryl_ts_ram.settings.enabled)" = 1 ] || return 0
 procd_open_instance
 procd_set_param command /usr/bin/python3 -B /usr/libexec/beryl_ts_ram.py serve
 procd_set_param env TS_DEBUG_FIREWALL_MODE=nftables TS_NO_LOGS_NO_SUPPORT=true TS_FORCE_NOISE_443=true GOMEMLIMIT=48MiB GOGC=55
 procd_set_param respawn 3600 15 5
 procd_close_instance
}
"""

def require(flag,msg):
    if not flag:raise RuntimeError(msg)

def check():
    require(os.getuid()==0 and Path('/tmp/sysinfo/board_name').read_text().strip()=='cudy,tr3000-v1','Только Cudy TR3000 v1')
    require(not any(os.path.lexists(p) for p in STANDARD),'Найден штатный Tailscale. Замена отменена.')
    for p in Path('/proc').glob('[0-9]*/comm'):
        try:running=p.read_text().strip()=='tailscaled'
        except OSError:continue
        require(not running,'Tailscale уже запущен')
    release=Path('/etc/openwrt_release').read_text()
    m=re.search(r"^DISTRIB_RELEASE=['\x22]?(25\.12\.\d+)['\x22]?$",release,re.M)
    require(m and 'aarch64_cortex-a53' in release,'Требуется стабильная OpenWrt 25.12.x aarch64_cortex-a53')
    return m[1]

def private(path):
    path.mkdir(mode=0o700,exist_ok=True)
    s=path.lstat()
    require(stat.S_ISDIR(s.st_mode) and s.st_uid==0 and not s.st_mode&0o022,'Небезопасный каталог '+str(path))
    path.chmod(0o700)

def fetch(release,base):
    # APK verifies the signed repository index and its package digests.
    with tempfile.TemporaryDirectory(dir=base) as tmp:
        root=Path(tmp)
        for folder in ('etc/apk','lib/apk/db','var/cache/apk'):
            (root/folder).mkdir(parents=True)
        etc=root/'etc/apk'
        shutil.copytree('/etc/apk/keys',etc/'keys')
        (etc/'world').write_text('kmod-tun\nca-bundle\n')
        (etc/'repositories').write_text('https://downloads.openwrt.org/releases/'+release+'/packages/aarch64_cortex-a53/packages/packages.adb\n')
        entries=Path('/lib/apk/db/installed').read_bytes().split(b'\n\n')
        keep=[x for x in entries if re.search(rb'^P:(ca-bundle|kernel|kmod-tun|libc|libgcc1)$',x,re.M)]
        (root/'lib/apk/db/installed').write_bytes(b'\n\n'.join(keep)+b'\n\n')
        sp.run(['apk','--root',tmp,'--arch','aarch64_cortex-a53','--no-cache','--no-scripts','add','tailscale'],timeout=150,check=True)
        daemon=root/'usr/sbin/tailscaled'
        cli=root/'usr/sbin/tailscale'
        require(daemon.is_file() and not daemon.is_symlink() and cli.resolve()==daemon,'Неожиданный формат пакета Tailscale')
        for cmd,arg in [(daemon,'--version'),(cli,'version')]:
            sp.run([cmd,arg],timeout=10,check=True,stdout=sp.DEVNULL)
        daemon.chmod(0o700)
        daemon.replace(base/'tailscaled')
        (base/'tailscale').unlink(missing_ok=True)
        (base/'tailscale').symlink_to('tailscaled')

def prepare(release):
    private(BASE)
    with (BASE/'lock').open('a') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        if not (BASE/'tailscale').is_file():
            mem=next(int(s.split()[1]) for s in Path('/proc/meminfo').read_text().splitlines() if s.startswith('MemAvailable:'))
            require(mem>=98304 and shutil.disk_usage('/tmp').free>=64*1024**2,'Нужно 96 МиБ доступной ОЗУ и 64 МиБ в /tmp')
            fetch(release,BASE)

def install():
    release=check()
    require(shutil.disk_usage('/overlay').free>=7*1024**2,'Нужно 7 МиБ свободной флеш с запасом на обновление')
    if sp.run(['apk','info','-e','kmod-tun'],capture_output=True).returncode:
        sp.run(['apk','--no-cache','add','kmod-tun'],check=True)
    for _ in range(10):
        if Path('/dev/net/tun').exists():break
        time.sleep(.5)
    require(Path('/dev/net/tun').exists(),'Проверьте kmod-tun и /dev/net/tun')
    prepare(release)
    private(STATE)
    if not CONFIG.exists():CONFIG.write_text("config settings 'settings'\n option enabled '0'\n")
    stage=INIT.with_suffix('.new')
    stage.write_text(SERVICE)
    stage.chmod(0o755)
    stage.replace(INIT)
    print('Tailscale в ОЗУ готов. Откройте LuCI → Kolynchek VPN → Tailscale → Подключить Tailscale.')

def serve():
    delay=15
    while True:
        try:
            release=check()
            private(STATE)
            prepare(release)
            os.execv(str(BASE/'tailscaled'),['tailscaled','--state='+str(STATE/'tailscaled.state'),'--port=41641'])
        except Exception as exc:
            print('Tailscale RAM:',type(exc).__name__,'retry',delay,file=sys.stderr,flush=True)
            time.sleep(delay)
            delay=min(delay*2,300)

if __name__=='__main__':
    os.umask(0o077)
    if sys.argv[1:]==['serve']:serve()
    elif sys.argv[1:]==['install']:
        try:install()
        except Exception as e:sys.exit('Cudy Tailscale: '+str(e))
    else:sys.exit('install | serve')
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_update.py" <<'BERYL_FILE'
"""Authenticated LuCI updates. Only signed releases from the project feed."""
import zlib,gzip,base64, fcntl, hashlib, json, os, re, shutil, subprocess as sp, sys, tempfile, time
from pathlib import Path

from beryl_build import LIGHT
VERSION='3.2.7-r2'
FEED='https://raw.githubusercontent.com/kolynchek/UltimaVPNandFirewall/main/beryl-ax/release.json'
ROOT=Path('/etc/kolynchek-update')
RAM=Path('/tmp/kolynchek-update')
KEY=Path('/usr/libexec/kolynchek-release.pub')
CONF=Path('/etc/beryl')
os.umask(0o077)

def write(path,data):
    if path in (ROOT/'current',ROOT/'previous'):
        data=gzip.compress(data,compresslevel=5,mtime=0)
    temp=path.with_suffix('.new')
    temp.write_bytes(data)
    temp.replace(path)

def read(path):
    try:
        data=path.read_bytes()
        if path in (ROOT/'current',ROOT/'previous') and data.startswith(b'\x1f\x8b'):
            data=gzip.decompress(data)
        return json.loads(data)
    except (OSError,ValueError,EOFError,zlib.error): return {}

def version(v):
    if not re.fullmatch(r'\d+\.\d+\.\d+-r\d+',v): raise ValueError()
    return tuple(map(int,re.findall(r'\d+',v)))

def run(*cmd,timeout=25):
    return sp.run(cmd,check=True,capture_output=True,timeout=timeout).stdout

def channel():
    value=read(CONF/'channel')
    return value if value in ('stable','beta','light') else ('light' if LIGHT else 'stable')

def available(latest):
    if not latest:return False
    target,current=version(latest),version(VERSION)
    if (channel()=='light')!=LIGHT:
        return target[:3]>=current[:3]
    return target>current

def feed():
    name=channel()
    return FEED if name=='stable' else FEED.replace('release.json','release-'+name+'.json')

def verify(data):
    v=data['version']
    version(v)
    payload=base64.b64decode(data['installer'],validate=True)
    message=(v+' '+hashlib.sha256(payload).hexdigest()).encode()
    with tempfile.TemporaryDirectory(dir=RAM) as folder:
        d=Path(folder)
        (d/'message').write_bytes(message)
        (d/'sig').write_bytes(base64.b64decode(data['signature'],validate=True))
        run('openssl','pkeyutl','-verify','-pubin','-inkey',KEY,'-rawin','-in',d/'message','-sigfile',d/'sig')
        if data.get('channel')!=channel():raise ValueError()
        (d/'message').write_bytes(channel().encode()+b' '+message)
        (d/'sig').write_bytes(base64.b64decode(data['channel_signature'],validate=True))
        run('openssl','pkeyutl','-verify','-pubin','-inkey',KEY,'-rawin','-in',d/'message','-sigfile',d/'sig')
    return payload

def local(data):
    payload=base64.b64decode(data['installer'],validate=True)
    if hashlib.sha256(payload).hexdigest()!=data['sha256']: raise ValueError()
    return payload

def lock():
    RAM.mkdir(mode=0o700,exist_ok=True)
    f=(RAM/'lock').open('a')
    try: fcntl.flock(f,fcntl.LOCK_EX|fcntl.LOCK_NB)
    except BlockingIOError:
        f.close()
        return None
    return f

_versions={}
def display_version(path):
    # Display only. The installer always reads and verifies the actual release.
    try:
        st=path.stat()
        key=(st.st_ino,st.st_size,st.st_mtime_ns,st.st_ctime_ns)
        cached=_versions.get(path)
        if cached and cached[0]==key:return cached[1]
        value=read(path).get('version','')
        if not value:return ''
        version(value)
        _versions[path]=(key,value)
        return value
    except (OSError,ValueError,TypeError,AttributeError):return ''

def status():
    f=lock()
    busy=f is None
    if f: f.close()
    info=read(RAM/'status')
    latest=display_version(RAM/'release')
    previous=display_version(ROOT/'previous')
    return dict(version=VERSION,busy=busy,latest=latest,previous=previous,
                newer=available(latest),light=LIGHT,channel=channel(),
                message=info.get('message',''))

def note(text):
    import beryl_plus
    beryl_plus.log('Обновление · '+text)
    write(RAM/'status',json.dumps(dict(message=text)).encode())

def start(action,version=None,target=None):
    if action not in ('check','install','rollback','daily'): raise ValueError()
    f=lock()
    if not f: raise RuntimeError()
    with f:
        if version is not None or target is not None:
            if action not in ('install','rollback') or version!=VERSION or not target:raise ValueError()
            path=RAM/'release' if action=='install' else ROOT/'previous'
            if read(path).get('version')!=target:raise ValueError()
        note('Проверяем GitHub…' if action=='check' else 'Подготовка установки…')
        sp.Popen([sys.executable,'-B',__file__,action],pass_fds=(f.fileno(),),
            stdin=sp.DEVNULL,stdout=sp.DEVNULL,stderr=sp.DEVNULL,start_new_session=True)

def record(event):
    path=RAM/'updater.log'
    with path.open('w' if path.exists() and path.stat().st_size>16384 else 'a') as f:
        print(time.strftime('%H:%M:%S'),event,file=f)

def install(script,v,enabled):
    record('start '+v)
    write(RAM/'install.sh',script)
    try:run('env','KOLYNUpdater=1','sh',RAM/'install.sh',timeout=300)
    finally:(RAM/'install.sh').unlink(missing_ok=True)
    for _ in range(45):
        try:
            state=json.loads(run('ubus','call','beryl','state',timeout=7))
            if (state['update']['version']==v and state['enabled']==enabled
                and (not enabled or state.get('ready',state.get('message','').startswith('Работает · ')))):
                return
        except Exception: pass
        time.sleep(1)
    raise RuntimeError()

def main(action):
    if action=='daily':
        import beryl_plus
        with beryl_plus.guard('work.lock'):
            main('check')
            if available(read(RAM/'release')['version']):main('install')
        return
    if action=='check':
        # The updater lock excludes any active install. Remove legacy scratch copies.
        for name in ('check.sh','install.sh'):(RAM/name).unlink(missing_ok=True)
        raw=run('curl','-q','-fsS','--max-time','35','--max-filesize','2000000',feed(),timeout=40)
        data=json.loads(raw)
        verify(data)
        write(RAM/'release',raw)
        if available(data['version']):
            from beryl_devices import write as save30
            save30(CONF/'tg-version',data['version'])
        if available(data['version']):
            note(('Доступен переход на Light' if channel()=='light' else 'Доступен возврат к полной версии') if LIGHT!=(channel()=='light') else 'Обновление доступно')
        else:note('Установлена актуальная версия')
        return
    target=read(RAM/'release' if action=='install' else ROOT/'previous')
    script=verify(target) if action=='install' else local(target)
    if action=='install' and not available(target['version']): raise ValueError()
    from beryl_storage import platform
    if not platform()['compatible']:
        note('Несовместимая плата или прошивка. Установка остановлена.')
        return
    write(RAM/'check.sh',script)
    try:run('sh',RAM/'check.sh','--check',timeout=40)
    except sp.CalledProcessError as e:
        if platform()['board']!='cudy,tr3000-v1':raise
        err=(e.stderr or b'').decode(errors='replace')
        if '/overlay' in err:note('Недостаточно места во флеш Cudy. Проверьте раздел «Хранилище».')
        elif 'ОЗУ' in err:note('Недостаточно свободной ОЗУ для обновления Cudy.')
        else:note('Проверка Cudy не пройдена. Запустите установщик с --check через SSH.')
        return
    finally:(RAM/'check.sh').unlink(missing_ok=True)
    current=read(ROOT/'current')
    old=local(current)
    if current['version']!=VERSION: raise ValueError()
    backup=ROOT/'backup'
    stage=ROOT/'staging'
    shutil.rmtree(stage,ignore_errors=True)
    shutil.copytree(CONF,stage)
    enabled=read(stage/'settings').get('enabled',False)
    shutil.rmtree(backup,ignore_errors=True)
    stage.rename(backup)
    note('Установка '+target['version']+'…')
    try:
        install(script,target['version'],enabled)
    except Exception as exc:
        record('rollback '+type(exc).__name__+' '+str(getattr(exc,'returncode','')))
        note('Восстановление прежней версии…')
        try:
            for src in backup.iterdir():
                if src.is_file(): write(CONF/src.name,src.read_bytes())
            install(old,VERSION,enabled)
            write(ROOT/'current',json.dumps(current).encode())
            note('Установка не удалась. Прежняя версия восстановлена.')
        except Exception: note('Ошибка восстановления. Проверьте службу через SSH.')
        return
    if version(target['version'])<version('2.5.1-r1'):
        # Earlier updaters only read plain JSON.
        write(ROOT/'legacy',json.dumps(current).encode())
        (ROOT/'legacy').replace(ROOT/'previous')
    else:write(ROOT/'previous',json.dumps(current).encode())

    if action=='rollback':
        from beryl_devices import write as save_channel
        save_channel(CONF/'channel','light' if b'\nLIGHT=True\n' in script else 'stable')
        (RAM/'release').unlink(missing_ok=True)
    record('success '+target['version'])
    note('Установлена '+target['version']+'. Обновите страницу LuCI.')

if __name__=='__main__':
    try: main(sys.argv[1])
    except Exception: note('Ошибка проверки GitHub, подписи или резервной копии. Установка отменена.')
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_via.py" <<'BERYL_FILE'
"""Optional per-router two-hop route. Never accept dialer settings from a feed."""
import json
from pathlib import Path
import beryl_catalog as catalog

RULE=Path('/etc/beryl/via.json')
TAG='beryl-relay'

def cache_context(profile):
    # A cached tunnel must not silently reuse an old relay or its credentials.
    if not RULE.is_file():return []
    rule=json.loads(RULE.read_text())
    if profile!=rule['profile']:return []
    return [rule,catalog.config()['profiles'].get(rule['via_profile'])]

def route(proxy,profile,label):
    if not RULE.is_file():return [proxy]
    rule=json.loads(RULE.read_text())
    if profile!=rule['profile']:return [proxy]
    extra=rule.get('extra_servers',[])
    if not isinstance(extra,list) or not all(isinstance(s,str) and s.strip() for s in extra):
        raise ValueError('invalid extra_servers')
    if label!=rule['server'] and label not in extra:return [proxy]
    cfg=catalog.config()
    via=rule['via_profile']
    if via==profile:raise ValueError('recursive relay')
    url=cfg['profiles'][via]
    entries=catalog.read(url).get('entries')
    if not entries:
        entries=catalog.b.subscription(url)
        catalog.remember(url,entries)
    idx=catalog.b.options([e['name'] for e in entries])[rule['via_server']]
    relay=entries[idx]['proxy']
    if not relay or relay.get('protocol')!='vless':raise ValueError('relay unavailable')
    stream=dict(proxy['streamSettings'],sockopt={'dialerProxy':TAG})
    return [dict(proxy,streamSettings=stream),dict(relay,tag=TAG)]

def attach(cfg,profile,label):
    out=cfg['outbounds']
    if out[0].get('streamSettings',{}).get('sockopt',{}).get('dialerProxy')==TAG:
        if not any(o.get('tag')==TAG for o in out):raise ValueError('missing relay')
        return cfg
    target,*relay=route(out[0],profile,label)
    cfg['outbounds']=[target]+[o for o in out[1:] if o.get('tag')!=TAG]+relay
    return cfg
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/kolynchek-release.pub" <<'BERYL_FILE'
-----BEGIN PUBLIC KEY-----
MCowBQYDK2VwAyEAR7JIO3iHPsO/SGTdhTDbIJWL5wUf9e7/HV0UPOuwurg=
-----END PUBLIC KEY-----
BERYL_FILE
mkdir -p "$W/luci/usr/libexec"
cat > "$W/luci/usr/libexec/beryl-bank.pem" <<'BERYL_FILE'
-----BEGIN CERTIFICATE-----
MIIFwjCCA6qgAwIBAgICEAAwDQYJKoZIhvcNAQELBQAwcDELMAkGA1UEBhMCUlUx
PzA9BgNVBAoMNlRoZSBNaW5pc3RyeSBvZiBEaWdpdGFsIERldmVsb3BtZW50IGFu
ZCBDb21tdW5pY2F0aW9uczEgMB4GA1UEAwwXUnVzc2lhbiBUcnVzdGVkIFJvb3Qg
Q0EwHhcNMjIwMzAxMjEwNDE1WhcNMzIwMjI3MjEwNDE1WjBwMQswCQYDVQQGEwJS
VTE/MD0GA1UECgw2VGhlIE1pbmlzdHJ5IG9mIERpZ2l0YWwgRGV2ZWxvcG1lbnQg
YW5kIENvbW11bmljYXRpb25zMSAwHgYDVQQDDBdSdXNzaWFuIFRydXN0ZWQgUm9v
dCBDQTCCAiIwDQYJKoZIhvcNAQEBBQADggIPADCCAgoCggIBAMfFOZ8pUAL3+r2n
qqE0Zp52selXsKGFYoG0GM5bwz1bSFtCt+AZQMhkWQheI3poZAToYJu69pHLKS6Q
XBiwBC1cvzYmUYKMYZC7jE5YhEU2bSL0mX7NaMxMDmH2/NwuOVRj8OImVa5s1F4U
zn4Kv3PFlDBjjSjXKVY9kmjUBsXQrIHeaqmUIsPIlNWUnimXS0I0abExqkbdrXbX
YwCOXhOO2pDUx3ckmJlCMUGacUTnylyQW2VsJIyIGA8V0xzdaeUXg0VZ6ZmNUr5Y
Ber/EAOLPb8NYpsAhJe2mXjMB/J9HNsoFMBFJ0lLOT/+dQvjbdRZoOT8eqJpWnVD
U+QL/qEZnz57N88OWM3rabJkRNdU/Z7x5SFIM9FrqtN8xewsiBWBI0K6XFuOBOTD
4V08o4TzJ8+Ccq5XlCUW2L48pZNCYuBDfBh7FxkB7qDgGDiaftEkZZfApRg2E+M9
G8wkNKTPLDc4wH0FDTijhgxR3Y4PiS1HL2Zhw7bD3CbslmEGgfnnZojNkJtcLeBH
BLa52/dSwNU4WWLubaYSiAmA9IUMX1/RpfpxOxd4Ykmhz97oFbUaDJFipIggx5sX
ePAlkTdWnv+RWBxlJwMQ25oEHmRguNYf4Zr/Rxr9cS93Y+mdXIZaBEE0KS2iLRqa
OiWBki9IMQU4phqPOBAaG7A+eP8PAgMBAAGjZjBkMB0GA1UdDgQWBBTh0YHlzlpf
BKrS6badZrHF+qwshzAfBgNVHSMEGDAWgBTh0YHlzlpfBKrS6badZrHF+qwshzAS
BgNVHRMBAf8ECDAGAQH/AgEEMA4GA1UdDwEB/wQEAwIBhjANBgkqhkiG9w0BAQsF
AAOCAgEAALIY1wkilt/urfEVM5vKzr6utOeDWCUczmWX/RX4ljpRdgF+5fAIS4vH
tmXkqpSCOVeWUrJV9QvZn6L227ZwuE15cWi8DCDal3Ue90WgAJJZMfTshN4OI8cq
W9E4EG9wglbEtMnObHlms8F3CHmrw3k6KmUkWGoa+/ENmcVl68u/cMRl1JbW2bM+
/3A+SAg2c6iPDlehczKx2oa95QW0SkPPWGuNA/CE8CpyANIhu9XFrj3RQ3EqeRcS
AQQod1RNuHpfETLU/A2gMmvn/w/sx7TB3W5BPs6rprOA37tutPq9u6FTZOcG1Oqj
C/B7yTqgI7rbyvox7DEXoX7rIiEqyNNUguTk/u3SZ4VXE2kmxdmSh3TQvybfbnXV
4JbCZVaqiZraqc7oZMnRoWrXRG3ztbnbes/9qhRGI7PqXqeKJBztxRTEVj8ONs1d
WN5szTwaPIvhkhO3CO5ErU2rVdUr89wKpNXbBODFKRtgxUT70YpmJ46VVaqdAhOZ
D9EUUn4YaeLaS8AjSF/h7UkjOibNc4qVDiPP+rkehFWM66PVnP1Msh93tc+taIfC
EYVMxjh8zNbFuoc7fzvvrFILLe7ifvEIUqSVIC/AzplM/Jxw7buXFeGP1qVCBEHq
391d/9RAfaZ12zkwFsl+IKwE/OZxW8AHa9i1p4GO0YSNuczzEm4=
-----END CERTIFICATE-----
BERYL_FILE
mkdir -p "$W/luci/usr/libexec"
cat > "$W/luci/usr/libexec/beryl_diag.py" <<'BERYL_FILE'
import fcntl
import json
import re
import subprocess as sp
import sys
import time
from pathlib import Path
import beryl as b
import beryl_dns as doh

def lock():
    f=(b.D/'diag.lock').open('a')
    try:
        fcntl.flock(f,fcntl.LOCK_EX|fcntl.LOCK_NB)
        return f
    except BlockingIOError:
        f.close()

def start(mode="quick",host="",run=""):
    if run and (mode!="network" or not re.fullmatch("[0-9a-f]{32}",run)):raise ValueError()
    run=run or str(time.time_ns())
    guard=lock()
    if not guard: return False
    with guard:
        b.save('diag',{'running':True,'mode':mode,'rows':{},'run':run})
        sp.Popen([sys.executable,'-B',__file__,mode,host,run],pass_fds=(guard.fileno(),),
                 start_new_session=True,stdin=sp.DEVNULL,stdout=sp.DEVNULL,stderr=sp.DEVNULL)

    return True

def browser_result(run,name,confirmed):
    if not run or name not in ('Видео YouTube','Wildberries','Авито'):return False
    guard=lock()
    if not guard:return False
    with guard:
        data=b.read('diag')
        history=b.read('diag-history')
        if (data.get('running') or data.get('error') or data.get('mode')!='full'
            or data.get('run',data.get('time'))!=run or not history or history[0]!=data
            or not b.setting('enabled') or data['server']!=b.setting('server')
            or data['rows'].get(name,[None])[0]!='partial'):return False
        # Keep the original automated evidence intact, including HTTP restrictions.
        manual=data.setdefault('manual',{})
        if confirmed:manual[name]=time.strftime('%d.%m %H:%M:%S')
        else:manual.pop(name,None)
        b.save('diag-history',[data]+history[1:])
        b.save('diag',data)
        return True

def state():
    try: data=b.read('diag')
    except (OSError,ValueError): return {}
    if data.get('running'):
        guard=lock()
        if guard:
            guard.close()
            data.update(running=False,error='Проверка прервана. Запустите ещё раз.')
    try: data["history"]=b.read("diag-history")
    except Exception: pass
    return data

def command(*args):
    return sp.run(args,capture_output=True,timeout=9,check=True,text=True).stdout

def bank_ca(host):
    if host not in ('www.sberbank.ru','www.tbank.ru'):return []
    return ['--cacert',str(Path(__file__).with_name('beryl-bank.pem'))]

def https(url,tunnel=False):
    host=urlsplit(url).hostname
    yt=tunnel and host in ('www.youtube.com','redirector.googlevideo.com')
    route=(youtube_proxy if yt else proxy) if tunnel else ['--noproxy','*']
    raw=command('curl','-q','-4sS','--max-time','7',*route,*bank_ca(host),'-o','/dev/null',
                '-w','%{http_code} %{time_starttransfer} %{time_namelookup} %{time_appconnect}',url)
    code,first,dns_time,tls=raw.split()
    msg=f'HTTP {code} · {round(float(first)*1000)} мс'
    if yt:
        msg+=f' · DNS Beryl {round(float(dns_time)*1000)} мс · до конца TLS {round(float(tls)*1000)} мс'
    return int(code),msg

def internet(tunnel):
    for url in ('https://www.google.com/generate_204','https://www.cloudflare.com/cdn-cgi/trace'):
        try:
            code,msg=https(url,tunnel)
            if code in (200,204): return True,msg
        except sp.SubprocessError: pass
    return False,'Обе проверки HTTPS не прошли'

def dns():
    out=sp.run(['nslookup','-type=A','www.youtube.com','127.0.0.1'],stdout=sp.PIPE,stderr=sp.STDOUT,text=True,timeout=9).stdout
    if 'NXDOMAIN' in out: return False,'www.youtube.com · NXDOMAIN (имя не найдено)'
    ips=re.findall(r'Address(?: \d+)?:\s*([0-9.]+)',out.partition('Name:')[2])
    return (True,ips[0]) if ips else (False,'Нет IPv4 для www.youtube.com')

def xray():
    if not command('pidof','xray').strip(): return False,'Процесс не найден'
    if b.legacy_api():return b.legacy_health(),'Xray · StatsService'
    rules=json.loads(command('xray','api','lsrules','-s',b.API,'-t','5'))['rules']
    return bool(rules),'API отвечает' if rules else 'Нет правил'

def route_probe(domain='',address=b'',inbound='other'):
    """Unary Xray TestRoute on loopback. Only request the outbound field."""
    import socket
    def short(value):
        if len(value)>127:raise ValueError()
        return bytes([len(value)])+value
    def frame(kind,flags,stream,data):
        return len(data).to_bytes(3,'big')+bytes([kind,flags])+stream.to_bytes(4,'big')+data
    # Literal HPACK headers for POST, http, :path, :authority, content-type and te.
    path=b'/xray.app.router.command.RoutingService/TestRoute'
    headers=(b'\x83\x86\x04'+short(path)+b'\x01'+short(b.API.encode())+
             b'\x0f\x10'+short(b'application/grpc')+b'\x00\x02te\x08trailers')
    # RoutingContext: inbound, TCP, optional IP, port 443, optional domain.
    ctx=b'\x0a'+short(inbound.encode())+b'\x10\x02'
    if address:ctx+=b'\x22'+short(address)
    ctx+=b'\x30\xbb\x03'
    if domain:ctx+=b'\x3a'+short(domain.encode())
    msg=b'\x0a'+short(ctx)+b'\x12\x08outbound'
    with socket.create_connection(('127.0.0.1',10085),timeout=2) as sock:
        sock.sendall(b'PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n'+frame(4,0,0,b'')+
                     frame(1,4,1,headers)+frame(0,1,1,b'\0'+len(msg).to_bytes(4,'big')+msg))
        data=b''
        with sock.makefile('rb') as src:
            for _ in range(24):
                h=src.read(9)
                if len(h)!=9 or int.from_bytes(h[:3],'big')>16384:raise ValueError()
                payload=src.read(int.from_bytes(h[:3],'big'))
                if h[3]==4 and not h[4]:sock.sendall(frame(4,1,0,b''))
                if h[3] in (3,7):raise ValueError()
                if int.from_bytes(h[5:],'big')!=1:continue
                if h[3]==0:data+=payload
                if h[4]&1:break
            else:raise ValueError()
    # One uncompressed RoutingContext containing only field 12, outboundTag.
    if len(data)<8 or data[:1]!=b'\0' or int.from_bytes(data[1:5],'big')!=len(data)-5 or data[5:6]!=b'\x62' or data[6]!=len(data)-7:
        raise ValueError('TestRoute')
    return data[7:].decode()

def test_live_routes(rows):
    default=next((r['outboundTag'] for r in reversed(rows) if r.get('network')=='tcp,udp' and not r.get('inboundTag') and not r.get('domain') and not r.get('ip')),None)
    health_tag=next((r['outboundTag'] for r in rows if r.get('inboundTag')==['health']),None)
    direct=next((r['ip'][0] for r in rows if r.get('ip') and r['outboundTag']=='direct' and not r.get('inboundTag')),None)
    if not default or default in ('block','direct') or not health_tag or not direct:
        return False,'Не найдены обязательные маршруты Xray'
    try:
        addr=ipaddress.ip_network(direct,strict=False).network_address.packed
        for label,expected,params in [
            ('VPN',default,dict(domain='vpn-test.invalid')),
            ('DNS-имя','direct',dict(domain='www.ozon.ru')),
            ('IP','direct',dict(address=addr)),
            ('служебный',health_tag,dict(domain='vpn-test.invalid',inbound='health'))]:
            if route_probe(**params)!=expected:return False,'Маршрут Xray не совпадает · '+label
    except (ValueError,OSError):return False,'Нет корректного ответа Xray TestRoute'
    return True,'Xray TestRoute · 4 маршрута, TPROXY и таблица 12345'

def routing():
    rules=b.read('active.json')['routing']
    legacy=b.legacy_api()
    if not legacy:
        live=json.loads(command('xray','api','lsrules','-s',b.API,'-t','5'))['rules']
        if [(r['ruleTag'],r['outboundTag']) for r in rules['rules']]!=[(r['ruleTag'],r['tag']) for r in live]:
            return False,'Правила Xray расходятся с конфигурацией'
    table=command('nft','list','table','inet','beryl_vpn')
    if 'tproxy' not in table or '12345' not in table: return False,'Нет перехвата TPROXY'
    if 'lookup 12345' not in command('ip','-4','rule','show') or 'dev lo' not in command('ip','-4','route','show','table','12345'):
        return False,'Проверьте таблицу 12345'
    if legacy:
        if not rules['rules'] or not b.legacy_health():return False,'Нет правил или ответа Xray'
        return test_live_routes(rules['rules'])
    return True,'Xray, TPROXY и таблица 12345'

def youtube():
    code,msg=https('https://www.youtube.com/',True)
    return code==200,msg

def ozon():
    domains=[d for r in b.read('active.json')['routing']['rules'] if r['outboundTag']=='direct' for d in r.get('domain',[])]
    if not {'domain:ozon.ru','domain:ozone.ru'}.issubset(domains): return False,'Проверьте прямые правила Ozon'
    code,msg=https('https://www.ozon.ru/')
    return 200<=code<400,msg

import ipaddress, shutil
from urllib.parse import urlsplit
import beryl_health as health

def hostname(value):
    v=value.strip().lower()
    if not v or len(v)>512 or any(c in v for c in '@?#\\') or any(c.isspace() for c in v): raise ValueError()
    u=urlsplit(v if '://' in v else 'https://'+v)
    if u.scheme not in ('http','https') or ':' in u.netloc: raise ValueError()
    h=u.hostname.rstrip('.').encode('idna').decode()
    if len(h)>253 or not re.fullmatch(r'(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{1,62}',h): raise ValueError()
    return h

def ping():
    out=command('ping','-c','5','-W','2','9.9.9.9')
    loss=int(re.search(r'(\d+)% packet loss',out)[1])
    lo,avg,hi=map(float,re.search(r'= ([\d.]+)/([\d.]+)/([\d.]+)',out).groups())
    return loss==0 and hi-lo<100,f'{avg:.0f} мс · потери {loss}% · разброс {hi-lo:.0f} мс'

def speed(up):
    n=524288 if up else 2000000
    args=['--data-binary','@-','https://speed.cloudflare.com/__up'] if up else ['https://speed.cloudflare.com/__down?bytes='+str(n)]
    key='upload' if up else 'download'
    raw=sp.run(['curl','-q','-4fsS','--noproxy','*','-m','12','-o','/dev/null','-w','%{size_'+key+'} %{speed_'+key+'}',*args],input=bytes(n) if up else b'',capture_output=True,timeout=14,check=True)
    total,rate=map(float,raw.stdout.split())
    return total==n,f'{rate*8/1e6:.2f} Мбит/с · {int(total/1000)} КБ'

# Use Beryl DNS for YouTube, keeping the forced VPN listener and TLS hostname.
youtube_proxy=['-4','-x','socks5://127.0.0.1:10809','--noproxy','']
proxy=['-x','socks5h://127.0.0.1:10809','--noproxy','']
def exits():
    def trace(args):
        raw=command('curl','-q','-4fsS','-m','7',*args,'https://www.cloudflare.com/cdn-cgi/trace')
        d=dict(i.split('=',1) for i in raw.splitlines() if '=' in i)
        return str(ipaddress.IPv4Address(d['ip'])),d['loc']
    a=trace(['--noproxy','*'])
    c=trace(proxy)
    return a[0]!=c[0],' · '.join(a)+' → '+' · '.join(c)

def network_asset(url,route):
    raw=sp.run(['curl','-q','-4sS','--max-time','7','--max-filesize','524288',*route,
                '-w','%{http_code}',url],capture_output=True,timeout=9,check=True).stdout
    return int(raw[-3:]),raw[:-3]

def youtube_stream(network=False):
    page=command('curl','-q','-fsS','-m','8',*youtube_proxy,'--max-filesize','5000000','https://www.youtube.com/watch?v=M7lc1UVf-VE')
    marker=re.search(r'ytInitialPlayerResponse\s*=\s*',page)
    if not marker:return None,'Нет данных плеера YouTube'
    player=json.JSONDecoder().raw_decode(page,marker.end())[0]
    status=player.get('playabilityStatus',{}).get('status')
    if network and status in ('OK','LOGIN_REQUIRED'):
        vid=player.get('videoDetails',{}).get('videoId')
        if not vid and status=='LOGIN_REQUIRED' and '"videoId":"M7lc1UVf-VE"' in page:
            vid='M7lc1UVf-VE'
        if vid!='M7lc1UVf-VE':
            return False,'Плеер не подтвердил тестовый ролик'
        code,img=network_asset('https://i.ytimg.com/vi/M7lc1UVf-VE/hqdefault.jpg',youtube_proxy)
        if code!=200 or len(img)<1024 or not img.startswith(b'\xff\xd8\xff') or not img.endswith(b'\xff\xd9'):
            return False,f'Обложка YouTube не подтверждена · HTTP {code}'
        if status=='LOGIN_REQUIRED':
            # Only probe the fixed connectivity path advertised by the page.
            hosts=re.findall(r"ytimg[.]preload[(]'https://(rr[0-9]+---sn-[a-z0-9-]{1,48}[.]googlevideo[.]com)/generate_204'[)]",page.replace(chr(92)+'/', '/'))
            if not hosts:return None,'YouTube требует вход · нет адреса проверки CDN'
            for host in list(dict.fromkeys(hosts))[:2]:
                try:
                    code=command('curl','-q','-sS','-m','4',*youtube_proxy,'--max-filesize','16384','-o','/dev/null','-w','%{http_code}','https://'+host+'/generate_204')
                except sp.SubprocessError:continue
                if code=='204':
                    return True,'VPN · обложка JPEG · видеосервер HTTP 204 · для воспроизведения нужен вход'
            return False,'Видеосервер YouTube не подтвердил HTTP 204'
    if status=='LOGIN_REQUIRED':return None,'YouTube требует вход для воспроизведения'
    if status!='OK':
        return None,'YouTube не разрешил воспроизведение тестового ролика'
    streams=player.get('streamingData',{})
    videos=[f for f in streams.get('formats',[])+streams.get('adaptiveFormats',[]) if f.get('mimeType','').startswith('video/')]
    if not videos:return None,'Плеер не сообщил видеоформаты'
    for f in videos:
        url=f.get('url','')
        if not re.fullmatch(r'https://[a-z0-9.-]+\.googlevideo\.com/videoplayback\?[!-~]{1,8192}',url):continue
        result=command('curl','-q','-sS','-m','8',*youtube_proxy,'--max-filesize','131072','-r','0-65535','-o','/dev/null','-w','%{http_code} %{content_type} %{size_download}',url)
        return result.startswith('206 video/') and result.endswith(' 65536'),result
    abr=streams.get('serverAbrStreamingUrl','')
    match=re.fullmatch(r'https://([a-z0-9.-]+\.googlevideo\.com)/videoplayback\?[!-~]{1,8192}',abr)
    if not match:return None,'Плеер не сообщил адрес видеосервера'
    code=command('curl','-q','-sS','-m','7',*youtube_proxy,'-o','/dev/null','-w','%{http_code}','https://'+match[1]+'/generate_204')
    if code!='204':return False,'Видеосервер YouTube · HTTP '+code
    if network:return True,f'VPN · плеер OK · {len(videos)} видеоформатов · обложка JPEG · видеосервер HTTP 204'
    return 'partial',f'Плеер: {len(videos)} видеоформатов · SABR · видеосервер HTTP 204 · нет прямой ссылки для проверки видео'

def resolver():
    answers=doh.txt('on.quad9.net')
    if 'yes.quad9.net' not in answers:return None,'Quad9 не подтвердил обработку запроса'
    if 'doh' not in doh.txt('proto.on.quad9.net'):return False,'Quad9 не подтвердил шифрование DNS'
    out=command('nslookup','-type=A','whoami.akamai.net','127.0.0.1')
    match=re.search(r'Address(?: \d+)?:\s*([0-9.]+)',out.partition('Name:')[2])
    if not match:return None,'Quad9 DoH · не получен адрес резолвера'
    ip=str(ipaddress.IPv4Address(match[1]))
    try:wan=b.read('ip-wan')['ip']
    except (OSError,ValueError,KeyError):return None,'Quad9 DoH · нет адреса WAN для сравнения'
    if ip==wan:return False,'DNS раскрывает внешний IP роутера'
    return True,'Quad9 подтвердил DNS over HTTPS · резолвер '+ip

def video():
    raw=command('curl','-q','-fsS','-m','8',*proxy,'--max-filesize','131072','-r','0-65535','-o','/dev/null','-w','%{http_code} %{content_type} %{size_download}','https://interactive-examples.mdn.mozilla.net/media/cc0-videos/flower.mp4')
    return raw.startswith('206 video/') and raw.endswith(' 65536'),raw

def endpoint():
    o=b.read('active.json')['outbounds'][0]['settings']
    e=(o.get('vnext') or o.get('servers') or [o])[0]
    import socket
    start=time.monotonic()
    with socket.create_connection((e['address'],int(e['port'])),timeout=5):
        return True,'TCP · %d мс'%((time.monotonic()-start)*1000)

def reserve():
    if not json.loads(Path('/etc/beryl/settings').read_text()).get('auto',True): return None,'Авторезерв выключен'
    entries=health.load()
    current=b.resolve([e['name'] for e in entries],b.setting('server'))
    choices=[x for x in health.reserve_pool(entries,current,[]) if x[2]][:4]
    for i,(owner,name,proxy) in enumerate(choices,1):
        try:
            if health.candidate(proxy,name,owner):
                return True,'Запасной туннель прошёл два HTTPS-запроса · кандидат №'+str(i)
        except Exception:continue
    return False,'Не найден доступный резерв · проверено '+str(len(choices))


def dnsroute():
    if not doh.CONF.exists():return False,'Защищённый DNS не запущен'
    current=doh.CONF.read_text()
    if current==doh.config(doh.DIRECT):return None,'Резервный DNS · Quad9 HTTPS напрямую'
    if current!=doh.config(doh.VPN):return False,'Конфигурация DNS не совпадает'
    if 'doh' not in doh.txt('proto.on.quad9.net',doh.VPN):return False,'Нет ответа Quad9 через VPN'
    if 'doh' not in doh.txt('proto.on.quad9.net'):return None,'DNS роутера не подтвердил DoH'
    listener=command('netstat','-lnpt')
    owner=re.search(r'127\.0\.0\.1:15354\s+.*?LISTEN\s+(\d+)/dnscrypt',listener)
    if not owner:return None,'Не подтверждён локальный DNS-прокси'
    link=r'127\.0\.0\.1:10809\s+ESTABLISHED\s+'+owner[1]+'/dnscrypt'
    if not re.search(link,command('netstat','-ntp')):return None,'Не подтверждено соединение DNS с Xray'
    return True,'Quad9 DoH через Xray · имя сервера VPN через прямой DoH'

def ipv6():
    t=command('nft','list','table','inet','beryl_vpn')
    iface=re.search(r'iifname != "([^"]+)" return',t)[1]
    ok=f'iifname "{iface}" meta nfproto ipv6 drop' in t and 'hook forward' in t
    return ok,iface+(' · пересылка IPv6 запрещена' if ok else ' · нет блокировки IPv6')

def dnsrules():
    items=sp.run(['uci','-q','get','dhcp.@dnsmasq[0].server'],capture_output=True,text=True,timeout=4).stdout.split()
    dup=len(items)-len(set(items))
    extra=[v for v in items if not v.startswith('/') or '/youtube.com/' in v]
    if extra:return None,f'Дополнительные правила DNS: {len(extra)} · повторов: {dup}'
    if not doh.CONF.exists():return False,'Нет правил DoH'
    lines=doh.CONF.read_text().splitlines()
    dup+=len(lines)-len(set(lines))
    return not dup and 'no-resolv' in lines,f'Повторов DNS: {dup} · YouTube через общий DNS'

def cpu():
    def read():
        a=list(map(int,Path('/proc/stat').read_text().splitlines()[0].split()[1:9]))
        return sum(a),sum(a[3:5])
    x,y=read()
    time.sleep(1)
    a,c=read()
    usage=100*(1-(c-y)/max(1,a-x))
    return usage<95,f'{usage:.0f}% за 1 с'

def temp():
    v=max(int(p.read_text()) for p in Path('/sys/class/thermal').glob('thermal_zone*/temp'))/1000
    return v<90,f'{v:.1f} °C'

def ram():
    m=dict(re.findall(r'(\w+):\s+(\d+)',Path('/proc/meminfo').read_text()))
    a,t=[int(m[k])//1024 for k in ('MemAvailable','MemTotal')]
    return a>32,f'доступно {a} из {t} МиБ'

def disk():
    d=shutil.disk_usage('/overlay')
    return d.free>8*2**20,f'свободно {d.free//2**20} из {d.total//2**20} МиБ'

def clients():
    macs=set()
    for part in command('iw','dev').split('Interface ')[1:]:
        if re.search(r'type AP\s',part):
            macs.update(re.findall(r'Station ([a-f0-9:]+)',command('iw','dev',part.split()[0],'station','dump')))
    wired=set()
    for line in command('ip','neigh','show','dev','br-lan').splitlines():
        if 'REACHABLE' in line and 'lladdr' in line: wired.add(line.split('lladdr ')[1].split()[0])
    return True,f'Wi-Fi: {len(macs)} · всего видно в LAN: {len(macs|wired)}'

def age():
    try: elapsed=time.time()-b.read('lists-ok')
    except OSError: return None,'Дождитесь фонового обновления'
    limit=int(b.setting('interval') or 24)
    return (None if not limit else 0<=elapsed<=limit*3600+600),f'успешная загрузка {int(elapsed/60)} мин назад'

def uptime():
    m=int(float(Path('/proc/uptime').read_text().split()[0])/60)
    return True,f'{m//1440} д {m//60%24} ч {m%60} мин'

def custom(h):
    out=command('nslookup','-type=A',h,'127.0.0.1')
    ips=[ipaddress.IPv4Address(x) for x in re.findall(r'Address(?: \d+)?:\s*([0-9.]+)',out.partition('Name:')[2])]
    if not ips or any(not x.is_global or x.is_multicast for x in ips): return False,'Нужен публичный IPv4'
    ip=ips[0]
    if str(ip) in command('ip','-4','addr','show') or 'local ' in command('ip','route','get',str(ip)): return False,'Локальный адрес'
    direct=False
    for r in b.read('active.json')['routing']['rules']:
        if r['outboundTag']!='direct': continue
        if any(s=='full:'+h or s.startswith('domain:') and (h==s[7:] or h.endswith('.'+s[7:])) for s in r.get('domain',[])):
            direct=True
            break
        for cidr in r.get('ip',[]):
            addr,_,mask=cidr.partition('/')
            if addr.split('.')[0]==str(ip).split('.')[0] and ip in ipaddress.ip_network(cidr,strict=False):
                direct=True
                break
        if direct: break
    route=['--noproxy','*'] if direct else ['-x','socks5://127.0.0.1:10809','--noproxy','']
    msg=('Напрямую' if direct else 'VPN')+' · '+str(ip)
    try:
        code=command('curl','-q','-4sS','-m','7',*route,*bank_ca(h),'--resolve',f'{h}:443:{ip}','-o','/dev/null','-w','%{http_code}','https://'+h+'/')
        return verdict(int(code)),msg+' · HTTP '+code
    except sp.SubprocessError: return False,msg+' · нет ответа HTTPS'

def verdict(code):
    return True if 200<=code<400 else None if code in (401,403,405,429,451,498) else False

app_packages={'www.wildberries.ru':'com.wildberries.ru','www.avito.ru':'com.avito.android'}

def marketplace(host,network=False):
    rules=b.read('active.json')['routing']['rules']
    domain='domain:'+host.removeprefix('www.')
    if not any(r.get('outboundTag')=='direct' and domain in r.get('domain',[]) for r in rules):
        return False,'Не найдено прямое правило для сайта'
    if network:
        code,raw=network_asset('https://'+host+'/.well-known/assetlinks.json',['--noproxy','*'])
        if code!=200:return False,f'Прямой запрос · assetlinks.json · HTTP {code}'
        try:links=json.loads(raw)
        except ValueError:links=[]
        if isinstance(links,list):
            for entry in links:
                if not isinstance(entry,dict):continue
                target=entry.get('target')
                if not isinstance(target,dict):continue
                fingerprints=target.get('sha256_cert_fingerprints')
                if (target.get('namespace')=='android_app' and target.get('package_name')==app_packages[host]
                    and isinstance(fingerprints,list) and any(isinstance(v,str) and re.fullmatch(r'(?:[a-fA-F0-9]{2}:){31}[a-fA-F0-9]{2}',v) for v in fingerprints)):
                    return True,'Напрямую · HTTP 200 · assetlinks.json · '+app_packages[host]
        return False,'Не подтверждена привязка приложения · assetlinks.json'
    # Read a bounded response. A redirect or a challenge with HTTP 200 is insufficient.
    raw=sp.run(['curl','-q','-4sS','--noproxy','*','--max-time','7','--max-filesize','4194304',
                '-w','\n%{http_code} %{content_type}','https://'+host+'/'],capture_output=True,timeout=9,check=True).stdout
    body,_,meta=raw.rpartition(b'\n')
    status,_,mime=meta.partition(b' ')
    code=int(status)
    msg=f'Прямой запрос · главная HTTP {code}'
    if code in (403,429,439,498):
        reason='ограничение частоты запросов' if code==429 else 'сайт ограничил запрос роутера'
        return 'partial',msg+' · '+reason
    if 200<=code<400:
        title=re.search(rb'<title\b[^>]*>(.*?)</title>',body,re.I|re.S)
        brand='авито' if host=='www.avito.ru' else 'wildberries'
        heading=title[1].decode('utf-8','replace').lower() if title else ''
        if (code==200 and mime.lower().split(b';')[0]==b'text/html'
            and brand in heading and not re.search('captcha|challenge|доступ ограничен|проверка браузера',heading)
            and re.search(rb'<body\b',body,re.I)):
            return True,msg+' · HTML и заголовок подтверждены'
        return 'partial',msg+' · содержимое главной не подтверждено'
    return verdict(code),msg

def service(host,tunnel):
    if not tunnel and host in ('www.wildberries.ru','www.avito.ru'):return marketplace(host)
    try:
        code,msg=https('https://'+host+('/report_mapping' if host=='redirector.googlevideo.com' else '/'),tunnel)
    except sp.CalledProcessError as e:
        # Some OpenWrt mbedTLS builds cannot parse the bank certificate.
        # Retry only direct bank probes, using the same CA and hostname checks.
        if tunnel or e.returncode!=35 or not bank_ca(host):raise
        import ssl,http.client
        started=time.monotonic()
        try:
            ctx=ssl.create_default_context(cafile=bank_ca(host)[1])
            conn=http.client.HTTPSConnection(host,timeout=6,context=ctx)
            try:
                conn.request('GET','/')
                code=conn.getresponse().status
            finally:conn.close()
        except ssl.SSLCertVerificationError:return False,'Ошибка сертификата'
        except (OSError,http.client.HTTPException):return False,'Ошибка HTTPS при повторной проверке'
        msg=f'HTTP {code} · {round((time.monotonic()-started)*1000)} мс · OpenSSL'
    return verdict(code),msg

def safe(fn):
    try: return fn()
    except sp.TimeoutExpired: return False,'Истекло время ожидания'
    except sp.CalledProcessError as e:
        return False,{6:'Ошибка DNS',28:'Тайм-аут',60:'Ошибка сертификата'}.get(e.returncode,'Нет ответа · код '+str(e.returncode))
    except Exception: return False,'Проверка недоступна'

def main(mode,host,run=""):
    enabled=Path('/etc/beryl/settings').exists() and b.setting('enabled')
    data=dict(run=run or str(time.time_ns()),mode=mode,running=True,rows={},server=b.setting('server') if enabled else 'VPN выключен')
    jobs=[]
    def add(group,name,fn,requires=False):
        jobs.append((group,name,fn if enabled or not requires else lambda:(None,'VPN выключен')))
    if mode=='site':
        add('Маршрут по правилам','Сайт',lambda:custom(host),True)
    else:
        add('Интернет','Интернет без VPN',lambda:internet(False))
        add('Интернет','DNS YouTube',dns)
        add('VPN','Служба Xray',xray,True)
        add('VPN','Маршрутизация',routing,True)
        add('VPN','HTTPS через VPN',lambda:internet(True),True)
        add('Через VPN','YouTube',youtube,True)
        add('Напрямую','Ozon',ozon,True)
        if mode in ('full','network'):
            add('Интернет','Пинг Quad9',ping)
            for name,fn in [('Сервер VPN',endpoint),('IP и страна',exits),('Выход DNS',dnsroute),('Резолвер DNS',resolver),('Защита IPv6',ipv6),('Авторезерв',reserve)]:
                add('VPN',name,fn,True)
            for name,fn in [('Процессор',cpu),('Температура',temp),('Память',ram),('Хранилище',disk),('Время работы',uptime),('Устройства',clients),('Белые списки',age),('Дубликаты DNS',dnsrules)]:
                add('Роутер',name,fn)
            if mode=='network':
                add('Через VPN','YouTube · плеер и видеосервер',lambda:youtube_stream(True),True)
            else:add('Через VPN','Видео YouTube',youtube_stream,True)
            add('Через VPN','Видео MP4 · MDN',video,True)
            for tunnel,sites in [(True,{'YouTube CDN':'redirector.googlevideo.com','Instagram':'www.instagram.com','Facebook':'www.facebook.com','ChatGPT':'chatgpt.com','Telegram':'telegram.org','WhatsApp':'www.whatsapp.com','Discord':'discord.com','Netflix':'www.netflix.com','Spotify':'open.spotify.com'}),(False,{'Wildberries':'www.wildberries.ru','Яндекс':'ya.ru','VK':'vk.com','Госуслуги':'www.gosuslugi.ru','Сбербанк':'www.sberbank.ru','Т-Банк':'www.tbank.ru','Кинопоиск':'www.kinopoisk.ru','Авито':'www.avito.ru'})]:
                for label,h in sites.items():
                    if mode=='network' and h in app_packages:
                        add('Напрямую',label+' · связь с сайтом',lambda h=h:marketplace(h,True),True)
                        continue
                    add('Через VPN' if tunnel else 'Напрямую',label,lambda h=h,t=tunnel:service(h,t),tunnel)
            add('Интернет','Загрузка',lambda:speed(False))
            add('Интернет','Отдача',lambda:speed(True))
    data['plan']=[[g,n] for g,n,_ in jobs]
    b.save('diag',data)
    def record(n,result):
        data['rows'][n]=result
        b.save('diag',data)
    try:
        import concurrent.futures as cf
        with cf.ThreadPoolExecutor(3) as pool:
            futures={pool.submit(safe,f):n for g,n,f in jobs if n not in ('Загрузка','Отдача')}
            for fut in cf.as_completed(futures): record(futures[fut],fut.result())
        for _,n,f in jobs:
            if n in ('Загрузка','Отдача'): record(n,safe(f))
        if enabled!=(Path('/etc/beryl/settings').exists() and b.setting('enabled')) or (enabled and data['server']!=b.setting('server')):
            data['error']='Сервер изменился. Повторите проверку.'
    finally:
        data.update(running=False,time=time.strftime('%d.%m %H:%M:%S'))
        try: history=b.read('diag-history')
        except Exception: history=[]
        if mode!='site':
            b.save('diag-history',[data]+history[:4])
        b.save('diag',data)

if __name__=='__main__':
    import beryl_plus
    with beryl_plus.guard('work.lock'):main(*sys.argv[1:])
BERYL_FILE
mkdir -p "$W/luci/usr/libexec"
cat > "$W/luci/usr/libexec/beryl_ip.py" <<'BERYL_FILE'
"""Public IPv4 lookups requested by LuCI. Cache in RAM per active tunnel."""
import fcntl,ipaddress,subprocess as sp,sys,time
import beryl as b

def lookup(route):
    opts=['--noproxy','*'] if route=='wan' else ['--noproxy','','--proxy','socks5h://127.0.0.1:10809']
    for url in ('https://api.ipify.org','https://ipv4.icanhazip.com'):
        try:
            r=sp.run(['curl','-q','-4fsS','--max-time','5','--max-filesize','128',*opts,url],
                     capture_output=True,timeout=7,check=True)
            addr=ipaddress.IPv4Address(r.stdout.decode().strip())
            if addr.is_global and not addr.is_multicast: return str(addr)
        except (ValueError,OSError,sp.SubprocessError): pass
    return ''

def cached(route,key):
    name='ip-'+route
    try:
        record=b.read(name)
        if record['key']==key and time.monotonic()<record['until']: return record['ip']
    except (OSError,ValueError,KeyError): pass
    with (b.D/(name+'.lock')).open('a') as lock:
        try: fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError: return None
        sp.Popen([sys.executable,'-B',__file__,route,key],stdin=sp.DEVNULL,stdout=sp.DEVNULL,
                 stderr=sp.DEVNULL,start_new_session=True,pass_fds=(lock.fileno(),))
    return None

def state(data):
    if data.get('error'): return
    try:
        data['wan_ip']=cached('wan','direct')
        if data.get('enabled') and data.get('message','').startswith('Работает · '):
            st=(b.D/'active.json').stat()
            data['vpn_ip']=cached('vpn',str(st.st_ino)+'-'+str(st.st_mtime_ns))
    except OSError: pass

if __name__=='__main__':
    route,key=sys.argv[1:]
    ip=lookup(route)
    b.save('ip-'+route,dict(ip=ip,key=key,until=time.monotonic()+(60 if ip else 10)))
BERYL_FILE
mkdir -p "$W/luci/usr/libexec"
cat > "$W/luci/usr/libexec/beryl_probe.py" <<'BERYL_FILE'
"""One subscription check, independent of the routing service."""
import fcntl, hashlib, json, os, re, socket, subprocess as sp, sys, time
from pathlib import Path
import beryl as b

def key(url):
    return hashlib.sha256(url.encode()).hexdigest()

def lock():
    f=(b.D/'probe.lock').open('a')
    try:
        fcntl.flock(f,fcntl.LOCK_EX|fcntl.LOCK_NB)
        return f
    except BlockingIOError:
        f.close()

def state(s):
    if not s.get('current'): return
    try:
        data=b.read('probe')
        data.pop('key',None)
        if data.pop('profile_key',None)!=profile_key(): return
        if data.get('running'):
            f=lock()
            if f:
                f.close()
                data.update(running=False,error='Проверка прервана')
        s['probe']=data
    except (OSError,ValueError,KeyError): pass

def profile_key():
    import beryl_catalog as catalog
    return key(json.dumps(catalog.config()['profiles'],sort_keys=True))

def start(name):
    cfg=json.loads(Path('/etc/beryl/settings').read_text())
    if not name or name!=cfg['current']: raise ValueError()
    f=lock()
    if not f: return
    with f:
        b.save('probe',dict(key=key(cfg['profiles'][name]),profile_key=profile_key(),running=True,results={},groups=[]))
        sp.Popen([sys.executable,'-B',__file__,str(f.fileno())],pass_fds=(f.fileno(),),
                 start_new_session=True,stdin=sp.DEVNULL,stdout=sp.DEVNULL,stderr=sp.DEVNULL)

def latency(proxy):
    import statistics
    tcp=proxy['protocol']=='vless'
    e=proxy['settings']['vnext'][0] if tcp else proxy['settings']
    addr=socket.gethostbyname(e['address'])
    try:
        out=sp.run(['ping','-c','3','-W','1','-w','3',addr],capture_output=True,timeout=5).stdout
    except sp.TimeoutExpired as exc:
        out=exc.stdout or b''
    except OSError:
        out=b''
    values=[float(v) for v in re.findall(rb'time[=<]([\d.]+)',out)]
    if values: return dict(ms=round(statistics.median(values)),kind='ICMP')
    if tcp:
        for i in range(3):
            t=time.monotonic()
            try:
                with socket.create_connection((addr,e['port']),1.5):
                    values.append(1000*(time.monotonic()-t))
            except OSError: pass
        if values: return dict(ms=round(statistics.median(values)),kind='TCP')
    return {}

def check(proxy,profile,label,result):
    import beryl_via
    with socket.socket() as sock:
        sock.bind(('127.0.0.1',0))
        port=sock.getsockname()[1]
    cfg=dict(log={'loglevel':'none'},inbounds=[dict(listen='127.0.0.1',port=port,
             protocol='socks',settings={'auth':'noauth'})],outbounds=beryl_via.route(proxy,profile,label))
    x=sp.Popen(['xray','run','-config','stdin:'],stdin=sp.PIPE)
    try:
        x.stdin.write(json.dumps(cfg).encode())
        x.stdin.close()
        time.sleep(.8)
        for url in ('https://www.cloudflare.com/cdn-cgi/trace','https://www.google.com/generate_204'):
            if x.poll()!=None: break
            r=sp.run(['curl','-q','-fsS','--noproxy','','--max-time','7','--proxy',
                      'socks5h://127.0.0.1:'+str(port),'-o','/dev/null','-w','%{http_code}',url],
                      stdout=sp.PIPE,timeout=10)
            if r.returncode==0 and r.stdout in (b'200',b'204') and x.poll()==None:
                try:
                    r=sp.run(['curl','-q','-fsS','--noproxy','','--max-time','4','--proxy','socks5h://127.0.0.1:'+str(port),'-o','/dev/null','-w','%{speed_download}','https://speed.cloudflare.com/__down?bytes=65536'],capture_output=True,timeout=5)
                    if not r.returncode:result['speed']=int(float(r.stdout))
                except Exception:pass
                return True
        return False
    finally:
        if x.poll()==None:
            x.terminate()
            try: x.wait(timeout=3)
            except sp.TimeoutExpired:
                x.kill()
                x.wait()

def main():
    data=b.read('probe')
    try:
        import beryl_catalog as catalog
        cfg=catalog.config()
        jobs=[]
        for name,url in cfg['profiles'].items():
            entries=catalog.read(url).get('entries')
            if not entries:
                try:
                    entries=b.subscription(url)
                    catalog.remember(url,entries)
                except Exception:
                    data['error']='Не все подписки доступны'
                    continue
            group=dict(profile=name,results={})
            data['groups'].append(group)
            for label,i in b.options([e['name'] for e in entries]).items():
                jobs.append((group,label,entries[i]['proxy']))
        data['total']=len(jobs)
        b.save('probe',data)
        for group,label,proxy in jobs:
            if profile_key()!=data['profile_key']:raise ValueError()
            try: result=latency(proxy)
            except Exception: result={}
            try: result['ok']=check(proxy,group['profile'],label,result)
            except Exception: result['ok']=False
            import beryl_plus
            try:beryl_plus.measure(group['profile'],label,result)
            except OSError:pass
            group['results'][label]=result
            if group['profile']==cfg['current']:data['results'][label]=result
            b.save('probe',data)
    except Exception:
        data['error']='Не удалось проверить подписки. Повторите проверку.'
    finally:
        import beryl_link
        try:beryl_link.sync()
        except OSError:pass
        data.update(running=False,time=time.strftime('%d.%m %H:%M'))
        b.save('probe',data)

if __name__=='__main__':
    import beryl_plus
    with beryl_plus.guard('work.lock'):main()
BERYL_FILE
mkdir -p "$W/luci/usr/libexec"
cat > "$W/luci/usr/libexec/beryl_ts.py" <<'BERYL_FILE'
"""Local Tailscale controls for authenticated LuCI administrators."""
import fcntl, json, os, re, subprocess as sp, sys, time
from pathlib import Path

def executable(*names):
    return next((x for x in names if os.access(x,os.X_OK)),names[0])

INIT=executable('/etc/init.d/tailscale','/etc/init.d/tailscaled')
CLI=[executable('/usr/sbin/tailscale','/usr/bin/tailscale','/usr/local/bin/tailscale')]

RAM_INIT='/etc/init.d/beryl-ts-ram'
RAM_PATH=Path('/tmp/kolynchek-ts')
def ram_mode():
    global INIT,CLI
    if not Path(RAM_INIT).is_file() or Path('/etc/init.d/tailscale').exists():return False
    INIT=RAM_INIT
    CLI=[str(RAM_PATH/'tailscale')]
    return True

def ram_ready():
    try:
        st=RAM_PATH.lstat()
        return not RAM_PATH.is_symlink() and st.st_uid==0 and not st.st_mode&0o022 and (RAM_PATH/'tailscale').is_file()
    except OSError:return False

def section():
    return 'beryl_ts_ram' if ram_mode() else 'tailscale'

def sockets():
    paths=[]
    for f in Path('/proc').glob('[0-9]*/comm'):
        try:
            if f.read_text().strip()!='tailscaled' or f.stat().st_uid!=0:continue
            args=(f.parent/'cmdline').read_bytes().decode().split('\0')
            for i,arg in enumerate(args):
                if arg in ('--socket','-socket'):paths.append(args[i+1])
                elif arg.startswith(('--socket=','-socket=')):paths.append(arg.split('=',1)[1])
        except (OSError,ValueError,IndexError):pass
    paths+=['/var/run/tailscale/tailscaled.sock','/var/run/tailscaled.sock','/run/tailscale/tailscaled.sock','/tmp/tailscaled.sock']
    found=[]
    for path in paths:
        try:
            f=Path(path)
            if f.is_absolute() and f.is_socket() and f.stat().st_uid==0 and f.resolve() not in found:found.append(f.resolve())
        except OSError:pass
    return found

def status_json():
    # Probe the configured daemon first, then the CLI default. No state changes.
    global CLI
    if ram_mode() and not ram_ready():raise ValueError('RAM download pending')
    for cmd in [[CLI[0],'--socket='+str(s)] for s in sockets()]+[[CLI[0]]]:
        try:
            try:raw=run(*cmd,'status','--json',timeout=5)
            except sp.CalledProcessError as e:raw=e.stdout
            data=json.loads(raw)
            if not isinstance(data.get('BackendState'),str):continue
            CLI=cmd
            return data
        except (sp.SubprocessError,OSError,ValueError,TypeError,AttributeError):continue
    raise ValueError('status unavailable')

DIR=Path('/tmp/beryl-vpn')
ACTIONS=('status','connect','save','disconnect','logout','disable')

def run(*args,timeout=5):
    return sp.run(args,timeout=timeout,capture_output=True,check=True,text=True).stdout.strip()

def read():
    d=status_json()
    try:
        prefs=json.loads(run(*CLI,'debug','prefs',timeout=3))
        if not isinstance(prefs,dict) or 'WantRunning' not in prefs:prefs={}
    except (ValueError,OSError,sp.SubprocessError):prefs={}
    node=d.get('Self') or {}
    s=d.get('BackendState','Unknown')
    u=d.get('AuthURL') or ''
    login=u if s in ('NeedsLogin','Starting','NoState') and re.fullmatch(r'https://login\.tailscale\.com/a/[A-Za-z0-9_-]{1,256}',u) else ''
    return dict(state=s,login=login,wanted=prefs.get('WantRunning',s=='Running') is True,prefsAvailable=bool(prefs),
                connected=node.get('Online',s=='Running' and bool(d.get('TailscaleIPs'))),ip=', '.join(d.get('TailscaleIPs') or []),
                name=prefs.get('Hostname') or '',dns=bool(prefs.get('CorpDNS')),
                routes=bool(prefs.get('RouteAll')),shield=bool(prefs.get('ShieldsUp')),
                online=sum(1 for peer in (d.get('Peer') or {}).values() if peer.get('Online')),
                device=node.get('HostName',''),version=d.get('Version','').split('-')[0])

def write_msg(msg):
    tmp=DIR/'ts-message.new'
    tmp.write_text(msg)
    tmp.replace(DIR/'ts-message')

def lock():
    f=(DIR/'ts-lock').open('a')
    try: fcntl.flock(f,fcntl.LOCK_EX|fcntl.LOCK_NB)
    except BlockingIOError:
        f.close()
        return None
    return f

def manage(action,raw):
    os.umask(0o077)
    DIR.mkdir(mode=0o700,exist_ok=True)
    if action not in ACTIONS: return {'error':'invalid'}
    ram=ram_mode()
    if not ram and not Path(CLI[0]).is_file():
        try:cudy=Path('/tmp/sysinfo/board_name').read_text().strip()=='cudy,tr3000-v1'
        except OSError:cudy=False
        return {'state':'Missing','message':'Для Cudy Lite выполните по SSH: python3 -B /usr/libexec/beryl_ts_ram.py install' if cudy else ''}
    guard=lock()
    if action=='status':
        if guard: guard.close()
        result={'state':'Disabled','busy':not guard,'ram':ram}
        try: result['message']=(DIR/'ts-message').read_text()
        except OSError: pass
        try: result['boot']=run('uci','-q','get',section()+'.settings.enabled')=='1' and sp.call([INIT,'enabled'],stdout=sp.DEVNULL,stderr=sp.DEVNULL)==0
        except (sp.SubprocessError,OSError):result['boot']=False
        result['history']=journal().get('events',[])
        if ram and not ram_ready():
            if result['boot']:
                result.update(state='Preparing',message='Ожидаем интернет и загрузку Tailscale в ОЗУ. При ошибке служба повторит попытку.')
            return result
        try:
            result.update(read())
            result['managed']=Path(INIT).is_file()
            if not result['prefsAvailable']:result['message']='Статус получен. Параметры недоступны, управляйте ими в GL.iNet.'
        except Exception:
            if result['boot'] or sockets():
                result['state']='Unavailable'
                result['message']='Нет ответа на status --json. Проверьте службу Tailscale в GL.iNet и повторите проверку.'
        return result
    if not guard: return {'error':'busy'}
    with guard:
        settings={}
        if action in ('connect','save'):
            try:
                x=json.loads(raw)
                name=x['name'].strip().lower()
                if name and not re.fullmatch('[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?',name): raise ValueError()
                settings={'hostname':name}
                for k,v in [('accept-dns','dns'),('accept-routes','routes'),('shields-up','shield')]:
                    if type(x[v]) is not bool: raise ValueError()
                    settings[k]=str(x[v]).lower()
            except Exception: return {'error':'name'}
        write_msg('')
        sp.Popen([sys.executable,'-B',__file__,action,json.dumps(settings)],pass_fds=(guard.fileno(),),
                 start_new_session=True,stdin=sp.DEVNULL,stdout=sp.DEVNULL,stderr=sp.DEVNULL)
        return {'busy':True}

def enable(flag):
    section()
    if run('uci','changes',section()): raise RuntimeError()
    run('uci','set',section()+'.settings.enabled='+str(int(flag)))
    run('uci','commit',section())
    run(INIT,'enable' if flag else 'disable')
    if flag and not sockets():
        run(INIT,'start',timeout=15)
    if not flag: run(INIT,'stop',timeout=15)

def work(action,settings):
    if action in ('save','logout','disconnect'):status_json()
    if action=='save' and not read()['prefsAvailable']:raise RuntimeError()
    if action=='connect':
        try:existing=read()
        except (OSError,ValueError,sp.SubprocessError):existing={}
        if existing.get('state')=='Running':return
    if action in ('disconnect','logout','disable'):record(None,time.monotonic())
    if action=='disable':
        enable(False)
        return
    if action in ('logout','disconnect'):
        run(*CLI,'logout' if action=='logout' else 'down',timeout=15)
        return
    flags=['--'+k+'='+v for k,v in settings.items()]
    if action=='save':
        run(*CLI,'set',*flags)
        return
    enable(True)
    for _ in range(180 if ram_mode() else 25):
        try:
            state=read()
            break
        except Exception: time.sleep(.4)
    else: raise RuntimeError()
    if state['state'] in ('Stopped','Running'):
        run(*CLI,'set',*flags)
        if state['state']=='Stopped': run(*CLI,'up','--timeout=10s',timeout=14)
    else:
        try: run(*CLI,'up','--timeout=12s',*flags,timeout=16)
        except sp.SubprocessError:
            current=read()
            if not current['login'] and current['state'] not in ('Running','NeedsMachineAuth'): raise

# The panel runs independently of the Xray worker, including when VPN is off.
HISTORY=Path('/etc/beryl/ts-history.json')
try:BOOT=Path('/proc/sys/kernel/random/boot_id').read_text().strip()
except OSError:BOOT=str(os.getpid())

def journal():
    try:
        data=json.loads(HISTORY.read_bytes())
        if isinstance(data,dict) and isinstance(data.get('events'),list):return data
    except (OSError,ValueError):pass
    return {'events':[]}

def save_history(data):
    from beryl_devices import write
    write(HISTORY,data)

def problem():
    if ram_mode() and not ram_ready():return None
    if not all(Path(f).is_file() for f in (INIT,CLI[0])):return None
    if run('uci','-q','get',section()+'.settings.enabled')!='1':return None
    if sp.call([INIT,'enabled'],stdout=sp.DEVNULL,stderr=sp.DEVNULL)!=0:return None
    try:s=read()
    except (sp.SubprocessError,ValueError,OSError):return 'Служба не отвечает'
    if not s.get('prefsAvailable',True) or not s['wanted'] or s['login']:return None
    if s['state'] in ('Starting','NoState'):return 'Подключение не завершилось'
    if s['state']=='Running':
        if s['connected'] is True:return ''
        if s['connected'] is False:return 'Нет связи с Tailscale'
    return None

def needs_recovery():
    return bool(problem())

def record(reason,now,restarted=False):
    data=journal()
    pending=data.get('pending')
    if reason is None:
        if pending:
            del data['pending']
            save_history(data)
        return
    if reason:
        if not pending:
            pending=data['pending']=dict(start=int(time.time()-max(0,time.monotonic()-now)),tick=now,boot=BOOT,reason=reason,restarts=0)
        elif not restarted:return
        if restarted:pending['restarts']+=1
    elif pending:
        end=int(time.time())
        elapsed=now-pending['tick'] if pending['boot']==BOOT else end-pending['start']
        seconds=max(0,round(elapsed))
        def stamp(t):return time.strftime('%Y-%m-%d %H:%M:%S',time.localtime(t))
        event=dict(start=stamp(end-seconds),end=stamp(end),seconds=seconds,
                   reason=pending['reason'],restarts=pending['restarts'])
        data['events']=([event]+data['events'])[:100]
        del data['pending']
    else:return
    save_history(data)

class Recovery:
    def __init__(self):
        self.failures=0
        self.retry=0
        self.delay=180
        self.healthy=0
        # tmpfs survives panel restarts but is cleared by a router reboot.
        self.marker=DIR/'ts-online-this-boot'
        self.online_seen=self.marker.exists()
        self.first_failure=None

    def check(self,now,wan):
        reason=problem()
        available=not reason or wan()
        guard=lock()
        if not guard:return
        with guard:
            if reason and not needs_recovery():return
            if reason=='' and not self.online_seen:
                self.online_seen=True
                try:self.marker.touch()
                except OSError:pass
            # During startup, wait for an actual connection or a confirmed
            # service failure with working WAN. Do not persist normal startup.
            if self.online_seen or reason is None:
                try:record(reason if available else 'Нет доступа к интернету',now)
                except OSError:pass
            elif not available:
                self.failures=0
                return
        if not reason:
            self.failures=0
            self.healthy+=1
            if self.healthy>=10:self.delay=180
            return
        self.healthy=0
        if now<self.retry or not available:
            self.failures=0
            return
        if not self.failures:self.first_failure=now
        self.failures+=1
        if self.failures<3:return
        guard=lock()
        if not guard:return
        with guard:
            self.failures=0
            if not needs_recovery():return
            self.retry=now+self.delay
            self.delay=min(1800,self.delay*2)
            run(INIT,'restart',timeout=30)
            record(reason,self.first_failure if not self.online_seen else now,restarted=True)
            sp.run(['logger','-t','beryl','Tailscale recovery: service restarted'],timeout=3)

def watchdog():
    from beryl_health import internet
    recovery=Recovery()
    while True:
        time.sleep(30)
        try:recovery.check(time.monotonic(),internet)
        except Exception:recovery.failures=0

if __name__=='__main__':
    try: work(sys.argv[1],json.loads(sys.argv[2]))
    except Exception: write_msg('Команда Tailscale не выполнена. Проверьте подключение к интернету и настройки службы GL.iNet.')
BERYL_FILE
mkdir -p "$W/luci/usr/libexec"
cat > "$W/luci/usr/libexec/beryl_rpc.py" <<"RPC_PY"
#!/usr/bin/python3
import sys,json,os
keys=['name','action','country','interval','url','sites']
if sys.argv[1]=='list':
 print(json.dumps({'state':{'compact':False},'apply':dict.fromkeys(keys,'')}))
 sys.exit()
if sys.argv[2]=='state' and os.getenv('BERYL_RPC_HTTPS')!='1':
 try:
  sys.path.insert(0,'/usr/libexec')
  sys.dont_write_bytecode=True
  import beryl_snapshot
  compact=json.load(sys.stdin).get('compact') is True
  print(beryl_snapshot.fetch(compact))
  sys.exit()
 except Exception:pass  # Compatibility path during startup or restart
try:
 sys.path.insert(0,'/usr/libexec')
 sys.dont_write_bytecode=True
 if sys.argv[2]=='apply':
  args=json.load(sys.stdin)
  from beryl_build import LIGHT
  if LIGHT and (args.get('action') in ('usage','devices','devices_save') or args.get('action','').startswith(('plus_','tg_'))):
   print('{"error":"light"}')
   sys.exit()
  if args.get('action')=='storage':
   import beryl_storage
   obj=json.loads(args['sites'])
   if LIGHT and obj.get('op') not in ('status','channel'):raise ValueError()
   print(json.dumps(beryl_storage.action(obj['op'],obj.get('data'))))
   sys.exit()
  if args.get('action') in ('tg_lookup','tg_status','tg_save','tg_test','tg_off','tg_forget'):
   import beryl_telegram
   print(json.dumps(beryl_telegram.manage(args['action'][3:],json.loads(args.get('sites') or '{}'))))
   sys.exit()
  if args.get('action')=='handover_status':
   with open('/tmp/beryl-vpn/handover') as f:progress=json.load(f)
   print(json.dumps({k:progress.get(k) for k in ('busy','ok','target')}))
   sys.exit()
  if args.get('action','').startswith('plus_'):
   import beryl_plus
   print(json.dumps(beryl_plus.action(args['action'][5:],json.loads(args['sites']))))
   sys.exit()
  if args.get('action') in ('devices','devices_save','usage'):
   import beryl_devices as dev
   if args['action']=='devices_save':
    try: dev.store(args.get('sites',''))
    except Exception:
     print('{"error":"devices"}')
     sys.exit()
   if args['action']=='usage':
    import beryl_metrics
    result=dev.report(str(args.get('sites',''))[:17])
    result['metrics']=beryl_metrics.report()
   else:result=dev.state()
   print(json.dumps(result))
   sys.exit()
  if args.get('action','').startswith('ts_'):
   import beryl_ts
   print(json.dumps(beryl_ts.manage(args['action'][3:],args.get('name',''))))
   sys.exit()
 import subprocess,ssl,http.client,base64
 import beryl_diag,beryl_probe,beryl_sites,beryl_update
 ip=subprocess.check_output(['uci','get','network.lan.ipaddr']).decode().strip().split('/')[0]
 ctx=ssl.create_default_context(cafile='/etc/beryl/cert')
 conn=http.client.HTTPSConnection(ip,9443,timeout=12,context=ctx)
 auth=base64.b64encode(b'admin:'+open('/etc/beryl/password','rb').read().strip()).decode()
 headers={'Authorization':'Basic '+auth,'X-Beryl':'1'}
 if sys.argv[2]=='state':
  conn.request('GET','/state',headers=headers)
 else:
  if args.get('action') in ('browser_ok','browser_undo'):
   ok=beryl_diag.browser_result(args.get('country'),args.get('name'),args['action']=='browser_ok')
   print(json.dumps({} if ok else {'error':'stale'}))
   sys.exit()
  if args.get('action') in ('diagnose','diagnose_full','diagnose_network','diagnose_site'):
   mode={'diagnose':'quick','diagnose_full':'full','diagnose_network':'network','diagnose_site':'site'}[args['action']]
   try: host=beryl_diag.hostname(args['name']) if mode=='site' else ''
   except Exception:
    print('{"error":"domain"}')
    sys.exit()
   print('{}' if beryl_diag.start(mode,host) else '{"error":"busy"}')
   sys.exit()
  if args.get('action') in ('upgrade_check','upgrade_install','upgrade_rollback'):
   beryl_update.start(args['action'].split('_')[1])
   print('{}')
   sys.exit()
  if args.get('action')=='sites':
   try: print(json.dumps({'sites':beryl_sites.store(args.get('sites'))}))
   except ValueError as exc: print(json.dumps({'error':str(exc)}))
   sys.exit()
  if args.get('action')=='probe':
   beryl_probe.start(args.get('name'))
   print('{}')
   sys.exit()
  conn.request('POST','/',json.dumps({k:args.get(k,'') for k in keys}),headers)
 r=conn.getresponse()
 data=json.loads(r.read()) if r.status==200 else {'error':'settings'}
 if sys.argv[2]=='state':
  import beryl_snapshot
  beryl_snapshot.enrich(data)
 print(json.dumps(data))
except Exception:
 print('{"error":"offline"}')
RPC_PY
mkdir -p "$W/luci/usr/libexec/rpcd"
cat > "$W/luci/usr/libexec/rpcd/beryl" <<'BERYL_FILE'
#!/bin/sh
# Only a read-only state request uses the Rust transport.
if [ "$1" = call ] && [ "$2" = state ] && [ -x /usr/libexec/beryl-core ]; then
    exec /usr/libexec/beryl-core luci-state
fi
exec /usr/bin/python3 -B /usr/libexec/beryl_rpc.py "$@"
BERYL_FILE
mkdir -p "$W/luci/usr/share/luci/menu.d"
cat > "$W/luci/usr/share/luci/menu.d/beryl.json" <<'BERYL_FILE'
{"admin/network/beryl":{"title":"Kolynchek VPN","order":65,"action":{"type":"view","path":"beryl"},"depends":{"acl":["luci-app-beryl"]}}}
BERYL_FILE
mkdir -p "$W/luci/usr/share/luci/menu.d"
cat > "$W/luci/usr/share/luci/menu.d/cudy-travel.json" <<'BERYL_FILE'
{"admin/network/cudy-travel":{"title":"Сменить Wi-Fi","order":14,"action":{"type":"view","path":"cudy-travel-v3"},"depends":{"acl":["luci-mod-network-config"],"uci":{"wireless":{"@wifi-device":true}}}}}
BERYL_FILE
mkdir -p "$W/luci/usr/share/rpcd/acl.d"
cat > "$W/luci/usr/share/rpcd/acl.d/beryl.json" <<'BERYL_FILE'
{"luci-app-beryl":{"description":"Manage Kolynchek VPN","read":{"ubus":{"beryl":["state"]}},"write":{"ubus":{"beryl":["apply"]}}}}
BERYL_FILE
mkdir -p "$W/luci/www/luci-static/resources/view"
cat > "$W/luci/www/luci-static/resources/view/beryl.js" <<'BERYL_FILE'
'use strict';
'require view';
'require rpc';
'require poll';
var read=rpc.declare({object:'beryl',method:'state',params:['compact'],nobatch:true});
var apply=rpc.declare({object:'beryl',method:'apply',params:['action','name','country','interval','url','sites'],nobatch:true});
return view.extend({
 handleSave:null,handleSaveApply:null,handleReset:null,
 load(){return read(true)},
 render(initial){
  const field=(s,x)=>E('div',{class:'cbi-value'},[E('label',{class:'cbi-value-title'},s),E('div',{class:'cbi-value-field'},[x])]);
  const box=(s,...items)=>E('section',{class:'cbi-section'},[E('h3',{},s),...items]);
  const row=(...items)=>E('div',{style:'display:flex;flex-wrap:wrap;gap:8px;margin:10px 0'},items);
  const select=items=>E('select',{},items.map(([v,t])=>E('option',{value:v},t)));
  const status=E('strong'),info=E('p'),note=E('p',{role:'status'}),versions=E('p'),space=E('p'),result=E('p'),ip=E('p');
  const nodes=select([]),profiles=select([]),name=E('input'),url=E('input',{type:'password',autocomplete:'off',placeholder:'https://…'});
  const sites=E('textarea',{rows:5,style:'width:100%'}),hours=E('input',{type:'number',min:0,max:720});
  const channels=select([['light','Light'],['stable','Stable'],['beta','Beta']]);
  const mode=select([['normal','Обычный'],['strict','Строгий · Kill Switch'],['emergency','Аварийный выход']]);
  let busy=false,diagnosing=false,last,checking=false;
  async function send(action,n='',country='',link='',text=''){
   const r=await apply(action,n,country,String(hours.value||'0'),link,text);
   if(!r||r.error)throw Error('Команда не выполнена. Проверьте параметры и соединение.');
   return r
  }
  async function run(fn){
   if(busy)return;
   busy=true;note.textContent='Выполняется…';
   try{await fn();show(await read(!diagnosing));note.textContent='Запрос принят. Проверьте статус.'}
   catch(e){note.textContent='Не удалось подтвердить команду. Проверьте параметры и соединение.'}
   finally{busy=false}
  }
  const btn=(s,fn)=>E('button',{class:'btn cbi-button',type:'button',click:()=>run(fn)},s);
  const reserve=btn('Авторезерв',()=>send(last.auto?'auto_off':'auto_on'));
  const storage=async op=>{
   const r=await send('storage','','','',JSON.stringify({op,data:channels.value}));
   const x=r.storage,mb=n=>(n/1048576).toFixed(2)+' МиБ';
   channels.value=r.channel;
   space.textContent='Флеш · '+mb(x.projectFlash)+' до сжатия. Свободно · '+mb(x.free)+'. ОЗУ · '+(x.memory?'≈ '+mb(x.memory.anon+x.projectTmp):'нет данных')+'.';
  };
  const change=async()=>{
   if(channels.value!==last.update.channel)await storage('channel');
   await send('upgrade_check');checking=true;
  };
  const install=btn('Обновить',async()=>{
   if(channels.value!==last.update.channel){await change();return}
   if(confirm('Установить выбранную версию? VPN кратко прервётся.'))await send('upgrade_install')
  });
  const back=btn('Откатить версию',async()=>{if(confirm('Вернуть предыдущую сборку?'))await send('upgrade_rollback')});
  function show(s,init=false){
   if(!s||s.error||!s.update)return;
   if(!s.update.light){status.textContent='Установлена полная версия. Обновите страницу LuCI.';return}
   last=s;
   status.textContent=s.message||'Ожидание запуска';
   ip.textContent='Напрямую · '+(s.wan_ip||'…')+'   VPN · '+(s.vpn_ip||'…');
   info.textContent=[s.current,s.country,s.health].filter(Boolean).join(' · ');
   reserve.textContent=s.auto?'Отключить авторезерв':'Включить авторезерв';
   const list=(s.catalog||[]).flatMap(g=>g.names.map(n=>[JSON.stringify([g.profile,n]),n+' · '+g.profile]));
   const key=JSON.stringify(list);
   if(nodes.dataset.key!==key){nodes.dataset.key=key;nodes.replaceChildren(new Option('Выберите сервер',''),...list.map(([v,t])=>new Option(t,v)))}
   if(document.activeElement!==nodes)nodes.value=JSON.stringify([s.current,s.country]);
   if(init){
    sites.value=(s.sites||[]).join('\n');mode.value=s.plus?.safety?.mode||'normal';
    hours.value=s.interval||'24';channels.value=s.update.channel
   }
   const pk=JSON.stringify(s.profiles);
   if(profiles.dataset.key!==pk){
    profiles.dataset.key=pk;profiles.replaceChildren(new Option('Новая подписка',''),...s.profiles.map(n=>new Option(n,n)));
    name.value=profiles.value=s.current||''
   }
   const u=s.update;
   versions.textContent='Light · '+u.version+' · канал '+u.channel+(u.latest?' · доступная версия '+u.latest:'')+' · '+(u.message||'');
   install.disabled=u.busy||!u.newer;back.disabled=u.busy||!u.previous;
   if(checking&&!u.busy)checking=false;
   if(s.diag){
    const rows=Object.values(s.diag.rows||{});
    result.textContent=(s.diag.running?'Идёт проверка':'Проверка завершена')+' · успешно '+rows.filter(r=>r[0]===true).length+'/'+(s.diag.plan||[]).length;
    diagnosing=!!s.diag.running
   }
  }
  nodes.onchange=()=>{if(nodes.value)run(()=>send('pick',...JSON.parse(nodes.value)))};
  profiles.onchange=()=>{name.value=profiles.value;url.value=''};
  const root=E('div',{},[E('h2',{},'Kolynchek VPN · Light'),status,info,ip,note,
   box('VPN',field('Сервер',nodes),row(reserve,btn('Перезапустить VPN',()=>send('restart')),btn('Выключить VPN',()=>{if(confirm('Отключить VPN и защиту?'))return send('stop')}),btn('Обновить списки',()=>send('refresh')))),
   box('Подписки',field('Подписка',profiles),field('Название',name),field('Ссылка',url),field('Интервал, ч',hours),
    row(btn('Сохранить и запустить',async()=>{await send('start',name.value.trim(),'',url.value);url.value=''}),btn('Удалить подписку',()=>{if(profiles.value&&confirm('Удалить выбранную подписку?'))return send('delete',profiles.value)}))),
   box('Мои сайты без VPN',sites,btn('Сохранить сайты',()=>send('sites','','','',sites.value))),
   box('Защита и диагностика',field('Режим',mode),row(btn('Применить режим',()=>send('protection',mode.value)),btn('Сеть · 43 проверки',async()=>{await send('diagnose_network');diagnosing=true})),result),
   box('Настройки',E('p',{},'Статистика, связка роутеров, Telegram, NAS и балансировка приостановлены. Для возврата выберите Stable, проверьте обновления и нажмите «Обновить». После установки перезагрузите страницу.'),space,versions,field('Канал обновлений',channels),
    row(btn('Проверить обновления',change),install,back,btn('Обновить показатели',()=>storage('status'))))]);
  show(initial,true);storage('status').catch(()=>{space.textContent='Показатели недоступны'});
  poll.add(async()=>{if(!document.hidden&&!busy)show(await read(!diagnosing))},6);
  return root
 }
});
BERYL_FILE
mkdir -p "$W/luci/www/luci-static/resources/view"
cat > "$W/luci/www/luci-static/resources/view/cudy-travel-v3.js" <<'BERYL_FILE'
'use strict';
'require view';
'require rpc';
'require uci';


const call = (object,method,params=[]) => rpc.declare({object,method,params,reject:true,nobatch:true});
const scan = call('iwinfo','scan',['device']);
const netDump = call('network.interface','dump');
const info = call('iwinfo','info',['device']);
const pending = call('uci','changes');

const revertWireless=call('uci','revert',['config']);
const rollback = call('uci','rollback');
// rpcd restores the session delta as well as /etc/config on rollback.
async function clearAttempt(owned) {
 for(let n=0;n<6;n++){
  try {
   const state=(await pending()).changes;
   if(!state)throw new Error('changes');
   const delta=state.wireless||[];
   if(!delta.length)return true;
   if(!delta.every(row=>owned.some(item=>JSON.stringify(row)===JSON.stringify(item))))return false;
   if(Object.keys(state).some(k=>k!=='wireless'))return false;
   await revertWireless('wireless');
   const after=(await pending()).changes;
   if(after && !after.wireless?.length)return true;
  }catch(_){}
  await delay(1200);
 }
 return false;
}
const delay = ms => new Promise(resolve=>setTimeout(resolve,ms));
function security(e) {
 if (!e) return null;
 if (e.enabled===false) return 'none';
 const a=e.authentication||[];
 if (a.includes('sae')) return 'sae';
 if (a.includes('psk') && (e.wpa||[]).includes(2)) return 'psk2';
 return null;
}
function stations(w){
 return Object.keys(w).filter(k=>w[k]['.type']==='wifi-iface' && w[k].mode==='sta' &&
   [w[k].network].flat().join(' ').split(/\s+/).includes('wwan'));
}
async function live(){
 const all=(await netDump()).interface;
 const s=all.find(x=>x.interface==='wwan');
 const lan=all.find(x=>x.interface==='lan');
 if (!s?.up || !s.l3_device || !s['ipv4-address']?.length) return null;
 const i=await info(s.l3_device);
 const addr=s['ipv4-address'][0], locals=lan?.['ipv4-address']||[];
 const ipNum=x=>x.split('.').reduce((n,b)=>(n<<8)|Number(b),0);
 const separate=locals.length>0&&locals.every(l=>{
  const bits=Math.min(l.mask,addr.mask);
  return bits>0&&bits<=32&&((ipNum(l.address)^ipNum(addr.address))>>>(32-bits))!==0;
 });
 return {ssid:i.ssid, ip:addr.address,channel:i.channel,separate};
}
return view.extend({
 handleSave:null,handleSaveApply:null,handleReset:null,
 load(){return Promise.all([uci.callLoad('wireless'),live().catch(()=>null)])},
 render([w,now]){
  const ids=stations(w);
  if(ids.length!==1) return E('p',{},'Нужно одно подключение Client с сетью wwan. Настройте его в Network → Wireless.');
  const id=ids[0],sta=w[id];
  const radios=Object.keys(w).filter(k=>w[k]['.type']==='wifi-device' && ['2g','5g'].includes(w[k].band) && w[k].disabled!=='1');
  const label={psk2:'WPA2',sae:'WPA3',none:'без пароля'};
  const btn=(title,fn)=>E('button',{class:'btn cbi-button cbi-button-action',type:'button',click:fn},title);
  const msg=E('p',{'role':'status','aria-live':'polite',style:'font-weight:600;white-space:normal'});
  const list=E('select',{style:'width:100%;max-width:100%','aria-label':'Новая сеть'});
  const key=E('input',{type:'password',placeholder:'Пароль новой сети',autocomplete:'new-password',style:'width:100%;box-sizing:border-box','aria-label':'Пароль новой сети'});
  const form=E('div',{},[]);
  const refresh=btn('Найти сети рядом',search), connect=btn('Подключить',join);
  const summary=E('p',{},'');
  summary.textContent=now?'Подключено к '+now.ssid+' · '+now.ip:'Нет адреса от сети '+(sta.ssid||'wwan');
  let rows=[],busy=false;
  function lock(value){busy=value;for(const c of [refresh,list,key,connect])c.disabled=value}
  function choose(){key.value='';key.hidden=rows[list.selectedIndex]?.enc==='none';key.style.display=key.hidden?'none':''}
  list.addEventListener('change',choose);
  async function search(){
   if(busy)return;
   lock(true);form.hidden=true;msg.textContent='Поиск на 2,4 и 5 ГГц…';rows=[];
   const seen=new Set();
   try{
    for(const device of radios){
     const result=await scan(device).catch(()=>({results:[]}));
     for(const net of (result.results||[]).sort((a,b)=>b.signal-a.signal)){
      const enc=security(net.encryption),tag=JSON.stringify([device,net.ssid,enc]);
      if(!net.ssid||!enc||seen.has(tag)||!Number.isInteger(net.channel)||net.channel<1||net.mode!=='Master')continue;
      seen.add(tag);rows.push({device,ssid:net.ssid,enc,channel:net.channel,signal:net.signal});
     }
    }
    rows.sort((a,b)=>b.signal-a.signal);
    list.replaceChildren();
    for(const r of rows)list.add(new Option(r.ssid+' · '+(w[r.device].band==='5g'?'5':'2,4')+' ГГц · '+label[r.enc]+' · '+r.signal+' dBm',String(list.length)));
    form.hidden=!rows.length;choose();
    msg.textContent=rows.length?'Выберите сеть, от которой Cudy получит интернет.':'Нет совместимых сетей. Повторите поиск ближе к роутеру.';
   }finally{lock(false)}
  }
  async function join(){
   const r=rows[list.selectedIndex];
   if(!r||busy)return;
   const pass=key.value;
   if(r.enc!=='none' && (new TextEncoder().encode(pass).length>63||pass.length<8)){
    msg.textContent='Проверьте пароль. Поддерживаются пароли от 8 до 63 байт.';return;
   }
   if(!window.confirm('Подключить Cudy к «'+r.ssid+'»? '+(r.enc==='none'?'Открытая сеть без шифрования. ':'')+'Связь может прерваться. Оставайтесь на этой странице.'))return;
   lock(true);let staged=false,confirmed=false,owned=[],deadline=0;
   try{
    const dirty=await pending();
    if(!dirty.changes||Object.keys(dirty.changes).length){msg.textContent='Есть другие изменения LuCI. Сначала примените или отмените их.';return}
    const fresh=await uci.callLoad('wireless');
    if(stations(fresh).length!==1||!fresh[id]||['device','mode','key','ssid','encryption'].some(k=>fresh[id][k]!==sta[k])||!fresh[r.device]){
     msg.textContent='Настройки изменились. Обновите страницу.';return;
    }
    msg.textContent='Подключение… При потере связи вернитесь к Cudy. Откат через 90 секунд без подтверждения.';
    const vals={device:r.device,ssid:r.ssid,encryption:r.enc,disabled:'0'};
    if(r.enc!=='none')vals.key=pass;
    const del=['bssid','freq_list','scan_freq','ieee80211w','sae_pwe','key1','key2','key3','key4'];
    if(r.enc==='none')del.push('key');
    const obsolete=del.filter(k=>Object.hasOwn(sta,k));
    owned=Object.entries(vals).map(([k,v])=>['set',id,k,v]);
    for(const k of obsolete)owned.push(['remove',id,k]);
    owned.push(['set',r.device,'channel',String(r.channel)]);
    staged=true;
    await uci.callSet('wireless',id,vals);
    if(obsolete.length)await uci.callDelete('wireless',id,obsolete);
    await uci.callSet('wireless',r.device,{channel:String(r.channel)});
    key.value='';
    const changes=(await pending()).changes;
    if(!changes || Object.keys(changes).some(k=>k!=='wireless') ||
      !(changes.wireless||[]).every(row=>owned.some(v=>JSON.stringify(v)===JSON.stringify(row)))) throw new Error('conflict');
    owned=changes.wireless||[];
    deadline=Date.now()+93000;
    const rc=await uci.callApply(90,true);if(rc!==0)throw new Error('apply');
    const end=Date.now()+65000;
    await delay(8000);
    while(Date.now()<end){
     const active=await live().catch(()=>null);
     if(active && active.ssid===r.ssid && Number(active.channel)===r.channel &&
       active.separate){
      if(await uci.callConfirm()!==0)throw new Error('confirm');confirmed=true;
      summary.textContent='Подключено к '+active.ssid+' · '+active.ip;
      msg.textContent='Адрес получен. Проверьте интернет и VPN в Kolynchek VPN. Для следующей смены обновите страницу.';
      form.hidden=true;
      refresh.replaceWith(btn('Обновить страницу',()=>location.reload()));return;
     }
     await delay(2500);
    }
    throw new Error('timeout');
   }catch(e){
    key.value='';
    if(!staged || confirmed){msg.textContent='Не удалось проверить настройки. Обновите страницу.';return}
    msg.textContent='Восстанавливаю прежний профиль Wi-Fi…';
    if(deadline && !confirmed){
     const done=await rollback().then(code=>code===0).catch(()=>false);
     if(!done && Date.now()<deadline)await delay(deadline-Date.now());
    }
    const clean=await clearAttempt(owned);
    msg.textContent=clean?'Подключение не подтверждено. Черновика Wi-Fi нет. Проверьте прежнюю сеть и пароль.':
      'Проверьте изменения LuCI. Не применяйте неподтверждённый профиль. Посторонние изменения не удалены.';
    try{
     const active=await live();
     summary.textContent=active?'Подключено к '+active.ssid+' · '+active.ip:'Проверяем прежнюю сеть. Обновите страницу через несколько секунд.';
    }catch(_){summary.textContent='Обновите страницу для проверки связи.'}
   }finally{lock(false)}
  }
  form.append(list,E('p',{},[key]),connect);form.hidden=true;
  return E('div',{style:'max-width:620px;margin:auto'},[
   E('h2',{},'Сменить Wi-Fi'),summary,
   E('p',{},'Меняется только источник интернета. Имена и пароли сетей Cudy, VPN и Kill Switch сохраняются.'),
   E('p',{},'Лучше подключиться кабелем LAN. По Wi-Fi оставайтесь в сети Cudy и не закрывайте страницу.'),
   refresh,msg,form,E('hr'),E('a',{href:L.url('admin/network/beryl')},'Проверить Kolynchek VPN'),
   E('p',{},'Сети с авторизацией через сайт могут требовать дополнительных действий. Получение адреса не гарантирует доступ в интернет.')
  ]);
 }
});
BERYL_FILE
case "$(uname -m)" in
 aarch64|arm64)
  python3 - "$W/root/usr/libexec/beryl-core" <<'CORE_PY'
import sys,base64,gzip,hashlib,pathlib
data=gzip.decompress(base64.b64decode('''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
jx+0uXiFL136/NFyheAFo1XUM3wCudPHj7RFFZ7HU53+sNPwmlW3lmvY71e8zmCbCpbrG1laOkPn
1S7V1RmOxtOuucEQzkhX0B8K5cPn17aw8Bqh0kHVxwuKxDqcvvPa5VCkzDwFfhe5dHbwrSV8nkbP
2O9rizWWtjQU7AxAIFDuzkBAE5T4bVAYR2EAwNMzRk/6JDjf0BP0t3GhiZYAyfr0ltM4aWzl0led
/OF2DCW0w04f3/jS5g96no7ss8Kohk9KNJ/QdpGVl2NgHHQGcnc1c4Y6lebjfp/arE+86fNKHn45
tm4f26elOn2dgYqKuFCRrQNKuB0jVGOGTx95OxyOIkexo8RR6tjj2OvY5yhz7C9yFBUVFReVFJUW
7SnaiwFVWdH+YkdxUXFxcUlxafGe4r3F+4rLiveXOEqKSopLSkpKS/aU7C3ZV1JWsr/UUVpUWlxa
Ulpauqd0b+m+0rLS/Xsce4r2FO8p2VO6Z8+evXv27Snbs3+vY2/R3uK9JXtL9+7Zu3fvvr1le/fv
c+wr2le8r2Qfxmz79u7bt69s3/4yR1lRWXFZSVlp2Z6yvWX7ysrK9u9HEfcj+/1Iej+i7ccl9v/z
h97wR3jNz+LnsyT+iYvNp2ygP/iklttzlm/LbDmv9dG4GxAxVydf2dZWeIIqX7l3QyS1/VdOLV7I
rw12eUT+/kKRyGFSKC2pmdVmzAgfXNucu3Zzc/59Ocq+8O7mg3N5MwffNaRU5H105sjQN5urff+t
PDj1m5kH9yVtOf6Bbc63VG/f8vwLO5zP9xW+9Pwjpa88/+sjW975wFHnO8n50jup/ZV37n+SvVDZ
seWF7/SyP3rPi87eW3+95V27Pvm2d83/jfNP6MpL76bJV9499lX24tF/db74sW843zv5Tef7e7/9
0vvpP159f993X/nA1A32oadmX/kQ3XrbR779i7d9ovG/X3qZ6LufnPno4bHNl1vGXv7qR8Ze/eF3
x5748dZP0+2WT2/677d/mugvPv3g6i9++unS//w0TW37TOX8kc/8dsEFuvQZeEP0DkmhF03N9Pjq
QcpYp2y2Ks2bf5Kn7L7PMbjb/9HmPGF4Jm/Tr2fy6bfK3g8tNO/9DXt1L7Ns2ZeT+uq+T6Q59xfa
X93/s01bHqwsffXUJueW07eefOn0Cf+WRz545aVH6GsvPbrz668+St92NtLMlre8/N2XHpu94Xxi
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
6N89CfpHucL0LVMef+3QuWh82Vs6xPblLn1VSLbB5yRmLvrIufjaxBoHwRa1rlF9eam0r45oJ9l/
TxfZ1PH3RFGM940ftftoX6NuGMjvzJoBes3nMjt35BbYvvfeKc/DMkfv3vou+mWXeqMD3z1FdzNa
6c6ogQ0kW5Ihs0ifdsHmItlJdRENG6Arpt7JcxB57hzlNM+7mjXuiDnD5qbb7JE1wDqijWHwVXnb
udDPkBv9aO3dzvdmkY6ewZTO8lF1TWXQK6QTlj/wKPwWVkpnmbt61f3A96J1VxkS3Q/W3CT2RKTz
HGa6L43WX5bdQn1Oh9+r8Du8SCZYr1nVtN4g7pmg9cQv5boi1ec9r/O6CX+U8ydkW/z9V2Svnp/d
685dI52RT2c7GngO9af3t/vKjFmdLeQn/0v1+Szkx2fyM2np3EvCtZNlUr9G0rv9aJPw/PUd8j6v
JOaam8L5hs9doWJtIPuDzlQnPbkRssqB+mkOPzSzjUehU2jPx3oL2TInVtKdMOH5o/qp7k9l3TR/
F67qNX+VURy3yPlrN4v9deTbkO1Ed87Q3iov5nIuxZUV684yhXUWX6PBF7E21Bmy+Fm6I24Ra5pB
vm86oyEZ46a+FylZDbTPu/CaXzdtl2u/Ydvp/OzyiP30Ya++PXBjTN963w9nfKrpq5g51OQcEj7p
7twjEnaK5xrFx3dELo6Bx3XCMUKinX/dLeKEZHd8Qnvo350cyg2pJ+l+2do0tZTOvw7L6UfTmOcx
6WeHy0FGuAT+0/1X/DAat0t0txaXvyh3y136qsPo5y7IKWoD9DQytp2Zso3pl/Qx1CaVpZgdtRGO
2xmvY4005rdQB7uYNI50EXBd+s8E9+RRforTxD5YbmAb6d6w4hO/2Ef4oDzlTfLesEf4vWF2f4k8
66k5cm8Y5MIocW9YorWCbU/aI3eCnaL4cYK73IpS1VChSdjDRKMM+BkInz65CjAT4/FgWgfP+AAy
MT+KB4pHS59m3KPTmY9sFKPIL1g5J4auYtfez37CfKflGrK2Zhffq9Y63i7uRb/ObiO/mu4tf+ak
iFv2ttPfu1rY5/VGemaCD3L8BxVt2nc0PTOsp++7U88Mvx+hid/b8LtA/q7Gb6f8vRS/h+K3uEs1
i+jNHq6X08PSNE9Hpc3zYbMoX4nyaSgf3FbiIZ7ma6fl1pFT/7lw3025amlhi9UvbK3yHmvegrYy
/KuulvdBjNCmzfy8O9OAJ+2RHn8zs7dQXGB5Cc+vJjwsv0PP7PEOvtXSO4TebHl+1yieh52uTXsc
78LfnMpnPsoZXIR3waX9PC+vwPOgGlqEdg9UMg+PvY9gPjo/ue8+KoPxbRvsMYzXpg2+mWIdyf5B
v5zRdfQU/NY7JhbxPePnWIj3n8ZcafUYvqtNs6FstUGb9n4t2jaaPiB5RGWMePdXvKMzNIm2e5+j
SWUqUaYdZQLgZ6be6IEuSfvpXdG/6/B3Df7msdY/s5pj0C0cp1dUtFn72tNynWoNzwEyqqXrjd/v
ovMS6e9Tfy8PHd0H+QR/gd8LcMVUX7aSCX89k//tW/r9ruOgrZFzryu5O4l53jQO6OL3ziY4W5Pn
lWeoJTebldtuaWe3zTjMauYtyk6Td28LW21bf88Vb8JmB07IVul6EjQCefznzXRulZXbcSdr8A54
CxoHj+zYRvssy0MdSeWhR0uZvRV0UAs8BJNUD9MMnpyY39c+KGjyOqLH3MmhZMzf0W1iPUYz5H5M
93JT7OX6o92ZQR12Mdp76G1BG7NOptuof39V2IabnAP5nvPkAekN9O4L+ADHr1dDTUpyw01K8k6O
pzsqQjuHglZ/sfMl3ZjCcUW2Au2/o9/hmKRYU2bQP4pfxshCx5KUUHh9jcvx2xW+JjwtmTWW0/6l
HDbfaSsP0RnepO+2XdRPHLior6jWjJ4KR7aHx8KCA7kdalQFb88qY40l32GNJGPCOfb0/kKZgN+D
J+kahn+92x3z79p1XOep0Hq2e1jWOwnP7Nh2h4p2/ynhN8a0q2/LgRxlkbZPLU3xnD6Y5jnzQwO/
Y+SM3FdyrtroC80z+aC/uA1E8jq/gDWmoJ/Ux45k5roT/T1P5xTATwtVK56s9HLu05P/TOW9BlqX
gg4ysWL6+8sioRO/C7vAJuvxwhc/CB40qNpeyjOgcndZqc1B/HdTEms0y7LqJd114Go1dBjvD42j
GEmmPx02MceJezTHiVeOWSmjOnr2I3hBH3PSKuoql3slLz2m+k7dXu4788MK37nqSowZPs22HM4n
R1D2dbIVZD/baS7wjdN7A50TsoHONiZ7mNpYUiZ8uoM38va/tV76luwcnlvi2W2jetJ5Pen+h2X/
P0A960XMVbQZGMvbPBihnz9H51DmA7fKsVXJO3nnWcW+H/pdBrx3fNKcDRnVRv0iXdtgYHaqk/K0
yGYhPFJfnMHB/F5xkvu3lIl9kq+gP5R3dTxCRyk96YjbzcIW4jmxoKcwDb2Qzxobw32zwd8CrZxr
VTwh+I5d2wyeYu7vpvtbJH0EB7IxL2cxF63bQO6nEexNM40lk9edAZpQs1hxrazTibk8XKmGNsGP
fOeSvnFpPzV0iGgWtHI36l5C9w0y1tlO551ijsrT67LJNveyso8PAD+oo0bl+65hr4Gu54b7mspc
dZTvjHqAv84O2IaEr6gsKPQQviqCUb4Mz2O3oAP/DDxHX0nrHYP8HfzOnXRO614ag5EVHzBO8v0N
9XVAtt1dafIwZmjIhW9z99IXmybLfjhCot1D4JPPmyeL+4XRbgf6cBh9c3r7eg6CH7J529n+/bzt
bL+K55vSX737zt22L/D72vDYUpjravlbSSI/K4PTCeGrfxL//jI0nBKhYaJNp9vhiaXfgBy388b/
rA4aC6/Hkc7rCdPdH24UdNcfz0fITo0t687lZcPjbZXjNeEZO19VX+quRnx7ADSmSDoqNJOcjNJV
Af7+MkngIXhO4JnaOXS1kCucHzSn5+AP1QivP3mjjN/cwBpf69m3PU7HUN63TCbOlVl8o7D3/omy
a1B2L9p6U8qU4GnRHn1H3zu9OT1w+ZDE5f/i29/g221JUf6meaK421/kO43OOwc98HoCNi4rKP4s
5AfeaSkRmUXfHgnzsbFPHB8TDxPf3o3yHVIfCP1g5HrhnNHkDx1UPBcWmH3/k8caL25TPCpk/wWj
UfDyOMb7/0qh4OdXLERfg3g9wy2s0ZHBilfIfreDDok/DwNHxLOcP+meMpkXD709clm4LOq508qK
u24WvN51Ud/4uISV9xf19K6DGUUdnMf7Ch539mGuh+V3AeJp9D1CW6zMk8XEPV99bxR3iv34BjEP
i+R4fg9+dMvv6XzMuP4bo/1X8UzEAxcWTPQB94IP0P5BY9ZI6gPNoVNL8pjQh0N8L6bJ34n2D41W
+e+b8TurSx+jyvbZpbBeIvq5ms8xnUtxEDY/3R8Xljf1lF/E5c1k36ckbyAvs2LkTdbSl5quCNPS
KZ3OeAUus/yHX5rC5c3BMpXLG8KNM2imc3z979wg8DMcz+eknMkq3m0jWyMr3L8uQePh8VFfOU+5
+0Zk5esSv3Y8N9JaR3hODVG5dBx8Oo94TeDKH5mvQHoPXHljcMXw+zH5TXR+UyPz+4Ls/9nxpFtE
O3vQzm0Uz7bI/p/k+BX8GUyL8FC47/Wy74dRx7IYWcDn0WvtIdMW3SBk2t9QdkGE/9J78R/zkz7e
YOlpD45BHVVG5jqzTewD+ztjjdUpaigfvvcsuSeHdHhHfrKnD/z8bdRnbjcWwV4dHGM32v133CDk
12b045mRJA/Jvsvg36Z0i9wJesfjlhd22ajsTfKbl/HNfh4LaON97miN2rBXm3meWPGpXDWkSfxR
HGOBwu9rLs29aKxpkbaJsEHe4/7+T2VZ2CaudKbt7Q0XOE0X86eZPLF2V4Hs17LxYh5iv6O6wvNx
MNa+YeM84e/t8vuf4vtT5/VNwYh9FT++cybB/6cy1dACQ3PTZNnvFhY/poTtOkoi7Z4dL9q9I0G/
L2PfjSQZfAayuSiMW4VsJMrFsY8M10Eyhmw7yDy7sBkySCaNJPxRH/geRNgCA3k/Bvo/HC/2yxeP
JzpIXNdho8g5JR16APjg/YIfTv1ywT8wx+CB8iSCmdFYTnjuDmbG6FP16gjvb5TjzyD89/r2cnbu
MbP0QRiN3+4P95f6R9+2GaN27UF5z3t47OWv7raF+fGF8YIfz14vfKfYesQeg23rf4e6mIn5DKmK
z2Q3+Cw5Rp+1wORLudLsSx1j8fUbn+SzTbD60m5J9tldKb6B9/TxZc1K9WU/2NeX80g/39CFjK/9
KItZaKjGQrn1LMRMAx4ypKY9ZLKnP2TJsT9kLch4KOXKgQ+ljsl8qN/4rIdsEwY9lHZL9kN21+CH
Bt6T81DWrCEPZT849KGcR3IfGsqUS7km5RJ87L2Eow17rv/oBOVKDFQXMQMrZv3UtgB4kKWpiyiP
2wbddIKxjXRfH5vp6Bh15yjT15QbwPrz3IAtewZ/VDuB8ipyuW8cxruTKbeVLYYt/qSIYbC3p5bS
M/x+Lmjv0mNbfJAzZL9soDkKYH6r3XaPM1DmYYFxnrzsumnPw6ZXdjkbHCvUS5f5fk+P7yGrwt9v
xfdLI98z/r0hMLV0NY0PstWQSusdNDfleCp4VuBpwLMST6OPOdSQwyFiQGjTV7ZYwX8D/ht9ZfJ9
xA8HPaerzMNWTCmlOxe4DxmTd71pOLOvhVylcytAWyto3Fupv94xwgdwDyMZuyHWB7h0vaDtH+F5
bRGdQS78/vD31C59S21Xu8d7tkpcVLAMXkfYz++U9dyCp+O/qUf7To96PpP1XIdnv39XDyulejaI
/ozqUc97sp5CPC8WxtWzp0c9weuonhO8HjWtRz2bZD0D8Tweqectnjf7zjBmi8ZHFP8p2J4Kvg3L
wDy6n42Z+dk2A5fDNpExpktEL5g3N2NjDuaroUp+dooyMirPxBoB8bjKxHkkpO8oNhyU8ZM8027b
zPF8TTBEccePDWznowaerxlXT56VDSBbbwZj82gtBTRWA96cRvs1ON1tBg9lNmeXLWc1zN6c7db1
Ymc9u61sId6vkryFf2UaqynIKr+O9vgZlkdoFu8qxLt6+Q710BkrZY/IJ+qhc/GpHYq3lz3Mauhs
OgZaNnzq5HFCwzPiW8Ni+XQY2vhTC/PAFs4DsK9WOTGesnqlhsbCY93f220Lx+Tdjbtt7M6qheiP
zbHe0cBY7scBOlPakc/tWOJfFhgW/r2BBfOivwNFMe9Lo+XhW0V+B1lMeXv0t5ob/e2NaYv1D/8+
wQKG6HtvTB8CMW25M6LlgzG/A2kxZUZG33vTovU4smL6PDhmvN+JltHyo986bNEy6phoGXd+zO9R
MeVTYvqfFP3tGBPTVgx+1Bg8qCNjcFgSMxZnTPlRMXiL6Y8jBrcsZoyB62PqHB0z9ti+xeAqkBFT
/zUx81Ua04dB0fJaDM6DMX0LxLSlZsTgNmYeAyUx9RfF4C3mWy+LtsVi5iIQ05bbHEMPsbTUPwYn
xTFjHx3zPgb/XtGfMB8fgEwJ8zKDbIrlZc6rJAsMPXmYchSIhzXJw1PwtwE8rH5axXmY1Yt62GL5
fEY+HRVtbtJXB4MmFXwdhK/L32tqD96eCbs+LKfdqSyN8jvpfXUOSxsBuarCj10OH5rWGd0ZzPUU
fI3cVFZDPtgBY5JfnaBuzmMsVGXNSStT0U+UnUp9DbAahc4bZaaGWZlso7F/ybiJsDfWoWwkp1OH
vyp1A+mCasdwoTOhD0hHTIe/qqayMbkmsa9RZ4ZOdyZzfY52t9vVEjZIXbndXjJ2BrN0egfSnka1
9HMr8yQPWrSPsWT/0fSSsfvxTQD9PmoFLJVg8znMmi6+C9oBSwXMRrB5HFaYJmCMYDbA7ASbxWFT
BgiYIx0wO2BZBLuXw+bYBExNAywLsByCTeew5f0FzA2cHM0BzEGwWzlsfT8B04Drow7ACgg2hcO2
95XjA16PFqilFkVdmYxxlymWTotSvo9yZxmz+D8vZJ45qbL9fswVg9cN1YEkgVfoa27PMG5zb4jo
/1Kp//HsNwI29JXQGcnMlUz7S0exmg74unyu69Wu2LluP6Gj7aSGym/KxtLceuXcMiZoLLcA9cDP
yy0UZXkdBdpCqoNidz6iE6bUBJLwVJWalq91V0966N+DHujcH+Kjqq96l7umR7nt3E+ltlTe1l34
m2gmmeI+sI+pDJ9D0PJfQUdTgE+rc0dT0RA2gDGrf6ReNq7sEqu5SclOMzBt5YTP1J9PdexoSsZ8
OAZoTWT7DUe9leF2JmicB+jOBap72yV9FcGvF35/uJ97qpki48LDPM1R2AY+BjWrxxhWybr+51KY
P6P+zofwYU7B5lj22oxSYfdQrqrBv7YPGwM5skH5/YxSJYkVtxpErlbLW7rtPqsa2sKUzjorc9Va
2DUa5qU2hV0T7IPn40qNlZ5v0nxp02alqT+nfYfuJ9htuZBBRSnMVZ0q6mr/TLfVoh46j7R2CauZ
lV1+HZ0BV/s4/a64jqFs7dOoh56PwgYBHdX+HDZNiqif/z2f1azH35sqmKflbwv4mfLh+gMfU/2s
swX9a3kadAr7iuymWL9T+o8r4EOPPCT3cxHuOE1royK+dH6p8KXrS1hjGBflr0dxEThHd0Gm01kj
for587gfxhIuW7VXt1G/aLzermhZN8pS/POz8L0cu3bZBg8Xe7K3Umw0qZmvI2iv5ZaW/z639Ld0
L8o1S9N6jyE8Zsf7YszKJd3V8oQa2obyLY+LM4VbnkVf6ZlX0VYn5Tm17c0ztHWABjYTbIkaov0r
X1+knPvN/5ZOlvWN0onTxIpb5Hir/bptGMeNkefqEJ24LYJOAn0FnRxNvTydJAOWb5N49gs6KbcJ
OunoS3JKm/bG0ywUxcP2y84lX6/cussWnssNJWIuB+AZ7u/BNdH+Uo5V77nUksQYqHz5Bd2VVyC+
8z6r22YQviEnvVunlqpWVuxdLfzGA88Zud944DkT9xsPPGfmfuOB5yw+79jyULCMhfLkvLnbRT3l
oOU1mLd0xlbQOiThYCvt11jdz1MB/cfnFrhZ/QQLLcC7WpbeWQU+IFzkjRExB/JNyO/oSevbo/uZ
2nbZlgy7PI09G0dj4tvwfAR+K2isHTLvjSd685Qoq+tGn66b8N+M/xafjrFSnmOYt1XaK0K8bRa8
7bAI3nabBE0wi+DtQovgbT7ffxvdVc/l5EB/LP8kal+svWT4CQ+HQKs0by/jWx5f4mu24lt6T+sr
dN5+uDy9a+IxOrS5hIVmh38/y0Kz8Dtcd/h7wstvw2UeZ6Efhn+Dr+7E76su9pS7FDP6iM6kkPEm
L3jqNM/t4ry0goGXAuClKkmb2mO6jeiN6MMJfLhBZ5qFFS8Anbktqg+/fW5LOZ4KnhV4GvCsxNPo
c+epIS2Pheg8Yn7Ow7VL04LpWjbHV3rPfCjm22W7WBChixU8bxHjaAFdqKAL7YI+xqGwEwfkGgTJ
SBFnHxNZy/1snIh3XYdnpP8/jfbfcZ6fjcvzjgnX1C/Kd21+nPmob82PK77mxw34b/Q150n+Tu8d
r/uTwCPkUAI8jgTuxsD5XhH4w4xSrzmKx8AC3eYslOus0F3ulVNKF4C2MKZILMaVxxrdPWhf5L6V
XdBXBbv1jTR+6NkV3BbqGZdZQTYQ5YiHYzO/GidsoXNjWeNO4PVjeXZl4Le7bKslnmn/BfHfauC4
/Q+5pZA9G6mOcWgnHFMNpgkZ1j47KsNq5VkoQdRN41aJdjBeB8ZO5WUsG3ZZ/4gOmy+/2Tc2OjeO
ebqNcr/DeHGfE/PjwNwkwgPv/6pdtvmy/2EaCaDvRCeOi3ox1dfK4/dv8nmi8XwSM0+HpA45zXNB
DH5a8ytIjtJ+MIb2vfN1W8EoNdRMa62g/bC8DK4S8rIF87jgacp9V7j9+ath4n6+2L6f42fciPuA
D14BftX1jbGxmK0/22XTgZsOyFviWyq/wKDs3GeI1S/ie5p/Ge/uEfNteX2XLbwemzVOrMcuisGz
+8HoOIIhykcR+qlDxoQ1qWeo34w1ZyfqOx93wy5begIe7ZA8+iqdlS9omceeCN9tCfKBPpRn4miY
CzonJ4x7ryFG7twOfrlS8gtkvfvdqaViDSG6R9H95C7b1/nx/amT/fFeisoMjqeKXbbYtZXdYwVN
XhWDq8Ct0XbdF6P0SHfYxbYfG1fdh7bdNBYmxkJ2NY2nx37KJbtsbyfoa5Xsa+z+yx74Ctfv71X/
mp71B6btsv0+Uf1+1L8mcf1B0H8FU3aG52VGKvvGyn0Z1plO3yaJHKLYcecxtXQG/Fiya0fCTy2E
vzkMfucBo9VfBN90Ql+Wdp+blTbD/6Yc7UL8b4bP7biKuXbQb/jcTvicI0xqm2EA80xIzklrhg/m
yIK/DX+zmfxtwI8wpaHuKrZxZGbJuNnkk1wy1pjh8yjwZe9bznyjRU5Nj745uNxS/FweBq6TuQba
tPB83ybn+7VikcMU/63YsxvRLdrIiPyqkN+2Jvi2GX5mYDhzzYXv0Qw/0wkbyeBknhGq2kU+3Bpd
H9MMnFUBnquABwczVwH88Tz4409mqSsPnSsbmwv/3oH3JrNaakhmnmVZi/YdYWa/ScLUbMCSAetL
sPkcVnBWwNyDAOsL2ACCzeOwCWcETANeTQMAyyDYLA6bdVrAvJmAZQA2iGD3clj9KQELDARsEGBD
CDadw9acFLBgBmBDAHMS7FYOe/sbAWMEcwI2jGBTOOzQCTk+zJ1pmFq6hKkrl2HcW/BuCRO+/xFm
8BuKmKf+a9k+aEHqO/IrV8T6/vvgZzXDJ3eg/82FYs//CKu2KC+LeR4Evmd9Jfg+soYRE495m+6Y
orOr4a9TDKaZ/HXYgz3LR/31zdQWfPUg+kPnPQ0HfR8CnewHfdOdXlPwfz/oO4C65sLn2k/0Dbmx
bIK6mes40HcuxZOAz8L+zKVe0IsPGE3+Y8fKxq4FbX0XdR7BczJ/Whv8R8vGXsTvSbALqJ1l9WoX
3fm2HzRGMR7yYfeDxijHnO7I3E+8CJ+O2zewxZ+wqyXvALeTLpaNJXmvQUdNAp9OsDLPe6CptSzJ
f/8FwrGp0wt+nEQ8m0qw+Rz2xHnxHd2VMwl8PcFGsHkc9ruQ+C4Iu3kS6HeCnWCzOOzdLvEdI5gd
sCyC3cthn58T38E+cE3KAiyHYNM5zCJhsCFck3IAcxDsVg4bflbA6HzASQ7ACgg2hcMmnREwiidO
KlBL3wZNvYdx63j3NmjK+ZXuWstM/gmFzPP5KVG27kvdtTikr9pfIOJ+SfwcAtQPnC4H3iyD1JXv
Ot5rOpLDBqxlFn+hXjbOqmSn6RcZrXmsNH2m/pwB7mXMb7Yta3qK8E/09wXmu0BbSPkRuQGxrxy2
wca1kGH0bgetNYDeghRzBL15UZ5s81zQVfvx3rQXjQEN4ndOatPQz72cfwRuS97GOOsd7zStRT+P
YIzD0c93WXbaFvTThH6+/an6c4IfAuxJ25NN67r1zBjbcU9sjEbG0FaEY2hWId/8c8ewxhtgj44w
aVxO/wp1jLCqnMeex++1zNDwPYxhWYG6kGh32QRt80Q90s4GbqPGxInojrqrQ+TXt0XsZ/Lj2Sh1
kQb7i/KuyKf/I/TwZPjCOsvsbAXtrklRQ7SfLH88S7MkadOWBJmncLy6sgM89K619SXaV+jEu/3w
0R2g53ymttWSrAV/kE+dZ1dDhw3mhlb0V4d/HRw18fxS8DvpOzvqoX2X78IPGHPiF/saYXelo42D
Fm1llv830xpP/mJfKB++bj/vS41blQ9ClYrnxWd/P/8dK/NRu82GdE7T1Me6OQs217P0hgUH2Adl
LGueE+0HBqo+yousQz+WoB8dBqWhxWrw5aEvjm59Fc+Ro/wmtE/xObIPHdKf5HlU+bAXrYq0AUXu
BL0nOzH2XWz5UK/8DrG+aPRH858NMseN8Ry4z2ArOLYN9fx4EmvUYH9txvy9if+mn00K3b5gEmzG
9M4DoNs6jXlW3cl8VPaF7ys+5WeW0Hh8A5wX9879CveLaIFkN9FXhaPYI3JvizzhNsK+yjx5buKu
0awxtt1qyFEvylEenrJwUqhjHOO28eLuic//5uCifUFjjv8K2Dwd41Tuc1zAmPbcKP7m9vviwTZu
x/H8FcU/FGVnGdMbUOeexcacBhrT4IWWEI3pngWWEOWs0RjD4zPR+EJcl+xZLdZ4o+NwGyLr4NeP
iea49MbDqtHMTvNB7RuDzdPKYcscqlVfq8xibTMWG3wz3GzRjFHGhUboi1rIIlpTyYfd4BhFd0ga
G/L7sY1G0HR+X1acAplbuWhoGtG30pfyC/7iM9lFvooRMndbDhtzEHzBbeMctSSo68WzTcyjM3Nn
8EbmmgM94IYeIDm3vk/J2C2kM+g9dIA7Vaw3vEux+hQBU28ADDrAbRPrDQQ7mixg7vGAoT9uu1hv
IJhVwrTrAUN/3JAVxkGzADP6C60C5r2OuQ4CFgRsDvTDu8zqr0wSsEApYNAPwRyCTeewaouABUsA
g34IOgh2K4ctNQsYIxj0Q7CAYFM4rNUkxzcOMOgHN/TDHMhNsr/c0uZ4F3I8CP1QaZTtF3ObYw+P
fWOuV8tcPrI9yO5oofysmPyHP48W8z4Uz5MO2N5k52u7+Hqyl6+z5ct1M5HLQvomGb8nFbI2A9+P
afTnYm406j/tpeqlg4oUi/9od1QHWaQOIvhwwHbYnmqaeiXoyMx43tn9+H5/l/GbwjLoie2sVIOt
nntUqVFhj7bAzi9/hpHs2Bu2W2vRNuF8DsolSbrYnk64SOpkpYJekmLo4miagDlKBM0kgS4Ypwvm
t0qYCny7QTOzAbNmzeNz4RggYO6xgIFmZtsJNovDVJuAacC9G3QxO4tggi7c/QXMOwYw0MXsHIIJ
utD6CVhgNGCgi9kOggm68PYVsOC1gIEuZhcQTNBFIFWOj2CgiyTQhZXTRVJnUoQukvyzQRfuPrL9
Uf8dXYyTdPHitazxQQflxpv8QyGXKb7rHkXrfkb/e/ZAyTprF+q3dAauZq7ZpkDp/ZiDJPnOQe+s
eAf8z04S7zT4ULNT8Y5sMkvX2P3E19/BOxveAacj5DuV3tnxDrh80iy+9V6Jd1l4BxweMYlyjN7l
4B1wN9kkyrmvwDsH3gFn64yyfyPxDrg6Cjx9zghXFn4P1f3A0ZOGElF/0X+Ho6+uFTi6Fc98jqMk
P+WlHjRa/Kmg85GcV5g9N0epofWt3FFKDeXCgEZK1Fmgbcg39zF9DLenYMvtoPNib1H4ujPRPOXO
3fQ2K+VnKliVmjrAb9rFSunMzdwpSo2Cv3ld8FVpj/NNe1gp2fc3BVgpnaF8DHN0Be0zm8NKHYpy
s/ogK3XD9j9iTPbT2jK1WdhPrCc7hsg1RrL9+xEe1LZqzMf9sP33w/Z3D6azwMCTkOHzWMk41cZC
e7ie5uvS/NwTjbHig6jbDXuf95HWiuEvbmHJnd4ckg/JfuLvANn2l8rGEu+SHzkc/mJ+srDtGdn2
sPuJzhjB4C9Cb3DbnmBPXBAwB3zJ4fAX8wcI255gvzsvYCp8yeHwF/MzhG1PsHdDoj3Ic9dw+Iv5
g4RtT7DPuwRMg/8zHP5i/hBh2xPMImG0pj0c/mK+U9j2BBt+TrRHa9rD4S/mDxO2PcEmnRUw8neG
w18ku34bI9veyOkuH37i51ym4Pv0/47uvi/p7tVrWOOyXLFGHMCcTZVrxMFTeo/6tspYAPmQZC/3
rm+8rO+3qK+G6oNvQXvwjXKNlssh1P855m57Fq3PbmuqzhHrs2S310Kuk+1ONvtSwIzQlW6b1kT8
8DDRAfyLugvUJ21RdSrPYcrcHxD+C/Xx7rP6qnB/W9G3yPhZacLx22R/a9DfiejvU+SzwjchX3A/
eMnZdbnx9084/ovXiPruxfMa1LcfPo1y9nJ1XJOwjk5Zxy14OlBHr29XiPEoHvIjen/7D/ntDXgO
yKUcu+SGPofLxhZxX0TjfDiU/1Y5/gYT311M8g8SvkoEb5E+wjdK1Metsp18PM8NpVxeFjp2Jor7
/6Svr8o60vD8fGh0nP/JvK2W3xrx/ATfUntUhs6WrFatHopVMa/TM/NqyulkoS+HhvMN/+Srz2Fp
PXMNFe4PdMAOJZ+LYuTnIO9emKRu3mJQ+D7zHxjYxjqD2tZhYGPqKpw7641szAEZIw1W7LLR+RTk
s/eMFYs4/U8r1K5HrmWejG59E7eD1GJPonL8XEwtIyGMzgAaTTkDl/RNR2eqpU+mMc8mA50PlOSH
7ZtWBhnssJENKu4QCECvPtVf3iOAdyYZfzFABs+ADIZt6LLmMteS/qx4SkHJuLJw/EbeQaBB3x4L
30MAflXwPeU5HX5XLd0/kIUm5rPiTYb0nXXw6Ymv901nvq1piq89jfF17TLIEQa9+1QK6oAcKYfN
pUCWUx0Uv2nR9TF070FdH37fQKf7Oso7Yv6JkAstkAv3lVPOS0anF3aXAXaXGbbAJMh0J7P4l1wF
WWeArQa7ywC7y5xKsPkctvo7AhaE3WWA3WW2EWweh229UsAYwWB3me0Em8VhB64QMAdsMgPsLnMW
we7lMIOEqbDJDLC7zDkEm85heSMFzA2bzAC7y+wg2K0cVlEkYBpsMgPsLnMBwaZw2MxCAfPC7jLA
lpgIeT4J4yY7ZCLsrnL4M05m9jPYFKtTS8YRbloIr5R7Az1QVihsXKVAW0gwWiNVDLR2luQ3Ac9P
yDlQHczlSxVzQDEy4rHImllMHNAF24LmQ9EpHyuD21EHYAdrA5lnAvpV8RV0EObJQe8xH1o280zE
fNSjjzO/FDAV9tMBzEcwlWDzOWzJFwJGdtQBzEfQRrB5HLa6U8A02FMHMB/Qb4DN4rCtxwWM7KgD
0j+aiPkg2IFjAhYoBEz6RxMxHwQzSFhwBGDSP5qI+SBY3lEBYwST/tFEzAfBKo7I8Q0HDPOhYj4m
8pgsxiXt4HrpHx04LNsvYBF8kryKjcmSnArLLJJTj44S8uqTq1njy0NYY5nUixTPMpFepLECDxbQ
/1bCt4xn1TNDj3iWQcazCL4EsAm2+qY+NNegB+c3uusQ0xbR3FjwbgbpRfT7hdP6qqf4mT9KDfrv
mgG91v41p4UNUtaviI3xfkDfQm+1fNW7TDQWR3F8Mz/vWdtLcoX3vyC+/85v6X8eYOW2uiai3+Pd
emY9cPYv/kxqWP53EffldJXMXIdR5neybksfyVdWtCdlA9l7FWRHcV89g8dyLVI2kL1HsEnJUm5Y
AJOygew9gt1vFd9RLNciZQPZewR7IknAKJZrkbKB7D2C/c4i5YYJMCkbyN4j2LtmKTcgVy1SNpC9
R7DPTaJOiuVapGwge49gFpMcH+bMAlp8JxLLNXe+A1qs+kJ3VYBmzaDF3xlE2fbOyFxRbGYP6c0w
Ld4LPJomaJth82ceYiqnj8fxW8E7wn0D/S5QuRxZjt/H7ldLVzNDw+dGs5/WmQJ7UHdfkUNKvkdh
X2HnM9ixT0k7v/yfusvL1Db3+/oYyknNh56phZ5RUWb9AOaq/IdePBe2fgC6Y363sPXp90+6aY0U
PI2253YLuz8AGIOunNMt7P6qv+kujsdksvvN/tmggyDw8R755gYjp4NW0ME6K8U7yO63+g+S/21I
4nTQCjpYl0qw+RxmlDCig1bQwTobweZxWP4AASM6aAUdrLMTbBaHVdoEjOigFXSwTsZsCFYN35zk
JtFBK+hgnYzZEGxpP/Ed0UEr6GCdjNkQrLWvgBEdtIIO1smYDcG2pYo6iQ5aQQezGUubk4V5UJLm
zaaY/j94nqZ/Heiguo+op+7vuuvJU/oqsuNp7DyvH7LffUZ30fxze9xEdwib/RR/SeGyx8pxweDf
GYHXahlvuUkx+h3gXcZEvMUEviV5clNA3xix50nXor51mJOjvez5EdKeP4LvIStWHsL3rY6oTf8z
ac9X7eS0s0j7sz6GjVefr6HcJMguFfNOawW1TPi8tZBbbry7FeOohXxyYKy3cPoxcPr57JKeSTSo
voV6FqvPzxA27YawPRkbf3+xm5ddFGzjba50Rcvu4bIuZk3gl5xeLQ1F0EnTKL9zs05n1e4lHKyD
jqzNUmqOY+ze93XXFIy/z7BtTTOUPp3O92l+QBu0fmJintlcx5g7q+BrDz0Vn/8Z3u9Gtugm6BXv
1qGe6Sq/k6MYun6DF//zFk4KsUcm8fydPAPPg3v1cGZzdiWjfDlWM4vdfp72CS6FbTrBRDkOxs7l
wGG5VeQ75oN2KzTmoe+r0Q/aM0nt/BLtqAaRe9M7n5HwQjKF9FmF3IvvdGR5wnsKt1wl9hQ68PxY
4jGufDAjsnb8+lVi7dh+Vc84cbi921PV0N8jcfs/+poZ+yaMo0bbkqZaE3uVcETxeoqFX8D8z4S8
Oj2ZhX5gW9rUbMjoXA2aPELnx1Ubfedh13fJc1+Pwo49B9o/grIXjRY/3e9MsQu6V68DtJOuJDUA
f2M6VOfOWqPSeejJ5mzyAQ6uas7+NTM+QPdVncK3WwzpnbSn7TT6T+1QvVQn1ddySXcth83/JGx+
ejcFNjvFwAfxNfpBkT1F4X3hlx7bIW38HD/tTy49r68KXtQ3BSeroSerhZ46jHoOprK0DvS9FnKY
8lnpTNRaksOwkYqIPyCHW3K5TmxrwTcd+CZoFeutFBeYS3IbfNUOf2DFSX1VLckI2Ds+yhGGjGgf
gm9VtavF0fPbctDJs7AP82GzU6y9LofiMOmd3msgMyAjW0Db0H0r3d1lY2uBqyB8Dy/kcQvksSGL
YqUGv3ZJwBjBII9bUgk2n8O8FwWMYnxeyGPqu4HHSg3+wAUBU68CjNqyE2wWhwXPC5gbNqkX8rgl
i2D3chiTMA02qRfyuCWHYNM5zBESMC9sUi/kMY3XwGOlBr/aJWAU4/NCHrcUEGwKh7nPyfEB317I
Y/gCKxXoZvL9KA7TQjHSoSXi+0LmipE9e2Jtwz3AZS3kMMWBaiH/lDSyVbRFhC/C+/N0lv0AVjyZ
lYx9FzxD8005mYU2Od/ZkOtmMd9OvMsD7dF3x+m8I/JJmaXz4HHd9R7f65/UuQS/tffUUh36NjCI
Fc8x2HeezmO+49mK7wj8NaLNu9Em2Yi0Lkv+BcURyQe5nI3YTLFITeR2XM5G/BXKvMvMDf+Luluh
1/Pgl4T7SXKCaMlJ+eM0v7liTcoIPTITeD2YTniEbzCUufJBSw7gZha38Ux+o4R5Qa/5oCVHKsHm
c1g+dHsuaDMAGs0HLcEnBmweh1UOEDCKE+aDlhx2gs3isGqbqJPihPmgJUcWwe7lsKX9xXcUJ8wH
LTlyCDadw1r7ie8oTpgPWnI4CHYrh23rK2AUJ8wHLTkKCDaFww6myvFlAn+gJdK7JtASrXmVw+52
gpYCX5aNq7ho9BO+CG+0vk48q6WIvTi1Uq/3xH/Upxsr6axFxt9ge+/lPIj5LQCeNbTJHEJfV8C3
KYC+roeurpXr+/Wf0vr+tiYVMOqDAbKX+kE5uES35Rcp91pbGJ7TKplra5Ht0PnPeWhnAl+fDzQx
tPMuxp6HdirQTi7amYA2yCdQAQ+gHYvtCd7G3u7L62PpW0XOxcr9jtAj4PVGVzZrtJi0iPx7H/XA
D1ikZIm//4S/82Drhvs8Bn3Ogx0c/nsU3xvK/JQz+e5FA8f7X8jeIBpN7kmjrSlyDq3xNLotWdJo
UjyNHrQKGNlcvWnUaJU0ao6n0fwkASP7szeNVlokjZriabTaLGBkf/am0aUmSaOGeBptNcrxgdby
+ZohS5sF+xO8P4/WDJXPyA9hfgetGRpE2apPL++H0BnRwRM8RpjQJnsa8KWz1dIUyK0g8F570Vjj
hb1XlSriW9T/5TI+RefUJhtFfEo5qrsgh9vKP9M3BvlZIXQuhsFD+XHkWx952eL7vIyFboDOC0IG
Hnl5Ev5W+bxSjERDPT6jiJG0HOZ18XNe22WMSsE7g/R1aYyUM2qivD/YfctBB+QfmZ1bm14u2NqU
C7uvHH9T7KaC7GDoxlndZeM+4/nu6qJPRN5720cylkN3pphi6nac0yn+VEKxh7WOt5vquQ9tjvBM
s+QZrzyrmPx+JUh91hYFYvJ8hT1p8LvU/AZxLoUic0xM/F43sou6QMtkC9F5b4EzIv+CcgOOj1BD
xxnbFJvLTzoinPt6uLq89HeYE8obYip8CUXkeamQc1tMQ+dTrhzlg5kMsC3JdyE6CF5Pud0UJ9kg
5nu85+eQT5THRblglMNF5Vsy4ONdoYZeyWHp62B/9JHxhRlm9k0yylVcKt9HdZezPg2OxaaXkpmx
4Qtjsl/rx1zb+4rcM9JfRTL3rHwY7KQ51Zt1soH60v008FUKWPF3WddYqwI/k59zbu1UYR/tgLy6
STHs7AReDtHesj5sDOWTOfNBG4q9MzAO9s6c6pKrzLR+CnsHNs1+vKd4osOsll6dzDz9wP9WpZ9f
o3wzQ38eT3QkA9aXYPM5zHtBwCie6OgL2ACCzeOwwHkBo3iiYwBgGQSbxWHBkIBRPNGRAdgggt3L
YUzCKJ7oGATYEIJN5zAHbBqd+g97zTEEMCfBbuUw9ZyAkc3mcAI2jGBTOMx9VtRJNptjmFraD2Pu
Dx21X+nP7R3HVSVji4qYp9mQ3Bm8itsBKyTfb0gQC4vsS3z9Cnn+D55Hs1gjz+WDLKSz84kOWqAT
ab4wb111J/m9Fw2NMresfSDNZ+vCZ+hsc5lbNroP22hV0hsapA2jw4bRiqgO2DAZPfrVY+8h7XXQ
yYax9y5zTY9Y2HHwkVvmFmqFgsbqKYcBdtVU2S/6W8XflPNlUrS9t+KJ/i+cyZ+tm+n7B/uaXiLa
9XL/W9Sjge6OWQStdvRnrrWg+SWghy0UO4FdaMV4h/VnxXVmlZ9tTHTrZJTfQ3nvdD7eQD/Jj7+G
9FXkA3v7gW9B0y39iK7ht3TorpY08Ts4ojk7VeZOUt3HJL7JhuPtOkW7xCc+un+F8Aud97yTbar/
Wl91OIX3I7RfjpnOlOPfJYvv6L5SK/hrbTKV0xaRjJt0Sec8pKCeZkNqJ80z3Tmt2AMlzgFdoC/Y
TnhXZw6UaqinzibekXyvS8Y78E1Hf/GO9F5dX7wDfsrlO9qjVDcA78AnLf3EuwDlZ2XgHfhDwbtc
Zud7QusG4R34oqqvKEd7sOuG4B3G3Z4q3gWBkzon3oEPnPIdnbNQB/rPA/07uL3POlugc0BjHqVP
CS/jxN9FwBH5hFuI/kB3W0B/ji90F63bE36oDzvSBV5pr9UW0J76hbjXtSf9RW24a4Q/vYLzj3ZN
j/PiOkYKPqrA8wXoMpobJ3QnxVUI//T7Ef5bbaPfFFeJnS+6D3QO+jvsok7zumguxVvRtw7ot+dP
6BupjtvxdLL0hpkSpgD2+tcEUxeFwvVJeiXc0T06a0NUn9b2A/lNFXRa+lf8m7Yv5Lv2s7prwZe8
jbYjor+8j1NEf3nfJ8r6ia45fYEm6T6NtWf1Yj5/p3WeJzQL+rKO8sZPk7wydgZO6S4j7DET7LH7
5ZqRkcNMnUHIEyPsMVMqwcSaUf4pAaOzv4ywx0w2gok1o8qTAub4BjDYY5Rfdr9cM6r+RsDUE4DB
HjNlEUysGS09IWDurwGDPWaR9piT7KqvCWbp1GDnG2GPmRz0nVgz2vYV5Q3bO71fAgZ7zFRAMLFm
dPBLAQuAZoywx2bBHrsf9th+Zpo3i+yxD8nuMPE1o6VflHG6r9qnu5Z+pa+a+C99zOzw/EJOpZ/V
Nz2H99ZL/fylwtYm+tuwuteeZU9P2IZYe+5pwOg9wau1KzwET5Z0OD9y3ln0/Fk36JZiNm3bDB4R
t1H85yFb87cxT+vtLFSRpfq4rRDI97RWslB1fzW05jnWRvJO2DNm/6wkNbR2qdHDmHHnlsxkH8bb
MLGPiv5YGqrxpHxfGT/b8Ab+k52z9ocstHoGC62pZqHW2SzUMo+FvD/B/zdnlDrxTcsdLFSyQPVB
Lo8JvDGjVDOzYu8ddNdtTufpcc3ZtIekcWBz9sYkVkxjzYSsJxx4YVPSmXl1oL+yP7GaHeAnhyk7
Lc/O0nKZoSawjfxpYw37QvjVgWPMRW2qdym8nYCZUS7ligNGZSRfK2J9OW4pNn68iDUOl/dCuPf+
1RYa2GuP1xu5pS1v5pYGzuuyjhye56jcs9MWruMz1PG/ci+z48Gd/CyXmYzZVHmWC/XFfUCMuQt2
YTAoxt1szOo8sEQ9nw9e996uhkrpXg42qLMOPDuG7juQ96lc/pxDce5tZbVaehj1hs+f8L7NXFP+
V545caviSn5brh38L92RY/JnTlY3u2XMyRFkrvUfMJd7NyuuZCVjzxlUPl/u46K/kXFD1zopFkvz
wc/pGOSpxthPY+wij0gtzerDPBVXqG0t+J4tNgw+Z2ANVZ/Kue4K4y/Tz31KzRqZg6dQx59EHYuy
+sfX4fxI1OE+26sOdmWkjoWog/a6LoF/kpXJPGqvOjo+EHWop3vUAVvJHqljNuqg9d1mltMZTCf9
aYL+VEvyePypdGyzkfFzK+poXRYyL5/7oEa/Uy/hMNL1dZB5WirB5nNYebeA0bkVdZB5mo1g8zis
6pKA0bkVdZB5mp1gszis7qKA0bkVoPtSLYtg93JYywUBo/whyONSLYdg0zms/byABWFb1EHmaQ6C
3cphHSEBYwSDzNMKCDaFwxQJc9DZvJB5+VIH87MEoA9gj3naz8nv+/znNmhakdCdCwpZ42TwFuGW
8XVGk98L3FJsT/uG6jV3qvDvNeB2GXCrcNwqfu8JAXPDv9eA22WpBJvPYYGvBUyDXaMBt8tsBJvH
YcGvBIzsGw24XWYn2CwOYxJGelkDbpdlEexeDnN8KWC0Z0IDbpflEGw6h6lfCBjlb2jA7TIHwW7l
MHengDlg62jA7bICgk3hMO24HB90tgbcKhizEbgtY8bO9jO6axlwqx4TZcpFnCmhHvBJ2mS63gN/
7s9k/d16HP60TyX+Lulx+PN+IvF3UY/DX+Bjib8Lehz+gh9J/J3X4/DHJIx89974c3wo8UewXvhT
90n8wd/ujT/3Xjk+2Ddx+OsU+HN8IPGHvzdIPMHX7sHD7e9K+qU1ul483PGOpH/YOr15WJEwFfZO
bx52vi35GzZNbx4u3yb5GzZNbx6u2ir5GzZNbx6ua5f8DZumNw+3BCR/w6bpzcPtW+T4CNaLh+sO
6JyH6/4iyij4+36JJ+2LXvT0Vzm/nQnoaYec3+MJ6Gm7nN/jCejpPTm/xxLQ07tyfo8moCcJcx9J
QE/vSPr9PAE9vS3p93ACetomx3conp7KP5P0tFWUaf9Ud+WQ/7ot64MOfgYA86x5zuKjHPrWm9WQ
4W3oxHrWRfmdpDfXPDfJp70kdE3rzSxE+tYb0Mcw2pNi6KFD97BgGteh+ZCNFy/pmZtR35rrWejO
gL5RyRd3cVH9pbJuhfxN1LnmejXEmqL2hPfPov7VPetfwdQCXn8f1H/oEo+HTTPKOE+zEfb0jYpr
CeUi8/h0e5Mzhw2oZozHwMoushqKg1F8egKPT7c3lV+t0plYfmrTaFvaRH3KX2wcXG1hbYHfSP3a
Jvoy0wL9y89cdkT063MjWOPWSxTjZW1Ed7MssA0/jfIo0Wu5pOHgJ1EezQPtVTODv0rSLvskyqN5
oD2C1f1Z8u/HUR7NA+0RrOVPkn8/ivJoHmiPYO1vSf79MMqjeaA9gnW8Kfl3X5RH80B7BFMkzLs3
yqN5oD2COdsk/34Q5dE80B7ByjfL8e2J0p6B056hs+od3VUP2vOWk61h6ux4W3f9olvwqPv9XrLs
mGz/fxPIsqOy/d0JZJmEBXclkGVHJH53JZBln0v87kwgyw5L/P41gSw7JPG7I4EsOyjxuz2BLDsg
x/devCxz/knKsg5RpuUt3TVa4snxbk9ZFvidlB/vxMuy4FopP96Ol2VMwrzb4mWZY42UH1vjZZna
KuVje7wsc6+W8rE9XpZpLVI+BuJlmdcr5eOWeFkWaJbj+0u8LOt4Tcgy7X9EmSr8feyStG//1BNP
7E+y/T/F48nxlmz/rXg8qW/K9t+Mx5O7TeK3LR5P2maJ383xePL+UeL3j/F4Crwh8ftGPJ6CmyR+
34jHE5Mwx6Z4PLX4BJ4Cr4syTvzdDDy5T04pnZkH28uk7uXnaxisnrWVyR66V4rVV/q89am+6pPW
Ujf855l5Soj7Gyyzwd3PGFIeiJHPK4RMJHk4s19lyBkcFpGJNw1njb+4qGd6n1PbqCz5b87ndFek
bfbtbZMMpra1YLQ9xy9FeweMvfSNlsr1wZNo031R0IH3973oQOrU4MsJ6EDqVPZyAjqQOtXhT0AH
UpeqvgR00C7pZ30COghI+lmXgA62SPr5XQI6+Iukn7UJ6EDCgmvi6aDq15IOJC90vKi7hkh+cbf2
spHmyfZXJ7CRHpDttySwkebK9r0JbKQ5Er/eBDbSbInf5gQ2koSp/5PARrpf4ve3CWyk+yR+f5PA
Rpolx/dSPJ6cK6SNVC3KtIBe90l6cjT11FPKOin/fx2vp5y/k/L/xXg9Vb5Wyv9V8Xqqao3Ub7+K
11N1rVK/vRCvp1pWS/32Qryeam+R+q0xXk91eKV+ez5eTykS5l4Zr6c6nhB6qv1/RJkq/P2UxFNw
RU88VTXK9lfE46nuedn+c/F4alkp2382Hk/tHonfX8bjqWOFxO8z8XhSJCzQEI8n53MSv0/H46n8
WYnfp+PxVPVLOb6n4vHU8guBJ+czoowTf5eF5dOTPfkuOF3yzxPxfMckjD0Rz3eOH0j+WRbPd6pL
8k99PN+5b5f8szSe77Rpkn+WxPOd9zbJP3XxfBf4vpQPWjzfBW+V46tNIJ8eEXzn/Z6UTwt015kL
Uj49LuiJ1rTLKS9c8ogXuFwi6amSx+iN/pmSRwKLAZP0VMlj9Eb/EskjwccAk/RUyWP0Rv9qySOM
YJKeKnmM3ujfKvnA8XOdfApOT5U8Rm/0H2iW9LsIMElPlTxGb/QbJMy9EDBJT5U8Rm/050m+0X4G
mKSnSh6jN/orfivH9yhgwFMlxqyG7cN5gp4Mv5H24QO662WJJ8dPBT21AE8OfNMibTn3I4Lvlkl/
g5FvIG05bYHgu2XS3yBYh7TlvPMF3y2T/gbBFAkL1Ai+Wyb9DYI5pZ0XfFjw3TLpbxCsXNp57GHB
d8ukv0GwKmnnOX4i+G6Z9DcIViftO/XHgu+WSX+DYC2/leN7SPAdyZp8vrYG+7BK0FPVb6R9iL+r
JJ6C83rJpyo5v/MSyCe3nN8HEsinGXJ+5yaQTz+S8zsngXy6V87v7ATyScIC9yeQT/dI+r0vgXz6
oaTf+xLIp7vl+GYlkE93Svl0l5RP+DtT4sk7syc9tf+G9hsAf1VResrn9IQxvSRgrCpKT/mcnjAm
CXO4o/SUz+kJY2oSMHVGlJ7yOT1hTL8WMPePovSUz+kJY3pRwLR7o/SUz+kJc7ZKwLz3ROkpn9MT
5uxXAhb4YZSe8jk9Yc5ekOO7O4qnYRxPoJ9bBT3VNYoyHd/TXbvPi70GfN3hSbXrQEjsNaB7Djmd
WXlOaUkm+WpvJo4DnzNALrYljgMTjLUljgMTzLE5cRyYYOofE8eBCeZ+I3EcmGDaJjmPveLABPNu
TBwHJljYv4iNA4d9/7qJ0ld7TZRR8PdPjoj9BYFlIg+R9hdQTBO2/Z5WsReqx94y53mx74Du+6FY
D62fcXnyf5hrda84zzkDi+Q6lck8xHCcJ2igGI/Zn2lb1fRoSO4duKiLtaMR2sKakDhviPYo3HlE
7Hni5wy9IvJZlQu9+xjNBekKifOHaO27Z5loLsjXIXku8JkdNoqH2W1iTY7W42hdjq/HvZFbSnGw
9RdFWe30Dlsryq65mYWslynfivJrblZD2Rdk/SdF/Rf7X77+QllW+2aH7WT/xGuD82R/3Sd22I5d
psxtsoz69Q5b8DJlxqEM4WSm0iuOxyzcbxuUzxpPdol62Jei77u/pe+HZVlv5w7btsu0acf4zhlM
DQraDq+ZqYsZXzNreTjqU2rZ3KfcI9fNVji9QyM+7K/zWOMutFVpX7yvIkddWW0wNrgfVku9jI3x
3qqGmM3QwOrLfe56xUf+qvcn0XoDmaLeOn5X4cBInfWo84+os+Ki4p+xWPmmsEnQtEnStPtFvjeo
xB1D07RvMB80/WCaoaE6hq5nSbqGHPJXXq21mWz1TVqNWko0Xr3Y9BL4sVg1ibuQ11J/v1i8bxbG
j/43PP171Zfye+arq2Hc166jcx4HsbalA1goOE+MwztAjIGvewX6RMZwO8bwhJwDbf8O28zLzME6
OU6qn/o0M421uZfL9dd+MfhhgyN1j0fdP+HfGf1cv16lu+jM3zoZR+14soTHEL3f0V2KzNEYxuOo
Zr8iYYErAZM5GsN4HNXsdz4hYMErAJM5GsN4HNXsL18mYIxgMkdjGI+jmv1V9QLmGAmYzNEYxuOo
Zn/dUgFTiwCDLDXlEGw6h7UsETB3IWAyR2MYj6Oa/e11AqaNAEzmaAzjcVSzv0OT4xsOGGTpMIy5
gNE+UlOnc7DuMkGWttSKMi3ZuuuKkMAx4ZfoaY6HuapAJw7QaXj+879l/vMfFvNfloW5+ZmYm6AS
mfcVTrlOR3PzkZM1Wrt6tnf0V8xVjfa+jS/C9Tr07ig9BQ2Rereg3pPnojyx/LmePBGo/f+HJ8pj
eULyNgt1R+lWvSEyhmcxhnaMgWiVvn2RGRvYbLm+fy76zUyLGnK6B0W+0/Dd6+d6zWHD/7s5pDL5
mEd2v+TfU90x8zgk0mY12vzVuSiPqemCx5YCx1V0NsgPJX2mRfOg7uM+ltl/kOxJsq8GRPOg7uM+
ltlvlLCALZoHdR/3scz+/LsELNg/mgd1H/exzP7KOwWM9Y/mQd3HfSzM2R0C5ugn8qCIx+7jPpbZ
v3S65L++0Tyo+7iPZfa3/kDyX2o0D+o+7mOZ/dtccnx9RB7UfRjzLMljChM8tvR2UaZO73ZNk/KI
0+YTsO/Ifk/uhbMpUr5YE+BsspQv1gQ4kzBHUgKcTZLjsyTA2UQ5PnMCnE2Q4zMlwFmllC/GBDir
kPLTkABn5XJ8SjzOqs52C5ypokzHmW6XWcqJMB9ze73q8nyciIeJfzUmbDbiY8I/8fD6h0Qe1Mx+
rEj9rlyf+0cMX2oZEVpf72CNfz8bpfXghe4e+qRKjtmB9731SZ0cs3q+O06ftMixukPdcfqkvUzi
v6s7Tp903Cjxf647Tp8oEhYAPnvrE+cNEv/AbW99Uj5e0hfBeumTquvl+E53x+mTlqNi3pzXiTJO
/L3qXJTWrQ8K2V4FOVQOOVQOOTRSyiEnl0NKQwtTGuobVV9BI/M9ADnUQeccky6xsRDX3ye6XbQf
ZhjwvQZtL+P4Vjq9X4NGgG8F+PbzcyBS/GvLBSzwFWDAt5JKsPkc9o4qYMEvAQO+FRvB5nHY4TIB
YwQDvhU7wWZxmFnCHF8AZiffhGD3ctiwGwVM7QQM+FZyCDadwybeIGDu44AB34qDYLdy2H3jBUw7
BhjwrRQQbAqHLbteju9oFN8jOb5TOp3/7HZRbqVTxgda/tHtur6X7F8+Q9K2gbV5C6T+eIfT9gZh
SyZHaPubXNZYcDY6X9vv+e/nq73XfAUP9JyvYVdL/B2In6+JV0n8dcTP133fkfgLxs/Xsisl/vbH
z9faKyT+/hU/X++MlPTxz/j5Olwk6eMf8fNlljD2j/j5GlYox/f3+PlqeV/MlzJBxkfw9/vAtxP4
LiPb53ahC9TPuiO6gPZ1GXMk/3/a3UMX0JkL+YMl/3/S3UMXEKwyW/L/x909dAHBqgdJ/v+ou4cu
INjSLMn/BIvRBQRrzZT8/2F3D11AsG0DpXzb191DFxDsYIaUb3u7e+gCghklTPugO15/vitkyrZ0
qT/f6XYtOUtnRBn8LdIPcFtYW0uSzJ/8g6Btyqvg9O0dHqHvUtD3g2f0TOGfqwufOiP928eEjzgh
9fI+4umwf/LzHbaWl1lbaWr0jgZe9mW1bbUsf5Ws17FI1HvVt9S74KLsz2Rt833yO/fPdthWP2/x
OVIT+0Grn5/ke0z68+zRHbaBlyn35/C9QY+gvucsvtTL1ffcJN+vLxJOjf4J8E1JT86Cr0u4LYef
+jT4v3oxe+kmyAAHZMAVMbZjFWxHP2xHR73qU5cxX8PDMbYu5MBSyAF1hLQfW7rHeJ+c7KO5+Hgo
a0wO4/8n6B/wdKhPYjytBp72dROfmP1kn1P/uK9dQ/1SXqI7Oqg/YTt8VhrsWdu3+6TuUml//zYi
C/c43dkRWvkD+tdxmmQh6CtNibRpAi5mLja8dNBo2Fkg23Wi3QLU/QDKtdiUhpteUX0j0a4JuCAa
NQIHlZRTBHy050n74tcxMjiYFWl3BZ0dhnar0S61R3J4iiNqn2hD5ferYr7Xoj4V4I2vnxa4CvdZ
2DnKS8uHRf2AWJyJvgucUd8JZwVyHicAVoB+52MM3lypP56P7bst0nYV2m48TedfKJw3s5ipoWOY
9M890W+qbcCZd3zU/8d3T5yW/DVDxKeq+lw+NhWQtO/4kaDr6X0uT9fPXhJlA/cIGrtZls2X9bbG
0Nj2iz37XpUt/deGKI3wvrMbI30vQN/vkH333iXauPZb6PgG2Xf1TtH3Ed/S90WybHC6qDfnP6hX
+4EoO+Bbym660JO+rLR3n+jM+N/Tx5pY+jBK+lgSQx/eaKzqsyGsMRW4MgKm8ftNB3gMVm1vNb8T
Xdu7AGXovvKioSIXehTKJ8vyFN87kKTtZZrREy5/Oizfvitw+WHK5XFJe+uoT0vR7pJe+3x/izbO
dQubyRTT3hL0janpkfY+jdZB+dw99oA/E6bfqaDfcSy0egFr25DScw5WL6C4oaTjcWrorW7Z/8mi
/2u+pf9GPYK3PVs5HnIj/XpN4sE7Ucz9ypTLz30HnWeFuW82sVc7DuguGgvRtcbvzr5SnFOoXetZ
4tKmvZ0izkwOVoj+Lf6W/p3vjuItj/AWGBjp39Ph/qnATbrFR32ce5k+tqZP8lE/82LHS/V5iyP1
PRoDE21dGYH9JAo7kZdMeMqLwObo/w9r7x4fVXnnj3/OOZNkSCIMuUBIUjKTRIRo64UAiZfmJAEv
RdsSUuva/jaTBJVK7W4Ea0BqJgkqGnfLQLpocH8JoJaZbX9r29A6dlsmoIiNbSVY17q7ZZJw02jl
KhkMzO/9fs4ZknDZ33df+/tjXmfO8zznuX6ez+35PJ8P4V4L0l9L7SP/zdirfFVP2GOXm0b7fPP/
R593j5kDXfU5+Xzbd4zp1wDzItefz6uIja4JfShdrl8Df+urqkEfzo+P9fi+cL6e62Jj9orKc5zP
mzWm/S0KrkfnM3/Md3XJyPPK+bwce+3CN1gw8PmEy8PANees/aFoaVfhuLuBH+Rae/omPDNO8F74
b1Sc7eavjKg42/r5O1USrFCxtbWhHodUZ6w1o91j7n7HffLwTtUZ9IUxCnif3KFZNruMbfRL3QxF
XL6+v89EXx1yvZYI+ok0rYRxr3Mfbka9v4Q8lFciDV7epUSefLGlSr7+2sNlIsvoW68Z/CN9/YvP
SsO4qnmv6C92nDjGTzqJtqs/j3X/F9Jqtzj9rWniJz/otv3/j433vmKKFq3P1qJNc7Vo3e8mlI4d
C3ESdWpqvbum+T2RqX7GP85/pblqEGMck3/0fH7XNX4d+f8xwfIjGmvN3av8aZqYT/t+G+ezmHGR
0E/6EMjbM6G0QMWZ1Ie0ZMb5NqMD10p0wCndnM8VIsUVDtnLNMZz8lrvfr4vSQRubtX8Jw2HPxyL
vcPYVBKe6z9Vr/ljsyUaa0oKHJjkCgy0SfRRwKgP30awJ5jvTpLtjKlFXczST2IbKQ9i3ru9qPOz
et2v4h0UGH7eHx6w7w+/9lFso0yQbt7j0vPVulbRR1PhVdKuf2H03c13t/1e6fTn4j0eNyuWboRi
i1NL74tZvgQ0ew25Pt6dE0rj98Uwd34rZtTo/bF42uXKEgYY4493Qf+VcQcrzSjHMTBBtnMsHFdk
NmOPZQavxpgpz4Gmdg9Mui1wCOPk2A+qWIWZwWXIz0L/ekCHL5VPfVfdJ9YYPE6p5pz8BG3S5j0+
D3+hraL6hr4VMoM8f+rH92uQv+uY9W3XqVj14LfMqO7tqorfkasHXA7WmAo2+9PLQ4P1+D9di9bO
0KIR0P+mIqQvNqN19+qhwUeRl4+8v9VD3hssWObYGYNjbF+iGPdrY/oT7wv7xf502v3x6NZYGBej
kb7F28wQ5y4OFwfx3QF7Dr73qe0PAmPIQh1scxDf3L/T6Y+g3/0pCwO1GMtB9H9nBnhvjDE8ogUG
MYYl6HsEY/Ci3wcxhvswhnr0fyX638hYp1i7LuEeqDgfp2MlfYNgHFMOxzaOTV9+3g/YqJ+0dhX/
1IqXZvm00IK+RCn2IZ1xxrxJMgewt47vHq+BvZvnh9wUWFGh7i0G4/D9EObs+y0OK82G8aVIazo3
KcB79YTzpnOuANOb/hE8MvPy9VDTemdpPGYd6zp9pbRvrmA91jcn8F4H/NQ04FjZBNwTj2dYs1oC
4P8CKs4FcBTX868qTvfFcXAVH5D1lusxp4X/WzCWC+O5RYbVOc86C/7Sg822z2TKN3Ffa/fkWL7W
QtnS/mveFzGu2Mu9EcdZT9j+dhc4S+Ym2LqOl+070y8lIc3Wcbxs35VOYJqt23jZviN9XyLSbJ3G
y/bd6DcSkGbrMl6270RfyTRbh/Gy7T/3CQfSbN3Fy/Yd6IMG0mydxcv23ecFSKMf54RCEzywpL1s
33t+Ucr30QcE7z1Tb3FQK5nLuas8vMfFuWmJ+xux7wA2j7kDODnHopEPY25uddKHNXDuVIk+IVob
dSF31Ej1U5jTwa3iP3w0z+8EPmWcHTfjUqTKov3z9YZZwHFshzxEi/J3M9vmURNVrDrumUP33N/4
HRHXjMCMtrDkAceZ0TUYW72bd6JF+ZBmezPPxqp5R5q4D+tkxcoIa4sSbT+NVjltyPdtqZ6FPhRO
o1+l3R27la9GR3BWrGze/hFBn7LTCv9srkr07O64VUvEntaCv3M900H7BkdW+Y2Rr0t13mr+r7gx
vBj/14Iu34PnCmmIfBPPRmlw8/1VpN+NJ+PT3yTV5vveYZHktni/93FvhmUR62cafS4y/fcq7pPW
IKa2iO0xnkLzXfjeZ0ZZ1uvAvBiJQcZDdtgxQFTc5m9I9Qzbp7/Yvm8wv8p/bKftF148r3fQfyxw
uxrXBNfTHWwb86twI+8/MZ2+pmtVOxLk/USU2cv0l+lbzVczHO8z+0u/yliT0jVO4gdZ6MU443kd
qvz+m1leTPme19d5849iPCfUgvdLU6CWcnhWWYBlfziu/Zph3luv9eUNsw9rWY9Y4+86Gvsl2unl
Ny12Xd41TQH2UUR7humrL0xP7elg+vcvLq/q+ft4n+z0MMrLc9om5tGvw/2+poA95r37GT8mqVPV
V3epvHlW3rculbfRyqu+VN5TVt5dl8q7ysq79eL+tzHdpC8jSRhy32H52HIADp7kWceX7fg6t0t1
oe1j6+ksK/7K/Fvs+Dq3Ic/2sfV0lhWXZ8nNdnydW5Fn+9h6OsuKy7PmJju+zQIr7iB9bD2tfApO
CL54ox1fZ77ykaZ8bD2tfApOCL5easfXYZ7tY+tp5VNwQvBAiR1fpxJ5to+tp5VPwQlBh51nViDP
9rH1tPIpOCFYOM8eXznygNue5r1j2l5p1v1m+tY6MMf+3rRiHOw5NwpntYDlRMIa8EAc1j65VH7h
aP7BS+XPHM3/r3MXrdHvuEb/jnQvyq7BPPs+iHWDV1u5RqRt77lLrPdUa71/d2Fdqy2YfP3c6H7g
XrglNvbdHWQZyutldjygsTCxxI6dRH9MF8LEGjt2UmTuxTDxoh07SeZeDBOv27GT3HMuhokDduwk
s/himHDYed7ZF8NEoR1HyXfDxTAxX7fh8/qLYWKJZo/vuothQjsaUzCx5tOyebtHJgQZX4L0/HXi
dSOxqJa+O2dYuNbCs5ryq8x5pA/NS82j74uXn0fGybncPIavvvw8RoouP49SdPl5dM+6/DyaMy8/
j96rLj+PvhkXz2PPQWse5x+05lGL01jCm0eqJ5ynr9Y5d5y+lo2hr5qnp6Nc04Kc/yLQV65FfB0Y
x2X/ar5X3NiVhf+gseYX8ASNpW/K/aCxwnfQ2LAbT9DYCW/E1P4+8Z+xjfG9QD0e98LwWcY6t2gU
8+gPL5wh1bdPlmr6qNuMJ8pShox+cnaUnsXp2BGV5huXNmiVW8n9HE/7i1VuXNqfrXKhNRmjae9a
5cal/fGsBWf0oXkpOGPM1svBGWO2Xg7OGLP1UnDGtWLM1svBGf3QXQrO+B1jtl4KzpjHmK2XgjPm
MWbr5eCMPuQuhLPmPgvOHH0WnBFWOF/3Y75aMV8z6K8fY3ZIYlvT2YvwrsKDK88qPc86W5f6Tr03
YxyP+ZXRfPKgr9SLMS6/guvituInxeFpCdOc0uCx0lYyrQZpxBtPUYdv84e0JSZ/qJ4r7CdgtyvV
4g/ph1jxhx/FFH+49qzy7c772NGFZ+lDc0KwVsEy+DiMkeNewHZWm9GH7OdjfK4x1TjNFWb0UT5d
FaxjTmQw4jBdkCcNKWpAenxP0c8l91SXYe0p+tbinqIvZ+4pb4K1p9YetPr1m3OXrvPOsxYtLLDb
vt3uy618NprR+fbzp+es/H85Z+UHzll9ZyzRiMhRzP0rLRfE+FT8/8gF+e6rxq3Nf4xc3C+++89d
Ot2N/qCudayTPjhQ5zrW8+aI1c+ZZ0fjix/EuCjjLcF6dGZgrTAnSw0r/jR9aTH2NHmMLocZlaV1
w+fjNzuUHU+fLxarZjusn23GZal6KfNXhNP8zXac1PPx/6ba8f/wPO6Q9s4srAtjC+cC9iDbsP54
TGnqpNjut0cY42x82jdHGBd15zYVIwD98SItLrswHqQbMErfcnEYpd8xJcNoFozS5yRhlD5NlQyj
WTA6E+9uwMJu8vtYw9f5xBru5BNrS/+Z7jFz7rZh5DWmY25fxZNz0fYfsY2xXdec92uldBCDmv8z
zLfyq7lV9zOe6KCRFbR0rBybrmLM0/9VFDLka7mSRtnnPw/GNrq/INtPVmb4x+p0bs2Xdku3lI7v
soKWvmGq0udcbeumGEctkr4gRF9a9Osc+WFF1D1DugeUDmdqkPpZB+aScUDPpMuc4VbDT70QfaTq
lb6+t2jz2GJGP3/qC4HIssrSvNVaw8wCqW5vET/9wmfj56IP4XNy7JSRXsRYy2UZlp+/bU6L7vQk
AX8ckGtlUnqbyOSRpsc1Nf/LE8XfXgG5r6XmVe1cbE4/6i+T9GWML1OGtay9QqpZ9gO0z3jTkfrK
0sHBFD/2canVR0P1scvDWHgSjPy4Mtr/L5XRyFOJAfa5P6ZF3RwzfU44zPV5qXLMzKW9vzTMzzHP
EO7oZ+qYkR2M/F1l6VEjJ0h/2+EsKd7vMf50xpiMOcpS/hPZzpkTkPvRFv1XfdAiKu7spfxbYd2V
XE7c2YP59+ncO4+NEHbKAO8eO20Q7cXXYevn1PGYZ39F+ZDzjHkQ+r1+TRpGpnZmNz0jDS/g+QLv
Uz8piwi7H06Q6tZ82TuAeqz5mBpMicU27miRhn6MLYL+/pi+qdi+aIu4FyZgLbhPmy3d9SukE55w
mV/C8/z52c1V12BP7njc8qO7A20yPvaO71txInasEhUX89uTZM6Oh6XhbfITj80e/keOC3XzvkkZ
6QC+KcMeo8/jMvQzDPpRhj3WRdjAHjsySao/+KB2+HGO9VOJqufyylL3x7Hi8OPKhmF9nuQMbRmy
/B6K0/1nyNV+pulIG/teAFhZjO8/wHcP4hn+g7tN1ppn76Of4AvmBvLExjOAE8qzXde3pl3WN5m9
fpHDEv2mHXOaeIV3U8LcC1OfCD1mSNuqM7E59A0dOW3Js+4bLl1nvL4Pvm9Gy9nXJ8GbjcFN9FlJ
3OSz6SdjVivclGjjpgQbN+E9/IF3OMI2hyTKs6UP0ipCHTYu4tjCaXrojJFddBXzVpnRK/H8dOOC
KGhwcazQ+FMcrr/CuUI/fq98WRtqfga3an7O1yrMkxrXCT00leUwt9TDdNrf3sQ0jOW31BWiznj6
HKanjeJG9oW4sZvp6AvPRBd8ENt4N36kdfZ52iv1kWmAQdDErqv8LVm+qjZDna+ss/PX1YvHyg/P
8OseX1Wrlf/O+e+7Eqz8yDX+ugm+KqxN+xh6uq6+y7Knq/DlXESPpk2x6NGqTGn/qhGP//abcWc1
2p47SqlLTqR/MIcUJ4AuFNj+mB2S0NsVcfjXdDn20ocn4Z2+sFuWuoebsL68L0VbFAE/V++QydgX
x3iu1gN8Vve4qNjTdcAlXVnlUexrhVM255ZHa5/hec+E0p3FVj+p0+X5lnfnHaXo4rhzt52pVoy5
nu9+rmLMMeZn4lql5y+i3n7J7gn+uhtAk4Fr+7eK/9BUif4NY2k7LJp7P/DDoTFnaIcw1mM8ywjf
UQq5Jq0C6/lr22+7dSbz27F69nVxPbtbV/r1ddSvgwecU2vHvgufjbny3aaKR1IOnoxjCDusOCLa
+TPEndu22OeaZt0e1279vE573YU6bfNsrJjrS322Oq8886byZxjXZ7+YaemzE/CM96ErOtoHGeH9
0PTgUdBbtq0pPA5eQs97T8b0x4pDbPFJ/5Pxmp9dfryeMfXfHz/HvXeP65n/wXh77t4zbrxL7fG+
lTE6Xvfxy4/X89+MV08tDzgyKgKJuZUBZ+H8QPI1CwKpxbcGJt58WyDtzjsCGdVfCUz59sJA1pI7
A9nfvSuQu+KrAXEsekhPrXrIkbH4ocTc6oechd94KPmaux9KLf7mQxNvvuch1/y/eSjtznsfyqj+
1kNTvv3th7KW/F8PZX/3bx/KXVHz0HQpP5vnKD/rAo813afodCBPF/vs78eBvCNGA+d+qYqbqM6i
i9S5x8AeV8b7JxrbsQadiXL9M076DnZcP0R/vdMlrQz8JG1oyIs4nZYPeO9Eqf4O6qnT5Chl48hj
5s/Ls26Lcvziau7Ixv7l/zt0nldKcKeu4hetzxcJpSOvv1X8vrmSVp2K/HTSVN96FSsd+w3PY1ii
9e4uXwfrSLJj5blTLF/0pnT11dqxH88+9mc11/Qrzz54QcPoZ9l9nSwS7DfuS8Zt8Sb6+mhvqElr
H30zS1dzR+cfjOs10dqAJ1Q7n9g+4j90WPH+yJNH6BPvy+YG5h9EfiHS6Od+AP1fOsnXxzKay9d3
YKoeiDUZ+DnwS8AvMcAz41iTE78J2BfyLvnPSKtZatn4SwZw2WTg92RzT2GJ4ZBF4P/nrEFap+hK
XjD3LCk5Y/HMqn36n4+g3buIk9vMEHkvLQP8zN0WDxi5iufdnEu9jetC3R8e6yvi6+Lc2cF9wbGT
fkQKzOhnChet62P+T9nWFS19Xuk6zveA8m//23HxksRphvQiaT8J2OE++I6h9kvRuH2OMnHcpsna
Kk3reph1LNc5/74+UxuepxnNfUr3gnrc1AMZFpyERbrTnRLi2RB1GvE6vY+bG2YmkV+Xd5kXVbGa
Jah5xa/7ymdhby4rIn0I57e53eZKXfSUulQJuR2W/M26rD79JrAN9ejS3KfGhT54nb4Q6+V8/gPj
fPi0WYw/cLl62H6cXjherbhRjQlwh7Es7Ac9eFaTdsB4qH+qGaUNV3z/6TMAJ62a/8L4U+p+PW0q
0iVamCftlN2Bo95h/BDJoI2JROtX1Q3TVgG8w/ZHeEdJL/HXTdTbGIsr3yFRxnMnH0davA9z2PRP
cmxtTN35izY3zh7mfNXiu8gvACPLzWi+mcTxdDPNXZIU7UJ9/QvNqJYl0Wqe46P9fvx8kCsqQE89
oKPV6AflxmI8uSdP/qsZffdcbDtxSPXBN10nCEvoo3a0pgRybjF99DajDybKn1FnNY7grwTwstGM
ggZu7G9dGOCep1/wgwWaPxZzBK7CPMSuleitSi5LCA4Min/mBF9frRX/q4++3mMxI3B4sYQOfUvU
uqkzxvA0v1cbnpumcMudqt5a0OPID80oZPjtTF+eL/6mOjlGnqJLID+lmiu9sWvnOgEP3lTf+oHW
STewvvC52C9F6SalVH7gfnc75oa8BHhuZddyKp3rb+GdcfsD83USv0++JO3L88uj7TPKo016xlAL
9rL3SXNYwA8wxuLYvRLnjyjT3v22p432Pu/lx+FDKzqJ9T0co695yjbK7qOoSy97D4irfXwsM52w
VEQYqrDrMcEnkYbVqu/T+T32bKaie5UjMRf7cRT8qjWeXYqGnR+PtTeD4ja4b6Mr3IqmNiykX3eO
B3DjUXxbibKF5rszlTZhpf7aImtdliCNe7RuQPMTztaU3Bb1REr8pJPL/yCBJRMB1/kSqvuyRGu/
ivbUvorzCr60EYV/fq36Qzl+Jds0StR4OV+fZfnW79SlV9nXoJ3Z3vLAXJcZfS9R9kqB7H1P158p
yQCO06e0/Snf8GelZvWe0bPaqgvEvxgwXjsFPKiutTU/KcO1z5gBL967dGnb/wWsH+btNNovRXuU
WT3Yy/0Plgx/UCfRC2WSs4+9Ya/ljsBBrH9R8IUq9nkCeMkH0OeXImb08Cvz/P3GBKUjYLyeZ/7x
Jw+nuLr6HOhfMmN9OcEHa0Yv6UJNriVzHlIxgMwoaMJe+mdfo0t3vpihGsi9PvC8NaCFlOUPnot1
8/utYvQS39RI8jLGEMtH3UdYXpxDb2Ev1Ij3WMW6tg7s7dBH5JVBHO5PkO438K3pvtLP9WqWEn+9
JLRhH/btQdtGlwTeyMIecko0wSXR3ajzqgzAGMr3iNHWhb71G1pvvck+Cs9Sn/FIYhtxUXmqRE2U
3ZErx95ivMXVhr8F9aNcmwffeo7+YH15uxYoMxOOfQf5e3IselqHX6VDxZJZnyAWzr8C8xLvowGc
ltheHmBchETgg8FcX99BIzF4K/p3xOYDZcNUVwPg/s4YdfvD884+1hOHq/P7mvtnc5KvajQ2tQS5
fx6YLu2ZkjEEHKx0/F3g2RUfuG6qi/j1hGWv1zeKCyxaQPzC/TZg26r0Y12OoC7QhjlepGtLHykp
Owk5AWuzHXhVJLONsZnNd276k6zT91ow9G+BsFh92uCiDOXra3BZtppec6rrStCHWJMe2AOeA+X6
yEeRThjEi+A/OFes73bk95B++H70quI9MJ/99eI/gnTS2wOTJMr08fMB+DX0ogPACQNKn6YpXOF5
701lw6j48eumujrTVNzBjZfDf8uLgPu+ZOE+xsP0/mPNRbhv2xcl4wJcU/Qx6uTvxnQlR4Kcg18A
77MnBXwYz/jRXz63pVgwcdbGD4PAFQcqLbp60ND8B9LpJ14r6kca6fHBHIl2gkcdbEqalYD6Bq7i
OZ0epC6dulLqtDvB9/nA93VmuRr6nTxPSQjONDCHPqutvHvkekmUagPfdwGeqC8rp22pDZ98r0N/
nYDTSvm7nzeTd1RxVg1VD8vcK8TZFq5gXMFEm5ek/dsAfm6US8f6fh3lPovZcVqxZup7fbQfYfKG
mszpNypnkR+WDN+9H8XLoz2PZpUlv0obkZtR34Cdr8uY8dD/CMbCMnHeqkv3rb9OrLiS8fo0+5se
xopA2d+NwcvW2mlFnFPCzD65bp7bnUZda594k9PyXF9voF3igYVmCHjCP4g1iWC9BifpgX6sSwRr
Uq9PuiE+F7Wgw/VoQ9Cfd7B3ON8R9HGfPDeX83CpeQfObLdoxxvnaXKew/zZWDrGmJxj6UtBzLLT
PGGkL6TsMRs4cViN62WLT9t1eT7t17kWj+ZVuOg2xXsB//nrgBtq2uXYFvBV5L2oR/c15ive6/Cm
2wPk6Y58DXiAcxPhGY0TeywpSJipAw4eEL3XYOySXMYZbO0g3q8HLp0PWnUf8PgO4H3wJtU7sObA
LdUSi3XzO/CovafieO97b7qwZoHDBcCFG2QlZZEefE9bZ8oO/cAd/bMluop3EOZxzcBT7ALP5gQP
BL7C2p8fqDmiDDM8TlexI7AUchTnhXP/coznBj0X80HkG1xmyA0+/0g66k00FV4ifqXNrTfNDNH3
wYo08Pnj9AO+vrmTpH1tprW2M4Gr4rB8KmbZVB+w8VK+jSOJ09S4wc8c+KEWGLhaQgsKMbarfaHH
Vf92nafNS6eM9v3RcX0f5aNqsXb66p5N4Km3z14tmyjj3CBK3qEdleKXPeu+GuoxpLjpXNmx7wBn
bNDT20g36r5krs8UyE+63ks4uT6XckBGL8sxdpqaF4e590U9vfe+iU2BOt3RxjvHreChl1fIXsaM
K4+p2Gd9pAvUHWbgf7NGPktChI0FiaAnI4z5nBEcZy+eTrqTruiONsaW3JUrGddqkDUTJMOdYOHc
ChmleewTeVvN3ZPtbTFLl0w3Q/XZZijRJWn3VZgrsY77WsUoqnCHswvFSIEMsqjrmlv3QUZdRvpY
4AFtBJ//0HTSylFaUoe68sFbM4+21c96pPq+NOwPl3l8y9sr1jNGohN7uwKwyfV76nt7XExXaeAl
Dr7vbXzp5tX7aiRhqAX4ozBRlJyRUTvVpX8o/t2Qk5shE3nCM3qbV+UPg9/P4Lc7QXObGHeG8ePx
X2aJfwX4nOaKGX53o3f4SspJubKIaUqHTxyIPA3lpLF2mOV0/C/Dvi1A2TV494XdbRK+qzTvWa0h
gH0Xbz+8+gcbWhrrhiU8o426ofDMxat+Cj6rNUvmsA4f8tSansaeZbtj+sI+sj/0uV8H3oBpBvLn
Q5bjO2SGaH5j/XCTrg9Rh930uARUvDr893JdsAac20+SeKfJjHreXnGc8RJZfwvqKje/Wlo2YjTQ
Txb1DOXmxFKOm2PeRvt/zgfG5UE5zbyilHV4k1U969vZP7b3uBZoQVpTGuTLSdJdlyj0Q4v+SXQx
+4l1XUw7POIv/M9vLBgm3VBjRx0OjP/FM7FuXxZwwaexOT7gqgWAtZa/pw7XLCVsvQS4ehkwddBI
WEg8uuMm40+tuWaoVhKSzZGatU2Q6yG/VJePyFrqR3aJkYz5De2gzRtgjGu+G7C6ypJvj1aEr/B7
fLP9ZRlSovS3+JZjJb7Ixxzwu3qMqS7VPE4dS5kNr95wTUntOzUlSyI1jR7UB9pYvAQ4qsbOX+Kr
eTUS66xiLMaHUGfLd3MXRzTfegnn994Hfta71DusOxkTWh/qOQwY8ZmlFainDPvkTr5jDioKe7IH
DiXN03Ot/y38j/nGmr3zxO/mq7klvNNWRjfNlQuwxjuwxtt4rgrYr/vGHlfF+/c1Xrlaz+mUhGVt
B1Rc+hTuxSL8p6xQAzggf1CBeitG5u/jfYeacOFQwWCsGnMZBc3YSNvIiozstBopa6gdiFUfx/vy
r0pgQ7JEcwmnmFPIBu/wLneFOcNfCThtYoxX7BXu5dcjse33AUYx7u5Oe34KIJvUAz5oK+MFfKQD
Pqgvp+6i7mHxcy3dIkXmiLF2K9ZRrLssfWPxP/uwuNE9TBnmxf+KbVfnKtnSnYC18sl4/DIWZxP3
Glg/HevnwPpVY94r7fXbYZd3YP0G1foZy77LWGt2eivW8SDWcWu4oDcRMkn60vrh+wAf+2mXdEGb
DwDeBlF3p24s+xCw+w8X5BNv1he+m90qMndc+vTLpP9hxfr7Mc+798yP0q9XkyRe1GY99vpS7vXf
WHpMwkHBgj2u+veXNj75uAE4SFz2zIXfSGIKx7lQuyAda96ENb+oDez9JsCN+wqprgfc3A+4AX7b
ux9wk586vmxLuObVGpccW3tBHU++UlPyJOZ7XJpI737sh5YLyq4Bv9ICuarlgvJbltaXXJhGPdCV
+O12v5UNWfoV9GvRYciQoJFpL7nfzdbfySvJi+Q1km55Mf8ijiKs7YMXjvF1XYrBc6TkYb5opxBJ
NUu3iCNFnetjnryAUQMwynnz4F0HnLYCTi+U8eqmS+hzxvUCnhqM38/84xTXI7wLgTrj9z4sXUt6
sBA0/KTiM7VgV/6N/s9zpH352Vh360hsI3U0/TbN/oVuhh51SvsvdAmxXpYNouxfia9AD2Ogm+i/
tf5zrPWvB31cM91cf79L9r4E/rNmtd5w2+qExRW5C/a1ZhmbXgQ8f3giVh3LkAbzeGzcfKg7DyIN
/2Lpcl5RNhtrJ4bidyHMt6a44uOhTl2N8+0pridygB/cN/rfyiEv8evze5A4jDiful+e5RDnzgY+
3DfZugelYt6CdpG2mTaNA76Pup1WXu1k6ugtPQNgK2Pz75/uU3YeBZq/p2TbcXXu9PoUF+0kNj+u
bWJM1X7IHOCnojwr1CS9TdcoH2QGPQ4rLt9D06Q9jDrBW/m1pcuHy5bIMfJ31EkSx7C/1GENXAV6
+ztHVHNKiHodxqCEXBW9H/VybtgPA3wd9UySdVuUepU8MYay3K0dFamyfc7b5dEdifIz6uC3g0f8
pZ7VtiebfZmiZNb9jJ2XaPEZjL2s4Xv9bS3aDJ5mI9LuHpUD0yodKm50VX+2OhPpey+/p0NrmrLp
2SR11+9nXainJ1H2TonduW8AZTIlq02SZO/c1VM27dDlI/owiUztzP7sSczdDIl+GWNgX8SWlyCj
9U5B+btlyjPv6dI2F/14LzGrbWxfe87Eqt0Y05/0rF7abJzvW6LVt++gL1xfQR/cGRJlHeSrMgvR
Z9TNfrAPedTFKpuPTMjGvqqn8Z0XfPPrln1GKO85aYjo1p016tJSWEeuRHPwdIOWuU/Gumen8hxL
9pInqd1C+xYtQN6Ee8uiHZbMN+eCtsEjz+F8b0k0/Wq+C8HDuJUvg70a+rxzJNb9DcAhx7E1FTwJ
6K8v1dc3xy3RLaBfPO+rdEloNp7s3/I68bOPfxkT85fwMBW0kvDxfcD/LtRl2RtpjBXpP2VMDdaB
p6xIk24T9N83UeZwr9B+aD54ABNw+qIuc8g70k/ofPo3QJ/wDECmjXrxLfPIy4ZRN+vknSYd6fma
bH+cOjGeSzR6himnNeFJvQHlcKaVgwcxMe9sqwD0Sty7sjGXi8jD0D5iAfV+PCMHL1YAuuZRZXpU
mTxxPEi5fb6DPAn4aX20DwP0E4H6OaaIW+aYqIf+HxaM4evqwddBXlo0aBgLCRubR66dG/++AnXq
+J79og6vGbyO0m9NBF5zymQP6F1iY23jbtBm7+rEHM2UyZR9eObfb+hFO0VLAQ5ZJKJ9JW+krOEu
7Gcfxsp+bVbtg39DWezRZfJOqxqP5pLZm91Sus/G3eVoG/JM8svA+WWgCeQxXxxJXPuk4k20ZJN+
4bKluBx9Y3884J1pl0M9JuGOti2DhoDEFiSX0x8QaA5tNZmW/8YLVTzXq/uk62GOa3PyHhfjz8nq
nMXu270l43XHVoxnwk5t2NNWADnDOBsrxlgXFYSvKI23dVDpzizY6RiJrTPrr/FrjY823oQ5KgEd
+GfQGcpy3mLpVvP8kfjBw72yI18a5gNnEWY+5hlh4tQ29qk8aY8L8k1b8VJviW/64/vyQKc/xNhW
0Kcz3gl3dXx3mqWTuX6JkqboQsIeV8ae2hLy6u2Pa+ntIvN835++uCbsHgK9rO7/mvnzeJ63qXgT
z1q3If2Fx80NnYnS0DxSvo+wJ025mwzQrCbkB7Kk+knUsRt76Q3ux+myiPYemyGb0GcDeLO275h3
lS6lDPYPWsPBjZ3Zh5/qzA6AzsySCQvLrpSGO8kbIc+ZIJNnXeFLm+lZm70U85dKfraS9k3aEHmW
b9OvgpFbpOx+gJuexDvpLc+dEniXFO1TbvIlW3JTLWWGx6Wh/83O7DKZ82B/MuMdS0OF69YzlSlS
/RjG2DldGlqBV86Aj7zXyOndLFIVQfnH0O69hvEM2n4Q6W20wes3soNjcT3xInFzRqKN3yeC9zjX
3HcvcCv5stcpyznf72hJlEWcw8o/rvhFPeQx9G1Ra6oZKpOMZZ5XWrKVPQz61ZoqIU9XZ/Z7+O4Q
YID7cvsUSVuCfb0G37yx6v7hevfObMom/ya5bf+5asbwkmwJVUjODd5kxgTNLFoCPuqAUVhUD/6o
fro6r1eyoWHhidkG9tEj4EvJb9WCvm7/akZahWQWcZ95UVddhaws/4J0j+U3as0r/PWQzSiXNdly
WQ/6qHwwYo5pWwcYm6z2wdueNs8RxhjV2l6y0tN4/q9sA5zSQDmk/GRsTl6qY2gb+RaHY+gt8Dld
am2liOcpzJt1gmePVloC05yOoaeP886flSZNsml03aSXZxZcL/xv8+qQ7WRar4jxTOli8U+TaW2E
ozJDhgrYjxTH0NZjwDur8hZTXuJ+ubfg+Y72GZ3ZT6HPZ4xpQcbuXIP/742Rp3tseZp8SC3kpQDP
JSH37Eu2zpW414fpN8PUj2nXoV3w4mA+qt1J4r8SeOU+4JQ19L+wWl+8JvJF4tKiSuCCCmdFUYUL
Pzd+ZkXRrYCHnZKfXLE6IacCeOf52+tKqMstTZJFpY9OX3xlkkwuTJHJ9ZAnycs873s+u+L9lY3E
A6Ubn8+OGNOKbj2ndKRFPn14XmmTuYF4pfBqwBTa0wF7SY1Lhu9rXNkYAe59CXjoJRfoBvjUrZiP
HvLYoOF5kCvIbwvkikTwsZkY76Xmo1kUvKRxTpbYc8L3sfPyc9p+Ax/fi/ap/zAf8zYmAvcdAP2h
jcQuMXqBafeuMenfQfZW5EradzB/4krc5BRnW+I7loyiQ0aEXDyZ+YmQG3d/FJtT1pOv9EwFmZXB
j4xZRfXOymC9qzK4EDSiAr8yTR+q05JTKq5ry2bZgg9j1aDBxZUY9wHDl+aAHKJDDhHgqrxwXgn7
xH44xNFLuy8N+YYmvWvQHwfK3Qf5nTaz/UbCwh0uach7y1NyF20Wf5ZXkpgBXNST96qG/uZjn7Ym
ci31FMo6hAld+YBC/deY65dg7hwotwbl1izJvoH9oE6D46uhLAP+kPwu8QdpJ/2YsN6XnTmLP+Qd
MF3ZNXTH9SCnQZ97Vj06XKup9ajieqh7leCJZoM34X6fLaNrctc5S3fAsvtWzRuOp992TumN0+Lv
leesMwOPtKzvj316XJ0nkTZcYdkiKf3q2U7F87ul6zjjTZO/4j3421Fmw0TQisf1Y8vPzd/3Fv34
JIq/EPthCfZD/UjsqBv7oR77QRzlyqZJf/tNF2SRIvAiReBJihIwH13iTpbVDkWHl4MOL8ecLAfd
qcf8AvdNrny/vpHxNdJ9G7IfAa4131/eSDuC74iyr57MNMWneKe4GmmrZstHzS6p7sK8reT998oZ
/rmN3mHw0ceWJFeu+kRXuruGJR/cuooxXDdMknnbgZfdjY8MuyfJdtDYG0zArjETvNMRwbf1w9QL
/hJr0gP8in0xpweybTmekoo5u06OLeWcYS3nXmGVGTC0hcCVD/KOSMTQF3JeRPTkJTb/sXX3m67S
Sso6+kKOHxxeaPYkyMqYh0fJj0CGlIIb/dVZkJdaMCbsYQ11vQ4Y68T+7QKdW4P9C3jeC1jJeHfY
Ojtp0SzaRZuuDqT/qEr8pG22T4dx9O3bDmknf0Iax/jz6jz17vHzSJsuzmE++mqC9ueBDvOeCXk5
EzRiCWRmyn1dhnS7UYa44fuAy1q9pa9F19r2g1ZpwEtK95X12M8z0S5gdvJU9CEddHE/xr0T+4V2
VBxv31RpP4D/5aBNFTZtiusM3ZWWbKih3QG7fGoWbZQyle+NZx3W2ew4W4ACM3oP+Q2U/TXqfkzZ
A1s2GyfQ99O0mZLheaz7FGBJf3t2Wzr6e/dMM9plt3EC3/Esr6fC4onD2990kf90gB9eA1y3E/iy
VTJ6nwR+UzgOOKZ2uqTdB7zic2ZuSpTENoUPgOc06jIxfuIfR9hKG0uTd4Q9CudtzagMHjauPI/z
ZgLfefDjHXFNS0rxXLc2m2ULzsWqPcB5+cB5g8B5BvGRwnn5Cuexb+wPz6P6p1s4b5dIL/WQxI0r
wKtYOC9jYWeaNOzf4yn5Pd73v5JX4gDOezds4TzqX5vB4/P7C+c3Lu+x3JrknMU8F3Kkmsd5nkAd
INN1W4cLfFtchzHHdZS6rQMkXqQOV+Fu0P7WcEGvg/6nl9YPG8DbncABF+qPEkDjtip9rrHszpjy
ExyqL+zJHjyXNM/Itf638j9gbwlgeM15nZ5jiHbBBujWEp6b/Js00P6SOOsB7zX+J7H3D7y/pNGD
fQnYW7ZsJFbNsfN/8ojyrx4twx4kPaWvpB3Ym8S1dY33N1YAHmgnwnzqHqi792CPMo5E5KrObJ4r
xnV+mxlnwabH1G+57TM9N74R0kjwQXnh/KH64Vg17ZflgvQWrD1jc5flirLV4DnSoH3PZuw5K89j
r5BRWz5FQ/Txtj2vn7bkf+rRwvqoHTR1E3mS/xHrqxB5pl/JU/lBiz5owSbJGOpvM39e4S4/c4Q0
ALiDZ3HAkcXq/7NfDXkMKc4z5VhzhexN13196e4NHW5Jb6sFL+POkG4DsFLrkGptjL6YvDDmt7gQ
vyZ7vTedtnCcbbeqcFy8/+2nL8Z/hFPK4NQz9ys9s7aMZ0HN3CuAMch2vQb4WW1p7fAM56V1vVf5
LP1yjQ1jBQrGdioYK8i1/hPGCrA29wHGXjoPYwkKxgoAY/fZZwZLnRaO3bXhTRd5vNtXU1fsXNYG
mKoXp9IPF+G/x4Yvtw0/BVhzyBJ7m3hm8HmsuvAC3WO5/01XIeojLqoEbtmN/Q7auBfz0ctze4+k
f1Sf5dhE3MR4KvQ3cBDzoUlirwd1l4Hv2Ub8H7ZwB3ka8MK9HuAG2p6Qxz8Iekab4qY9V5Z8wrMv
4IfaMbjB49MWXUlb+lxzfQK+Jy6ajzY18lpooxVpzaiba7KB+tP4HjgZq+YdtHh7bGvgfFv5JXdp
o20RNggXFWiLfKJu46Imnm/ZeeUZWko+8ni+Tx215st7NSFs6aNpI2GgHOYhrRbl2N93bfuX76n7
AaP607hPHfDJ3aNnsi3rI+CTyH+szaAfISNQO9E8Tv0SYLzau7OmpK4P9Q/UNM5HGz7gukHaXNqw
RJxp2c++sW3LWcxBi3V+xfO0T7CXvYDLfsClO+zupY/T7z/oHQ4Dfyt7zAvg8g3wBJt57gGYJlyS
5/AUvp7dD1gkb8L/zfxvnWe8wvMM8oxlgHHC5ZugZYcAl/t5lnWFBUdaE+ja+/c3rl2t5TTZcOkB
XEI2VHDZkzYKl8WAy7Xg+yDb783rKVBw2Yr9vWMMXLauftO1AvW1fnn1vgTAZDtgYylgkDrxO2yd
ePsUY9MTurONZ75lmZDpgeu22OcZT+P/1ldqSiqHY3O2SnovfYgNno5V/wq0bEA3S1tOx+Y89+DS
knvwrAOfmg8elWWWrmvp2KE7h/YkS/Vm8Khlq/VjhMF87A3yqbyvMgv82HfAi9XZfGqFXKv41Afw
fgQ4fSyfmkxeRyOfOkHxqSb4M8rVsmL6Yh15zj/XgSd1Kp5UT5XJ4pTJh1FH5H2v4lUr2luy94u+
7B8M8oKZvGerzh/CKdI9oKf38ryhRjKHKtb9qOMly84qeFUUvImtj4rbFVi+kWxbJeyfMp4Vfhqr
pn+W6s/G2yXQ7vcRyVT7CW0u3AHavmOPu4S21Duwn7ZjPz0CWN2eJmnbW7RFL4I3WNKXV3ISbcfb
JY/lRRnq7jIzMlNYhvaXhJmuloozAdCvw+hHDP3wDMWqV+gZvXXg+0K63ka8VWpktN34xxXryyR7
iHSDfKZgTXcCjjTK9Ytlb2nszn1h8IymkdGb/8cVvyAvWLb0xpJM9L1Y8L1kt7ntMbwK3oLjqOnF
ODDXWeBPan6RV/KNXXmv+ux+ZhmS8hzGER/Dz5TuNTuofK9q0k7dZjwvaNvS531bjsXpJdtSdMtx
G2Qq6xxkNuQunt+CjvtJHzGn69KdjaWJwBezHWaU9qEnT8U2los190oPPoa20n6QdHmb27J1IT7J
4P0B5duAvHmGsgHjmSn1/duxlvSFmqnsrTOLRs+7Xlf1IT2NttunwLu+d2pUb6/ukNLGcZf4l2ZY
ZwtbUJfvXOxXkRzrDDiShyfkxw/V2P9N2elRV8J+Hdhl2ep58L7N8PUdnKoFaLc32JQwayDPtk1E
3j98Rjsdqy+pGWv6YvXX9MbvAfdXSrTLQdumFuusCHDemQEZBml5I2XH1uaD10xr6euv97Tt4nO2
RPvrC9rmp+P/Tfhfo/t1/CdOnYY6SkHDqF/9vD6/rX8eyxa2Yc/5vca0NsWD1Ovqni5xcZYdVytW
hnK3ifKDtzdN2u/C+jx76mLe4TTSn7TTK2Q0nfvsKPJuTBJ/pF4v9S5bVUK7DuI1tjHbbmMFz1Ju
M6P8H0/3LF1ZQhv7LuDUxbTvekAvfZBnVstWlrA+5S8ActyGHOmOzOO92eWqbp4nlE6T7tIk2RtJ
8FV1oKx3WWnJNfj2jJEbLMIzUmaCn5sSpD1/BG2CIGRM41kZ4LvfyFFnlqXTpZ1nDTWM7zFF3QU+
FkmU7qvpww/yeWyLHDMhO9LPnCytU2178f43BuQD1MF5nQccxP6qfgHfPoK0/gQFi8EnkJcLXCUp
5iree+1MkmNu4AH2cUM0tv37enbb/nNlx/akSfWP9PQ29o3f1aKO72EtOh+cW3Kjkd3WmSLHPGcA
rzeZUY5BlmKOMTfkia2+We8evpep86Y22u0MoD+lKN8ImsD7TFMusX6XuvO6GmVT4nvlHlH2j3+D
PdZpyLFGrO9y/Z86VqJfEWNaMJ/yIuriOS/p/nLItpvP1ZRg3+zl2vJcoilRjtHPQlOyHCvn2XJ9
RSlhgPnLdV8H7y19etLqG+uah37RH7AXbVAXfy/Wl/EbFaygvi67Ldbxl/idDTFL4/nUe04DLiSu
PwWY3/Hg7JII2uQa9QN26E8wnKjsgfyE+3TM9W+VPj0nyL1Y9AWsaTTWzff16dadH9Ig6mDpi8ST
Kn7iOo/P12HP917CmMLZ9F+A8b4F/NKOOfAuW6Fgg/NwTPmsSh9SOBr7OVLvhsxm5ZNnISx7lxWX
4Dv/cl3rZf9M4HXiAuqJaevfpWe0daTRvj+jjbaPFixnBgcmS/vv1Bgyg3PR52dsXm3suv6TPcct
jvH7l3hJ+ZCrv6bNsu3NDHL/DQBOuU8+w/N3k+nLNSNI+Ithn37JPkeEHBM8DLxIfEZ+7UPgxY9a
Nf9HV2uBD4EPDwMf9qcYAcufgREcTHcAvzuCB4yE4MGrJUq790PXWviy4hRx5e7zdGDHNabSszUb
ozq2yOmmn5NP2Gbw3FUHr2kUfQa++5ThKPqF4Z6383Fzw4v4sd/1eNImn3V36nJMnOWvbVa6sNw0
L3jHphbekev8YJRfeH2b51Rs6p2Ypx7dok+0rY3j71uRfp5nwDfkm/unGoHrcyAvTq0M9Ks52RGY
r8lR3hth39dk3Ra9PdfXVwFa4HPQp5yjV1M+zBzP1ONZi6cH/Dz7qJ8aa9MZGmOfbBQdAD4fxNgZ
7/R2wALtk/dpznkco9Me43H0z6Klb6o6sk+Ok/PU3UXKeJGn9ABplEF/hrs0/0GsF2lbxHAEuCaD
TSmzIrwvklIZOAC8e/iCe3Rxe5AT2dZdU/JkR7KtPuxlH8bYRA1ibXjninbwnJuxNuOszzvN1/dk
uvKpP2bsOwIzeeZv01rSWM5f/C4F0381pny8PsokR9DWYcAX6ziEedPsOmgv/zpt5w1n8BBhz0gK
RtD2A+m0ae/ZtvWkBc+VKJNo9822DQ8ObAV+sdtnO0tnlAeO/NgI+LL5vwL/HYGlM0w89cAD2aBx
t0ko9k0JHQZcfw31P4u+DvywIlA3UQIDP6zEU8NzPp56oP9aM1qbHdcv7I6PR8VQWoDxxCrT9o71
F3ySsI59RX6mNkm681MrUFdCYKDeDBVmlAcObHQECjNMPI2AOwt9QT9iD4DPoq00cDjvo7UCZjY/
bo0zPiYvxlKIvtaqebX9FoCPQvvq/m2Nz9UwE3uO/T2xi74BdGUf9LpL2k9gnIfRfuxmaZhwlnGy
0oMPVFzV9gToxyHItJ0OCfUbCUU7kO/JFf+HkH94d+ZK8IhrlO/MxKGtwJd/Bpw9dOJimP1Pyqzo
Yx+e/4frW8T1DWN9P02z1vfqk9beJOx47G8IU9iPRc5sax7isOW+ABaTLvgmgrr3ZNn3+WT027wV
2vWOrLtvJI7h3SePOzPN470irUdkjroHAPw3YUzd/bH/u4p19Z/b8XCPaMlsQ911wZM4MqwNz9t9
/t6AY9y9gZfP1sxlGvN4V4P3QZl+2L6n+Cnm8ZDNt7LeI1mj/HS1zU8Tf2aqfmVaPrrtsZzOkehp
dW9C3v2vE0pnrfS+EWNK0Xl+IWeUx5YTNq+wQmvA+FfxfpA3PzNNMHbvuVixNc5MNc5aXUseUH5q
pgbj/Ro7hz12e10jsXnpmjX2+LgjunXPNZJoPTd8jjlA2oVzEM9/V40/NA5veUdiyh5KzKnK/mUY
82DZvOhB8s7/ctyyQ+g9bunq43KKDzK0O0GU3Tr5OwP0MOKQ7eADjim7gt27XRpklnTZ0MEyP51s
+T7PGzGOzUwQdeeed6b6Y819LyMvGzxLDur+FXjA018W/+m/rl4/omhoejBWP6+3PMlXdQp7S4cs
T1pSA7lwl2Hd53Ibihfz/1qkeLO1T6j/CyVZvFga+ZQB8GaW7VJGcI5I+w41BxfzenFa0ewYrYc6
6eXoH9v4D3UGQBs/8W9NSQzsmYRxY/xbU24NUBZr0o2hyLL8ErOwpeOEuneVGSRf89tJ5K3jfRA/
OtYe1gEjxaC5PPP+usXH0+dOl6WvSWN7tL++ifcxp5gl9FfMtNdsO8X8DzJdtDFus+nstpzR+xCz
T4zuK2vf/lydv563scWaq/UGreN6QzbfSPuJPt26mxZ+KtOVnmqW3nVcnXMEl0+XdKxtw8fo20qx
7o5G0X/C5pmpndnz7bn+HPTyAOp6T+Qo3/dnqnOVtPfqEvzv5ov/v5B3COv9yEjsnfcqNP8JzFlX
y7V+rlEd0pv0KUNd5+/XQt6MxbZ/bt1ZSdsDfmAy8Bfvw+W4jb3Zvurhu9GXeD9Y5m5NimeizH70
lf2KGNlFr+G7zWhjEu2rCiR0L2hLjZEztBk8aJj9/E+0cy7WjTGFwLOGjqK9J1RfrDuDzegLfQ77
YrHuu2OxOSxHXuc1lLlbp++K7KKXlJ8JPDG+z6/mXfes4FO6lQYefOP3tQvwxXl7oT/E78pU/RPK
kfeP2jDnA1zH+adyjJlrV4Bx+7pK/bybq3As7chXZbrKJHe4c+nEUEFqcWA+ff35Ml8t8+UMd+bK
wzUOZc+kYMpMlVIV92N1puvOyRYt4NnBo3F/G49lum6dTF3mL0fxRKvl97vSho0utHcae3Et4M2t
W3bf6h4/74spOMoI3o6yvOPvPx7nf3530d0cngHYtDtIXvkx3o98Ufx3AHaV7pT4Kda5XqTrOPcW
7Vm868X/BZTrSrR0Eib9CziEtpVVkKuiv0i07/OOsfH1ASd8rmQNaSjfZq7inefxd63Vvew4HxGU
BF/fTPSBeMaNftCmzvt1fdbyLAmpdsVq10C7TXbbWy/RrluzzkLYfnQsz5hCe3rLd80G1MO7yTeC
Do7Yd7PG6n9sGbCqDO3E4SROh/Uiy98Z60yepPZZVXzPe26WdMryZd/OephnMrXW+leVA3aZP2DX
W+6w3gftd/JKS9olQN5pSbuGZwWeOp6VeBp4zseTPNUCPBPwvBXPRDxvwzMpEPeNMHaNuY7EN/Sl
dAp0hfT0M9Dk0+A7WzG/g4bm51jID6yYaPkrI5y9/LuYK+5Tn3g0Hifh0L9IdIR3BMfR3j/b/PVo
XW/YdX2i5n7b+XvnUWWn7bT6t9Xwz1bxL/TAZ1s1RQOJw4Bz+8pGrgvc+M07AmUj1wfEa84qG7kB
/2cHfgU8VjZSjP9z8JsbiMUm4jcpENsh0Wuncc9PCf5Ek/apyl42vYjvj2E/iC7F3hZZRBxP27wB
+yyZ++dFlI88alJmPkZ9YexR6qCsfPJ6LyCfNgtNiZrym7QZOM9zdupcq/6pwXrUDx6hmHc/Pse3
lK0ZQ8TUSuZFIBeFdZnXQbvVJDNq4nlArbfy2bedOq5t6fb9S/LG+vA8fntc2Wr5Qrenj9obq3zw
zcwfQr5zipXuTBuTD/5uj33n7/Yx6YL+ZTWBv3rApO+rhUzr3wBZy6CslRV0On19LXHeEXvV8Url
Kt6fi0zyVf0xS9r57RGda5sVjNfZdTY2j+/x+67DqJt3XugnxtQtelqLJ+8s5RmyTAePZTqA0zNo
ayfLvA5lY6F4L6dBnmm0v10yPJc8E+v2ZVg81Brs2/lO6fZl0F9L1jIveHefC/9TpSEMvHLXSKw6
z2X7J8uQhmbwfvz29sQx83M2Nve3KjaTL20YbTPt14pP1RX/6rH7oPz2Ia2uMS+NPN8gylXYPLHq
3+exuYyr0fJs5azmdeKP+72okEk3jC3nPRmbFx+vnImpO88em/++cMzgXdVd6Ph88nzNh7pnju3/
6dhc+rXjeli8eNY4Xpz6koIC6x47cWfhmttf7ZQfHK+V5o7nQSd3ibzjSflK4MVnzGj9deXRTpFj
7tvwX9Z0MEbJdUct/pltuY/GikmbUt9uGacrtmW/IHkstXeBT04Bn8R5WPIs/QWa8vNB+XMi2h3e
NzFwIlG6T4Ln4V1yyCvrW/JF+a8YnJQQOPEfk1SMn19UZrpOPSXR72Va5yk3T7Lkek3rqgoADn0J
MmcQ7/n5a8EjyjoNfRNvkp966c2TFJ9bRBi/JsuOj4C0HeBHnnVYZxER9CdC+ZT5t1l+fw4km2fK
wRc354/O21fZ/kIzRPzwlwyrLOfhQj96cT1VpNKhcJ8VP8dX9cQV0q58DKEPi9CHDz615xXtUxZi
H/rTNT/33E/RF8DtMfIJnC/GDuufrfl5hkD7tNjXJJQGnEuZ8xT4E/KlB0E3lwCOaFNo+SBNKBqr
01A6sBRfXxXa/uHRUX60Usmll9eB+CA3LMA3LUfHy51rJ43yt48dHX9X+RDot2F/z7oPgd+677Wn
q5J+4KtakLrlYe32tVX9WtfDg5Xif2P1lZteGrl/w4urn1z4BPqw5rmknDWrNfzMDQfTtUC/8meH
PmlWn9wTsCfRn789avlVjdPPWshO9L/g6bqWMKR8Nih/Mxfmhy/OZxvMM8Xaf2PzlL7HNV7fw7wv
jxvzL8fKcUUnWi1ZaQD8VzP4LvqLUH4obH8R1x61zg1Zpt/i0YrG8mXl4DF538YTLvZvSCX/F1L+
6DUZlZO538gjUUZ2TJDuJ0E/9oNePQ1cpzlkUb4dY8PbmekqWF25odzd01F34Afr6b+qFjQj1lo+
5Bnx7qMPPpP3ER2Nlp+4tWaoy4jMZX3UnxOueHdrqxh46mu3gOcmPROXdaerYEw69ewL0PeukrtC
4bOxOfdLuI97O+4XIz63h662dKrK70/JFepOFu8NmHG/N+0TQ3xnH9ifPHn8uEjiDZBL1un4vbTu
i/4K/Ig7m93in+96ouPELsw5cAzn7dAkI3CgwIrJSvmQ+lX6sKCc3+Lq7KB/j/gaM0/dHc8yV1G+
IJ/85qcWn2zxj5YMGoEc4eO527V4PiMh6oubvdgfutFWhHaO234bHJh7wyeL4uvEWB/e5ypW3aGp
O+pFeVmW30XIiZTli5T92pi7Nu/+NbYxXcm6lmxPnajSeRQwfpam/F9a53F6EPLVO+WU7wZKlR+d
U1dQrj3PmxU9fL6NKcHiicR/U4MLYnZMohz6nY1NXTr5/N2loJt3U9DfpbRXwRhoD87z/HJRfiT7
6t3hDuJnj9BPhMUDc39wrC//ddy5XJpl0zOKL1gGsnW37jRDW8Q5z+E0o4Oxlj7ag32IeW/RZN5a
l9WXBz4d3Vvr/jpO56bqJf/+zCXaO6H0ATaPbvePtvz0c7/N8jcT1Qp7OtwiaXH+/Zxat5+o/WXI
FsW/x5rSAwOV9EGp+w98k/HJUgKxplT8rsAP/GUT+MsmF36T8UsLDM7WQs30eZHCu2vScPaxd7e5
uzo/UPK+DM8bUHW3VHE/9j/5hitJ2afsCIDnWM/2rv50LC75RSARcN3kMBviMNTjNFfRB9VB6nsB
xwsdtDEzS0X5akxUdmLOZJtXK5Tr+5V9QuI4/kVDW96k4V9Z5ROCRyZQR9hy3l8Jz75O7uKZU2IR
6evAVIkWixUPjWXJyxCnD0w11d7lmXm8LtomsYxqhzpK9utq+5z6WuucmmeBlBl5VuqdCFntcZ3+
LPsG2kADb0JaGtOMAM+/vNkot9CM1t0IfilfogNfw/8ZSGMcriK8fxPvX8L7t/B+A79LCgzUIG0u
0uqRdqPlS+5Pf43Lu7+36ETCP/Y98ftnqyr++tPjB9/4ycN1H79xvPXjJ6rq/p+Pj/O+ZIJTQi89
/zxj7a7EmhXllUjp64C7J54PPdwM3Fi5+qVNNYXSQD+CdSP1++iHhOXzbi8sYZkC5PMeCP0c1iO/
zmmk5Dv0hZC1iirCMllHuSPgQZWNZSL2d66sPKvsGggfvioV2y7Vl9Zk++OIrz/WuVt71gwRT2UQ
P04Ynkv/Wt7plk0RdVb1MywZVrfvfpN3o88tAX9c22Iqn22UZeqLeH9TelXsaZRnuaZzvC+gB5qm
S3RFEmEqTo8s2Rl4+ShpjWq761brPgGe/x5TdKyIeFs7aqfjuRfp7boUFStffWZ0ImBllli8WN0U
q5+10604jeRx3rDLP8K4f8i7E2WX32hGl9OP2D+ayg5DOxeby2/j3wnm/lf2d9TP5KMt4mveL51o
+RQpoo/qFZB/0O+0Xpv34n/C9Zuj71X0yUO/wdTrXOn7xquca0+jlkZ7ugj2muM63e8DrfOhridG
ZG2XpXdS/hReEv2GLPxvVnfdZBn9t7WMaGuBD+Yk22Vcaq84zvv6SbXTdXxrnjs919LbO4K3p1r+
Lo243PWc/MykzMK2z8XOtx23L43jLwP9I49Zh3K1KAM5co6uHZ1L2YF1elyj8oCqk3ceSdOQT9zB
dMsf3CuBDxN8aUcmWbrJjyoN/5Dh8A9dawQ+Aj39sGDCrI+urQx8dK0WOHLVfPz0QGSq75b+HN8t
A3m+WwYLfLccuMp3y8GrfbccutZ3y+HZSJ90hcKlB6ZODBzKmxSQCdRzvXMJ/ZPYsoOm9BLljJWM
9e+aYsFrmUwZqqSsvZ77YErQow/P9ah51YMgAO1uyAGb0yyfkKP+/DKVvdXWGdY9U/rji/vio6xS
nyh7T6CNNQ/Wl3TOtM7BWdb256e+V/tDF3UXql1Pb9unp/eyTzz7P2G3w/KzkqV9s4LtKcHZkt72
iymjvuzi+4h85+f2uQf9sI61T6SsNG+1vqmW+1zNhxFcDF6lRxueO6DWaWqwO2bp/ZUeXp8ypNYx
+U8dY+WP+LnHZ7a98EJ8M4y9YOk3LB/uW+x63j9r+br5e7xTf6CvpR8pAS7i/VneAdWL3GslZGhZ
8/KfXaDuoYCWBvJzGZPcaCtw6krHVC85N5AGF4AGj1g2D90X+jrkntqsj8dbCh9dAm/F8RVt3rj2
zCfeyrf1cdY6Wn6B0+2+j9XTjfOZhPYpK8X9aFPHB3lqI/EL+6p43xdvZfy3jeo/8No71v9X4nUS
p/Xaen3lD+nWTOWz7fkUS2er7lssyHTF7/cL/r+fQhqP/eT4/3c/DW64IkC56eCmiYHDTRKtH7Of
xvFajSbXYuNY/2OTPxnLZ7w2Vufqr7b1bkonaPt8vAfrMSWDZ+0JAck1o+/pWItvOQLv6Xob75H3
P7MgoM7OAOv900X5BehPG+/DMX5u3K+boc5kaYiBznAfeAAz/ZBdY/iO/hbpn6AL9VO2WKJT/6D1
NtMGYaIEIqt8oX47dsTtTmssf/nY4v94pz78eaxa9W0k9qv6RMt/wIdnlY3LIk2MXvooeA58PfNo
L8e5WZshGZ5C0Or50rAn3bJzrbxmt6v2ntrGehFX7TZPm1vy3qvM4v0g8Krg4wquEX/90R+srxSO
VemgFI+5xC2T52dJqBO838cYSzl9JIQL2mhjefnvzf/l976V/8v2/5ff+0r/l+3/z7+/edz30f+T
7+N4oDLXqqdeG18P+OizkUkSPUSdziTlF+KWOB5ZYqLeXKve77Jep1Uv5Yx4fQbq86A+z8er1xeY
vBPMOsO3sJ4L63h7TB2nz/su/kmAd4jO+6kVY+F+3dHAsw/d7ava2deSbZ15a2qvWrzC1OAxp7S/
iD317nTGaJ5StEZy0pLU2aoVW4XnvTPPxTayDPOa9Ixly3XHIvJbL4I/oC+D9/Dt6+C5xuvu37V1
KpnBnsettqagHvY39bXWi/R+Fs0W0uwiC28YRdTrR4DD+n8ooQO/xh7/o4ROfu3WQG2StIdTpHi5
Xt5njsTeuZG2fpEv+iNfk+jJryXim/AtNZYvjoafpkIeYdpsw890nn8/hDwtt+ur1zAWAurXDsjf
sd4zmdLuTQff+kfwihskFPm1GcoBfml6SmtgHCvq+1Kul+p/+6VMdr/pr/Lm/vjh/qTO7P6tEnqh
qWvTC7HafS8kQZY//fi+yE0Steq1+jOIusOaFLsZL0gMP9M1rG9kA9pCfvrfy6ITaNNp9+kExwpZ
5wTkHEdzax/LResL2ygXRgoc/tKtvo5hY1owXv8GwJ3cJq/OxVPVjfEx/SW8qzZNw8/2jmaOH/Nv
+H42NmfpV9r6JpjP9y1N7z5+GG0dSfj34wdRf9DwVa11Ro7fsfzHx7+lScZpuWfeo5Cxz5Bfx9zL
AWveGcvg/Fp8bKX989i0YSvtOfLLmNfykdhR9tPjTfZnSs7DJ7+WFDAZq9fM8/ej38UuX0ckL3zL
jzJVbItizr13JLauFj8JJ/g9viv8LDPwQzO0eJJMbtL1Zad+1Zkd05cf70o2V/E+M8/iw/rMuacn
pqed/r4rLZZsNjCPvg0i+A782DLvFl824fGScUxsHeygfd6jOXxVM0ALlR9PyJLlTdR5Tgl6z8Y2
qrZGrp2nZF6k0Rf2vUinboR9jKjY0+lFrCOTujrWATjjvQEFa1jvJdQ7oN4BzA9jqX0b81KRIpPp
q59zNwA42/GgNNAuUJ3rFux0/Q3Wp9TIXKhjbRX/gDQzd8tXeYec670C86cDFsqS5HrGGWK/aV+R
123FBTsPK+ATCC8PoPwA5r0cdUzJsGCFcHLgsP5zwmA/eI/B5Yb/xeefP05YpI22/qLvXuKTDN4J
x568sE5HxmidX8scrZNlOZcyUrlPc0pbuUPrVfojyLjekbwSc/Xrm/Jjse0qntF19ENh+SFXe6HV
8D8GWKhL8FWxH16n7I18E/K6/oU0zucLeZJOOOMd/8daS/3azTK5C2XllZbs2kheifdoXgnlLdZt
gJ4I5OjI3xmlpOvcG6czLHuIAexvwl7k3zuzyccC781j+26HFIdR370p4jdP5JWM3etHuBcNKeb7
MO2dkfYG0up6vSUtwG/6VCmhze3YffrrdOsc3p2508V1S7TnSYxpvTw/5HyZn9OuOitIPyOqXvR9
C3Br/zfNaDrmZ2SrL9QV6+yjXW0k9q/HRdJ7RXJ788JzhpaBB85BXV49J+UR4CHg0L2Uf1PoDykZ
c6Onp2zXcxYmxG0+li8I3Ih2eOegf6sZIgxni5YSwV6qMfRlssKVdvJXyn9Qg4/7zbD3mzFzLssw
P880VR7P5jiHV6i7XJlqL1FPQd0FBE+1dyKO8fuU31Fm5j5lX2oMWWZu9WVnqpgC2ef3YwW+H7D3
Y7+Rq/be6hHsrwv60AN6xTGc/xZtz7bbdn9+7TzLxnia+v67+J79/ckZy14v8k3Wna7y7kPee+P2
dLba027U9ScVM9lX9Z+8u0H/JdivwrM07JEfnItN3Qo89pJL9uIZotyXlS5784wEdU9IdtW86ovF
ig9L4kJ1voV5/SJgPbZCGnSUO/TOM9mcM/ou3HOWPjOAO9y7OzSzoM09csc+Wb1nk4ws3DdIm5k1
EzaZr+e9Sn2GG2t9GLglxXy+6ic/eV75hirCb+HyHz/8E6Pr4WnoB/E99cOHjKSFSci73bM725kg
i74za3e22iNGQlCbb75KW4sEeaKD/t8OAA5b5surw4Yj2LRJa6BM5Tae6BgETGr00wG5rjOleSjr
lec6boO8FiuU65PR78OFMvlDI7XoSBlwqUZdlfJ3XFUmWUM7R2LUR4YMcSZL4W7utxQ32qhbPSGH
/asQayw7UFbH3BQbCb1bKGOinvZzFRvaJ2akAI+kMM5EK2PiNeYtBu8+mbIy++hL68wGzltoqDFl
FlFnMwDY1rAvmjq1hvlOc5VnpGID9zx9UKH9hZ5Ura0s7B66y4U1WmdO9oDu14LuV9BGerVnk2ek
doNntW9hQaqW4un1tGHcC+tp3+KQyTdjDvIKpaHcqaeIFUekOh99Yn82GGaoNnlntvttPUd0mdOa
Lv48w1CyarlT5u2Q3CENa1aOdTKvK1+FMtWUaxMnHunbFTvcZ61LVvBa+v0BPY6X5Z3kLfLtMxx/
vDz5uWbAF/+D313P8XvsvNtWa+msD/C2bCm+Gbxp0c/pa/s1rjH21FOgFTHQCsaWjE1KBM6Whf05
SQHSaNLnQwshsy2W6MFvgT7tkNC/A48dWoj9shi/nERV7kWkDewwQwe/ZUZNZVuVG0zHuuYZMpS1
wddxNfrzFMZ/BP3IM5KG6l1rO0gfPWPGS/vYeinH+3Af70NEyp6vWizpKSbGvMGQEO9ccU5pT8F3
0naeB3S+mfcq53IWdazYezuw98izEna2XgA7nBfThhkdcMR7mC30W4W+cW9far8SbkiTTl2HcU2s
3Ee7k3T0i7QnSV5JOyzpCxUPCfhzJzFmjzQcAi1tfbn93gho6QBo6cugpdR9E0/cTJ0eymyfQrqT
saz5d/NvXEabZNTnQ7+2Y/55FtEPfvjRkbx57E++5utjnwz0aSvmlzSD5beDNgjgmTIy72+UPac1
SKq0Ud8j4WLAqj4kX+/syJPMocx3ftTxR5s32w55V5zgS9DGYcsuuYrzVOsMZydiXjzPSk4Y81Qr
Moc+THj3jPSfeLhTT1qW+oeYGucKPSNlw84N2W7SFJvG14LGD9o03gSN967evanApvEGddnKd4pk
VCLPLbqifT+NWfeCWGc9aO580HqWs+h5a/bgYEVpJWi6Rxy9Juh6WfiqIZ63vP1WrBq0MAW0o0Gw
Fv2P5t0g0pzNWINDe2KKHtTr2YqmDYJnaBKLrvWDrnF+SdvcwAldNi/pvoC2ca4E+YwdyPVlPECu
R5dL/GfAn0SxzlnrnutYfJX4PweeC2GdczHGf1J716JfB2dL1A+acnC2dQdhLF/JvLfOWHkDiuYs
mhWnXcxrtb8jj1mGdj9Hm7M3PNFxBu0+gDZHQLNeQ5sZKD+dex5rkO/U2uocei/vH5ZjDTTMc+3q
D9QadBrpvJcZpO+BfuE9/6ShzfS7WSD0s9F3cqtRSj+OxSP0X5ODKYxVMyZhLfC9x93ZwXvk/G4n
5mpAZs59IZ32tdOGZqKOVuxNL/p00NarHkb/12Nsh2db8Y1uRlnvRNkLvtX/gpHeSx9OL5x+fP0L
BZ0d5OlW67mAV/AOaeC7yGegfo6TfCDHmIMx5iq5dUrQZKwZ5b99rn8l2vjsv+UxP7B4TMbWxPc5
SMuTaWpsPWinCf/dhtErbhW7vc2jWePaPkMWcZ+27LrnTB3j32F8BRjfxzyDniENHuyXzX3N2ewP
z/q/iX7wbHfLDJnMs5+fKj8wU4IFmsUHuUYYA0MyeKeN8gnnsAlrWgGZW0uUaqcD+yJRigcxFw/o
zt4VmAvuh3b9R9k/0pMWPoY+sT91W+85s8Up1fXoj4n+1K7+86b6s7Huy6096apZQN7RKOX5+c1q
bbPttc0eKrfX9iTopRPry7ZbRmJzNiuZ3hksA4yoMb7zVAfX9CBwWK69rgexZ/9sn6UO2evOdSHs
sr4jKAvksfEIynGNOWauMdvguAnbtK87gvIDw7E5F64t2zoMuUhQB789Mpv+yPAd6juMfUQ+jTSe
9l5bvoJ5vx3zLta8V+rWvP/8c4sH9GkW/8k9HedBubd5xt7fumgWedA80Fbpas5eMWLzhMDd1pik
d380tvHo2D2Kvb0JdVMPGQHewdos+8pLsepfAIcr21zla+nngVsh8yaP8fX+rnmD0t+Q77bsniQY
adWVjSN1FyM8uzUSAwd+mBSIAWdNVecHepC0674vmSWMP7WjXRpU/J9EyHn4z7hXE4D/5mmZC++G
PLB/57yh735Dqj8yphQ18qwNsBLG+P+JMTP15GVt1VJN3PGEYZZu15NTEr4qxbwnx3pfzMKcgE9b
kGuWjKg1zbL1O7nBz5ZL6J8xDx8tN0O0z2T7elgWEd7p16822SwtW2fZxjMWLv0DXzn5iappyn9w
18NX40n84p1oltJ+Y/lE8fdjjNQZeaebJbWenuxSQyvSfJafR/IrLxb2ZBfGkublbcOYndaYtbB1
djq2TeoD+sHnbv6KzGHbZzD2LKd0DwJmarMYm9uM9hjD8zTIgry3A9oWzWbMbt0s/SBxeG6pkX7D
GSN74Wz0bwn6VaJJd3+Nb/0J8L/ur7vb2F/2tb/SjN641Psq93p/mRU3k22Rvrid7rZydbcu41WO
kd/y/I99KHQzppw0LMmS0Mef23deGYM67Gkjv5ONueIcxMdGP9M1hmPZ7YzddW1Czr0p2Sk8N7zR
kZ1y775ns8n7r3n+edX2muc3P3yl5ktLAQykoh4Vt2DB8Dzep+2fYMMJ5m8z8Iw3+YL5m2jNnzs+
f6bMyUoYP2+1F8xbDucN9Xxs3FT07A/yFi9PFv88jPMee844X5ynm5Z6h+NlvGn/b3vfGhbVdTW8
zzkDDBdhuIpAOsNFg2gQlKvRcECNxkuiSBOb2HA1QTHGC2nwyoCmIWISB01Nx7SgudQZY2uNJtLa
irm0RqyJ0NyavBW8KyQRTJMZAsy71t77yMxxxvZ9v+/78T1PeJ7DPrPO2ve911p77b3XkrNXhRDT
HbgfAO32PZR7LK4pnNoMx4G6rWb3u7YV8kIl7lneBtjf37tpB5wz0ap2RV5Vzdu1CNp1rX80bddY
TbT/nR+ydsW0MW43pInx/VG/pRHm6c+TFXsyScGi29a3Y56vkjGtr36zoR3C+qe8vep3HS/Komdj
Yljb4tjqgvGMNKIznaTlLGVzQ9TYMl+UyEE8wyB+GFcva2RLh4+/BfPcnWbLyDrnoHO2SJOYWdZb
mLUXZPWaABJirIoKQb+PGrIpKkda1Ru7NijECOXK1v0ySv8FzJckpjcqLn9PZ1hQVAV9pTPsMQBf
1X+Md3yFT+MOi1CWKvQtB23a8Y5o6oY53VVPmq/uIM1/gbndDXO7q16G38wuLNKpTdA5aIOgFsKr
ION/AeV8CugwvucBfesHHp1nxLNFfla8v94P8LUg40RQnzokrHoYszGMe6PVXswPe7Uv88OOZzOQ
16CO/nOgmbM+d6QjLBzk+E/gd/UIiDvoKKi+jaxowjAYeO8/HAUcJ/sU2iNk76tbEX8KtLGIOrPb
xq+NN0Z5AZ3WBBnzUb4XAmRqTym3vDhrFxGSahwgn4JssBnoxGptZMammKntVO+W9K4OfSRsIlSW
pnXup37E/ZT70yHIbwnwWCOkUQNprPaOzOgAHKaPubOry4sUTO13bI0G+fkCjs2mCDr2Ma2rxPbW
Z+KCzGyJZCKO8t2Hyo1+rQi7CnwBYWjTpgPWXl0gC52F/LEce0EeQhuOznExXZw/CMM4m16JMF13
/r0nwoR0IXdd604suwFkBVlDWvFMiVIPlJM0qnQb1z+0RIiHdY0ANALG2wgYa4UC6UH7ztUgd2uA
h9YYkIdC3WPkhrFQf+x7QgLqBZiHKD/GEq9ZpGmn+XuJJDUeg7U29Pv3UkBStSRUjIW4b5JokOEj
Kma+/Isoyp/0sLYPCg0pFCKovN73V6aHkv1BVg+FtQ3MDUN4YgbiKLI6/RaO5YyumCmgzaqApLNS
dBI9dw5yQDfIEldhnP8W+ReM727UOaIMBelkQzrZT+pCcvxZOrF/hbWD5Jd0DtqAxocxdBXmSSPn
fakwzr45z87lPiOQ7f3QV9EjbJnF1YxPnpHIdvQ/v0Ui9dnQZluEmFaXNj12Zxe2Tfd3IINCn+B8
obp2EoX31XpiyEtmlDOxT5cI5NAFRu/aMA1MD9sO0+mvlkwZ0LdXq6Xs/SiHvCzifTy8g2e9Wh0+
GseNHvdvRLH+jBjdhXJsDdQZ7cfh+SqUcx+G8hs6HZnFUkQrnrNHXQjaGUM/rrhnmhiKfCiiAtsa
7e9ie6McQHXD9cjzQF6Auf09lDUGynhGjOlC+8zFkA+ehcJ8UHadKjA/Yi9JQn2jFEHPSWD7GwfH
ZSIOyhk//47JWNjuZ6kej7V9LrQ7+pTDfkKfq0pfofyG9846oE9QfzjzZWPU8QGIvwrtMQ7FT7Wz
fSkcy7tQLh/XMvmcNIKOj06ONx/7FnVrbzkyFuI8hPEcAGO5gcpAN4+F7ukgCwPNPA/y6Qg+Li4A
zeyeLttRr4J+1nfx8zpYNyXOnO8YLuLNVaftPZS2xj6EN4vK2AHWDqr/ZGndydOZB9+AlxxCnXVT
myMNeQraJQmX0WYI0PyqVYdhjZdG6b0UbkW+dSiPmGbZHDuqk0gP+rBKhzGEdt/xG8KMDm6DA+IC
fUzLhrEe7nTW9IaNmpvuYbJ7cciLkU59K3klAR9u86VnqGKsnTCmIp3mhrGiKItccqTF8vSLfVn6
l7kPMBdfVtzmy3fKXdeXBZDxNCa89/N9vGg6J0VZz0vR1hkJeIfd23J3TK4F725ebAQ52qGFx9fi
eABklwHHDllry0QZHG1vFD0HNEC0ZSyCNULReOBFwGOLRdIMNCkE1iaHOoFHin7GNjz3ppwLw/Nv
TySDXLTZyzIZ7eiJJF1LaXeodfW37BwNzt8nQmR7OshSaAMTy4ZlZPdJh9OzObZ+di7uBeDH7s63
YD54Ng/zRrsuTwx6WbaHND5YDGV9TxSSFkE5c8ja3u1i44Mgr6Yze2PsTN6NfhmDe7XMlximX/0t
O9f7LVs7hXzDz7f5Qz06+hxpCMP2d0whpzsk4+QOH7w/T0ykf3k7WRc0n/ok49/OSrJFOiI3CLbl
7Z2oT3Q8n2+kul5NBco5GI/66yCitRDt0vgA/dAyfdINGPpJcDrH2OFvnIw+e5XzQGeD8iwGyDsW
8hBElgem3+HfMhltkBA5OEQmj/6apOjHv+J4OiSWaPyx/6RJc98oIr/7tbOfYNzDWR1ItuP5vGrA
wTRs/A5l0fRjOvyNezONgewOyOfotxLXrB3CPFhf0DWPPkCkMiS16zfuPR2Gb2e+pyv6tKhKRv1B
mGzHsUDP9wC8n58XjCU/tfXwvXwHtjnBs09HLSI/q+9F2Bkh5/uCTSCX0PuA/cKKZ7R4//GoReZ3
SgmkR5ifn4M5/foVoyVSEJ8lz+twbKT25Toc5nyDUV6D/sHjZXkeGTwagvB7NKRg2jl+VtpvyD4B
lT2+3hliQP8skB+eP8Wz+LkgYynlil/nPT82jISUlkWNjy0aMR7vQUyB77kako30NWFdwPx4tNMP
OJvKo8eXAg7ioa3vqYA3BfBytSQb58bIdSHzE6bOblfwX10aM34T4CpxjMx2RPZUiDMF4uQGkOx/
sv2XNnpPk5dNsbOiPh+o3FlEehExW7ajj1chRra3BMqWTURoxfPk27ZuNLcDfz0qSl1vNGw0z4f5
jvb2kE7WwPyuiSD2mh85nVNysheAZ/ky8D44pEdIaH0pCW1tCSTUfznOb/ye7OY7o21Weo58qMwS
v1MrWkFmP3R9I95zwnU/sSZoyOlz5wSTeBu7H0n9ym3ztqyFtDcny5bzpYKpblSu5RzQQxxzr37n
0HkjjRJJNt7pOou2bMZJlsu3aywXSon9fAWxX/QRmi/6C83n6on9tUHnOwwf07olELHeC55CIvbs
8QH+byQ9aOuzUCY97wC/HRUjW7akVVu8Y4jl9bQcerbvLInMGAXj8Wljoc0bZPnfGPU25Zzb20SH
35rrWgoPw7fmPS36w/hNBLp3b39uO3zL3nytMCuxfFkWfM/WlidnWa/ps5T4mF9iQq5l89gNNN9C
IvRchnJg/toEwWIde9eNciB+8qQ8S8rUKZZCo9BjwXO2AessNbr1lt0Bkyy7dJMtSrzASaJFN1W6
Kf7YNNkSCGsFqXtdQywJbM0jgfWjgJ8EpBEoR54laewUy9i0dy15stizGGjBIzGCBb+XJ4j0+5Kx
EsVZmraJ4WF5YT49N2mdBXF/HrOe4tYlbKC4m8dWA67G8ttJkyyvxUy27Em4C8rEykPgzxAg3KvB
/oD67OH9gPtjwiTtvbuh3XHtVOPU3rXQ3shHa3g71wKtEdAeOdFmoE1OTmMmv01SMo2kcVIJScwg
GuNkI/n1JPoN3gkR9hlJzj56NyKGhGBbYJxCo9hjSJTX4D2AC+TOj17VyQ1HdaQH7wcVQbwiiFd6
fk1DLZGg3cTTWJ5SIpjiK/0/wnZAPxRGcteNtBEPfSvlycJpjFtEave5w0O7OLhnh2ee0eYj8hdN
eWlWqYaYRkKIvthkGof5sFNo6CWYQzjX0M453nczAh0dScTWiz5i6x7UgQveXaNFen70hJ5oumK1
ckMe0MhYkKl2a8T6jUSqR1opE03rSK3ci3d/kHag/eynwuSskWEkC++ZTMDz1bCu8r62vgHXULXl
i2xx5SNtrxqICW3DoP13KUBqjSNe9ZvgEakum975a0NfDHgP9SlYl04rj81Ce5W4h3gM76tLIBtA
vWugjp3l8VQn1wllKsH9HigPno09B/OoprwkC+vXWR5Hdb4lUA+8u410xFhebOsoj7WhTeJYA6QF
ZSmF71co7/exqs/B4t16H/T7i/bIyIQKQhrNrvYN/4xn0VY6n9vFtXwVnscXSb1WkSX9ZGo7FPUg
qFsF/phG7war7CWOQjn5HXLg3Oc+B86daez9yzqys4j6pvI+4QV1nYo+rolhcy2J20xAbtC3CL2o
/0Rfzyg7YF5KHoYBRxrW75Lq7v51Zvtsuzpv4H0nCrXMdnUO7984qDf2AfRRdgnIHGibDfv4PJTv
PJSP7q9Cv0qbiC0efTESTX0eid9cCOWSqe9QGH8QxzmdWocjXe2jFXnVGDxzrGH3AO1nHTvQXrNy
rlyxQfXSoHt/9U4+5ynPuzjA/JlFUFsfoXS9h7YTO7kv7Aj0/zSI9wiHbFoostH9sK6Z73AcZHaE
w62KH9P1gN+4ZEKWcmcK26iJtxHQoDRlrCptA3D7FGiPEugrbA+0YYBthTIfxkFb4BhngPJy0kr7
AGSYu2E8oyykgXE8Ep6jeO5EN22NBm3qgoyIPuxKdY1RqP8+N+hIx3mOcTWoW+c2GPp5n5914q2K
32Dkmz70fHdoK8rSRSHbza42voiV0jnm48iEPhuroa5IZ85qyMEiwsZXLPQvyK71yIujud3At6Wh
7wb4roznaUALLkO7PAr4i2DO47i+DG1EfRUb8LyTV9dZoH/GAfSHArIJjEUN0dYbYazjGEe91wVu
GxB9gmC7S5AP2ufFOwjKXQG82xEvkA9LSJYJbQR0+gjj8wLk7LwYEgr9n4b3QvB+fw2/F1Ii2TJK
AbcaZKpIfsdkN7FlThGM+d5kf8gFiI93UhScPrpH7O2Pd4Z9OH4p3tXHO6EOR6ZAvPzPoo8SyAfP
ZuA5tBruKxTL+BTAX9WQYOVeCu6bQz75wfy+y25oL3d3WlBP+Crx8deq7sUovv8uoE+ZQUfmLigb
5g1jpiLXKe9OqkugNhOaZagfGy/7Q4qpH0yNfxG/j9oB9aX37Cltcn8XJnaQfVPuwXxJ7XgxGyg3
7AIqNgElb6tyL/g72nayha4BQDaKrSqxwbin5w7lD6M/UvgUngs2BByF9RvamtNAWl6Qlre1jtvF
Q9sl7A4y2n7J+Vjxv07tNr0TqnNo2Jqj4+1Q3c/5uxHe/64Z4oWK/RD0/RXHz0Sjrf1zkLaG0DPN
+SCn20uB18Xz72iHZNANLdWvIxb9OgEeWJtGEtyj3hELY9CAd3O75zSjvXlyeU4z3ulD+0FqGynx
xHCalcfWgOf+9gzZOrEXal3zVmiesvbBeT0B8ilecm9zmPHHhxtFoQL54Krd2SaUo7HuLxwJ1aFO
A8p0zdA0B89hBhuahjX78/HL7tExPxI/E8n2ksHCujwYC5WDbIyiPOx8t01JB9Zb6Rgf6yk1ZZv0
5ewOMvy+Rl6Z09wE9Ir6+aZ2pAR2V4uPoWN0b5LZJJMYj5iHZcL0lTTF8nub82CuKrxCcto7TIM8
QpuyKa+oacgwob0e42tQtxt5ht6UJ9rkdKZz9I4cn0MDaw9aYp3Snw/ti3ykMk46TW2d10ZkVTdE
ZBXVjrCh3hvotwXkI3tNBtrSyfm4JkO2Ax069HuJbMdz53gG/IXdxJR8zbED90DfhDY940dWxIKs
1DTI7rq9WCuaUNf1d+AreLe5qLbApidhXR3Uvliktbo2/DDe1fmVN9n+1FnBpCF78r11xnzjXUAf
vchBPfqEBVyRPHxYWk5O+xgfPmy8G+35yHbjXcSOc7uM321rBDieaevYI68hMH87pbgkbP9YMmIl
nePk51Fx9I4JGa/c18c229XvOtc7Ob05E0hWCH1Aq8UHbC12x8EyKONJ+Laa2+G6AHX6mRhxmN69
/pqN+T1nHDtWAt59gHMvPHReJoXqBI3cjOd8BA1pxnM2QNtCBKC1xWKlheZDffdWWgSYC5X5aZYO
tOMNZaiG9DHE8lM/m+o7e7jP4j9k+2WA+hd6wGYYRFuww61Hv8Y2f8gGvORgeQDHkxhukfeTlk6B
bL/IbbAq9e9W2c5UfMt3AP+vzCMmtC+3Efq6WsPs7NYMinUo76D8kEdtzxnbfiWgHTg294pD5GZB
YHboFJtY6jIXlxCTO1sLxaJsQfo3j/qOZ3eYQE6lMLzDhPfYkNbGkQdtohbvWETRdRGBcYtw5ffA
2r0WZ1ryd5B/ysSq7LPPe1vQDi7VFzr84PG3OB4l9qlhJK1IzKJ799/we3gPQHqoi+yE+YJ790Qj
Z6M97KJQ4LkgR+kDyO+1Y0iB0Vu2dDztazF650LoB2EehP4WY5Rs74C0G2Dc/Os+2f4opP/tA0CP
A2T7t5HkYBaUq2lwSvtnX61r+FgMbxW/v9ueB7JwYb++h2zN69NGwJyJlO3haLtXIq2HRLH+kIg+
O8Ld+rdbeNWx43vu/8dwG8rlWaYYSJNAfkfEmNZ1Ukw9ppN9GzlolEh9FPbHP6k+05ohRbQifSId
WaZIidijP5EsIz6Hur8hN0eNI/aYO2EO3kfsu6KhnTC/MaSZnBNMBNpy4vX1Dd9OkUwdYqGNFBL7
wo1Y3ghrp/hjmxAEvCMT+kb6ka3zTgg3QvgWtXuzAu9e5Er6w1Ffo74qwoo2G4ylxPTp944d8kZI
y1bYIG/U21YPop4uy4RzCm3+i3xOURsRMKcavcnvYexsRbsvsVtHmkjH7SaxowbapMY8CurkFS+Z
/gJ0VbMRbXDGWPGc8e6gppXRKCsPt2V2vMX86V4ONLadvS6aSLyxufOPzLYQ7oMUQz4vTSEmlOdj
QUY1OgqB1ol1b+P9Xy1ZAeOh4GAYSe8AWofnVXBvXNhILJFoh8xHtkfCOC1ncrn10leOHcH4ngNw
4IVqHfvQneuPKD2/0EP3oezIT/RboM2zgA4Sdg98l8ORgXQecRh/upv6GcNvuKdPYU1DMIHBPsR7
jApsl2jLLKP2OaSb7HOgLkmRQQw1obqO2ihbOO8L2vYakn0X6kyhXBd4eJmHeF4Ixx7K5ZemE/sk
Kab1l5LUime00Tdt/xXHwUvTZTuOwWjkbTBGYUy2LoR42GcYB8c+jvMvbHdD/aX6y/Nl+0s+5PRL
El2zt6K/uRek8Hr0WXFEFDZHCcJmnBMvSFH1OC8mBpCDOFdEPj+2X3GaHxpSEEGi6jup/egI6jv3
D/Cd5S2j34B0zLdDNXd+CfMG6zAeyollvPpfQ/b68dwdxsU03MWl5wSoTBJt/Qjyeh7Wc5UC3rd0
HQN47/9bwMG2Qd9ZMp9vCXyfxZ38KnQjT4u5QdMXclyUL0o4jcb77t9cdWR8I4VRHQrmvQr6ssib
3WMBWQ7kaJJeHUiyjwyw8XonjNdF8H6nwNoSy/7aFW47xKnM+WiDSAWbw+ur0Kc03r5KH2BboT16
bCusr7q90C/llAEqd+6H/tifDnInypz/2uhr2YdnAWBuXoS00B4GARniEsjWpcQYtSmArgXDWrBf
iE8F+iJCvrQJ+Bf6OpsG6+AmPH/vcKQ1gTyBsmNTv1AH8yl9MfCYq/C8izaZqF0LXyvuyzdCOtju
uH7JFfBsNpf56LrB+8baBc8NXRhwHMR7Ma/CHOPpz1PSxzmt2KFWZHyUfYUmYipVZDUug8fhekvL
zoLF9zOeq8i3KH91vkFMk0Vm+x3lvidR/zGO2abKFJntQef9EZV9RWsOyPg5IOPngIyfAzK+kAh0
GfLr/KQxqjiKNAtjQf4D+V5IAHqGNhj8gJ4lMnseNG0n+ZmeqzgbolPuAYbDGiQsEu9dhLfWAq+M
JeLmQ6JQ/wSkIUQyenYM+ON2gBnhibNVt+O9XxyvVy+DHAXjA3VOIcr8SiEr8H5wpchoZge3s3Or
fQHA3Y72srCtrqMtv/vkZqCdab8AGTYUYH7Up7mxrRu+fU/XkuGUFiQQ5oN7JKH+9JJqktieevUf
hBVlUfevwbUIttOzg67+3jF9TO9TSE/Bpbb8uW2foT2G97isHmbt63fsgH47aByPZyiJ3fgj2Y5l
Q9unNXGyvfUy2zNHmvwurzOenXK+d5mOsi2Mf6z3NlIThXe2472hv9CeZc4v2+RVv+nFPQi8S496
/m+pLC8mIc+Fubhdlkh6jZ9sOSdNhfUC6nVJa6e/xpIn2d6q8ba9VbIBbT2HU5uPuPeh2AaTYT7I
UH5c58FcSG3BM22HhdSpkVMn4h2Ewm+E1KYgY35HqDEK6Q2u99y1A5F/2Ya6Xywn5F2PeePZLzxf
1Mnrfp7e1Qm/KX8Dyz/pLLPVN6tQR1I78R4K0IsapDvb76VnGfDcOKbVMsyYf0Y1drgOKYnOKRgv
fBwlfQttxsaSJqkU+vS8NBz38tHuJbRdGLUt/pJiW4n3/U8EqoN02990nkBZqL3WR0J1XTg20L6w
aq2NeM9Ce/0XtQ/0J0ue07pYsWuP6+ApxgdtqD9W7DuTAYcuHdeQZJu5abe3qRfGL65r8dvFslDd
7R3Tms9KPmgXLmka0Lx3q0ptm2Be744kIQ4iUt0KxjsK8YoEdmaA6h9yQ3WyMcqG64ZakTQjTlyH
V3N7VbztIOF0RmVnFdeeTnYtTBlQDmrXG+rC2hTtUYVbd3Y7drRAen+FdBwgF2wHWfvshvXt1LYf
yDo55XE2lO3RVynqfSP62Rqr+OFQHcbLqcq0baN633Dr1m6uh3Bp+5M32Tmg96uhHB/zdTCmZ3so
VIeyfjaUE/hufvbL3vTsQTTIlBFUPzXCuprnYxRzPsbfCQTtEet68M5Py0TZXrmkyhZevsqGtsT0
5RNsm0Ie6EMd9itRcl8L0Ao8n/WgDwnGuI9A3MJQsqLlBKwpfNDvNVnC/CKNsKLdGoQ/GR9KfeGQ
Kn1IywmSfYn7y3Dhs2OGbPJzHhTmSueH7KlMQL2xTFbsgvW1MQB9BsrNx9CvnzfzgYp8BXjVChwH
4WR/SCDnNWV+eO8uwsrPL+RvIiPyU2Dc16JOBXhb7SDjbfqq21ZSn8SAF8nzwn0k3GPHcyZCFfp2
DKf6Q4EI4ytDiImnEVw7KNW9jLpL+K3HsQhzuFhZZzrVWxlfqKtGXd+FJ/XjlXVnPJ5bhTz0RFOB
uks97hlBWIK6IeCluD+O/DrOSXdJuA4Kxzvql320WFfcS9gfoqRbBuk+AmuPWki7BupbCOlOjcxd
g2uBIki3kadbzNMtZj5AqU7uDMFzzfKazVBnmGMrgLe05XE7nyjDoUxRA+sURZ7IvaGH1FA57ivq
x+7mfqX8ju4pC3iHjLZ1LO/XGpGdzaqBfs0VXftV6dNNtE/ZvoHSp38E2b6E92mJU58W0z4Ns4bz
fNAf5kbIoxT6tBj6cRv0I48XXML1a8ZB1t6oa6kZZO1yTulHJzqB/ShCWxu4XaU4rkOWeDkJ911J
7SYapNOUhgLvRf8iUwCGtqZKjPdnof9APOcgQEj9YRojslz1m3+4yf4x6nYF0djWZQeaMon01HmT
AsXeNNpLR3s/eC+2NA7kD6ARedp3dNfPsb2cXI2xjdqeaydUvsCzJLHclpYgNK00fc75gmjL6PwH
+nIDeTKT8Qi0K4NtMLTW47ZRuH8Dia/BOmBMRnAbVjL05wc8HYzbQ8+WMRt/Og3esbe9FcbyT7oO
cg+uxwpgDYQ04xiPh3tcGPcs538XnHyFXXyHmC6hjcYwY9slvWC5CO1wgfvFQX84OBY3fo46GcbL
kCch/wE5PamsqsjWSAS6f1FcZbDJTfdnwVp8vNwUkaXMA7RzRCLz1tThmR60E+dkexHSqJiqlftQ
l4m2NGKvPdyQS27WETt4iDwNx0PsgrubifHHh/neY4FaxqV2Y+eE6rBPjf8YsrX5AozdQ4Td1+64
N1R3Ae1GQZqYLtFOscd+k2dHfRPi7uV4TbNDdZ/z/cXXIHxB5H6pXHjebywieTlfsWndd04wZXO+
x/KOsipn3DDNY3aHzlEdaclCu2pAo5FHfvT2cBPqmhZC/Tqr0ebgkH1BtEfoqA6DJxyeCHiGW85u
FJpPXHXsSOmjvK/t6FUck0zmzYBxJrK1X77hXKQpmuro2G/kY0BYtpPSSJMCCxVoO+wnmnvRXnTa
znjp9AxuS7pm4wuHqd9K6L9QGn845YNhEB/PkB8VQysOeZNg3H9HWvFTwmRqqlfHNjgnmUTo87Bv
RBj3GlOmVkLdQMj1TOhn6uuVnY2TYcz+5SrTZ2A+pGiEqWMCsb+0sQDPnYQV0fun4Vbci34J1jZ4
X7RRiu5CvWjnBNlujJebDegTaR2zt4rzlI+xWfqxZIWAdtTi2X1pqi/CPk9JobodA5QN802Htvoc
+iEG8tcv8G72YveNrYm0/6OtP4GwUQqteAl4OdJU1G/F8zmL5T8H/fYC1AHtzmF/4rxshPbBe6nU
hxakNYO3Twt8P47jD/L8C2H98S6hdscprXgPaPJndlyLR1kXXOVneW46l8nsrCPvOk/t5O4P8ee2
JXEsHvvMsUM5eylRH0pSknLmC2lsLdCGp4C/yZR3elfI1HYOCT4KdNYAMGF/TZSy94e2s2v6pbqN
yKupvxUpiaYD/OVvdN8Y/R+K1ku4D6xDOZ2E4V14fI8NazSfXSsfuGHjjvO8zgHkeRqrYqOyi/M8
7G8B8qV6dL6Xd7PNqiH5xkZ1bKHWidB+Rm+8U8HuYKH8oa+Se4+xO1W4BqQ8EdJdgfu93zkc1/4V
L5i+682Bvtqfr+O8h53jDLdOIij7R1LZn82V/ZTO/6qf0Xwbl2VRv2ITcHyGWkfAO9LsKuCzJcAf
p0A9SqFNp3D+VgT8saN/aD8K6fUDn93wLxeShf4MoY+RD2LoLNcO8QtidZZ9qqvYfnYJ7jtxeQfr
5yzvKGNiEs+rRLjZTqugJZbb+9T+tIQkbOtRQGf+jjKjyOyt4L7TNdS/oC09p32oPMGWiXIU1fMO
R9sbqIcizbFFI+ZXo/5Wy3wcKOWJ/Myz3dgh/wp/dqHt8+NCdShDlohor475IYhn+aSthrVEn8P1
XAXdvzSOMBGu84mHd9wjLuFtg7pRDcBq4TuM/3nKOC/EvXDOX4wwT1ocaC9Pc0MPh2P6xlgedB3L
12/eW0lC+QPWrR/G4p0A2ccUW5RhgvSpn0es11ODDl28QLYWdWSaNP2FxxuJVxfqQvC32K85PhXt
OvJ+P0tQL8fs/GJdr6GvcG4Tr0kD9NXlXMmfLXGQLvUR1X+3/YadaijPboI+NXI+LkLf3gtIKp75
N6JtEmjTxMAbczU1FuBNorEhTGTjPDF8yNcIrCPs4nraf/mx68Ro3HND/RHOY4yzCvqY7osCfPln
rj7YcE5jnZXzsmWa6Xbl/iTyy41VJbbqTaQH10h5WmKCfjnEzowP2ZbD9JCm4hmSnwO+t8NBfT2j
PAU0uOFtHfp2Nbb9dbm8+m0i1qOOsMAoW/5OwuqBMba+t1RevQnPhhCvegfRUB+I02BeIW3D9RvS
Q+zfKRrZ/g6R6vFsNcyxnk1RuX+A/iwgg41tNY7Gtg7Hvt5OeJAuoQ4Dz4ejPID63BFo+xH4ezSn
b9UhpAd5V3UE6TkUUmsuRV/fIANNEEGuhXyqo0hPrSjWo57AgvejRGbntVoUuj4GfCwD+oVCvWMf
hNfo/TnRiuuGo7AOTYiW+6bCc4zvEyP9UPgG3ik5Azh5PnLz2tBGcz/wrneMxnw89yLr5OY82VDf
BDRM1sirjQ6fTFkrryZZuIZjZ0ByA1BHGmnNLS8+jH4f49F+KsSH8qUbfJitTRhH9dQPIc9zO/aP
D7XzYMouJaZCEtp1z/eOAkOonC0EwPpqzLGoWIdPBlmnmV+U2BLVMuiTYQiC/AcdabES5jfcinlp
eV5NA470P/Y7DhavXVVF7/JmMR/gylmjeHhwPKAvdjyrBGuWdDxTZCQSPV+EPiKKJHb2Gm2cn0eb
kuj3FtpQJF5JJXg+CecH6tjWDfmjK4I5UYNn6kGuUOgUnhFxtpuP464JaMSTHA/PsrWIQ75iqB35
T9k+J/pyUOzoWz51tbGP8Pouxw7n/J3XCQYfY9vDkIdeR1IJrElxfr2oSgN9dCiyPuax1ek72k/H
M0ctaGfTjQ8KWPOlwvq9QPFNR/0BOMWnvimcbEzDXLkhFzjL4+hHGHnIwZeJCdalByn9EFmcpZAe
nttCP0BE5GcKj5AVu+hYD+tC2FHue8xZ77z5E2onvU25u4LncZ7iMMUvWi+/AzHiW+Y3DecGfsd9
b4ePfFogteifAWVA6kusLnzI7v9xH9Zuiu+OvE+Z/U93/aDY5UffBH2QV6ZTG9VoSBrS33KfIdv9
zMcRsTqdTUgtRttm6Itu8OhKmOtLjklMngZ+iH5zklqA7qp9zhm5zzkj9yn3hrggw+jG55zyHWWy
QE6HAz+lPpXw3ESSMz1Geu3Dv+G6EfXy33Hbp+U+Q3Wl+xefuI41PI+LZ1Xpd+pXQuMyLzog/oFv
WZyvPmH80TkOygG78Q4rnrcCGnGc2x3HvAqBLuM5NaTNBkj7n58M+X9AXJTDMR7yXdS1Ch+y+ycY
R+J6fRJizB/H5WPqR0fl0+F9VX3QD49S17edvjmnKUOaUTTNm89RGEAWArlzcUlc7mJMg/r4Axml
KERuhjVzGsgwzc5tj3xtziXHDmUcot+JWL5W/he/S4Nn4y7C+Enge0adUHeqA+536C76S6PPDdeM
Pj+GND8EMmrnGGonpwFlMayj4UOjeSutxzv/cZ8RrbFtGu+zmk/YOHD2Q4rnkqh/RPRDgesgwM/m
+E8APp6b0upaHrwC5fabRoJHx54wn5Dq8mcI2lmJx7T1VxyONq3gW++IP2rp8DlGz6lr0VZgcQu1
n6klj/zadxBw7HKDL+CNHniiPWcgqCcPxoGf8VKb77Cp7TOCZ9T7Ad5MIbdBK/hZrzil5TtQ2Z5j
1/eg/wW/gantFD977gFP+HVAn3yDW/7hP5DbnvQeCe6WkpIKhTW9FSNPmgOg7HU1T+dDeWdtDq43
3yPMbYM6WK+EbjF7Ss8Z7lxHtI+B41RbYHwQ8nswCdpGy9vmHkhfe8z3Rtv4rtPP1w74usRH2GWH
K6wjqHHSZR+0cXupTS/4dtXSNac+SbmvdUW6TOEitIXvwLz2E5Ixf8axGa2jBWG8YeTxqBt4Prm2
HC/Sc8XxNeL3dcQ3PkjHPaafI2drhRH5l3NIdifki/pJxzvC6c6N4r5kcq2te8zdli/HTbPMgP5q
hDSChMD6xfDuEAL7UuD969sbo44CXC8G9n01sjEq0ItkOKSArq8grzOCtg/k0YIZwrwD3fEE6vVX
Wi+HNKzrDJTjbfhWDt++jBfgW8tkyJeWNzB7bttzQqB1mUAOlQt+JyxCwAmtkNuWKGiteoH05EaR
AjqmVgzFSYY4v4U4zxFyyBCz614F/hzE+Wo4Ofhbwdf6XCQ52CgM68I2WJy62Tw3td78XOqz5kT7
8vagvuXtr6duMd/xJ7khEdacuj/LDc9rIfz21LZ9/zq57VTP+vYgIahiCZTHX5xzAGUNhyCuOOtL
Cq5JQbNOw/jq9SLzdFEkJHVUm3ll7IfmFnj04preUyM/MM8Vg60r7NXtvaFGs0631dwhjUuqoHCd
NTWuBfBIzzWfxqhkMdDqgPG5LPg5c1dovfmUoLNugbxHw5jbJ8w5kORje+uEELC3QhhmbvVtenOJ
14ltJwW5oQLy13qR4JlCAOokwupgzP8enqPQXlpBCG6A74khdVHB7wnBBihjj5SatCW2xTxv1Gnz
Pgj1ZE1viIh7fFvM+4Rg6wxRO+vZ4GfN3UDjsC0++M6R/gGkFxzS8g8s69eQZhukOS7k+agepzRP
8TR1cc5pPmfWQf3vE4NmfRi81fwVpGkF+tcl6a3JQPdc6md3vLlZCOzaK/j/Y7bgb93iSw5Wp87p
Rd31bMj/MXiqoU5bIP/Xg7dEzYEybEkl876SxibNjD1proBn38hT5kZoQ60QMOur0M1maCvrLJjf
V6VAK9o1Oel4Pl8vBFSgniMRaIcjXrJ0BA2NpQAvssKK/sYg7edGkJBuSPvx2FPmM5Dm60A35sA7
lvsU0DytL5nXDW3+OPTtKcCFMpm/DH3WPBPK8DrAL8ceN1fQ8pCebujfM7RcftYvoW/Lg+vMfoDT
JQ2zXoZ5vXRgSvscXxJyNJisCJg8943yYSe2PQPjFm2KQd/+Hu+r4BmCmcOmtEMae0enP2PG+2Id
oUNlv/y94xrSWuU3zoU9kMYemBd7hIDNiwW/zdQuuf8QjkJnrgKd8YW5nSP43URrTgCtQTjS6SSg
Na1Aa3AuLj52T+tMoDf3jHw/yvDjZx5U8K9Ksr0Q6MJVoAMQr2/3gKNAO1C9jawm+QqOQwI6Iwn7
ugHn8pgplivj8iwzkbZI2q5GiFMB718CfXFIvvDbv+91oC9bCMmgdhklVnakCVAnK9BVax0920L2
XYnPtXSNkS2FgvbqVChvjuAPc96vzyowP51KXFo//l4NdBTw+zYTVxyMS4SZfXgnVoEdHkS9FvrL
loBOeu077ni+4bfwXJ0y29KdM8viC7SkC2jKHYJ2b4+khzkY2JUj6v+AdSnnMD3ALgu6EwgH2tbw
FdCd30P9hsFcAwElo3OjZl8ntEvv9JmW1D5sk5CuHBLcl+cDY0Gcd+Aqpad/o/T0a6jH1mMr2k++
d3LbPmHugcWCr3/ghhM7twi5B0YLQf7ChmE7G9b77SQb/rbTtP7Eztr1w3Y+u/5vO08Kwl6SZjRv
EUL2Bm7w25mUYTLriLh3X/qzZj/Rj4bPisa3Wh1Ph+wbOLFt5sDJbVsGTm07BWN9jODv/z7MI2i3
igCR2Qvp0pCCx2DcOqTALl/gHXugb3KEgL6z/jBmYfyWQJvthbSc486BtbCWzkFmsxXalPXNlHss
OlpvAvXWUV5xmfIRzis43riJc9uArliDRHLIl+is7wO9YOnxMc7xRsOYGS34z8oZEFZcwTvP8T4W
tJuofA+CdIJIkPU+LTl0D9CqZ3yUdDht4HgVA0LwB0AX5sLTI41JaohtNVfDnP56JNA8oHun4bcR
acHI981b4MGyHQDYLHiAVpp7Qk1AG96ndH8cfOuRRieFGE6blwNdRHrvgDn1O4h/L/CBXtxPxrRj
T5ufA35ggXjdQJ9bgS5ehTG/BXjDMiHEmhS8GWjOM2Z1u5d+4yh4Bvjm+zA3noH5fw/wiZmC715t
ep35arzW0hE/VC9KN1YM/b4P2mCcRA4GQZs+DuG4weXtv5PIofuc+ArygHw3PGCmW76ymfIV5AFz
gK+g3RQ8t+OI5/SL5+uI97J0DB/6jWNbP3Fur3DFUbAV8j0NzxnIWycynpYSsjUq+C9C8NeCbpaS
/9e5JFjhbad4GXqh3U5B/tiO3VKINQ34T4pA9uve/kn2crzvtq5Ji/npYsh8eV2hVk90VM+Quy5Y
a+J6RRV+HcKu4Z7eOtzrvoFf5x6/Ywi//z/BbzrO8a2Q/nHA7+L4xz2kP4Tf/x/g93tIv98Tvof0
PeAbjIYspb4GaM8UaMfTyl49/3PF7xjC7wf8/n+H33TYCb8O0q+7NX7RYafy1EH6/wa/w6bUF9I/
DvjHb4lPXMsTTHT+qeuC6n7nFMcV37U8FL//VviGofJAfwF+PaR//Bbp34zffyt81/r+W/yUm8pj
vWV5Uopuxr9l+jeV5yb86/OPWP71kGD5rlS02NdKlqawa2+iH4kEsrohmyxryCLrGzLJuoYMsrYh
naxpSCNywwSyvOEusqphPKlqSCU/a0ghTzSMI483JJPihjvI4oax5KGGMaS8IYk82jCa/LghkTzc
cDvJbxhFVjbEkeoGL0hbIFvbikhWhmDc2uZlxHOD63rjoeyxuqeA1izqHUmqD5Q2jTDt0tWY0f9q
AtlwoAbe9eSx3gSylr8vhfd1/H0xvK/n70/C+3L+Xg7vj/P3Snhfw9/XwHslf18F70v5+0p4r+Dv
pfCez9/L4P0++p4jYXkKGJy+P0jfHahjJj+h72fo+wL6TnXP5AGeTlVv7OwwK7Qv/V1Nv8ksDk3r
EfpeSOHlLD/6/jCLT99/yvIT8P1eFpe+z2T50ff76XsjfZ/O8qLvM1j69P0elj59n8bSp+9P8LLK
vQmaKv6+HOq/jL+vgPcl/P0ReF/MykP76W5WHvq+iOMsAZwSli/A48jCA7kU/nivgaw6IMB7LMk9
UEzvAKA9lzwYi1Ms1+cz+xMaktcg0j0CY5sPPFq0swOPHzz+8KDdnWHwBMITBI8OnmB4QuD5ETyh
bM+D7j3gHsRweCL5/sNP2d43GQzS24hobJvwhWMHMWjn4znrQVjzG1pGZCtneoumh+jw/oFyP/H6
2j9ZMM6oL5guVZaMbfFfsDOgErwXiXkHOl8mpnMfCBb0HTgSz0c66ZlQV6TWbQ/t87E/gdz6T6v6
fXhBHA0XTE5k9PUn7HcV/133IPstq+KffIjBjekGGs7l8F9CAe6A8NOxDD6bw7+BB9aBpCKFwSdz
+K/hGeEGDmsnkuCm/Er9ji9l+Z/m+T/I4efhuQ2ej+90LRfCvPA7jxepqo+NwysfY+GmZSx8aAJL
ZwbHwwvrgW7y/R7b7hblDTgU5wJX51+3ln1/dz0Lp25g4cwcls99HO8Db0LC3cAHPMAHPcDfhcZI
9AAPgTAticFncfhFgV7oJq8mMPgcDu/k7aqGX+Fw7UTXfnidjwM1HC8g/Qie7ctZvV/i4Ss8JDz9
Qo5/v8TS//M413xhLUni3cA3wjMGntsnuY7Ly/CMdgP/FJ6Rt+ivRN6fVTxc+CYLr9/F0rmf40Xx
sRec5trOrRq66CUPZbm28yZ/Qka5gT/rz9J6O9XgMh/3Qr8Eu4G/K9CDlCSAz6tADi/m43TX/Qwe
r+Dz34n893f3u8ZTf1fHv38B+x3Gfy/hv6OUevHftynx+e8R/Pcf+G+lndv47xj+u5L3zzxl/kP9
ktzAT6AxFwg16axkOlW/bVke7za96/BMgWdsBoPnc/gLPB81fAfPRw0v9oBfCvDM/6BcTXe5xjvC
x60avtsDfB8849zAf8nxzckMXqDI03ze/S7FtT18BTYO1XB/gN/uAT7LDTzIA36QB/xwgY1hNfw9
4r48fyXu00f4PW7gx+GZ7gZ+0kM6Jz2k8zeezv+0Pxd66LeJfG6p8wH5iuKr4T/ncdTwDfDkuoF/
Sdyns8cD/HeE8fEvpruv33kOL5/BwrB7WOgJP5F/X8rDyJkslMa78tcT8ES4ge+Hxw+e5kQGj+Dw
YE5Dqvl8C+Jw5MuxmN+njIpXbmH52Z5l4ce3M/yHlPRFxpfU8L9x+AJenrs5vFFktEwNX+vN2k0N
fwfgCPkw0ZUP3MH5oRqOtCLUTTpWb0ZT3cEz3MB/5c3GlRp+wIeQu9zAI7WMZ6rhszWMtqvhczRM
XlDDiwA+zA282AO8FOBxbuBlGjbv1fBFHuDLNIwnuYMHuoEv91CeFR7gKz2Uc6UH/J95gD/pAV7l
If0qD/irPbTDag/49wMcFzAPT2bwezk8hstrZQmucsTTIptjavjznFer4Sh/DXMDXyiwcauGpwps
LqvhaQKjryfjGDyXw0vgiXYDX8zniyf5e6lXglu4EmoiEtyul5Tvr8Td+nvMPxldUdfjR4CQ6gYO
a26id4cvMn6shseLbFyo4Qkik1PVcLuG0RY1fDxvJzV8nAf4GA/wWVw2VMMf5HxsHx9fUzn8ET7G
1HBc7/m7gU/0AM/wAH+c8281fCXnA+7gM9zAV3GZVQ2v5HxGDd/AZVo1/CCXV9TwQx7Ks5nLGWp4
PWHjxB18nBv4r+BJdwOvRZnUDXwTX+eo4U97gC93kuHdrqP5PGrh8+XFeBaq5+t8gY3zkXe4rgNf
43TImOS6fpsG+Hlu9BhK+PqRUWyd/ScWvpjrup4757Q2cRdfns3iGXnoCa/lEPue8Oat8QpuY9+b
brs13rt3s+/dPFTLH/7e7uWSP3kx+IVcV7nhkjC0pnKbnzfLJ3Uki3eXooeR2Px8PsO1PzJERuPU
+FqJrZvV5brG+0wNn+bF9Dk/u8N1Ha/I3Wr8tVzuUusncr1v3Y/7xVu39zeOkbf8fsSLxd/wMMtX
0dqE8/A3Wa7jKkTD5mcTx4/m8JEe8N+QGI66Pf/szeaDGr7Fm8lXWV+PdCtXl3F4zDUWLu1h4fKR
rvnu5HoCT+n8/Q1W79cPsnAhH+ee8BP+yL5v5eGLR26N/1I/b5EBHg6y8OM7XPUc6MzO3Xg3+zC6
oMjzms9YmMjD4kKGn8Txwzy0f5XE1u3u6EOqG/hvOM9Uj9vHRLZ23j/aFT8U2jkZx1mWqz7zCC+b
Gv4nPla2T3Rdf6Vz/c15v1Fu6WyAP29/Hu4JYGHjeNd15WSu3/KSGbyIw097KOf7AstLXd9EkfEb
5U/dv0d4/h/yUDeMhTE8rPqS9ZNBFS/Nl30v5+FsXt8wPj6qZFf59THovwkQdmS4rg9HCGyeNP1z
pNv26v4rS9fWMdLtvNftZDO9m9NrdTnJj0bdUv6r+jtL9+JEV741XWR0b3Smq14Q+wHL+wrXLy91
0seg/PFVieHG+taZ/iSo9DcVnDer4Y9xGWrNGAZf4CS3D3MDDxTYvBuf7QrXcvlSDY+Q2PjcVsrg
etW8U+O/wOughj/vAd7kAb7LA9zsAb6TwwPjGfwnHP4EhwtcLil3knexX/7E6ecjHG7hehhzGYOH
qOqrnnfzefpq+J3EPX2b7M36RQ2/ywP8MW+2blLD13vA3+AB/lueztfJrvJZKdf/qeFlAqMnavgH
hM1Ldfsr+oG0O13Hv4HvE6np0g6R0cmcPNf9FT0ft9EprvJAiuAeniywOVzO+306h2dJTN5Qw/US
q68afpvE5GY1fCxPJ2EUg+c4zSOc7/s5/kxlPeDLxoMavt8D/DCHq/sLmWC8G/jTXqyN1PT8Tb5v
o4aP4+P53UcZPJbDhyt0je8nLFH2kbieuGyUKzyFrwfUcD2nXepyvs/luno+TqYp+xu8f9XtXMv7
1xPdNXJ55zIPF/aysIyHS3k44zoLt49l65GBctf9BaXeH/B6lPHfjwqsjmo55XuRrYs98bWtHJ7w
lau8maXC257F10k8/CzNVQ6YxOmyJ3l1HZdn61ShJ/zt/HuTKvxFBcs32YkOuqNri7k+SD0+rnC6
0FfhXg5LHefarnr+jEl35Vtn+DgwjHZNv5SPpzi+r/wwh7eLDF8NP+wBvscDvJe4h3/J4b3jXeW8
URzul+W6XhrhtEfmTk6K4XKNOce1fo/x9NT8qIDzGu9cV30dziMcsz9JdJXT3uFj2pPcaOPwXpX+
74LExlnYWffy0ya+D+vp+4t8v1zBS3l4NGsvjp/Iw0k8VOAFPFTP+zclJm+q4b/1AN8tsTGrhv9B
YnK9ev6ul9jYVMNXeYAbOVyd/mUP5en0AP/YQzm7OT9R57uc693V6+B1GsZn1Ou8L/i5iXcWMvgX
81l4jYcXObyFh+cWGlzoRTv/fYqH/1R9P85/f8rDyAIWfsjTf1mFr/y9x+Ef8XDDMhZeVeG38t+f
8/CKh/RSOka5hEXnWLj8El8P8d9Z/PtcHm7lYeKa21m5+W9DJwtn8N/7z/J1SSHDSznPftetZpSt
Y6fhfxTuKR7tFj6XwxesZ+nalrKw6OdJLvX9lJ/HOc7D5RfjyP/m79qTrunu5/krcCOvXxUPE+9i
32UeKr8NPDx8hLVPeUmSC1/+3/5JPFTSk/4P01H+ym2MzuyXWbkd/I/88PfD3w9/P/z98PfD3w9/
P/z98Pf/xd8Rvq+8n8ut+x93Db08xEv76Pb/UT4LOf6Cj7mcuz7plviiG9j/S1lTWS8wBRTkrmE/
W+K4FmLlE6sqSw0/W7Ry1eLHlxlSk1NTUpJTDYnjU8rKylJSM1MN41PGZ9yRmnrH+PTRZPbiZRWL
Vk40zJ491TB+QnJqcrohsbyycvmqiePGPbq4svyJkuTSxx8bh2nesbR42aPjli792WN3LF/5+JJF
pZXJgGFIKU5Pz8xeVJKRll02IWNCWnF26YSU4tKszAkTUlJKS8dnp6U9UpySmTKaTJ8yZaIhcfq9
Px5tyE5OS04hJPnR0tLCRVWli5ZXFlYWlyxdRJJXPl5WXFlMkheVFz6ysvixRYXlZSuHfpHkykVV
lSR58bLF8P8RCADCIlSWrFrFQIXFK1cWr2ZIyjviJK9ctBTSh1wfh8jwY+XjhcuLy8oWL3uUIZBk
mgZU+LFFywBlVfmqypVQrv8r/SbwRxkvWaKBh3y9MtwVX6OKH8rjj+e/m0YYeMh+5z/riq9TxY9W
5f/NawYe8vk14tb5j1bF399i4CH7fXAHcauHVP4m8Pjeip6D30NZvoCtIBdc8Lpl+bNV8Y/fWB/7
uMVXlz9HFV9ZX3/6H8afxuNL/MPlyaN56OOi5/VU/9kcpsQ33FhXs/gp/yY+6mODnNa56vhaD/GV
EPWbgU7xE2+s731c9Hue4i9R6s9/yzf0BCy+Mf7W5X9SFb+F6yFailn8Pf+m/uuU9ruhLxjNQxb/
xWE3zzfnv3pV/oq+4UZ8/1vnb1LlT5ZxOryMxV8Reev59wue/013hnj8vcR9+ZWw0YNuZC+PbyG3
rv9/A6FF1CUYdAcA
'''))
if hashlib.sha256(data).hexdigest()!='c579753138f63126ea4bfc6bef5e6950ce9edc8296339dbc3ea5b75c30719a7c':sys.exit('Bad core')
pathlib.Path(sys.argv[1]).write_bytes(data)
CORE_PY
 ;;
esac
if [ "$compact" != 1 ]; then
 rm -f "$W/luci/www/luci-static/resources/view/cudy-travel-v3.js" "$W/luci/usr/share/luci/menu.d/cudy-travel.json"
fi
if [ "$lan" != br-lan ]; then
 for item in root/usr/libexec/beryl_devices.py root/usr/libexec/beryl-fw root/usr/libexec/beryl.html luci/www/luci-static/resources/view/beryl.js; do
  sed -i "s/br-lan/$lan/g" "$W/$item"
 done
fi
panel="$W/root/usr/libexec/beryl.html"
sed "s/@BERYL_MODEL@/$model/g" "$panel" >"$panel.tmp"
mv "$panel.tmp" "$panel"
python3 -B "$W/apk-builder.py" "$W" "$pm" "$compact" "$python_deps"
if [ "$pm" = apk ]; then apk --allow-untrusted verify "$W"/*.apk
else
 for pkg in "$W"/*.ipk; do tar -tzf "$pkg" | grep -q 'control.tar.gz' || die 'Ошибка сборки IPK'; done
fi
if [ "$mode" = --build-only ]; then
 echo "Packages in $W"
 trap - EXIT
 exit 0
fi
if ! uci -q get 'dhcp.@dnsmasq[0]' >/dev/null || [ ! -x /etc/init.d/dnsmasq ]; then
 die 'Для DNS YouTube требуется dnsmasq.'
fi
[ -z "$(uci changes dhcp)" ] || die 'Сначала примените или отмените несохранённые изменения DHCP в LuCI.'
if [ "$pm" = opkg ]; then
 opkg --noaction --force-downgrade --force-reinstall install "$W"/*.ipk
else apk --no-network --allow-untrusted add --simulate "$W"/*.apk; fi
logdir=/tmp/kolynchek-update
mkdir -p "$logdir"
chmod 700 "$logdir"
journal="$logdir/installer.log"
logstep() { echo "$(date +%T) $1" >>"$journal"; }
if [ ! -f "$journal" ] || [ "$(wc -c <"$journal")" -gt 16384 ]; then : >"$journal"; fi
logstep 'Начало установки Light 3.2.7-r2'
oldpid=$(cat /var/run/beryl.pid 2>/dev/null || :)
case "$oldpid" in *[!0-9]*|'') oldpid= ;; esac
for f in settings sites devices via.json preferences groups.json protection.json link.json; do
 if [ -f "/etc/beryl/$f" ]; then sha256sum "/etc/beryl/$f" >>"$W/preserved"; fi
done
if [ "$pm" = opkg ]; then
 opkg --force-downgrade --force-reinstall install "$W"/*.ipk
else apk --no-network --allow-untrusted add "$W"/*.apk; fi
logstep 'Пакеты установлены'
if [ -n "$oldpid" ] && [ -f "/proc/$oldpid/cmdline" ] && grep -aq 'beryl-panel.py' "/proc/$oldpid/cmdline"; then
 /etc/init.d/beryl stop upgrade || die 'Не удалось остановить панель для обновления'
 n=0
 while kill -0 "$oldpid" 2>/dev/null; do
  n=$((n+1))
  [ "$n" -lt 100 ] || { logstep 'Ошибка остановки'; die 'Старая служба не завершилась'; }
  sleep 1
 done
 logstep 'Предыдущая служба остановлена'
fi
# YouTube DNS
yt_domains='/youtube.com/youtu.be/youtube-nocookie.com/ytimg.com/googlevideo.com/youtubei.googleapis.com/youtube.googleapis.com/yt3.ggpht.com/'
yt_key='dhcp.@dnsmasq[0].server'
yt_servers=$(uci -q get "$yt_key" || :)
yt_changed=0
for yt_ip in 9.9.9.9 149.112.112.112; do
 case " $yt_servers " in
  *" $yt_domains$yt_ip "*) uci del_list "$yt_key=$yt_domains$yt_ip"; yt_changed=1 ;;
 esac
done
if [ "$yt_changed" = 1 ]; then
 uci commit dhcp
 /etc/init.d/dnsmasq restart
fi
# End YouTube DNS
dhcp_result=$(python3 -B /usr/libexec/beryl_dhcp.py)
echo "$dhcp_result"
logstep "$dhcp_result"
mkdir -p /etc/beryl
chmod 700 /etc/beryl
ip=$(uci get network.lan.ipaddr | cut -d/ -f1)
if [ ! -s /etc/beryl/password ]; then openssl rand -hex 14 > /etc/beryl/password; fi
if [ ! -s /etc/beryl/key ] || ! openssl x509 -in /etc/beryl/cert -noout -checkip "$ip" 2>/dev/null | grep -q 'does match'; then
 openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 825 -subj /CN=BerylVPN -addext "subjectAltName=IP:$ip" -keyout /etc/beryl/key -out /etc/beryl/cert
fi
if [ "$(uci -q get luci.main.ubuspath)" = /ubus/ ] && [ "$(curl -s -w '%{http_code}' -o /dev/null "http://$ip/ubus/" -d '{}')" = 302 ] && [ "$(curl -s -w '%{http_code}' -o /dev/null "http://$ip/cgi-bin/luci/admin/ubus" -d '{}')" = 200 ]; then
 uci set luci.main.ubuspath=/cgi-bin/luci/admin/ubus
 uci commit luci
fi
for cache in /tmp/luci-indexcache.*; do [ ! -f "$cache" ] || rm "$cache"; done
/etc/init.d/beryl disable
/etc/init.d/beryl enable
/etc/init.d/beryl-guard enable
test -L /etc/rc.d/S99beryl
/etc/init.d/beryl start
/etc/init.d/rpcd enable
logstep 'Запуск панели'
rpc_ready() {
 schema=$(ubus -v list beryl 2>/dev/null) || return 1
 case "$schema" in *'"state"'*'"apply"'*'"sites"'*) return 0 ;; *) return 1 ;; esac
}
if ! pidof rpcd >/dev/null; then /etc/init.d/rpcd start
elif ! rpc_ready; then /etc/init.d/rpcd reload
else logstep 'Регистрация rpcd сохранена'
fi
python3 -B - "$journal" <<'READY'
import json,sys,time,subprocess
from pathlib import Path
sys.path.insert(0,'/usr/libexec')
from beryl_update import VERSION
def log(msg):
    with open(sys.argv[1],'a') as f: print(time.strftime('%H:%M:%S'),msg,file=f)
cfg=Path('/etc/beryl/settings')
enabled=json.loads(cfg.read_bytes())['enabled'] if cfg.exists() else False
deadline=time.monotonic()+120
last=''
while time.monotonic()<deadline:
    stage='ubus'
    try:
        def run(*cmd):
            return subprocess.check_output(cmd,stderr=subprocess.DEVNULL,timeout=10)
        state=json.loads(run('ubus','call','beryl','state'))
        stage='панель'
        if state.get('enabled')!=enabled or state.get('update',{}).get('version')!=VERSION: raise ValueError()
        if enabled:
            stage='запуск туннеля'
            if not state.get('ready'): raise ValueError()
            stage='API Xray'
            active=json.loads(Path('/tmp/beryl-vpn/active.json').read_bytes())['routing']['rules']
            import beryl
            if not active:raise ValueError()
            beryl.verify_rules({'rules':active})
            stage='TPROXY'
            if b'tproxy' not in run('nft','list','table','inet','beryl_vpn'): raise ValueError()
        log('Проверка службы пройдена '+VERSION)
        break
    except Exception as e:
        result=stage+' '+type(e).__name__
        if result!=last: log('Ожидание: '+result)
        last=result
        time.sleep(2)
else:
    log('Тайм-аут: '+last)
    sys.exit(1)
READY
if [ -s "$W/preserved" ]; then
 sha256sum -c "$W/preserved" || { logstep 'Настройки изменились'; die 'Настройки изменились'; }
 logstep 'Настройки и личные правила совпадают'
fi
for pkg in beryl-vpn luci-app-beryl; do installed "$pkg" || die "Не установлен $pkg"; done
lan_result=$(python3 -B /usr/libexec/beryl_lan.py) || { logstep 'Ошибка проверки локального домена'; exit 1; }
logstep "$lan_result"
echo "$lan_result"
if [ -f "$0" ]; then
 python3 -B - "$0" <<'RECORD'
import base64,hashlib,json,sys
from pathlib import Path
sys.path.insert(0,'/usr/libexec')
from beryl_update import VERSION,ROOT,write,CONF,LIGHT,read
payload=Path(sys.argv[1]).read_bytes()
if LIGHT or read(CONF/'channel')=='light':
    write(CONF/'channel',json.dumps('light' if LIGHT else 'stable').encode())
ROOT.mkdir(mode=0o700,exist_ok=True)
write(ROOT/'current',json.dumps(dict(version=VERSION,installer=base64.b64encode(payload).decode(),sha256=hashlib.sha256(payload).hexdigest())).encode())
RECORD
fi
# Apply on next Tailscale start. Preserve a remote LuCI session during installation.
tsinit=/etc/init.d/tailscale
if [ -f "$tsinit" ] && [ "$(sha256sum "$tsinit" | cut -d' ' -f1)" = c464c10c9ce458ed33612ae5599f28dac15f03b103b51cecb3252f52079d079b ]; then
 sed 's/procd_set_param env TS_DEBUG_FIREWALL_MODE=auto$/& TS_FORCE_NOISE_443=true/' "$tsinit" >"$W/tsinit"
 if [ "$(sha256sum "$W/tsinit"|cut -d' ' -f1)" = 7c3a9c09621efca6aee84eb7b5ba3dbd0df2a50c0ea318fb1b56d9b09b5534f2 ] && sh -n "$W/tsinit"; then
  cp -p "$tsinit" /etc/beryl/tailscale-init.orig
  cp "$W/tsinit" "$tsinit.173"
  chmod 755 "$tsinit.173"
  mv "$tsinit.173" "$tsinit"
  logstep 'Tailscale HTTPS 443 при следующем запуске'
 fi
fi
if [ "$with_ts" = 1 ] && ! command -v tailscale >/dev/null && [ ! -e /etc/init.d/beryl-ts-ram ]; then
 python3 -B /usr/libexec/beryl_ts_ram.py install || echo 'Cudy: VPN установлен. Повторите python3 -B /usr/libexec/beryl_ts_ram.py install для Tailscale.' >&2
fi
logstep 'Установка завершена'
echo 'Kolynchek VPN установлен. Автозапуск S99 включён.'
python3 -B /usr/libexec/beryl_luci.py "$ip" $(uci -q get uhttpd.main.listen_https || :) || echo 'Проверьте адрес LuCI в панели GL.iNet.'
