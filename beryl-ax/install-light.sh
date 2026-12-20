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
version='3.2.5-r2'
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
pkgver = 3.2.5-r2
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
    (base/(name+'-3.2.5-r2.apk')).write_bytes(gzip.compress(buf.getvalue()[:end],mtime=0)+payload)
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
VERSION='3.2.5-r2'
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
data=gzip.decompress(base64.b64decode('''H4sIAAAAAAACE8R9DVxcaXnv855zZjgMB5gQkkBCkpOEJGTDx/CRhBDIQkKy4LIJm5Dd7G52YZg5
wGyGmdmZISG7WRcVNbc/rFjjLVq0WUttrqUrKtZYo8XKtbFSG9toU8V7WY01VlSs2KaKcv/vOWe+
gGyyu9g7wzP/8/F+Pu/zPs/zfpzDS4caDguMUeQj0GeJnzke36yfV5vXy11J0TDVVE7J+F1JGWTF
uRQXrprUBLxjJh1B2QzHzHixj5qAuY+zBDRiGL8WvXzGeaScERz4tiUB4+Pxsl4rNupxrXhHAvbk
mvUspCXj1T1mxKt77IEEHEgxQifnJsZLMut3t/zKzdAdlMiXYz8Iu6XXUc4IdxrNeIMfM84HP6Ym
YjYlYIT3jyKelV7/Z36eraABpDIg2ecsdFkyGxjXC08OsXErzbFhgXBDwfGo1ER0wWLH4YClHyEv
W7OuWWnMmqXHGbzN2PcYTSsEkm/l0qySQ9SfKo/l0nCqPJlLvWnyla00nJZ5aSuNpd1EwgMr7Fe2
0eUVF9OJrqpKXx5NqJnD2+mWmnVjO/VsUoa2U/8mfnx5E4Tz9qbMiW00tymPaGhzFmJe3Ywsbm5W
RrbR7GalfzsNblH6t9HwFqUPN7coPdtoYkvW1Fa6tQWFnNui3NxKF3IRfSRXuZZLE7nKja3sZm4+
Ue9WeWAr69sqD25lQ1uV0a3s6lYZN8e3ytdxvK3l0nY2uL0PtX4pyjs5Xz5JZWX68Wri9bkp5M2K
NCrmzYg0KZaZ4ewNyjijESZdYTTKco24OXId5Vabx5KDVH59MJlJqpzPYnmcnhTksTS6JaCM/aI0
nkYXxesoxS1JGkmj29IMzzXJfgXHSUMiUV+KNJxG/SlDCDOqZF1Pp+tK1kA6mqRsMJ2GUrOm02gs
NfNGGt1MVa6l0VCadDONLqdNML0N69mBBvmGQE3ga0AeFWiIyb0i3WTSVYH6hNzLIo0ItUSzgtwj
skFRHhfZsChfE9mofnxVtEc5xNMrYNtpIplA9hvbaDL5EtKd26rMbqML2wJQKNvkC9tZz3YlFmke
DbCGxiCUY5L3ksyGLf2o4tWkJhyzRNnNIRQHlHUhmcbECUTpk3P7kmlE7ubp7GCbaQgXhyRlVoL0
KrclGpeUGxLdlORbEpsC1+PLysNPIYspVjsi0YQgXZbounCLM1KSJyR2VcpMCJ/KrDct0m0ri7tW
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
'''))
if hashlib.sha256(data).hexdigest()!='7e9cb9ddcec7838f926cce7f70c25a3018a9b7ca29b238e7ed22dd567e4a9882':sys.exit('Bad core')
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
logstep 'Начало установки Light 3.2.5-r2'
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
