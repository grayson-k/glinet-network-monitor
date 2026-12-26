// Runs the page's script against made-up data and checks the headline it would show.
const fs=require('fs'),vm=require('vm'),html=fs.readFileSync(__dirname+'/../src/index.html','utf8');
const src=html.match(/<script>([\s\S]*)<\/script>/)[1];
const now=Math.floor(Date.now()/1000),OFF=-6*86400; // router clock six days behind
async function page(status,row,offset=0){
  const els={},ids=new Set([...html.matchAll(/id="([^"]+)"/g)].map(m=>m[1])),el=id=>!ids.has(id)?null:els[id]||(els[id]={style:{},dataset:{},children:[],classList:{toggle(){}},addEventListener(){},textContent:'',innerHTML:'',firstElementChild:{textContent:''},clientWidth:600,clientHeight:120,
    getContext:()=>new Proxy({},{get:()=>()=>{},set:()=>true})});
  const t=now+offset,live=[];for(let i=300;i>=0;i--)live.push(row(t-i,i));
  const files={'status.txt':'now='+t+'\nt1=1.1.1.1\nt2=8.8.8.8\nbad_ms=150\n'+status,'live.csv':live.join('\n'),'recent.csv':'','clients.txt':'mac|ip|name|type|signal|state|since|last','devices.txt':'','events.log':t+'|vpn|a <b>','diag.txt':''};
  const ctx={console,setTimeout:()=>0,clearTimeout(){},setInterval(){},addEventListener(){},AbortController,window:{devicePixelRatio:1},getComputedStyle:()=>({getPropertyValue:()=>'#000'}),
    document:{getElementById:el,querySelector:q=>{throw Error('use an id, not '+q)},querySelectorAll:()=>[],documentElement:{}},
    fetch:async u=>{if(/^https/.test(u))return {};const f=files[u.split('?')[0]];return {ok:f!==undefined,text:async()=>f,headers:{get:()=>new Date(t*1000).toUTCString()}}}};
  vm.createContext(ctx);vm.runInContext(src+';globalThis.dbg=buildDebug',ctx);
  await new Promise(r=>setTimeout(r,60));ctx.text=await ctx.dbg();ctx.els=els;return ctx;
}
let bad=0;const is=(n,a,b)=>{const ok=a===b;if(!ok)bad=1;console.log((ok?'ok   ':'FAIL ')+n+(ok?'':': expected ['+b+'], got ['+a+']'))};
const ping=(t)=>t+',4,20,21,,-50,wwan,0,,,x,O,p',tcp=t=>t+',4,30,,,-50,wwan,0,,,x,O,t',lost=t=>t+',4,,,,-50,wwan,0,,,x,N,p';
const base='state=O\nhttp=ok\ndns=ok\nlan=ok\nlan_dns=ok\nlan_via=uplink\nvpn_state=off\nkillswitch=off\nclock=synced\nclock_off=0\nload=0.1\nmem=50\ntemp=60\ndisk=2\n';
(async()=>{
  const big=async(s,r,o)=>(await page(s,r,o)).els['st-big'].textContent;
  is('page: healthy',await big(base,ping),'Online');
  const p=await page(base,(t,i)=>i>250?lost(t).replace(',N,',',O,'):tcp(t));
  is('page: ping blocked is still online',p.els['st-big'].textContent,'Online');
  is('page: ping blocked shows no loss',p.els['loss-big'].textContent,'0.0%');
  is('page: ping blocked shows no outage',p.els['n-out'].textContent,'(0)');
  is('page: offline',await big(base.replace('=O','=N'),lost),'Offline');
  is('page: sign-in',await big(base.replace('=O','=P'),lost),'Sign-in needed');
  const k=base.replace('lan=ok','lan=blocked\nlan_why=killswitch').replace('vpn_state=off','vpn_state=nohs').replace('killswitch=off','killswitch=blocking');
  is('page: router online, devices blocked',await big(k,ping),'Devices are blocked');
  is('page: VPN down but devices ok',await big(base.replace('vpn_state=off','vpn_state=nohs'),ping),'Online, VPN down');
  is('page: router clock six days behind still shows data',await big(base.replace('clock=synced','clock=wrong\nclock_off='+OFF),ping,OFF),'Online, clock is wrong');
  is('page: old rows from the previous version still load',await big(base,t=>t+',4,20,21,,-50,wwan,0,,,x'),'Online');
  const vt=async(s,r=ping)=>(await page(base+'uplink=net A\n'+s,r)).els;
  is('VPN test: not tested here',(await vt('probe=open\nprobe_net=net B\nprobe_time='+now))['vt-big'].textContent,'Not tested on this network');
  is('VPN test: reachable',(await vt('probe=open\nprobe_port=51820\nprobe_net=net A\nprobe_time='+now))['vt-big'].textContent,'The VPN should work here');
  let e=await vt('killswitch=set\nprobe=noreply\nprobe_port=51820\nprobe_net=net A\nprobe_time='+now);
  is('VPN test: no answer warns about the kill switch',/probably not/.test(e['vt-big'].textContent)&&/cut off every device/.test(e['vt-sub'].textContent),true);
  is('VPN test: old result asks for a new test',/test again/.test((await vt('probe=open\nprobe_net=net A\nprobe_time='+(now-30000)))['vt-sub'].textContent),true);
  e=(await page(k,ping)).els;
  is('path: kill switch shown at the devices link',e['l-lan'].className+' '+e['l-lan'].firstElementChild.textContent,'lk bad Blocked by kill switch');
  is('path: internet link still fine',e['l-net'].className,'lk ok');
  is('path: no measurements is not shown as OK',(await page(base,()=>'')).els['l-net'].className,'lk');
  is('path: silent gateway is not a fault',(await page(base,t=>t+',,20,21,,-50,wwan,0,,,x,O,p')).els['l-up'].className,'lk ok');
  is('page: text is escaped',p.els['tel'].innerHTML.includes('a &lt;b&gt;'),true);
  is('page: debug text has the new checks',/LAN devices: ok/.test(p.text)&&/EVENT LOG/.test(p.text)&&!/undefined|NaN/.test(p.text),true);
  if(bad)console.log(p.text.split('\n').filter(l=>/undefined|NaN/.test(l)).slice(0,5).join('\n'));
  process.exit(bad);
})();
