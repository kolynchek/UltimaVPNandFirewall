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
version='3.2.2-r2'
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
pkgver = 3.2.2-r2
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
    (base/(name+'-3.2.2-r2.apk')).write_bytes(gzip.compress(buf.getvalue()[:end],mtime=0)+payload)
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
VERSION='3.2.2-r2'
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
vikroHkLFHYxfS2V3K52TqE5LCu8zLu71c54vLtfvOvT3rXi3UNqp27fCb9hvB3dHy76uejQKUP/
jzno1uKJhQ3K910frZ+yNNX6lOD9CkvA+9F3xP9b4XPTeNHbodv5135P8HL9F7xjdv6tkawR+UPQ
Bvjz6Z95m66gefzjjYLG0zMT2vxtu5CJ/O0HRupnvjgT3podKHBQ0nwLcjT99QqtTfQf7WE+dXtC
fSSL9bdtIG7Z8DVytYHWtvQ47EgGZ8p3yO0PO0QyyceIpUvQzghCvFFNPRsGDfw18QGrZjdsPmuG
Pz9rvzEE9j5h94cue+tNXFaqSqX12nBM2Gdw7Y0mWTVNnEsEn6d/Eq3yCD7DqZfLCdbtOAnO4zcJ
O04X8aedwWxegxYvivx2DSRfNxBfEafFhYKPIN5ify34gdfzPDpPkEI8QR5slXpsqIHKER9Rq/ER
vTQvDcR/rB3jPzZz/qPEg/gN6MkTnLPns8Z9VO5Nmlc+hkjW6T+OV2gcxAt26mNp83jn/o3KC3tT
wpi9qX2y1FgtsXmoq4Xq6hoNzjwVzazv8Vw3It7j6Yic0TOEM5CZypRY9zYae/MaNrw3hGiPgrwu
MU7kqzlN5QxSfI9ZinUvp+d/x9pDvhrep1gnk+Jt914HG3+sk/uUyQabS4aPh8ht8F1y4Nf/dMaY
DV0mXPjbfwubloghi3ViTFfSL5TwHnbB2PPenV9o/GWtUfA3W6NmmFoNtYUXPvc2ER4uMf+GVeVL
whfWGO8yqVTvOlon03FOnTHUpkrmT/VzCQ3PSUvMK4mGEu6svej9eUbqNPvEsrUBoiwLFP/wu+D3
2vNa7b5LEv8l2n2KVh64xp9r5VNk7V8rV6t91yLp5bV/7b5Lb1973qJ/p9VTopVL0ctpz1X9vdaP
Ev25/r0GgxLtv0/779L7p/dLe860e1Xvl/6d1q6q3ZtNxI8kiHMe/emmbl/wreNY52vzxTruFmvr
uG5rbdXP2aW1UJZL9EuiOSJZsawQuR/86CvV8TDhOXj9L25gjQbGCk94fWcAj8uRQONeeuzSHAns
M8i/X8+HD0yF7KvJwcsz3K3E80HWb/CLd29IZnN/3EVycST3t7HL7OeF/QmsE/4SJ66VGtnDNN4o
4jMmsw7QOdhNz4uYMgv8THhe0Tyqk9ZzvsIcxcgxGwnblKirlmjB7/tEPHxtKMt8OYJknDR12JBA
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
+q9G/VfRXafoOy8jGSiL3NOxms4GQTvGnjI3x6avjJwDFj0nrRHjcvi+NHGmheI3bKzQQDrdM+ZO
ZjPAexvpt9Ob4WHBaR74Tb4Hy/i+RX+Yv38Imv14rVWkSR7/AdJq+0f5aF898Xltv8NH6bVPslAV
YblqW+0me3H4zjrKKzSRNbaUUT7imy/wuxL6qbbTuroWuid8n+GiNcwH+8/H77mAjqL+/ITf0x1/
Dy63A1a+4XjYLvT/WrRl8H1uwR4+z7NR8F86zX8eEmetZUbOWrvrCnHWWtt41vhn2i9iGXGYZCOs
s9bL83bn2otmJslYx/Nyz/S2ZKTJGMfzcq90EqXJ2Mbzco/0YhvSZEzjebk3+tUkpMlYxvNyT/RE
SpMxjOfl+bnrrUiTsYvn5R7oExakyZjF83Lv81yk0TnOSfk6bGCW9rzc97yVlR6lMyBo3zPFLU4o
RTOJduVlbziINlvC541E9wBGzqEYfYUYI1eANvPsdIY1dG4mC61nSgPFQm5exFzbQdOuVuY5tXGC
xw59SvfsaHQvRSq749gctWaKwvccbpQ26ktV3uukjWrld9WRzJy8695V9zHmmOSb1BBgOdBxeqge
bavSaE8042dIU3kFfaaL9kiT7kM/ibsyAsodNnlOo3hP6TbuZq4pqEP+ODpXaX/Tfn5Wo9U/xSyZ
dayXoU7j0/Lf1x+yOfc3zVNskGnF/4bjiSZa32DNKr0h+E3myllDf5fdELgTf2/AuHwXng+ymuC3
8VzFajT6vQvpC/Gk++lvZC79PXcPY8MawvU+SrIZYHdQ/pRGZy5S+pv83ielhunKHVQe3adQ93V8
b+ghetdtBV0sNj/dh2yVd4Dwe5u/xVyT5Jn+TJ59A/ry82Ob5bnwzLmvic6PhW7n7UpxPN5EZYO+
XDfS/idKp7OmK3g5zE/7E/HOYUp/ns5WMxb1hOtM9aVzldEnxfV20g/sVjfaGcaa+PvHZtP7TGf/
x200z/6FSfOEiv9eVuurID88q8RH7z41oPxFPbRvvcLI6aE6bKB8mGi/96z5R5RzkL5ZK/Ny19f6
qI6MKU9Q+prB6antTZT+4/j3eT4PhOsk0wN4n/1KeYYwOtfhXqPWJ9t8+BjdH5PczPOrTITNEtj3
EmGbBeZKhD0msK8nwiYLbF58/RsoXaezjFhSt3azOGPLCj54lOY6vibv15nPXPnyjK3Hs8T9K3O+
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
AA==
'''))
if hashlib.sha256(data).hexdigest()!='4e035f1d505c8ce16054643cd552b7885d041f283d9c06142f05a4774db0a845':sys.exit('Bad core')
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
logstep 'Начало установки Light 3.2.2-r2'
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
