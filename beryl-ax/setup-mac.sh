#!/bin/sh
# Kolynchek VPN — standalone Mac launcher. Embedded OpenWrt installer below.
set -eu
umask 077
die() { printf '%s\n' "$*" >&2; exit 1; }
usage() {
 echo 'sh setup-mac.sh [IP] [--check|--verify] [--force]'
 echo 'По умолчанию 192.168.8.1. --check проверяет совместимость. --verify проверяет установленный VPN. --force разрешает другую модель, версию OpenWrt и интерфейс LAN.'
}
ip=''
mode=install
force=''
for arg in "$@"; do
 case "$arg" in
  --force) force=--force ;;
  --check|--verify) mode=$arg ;;
  install) : ;;
  --help|-h) usage; exit 0 ;;
  ''|*[!0-9.]*) usage; exit 2 ;;
  *) [ -z "$ip" ] || die 'Укажите один IPv4-адрес.';ip=$arg ;;
 esac
done
ip=${ip:-192.168.8.1}
printf '%s\n' "$ip" | awk -F. 'NF!=4{exit 1} {for(i=1;i<=4;i++)if($i==""||$i>255||$i~/^0[0-9]/)exit 1}' || die 'Неверный IPv4.'
tmp=$(mktemp -d /tmp/kolynchek.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
sha=db88ed6f35b68afd46f2417673cee8bb5789418b02a5a6392b388a2e4891b3a4
cat > "$tmp/router.sh" <<'KOLYNCHEK_EMBEDDED_ROUTER_SH'
#!/bin/sh
# Kolynchek VPN | OpenWrt with apk
set -eu
umask 077
die() { echo "$*" >&2; exit 1; }
mode=install
force=0
for arg in "$@"; do
 case "$arg" in
  --force) force=1 ;;
  --check|--verify|--build-only) mode=$arg ;;
  install) : ;;
  -h|--help) echo 'sh install-openwrt25.sh [--check | --build-only] [--force]'; exit 0 ;;
  *) die "Неизвестный параметр $arg" ;;
 esac
done
[ "$(id -u)" = 0 ] || die 'Войдите на роутер как root.'
[ -r /etc/openwrt_release ] || die 'Для установки требуется OpenWrt.'
board=$(cat /tmp/sysinfo/board_name 2>/dev/null || echo unknown)
release=$(sed -n "s/^DISTRIB_RELEASE=//p" /etc/openwrt_release | tr -d "\042\047")
echo "Устройство $board, OpenWrt $release"
compat() {
 if [ "$force" = 1 ]; then echo "Внимание: $1. Продолжаю с --force." >&2
 else die "$1. Для принудительной установки добавьте --force."; fi
}
case "$board" in
 glinet,mt3000-snand|glinet,gl-mt3000|glinet,mt3000) model='Beryl AX (GL-MT3000)' ;;
 glinet,gl-mt3600be) model='Beryl 7 (GL-MT3600BE)' ;;
 *) model='OpenWrt'; compat 'Модель не проверена на совместимость' ;;
esac
echo "Модель: $model"
case "$board:$release" in
 *:25.12.*|glinet,gl-mt3600be:25.12-SNAPSHOT) ;;
 *) compat 'Версия вне поддерживаемой ветки OpenWrt 25.12' ;;
esac
command -v apk >/dev/null || die 'Требуется пакетный менеджер apk. Установка через opkg не поддерживается.'
if [ "$mode" = --verify ]; then
 /etc/init.d/beryl enabled || die 'Автозапуск VPN не включён или пакет отсутствует.'
 for pkg in beryl-vpn luci-app-beryl; do apk info -e "$pkg" >/dev/null || die "Отсутствует пакет $pkg"; done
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
 echo "LAN $lan ($ip). Проверка пройдена."
 [ "$mode" != --check ] || exit 0
 deps='python3 xray-core dnscrypt-proxy2 curl ca-bundle openssl-util ip-full kmod-nft-tproxy firewall4 luci-base luci-mod-admin-full luci-theme-bootstrap rpcd-mod-file'
 missing=''
 for dep in $deps; do
  apk info -e "$dep" >/dev/null 2>&1 || missing="$missing $dep"
 done
 if [ -n "$missing" ]; then
  echo "Установка зависимостей:$missing"
  apk update
  apk add $missing
 fi
