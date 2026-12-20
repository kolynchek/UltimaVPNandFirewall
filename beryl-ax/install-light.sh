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
 deps='python3 xray-core dnscrypt-proxy2 curl ca-bundle openssl-util ip-full kmod-nft-tproxy firewall4 luci-base luci-mod-admin-full luci-theme-bootstrap rpcd-mod-file'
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
compact=sys.argv[3:]==['1'] and not ipk
version='3.2.3-r2'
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
pkgver = 3.2.3-r2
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
    (base/(name+'-3.2.3-r2.apk')).write_bytes(gzip.compress(buf.getvalue()[:end],mtime=0)+payload)
build('beryl-vpn','root','python3 xray-core dnscrypt-proxy2 curl ca-bundle openssl-util ip-full firewall4 kmod-nft-tproxy')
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
 /etc/init.d/beryl-doh stop 2>/dev/null || :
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
    domains=sorted(set(s.lower().encode('idna').decode() for s in lines('hxehex/russia-mobile-internet-whitelist/HEAD/whitelist.txt')))
    if any(not re.fullmatch(r'[a-z0-9-]+(?:\.[a-z0-9-]+)+',s) for s in domains): raise ValueError('Invalid domain')
    import beryl_native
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
                       ('База производителей','etc/kolynchek-oui.gz'),('Сжатые программы Cudy','usr/lib/cudy-vpn')]:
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
VERSION='3.2.3-r2'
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
y1Tt8od6eYL5Pq+nV2nHwAVDi5DapWijBX0GqEt1ubu7Yu55fD4/DwC/VkuN5+9xd7lDSrZa0FGg
BHu7PG7vWS1cDjxYjIbCleKpYLzudXnU8G5nt9cPR5lvjOlSMRYNX3Y54fq6kTcfx2iLCgpfQvX6
IuUKwgtGq6hn+UR2t5cfaYs7PI9nun0hJ5jUpqou1aXlGvL5FI8z0KGC5foGmtbuYC/36rtDkXja
NRcYwhnZFvAFg/kYe2hbZ3iNUOmA6uUFRWJdTm+vdjkYLjNPgd9FLt1dfEsLny/SM/Z5O6KNpS1R
Bbr9EAiUu9vv1wQldvsVxnMYpfH0jFGcPhnPNxIFfB1caCIlQLJeveU0ThpbyPTVL1+oUw3oh91e
vuGmwxdwvzu8v4sPPnDcckLbvVZVhQF6wOnPzmnhDHUqLcd9XrVFnwDU57fc/HJ0/0B0f5jq9Hb7
q6tjQoW3MCihToyUjZlGfQbA4XAUOYodJY5Sxz5HmaPcUeGoLHIUFRUVF5UUlRbtKyrDwK6iqLLY
UVxUXFxcUlxavK+4rLi8uKK4ssRRUlRSXFJSUlqyr6SspLykoqSy1FFaVFpcWlJaWrqvtKy0vLSi
tHKfY1/RvuJ9JftK9+3bV7avfF/FvsoyR1lRWXFZSVlp2b6ysrLysoqyynJHeVF5cXlJOcaO5WXl
5eUV5ZUVjoqiiuKKkorSin0VZRXlFRUVlZUoYiWyr0TSlYhWiUvs/+cPve2P8Iaf5Q97SfwTE5tP
HUF/8Mk1l/sc3w7a2qv10ZgbELG2br7Crq00BbTxrwsiqe37cmrxghAkCDiPSNQjEjlMCqUktLD6
tFnhUxtbsjdub8nfm6WUh3JbDizkzR54YUSpzvv87OGRv2+p8/6X8vD0L2cfLk/YcfyTDzgfr9u1
4/kP7XY+P1j40vOPlr72/H8f3vHBh446P0jOlz5Ina99sPJp9qGarh0f+t4A+83fetE5MP/FHS/k
fOl9Lyz+gfPDdPWlj9D11z4y8U324tG/db74u99xfvT63zs/MfDdlz5B//T6Jwa//9onp2+xTz8z
99qnaf59n/3uL973e2f+66WXib7/pdnPH5rYfqV14uVvfnbi9R99f+Kpn+x8he60vrLtv97/CtHv
vPLw+q+/8u7Sf36Fph/4cs3i4S//aqkNdOnLcIboA5JCL5pa6Mn1w5S2SdluVVq2/zRPyd3rGM71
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
dx7Rif8U946bGNsUpMkskrt5fvp9pYi7UsdnrCU9oNAGHU9PPAOdz1Bb4cGYwneZ1h6vsTbdg5hb
0Mkzj9a9Zsiud8CWbA+N23hv3c739MyOuDLIG1pb7QmpvdsDX667R9scGPPvFaMztLbSE8afh3G/
a5QXVpvheZLy26jMfiWE0oz1oNxGkmlNNMeG33OypSImwG+p3Yix7b+r5HSid9uIDj5FzCsuXxqH
7qz8uLrqTmBvipiZuOcDLmBxn6+1LkjEdZ9E5R/lct4vm2eIMVE0PxCOR6eQLhdAOl2geg4mHekM
sAtI4vejkhNxCK40so11jWwQMdjjGGwgGY+zWDupifa67OkTyeAx/91XnDN0vFjTU0mPbioX9174
7Yu05PUh1vEM2LnEO6/+WNhB4v7Mnw5xicWZRZzz9vFibUW87E7Sz5uGnT80SaSvDDt/gP5UobCP
rJCNqUVev3y0nAzOmYF9riYfgfvWRPLRqsnHj3G/RvKx+ax8dHD5aPUiHiXuF+OcV9C68wGl+9NY
1sL7EM46h/cj6mOOxdfp70uH1zflQ0ov8PXjzuLrx4dKLYtpz4eynqGyujzBOUcjWd47Gl4Iznke
Civ0HKcxA952hRLtXkd9h69yj4F5cUeNd/CFP0bpgBcBv+eF9PyfjOseXtEmgRvRfRliOUQ7eYwc
WWdzybBpiNH89IpVP/bbibuuJl7wY5LJZ/EL9z4z/mzMBZnGvvh9gXskYuJGnz2bWPZ3Xytwt6JP
+TZ948d6fXXfjfjelka6l85a+tC70CfeUhFD6/y7y4YAxAQV+NPHEE+B8s1pHG+q1eKX5j2JdsRq
Nn2wU0g23xUqzrFwVtcus41NMuO++5tkZjtCaybumH4hSS1xzNqpw/mWlMBj2OA39nZ+/sA5QQvR
zkXtTkgTMWyG5s1VPLbm0B2+uC+ETI2qj3Me1/qatnS8ts5HO33v+W0OhjDj+vgdMeM4c64bLDye
GPDd+6ls1w1M3K2YGe6hnsY91BrSyaCjb0wrUPe8T3P9cYtKegLH9YO+9leJx8/OdTE2leSA+hrp
vsW7BC6oS1ufOqLKczu6L8vtmMP4HczMh0+eU37HmAK1930uR9S8XZCxQ332Y9Odtc+6xF1UX90f
Vdglx0pC30mNGW+Cz5gcAnkQ7TxWJ6le4qfUy+D7kMz9yh6+5yTfg8wxnjQ9eMb38qbv0u1NkfG2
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
7RFjYa4se7asy0x6LteC0+Xzd70Cf6lX4N5eUXe6S1TS/tCqfnd8cvu/u1/fsLF9+uaT7th60W93
b/x0FfWhsihPOoMDefI7c17vFvUc3xO5X/w42kU+XiX6ozENfQWaLDKL+6fpLC26e5psDI9FC7JF
87vC9zdb+Dqew7phOKkcyj/UPnEnzw3uUs9wd428JzV8/1+6vP8Pz68trL4xA/1Cdwtngffg21D+
oTulKSZF5d7bTXec9U27s5vuRd37Ir8jAPVxIS3ku9B9kCp4lM6WC/EonTvGfRhF8CidOUk8Smea
ch9GETw6Hr9V8MIBsvfRh/vpiT7cS0/0LZ2fqUbRXJU88jKlg7a78SRa1H1ibDb2XRE+14rHIDoU
93nQm5+r2Wxy032iHeYMn4ixUttM/I55Ov8qCB/y5SyWQr7PP48bm9XL2a5zZWnu6JjO7BxWL2JL
qfguwyfiDek8njNJxqboHrVA6owWOkuLznUOPF0aVMeyne08hpPuo/isBbSke0AvprKCrtVmN8WF
6IxUU5l++G1a87hKC15ad7k3sLisKHulUjU+lznrVzE3nQufif92OkO4l331jTl1It21XJwmzvl7
0SbGndZE6I9j7Co2LLWOseHd1U8onP7LrMxdXwq/b9W83UqvUdCG/ItZ6mK6X6YYfVk+hDnp3Y9R
Pt03HagoK+roGOyGHBeJOpp5Hbc46C485gtsLwu2vVQWDKyzeqnObYYSVKnNdOaERduUncy+0rJo
vT+rmn6ZdpH4js6Z+sqc6Qv8pKzojPkyH5237c9g+Ucd5vcvmoeDRhn8/EQq5+JZFlyHsuj8qo9X
MX7vbLzzrdDv3C8n3dkK+usmkp3Hu4l3isHvDpnWgfJC/dB8iWI8Ws+fyT8kOoMOjM69fplVdac3
ZlY/yap+jeevaT/1WnY78e6pJOZcncPebUc+gh7pvsGGsXnPKlbVhrYFUN/tdDYVlc+U20kWktAX
JKckl7ocJxyeG93MM8Wdk1kz5wrI5J4nxDm6e1Am3Y+951FxT8Sexxi/F/PeYaxgz1JW9TeyJx6/
tuspahfypv0mxTQO4JtiyBideVyMevoxfhRDxjzEG5Cxk8OY8+OPy7ueoLZ+yYL8uaysSP3MyPc/
wdcwbMpml3Vu6RTnHjKb+hH8ajelmZAW/TsXvHIHvv8Y3z2Ip/8dtY6t13oW0DnB/WgDf2LzRfAJ
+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
'''))
if hashlib.sha256(data).hexdigest()!='ef2fdcbed10e019eec4127d47eb44f941e50d96aaac4366f2002cf88bc828bd1':sys.exit('Bad core')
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
python3 -B "$W/apk-builder.py" "$W" "$pm" "$compact"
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
logstep 'Начало установки Light 3.2.3-r2'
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
 /etc/init.d/beryl stop || :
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
