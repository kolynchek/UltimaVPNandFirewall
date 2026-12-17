#!/bin/sh
# Ultima VPN & Firewall - experimental bootstrap
set -eu
umask 077
[ "$(id -u)" = 0 ] || exit 1
command -v opkg >/dev/null
grep -q '24.10.4' /etc/openwrt_release
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
P="$W/data"
mkdir -p "$P/usr/bin" "$P/usr/lib/ultima" "$P/etc/ultima" "$W/control"
cat > "$P/usr/lib/ultima/core.py" <<'PY'
import base64, ipaddress, json, os, re, subprocess, sys, tempfile, uuid
from pathlib import Path
from urllib.parse import urlsplit, parse_qs, unquote_plus
D=Path('/etc/ultima')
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
            reason=str(exc) if isinstance(exc,ValueError) and str(exc).startswith(('schema check ','unexpected user fields','invalid encryption type')) else 'invalid field value or missing field'
            raise ValueError('Unsupported JSON outbound at server '+str(i+1)+': '+reason) from None
    return result
def subscription(u):
    raw=fetch(u).strip()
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
            nets.append(n)
    nets=list(ipaddress.collapse_addresses(nets))
    count=sum(n.num_addresses for n in nets)
    if not (500<=len(domains)<=5000 and 70000<=len(nets)<=250000 and 150000<=count<=750000) or any(n.prefixlen<16 for n in nets): raise ValueError('Whitelist bounds')
    return {'domains':domains,'ip':[str(n) for n in nets],'addresses':count}
def config(db,server):
    return {'log':{'loglevel':'warning'},'inbounds':[{'listen':'127.0.0.1','port':10808,'protocol':'socks','settings':{'udp':True}},{'listen':'127.0.0.1','port':12345,'protocol':'dokodemo-door','settings':{'network':'tcp,udp','followRedirect':True},'streamSettings':{'sockopt':{'tproxy':'tproxy'}},'sniffing':{'enabled':True,'destOverride':['http','tls','quic'],'routeOnly':True}}],'outbounds':[server['proxy'],{'tag':'direct','protocol':'freedom'},{'tag':'block','protocol':'blackhole'}],'routing':{'domainStrategy':'IPOnDemand','rules':[{'type':'field','domain':['domain:max.ru','domain:oneme.ru'],'outboundTag':'direct'},{'type':'field','domain':['full:'+d for d in db['domains']],'outboundTag':'direct'},{'type':'field','ip':db['ip'],'outboundTag':'direct'},{'type':'field','network':'tcp,udp','outboundTag':'proxy'}]}}
def main():
    cmd=sys.argv[1]
    if cmd in ('subscription','refresh'):
        import getpass
        u=getpass.getpass('HTTPS subscription URL: ') if cmd=='subscription' else read('subscription.json')
        servers=subscription(u.strip())
        save('servers.json',servers); save('subscription.json',u.strip())
        print('Imported',len(servers))
    elif cmd=='whitelist':
        db=whitelist()
        if (D/'balanced.json').exists():
            old=read('balanced.json')
            for a,b in [(len(old['domains']),len(db['domains'])),(len(old['ip']),len(db['ip'])),(old['addresses'],db['addresses'])]:
                if abs(a-b)>a*.2: raise ValueError('Excessive change')
            if old==db: print('Unchanged'); return
        save('balanced.json',db); print(len(db['domains']),len(db['ip']),db['addresses'])
    elif cmd=='validate':
        db=read('balanced.json')
        servers=read('servers.json')
        selected=None
        for i,server in enumerate(servers,1):
            stream=server['proxy']['streamSettings']
            # Conservative: old packaged Xray may silently ignore newer fields.
            if 'finalmask' in stream or server['proxy']['protocol']=='hysteria' or any(u.get('encryption')!='none' for e in server['proxy']['settings'].get('vnext',[]) for u in e['users']):
                print('Server',i,': deferred (requires newer Xray compatibility verification)')
                continue
            cfg=config(db,server)
            with tempfile.NamedTemporaryFile(mode='w',suffix='.json') as f:
                json.dump(cfg,f); f.flush()
                p=subprocess.run(['xray','run','-test','-config',f.name],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=60)
            print('Server',i,':', 'syntax OK' if p.returncode==0 else 'syntax failed')
            if p.returncode==0 and selected is None: selected=i
        if selected is None: raise ValueError('No validated candidate')
        save('candidate.json',config(db,servers[selected-1]))
        print('Candidate',selected,'validated; routing NOT enabled')
    else: raise ValueError('Unknown command')
if __name__=='__main__': main()
PY
cat > "$P/usr/bin/ultima" <<'SH'
#!/bin/sh
umask 077
exec flock -n /tmp/ultima.lock python3 -B /usr/lib/ultima/core.py "$@"
SH
chmod 755 "$P/usr/bin/ultima"
cat > "$W/control/control" <<'CTL'
Package: ultima-gateway
Version: 0.1.4-alpha
Architecture: all
Maintainer: Ultima VPN
Depends: python3, xray-core, curl, flock
Description: Experimental configuration preparation only. No firewall activation.
CTL
mkdir -p /root/ultima-packages
printf '2.0\n' > "$W/debian-binary"
tar -C "$P" -czf "$W/data.tar.gz" .
tar -C "$W/control" -czf "$W/control.tar.gz" .
tar -C "$W" -czf /root/ultima-packages/ultima-gateway_0.1.4-alpha_all.ipk ./debian-binary ./control.tar.gz ./data.tar.gz
case "${1:-}" in
 --build-only) exit 0;;
 '') opkg update; opkg install /root/ultima-packages/ultima-gateway_0.1.4-alpha_all.ipk;;
 *) exit 1;;
esac
echo 'Preparation only: ultima subscription; ultima whitelist; ultima validate'
