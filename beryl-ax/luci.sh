#!/bin/sh
set -eu
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/control" "$W/data"
mkdir -p "$W/data/usr/libexec/rpcd"
cat > "$W/data/usr/libexec/rpcd/beryl" <<'END'
#!/usr/bin/python3
import sys,json
keys=['name','action','server','interval','url']
if sys.argv[1]=='list':
 print(json.dumps({'state':{},'apply':dict.fromkeys(keys,'')}))
 sys.exit()
import subprocess,ssl,http.client,base64
try:
 ip=subprocess.check_output(['uci','get','network.lan.ipaddr']).decode().strip().split('/')[0]
 ctx=ssl.create_default_context(cafile='/etc/beryl/cert')
 conn=http.client.HTTPSConnection(ip,9443,timeout=12,context=ctx)
 auth=base64.b64encode(b'admin:'+open('/etc/beryl/password','rb').read().strip()).decode()
 headers={'Authorization':'Basic '+auth,'X-Beryl':'1'}
 if sys.argv[2]=='state':
  conn.request('GET','/state',headers=headers)
 else:
  args=json.load(sys.stdin)
  conn.request('POST','/',json.dumps({k:args.get(k,'') for k in keys}),headers)
 r=conn.getresponse()
 print(r.read().decode() if r.status==200 else '{"error":"settings"}')
except Exception:
 print('{"error":"offline"}')
END
mkdir -p "$W/data/usr/share/luci/menu.d"
cat > "$W/data/usr/share/luci/menu.d/beryl.json" <<'END'
{"admin/network/beryl":{"title":"Beryl VPN","order":65,"action":{"type":"view","path":"beryl"},"depends":{"acl":["luci-app-beryl"]}}}
END
mkdir -p "$W/data/usr/share/rpcd/acl.d"
cat > "$W/data/usr/share/rpcd/acl.d/beryl.json" <<'END'
{"luci-app-beryl":{"description":"Manage Beryl VPN","read":{"ubus":{"beryl":["state"]}},"write":{"ubus":{"beryl":["apply"]}}}}
END
mkdir -p "$W/data/www/luci-static/resources/view"
cat > "$W/data/www/luci-static/resources/view/beryl.js" <<'END'
'use strict';
'require view';
'require rpc';
'require poll';
'require ui';
var state=rpc.declare({nobatch:true,object:'beryl',method:'state'});
var apply=rpc.declare({nobatch:true,object:'beryl',method:'apply',params:['name','action','server','interval','url']});
return view.extend({
 handleSave:null,handleSaveApply:null,handleReset:null,
 load:function(){return state()},
 render:function(data){
  var profiles=E('select'), name=E('input',{placeholder:'Основная'}), url=E('input',{type:'password',autocomplete:'new-password',placeholder:'https://…'}),
  server=E('input',{type:'number',min:1,max:100}), interval=E('input',{type:'number',min:0,max:720}), nodes=E('select'), status=E('p'), last;
  function row(label,field){return E('div',{class:'cbi-value'},[E('label',{class:'cbi-value-title'},label),E('div',{class:'cbi-value-field'},[field])])}
  function update(s,init){
   status.textContent=s.error?'Панель Beryl недоступна':(s.time||'')+' '+s.message;
   if(s.error)return;
   if(init){
    profiles.replaceChildren(new Option('Новая подписка',''));
    (s.profiles||[]).forEach(function(n){profiles.add(new Option(n,n))});
    profiles.value=name.value=s.current||'';server.value=s.server;interval.value=s.interval;url.value='';
   }
   if(last!==JSON.stringify(s.names)){
    last=JSON.stringify(s.names);
    nodes.replaceChildren(new Option('Выберите узел',''));
    (s.names||[]).forEach(function(n,i){nodes.add(new Option((i+1)+' · '+n,i+1))});
    nodes.value=s.server;
   }
  }
  profiles.onchange=function(){name.value=profiles.value;url.value='';server.value=1};
  nodes.onchange=function(){server.value=nodes.value||1};
  function button(label,action){
   return E('button',{class:'btn cbi-button '+(action==='start'?'cbi-button-apply':''),click:ui.createHandlerFn(this,function(){
    if(action==='delete'&&!confirm('Удалить подписку?'))return;
    return apply(name.value,action,String(server.value),String(interval.value),url.value).then(function(r){
     if(r.error)return ui.addNotification(null,E('p',{},'Проверьте настройки и доступность панели. Для обновления запустите VPN.'));
     return state().then(function(s){update(s,action!=='refresh')});
    });
   })},label)
  }
  update(data,true);
  poll.add(function(){return state().then(function(s){update(s,false)})},10);
  return E('div',{},[E('h2',{},'Beryl VPN'),status,E('p',{},'Белый список идёт напрямую. После запуска VPN применяется ко всей основной сети br-lan. Пересылка IPv6 блокируется.'),
   E('div',{class:'cbi-section'},[row('Подписка',profiles),row('Название',name),row('Ссылка на подписку (HTTPS)',url),row('Узлы активной подписки',nodes),row('Номер сервера',server),row('Обновление, ч (0 — вручную)',interval)]),
   E('p',{},'Для сохранённого профиля ссылку можно оставить пустой. Сохранение без запуска отключит VPN.'),
   E('div',{style:'display:flex;gap:8px;flex-wrap:wrap'},[button('Сохранить и запустить','start'),button('Сохранить без запуска','save'),button('Обновить списки и подписку','refresh'),button('Выключить VPN','stop'),button('Удалить','delete')])])
 }
});
END
chmod 755 "$W/data/usr/libexec/rpcd/beryl"
cat > "$W/control/control" <<'END'
Package: luci-app-beryl
Version: 1.0.1-1
Architecture: all
Maintainer: Beryl VPN
Depends: luci-base, beryl-vpn
Description: LuCI management for Beryl VPN
END
printf '2.0\n' > "$W/debian-binary"
tar -C "$W/data" -czf "$W/data.tar.gz" .
tar -C "$W/control" -czf "$W/control.tar.gz" .
pkg=/tmp/luci-app-beryl_1.0.1-1_all.ipk
tar -C "$W" -czf "$pkg" ./debian-binary ./control.tar.gz ./data.tar.gz
[ "${1:-}" != --build-only ] || exit 0
opkg install "$pkg"
for cache in /tmp/luci-indexcache.*; do [ ! -f "$cache" ] || rm "$cache"; done
/etc/init.d/rpcd reload