fi
command -v python3 >/dev/null || die 'Не найден Python 3.'
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/."
cat > "$W/apk-builder.py" <<'BERYL_FILE'
"""Build unsigned APK v2 archives on the router from the embedded source trees."""
import gzip, hashlib, io, pathlib, sys, tarfile
base=pathlib.Path(sys.argv[1])
def build(name,tree,deps):
    root=base/tree
    files=[p for p in sorted(root.rglob('*')) if p.is_file() and p.suffix != '.pyc']
    data=io.BytesIO()
    with tarfile.open(fileobj=data, mode='w',format=tarfile.PAX_FORMAT) as tar:
        for directory in sorted({p.parent for p in files}):
            meta=tarfile.TarInfo(str(directory.relative_to(root))+'/')
            meta.type=tarfile.DIRTYPE
            meta.mode=0o755
            tar.addfile(meta)
        for f in files:
            meta=tar.gettarinfo(str(f),str(f.relative_to(root)))
            meta.uid=meta.gid=0
            meta.uname=meta.gname='root'
            meta.mode=0o755 if f.name in ['beryl','beryl-fw','beryl-doh','beryl-guard'] and f.suffix=='' else 0o644
            meta.pax_headers={'APK-TOOLS.checksum.SHA1':hashlib.sha1(f.read_bytes()).hexdigest()}
            with f.open('rb') as src: tar.addfile(meta,src)
    payload=gzip.compress(data.getvalue(),mtime=0)
    info=f"""pkgname = {name}
pkgver = 1.28.0-r2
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
    (base/(name+'-1.28.0-r2.apk')).write_bytes(gzip.compress(buf.getvalue()[:end],mtime=0)+payload)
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
# Only a forwarding guard. Never wait for WAN or start VPN here.
START=18
start() {
 [ -f /etc/beryl/protection.json ] || return 0
 [ "$(jsonfilter -i /etc/beryl/protection.json -e '@.mode' 2>/dev/null)" = strict ] || return 0
 [ "$(jsonfilter -i /etc/beryl/settings -e '@.enabled' 2>/dev/null)" != false ] || return 0
 /usr/libexec/beryl-fw lock || logger -t beryl 'Cannot install early LAN guard'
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
  nft -f - <<'LOCK'
add table inet beryl_lock
delete table inet beryl_lock
table inet beryl_lock {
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
clean() {
 nft list table inet beryl_vpn >/dev/null 2>&1 || return 0
 nft delete table inet beryl_vpn 2>/dev/null || :
 ip -4 rule del pref 700 fwmark 0x4000000/0x4000000 lookup 12345 2>/dev/null || :
 ip -4 route del local default dev lo table 12345 2>/dev/null || :
}
if [ "$1" = stop ]; then clean; exit; fi
clean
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
import hashlib
from beryl_countries import options,resolve
import os,ssl,json,hmac,time,subprocess,signal,base64,threading
from pathlib import Path
from http.server import HTTPServer,BaseHTTPRequestHandler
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
        request=dict(fails=fails,current=current,offset=offset,cool=[k for k,v in cool.items() if v>now])
        request['gate']=gate
        preferred=cfg.get('preferred')
        request['home']=cfg.get('home')
        if now>=plus.read(D/'hold',0) and preferred and (preferred!=current or request['home']!=None) and now>=probe_at and not gate:
            request['probe']=preferred
        monitor=subprocess.Popen(['python3','-B','/usr/libexec/beryl_health.py'],stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,start_new_session=True)
        deadline=now+190
        monitor.stdin.write(json.dumps(request).encode())
        monitor.stdin.close()
        return
    if monitor.poll() is None:
        if now<deadline: return
        cancel()
        next_test=now+15
        health_status='Истекло время проверки'
        return
    raw=monitor.stdout.read()
    cancel()
    next_test=now+30
    result=json.loads(raw)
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
        if queue27(new,'quality' if result.get('degraded') else 'reserve'):
            cool[old]=now+600
            return
        commit(new)
        cool[old]=now+600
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
        if (result.get('empty') or result.get('unavailable') and offset==0) and emergency():return
        health_status=('Нет других серверов' if result.get('empty') else
            'Резерв не загружен' if result.get('error') else 'Нет ответа от резервных узлов')+' · повтор через 15 с'
        next_test=now+15

class Panel(HTTPServer):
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
        global next_test,health_status
        if finish27():return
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
class Handler(BaseHTTPRequestHandler):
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
        state=dict(cfg,profiles=list(cfg['profiles']),names=[],message='Запуск…' if cfg['enabled'] else 'Выключено')
        if cfg['enabled'] and (D/'status').exists(): state.update(json.loads((D/'status').read_text()))
        names=state.pop('names',[])
        if not names and cfg['current'] and (D/'choices').exists():
            stored=json.loads((D/'choices').read_text())
            if stored['key']==hashlib.sha256(cfg['profiles'][cfg['current']].encode()).hexdigest():
                names=stored['names']
        if names:
            state['countries']=list(options(names))
            state['country']=state.get('country') or resolve(names,cfg['server'])
        else:
            state['country']='' if cfg['server'].isdecimal() else cfg['server']
            state['countries']=[state['country']] if state['country'] else []
        state.pop('server',None)
        state.update(auto=cfg.get('auto',True),health=health_status,event=event)
        if cfg['enabled'] and (not worker or worker.poll()!=None): state['message']='Процесс остановлен. Проверьте настройки'
        state['ready']=not cfg['enabled'] or bool(worker and worker.poll() is None and (D/'armed').exists() and (D/'active.json').exists() and state.get('ready'))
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
import beryl_metrics
def stop(*args):
    try:beryl_metrics.save('monitor28',beryl_metrics.load('monitor28'),True)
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
threading.Thread(target=beryl_metrics.monitor,daemon=True).start()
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
import base64, ipaddress, json, os, re, subprocess, sys, tempfile, uuid
from pathlib import Path
from urllib.parse import urlsplit, parse_qs, unquote_plus
D=Path('/tmp/beryl-vpn')
os.umask(0o077)
def save(name,obj):
    fd,p=tempfile.mkstemp(dir=D)
    with os.fdopen(fd,'w') as f:
        json.dump(obj,f); f.flush(); os.fsync(f.fileno())
    os.replace(p,D/name)
def read(name): return json.loads((D/name).read_text())
def fetch(u):
    v=urlsplit(u)
    if v.scheme!='https' or not v.hostname or v.username or v.password: raise ValueError('HTTPS required')
    return subprocess.check_output(['curl','-fsS','--proto','=https','--max-time','120','--max-filesize','20000000','--config','-'],input=('url = '+json.dumps(u)+'\n').encode())
def json_subscription(raw):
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
        b=b''.join(raw.split())
        try:
            decoded=base64.b64decode(b+b'='*(-len(b)%4),altchars=b'-_',validate=True).decode('utf-8')
        except (ValueError, UnicodeError):
            kind='HTML' if raw.startswith(b'<') else 'JSON' if raw.startswith((b'{',b'[')) else 'unknown'
            raise ValueError('Unsupported subscription response: '+kind+'; expected VLESS lines or Base64') from None
    result=[]
    for line in decoded.splitlines():
        if not line.strip(): continue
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
        return [s.split('#',1)[0].strip() for s in fetch(root+path).decode().splitlines() if s.split('#',1)[0].strip()]
    domains=sorted(set(s.lower().encode('idna').decode() for s in lines('hxehex/russia-mobile-internet-whitelist/HEAD/whitelist.txt')))
    if any(not re.fullmatch(r'[a-z0-9-]+(?:\.[a-z0-9-]+)+',s) for s in domains): raise ValueError('Invalid domain')
    nets=[]
    for path in ['hxehex/russia-mobile-internet-whitelist/HEAD/ipwhitelist.txt','escapingworm/russia-whitelist/HEAD/ru-whitelist-cidr.txt']:
        for s in lines(path):
            n=ipaddress.ip_network(s)
            if n.version!=4 or not n.is_global or n.is_multicast or n.prefixlen<16: raise ValueError('Invalid network')
            nets.append((int(n.network_address),int(n.broadcast_address)))
    merged=[]
    for a,b in sorted(nets):
        if merged and a<=merged[-1][1]+1:
            merged[-1][1]=max(merged[-1][1],b)
        else: merged.append([a,b])
    del nets
    def networks():
        for a,b in merged:
            yield from ipaddress.summarize_address_range(ipaddress.IPv4Address(a),ipaddress.IPv4Address(b))
    ips=[]
    count=0
    for n in networks():
        if n.prefixlen<16: raise ValueError()
        ips.append(str(n))
        count+=n.num_addresses
    nets=ips

    if not (500<=len(domains)<=5000 and 70000<=len(nets)<=250000 and 150000<=count<=750000): raise ValueError('Whitelist bounds')
    return {'domains':domains,'ip':[str(n) for n in nets],'addresses':count}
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
    blob=json.dumps([identity(),names,summary,next_boot],sort_keys=True,separators=(',',':')).encode()
    packed=gzip.compress(blob,compresslevel=1,mtime=0)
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
    sites.merge(rules,sites.load() if personal is None else personal)
    devices.prepare(cfg,devices.config() if choices is None else choices)
    group_signature=features.signature()
    items=features.groups()
    missing=features.prepare(cfg,items)
    if D.is_dir():save('group-next',dict(key=group_signature,missing=missing))
    for rule in rules:
        rule.pop('ruleTag',None)
    revision=hashlib.sha256(json.dumps(cfg['routing'],sort_keys=True).encode()).hexdigest()[:16]
    for i,rule in enumerate(rules):
        rule['ruleTag']=f'beryl-{revision}-{i}'
    return cfg

def rpc(method,*args):
    return subprocess.check_output(['xray','api',method,'-s',API,'-t','45',*args],
                                   stderr=subprocess.DEVNULL,timeout=60)

def verify_rules(routing):
    expected=[(r['ruleTag'],r['outboundTag']) for r in routing['rules']]
    actual=[(r['ruleTag'],r['tag']) for r in json.loads(rpc('lsrules'))['rules']]
    if actual!=expected:
        raise RuntimeError('Unexpected routing version')

def replace_rules(routing):
    path=D/'routing.json'
    save(path.name,{'routing':routing})
    try:
        rpc('adrules',str(path))
        verify_rules(routing)
    finally:
        path.unlink(missing_ok=True)

def update_live(current,routing):
    handover.remap(routing,current['outbounds'][0]['tag'])
    old=current['routing']
    if old==routing:
        verify_rules(old)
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
        return subprocess.Popen(['xray','run','-config',str(D/'active.json')],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    summary=''
    applied=None
    retry_sites=0
    import threading
    usage={}
    stop_stats=threading.Event()
    sampler=threading.Thread(target=devices.collect,args=(lambda:child,stop_stats),daemon=True)
    sampler.start()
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
                        if any(':3039 ' in Path('/proc/net/'+proto).read_text() for proto in ('tcp','tcp6')):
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
                result27=handover.handle(sys.modules[__name__],summary)
                if result27:
                    wanted,names,summary=result27
                    due=time.monotonic()+interval if interval else float('inf')
                try: devices.refresh_clients(usage)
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
                    current=read('active.json') if child else None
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
                        selected={'proxy':current['outbounds'][0]}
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
                        devices.add_servers(current,cfg,rpc)
                        changed=update_live(current,cfg['routing'])
                        (D/'next.json').unlink(missing_ok=True)
                        result='правила обновлены' if changed else 'правила без изменений'
                        if current['outbounds'][0]!=cfg['outbounds'][0]:
                            note=' · новые параметры узла при следующем запуске'
                    else:
                        if not child:stage('xray')
                        phase='запуск Xray'
                        (D/'next.json').replace(D/'active.json')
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
                    if guard:guard.close()
                    cfg=db=current=None
                    import gc
                    gc.collect()
            time.sleep(2)
    finally:
        stop_stats.set()
        sampler.join(timeout=5)
        try:link.sync()
        except Exception:pass
        try: devices.sync()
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
FILES=('settings','preferences','sites','devices','switches','ts-history.json','via.json','groups.json','protection.json','link.json','usage.gz')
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

def resolve(names,choice):
    choices=options(names)
    if choice.isdecimal() and 0<int(choice)<=len(names):
        return next((k for k,i in choices.items() if i==int(choice)-1),'')
    return choice or next(iter(choices),'')
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_devices.py" <<'BERYL_FILE'
"""MAC-based interception, routing and usage for Beryl LAN clients."""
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
def read(p,default):
    try:return json.loads(p.read_bytes())
    except (OSError,ValueError):return default

def atomic(p,data):
    f,tmp=tempfile.mkstemp(dir=p.parent)
    try:
        with os.fdopen(f,'wb') as out:
            out.write(data)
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

def prepare(cfg,choices):
    keys=slots()
    cfg['stats']={}
    cfg['policy']={'system':{k:True for k in ('statsInboundUplink','statsInboundDownlink','statsOutboundUplink','statsOutboundDownlink')}}
    cfg['api']['services']=['RoutingService','StatsService','HandlerService']
    lan=cfg['inbounds'][-1]
    lan['tag']='other'
    lan['streamSettings']={'sockopt':{'tproxy':'tproxy'}}
    cfg['inbounds'][1:1]=[dict(lan,port=BASE+i,tag='lan'+str(i) if i<LIMIT else 'guest') for i in range(LIMIT+1)]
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
    keys=slots()
    nft(keys,'guest' in choices)
    write(D/'clients-state',dict(applied=choices,keys=keys))

def state():
    dev=discover()
    choices=config()
    load=read(D/'clients-state',{})
    known=read(D/'slots',[])
    for mac in choices:
        if mac!='guest':dev.setdefault(mac,dict(ip='',name='',online=False))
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
    sample(data,stats,str(child.pid)+'-'+Path('/proc/%d/stat'%child.pid).read_text().split()[21],keys,time.monotonic(),date.today().isoformat(),flows)
    try:
        import beryl_metrics
        beryl_metrics.account(flows)
    except Exception:pass
    due=data['at']-data.setdefault('flush',data['at'])>=3600
    write(D/'traffic',data)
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
    try:stamp=(D/'active.json').stat().st_mtime_ns
    except OSError:return []
    if _cache and _cache[0]==stamp:return _cache[1]
    try:out=json.loads((D/'active.json').read_bytes())['outbounds']
    except (ValueError,OSError,KeyError):return []
    names=set()
    for o in out:
        s=o.get('settings',{})
        for item in [s]+s.get('vnext',[])+s.get('servers',[]):
            if not isinstance(item,dict):continue
            h=str(item.get('address','')).lower().rstrip('.')
            if not re.fullmatch(r'[a-z0-9.-]{1,253}',h):continue
            try:ipaddress.ip_address(h)
            except ValueError:names.add(h)
    _cache=(stamp,sorted(names))
    return _cache[1]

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

def policy(successes):
    armed=(D/'armed').exists()
    current=CONF.read_text() if CONF.exists() else ''
    import beryl_features as features
    adguard=0
    if armed and 'doh' in txt('proto.on.quad9.net',VPN):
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

def main():
    successes=0
    while True:
        try:successes=policy(successes)
        except Exception:
            successes=0
            import beryl_plus
            beryl_plus.log('DNS · ошибка настройки DoH')
            sp.run(['logger','-t','beryl','Encrypted DNS setup failed'],timeout=3)
        time.sleep(5 if successes<2 else 10)
if __name__=='__main__':main()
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
    return hashlib.sha256(json.dumps([groups(),read(P/'via.json',{})],sort_keys=True).encode()).hexdigest()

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
    bench=read(D/'benchmark',{})
    if bench.get('running'):
        import beryl_plus
        guard=beryl_plus.guard('bench.lock',False)
        if guard:
            guard.close()
            bench=dict(error=True)
    return dict(groups=groups(),groupStatus=read(D/'group-status',{}),groupKey=signature(),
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
            if body.strip().lower()==b'error: encryption support required':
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
    if request['fails']<2:
        import beryl_dns as dns
        return {'ok':False,'dns_failed':not dns.txt('proto.on.quad9.net',dns.VPN)}
    try: entries=load()
    except (OSError,ValueError,KeyError):
        entries=b.subscription(b.setting('url'))
        store(entries)
    current=b.resolve([e['name'] for e in entries],request['current'])
    import beryl_catalog as c,beryl_plus as plus
    cfg=c.config()
    profile=cfg['current']
    rows=plus.read(b.D/'quality',[])
    import beryl_link
    ranks={(x['profile'],x['name']):x['score'] for x in beryl_link.ranking()}
    pool=[]
    def add(owner,items,skip=None):
        opts=b.options([e['name'] for e in items])
        order=sorted((n for n in opts if n!=skip),key=lambda n:(n in request['cool'],plus.score(rows,owner,n)-3*ranks.get((owner,n),50)))
        pool.extend((owner,n,items[opts[n]]['proxy']) for n in order)
    add(profile,entries,current)
    if plus.prefs()['cross']:
        for owner,url in cfg['profiles'].items():
            if owner!=profile:add(owner,c.read(url).get('entries',[]))
    if not pool:return {'empty':True}
    # Keep one traversal stable even when failed probes change the score.
    start=request['offset']%len(pool)
    if start:
        previous=plus.read(b.D/'round-order',[])
        by_name={item[:2]:item for item in pool}
        if len(previous)==len(pool) and all(tuple(k) in by_name for k in previous):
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
    try: result=roundtrip(json.load(sys.stdin))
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
        r=next((r for r in reversed(rows) if r[:3]==k),None)
        if r is None:
            r=k+[0]*9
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
    totals={}
    for r in history(int(time.time())):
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
        for n in sorted([n for n in opts if n!=owner[1] and n not in request['cool']],key=lambda n:-ranks.get((owner[0],n),0))[:2]:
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
cat > "$W/root/usr/libexec/beryl_metrics.py" <<'BERYL_FILE'
"""Private, bounded traffic and availability rollups, independent of LuCI."""
import time,json,gzip
from datetime import date,timedelta
from pathlib import Path
from beryl_devices import D,P,read,write,atomic

def load(kind):
    data=read(D/kind,None)
    if data is not None:return data
    try:return json.loads(gzip.decompress((P/(kind+'.gz')).read_bytes()))
    except Exception:return {}

def save(kind,data,disk=False):
    write(D/kind,data)
    if disk:
        path=P/(kind+'.gz')
        blob=gzip.compress(json.dumps(data,separators=(',',':')).encode(),compresslevel=3,mtime=0)
        if not path.exists() or path.read_bytes()!=blob:atomic(path,blob)

def buckets(data,now):
    day=date.fromtimestamp(now)
    for k,key,cut in [('m',str(now//60),str(now//60-59)),('h',str(now//3600),str(now//3600-23)),('d',day.isoformat(),(day-timedelta(days=364)).isoformat())]:
        table=data.setdefault(k,{})
        if key not in table:
            for old in list(table):
                if old<cut or old>key:del table[old]
        yield table.setdefault(key,{})

def traffic(data,now,flows,owners):
    for row in buckets(data,now):
        for (tag,idx),amount in flows.items():
            label='direct' if tag=='direct' else json.dumps(owners.get(tag,['Без привязки','Неизвестный узел']),ensure_ascii=False)
            if label!='direct' and label not in row and len(row)>=128:
                label=json.dumps(['Другие','Остальные узлы'],ensure_ascii=False)
            pair=row.setdefault(label,[0,0])
            pair[idx]+=amount

routes=None
last=0
def account(flows):
    global routes,last
    now=int(time.time())
    if now<1700000000:return
    if routes is None:routes=load('routes28')
    traffic(routes,now,flows,read(D/'owners28',{}))
    if now//60!=last:
        save('routes28',routes)
        last=now//60

def sync():
    if routes is not None:save('routes28',routes,True)

def observe(data,now,wan,vpn,temp,ram):
    for row in buckets(data,now):
        for k,v in zip(('wan','vpn','temp','ram'),(wan,vpn,temp,ram)):
            if v is None:continue
            a=row.setdefault(k,[0,0])
            a[0]+=v;a[1]+=1

def sensors():
    temp=ram=None
    try:
        v=int(Path('/sys/class/thermal/thermal_zone0/temp').read_text())/1000
        if -40<=v<=150:temp=round(v,1)
    except Exception:pass
    try:
        m={s.split(':')[0]:int(s.split()[1]) for s in Path('/proc/meminfo').read_text().splitlines() if s.startswith(('MemTotal:', 'MemAvailable:'))}
        ram=round(100*(1-m['MemAvailable']/m['MemTotal']),1)
    except Exception:pass
    return temp,ram

def monitor():
    import beryl_health as h
    data=load('monitor28')
    started=False
    last=time.monotonic()
    # Allow startup to complete before testing the control port.
    while (time.monotonic()-last<120 and read(P/'settings',{}).get('enabled')
           and not read(D/'status',{}).get('ready')):
        time.sleep(3)
    while True:
        start=time.monotonic()
        try:
            now=int(time.time())
            cfg=read(P/'settings',{})
            if now>=1700000000:
                wan=h.internet()
                vpn=h.online(10809) if cfg.get('enabled') else None
                if not vpn and start-last<120 and not (D/'confirmed').exists() and not started:
                    vpn=None
                if vpn or start-last>=120:started=True
                observe(data,now,wan,vpn,*sensors())
                disk=start-last>=3600
                save('monitor28',data,disk)
                if disk:last=start
        except Exception:pass
        time.sleep(max(1,60-time.monotonic()+start))

def report():
    data=load('routes28')
    health=load('monitor28')
    now=int(time.time())
    result={}
    for k,count,step in [('m',60,60),('h',24,3600),('d',365,86400)]:
        points=[]
        for i in reversed(range(count)):
            key=(date.fromtimestamp(now)-timedelta(days=i)).isoformat() if k=='d' else str(now//step-i)
            label=key if k=='d' else time.strftime('%H:%M',time.localtime(int(key)*step))
            row=data.get(k,{}).get(key,{})
            totals=[0,0]
            for name,pair in row.items():totals[int(name=='direct')]+=sum(pair)
            points.append([label,*totals,health.get(k,{}).get(key,{}),bool(row)])
        result[k]=points
    # Return aggregated owners only, never per-minute histories of each node.
    result['owners']={}
    for period in (1,7,30,365):
        out={}
        for key,*_ in result['d'][-period:]:
            for owner,pair in data.get('d',{}).get(key,{}).items():
                if owner=='direct':continue
                a=out.setdefault(owner,[0,0])
                for i in (0,1):a[i]+=pair[i]
        result['owners'][str(period)]=[[*json.loads(k),*v] for k,v in sorted(out.items(),key=lambda x:-sum(x[1]))]
    return result
BERYL_FILE
mkdir -p "$W/root/usr/libexec"
cat > "$W/root/usr/libexec/beryl_plus.py" <<'BERYL_FILE'
import fcntl,json,time,subprocess,sys
from pathlib import Path
from beryl_devices import D,P,read,write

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
    return dict(model='GL-MT3600BE' if board=='glinet,gl-mt3600be' else 'GL-MT3000' if board in ('glinet,mt3000-snand','glinet,gl-mt3000','glinet,mt3000') else 'other',
                openwrt=release[1] if release else 'unknown')

def state():
    import beryl_devices as dev
    rows=read(D/'journal',[])
    rows+=[[r[0],'VPN · '+r[1]+' → '+r[2]] for r in read(P/'switches',{}).get('events',[])]
    rows+=[[r['end'],'Tailscale · '+r['reason']+' · '+str(r['seconds'])+' с'] for r in read(P/'ts-history.json',{}).get('events',[])]
    v=list(map(int,Path('/proc/stat').read_text().splitlines()[0].split()[1:9]))
    total,idle=sum(v),sum(v[3:5])
    a,b=read(D/'cpu',[total,idle])
    write(D/'cpu',[total,idle])
    mem={l.split(':')[0]:int(l.split()[1]) for l in Path('/proc/meminfo').read_text().splitlines()}
    try:temp=round(int(Path('/sys/class/thermal/thermal_zone0/temp').read_text())/1000,1)
    except (OSError,ValueError):temp=None
    h=dev.history()
    import beryl_features
    import beryl_safety
    import beryl_link
    return dict(link=beryl_link.state(),safety=beryl_safety.report(),features=beryl_features.state(),startup=startup(),platform=platform_info(),prefs=prefs(),via=read(P/'via.json',{}),events=sorted(rows,reverse=True)[:50],
        cpu=round(100*(1-(idle-b)/(total-a))) if total>a else None,temp=temp,
        ram=round(100*(1-mem['MemAvailable']/mem['MemTotal'])),clients=sum(d['online'] for d in dev.discover().values()),
        series=h.get('series',[]) if 0<=time.monotonic()-h.get('at',-60)<18 else [])

def action(op,x):
    if op=='link':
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
    blob=json.dumps([signature,old['names'],' · '.join(title),active],sort_keys=True,separators=(',',':')).encode()
    packed=gzip.compress(blob,compresslevel=1,mtime=0)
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
builtins=['domain:max.ru','domain:oneme.ru','domain:ozon.ru','domain:ozone.ru','domain:wildberries.ru','domain:avito.ru']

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
cat > "$W/root/usr/libexec/beryl_update.py" <<'BERYL_FILE'
"""Authenticated LuCI updates. Only signed releases from the project feed."""
import base64, fcntl, hashlib, json, os, re, shutil, subprocess as sp, sys, tempfile, time
from pathlib import Path

VERSION='1.28.0-r2'
FEED='https://raw.githubusercontent.com/kolynchek/UltimaVPNandFirewall/main/beryl-ax/release.json'
ROOT=Path('/etc/kolynchek-update')
RAM=Path('/tmp/kolynchek-update')
KEY=Path('/usr/libexec/kolynchek-release.pub')
CONF=Path('/etc/beryl')
os.umask(0o077)

def write(path,data):
    temp=path.with_suffix('.new')
    temp.write_bytes(data)
    temp.replace(path)

def read(path):
    try: return json.loads(path.read_bytes())
    except (OSError,ValueError): return {}

def version(v):
    if not re.fullmatch(r'\d+\.\d+\.\d+-r\d+',v): raise ValueError()
    return tuple(map(int,re.findall(r'\d+',v)))

def run(*cmd,timeout=25):
    return sp.run(cmd,check=True,capture_output=True,timeout=timeout).stdout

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

def status():
    f=lock()
    busy=f is None
    if f: f.close()
    info=read(RAM/'status')
    latest=read(RAM/'release').get('version','')
    previous=read(ROOT/'previous').get('version','')
    return dict(version=VERSION,busy=busy,latest=latest,previous=previous,
                newer=bool(latest and version(latest)>version(VERSION)),
                message=info.get('message',''))

def note(text):
    import beryl_plus
    beryl_plus.log('Обновление · '+text)
    write(RAM/'status',json.dumps(dict(message=text)).encode())

def start(action):
    if action not in ('check','install','rollback','daily'): raise ValueError()
    f=lock()
    if not f: raise RuntimeError()
    with f:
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
    run('sh',RAM/'install.sh',*(() if sys.argv[-1]=='daily' and v!=VERSION else ('--force',)),timeout=300)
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
            if version(read(RAM/'release')['version'])>version(VERSION):main('install')
        return
    if action=='check':
        raw=run('curl','-q','-fsS','--max-time','35','--max-filesize','1000000',FEED,timeout=40)
        data=json.loads(raw)
        verify(data)
        write(RAM/'release',raw)
        note('Обновление доступно' if version(data['version'])>version(VERSION) else 'Установлена актуальная версия')
        return
    target=read(RAM/'release' if action=='install' else ROOT/'previous')
    script=verify(target) if action=='install' else local(target)
    if action=='install' and version(target['version'])<=version(VERSION): raise ValueError()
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
    write(ROOT/'previous',json.dumps(current).encode())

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

def start(mode="quick",host=""):
    guard=lock()
    if not guard: return False
    with guard:
        b.save('diag',{'running':True,'rows':{}})
        sp.Popen([sys.executable,'-B',__file__,mode,host],pass_fds=(guard.fileno(),),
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
    rules=json.loads(command('xray','api','lsrules','-s',b.API,'-t','5'))['rules']
    return bool(rules),'API отвечает' if rules else 'Нет правил'

def routing():
    rules=b.read('active.json')['routing']
    live=json.loads(command('xray','api','lsrules','-s',b.API,'-t','5'))['rules']
    if [(r['ruleTag'],r['outboundTag']) for r in rules['rules']]!=[(r['ruleTag'],r['tag']) for r in live]:
        return False,'Правила Xray расходятся с конфигурацией'
    table=command('nft','list','table','inet','beryl_vpn')
    if 'tproxy' not in table or '12345' not in table: return False,'Нет перехвата TPROXY'
    if 'lookup 12345' not in command('ip','-4','rule','show') or 'dev lo' not in command('ip','-4','route','show','table','12345'):
        return False,'Проверьте таблицу 12345'
    return True,'Xray, TPROXY и таблица 12345'

def youtube():
    code,msg=https('https://www.youtube.com/',True)
    return code==200,msg

def ozon():
    domains=[d for r in b.read('active.json')['routing']['rules'] if r['outboundTag']=='direct' for d in r.get('domain',[])]
    if not {'domain:ozon.ru','domain:ozone.ru'}.issubset(domains): return False,'Проверьте прямые правила Ozon'
    code,msg=https('https://www.ozon.ru/')
    return 200<=code<400,msg

import ipaddress, shutil, concurrent.futures as cf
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
    if player.get('playabilityStatus',{}).get('status')!='OK':
        return None,'YouTube не разрешил воспроизведение тестового ролика'
    streams=player.get('streamingData',{})
    videos=[f for f in streams.get('formats',[])+streams.get('adaptiveFormats',[]) if f.get('mimeType','').startswith('video/')]
    if not videos:return None,'Плеер не сообщил видеоформаты'
    if network:
        if player.get('videoDetails',{}).get('videoId')!='M7lc1UVf-VE':
            return False,'Плеер не подтвердил тестовый ролик'
        code,img=network_asset('https://i.ytimg.com/vi/M7lc1UVf-VE/hqdefault.jpg',youtube_proxy)
        if code!=200 or len(img)<1024 or not img.startswith(b'\xff\xd8\xff') or not img.endswith(b'\xff\xd9'):
            return False,f'Обложка YouTube не подтверждена · HTTP {code}'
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
    idx=b.resolve([e['name'] for e in entries],b.setting('server'))
    idx=b.options([e["name"] for e in entries])[idx]
    choices=[(entries[i]['proxy'],n) for n,i in b.options([e['name'] for e in entries]).items() if i!=idx and entries[i]['proxy']]
    if any(health.candidate(p,n) for p,n in choices[:2]): return True,'Запасной туннель прошёл два HTTPS-запроса'
    return False,'Не найден доступный резерв среди первых двух кандидатов'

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
    code,msg=https('https://'+host+('/report_mapping' if host=='redirector.googlevideo.com' else '/'),tunnel)
    return verdict(code),msg

def safe(fn):
    try: return fn()
    except sp.TimeoutExpired: return False,'Истекло время ожидания'
    except sp.CalledProcessError as e:
        return False,{6:'Ошибка DNS',28:'Тайм-аут',60:'Ошибка сертификата'}.get(e.returncode,'Нет ответа · код '+str(e.returncode))
    except Exception: return False,'Проверка недоступна'

def main(mode,host):
    enabled=Path('/etc/beryl/settings').exists() and b.setting('enabled')
    data=dict(run=str(time.time_ns()),mode=mode,running=True,rows={},server=b.setting('server') if enabled else 'VPN выключен')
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
import fcntl, hashlib, json, os, re, socket, statistics, subprocess as sp, sys, time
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
    if not Path(CLI[0]).is_file():return {'state':'Missing'}
    guard=lock()
    if action=='status':
        if guard: guard.close()
        result={'state':'Disabled','busy':not guard}
        try: result['message']=(DIR/'ts-message').read_text()
        except OSError: pass
        try: result['boot']=run('uci','-q','get','tailscale.settings.enabled')=='1' and sp.call([INIT,'enabled'],stdout=sp.DEVNULL,stderr=sp.DEVNULL)==0
        except (sp.SubprocessError,OSError):result['boot']=False
        result['history']=journal().get('events',[])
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
    if run('uci','changes','tailscale'): raise RuntimeError()
    run('uci','set','tailscale.settings.enabled='+str(int(flag)))
    run('uci','commit','tailscale')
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
    for _ in range(25):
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
    if not all(Path(f).is_file() for f in (INIT,CLI[0])):return None
    if run('uci','-q','get','tailscale.settings.enabled')!='1':return None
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
mkdir -p "$W/luci/usr/libexec/rpcd"
cat > "$W/luci/usr/libexec/rpcd/beryl" <<'BERYL_FILE'
#!/usr/bin/python3
import sys,json
keys=['name','action','country','interval','url','sites']
if sys.argv[1]=='list':
 print(json.dumps({'state':{},'apply':dict.fromkeys(keys,'')}))
 sys.exit()
import subprocess,ssl,http.client,base64
try:
 sys.path.insert(0,'/usr/libexec')
 sys.dont_write_bytecode=True
 if sys.argv[2]=='apply':
  args=json.load(sys.stdin)
  if args.get('action')=='handover_status':
   with open('/tmp/beryl-vpn/handover') as f:progress=json.load(f)
   print(json.dumps({k:progress.get(k) for k in ('busy','ok','target')}))
   sys.exit()
 import beryl_diag,beryl_probe,beryl_sites,beryl_update
 ip=subprocess.check_output(['uci','get','network.lan.ipaddr']).decode().strip().split('/')[0]
 ctx=ssl.create_default_context(cafile='/etc/beryl/cert')
 conn=http.client.HTTPSConnection(ip,9443,timeout=12,context=ctx)
 auth=base64.b64encode(b'admin:'+open('/etc/beryl/password','rb').read().strip()).decode()
 headers={'Authorization':'Basic '+auth,'X-Beryl':'1'}
 if sys.argv[2]=='state':
  conn.request('GET','/state',headers=headers)
 else:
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
  data['update']=beryl_update.status()
  if not data['update']['busy']: data['diag']=beryl_diag.state()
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
  try:
   import beryl_plus
   data['plus']=beryl_plus.state()
  except Exception:pass
 print(json.dumps(data))
except Exception:
 print('{"error":"offline"}')
BERYL_FILE
mkdir -p "$W/luci/usr/share/luci/menu.d"
cat > "$W/luci/usr/share/luci/menu.d/beryl.json" <<'BERYL_FILE'
{"admin/network/beryl":{"title":"Kolynchek VPN","order":65,"action":{"type":"view","path":"beryl"},"depends":{"acl":["luci-app-beryl"]}}}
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
'require ui';
var state=rpc.declare({nobatch:true,object:'beryl',method:'state'});
var writeSites=rpc.declare({nobatch:true,object:'beryl',method:'apply',params:['action','sites']});
var apply=rpc.declare({nobatch:true,object:'beryl',method:'apply',params:['name','action','country','interval','url']});
return view.extend({
 handleSave:null,handleSaveApply:null,handleReset:null,
 load:function(){return state()},
 render:function(data){
  var profiles=E('select'), name=E('input',{placeholder:'Основная'}), url=E('input',{type:'password',autocomplete:'new-password',placeholder:'https://…'}),
  interval=E('input',{type:'number',min:0,max:720}), nodes=E('select'), status=E('p'), last, switching=false;
  const wanIP=E('strong'),vpnIP=E('strong',{'aria-live':'polite'}),ipNote=E('span');
  const ipBlock=E('div',{style:'display:flex;flex-wrap:wrap;gap:8px 26px;padding:10px 12px;margin:0 0 14px;border:1px solid #8885;border-radius:6px;font-variant-numeric:tabular-nums'},[
   E('span',{},['Внешний IP без VPN · ',wanIP]),E('span',{},['IP через VPN · ',vpnIP]),ipNote]);
  function displayIP(ip){return ip==null?'Проверка…':ip||'Нет ответа'}
  function row(label,field){return E('div',{class:'cbi-value'},[E('label',{class:'cbi-value-title'},label),E('div',{class:'cbi-value-field'},[field])])}
  function update(s,init){
   if(!s||s.error||typeof s.enabled!=='boolean'){updateInfo.textContent='Ожидаем ответ службы…';return}
   const phase=!s.auto?'Xray запущен, проверка отключена':
    (s.health||'').startsWith('Туннель доступен')?'VPN работает':
    s.health==='Ожидание проверки'?'Xray запущен, ждём проверки HTTPS':
    (s.health||'').startsWith('Туннель не отвечает')?'Туннель не отвечает':'Нет подтверждения связи';
   if(!switching)status.textContent=s.error?'Панель Beryl недоступна':(s.time||'')+' '+(s.message||'').replace(/^Работает · /,phase+' · ');
   wanIP.textContent=s.error?'—':displayIP(s.wan_ip);
   if(!switching){
    vpnIP.textContent=s.error?'—':!s.enabled?'Выключен':
     s.vpn_ip===undefined?'Ожидание туннеля…':displayIP(s.vpn_ip);
    ipNote.textContent=s.vpn_ip&&s.vpn_ip===s.wan_ip?'Адреса совпадают':'';
   }
   if(init||!last){
    profiles.replaceChildren(new Option('Новая подписка',''));
    (s.profiles||[]).forEach(function(n){profiles.add(new Option(n,n))});
    profiles.value=name.value=s.current||'';interval.value=s.interval;url.value='';
   }
   last=s;showSites(s);if(s.diag)showDiag(s.diag);
   summary.textContent=[s.current||'Нет подписки',s.country,s.auto?'Авторезерв включён':'Авторезерв выключен',s.enabled?s.health:''].filter(Boolean).join(' · ');showUpdate(s.update);
   automatic.checked=!!s.auto;
   health.textContent=!s.auto?'Отключено':!s.enabled?'VPN выключен':
    [s.health,s.preferred?'Предпочтительный сервер · '+s.preferred:'',s.event].filter(Boolean).join(' · ');
   const groups=s.catalog||[{profile:s.current,names:s.countries||[]}];
   const available=groups.flatMap(g=>g.names.map(n=>[g.profile,n]));
   show27(s);show26(s);show25(s,groups);showStartup24(s);render23(s,groups,available);
   const states={encrypted:'требуется шифрование',invalid:'ссылка отклонена',unsupported:'формат не поддерживается',unavailable:'ошибка загрузки'};
   const nested=groups.flatMap(g=>(g.nested||[]).map(x=>[g.profile,x.id,x.title,
    x.status==='ok'?'Серверов: '+x.count:'0 серверов · '+(states[x.status]||'нет данных')].filter(Boolean).join(' · ')));
   subgroups.replaceChildren(...nested.map(text=>E('div',{},text)));
   const key=JSON.stringify(available);
   if(init||nodes.dataset.key!==key){
    nodes.dataset.key=key;
    nodes.replaceChildren();
    if(!available.length)nodes.add(new Option('Загрузка серверов…',''));
    available.forEach(pair=>nodes.add(new Option('',JSON.stringify(pair))));
   }
   const probe=s.probe||{}, tests=probe.groups||[],done=tests.flatMap(g=>Object.values(g.results));
   const notices=groups.filter(g=>g.loading||g.error).map(g=>g.profile+(g.loading?' — загрузка…':' — ошибка обновления'));
   test.disabled=!s.current||!!probe.running||!available.length;
   test.textContent=probe.running?'Проверка…':'Проверить все серверы';
   info.textContent=[probe.running?'Проверено '+done.length+' из '+(probe.total||'…'):
    probe.time?probe.time+' · Работают '+done.filter(r=>r.ok).length+' из '+done.length:'Серверов: '+available.length,
    probe.error,...notices].filter(Boolean).join(' · ');
   available.forEach(([profile,n],i)=>{
    const g=tests.find(x=>x.profile===profile),r=g&&g.results[n];
    const label=(r?(r.ok?'🟢 ':'🔴 '):'')+n+' · '+profile+(r?' · '+(r.ms==null?'нет ответа':r.ms+' мс '+r.kind):'');
    if(nodes.options[i].text!==label)nodes.options[i].text=label;
   });
   if(!switching)nodes.value=JSON.stringify([s.current,s.country]);
   nodes.disabled=switching||!!s.plus?.link?.switch?.busy||!available.length;
   controls();
  }
  function controls(){
   const dirty=!last.current||profiles.value!==last.current||name.value!==last.current||
     !!url.value||String(interval.value)!==String(last.interval);
   const show=(el,on)=>{el.style.display=on?'':'none'};
   show(start,dirty||!last.enabled);
   start.textContent=dirty?'Сохранить и запустить':'Включить VPN';
   show(stop,last.enabled);
   show(refresh,last.enabled);
   show(restart,last.enabled);
   show(save,dirty);
   save.textContent=last.enabled?'Сохранить и выключить VPN':'Сохранить без запуска';
   show(remove,!!profiles.value);
   if(!last.enabled&&!dirty&&!profiles.value)toggleMore(false);
   show(more,last.enabled||dirty||!!profiles.value);
   start.disabled=save.disabled=!name.value.trim()||(!profiles.value&&!url.value.trim());
   refresh.disabled=/обновление подписки|фоновое обновление/.test(last.message||'');
   refresh.textContent=refresh.disabled?'Обновление…':'Обновить списки и подписку';
  }
  nodes.onchange=async function(){
   if(switching||!nodes.value)return;
   const [profile,target]=JSON.parse(nodes.value);
   if(last.enabled&&profile===last.current&&target===last.country)return;
   if(url.value||name.value!==profiles.value||String(interval.value)!==String(last.interval)){
    update(last,false);
    ui.addNotification(null,E('p',{},'Сначала сохраните изменения на вкладке «Подписки».'));
    return;
   }
   switching=true;
   vpnIP.textContent='Проверка…';
   ipNote.textContent='';
   nodes.disabled=true;
   status.textContent='Переключение на '+target+'…';
   try{
    const saved=await state();
    if(saved.error||!saved.catalog.some(g=>g.profile===profile&&g.names.includes(target)))throw Error();
    const result=await apply(profile,'pick',target,String(saved.interval),'');
    if(result.error)throw Error();
    let current;
    if(result.queued){
     const deadline=Date.now()+180000;
     while(Date.now()<deadline){
      await new Promise(resolve=>setTimeout(resolve,1800));
      try{
       const progress=await writeSites('handover_status','');
       if(progress.busy)continue;
       current=await state()
      }catch(e){continue}
      const sw=current?.plus?.link?.switch;
      if(current?.error||!sw||sw.busy||sw.target!==target)continue;
      if(sw.ok===false)break;
      if(sw.ok&&current.country===target&&current.current===profile)break;
     }
     if(!current?.plus?.link?.switch?.ok||current.plus.link.switch.busy||current.country!==target)throw Error();
    }else current=await state();
    if(current.error||current.current!==profile)throw Error();
    switching=false;
    update(current,true);
   }catch(e){
    switching=false;
    update(last,false);
    ui.addNotification(null,E('p',{},'Не удалось подтвердить переключение. Проверьте статус VPN.'));
   }
  };
  profiles.onchange=function(){name.value=profiles.value;url.value='';update(last,false)};
  url.oninput=function(){update(last,false)};
  name.oninput=interval.oninput=controls;
  function button(label,action){
   return E('button',{type:'button',style:'font-size:13px;padding:4px 10px;min-height:30px;line-height:1.4',class:'btn cbi-button '+(action==='start'?'cbi-button-apply':''),click:ui.createHandlerFn(this,function(){
    if(action==='stop'&&last.plus?.safety?.locked&&!confirm('Выключить VPN и снять блокировку Kill Switch?'))return;
    if(action==='delete'&&!confirm('Удалить подписку «'+profiles.value+'»?'))return;
    if(action==='save'&&last.enabled&&!confirm('Сохранить настройки и выключить VPN?'))return;
    toggleMore(false);
    return apply(action==='delete'?profiles.value:name.value,action,(!url.value&&name.value===last.current?last.country||'':''),String(interval.value),url.value).then(function(r){
     if(r.error)return ui.addNotification(null,E('p',{},'Проверьте настройки и доступность панели. Для обновления запустите VPN.'));
     return state().then(function(s){update(s,['start','save','delete'].includes(action))});
    });
   })},label)
  }
  const subgroups=E('div',{style:'margin:8px 0;line-height:1.6'});
  const info=E('span',{'aria-live':'polite'});
  const test=E('button',{type:'button',class:'btn cbi-button cbi-button-action',click:ui.createHandlerFn(this,function(){
   return apply(last.current,'probe','','','').then(function(r){
    if(r.error)return ui.addNotification(null,E('p',{},'Не удалось начать проверку.'));
    return state().then(function(s){update(s,false)});
   });
  })},'Проверить все серверы');
  const automatic=E('input',{type:'checkbox'}),health=E('div',{'aria-live':'polite'});
  automatic.onchange=async function(){
   automatic.disabled=true;
   try{
    const r=await apply('',automatic.checked?'auto_on':'auto_off','','','');
    if(r.error)throw Error();
    update(await state(),false);
   }catch(e){
    automatic.checked=!!last.auto;
    ui.addNotification(null,E('p',{},'Не удалось изменить авторезерв.'));
   }finally{automatic.disabled=false}
  };
  const restart=button('Перезапустить VPN','restart');
  const start=button('Включить VPN','start'),stop=button('Выключить VPN','stop'),
   refresh=button('Обновить списки и подписку','refresh'),save=button('Сохранить без запуска','save'),
   remove=button('Удалить подписку','delete');
  remove.style.color='#bd3939';
  const group='display:flex;gap:8px;align-items:center;flex-wrap:wrap';
  const extra=E('div',{id:'beryl-extra-actions',style:group+';display:none;margin-top:8px'},[restart,save,remove]);
  const more=E('button',{type:'button',class:'btn cbi-button','aria-controls':'beryl-extra-actions','aria-expanded':'false',
   style:'font-size:13px;padding:4px 10px;min-height:30px;line-height:1.4;min-width:76px',
   click:()=>toggleMore(more.getAttribute('aria-expanded')!=='true')},'Ещё ▾');
  function toggleMore(open){
   more.setAttribute('aria-expanded',String(open));
   more.textContent=open?'Ещё ▴':'Ещё ▾';
   extra.style.display=open?'flex':'none';
  }
  const editSites=E('textarea',{rows:4,spellcheck:'false',autocapitalize:'none',autocomplete:'off',
   'aria-label':'Мои сайты без VPN',placeholder:'example.org\nмагазин.рф',style:'width:100%;max-width:42em;resize:vertical;line-height:1.55'});
  const siteNote=E('span',{'aria-live':'polite'});
  let siteDirty=false,siteBusy=false,siteError='';
  const saveSites=E('button',{type:'button',class:'btn cbi-button cbi-button-apply',click:async function(){
   if(siteBusy||!siteDirty)return;
   if(!editSites.value.trim()&&(last.sites||[]).length&&!confirm('Очистить личный список? Встроенные правила останутся.'))return;
   siteBusy=true;siteError='';showSites(last);
   try{
    const result=await writeSites('sites',editSites.value);
    if(result.error){
     siteError=/^[0-9]+$/.test(result.error)?'Проверьте домен в строке '+result.error:
      result.error==='size'?'Максимум 200 сайтов и 12 000 символов.':'Сохранить не удалось.';
    }else{
     last.sites=result.sites;
     last.sites_status=last.enabled?'pending':'off';
     siteDirty=false;
     update(await state(),false);
    }
   }catch(e){siteError='Проверьте соединение с роутером.'}
   finally{siteBusy=false;showSites(last)}
  }},'Сохранить сайты');
  function showSites(s){
   if(!s)return;
   const names=s.sites||[];
   if(!siteDirty&&!siteBusy&&editSites.value!==names.join('\n'))editSites.value=names.join('\n');
   editSites.disabled=siteBusy;
   saveSites.disabled=siteBusy||!siteDirty;
   siteNote.textContent=siteBusy?'Сохранение…':siteError||(siteDirty?'Есть несохранённые изменения':
    ({pending:'Сохранено, ожидается применение…',error:'Ошибка применения. Повтор через 15 секунд.',off:'Сохранено. Применится при запуске VPN.'}[s.sites_status]||'В личном списке · '+names.length));
  }
  editSites.oninput=function(){
   siteDirty=editSites.value!==(last.sites||[]).join('\n');
   siteError='';showSites(last);
  };
  const siteSection=E('div',{class:'cbi-section',style:'margin-top:20px'},[
   E('h3',{},'Мои сайты без VPN'),
   E('p',{},'Введите домены или ссылки по одному на строку. Сайт и его поддомены будут открываться напрямую во всех подписках. Чтобы убрать сайт, удалите строку и сохраните список.'),
   editSites,E('div',{style:group+';margin-top:8px'},[saveSites,siteNote]),
   E('p',{class:'cbi-value-description'},'Изменения действуют для новых соединений. Встроенные правила, включая Ozon, сохраняются отдельно.')]);
  const versions=E('p'),updateInfo=E('div',{'aria-live':'polite'});
  function upgradeButton(label,action){
   return E('button',{type:'button',class:'btn cbi-button',click:async function(){
    if(action!=='check'&&!confirm(label+'? VPN кратковременно прервётся.'))return;
    updateInfo.textContent='Подождите…';
    try{
     const result=await apply('','upgrade_'+action,'','','');
     if(result.error)throw Error();
     update(await state(),false);
    }catch(e){updateInfo.textContent='Проверяем связь с роутером…'}
   }},label);
  }
  const check=upgradeButton('Проверить обновления','check');
  const upgrade=upgradeButton('Обновить','install');
  const rollback=upgradeButton('Откатить версию','rollback');
  function showUpdate(u){
   if(!u)return;
   versions.textContent='Установлена '+u.version+(u.latest?' · GitHub '+u.latest:'')+(u.previous?' · Резерв '+u.previous:'');
   updateInfo.textContent=u.message||'Проверка по кнопке. Перед установкой роутер сохранит настройки и проверит подпись.';
   upgrade.style.display=u.newer?'':'none';
   rollback.style.display=u.previous?'':'none';
   for(const btn of [check,upgrade,rollback])btn.disabled=u.busy;
  }
  const updates=E('div',{class:'cbi-section'},[E('h3',{},'Обновление Kolynchek VPN'),versions,
   E('div',{style:group},[check,upgrade,rollback]),updateInfo]);
  const progress=E('p',{'aria-live':'polite',style:'font-size:1.08em;font-weight:600'});
  const report=E('div'),archive=E('div'),note14=E('p',{'aria-live':'polite'});
  const domain14=E('input',{type:'text',placeholder:'example.org','aria-label':'Домен для проверки',autocomplete:'off',maxlength:512});
  const btn14=(label,fn,primary)=>E('button',{type:'button',class:'btn cbi-button'+(primary?' cbi-button-apply':''),click:fn},label);
  let snapshot14='',plain14='',history14=[],view14=0,pending14=false;
  async function launch14(mode){
   if(pending14)return;
   pending14=true;
   note14.textContent='Запуск…';
   try{
    const reply=await apply(mode==='site'?domain14.value.trim():'',mode==='quick'?'diagnose':'diagnose_'+mode,'','','');
    if(reply.error){note14.textContent=reply.error==='domain'?'Введите публичный домен без параметров и порта.':'Проверка уже идёт или служба недоступна.';return}
    view14=0;snapshot14='';note14.textContent='';
    update(await state(),false);
   }catch(e){note14.textContent='Нет ответа от службы.'}
   finally{pending14=false}
  }
  const quick14=btn14('Быстрая проверка',()=>launch14('quick'));
  const network14=btn14('Сеть · 43 проверки',()=>launch14('network'),true);
  const full14=btn14('Полная проверка',()=>launch14('full'));
  const site14=btn14('Проверить сайт',()=>launch14('site'));
  const copy14=btn14('Копировать отчёт',async()=>{
   try{await navigator.clipboard.writeText(plain14);note14.textContent='Отчёт скопирован без IP, имён серверов и подписки.'}
   catch(e){const area=E('textarea',{readonly:'readonly',rows:6,style:'width:100%'});area.value=plain14;note14.replaceChildren(area);area.select();note14.appendChild(E('span',{},'Скопируйте выделенный текст вручную.'))}
  });
  const diag=E('div',{class:'cbi-section'},[E('h3',{},'Диагностика подключения'),
   E('div',{style:group},[quick14,network14,full14,copy14]),progress,
   E('p',{},'Быстрая — 7 проверок. «Сеть» автоматически проверяет плеер, обложку и видеосервер YouTube, а также файлы привязки приложений Wildberries и Авито. Для проверки видео и главных страниц выберите «Полная проверка». Каждый из двух расширенных режимов обращается к внешним сервисам и измеряет скорость напрямую через Cloudflare (2 МБ вниз, 512 КиБ вверх). Результат — оценка короткой передачи.'),
   E('div',{style:group},[domain14,site14]),E('p',{},'Сайт — HTTPS по первому публичному IPv4. Маршрут рассчитан по активным правилам. Путь и параметры не нужны.'),
   note14,report,archive,E('p',{},'Сервисы проверяются по HTTPS через указанный выход. Это не проверка входа в аккаунт или воспроизведения. DNS и IPv6 проверяются на роутере. Клиентские DNS и VPN могут менять маршрут.')]);
  function advice14(n,v){
   if(v.includes('сертификата'))return 'Проверьте время и доверенные корневые сертификаты роутера.';
   if(v.startsWith('HTTP 4')||v.includes('· HTTP 4'))return 'Сайт ответил с ограничением. Проверьте в браузере.';
   if(v.includes('выключен')||n==='Выход DNS'||n==='Резолвер DNS'&&v.startsWith('Видимый')||n==='Видео YouTube'&&v.startsWith('Нет открытого')||n==='Белые списки'&&v.includes('Дождитесь'))return '';
   if(/DNS/.test(n))return 'Проверьте доступность Quad9 и правила dnsmasq.';
   if(n==='Белые списки')return 'Обновите списки вручную и проверьте расписание.';
   if(n==='Авторезерв')return 'Проверьте список серверов подписки.';
   if(n==='Защита IPv6'||n==='Маршрутизация')return 'Проверьте правила брандмауэра и Xray.';
   if(n==='Температура')return 'Проверьте вентиляцию.';
   if(['Процессор','Память','Хранилище'].includes(n))return 'Проверьте нагрузку и свободные ресурсы.';
   if(n==='Пинг Quad9')return 'Проверьте качество связи с основным роутером.';
   return 'Сравните с другими проверками этого выхода и повторите тест.';
  }
  async function browserResult(a,n,ok){
   if(pending14)return;
   pending14=true;
   try{
    const reply=await apply(n,ok?'browser_ok':'browser_undo',a.run||a.time,'','');
    note14.textContent=reply.error?'Проверка или сервер изменились. Повторите диагностику.':'';
    update(await state(),false);
   }catch(e){note14.textContent='Не удалось сохранить результат.'}
   finally{pending14=false}
  }
  function showDiag(d){
   const key=JSON.stringify(d)+'/'+view14;
   if(snapshot14===key)return;
   snapshot14=key;
   [quick14,network14,full14,site14].forEach(el=>el.disabled=!!d.running);
   history14=d.history||[];
   const a=history14[view14-1]||d,rows=a.rows||{},plan=a.plan||[],items=Object.values(rows);
   const manual=a.manual||{},confirmed=Object.keys(rows).filter(n=>rows[n][0]==='partial'&&manual[n]).length;
   const auto=items.filter(x=>x[0]===true).length,count=auto+confirmed,fail=items.filter(x=>x[0]===false).length;
   const partial=items.filter(x=>x[0]==='partial').length-confirmed;
   const score='Успешно '+count+'/'+plan.length+(confirmed?' (автоматически '+auto+', вручную '+confirmed+')':'');
   const modeName=x=>({quick:'Быстрая',full:'Полная',network:'Сеть',site:'Сайт'})[x.mode]||'';
   progress.textContent=a.error||(a.running?'Проверено '+items.length+' из '+(plan.length||'…'):!plan.length?'Выберите проверку':
    [view14?'История':'',modeName(a),a.time,a.server,score,'Ошибок '+fail,partial?'Частично '+partial:'','Замечаний '+(items.length-count-fail-partial)].filter(Boolean).join(' · '));
   copy14.disabled=!plan.length||!!a.running;
   const lines=['Kolynchek VPN · '+modeName(a)+' · '+(a.time||''),score+' · Ошибок '+fail+' · Частично '+partial+' · Замечаний '+(items.length-count-fail-partial)];
   const content=[];
   for(const g of new Set(plan.map(x=>x[0]))){
    content.push(E('h4',{style:'margin:18px 0 4px;font-weight:600'},g));lines.push(g);
    for(const [section,n] of plan){
     if(section!==g)continue;
     const checked=rows[n]&&rows[n][0]==='partial'&&manual[n];
     const r=rows[n],v=r?r[1]:'Ожидание…',mark=!r?'':checked?'✅ Вручную '+checked+' · Автотест частичный · ':r[0]==='partial'?'◐ Частично · ':r[0]===null?'⚠ ':r[0]?'✅ ':'❌ ';
     const link=r&&r[0]==='partial'?({'Видео YouTube':'https://www.youtube.com/watch?v=M7lc1UVf-VE',Wildberries:'https://www.wildberries.ru/','Авито':'https://www.avito.ru/'})[n]:null;
     const action=link&&!view14&&!a.running&&!a.error&&a.mode==='full'?
      btn14(checked?'Отменить подтверждение':n==='Видео YouTube'?'Видео воспроизводится':n==='Авито'?'Объявления загрузились':'Товары загрузились',()=>browserResult(a,n,!checked)):null;
     const hint=checked?'':link?'Проверьте с устройства в Wi-Fi Beryl. При удалённом доступе через Tailscale маршрут может отличаться.':r&&r[0]!==true?advice14(n,v):'';
     lines.push(n+' '+mark+v.replace(/\b(?:\d{1,3}\.){3}\d{1,3}\b/g,'[IP]')+' '+hint);
     content.push(E('div',{style:'display:flex;justify-content:space-between;align-items:baseline;gap:6px;flex-wrap:wrap;padding:9px 0;border-bottom:1px solid #8884'},[
      E('strong',{},n),E('span',{},mark+v),...(action?[action]:[]),...(hint?[E('small',{style:'width:100%'},[hint,...(link?[' ',E('a',{href:link,target:'_blank',rel:'noopener noreferrer'},n==='Видео YouTube'?'Открыть ролик':'Открыть главную')]:[])])]:[])]));
    }
   }
   plain14=lines.join('\n');report.replaceChildren(...content);
   const go=i=>{view14=i;showDiag(d)};
   archive.replaceChildren(E('h4',{},'История · до 5 проверок в памяти роутера'),E('div',{style:group},[
    btn14('Текущая',()=>go(0),!view14),...history14.map((x,i)=>btn14(modeName(x)+' · '+x.time,()=>go(i+1),view14===i+1))]));
  }
  const summary=E('p');
  const shortcut=(text,index)=>E('button',{type:'button',class:'btn cbi-button',click:()=>selectTab(index)},text);
  let tsActive=false,tsPending=false,tsDirty=false,tsLink='',tsReload=false;
  const tsTitle=E('strong',{'aria-live':'polite'},'Проверяем Tailscale…'),tsDetail=E('p'),tsLogin=E('div'),tsNote=E('p',{'aria-live':'polite'});
  const tsEdit=()=>{tsDirty=true};
  const tsName=E('input',{type:'text',placeholder:'Имя OpenWrt',maxlength:63,input:tsEdit,'aria-label':'Имя устройства Tailscale'});
  const tsToggle=()=>E('input',{type:'checkbox',change:tsEdit});
  const tsDns=tsToggle(),tsRoutes=tsToggle(),tsShield=tsToggle();
  const tsButtons={},tsConfirm={
   connect:'Включить Tailscale и его автозапуск на роутере? После входа доступ к роутеру будет зависеть от правил вашей сети Tailscale.',
   save:'Применить параметры Tailscale? Принятые DNS и маршруты могут изменить доступ к сети.',
   disconnect:'Отключить Tailscale до следующего подключения? Удалённый доступ через него прервётся.',
   logout:'Выйти из Tailscale на этом роутере? Для входа потребуется новая авторизация.',
   disable:'Остановить Tailscale и выключить его автозапуск? Данные входа останутся на роутере.'
  };
  function tsHide(){tsLink='';tsLogin.replaceChildren()}
  const tsHistory=E('div',{style:'max-height:300px;overflow:auto'});
  let tsSignature='';
  function tsDraw(s){
   if(!tsActive)return;
   const labels={Disabled:'Выключен',Missing:'Пакет Tailscale не установлен',NeedsLogin:'Требуется вход',NeedsMachineAuth:'Подтвердите устройство в консоли Tailscale',Running:'Подключён',Stopped:'Отключён',Starting:'Подключение…',NoState:'Запуск…',Unavailable:'Служба не отвечает'};
   if(s.state==='Running'&&s.connected===false)labels.Running='Нет связи с Tailscale';
   tsTitle.textContent='Tailscale · '+(labels[s.state]||'Проверка…')+(s.busy?' · выполняется команда':'');
   tsDetail.textContent=[s.version,s.device,s.ip,s.state==='Running'?'Устройств онлайн: '+s.online:'',s.boot?'Автозапуск включён':'Автозапуск выключен'].filter(Boolean).join(' · ');
   if(!s.busy&&(!tsDirty||tsReload)&&s.name!==undefined){
    tsName.value=s.name;tsDns.checked=s.dns;tsRoutes.checked=s.routes;tsShield.checked=s.shield;tsDirty=false;tsReload=false;
   }

   const events=s.history||[];
   tsNote.textContent=[s.message,events.length?'Последнее восстановление · '+events[0].end:''].filter(Boolean).join(' · ');
   if(tsSignature!==JSON.stringify(events)){
    tsSignature=JSON.stringify(events);
    const rows=events.map(item=>{
     const n=item.seconds;
     const duration=[n>=3600?Math.floor(n/3600)+' ч':'',n>=60?Math.floor(n/60)%60+' мин':'',n%60+' с'].filter(Boolean).join(' ');
     const line=E('div',{style:'padding:10px 0;border-bottom:1px solid #8884'});
     const title=E('strong'),meta=E('div');
     title.textContent=item.reason+' · '+duration;
     meta.textContent=item.start+' → '+item.end+' · '+(item.restarts?'Автоперезапусков: '+item.restarts:'Без автоперезапуска');
     line.append(title,meta);
     return line;
    });
    tsHistory.replaceChildren(...(rows.length?rows:[E('p',{},'Восстановлений пока нет.')]));
   }
   const visible={connect:!['Running','Missing','NeedsMachineAuth'].includes(s.state),save:s.state==='Running',disconnect:['Running','Starting','NeedsLogin','NeedsMachineAuth'].includes(s.state),logout:['Running','Stopped','NeedsMachineAuth'].includes(s.state),disable:s.boot||!['Disabled','Missing'].includes(s.state)};
   if(s.prefsAvailable===false||s.managed===false)visible.save=false;
   for(const [k,b] of Object.entries(tsButtons)){b.style.display=visible[k]?'':'none';b.disabled=!!s.busy}
   for(const el of [tsName,tsDns,tsRoutes,tsShield])el.disabled=!!s.busy||s.state==='Missing'||s.state==='Running'&&s.prefsAvailable===false;
   if(!s.login||!/^https:\/\/login\.tailscale\.com\/a\/[A-Za-z0-9_-]+$/.test(s.login)){tsHide();return}
   if(tsLink===s.login)return;
   tsHide();tsLink=s.login;
   const link=E('a',{href:s.login,target:'_blank',rel:'noopener noreferrer',class:'btn cbi-button cbi-button-apply'},'Открыть страницу входа');
   tsLogin.replaceChildren(E('h4',{},'Авторизация Tailscale'),E('p',{},'Отсканируйте код камерой телефона или откройте ссылку. Не передавайте код и ссылку другим людям.'),link);
   L.require('uqr').then(q=>{
    if(!tsActive||tsLink!==s.login)return;
    const svg=q.renderSVG(s.login,{pixelSize:7,border:4,ecc:'M'});
    tsLogin.insertBefore(E('img',{src:'data:image/svg+xml;charset=utf-8,'+encodeURIComponent(svg),alt:'QR-код входа в Tailscale',style:'display:block;width:260px;max-width:90%;height:auto;background:white;padding:14px;margin:12px 0;image-rendering:pixelated'}),link);
   }).catch(()=>{if(tsLink===s.login)tsNote.textContent='QR-код недоступен. Используйте кнопку входа.'});
  }
  async function tsCall(action){
   if(!tsActive||tsPending)return;
   const edit=action==='save'||action==='connect';
   if(edit&&tsName.value.trim()&&!/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/i.test(tsName.value.trim())){tsNote.textContent='Имя должно содержать латинские буквы, цифры и дефисы.';return}
   if(action!=='status'&&!confirm(tsConfirm[action]))return;
   tsPending=true;
   try{
    if(action!=='status'){
     tsHide();tsNote.textContent='Выполняется команда…';
     const args=edit?JSON.stringify({name:tsName.value.trim(),dns:tsDns.checked,routes:tsRoutes.checked,shield:tsShield.checked}):'';
     const r=await apply(args,'ts_'+action,'','','');
     if(r.error)throw Error();
     tsReload=true;
    }
    const s=await apply('','ts_status','','','');
    if(!s.state||s.error)throw Error();
    tsDraw(s);
   }catch(e){tsHide();tsTitle.textContent='Tailscale · нет ответа';tsNote.textContent='Не удалось получить состояние. Повторите проверку.'}
   finally{tsPending=false}
  }
  function tsBtn(key,text,primary){return tsButtons[key]=btn14(text,()=>tsCall(key),primary)}
  const tsBox=E('div',{class:'cbi-section'},[
   tsTitle,tsDetail,tsLogin,tsNote,row('Имя устройства',tsName),
   row('Параметры',E('div',{style:'display:grid;gap:10px'},[
    E('label',{},[tsDns,' Использовать DNS Tailscale на роутере']),
    E('label',{},[tsRoutes,' Принимать маршруты других устройств']),
    E('label',{},[tsShield,' Блокировать входящие соединения Tailscale'])])),
   E('p',{},'По умолчанию сохраняется DNS Beryl. Для доступа к роутеру оставьте блокировку входящих соединений выключенной. Домашняя подсеть и выходной узел автоматически не публикуются.'),
   E('div',{style:group},[tsBtn('connect','Подключить Tailscale',true),tsBtn('save','Применить настройки',true),btn14('Проверить статус',()=>tsCall('status')),tsBtn('disconnect','Отключить'),tsBtn('disable','Выключить службу'),tsBtn('logout','Выйти из аккаунта')]),
   E('h3',{},'История восстановления Tailscale'),
   E('small',{},'Последние 100 событий по времени роутера. Длительность от обнаружения сбоя до подтверждения связи. Проверка каждые 30 секунд.'),tsHistory
  ]);
  Object.values(tsButtons).forEach(b=>b.disabled=true);
  let active16='',busy16=false,dirty16=false,period16=1,stats16={},device16={},draft16={},signature16='';
  const devRows=E('div'),devMsg=E('p',{'aria-live':'polite'}),devStatus=E('p'),statRows=E('div');
  const label16=(k,d)=>k==='guest'?'Гостевая сеть':k==='other'?'Остальные устройства':d?.name||d?.ip||k;
  const bytes16=n=>{
   const units=['Б','КиБ','МиБ','ГиБ','ТиБ'];let i=0;
   while(n>=1024&&i<4){i++;n/=1024}
   return n.toLocaleString('ru-RU',{maximumFractionDigits:i?2:0})+' '+units[i];
  };
  const speeds16=x=>(x*8/1e6).toFixed(2)+' Мбит/с';
  const save16=btn14('Применить правила',async()=>{
   if(!dirty16||save16.disabled)return;
   if(!confirm('Применить выбранные маршруты к новым подключениям? Режим «Напрямую» выводит трафик устройства из VPN.'))return;
   save16.disabled=true;
   try{
    const r=await writeSites('devices_save',JSON.stringify(draft16));
    if(!r.dev||r.error)throw Error();
    dirty16=false;signature16='';devMsg.textContent='Правила сохранены.';renderDevices16(r);
   }catch(e){devMsg.textContent='Не удалось сохранить. Проверьте доступность выбранного сервера.'}
   finally{save16.disabled=!dirty16}
  },true);
  save16.disabled=true;
  const devicesBox=E('div',{class:'cbi-section'},[E('h3',{},'Маршруты устройств'),devStatus,
   E('p',{},'По белому списку — обычный режим. «Только VPN» и отдельный сервер отправляют через туннель и сайты белого списка. «Напрямую» обходит VPN. Действует на новые внешние IPv4-соединения TCP и UDP при включённом VPN.'),
   devRows,E('div',{style:group+';margin:14px 0'},[save16,btn14('Отменить изменения',()=>{dirty16=false;signature16='';devMsg.textContent='';renderDevices16(device16)})]),devMsg,
   E('small',{},'Привязка по MAC-адресу. Смена частного MAC создаёт новое устройство. Фиксированный сервер не переключается авторезервом. При отсутствии выбранного узла трафик блокируется. Гостевая сеть br-guest управляется и учитывается целиком.')]);
  function renderDevices16(r){
   if(!r.dev)return;
   device16=r;
   devStatus.textContent=r.error?'Ошибка применения. Повторим автоматически.':!last.enabled?'VPN выключен. Правила применятся при запуске.':r.active?'Правила применены':'Ожидаем применения…';
   const sig=JSON.stringify([r.modes,r.known,r.servers,r.dev,r.guest]);
   if(dirty16||sig===signature16)return;
   signature16=sig;draft16={...r.modes};save16.disabled=true;
   const rows=[];
   for(const k of [...Object.keys(r.dev).sort(),'guest']){
    const guest=k==='guest',d=r.dev[k]||{},selected=r.modes[k]||(guest?'off':'list');
    const choices=[['list','По белому списку'],['direct','Напрямую'],['proxy','Только VPN · основной'],...r.servers.map(n=>['pin:'+n,'VPN · '+n])];
    if(guest)choices.unshift(['off','Как в прошивке']);
    if(!choices.some(x=>x[0]===selected))choices.push([selected,'Нет сервера · '+selected.slice(4)]);
    const sel=E('select',{'aria-label':'Маршрут · '+label16(k,d),style:'width:100%;max-width:320px;min-width:0'});
    for(const [v,t] of choices)sel.add(new Option(t,v));
    sel.value=selected;
    sel.disabled=!guest&&!r.known.includes(k);
    sel.onchange=()=>{
     if(sel.value===(guest?'off':'list'))delete draft16[k];else draft16[k]=sel.value;
     dirty16=true;save16.disabled=false;devMsg.textContent='Есть несохранённые изменения.';
    };
    const meta=guest?(r.guest?'br-guest':'br-guest · сейчас не активна'):[d.ip,k,sel.disabled?'Нет свободного слота или VPN выключен':d.online?'В таблице ARP':'Сохранено'].filter(Boolean).join(' · ');
    rows.push(E('div',{style:group+';padding:12px 0;border-bottom:1px solid #8884;justify-content:space-between'},[
     E('div',{style:'flex:1 1 235px;overflow-wrap:anywhere'},[E('strong',{},label16(k,d)),E('div',{},meta)]),sel]));
   }
   devRows.replaceChildren(...rows);
  }
  const picker=E('select',{'aria-label':'Устройство для графиков',style:'width:100%;max-width:420px'});
  const details17=E('div'),events17=E('div');
  let options17='';
  picker.onchange=()=>{details17.textContent='Загрузка…';poll16()};
  function buckets17(timeline){
   const rows=timeline.slice(-period16);
   if(period16!==365)return rows;
   const months={};
   for(const [date,down,up] of rows){
    const m=date.slice(0,7);
    if(!months[m])months[m]=[m,0,0];
    months[m][1]+=down;months[m][2]+=up;
   }
   return Object.values(months);
  }
  let span28='m';
  const ranges28=[['m','Час'],['h','24 часа'],['7','Неделя'],['30','Месяц'],['365','Год']];
  const rangeButtons28=ranges28.map(([key,title])=>btn14(title,()=>{span28=key;renderStats16()}));
  function forecast28(q,used,days){
   const parts=[];
   if(q.expire){
    const left=Math.ceil((q.expire-Date.now()/1000)/86400);
    if(left<=7)parts.push(left<=0?'Срок истёк':'До окончания ≤ 7 дней');
   }
   if(q.total>0&&q.download!=null&&q.upload!=null){
    const rest=Math.max(0,q.total-q.download-q.upload);
    parts.push('Остаток '+bytes16(rest));
    if(rest<=q.total*.2)parts.push('⚠ Осталось не более 20%');
    if(days>=3&&used>0){
     const n=Math.ceil(rest*days/used);
     parts.push('Примерно '+n+' дн. при текущем расходе');
     if(n<=3)parts.push('⚠ Лимит близко');
    }else parts.push('Прогноз после трёх дней с данными');
   }else parts.push('Провайдер не передал остаток трафика');
   return parts.join(' · ');
  }
  function metrics28(m,rows,chart,card){
   if(!m)return;
   const points=m[span28]||m.d.slice(-Number(span28));
   rangeButtons28.forEach((b,i)=>b.className='btn cbi-button'+(span28===ranges28[i][0]?' cbi-button-apply':''));
   rows.push(E('h3',{},'История канала и роутера'),E('div',{style:group},rangeButtons28),
    E('small',{},points[0][0]+' — '+points.at(-1)[0]+' · VPN и напрямую'),
    chart(points.map(p=>[p[1],p[2],p[0]]),bytes16));
   const cards=[];
   for(const [key,title,unit] of [['wan','Интернет','%'],['vpn','Доступность VPN','%'],['temp','Температура',' °C'],['ram','Занято RAM','%']]){
    const factor=['wan','vpn'].includes(key)?100:1;
    let sum=0,count=0;
    const series=points.map(p=>{
     const [a,n]=p[3][key]||[0,0];sum+=a;count+=n;
     return n?factor*a/n:null;
    });
    const avg=count?(factor*sum/count).toFixed(1)+unit:'Нет данных';
    const warning=count&&(key==='temp'&&series.at(-1)>=85||key==='ram'&&series.at(-1)>=90);
    cards.push(E('div',{style:'flex:1 1 235px;min-width:0;padding:10px;border:1px solid #8885;border-radius:6px'},[
     E('strong',{},title+' · '+avg),E('div',{style:'display:flex;height:52px;align-items:end;margin:8px 0'},series.map((v,i)=>E('span',{title:points[i][0]+' · '+(v==null?'нет замера':v.toFixed(1)+unit),style:'flex:1;height:'+(v==null?2:Math.min(100,Math.max(4,v)))+'%;background:'+(v==null?'#8885':v===0?'#d85c46':factor===100?'#109779':'#3179d7')}))),
     E('small',{},(warning?'⚠ Высокое значение · ':'')+'Замеров '+count+(series.at(-1)!=null?' · последний интервал '+series.at(-1).toFixed(1)+unit:''))]));
   }
   rows.push(E('div',{style:group},cards),E('small',{},'Средние по замерам. Серым отмечены пропуски. Выключенный VPN исключён. Новая история собирается с версии 1.28.0.'));
   rows.push(E('h3',{},'Подписки и серверы · '+(period16===1?'сегодня':period16+' дн.')));
   const list=m.owners[period16],week=m.owners[7],days=m.d.slice(-7).filter(p=>p[4]).length;
   const profiles=new Set([...(last.catalog||[]).map(g=>g.profile),...list.map(a=>a[0])]);
   for(const profile of profiles){
    const subset=list.filter(a=>a[0]===profile);
    const total=a=>a.reduce((s,r)=>s+r[2]+r[3],0);
    const entry=(last.catalog||[]).find(g=>g.profile===profile);
    rows.push(E('h4',{},profile+' · '+bytes16(total(subset))));
    if(entry)rows.push(E('p',{},forecast28(entry.quota||{},total(week.filter(a=>a[0]===profile)),days)));
    for(const [,name,down,up] of subset)rows.push(E('div',{style:group+';justify-content:space-between;border-bottom:1px solid #8884;padding:6px 0'},[E('span',{},name),E('span',{},'↓ '+bytes16(down)+' · ↑ '+bytes16(up))]));
   }
   rows.push(E('small',{},'Оценка по расходу этого роутера за последние 7 дней и остатку на момент обновления подписки. В цепочке учитывается выходной узел. Период выбирается сверху.'));
  }
  const statButtons=[1,7,30,365].map((n,i)=>btn14(['Сегодня','7 дней','30 дней','365 дней'][i],()=>{period16=n;renderStats16()}));
  const statsBox=E('div',{class:'cbi-section'},[E('h3',{},'Статистика трафика'),E('div',{style:group},statButtons),statRows,
   E('h3',{},'Трафик устройства'),picker,details17,
   E('h3',{},'История переключений основного сервера'),events17,
   E('small',{},'Показан трафик Xray при включённом VPN. Служебные запросы через контрольный порт учитываются отдельно и не входят в итог. Трафик Tailscale, локальной сети и трафик вне Xray не учитываются. Дни по времени роутера. Сохранение раз в час и при штатной остановке.')]);
  function renderStats16(){
   const data=stats16;if(!data.periods)return;
   statButtons.forEach((b,i)=>{b.className='btn cbi-button'+([1,7,30,365][i]===period16?' cbi-button-apply':'');b.setAttribute('aria-pressed',String([1,7,30,365][i]===period16))});
   const items=data.periods[period16],series=data.series||[],now=data.fresh&&series.length?series[series.length-1]:[0,0];
   const sum=k=>(items[k]||[0,0]).reduce((a,b)=>a+b,0),total=sum('vpn')+sum('direct');
   const blue='#3179d7',green='#109779',card=(name,value,color)=>E('div',{style:'flex:1 1 130px;padding:13px;border:1px solid #8884;border-top:3px solid '+color+';border-radius:6px'},[E('small',{},name),E('div',{style:'font-size:1.35em;font-weight:600;margin-top:5px'},value)]);
   function chart(arr,fmt){
    const peak=Math.max(1,...arr.map(a=>a[0]+a[1]));
    return E('div',{style:'height:104px;display:flex;align-items:flex-end;gap:'+(arr.length>100?0:2)+'px;border-bottom:1px solid #8886;margin:10px 0;background:linear-gradient(transparent 49%,#8882 50%,transparent 51%)'},arr.map(a=>E('div',{style:'flex:1;display:flex;flex-direction:column;justify-content:end;height:100%',title:(a[2]||'')+' '+fmt(a[0])+' / '+fmt(a[1])},[0,1].map(i=>E('div',{style:'height:'+100*a[i]/peak+'%;background:'+(i?green:blue)})))));
   }
   const rows=[E('p',{},'Начало учёта: '+(data.first||'ожидаем данные')),E('div',{style:group},[card('Всего',bytes16(total),'#888'),card('VPN',bytes16(sum('vpn')),blue),card('Напрямую',bytes16(sum('direct')),green)]),
    E('h4',{},'Скорость сейчас'),E('div',{style:group},[card('↓ Получено',speeds16(now[0]),blue),card('↑ Отправлено',speeds16(now[1]),green)]),
    chart(series,speeds16),E('small',{},data.fresh?'Последние 60 измерений · обычно раз в 5 секунд':'Нет свежих данных. Проверьте состояние VPN или дождитесь обновления.')];
   if(period16>1){
    const timeline=buckets17(data.timeline);
    rows.push(E('h4',{},(period16===365?'По месяцам':'По дням')+' · VPN и напрямую'),chart(timeline.map(a=>[a[1],a[2],a[0]]),bytes16),E('div',{style:group+';justify-content:space-between'},[E('small',{},timeline[0][0]),E('small',{},timeline[timeline.length-1][0])]));
   }
   metrics28(data.metrics,rows,chart,card);
   rows.push(E('h4',{},'По устройствам'));
   const dev=device16.dev||{},keys=Array.from(new Set([...Object.keys(items),...Object.keys(dev)])).filter(k=>!['vpn','direct'].includes(k)).sort((a,b)=>sum(b)-sum(a));
   for(const k of keys){
    const x=items[k]||[0,0];
    rows.push(E('div',{style:'padding:10px 0;border-bottom:1px solid #8884'},[E('div',{style:group+';justify-content:space-between'},[E('strong',{},label16(k,dev[k])),E('span',{},bytes16(sum(k)))]),E('small',{},(k.includes(':')?k+' · ':'')+'↓ '+bytes16(x[0])+' · ↑ '+bytes16(x[1])),E('div',{style:'height:4px;margin-top:6px;background:'+blue+';width:'+Math.min(100,sum(k)*100/Math.max(1,total))+'%'})]));
   }
   statRows.replaceChildren(...rows);
   const choices=Object.keys(data.periods[365]).filter(k=>!['vpn','direct'].includes(k)).sort();
   const opts=choices.map(k=>[k,label16(k,dev[k])+(dev[k]&&label16(k,dev[k])!==k?' · '+k:'')]);
   if(options17!==JSON.stringify(opts)){
    options17=JSON.stringify(opts);
    const old=picker.value;
    picker.replaceChildren(...opts.map(([k,t])=>new Option(t,k)));
    if(choices.includes(old))picker.value=old;
   }
   picker.disabled=!choices.length;
   if(!choices.length)details17.textContent='Пока нет трафика устройств.';
   else if(data.client===picker.value){
    const pair=items[data.client]||[0,0], live=data.live, speed=data.fresh&&live.length?live[live.length-1]:[0,0];
    const bins=buckets17(data.detail);
    const hint=E('div',{'aria-live':'polite'});
    const bars=chart(bins.map(([day,d,u])=>[d,u,day]),bytes16);
    const inspect=i=>{const [day,d,u]=bins[i];hint.textContent=day+' · ↓ '+bytes16(d)+' · ↑ '+bytes16(u)};
    Array.from(bars.children).forEach((el,i)=>{
     el.tabIndex=0;el.style.cursor='pointer';el.onclick=el.onfocus=el.onmouseenter=()=>inspect(i);
    });
    inspect(bins.length-1);
    details17.replaceChildren(E('div',{style:group},[card('↓ Получено',bytes16(pair[0]),blue),card('↑ Отправлено',bytes16(pair[1]),green)]),
     E('h4',{},data.fresh?'Сейчас · ↓ '+speeds16(speed[0])+' · ↑ '+speeds16(speed[1]):'Нет свежих измерений'),chart(live,speeds16),
     E('h4',{},period16===365?'По месяцам за 365 дней':'По дням'),bars,hint);
   }
   events17.style.cssText='max-height:260px;overflow:auto';
   events17.replaceChildren(...(data.events.length?data.events.map(([at,from,to,auto])=>{
    const line=E('div',{style:'padding:8px 0;border-bottom:1px solid #8884'});
    line.textContent=at+' · '+(auto?'Авторезерв':'Смена сервера')+' · '+from+' → '+to;return line;
   }):[E('p',{},'Переключений пока нет.')]));

  }
  async function poll16(){
   if(!active16||busy16)return;
   busy16=true;
   try{
    if(active16==='Устройства'||!device16.dev){
     const r=await writeSites('devices','');if(!r.dev)throw Error();renderDevices16(r);
    }
    if(active16==='Статистика'){
     const r=await writeSites('usage',picker.value);if(!r.periods)throw Error();stats16=r;renderStats16();
    }
   }catch(e){if(active16==='Устройства')devStatus.textContent='Нет ответа службы.';else statRows.textContent='Не удалось загрузить статистику.'}
   finally{busy16=false;if(active16==='Статистика'&&stats16.client!==undefined&&stats16.client!==picker.value&&stats16._retry!==picker.value){stats16._retry=picker.value;poll16()}}
  }
  const dashboard=E('div'),journal=E('div'),quota=E('div'),viaBox=E('div'),starsBox=E('details');
  const box23='padding:12px;border:1px solid #8885;border-radius:8px;margin:6px 0';
  const columns23='display:grid;grid-template-columns:repeat(auto-fit,minmax(155px,1fr));gap:10px';
  const btn23=(label,fn)=>E('button',{type:'button',class:'btn',click:async e=>{
   const el=e.currentTarget;el.disabled=true;
   try{await fn()}catch(err){ui.addNotification(null,E('p',{},'Операция не завершена. Проверьте данные и связь с роутером.'))}
   finally{el.disabled=false}
  }},label);
  const api23=async(op,x)=>{const r=await writeSites('plus_'+op,JSON.stringify(x));if(!r||r.error||!Object.keys(r).length)throw Error();return r};
  const cross23=E('input',{type:'checkbox'}),daily23=E('input',{type:'checkbox'}),hour23=E('select');
  for(let i=0;i<24;i++)hour23.add(new Option(String(i).padStart(2,'0')+':00',i));
  let draft23=null,routeKey23='',favKey23='';
  const save23=async fields=>{
   const p={...last.plus.prefs,...fields};
   await api23('prefs',p);last.plus.prefs=p;
   update(await state(),false);ui.addNotification(null,E('p',{},'Настройки сохранены'),'info')
  };
  const time23=E('div',{style:box23},[E('h4',{},'Автообновление пакета'),
   E('label',{},[daily23,' Ежедневно проверять и устанавливать подписанные версии в течение выбранного часа по времени роутера. Возможен перерыв связи.']),
   E('div',{style:group},[hour23,btn23('Сохранить расписание',()=>save23({auto:daily23.checked,hour:Number(hour23.value)}))])]);
  const reserve23=E('div',{style:box23},[E('label',{},[cross23,' Использовать другие подписки, если в текущей нет доступного резерва. Возможен расход трафика обеих подписок.']),
   btn23('Сохранить авторезерв',()=>save23({cross:cross23.checked}))]);
  const pw23=E('input',{type:'password',autocomplete:'new-password',placeholder:'Пароль от 12 символов'}),file23=E('input',{type:'file',accept:'.kvpn'}),msg23=E('p');
  let busy23=false;
  async function archive23(op){
   if(busy23)return;
   if(pw23.value.length<12){msg23.textContent='Нужно минимум 12 символов';return}
   if(op==='restore'&&!confirm('Заменить настройки, подписки, правила и статистику этой копией и перезапустить VPN?'))return;
   busy23=true;msg23.textContent='Обработка…';
   try{
    const password=pw23.value;
    if(op==='export'||op==='bundle'){
     const {token,size}=await api23(op,{password});
     let blob='';
     while(blob.length<size){const {chunk}=await api23('read',{token,offset:blob.length});if(!chunk)throw Error();blob+=chunk}
     const link=document.createElement('a');link.download='Kolynchek-'+new Date().toISOString().slice(0,10)+(op==='bundle'?'.zip':'.kvpn');
     link.href=URL.createObjectURL(new Blob([op==='bundle'?Uint8Array.from(atob(blob),c=>c.charCodeAt(0)):blob],{type:'application/octet-stream'}));link.click();setTimeout(()=>URL.revokeObjectURL(link.href),30000);
     msg23.textContent='Зашифрованная копия сформирована';
    }else{
     const f=file23.files[0];if(!f||f.size>8388608)throw Error();
     const blob=await f.text(),{token}=await api23('begin',{});
     for(let i=0;i<blob.length;i+=12000)await api23('append',{token,offset:i,chunk:blob.slice(i,i+12000)});
     const r=await api23(op,{token,password});
     msg23.textContent=(op==='verify'?'Копия проверена без изменений':'Импорт запущен. Обновите страницу через минуту')+' · Подписок '+r.count+' · Дней '+r.days;
    }
   }catch(e){msg23.textContent='Проверьте файл, пароль и подключение к LuCI.'}
   finally{busy23=false;pw23.value=''}
  }
  const backup23=E('div',{style:box23},[E('h4',{},'Резервная копия'),
   E('p',{},'Включает ссылки подписок, настройки VPN, правила и статистику. Используйте доверенное подключение через Tailscale или HTTPS. Пароль обрабатывается роутером.'),
   E('div',{style:group},[pw23,btn23('Скачать копию',()=>archive23('export')),btn23('Комплект восстановления ZIP',()=>archive23('bundle'))]),
   E('div',{style:group},[file23,btn23('Проверить копию',()=>archive23('verify')),btn23('Восстановить',()=>archive23('restore'))]),msg23]);
  function render23(s,groups,pairs){
   const x=s.plus;if(!x)return;
   const p=x.prefs,star=pair=>p.stars.some(a=>a[0]===pair[0]&&a[1]===pair[1]);
   if(!draft23){cross23.checked=p.cross;daily23.checked=p.auto;hour23.value=p.hour;draft23=true}
   const key=JSON.stringify([pairs,p.stars]);
   if(key!==favKey23){
    favKey23=key;
    const checks=pairs.map(pair=>{const c=E('input',{type:'checkbox'});c.checked=star(pair);return c});
    starsBox.replaceChildren(E('summary',{},'Избранные серверы · '+p.stars.length),
     E('div',{style:columns23},pairs.map(([a,b],i)=>E('label',{},[checks[i],' '+b+' · '+a]))),
     btn23('Закрепить в начале списка',()=>save23({stars:pairs.filter((_,i)=>checks[i].checked)})));
   }
   const via=x.via,k=JSON.stringify([pairs,via]);
   if(routeKey23!==k){
    routeKey23=k;
    const relay=E('select'),checks=pairs.map(([a,b])=>{const c=E('input',{type:'checkbox'});c.checked=a===via.profile&&[via.server,...(via.extra_servers||[])].includes(b);return c});
    relay.add(new Option('Выберите промежуточный сервер',''));
    pairs.forEach(([a,b],i)=>relay.add(new Option(b+' · '+a,i)));
    relay.value=via.profile?String(pairs.findIndex(([a,b])=>a===via.via_profile&&b===via.via_server)):'';
    const submit=async v=>{await api23('via',v);routeKey23='';update(await state(),false);ui.addNotification(null,E('p',{},'Маршрут сохранён. Для активного выхода перезапустите VPN.'),'info')};
    viaBox.replaceChildren(E('h4',{},'Цепочка VPN'),E('p',{},'Сначала выберите промежуточный VLESS, затем выходы одной другой подписки. Расходуется трафик обеих подписок.'),
     relay,E('div',{style:columns23},pairs.map(([a,b],i)=>E('label',{},[checks[i],' '+b+' · '+a]))),
     E('div',{style:group},[btn23('Сохранить цепочку',async()=>{
      const dest=pairs.filter((_,i)=>checks[i].checked),[a,b]=pairs[relay.value]||[];
      if(!a||!dest.length||dest.some(([n])=>n===a||n!==dest[0][0]))throw Error();
      await submit({profile:dest[0][0],server:dest[0][1],extra_servers:dest.slice(1).map(d=>d[1]),via_profile:a,via_server:b})
     }),btn23('Удалить цепочку',()=>confirm('Удалить правило для всех выходов?')&&submit({}))]));
   }
   pairs.sort((a,b)=>Number(star(b))-Number(star(a)));
   const fmt=v=>v==null?'…':v+'%',rates=x.series.at(-1),speed=i=>rates?(rates[i]*8/1e6).toFixed(2)+' Мбит/с':'—';
   const cards=[['Процессор',fmt(x.cpu)],['Память',fmt(x.ram)],['Температура',x.temp==null?'—':x.temp+' °C'],['Устройства в LAN',String(x.clients)],['↓ Приём',speed(0)],['↑ Передача',speed(1)]];
   const canvas=E('canvas',{width:900,height:90,style:'width:100%;height:90px',role:'img','aria-label':'Приём и передача, последние 60 замеров'});
   const g=canvas.getContext('2d'),max=Math.max(1,...x.series.flat());
   ['#16b6a1','#eb9641'].forEach((color,i)=>{g.beginPath();g.strokeStyle=color;g.lineWidth=2;x.series.forEach((v,j)=>g.lineTo(j*899/Math.max(1,x.series.length-1),87-v[i]*84/max));g.stroke()});
   dashboard.replaceChildren(E('div',{style:columns23},cards.map(([n,v])=>E('div',{style:box23},[E('small',{},n),E('div',{style:'font-size:19px;font-weight:600'},v)]))),canvas,E('small',{},'Последние 60 замеров · зелёный — приём, оранжевый — передача'));
   quota.replaceChildren(...groups.map(a=>{
    const q=a.quota||{};
    return E('div',{style:box23},[a.profile,a.error?'Ошибка':a.loading?'Обновление…':'Серверов '+a.names.length,a.stamp?'Кэш от '+new Date(a.stamp*1000).toLocaleString():'',q.expire?'До '+new Date(q.expire*1000).toLocaleDateString():'',q.total&&q.upload!=null&&q.download!=null?'Осталось '+(Math.max(0,q.total-q.upload-q.download)/1073741824).toFixed(2)+' ГиБ':''].filter(Boolean).join(' · '))
   }));
   journal.replaceChildren(...x.events.map(r=>E('div',{style:'padding:8px;border-bottom:1px solid #8884'},r.join(' · '))));
  }
  const stage24={cache:'Чтение настроек и кэша',cached:'Применение сохранённых правил',feed:'Получение подписки',lists:'Подготовка белых списков',validate:'Проверка конфигурации Xray',xray:'Запуск Xray',routes:'Настройка маршрутов',ready:'Маршруты готовы',https:'HTTPS через VPN подтверждён',failed:'Ошибка запуска'};
  const timeline24=E('details',{style:box23}),headline24=E('summary'),steps24=E('div');
  timeline24.append(headline24,steps24);
  function showStartup24(s){
   const steps=s.plus?.startup||[],end=steps.at(-1);
   timeline24.hidden=!s.enabled;
   if(!s.enabled)return;
   let title=end?stage24[end[0]]:'Ожидание службы';
   if(end?.[0]==='ready')title+=s.auto?' · '+(s.health||'Ожидание проверки HTTPS'):' · Автопроверка отключена';
   headline24.textContent='Последний запуск · '+title+(end?.[0]==='https'?' за '+end[1]+' с':'');
   steps24.replaceChildren(E('small',{},'Время от запуска службы VPN, в секундах'),...steps.map(([k,t])=>E('div',{},'+'+t+' с · '+stage24[k])));
  }
  function anonymous24(s,d){
   const x=s.plus||{},p=x.platform||{};
   const check=v=>v===true?'ok':v===false?'fail':v==='partial'?'partial':'unknown';
   const version=(v,re)=>typeof v==='string'&&re.test(v)?v:'unknown';
   return {
    format:1,package:version(s.update?.version,/^\d+\.\d+\.\d+-r\d+$/),
    model:version(p.model,/^GL-MT(?:3000|3600BE)$/),
    openwrt:version(p.openwrt,/^\d+\.\d+(?:\.\d+|-SNAPSHOT)?$/),
    enabled:!!s.enabled,ready:!!s.ready,failover:!!s.auto,
    startup:(x.startup||[]).filter(([k,t])=>Object.hasOwn(stage24,k)&&Number.isFinite(t)).map(([k,t])=>[k,t]),
    mode:version(d.mode,/^(quick|network|full|site)$/),
    checks:d.plan.map(([,name],i)=>({id:i+1,result:check(d.rows?.[name]?.[0])}))
   };
  }
  const export24=btn23('Скачать обезличенный отчёт',()=>{
   const d=history14[view14-1]||last.diag;
   if(!d?.plan?.length||d.running||d.error){ui.addNotification(null,E('p',{},'Сначала завершите диагностику'));return}
   const link=document.createElement('a');
   link.download='kolynchek-diagnostics.json';
   link.href=URL.createObjectURL(new Blob([JSON.stringify(anonymous24(last,d),null,2)],{type:'application/json'}));
   link.click();setTimeout(()=>URL.revokeObjectURL(link.href),30000);
  });
  const report24=E('div',{style:box23},[export24,E('p',{},'В файле будут модель, версии, текущий статус VPN, этапы последнего запуска и результаты выбранной диагностики по номерам. Отправки разработчику нет.')]);
  const routes25=E('div'),fields25=E('div'),status25=E('p'),agh25=E('div'),bench25=E('div');
  let loaded25=false,pairs25=[],draft25=[],aghKey25='';
  function editor25(){
   fields25.replaceChildren(...draft25.map((item,i)=>{
    const title=E('input',{placeholder:'Название',maxlength:48}),server=E('select',{style:'max-width:100%'}),domains=E('textarea',{rows:4,placeholder:'Один домен в строке',style:'width:100%;min-height:90px'});
    title.value=item.title;domains.value=item.domains.join('\n');
    title.oninput=()=>item.title=title.value;
    domains.oninput=()=>item.domains=domains.value.split(/\s+/).filter(Boolean);
    const current=JSON.stringify([item.profile,item.server]);
    server.add(new Option('Выберите сервер',''));
    pairs25.forEach(([a,b])=>server.add(new Option(b+' · '+a,JSON.stringify([a,b]))));
    server.value=current;
    if(server.selectedIndex<0&&item.server){server.add(new Option('Недоступен · '+item.server,current));server.value=current}
    if(!item.server)server.value='';
    server.onchange=()=>{[item.profile,item.server]=JSON.parse(server.value||'["",""]')};
    return E('div',{style:box23},[E('div',{style:group},[title,server,btn23('Убрать',()=>{draft25.splice(i,1);editor25()})]),domains]);
   }));
  }
  function add25(preset){
   if(draft25.length>=16)return;
   draft25.push({title:preset?'YouTube':'',domains:preset?['youtube.com','youtu.be','googlevideo.com','ytimg.com','youtube-nocookie.com','youtubei.googleapis.com','youtube.googleapis.com','yt3.ggpht.com']:[],profile:'',server:''});
   editor25();
  }
  routes25.append(E('h4',{},'Группы сайтов'),E('p',{},'Правила устройства имеют приоритет над группами. Группы применяются сверху вниз перед белым списком. При отсутствии сервера сайты группы блокируются. Введите до 200 доменов без путей, поддомены включаются автоматически.'),fields25,
   E('div',{style:group},[btn23('Добавить группу',()=>add25(false)),btn23('Шаблон YouTube',()=>add25(true)),btn23('Применить группы',async()=>{
    const clean=draft25.map(x=>({...x,title:x.title.trim(),domains:x.domains.map(v=>new URL('https://'+v.trim()).hostname.toLowerCase().replace(/\.$/,''))}));
    if(draft25.some(x=>x.domains.some(v=>/[\/:@?#*\\]/.test(v))))throw Error();
    await api23('groups',clean);loaded25=false;update(await state(),false);
   })]),status25);
  const benchStart25=btn23('Измерить скорость VPN',async()=>{
   await api23('bench',{});update(await state(),false)
  });
  const result25=E('div');
  bench25.append(E('h4',{},'Производительность VPN'),E('p',{},'Три пары загрузок с Cloudflare напрямую и через VPN. До 48 МиБ трафика. Тест занимает канал и может временно замедлить интернет.'),benchStart25,result25);
  function show25(s,groups){
   const f=s.plus?.features;if(!f)return;
   const pairs=groups.flatMap(g=>g.names.map(n=>[g.profile,n]));
   if(!loaded25||JSON.stringify(pairs)!==JSON.stringify(pairs25)){
    if(!loaded25)draft25=JSON.parse(JSON.stringify(f.groups));
    loaded25=true;pairs25=pairs;editor25();
   }
   const r=f.groupStatus||{};
   status25.textContent=!s.enabled?'Сохранено групп · '+f.groups.length+' · VPN выключен':r.error?'Ошибка применения. Проверьте конфигурацию Xray':r.key!==f.groupKey?'Применение правил…':r.missing?.length?'Заблокированы из-за отсутствия сервера · '+r.missing.join(', '):'Активных групп · '+f.groups.length;
   const a=f.agh;
   if(aghKey25!==JSON.stringify(a)){
    aghKey25=JSON.stringify(a);
    const labels={off:'Служба выключена',absent:'Конфигурация GL.iNet не найдена',prepared:'DNS подготовлен. Включите AdGuard Home в GL.iNet',running:a.active?'Фильтрация через Quad9 DoH и VPN активна':'Ожидание подтверждения DoH',external:'Внешние DNS. Для подготовки остановите AdGuard Home',unsupported:'Нестандартная конфигурация. Изменений нет'};
    const actions=[];
    const toggle=async reset=>{
     if(!confirm(reset?'Вернуть предыдущие серверы DNS в AdGuard Home?':'Сохранить текущие серверы DNS и заменить их на локальный Quad9 DoH через VPN?'))return;
     await api23(reset?'agh_reset':'agh',{});update(await state(),false)
    };
    if(a.status==='off')actions.push(btn23('Подготовить DNS AdGuard Home',()=>toggle(false)));
    if(a.status==='prepared'&&a.saved)actions.push(btn23('Вернуть прежний DNS',()=>toggle(true)));
    agh25.replaceChildren(E('h4',{},'AdGuard Home'),E('p',{},labels[a.status]+(a.port?' · порт '+a.port:'')),E('p',{},'Поддерживается отдельный порт DNS GL.iNet. После подготовки AdGuard Home использует 127.0.0.1:15354 и зависит от службы VPN. При остановке фильтра dnsmasq возвращается к штатному DoH.'),...actions);
   }
   const b=f.bench||{};
   benchStart25.disabled=!s.ready||!s.enabled||!!b.running;
   const hints={cpu:'Возможное ограничение — загрузка ядра CPU',path:'Проверьте другой сервер или маршрут VPN',similar:'Скорости близки. Проверьте предел внешнего канала'};
   result25.replaceChildren(E('p',{},b.running?'Измерений завершено · '+b.count+'/6':b.error?'Замер не завершён. Повторите при стабильном соединении.':b.rows?b.time+' · Медиана напрямую '+b.direct+' Мбит/с · через VPN '+b.vpn+' Мбит/с · пик VPN '+b.peak+' Мбит/с. '+hints[b.hint]:''),
    ...(b.rows||[]).map(([v,c],i)=>E('div',{},(i%2?'VPN':'Напрямую')+' · '+v+' Мбит/с · самое загруженное ядро '+c+'%')));
  }
  const mode26=E('select'),note26=E('div'),detail26=E('div'),flags26=E('div'),alert26=E('p');
  const modes26={normal:'Обычный режим',strict:'Kill Switch',emergency:'Аварийный выход напрямую'};
  Object.entries(modes26).forEach(([v,label])=>mode26.add(new Option(label,v)));
  const select26=()=>{
   note26.textContent={
    normal:'При сбое служба восстанавливает VPN. Дополнительная блокировка во время запуска выключена.',
    strict:'Пока VPN включён, запрещён обход туннеля клиентами основной сети. Белый список обрабатывает Xray. Если Xray остановлен, внешние сайты недоступны. Выключение VPN вручную снимает блокировку.',
    emergency:'При исчерпании попыток восстановления или недоступности всех резервов VPN выключится. Интернет пойдёт напрямую до ручного запуска VPN.'
   }[mode26.value]
  };
  mode26.onchange=select26;
  const save26=btn23('Применить режим',async()=>{
   if(mode26.value==='emergency'&&!confirm('Разрешить автоматический выход в интернет без VPN при аварии?'))return;
   if(last.plus.safety.mode==='strict'&&mode26.value!=='strict'&&!confirm('Снять дополнительную блокировку Kill Switch?'))return;
   const reply=await apply(mode26.value,'protection','','','');
   if(reply.error)throw Error();
   const s=await state();
   if(s.plus.safety.mode!==mode26.value)throw Error();
   update(s,false)
  });
  const audit26=btn23('Проверить защиту',async()=>{
   const r=await apply('','audit','','','');
   if(r.error)throw Error();
   update(await state(),false)
  });
  const protection26=E('div',{},[
   E('h3',{},'Защита и восстановление'),
   E('div',{style:box23},[E('div',{style:group},[mode26,save26]),note26,detail26]),
   E('h4',{},'Самодиагностика'),flags26,audit26,
   E('p',{},'Первый запуск через 30 секунд, затем каждые 5 минут. Если идёт обновление правил или другая проверка, тест дождётся своей очереди.'),
   E('p',{},'Контроль DNS проверяет настройки роутера и ответы Quad9. Отдельный DNS внутри приложений и браузеров может использовать свой маршрут.')
  ]);
  let lastMode26='';
  function show26(s){
   const f=s.plus?.safety;if(!f)return;
   if(lastMode26!==f.mode){lastMode26=mode26.value=f.mode;select26()}
   const dns={vpn:'Настроен DoH через VPN',direct:'Резервный DoH напрямую',missing:'Нет правил DoH',mismatch:'Правила DNS отличаются от ожидаемых'}[f.dns];
   const status=f.locked?'Блокировка LAN действует':f.mode==='strict'&&s.enabled?'Ошибка блокировки LAN':'Дополнительная блокировка LAN выключена';
   alert26.textContent=[f.emergency&&!s.enabled?'Аварийный выход напрямую с '+f.emergency:'',s.enabled&&f.dns!=='vpn'?dns:'',s.enabled&&f.mode==='strict'?status:'',s.enabled&&f.pause?'Лимит перезапусков · '+f.pause+' с':''].filter(Boolean).join(' · ');
   alert26.hidden=!alert26.textContent;
   detail26.replaceChildren(...[
    'Текущий режим · '+modes26[f.mode],status,dns,'Автоперезапусков за 10 минут · '+f.attempts+' из 3',
    f.verified?'Проверенная конфигурация Xray сохранена':'Ожидание проверенной конфигурации Xray',
    f.restored?'Копия восстановлена · '+f.restored:''
   ].filter(Boolean).map(v=>E('div',{style:'padding-top:6px'},v)));
   const labels={xray:'Xray',routes:'Маршрутизация и TPROXY',vpn:'HTTPS через VPN',dns:'Quad9 DoH через VPN',resolver:'Проверка DNS-резолвера',tailscale:'Tailscale'};
   flags26.replaceChildren(E('p',{},!s.enabled?'VPN выключен':f.checking?'Идёт проверка…':f.at?'Последняя проверка · '+f.at:'Ожидание проверки'),
    E('div',{style:columns23},Object.entries(f.tests).map(([k,v])=>E('div',{style:box23},[(v===null?'Отключено · ':v?'✓ ':'⚠ '),labels[k]]))));
   audit26.disabled=!s.enabled||f.checking;
  }
  const mobile27=E('input',{type:'checkbox'}),adaptive27=E('input',{type:'checkbox'}),mtu27=E('input',{type:'number',min:1280,max:1500,placeholder:'Авто',style:'width:110px'});
  const quality27=E('div'),ranks27=E('div'),feedback27=E('p'),mtuInfo27=E('p'),trend27=E('p'),route27=E('p',{'aria-live':'polite'});
  let init27=false;
  const probe27=btn23('Подобрать MTU',async()=>{await api23('mtu',{});update(await state(),false)});
  const use27=btn23('Вставить результат',()=>{mtu27.value=last.plus.link.mtu.size});
  const save27=btn23('Сохранить профиль',async()=>{
   if(!mtu27.checkValidity())throw Error();
   const x={mobile:mobile27.checked,adaptive:adaptive27.checked,mtu:Number(mtu27.value)};
   await api23('link',x);feedback27.textContent='Сохранено. Новый размер сегмента применяется при следующем подключении. Для текущего сервера используйте «Ещё → Перезапустить VPN».';
   init27=false;update(await state(),false)
  });
  quality27.append(E('h4',{},'Качество соединения'),
   E('div',{style:box23},[
    E('label',{style:'display:block'},[mobile27,' Профиль LTE/5G · более редкие замеры, повышенный порог задержки, MTU 1400 по умолчанию']),
    E('label',{style:'display:block'},[adaptive27,' При устойчивом замедлении искать более быстрый сервер в текущей подписке']),
    E('p',{},'Требуется авторезерв. Дополнительная загрузка 64 КиБ каждые 2 минуты или каждые 5 минут для LTE/5G, плюс проверки кандидатов.'),
    trend27,E('div',{style:group},[E('span',{},'MTU для TCP через VPN'),mtu27,probe27,use27]),
    E('p',{},'1280–1500 байт или пустое поле для штатного значения профиля. Настройки Wi-Fi и WAN не изменяются.'),mtuInfo27,save27,feedback27]),
   E('details',{style:box23},[E('summary',{},'Рейтинг серверов за 30 дней'),E('p',{},'Нажмите «Проверить все серверы», чтобы пополнить рейтинг. Оценка учитывает успешность, пинг и скорость короткой загрузки.'),ranks27]));
  function show27(s){
   const f=s.plus?.link;if(!f)return;
   if(!init27){
    mobile27.checked=f.options.mobile;adaptive27.checked=f.options.adaptive;mtu27.value=f.options.mtu||'';init27=true
   }
   const a=f.switch||{},m=f.mtu||{},t=f.trend||{};
   route27.textContent=a.busy?({queue:'Ожидание завершения фоновой задачи',probe:'Проверяем новый сервер',route:'Обновляем маршруты'}[a.phase]||'Подготовка')+' · '+a.target:
    a.ok?a.time+' · '+a.target+' · без перезапуска Xray · '+a.seconds+' с':a.ok===false?'Переключение не подтверждено. Проверьте текущий маршрут.':'';
   probe27.disabled=!!m.running||!s.enabled||!s.ready;
   use27.disabled=!m.size||m.server!==s.country||m.profile!==s.current;
   mtuInfo27.textContent=m.running?'Проверяем пакеты без фрагментации…':m.size?m.server+' · '+m.size+' байт · '+(m.kind==='server'?'подтверждено до сервера':'замер до Quad9, VPN-сервер не ответил на ICMP. Это ориентир для внешней сети.'):m.size===0?'Размер не подтверждён. Настройки оставлены без изменений.':'';
   trend27.textContent=!f.options.adaptive?'':!s.auto?'Авторезерв выключен':t.sample?'Ответ HTTPS '+t.sample.delay+' мс · медленных замеров подряд '+t.slow:'Ожидание замера';
   ranks27.replaceChildren(...f.rows.map((r,i)=>E('div',{style:'padding:9px 0;border-bottom:1px solid #8884'},[
    E('strong',{},(i+1)+'. '+r.name+' · '+r.profile+' · '+r.score+'/100'),
    E('div',{},['Замеров '+r.count,'Успешно '+r.success+'%',r.ms!=null?r.ms+' мс':'',r.speed!=null?r.speed+' Мбит/с':'',r.delay!=null?'HTTPS '+r.delay+' мс':''].filter(Boolean).join(' · '))
   ])));
   if(!f.rows.length)ranks27.textContent='Пока нет замеров';
  }
  const pages=[
   ['Обзор',[ipBlock,summary,alert26,timeline24,dashboard,E('div',{style:group},[shortcut('Выбрать сервер',1),shortcut('Настроить подписку',2),shortcut('Диагностика',4)])]],
   ['Серверы',[row('Сервер',nodes),route27,E('div',{style:group},[test,info]),starsBox,reserve23,subgroups,quality27,
    E('p',{},'Выбор запускает проверку нового сервера. При успешной подготовке клиент меняет маршрут. После названия указана подписка. 🟢 HTTPS работает, 🔴 проверка не прошла. TCP показывает задержку подключения, если ICMP недоступен.'),
    row('Авторезерв',E('div',{},[E('label',{},[automatic,' Переключаться после трёх сбоев при доступном интернете и возвращаться на выбранный сервер']),health]))]],
   ['Подписки',[quota,E('p',{},'Для подключения выберите сервер на вкладке «Серверы». Здесь можно выбрать подписку для редактирования или добавить новую.'),shortcut('Выбрать сервер',1),row('Подписка',profiles),row('Название',name),row('Ссылка на подписку (HTTPS)',url),row('Обновление, ч (0 — вручную)',interval)]],
   ['Маршрутизация',[E('p',{},'Белый список идёт напрямую. Остальной внешний трафик IPv4 сети br-lan проходит через VPN. Пересылка IPv6 заблокирована.'),siteSection,routes25,viaBox,agh25]],
   ['Диагностика',[diag,bench25,report24]],
   ['Устройства',[devicesBox]],
   ['Статистика',[statsBox]],
   ['Tailscale',[tsBox]],
   ['Настройки',[updates,time23,backup23]],['Журнал',[journal]],['Защита',[protection26]]
  ];
  const panels=pages.map(([label,children])=>E('section',{'aria-label':label,style:'padding:14px 0'},children));
  const links=pages.map(([label],i)=>E('button',{type:'button',class:'btn',click:()=>selectTab(i)},label));
  const vpnActions=E('div',{style:'border-top:1px solid #8885;padding-top:12px'},[E('div',{style:group},[start,stop,refresh,more]),extra]);
  function selectTab(index){
   tsActive=pages[index][0]==='Tailscale';
   active16=['Устройства','Статистика'].includes(pages[index][0])?pages[index][0]:'';
   if(active16)poll16();
   vpnActions.style.display=tsActive||active16?'none':'block';
   if(tsActive)tsCall('status');else tsHide();
   panels.forEach((panel,i)=>{
    panel.style.display=i===index?'block':'none';
    links[i].setAttribute('aria-pressed',String(i===index));
    links[i].style.cssText='padding:7px 10px;border:0;border-bottom:3px solid '+(i===index?'#149b83;font-weight:bold;background:#149b831a':'transparent;background:transparent');
   });
  }
  update(data,true);
  selectTab(data.current?0:2);
  poll.add(poll16,5);
  poll.add(function(){if(tsActive)return tsCall('status')},4);
  poll.add(function(){return state().then(function(s){update(s,false)})},4);
  return E('div',{},[E('h2',{},'Kolynchek VPN'),status,
   E('nav',{'aria-label':'Kolynchek VPN',style:group+';gap:3px;border-bottom:1px solid #8885'},links),
   ...panels,vpnActions]);
 }
});
BERYL_FILE
if [ "$lan" != br-lan ]; then
 for item in root/usr/libexec/beryl_devices.py root/usr/libexec/beryl-fw root/usr/libexec/beryl.html luci/www/luci-static/resources/view/beryl.js; do
  sed -i "s/br-lan/$lan/g" "$W/$item"
 done
fi
panel="$W/root/usr/libexec/beryl.html"
sed "s/@BERYL_MODEL@/$model/g" "$panel" >"$panel.tmp"
mv "$panel.tmp" "$panel"
python3 -B "$W/apk-builder.py" "$W"
apk --allow-untrusted verify "$W"/*.apk
if [ "$mode" = --build-only ]; then
 echo "Packages in $W"
 trap - EXIT
 exit 0
fi
if ! uci -q get 'dhcp.@dnsmasq[0]' >/dev/null || [ ! -x /etc/init.d/dnsmasq ]; then
 die 'Для DNS YouTube требуется dnsmasq.'
fi
[ -z "$(uci changes dhcp)" ] || die 'Сначала примените или отмените несохранённые изменения DHCP в LuCI.'
apk --no-network --allow-untrusted add --simulate "$W"/*.apk
logdir=/tmp/kolynchek-update
mkdir -p "$logdir"
chmod 700 "$logdir"
journal="$logdir/installer.log"
logstep() { echo "$(date +%T) $1" >>"$journal"; }
if [ ! -f "$journal" ] || [ "$(wc -c <"$journal")" -gt 16384 ]; then : >"$journal"; fi
logstep 'Начало установки 1.28.0-r2'
oldpid=$(cat /var/run/beryl.pid 2>/dev/null || :)
case "$oldpid" in *[!0-9]*|'') oldpid= ;; esac
for f in settings sites devices via.json preferences groups.json protection.json link.json; do
 if [ -f "/etc/beryl/$f" ]; then sha256sum "/etc/beryl/$f" >>"$W/preserved"; fi
done
apk --no-network --allow-untrusted add "$W"/*.apk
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
            live=json.loads(run('xray','api','lsrules','-s','127.0.0.1:10085','-t','5'))['rules']
            if not active or [(r['ruleTag'],r['outboundTag']) for r in active]!=[(r['ruleTag'],r['tag']) for r in live]: raise ValueError()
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
apk info -e beryl-vpn luci-app-beryl
lan_result=$(python3 -B /usr/libexec/beryl_lan.py) || { logstep 'Ошибка проверки локального домена'; exit 1; }
logstep "$lan_result"
echo "$lan_result"
if [ -f "$0" ]; then
 python3 -B - "$0" <<'RECORD'
import base64,hashlib,json,sys
from pathlib import Path
sys.path.insert(0,'/usr/libexec')
from beryl_update import VERSION,ROOT,write
payload=Path(sys.argv[1]).read_bytes()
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
logstep 'Установка завершена'
echo 'Kolynchek VPN установлен. Автозапуск S99 включён.'
python3 -B /usr/libexec/beryl_luci.py "$ip" $(uci -q get uhttpd.main.listen_https || :) || echo 'Проверьте адрес LuCI в панели GL.iNet.'
KOLYNCHEK_EMBEDDED_ROUTER_SH
(cd "$tmp" && printf '%s  router.sh\n' "$sha" | shasum -a 256 -c -) || die 'Файл повреждён. Скачайте его заново.'
mkdir -p "$HOME/.ssh"
echo "Kolynchek VPN · подключение к $ip"
if [ -n "$force" ]; then echo 'Принудительный режим. Совместимость с этой моделью не гарантируется.'; fi
# Use one SSH session, preserve the exit code and stream progress to Terminal.
mkfifo "$tmp/progress"
tee "$tmp/output" < "$tmp/progress" &
logger_pid=$!
rc=0
ssh -T -o ConnectTimeout=12 -o ServerAliveInterval=20 -o StrictHostKeyChecking=ask \
 -o HostKeyAlias="beryl-second-$ip" -o "UserKnownHostsFile=$HOME/.ssh/known_hosts_beryl_second" \
 "root@$ip" "set -e; f=\$(mktemp); trap 'rm -f \"\$f\"' EXIT; cat >\"\$f\"; sh \"\$f\" $mode $force" \
 < "$tmp/router.sh" > "$tmp/progress" || rc=$?
wait "$logger_pid"
[ "$rc" = 0 ] || die 'Операция не завершена. Проверьте сообщения выше.' 
[ "$mode" = install ] || exit 0
port=$(sed -n -E 's|^https://[0-9.]+(:[0-9]+)?/cgi-bin/luci/admin/network/beryl$|ok\1|p' "$tmp/output" | head -1)
if [ -z "$port" ]; then echo 'Установка завершена. Адрес LuCI не подтверждён.'; exit 0; fi
url="https://$ip${port#ok}/cgi-bin/luci/admin/network/beryl"
echo "Открываю $url"
open "$url" || echo "Откройте ссылку вручную: $url"
