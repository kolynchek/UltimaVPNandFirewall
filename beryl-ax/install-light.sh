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
version='3.2.1-r2'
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
pkgver = 3.2.1-r2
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
    (base/(name+'-3.2.1-r2.apk')).write_bytes(gzip.compress(buf.getvalue()[:end],mtime=0)+payload)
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
    def intervals():
        for path in ['hxehex/russia-mobile-internet-whitelist/HEAD/ipwhitelist.txt','escapingworm/russia-whitelist/HEAD/ru-whitelist-cidr.txt']:
            for s in lines(path):
                n=ipaddress.ip_network(s)
                if n.version!=4 or not n.is_global or n.is_multicast or n.prefixlen<16: raise ValueError('Invalid network')
                # A single packed integer per range, sorted in place.
                yield (int(n.network_address)<<32)|int(n.broadcast_address)
    if beryl_native.available():
        ips,count=beryl_native.ranges(intervals())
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

def monitor_stamp():
    parts=[]
    for path in (D/'armed',D/'active.json',CONF,D/'agh-active',D/'dns-hosts'):
        try:st=path.stat()
        except FileNotFoundError:
            parts.append('-')
            continue
        sec,ns=divmod(st.st_mtime_ns,10**9)
        parts.append(f'{st.st_dev}:{st.st_ino}:{sec}:{ns}')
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
            if successes==2 and beryl_native.available() and not Path('/etc/AdGuardHome/config.yaml').exists():
                stamp=monitor_stamp()
                if previous==stamp and (D/'armed').exists() and CONF.read_text()==config(VPN,0):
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

def ranges(items):
    # The helper only writes after input EOF. Keep both pipes bounded.
    with subprocess.Popen([CORE,'ranges'],stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                          bufsize=65536) as child:
        try:
            with child.stdin as src:
                for item in items:
                    src.write(item.to_bytes(8,'big'))
            ips=[]
            for line in child.stdout:
                if line.startswith(b'='):
                    if line.endswith(b'\n') and not child.stdout.read(1) and child.wait()==0:
                        return ips,int(line[1:])
                    break
                ips.append(line[:-1].decode('ascii'))
            raise ValueError('Incomplete native response')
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
VERSION='3.2.1-r2'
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
8ZdorcbcyN/JfR3rP/3/BYFsR1xIRgcA
'''))
if hashlib.sha256(data).hexdigest()!='5db11a5e73c0b443ba68b5093444fed9f66d5bfdc398f3f1d5cbc01e5292e5bd':sys.exit('Bad core')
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
logstep 'Начало установки Light 3.2.1-r2'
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
