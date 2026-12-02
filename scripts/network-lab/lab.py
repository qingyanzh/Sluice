#!/usr/bin/env python3
"""Explicit, isolated Linux-router lab. Planning and unit tests never run SSH.

The router must already have a private LAN connected to a dedicated macOS guest.
No host bridges, physical host routes, package installers or production servers
are configured by this tool. Router changes are restricted to the marked lab NIC.
"""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import time
import uuid
import argparse
import ipaddress
import json
from pathlib import Path
import re
import shlex
import subprocess
import sys

SCENARIOS = ('baseline', 'offline', 'dns-timeout', 'dns-hijack', 'loss',
             'latency', 'small-mtu', 'router-only', 'portal')
MARKER = '/etc/sluice-network-lab.json'
STATE = '/run/sluice-network-lab'
TABLE = 'sluice_lab'


def config(value):
    required = {'router', 'client', 'interface', 'wan', 'gateway', 'prefix', 'dns_upstream'}
    optional={'probe_ip','client_interface','client_service','client_core','client_uid'}
    if not required.issubset(value) or set(value)-required-optional:
        raise ValueError('configuration must contain exactly ' + ', '.join(sorted(required)))
    for key in ('router', 'client'):
        if not re.fullmatch(r'[A-Za-z0-9_][A-Za-z0-9_.@-]*', value[key]):
            raise ValueError('invalid SSH host: ' + key)
    if value['router'] == value['client']:
        raise ValueError('router and client must be separate dedicated guests')
    for key in ('interface', 'wan'):
        if not re.fullmatch(r'[a-zA-Z][a-zA-Z0-9_.-]{0,14}', value[key]):
            raise ValueError('invalid interface')
    if value['interface'] == value['wan'] or value['interface'] == 'lo':
        raise ValueError('the laboratory NIC must be separate from management/uplink')
    gateway = ipaddress.ip_interface(value['gateway'])
    prefix = ipaddress.ip_network(value['prefix'])
    if gateway.version != 4 or not gateway.ip.is_private or gateway.ip.is_loopback or gateway.ip.is_link_local or gateway.ip.is_unspecified or gateway.ip.is_multicast or gateway.ip in ipaddress.ip_network('0.0.0.0/8') or gateway.network.prefixlen < 24 or gateway.ip in (gateway.network.network_address,gateway.network.broadcast_address):
        raise ValueError('gateway must be an isolated private IPv4 /24 or narrower')
    if prefix.version != 6 or not prefix.subnet_of(ipaddress.ip_network('fc00::/7')) or prefix.prefixlen != 64:
        raise ValueError('prefix must be an isolated ULA /64')
    upstream = ipaddress.ip_address(value['dns_upstream'])
    if upstream.is_loopback or upstream.is_unspecified or upstream in gateway.network:
        raise ValueError('DNS upstream must be a separate reachable fixture/resolver')
    if 'probe_ip' in value:
        peer=ipaddress.ip_address(value['probe_ip'])
        if peer not in ipaddress.ip_network('198.51.100.0/24') or peer in gateway.network or str(peer)=='198.51.100.77':
            raise ValueError('probe_ip must be isolated from the LAN and reserved hijack address')
    if 'client_interface' in value and not re.fullmatch(r'en[0-9]+',value['client_interface']):raise ValueError('invalid client interface')
    if 'client_core' in value and not Path(value['client_core']).is_absolute():raise ValueError('client core must be absolute')
    if 'client_uid' in value and (not isinstance(value['client_uid'],int) or value['client_uid']<501):raise ValueError('invalid client user')
    return dict(value)


def plan(c, scenario):
    """Pure desired state; only the router agent interprets it into system operations."""
    if scenario not in SCENARIOS:
        raise ValueError('unknown scenario')
    c = config(c)
    return {'scenario': scenario, 'interface': c['interface'], 'wan': c['wan'],
            'gateway': c['gateway'], 'prefix': c['prefix'], 'dns_upstream': c['dns_upstream'],
            'up': scenario != 'offline', 'mtu': 1280 if scenario == 'small-mtu' else 1500,
            'netem': ['loss', '20%'] if scenario == 'loss' else ['delay', '200ms'] if scenario == 'latency' else [],
            'dns': 'timeout' if scenario == 'dns-timeout' else 'hijack' if scenario == 'dns-hijack' else 'normal',
            'advertise_prefix': scenario != 'router-only', 'portal': scenario == 'portal'}


def ssh(host, source, request, sudo=False, timeout=90):
    command = ('sudo -n ' if sudo else '') + 'python3 -c ' + shlex.quote(source)
    result = subprocess.run(['ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', host, command],
                            input=json.dumps(request), text=True, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, timeout=timeout)
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or result.stdout.strip() or 'remote command failed')
    return json.loads(result.stdout)


# Executed only on the explicitly selected dedicated Linux router. JSON is data, never shell.
AGENT = r'''
import ipaddress,json,os,pathlib,re,shutil,signal,stat,subprocess,sys,time
r=json.load(sys.stdin); c=r['config']; action=r['action']
marker=pathlib.Path('/etc/sluice-network-lab.json'); state=pathlib.Path('/run/sluice-network-lab')
def run(*args,ok=True):
 p=subprocess.run(args,text=True,capture_output=True,timeout=15)
 if ok and p.returncode: raise RuntimeError(' '.join(args)+': '+p.stderr.strip())
 return p.stdout
if sys.platform!='linux' or os.geteuid()!=0: raise RuntimeError('dedicated Linux router and root required')
session=r.get('session','')
if not re.fullmatch(r'[0-9a-f-]{36}',session): raise RuntimeError('an explicit laboratory session is required')
s=marker.lstat()
if not stat.S_ISREG(s.st_mode) or s.st_uid!=0 or s.st_mode & 0o022: raise RuntimeError('unsafe laboratory marker')
if json.loads(marker.read_text())!={'role':'router','interface':c['interface'],'wan':c['wan']}:
 raise RuntimeError('router marker does not match the requested isolated interfaces')
for tool in ('ip','tc','nft','dnsmasq','radvd'):
 if not shutil.which(tool): raise RuntimeError('missing router dependency: '+tool)
iface=c['interface']; wan=c['wan']; gw=ipaddress.ip_interface(c['gateway']); prefix=ipaddress.ip_network(c['prefix'])
# All strings have been validated by the controller; validate again at the trust boundary.
import re
for i in (iface,wan):
 if not re.fullmatch(r'[A-Za-z][A-Za-z0-9_.-]{0,14}',i): raise RuntimeError('invalid interface')
if iface==wan or iface=='lo' or gw.version!=4 or not gw.ip.is_private or gw.ip.is_loopback or gw.ip.is_link_local or gw.ip.is_unspecified or gw.ip.is_multicast or gw.ip in ipaddress.ip_network('0.0.0.0/8') or gw.network.prefixlen<24 or gw.ip in (gw.network.network_address,gw.network.broadcast_address) or prefix.version!=6 or not prefix.subnet_of(ipaddress.ip_network('fc00::/7')) or prefix.prefixlen!=64:
 raise RuntimeError('not an isolated laboratory network')
upstream=ipaddress.ip_address(c['dns_upstream'])
if upstream.is_loopback or upstream.is_unspecified or upstream in gw.network: raise RuntimeError('unsafe DNS upstream')
# No root default-route, uplink qdisc, sysctl or global firewall changes are made.
if state.exists():
 s=state.lstat()
 if not stat.S_ISDIR(s.st_mode) or s.st_uid!=0 or s.st_mode & 0o077: raise RuntimeError('unsafe state directory')
else:
 if action in ('restore','verify'): raise RuntimeError('laboratory was not prepared')
 state.mkdir(mode=0o700)
import fcntl
lock=os.open(str(state/'lock'),os.O_CREAT|os.O_RDWR|os.O_NOFOLLOW,0o600)
fcntl.flock(lock,fcntl.LOCK_EX)
saved=state/'original.json'
if action=='prepare':
 if pathlib.Path('/proc/sys/net/ipv4/ip_forward').read_text().strip()!='1' or pathlib.Path('/proc/sys/net/ipv6/conf/all/forwarding').read_text().strip()!='1': raise RuntimeError('dedicated router must have IPv4 and IPv6 forwarding enabled before testing')
 if saved.exists(): raise RuntimeError('laboratory already prepared; restore first')
 links=json.loads(run('ip','-j','address','show','dev',iface))
 if not links or not any(a.get('local')==str(gw.ip) and a.get('prefixlen')==gw.network.prefixlen for a in links[0]['addr_info']):
  raise RuntimeError('LAN gateway must already be configured on the isolated NIC')
 q=json.loads(run('tc','-j','qdisc','show','dev',iface))
 if any(x.get('kind') not in ('noqueue','pfifo_fast','fq_codel','mq') for x in q): raise RuntimeError('custom qdisc already installed')
 if any(x.get('handle') not in ('0:',None) for x in q): raise RuntimeError('only a pristine kernel-default qdisc may be replaced')
 if any(x.get('kind')=='mq' for x in q): raise RuntimeError('multiqueue NIC requires an independent lab adapter')
 default_qdisc=pathlib.Path('/proc/sys/net/core/default_qdisc').read_text().strip()
 if any(x.get('kind')!='noqueue' and x.get('kind')!=default_qdisc for x in q): raise RuntimeError('qdisc is not the current kernel default')
 # A dedicated unnumbered/unused ULA belongs to the laboratory configuration.
 v6=str(prefix.network_address+1)
 peer=ipaddress.ip_address(c.get('probe_ip','198.51.100.10'))
 if peer not in ipaddress.ip_network('198.51.100.0/24') or peer in gw.network or str(peer)=='198.51.100.77': raise RuntimeError('invalid fixture peer')
 existing={a.get('local') for a in links[0]['addr_info']}
 if str(peer) in existing: raise RuntimeError('fixture address already exists')
 if v6 in existing: raise RuntimeError('laboratory ULA already exists; use a fresh isolated NIC')
 if run('nft','list','table','inet','sluice_lab',ok=False): raise RuntimeError('laboratory firewall table already exists')
 original={'mtu':links[0]['mtu'],'up':'UP' in links[0]['flags'],'v6':v6,'peer':str(peer),'session':session,
           'qdisc_kinds':sorted(x['kind'] for x in q)}
 pending=state/'original.pending'
 pending.write_text(json.dumps(original));pending.chmod(0o600);os.replace(pending,saved)
 # Save ownership before the first mutation so restore works after any partial failure.
 run('nft','add','table','inet','sluice_lab')
 run('ip','-6','addr','add',v6+'/64','dev',iface)
 run('ip','addr','add',str(peer)+'/32','dev',iface)
 print(json.dumps({'prepared':True})); sys.exit()
if not saved.exists(): raise RuntimeError('prepare must complete first')
original=json.loads(saved.read_text())
if original.get('session')!=session: raise RuntimeError('another laboratory session owns the state')
def stop(name):
 p=state/(name+'.pid')
 if p.exists():
  pid=int(p.read_text())
  try:
   cmd=pathlib.Path('/proc/'+str(pid)+'/cmdline').read_bytes()
   if str(state).encode() not in cmd: raise RuntimeError('process identity changed; refusing to signal')
   os.kill(pid,signal.SIGTERM)
   for _ in range(30):
    if not pathlib.Path('/proc/'+str(pid)).exists(): break
    time.sleep(.1)
   else: raise RuntimeError('laboratory process did not stop')
  except FileNotFoundError: pass
  p.unlink()
def spawn(name,args):
 log=open(state/(name+'.log'),'a')
 child=subprocess.Popen(args,stdout=log,stderr=log,start_new_session=True)
 (state/(name+'.pid')).write_text(str(child.pid)); time.sleep(.2)
 if child.poll() is not None: raise RuntimeError(name+' exited; inspect its laboratory log')
def snapshot():
 return {'links':json.loads(run('ip','-j','address','show','dev',iface)),
         'qdisc':json.loads(run('tc','-j','qdisc','show','dev',iface)),
         'qdisc_text':run('tc','-s','qdisc','show','dev',iface),
         'firewall':run('nft','list','table','inet','sluice_lab'),
         'desired':json.loads((state/'desired.json').read_text()) if (state/'desired.json').exists() else None}
if action=='verify': print(json.dumps(snapshot())); sys.exit()
if action not in ('scenario','restore'): raise RuntimeError('invalid action')
if action=='restore':
 errors=[]
 for name in ('dns','ra','portal','peer'):
  try: stop(name)
  except Exception as error: errors.append(str(error))
 # Attempt every owned restoration even if an earlier operation failed. A missing
 # resource is acceptable, but a failed/unknown verification never clears the ledger.
 for args in [('tc','qdisc','del','dev',iface,'root'),
              ('nft','delete','table','inet','sluice_lab'),
              ('ip','-6','addr','del',original['v6']+'/64','dev',iface),
              ('ip','addr','del',original['peer']+'/32','dev',iface)]:
  try: run(*args,ok=False)
  except Exception as error: errors.append(str(error))
 for args in [('ip','link','set','dev',iface,'mtu',str(original['mtu'])),
              ('ip','link','set','dev',iface,'up' if original['up'] else 'down')]:
  try: run(*args)
  except Exception as error: errors.append(str(error))
 try:
  links=json.loads(run('ip','-j','address','show','dev',iface))
  addresses={a.get('local') for a in links[0]['addr_info']}
  if original['v6'] in addresses or original['peer'] in addresses: errors.append('laboratory addresses remain')
  if links[0]['mtu']!=original['mtu'] or ('UP' in links[0]['flags'])!=original['up']: errors.append('link state was not restored')
  q=json.loads(run('tc','-j','qdisc','show','dev',iface))
  if sorted(x['kind'] for x in q)!=original['qdisc_kinds']: errors.append('kernel-default qdisc was not restored')
  tables=json.loads(run('nft','-j','list','tables')).get('nftables',[])
  if any(x.get('table',{}).get('name')=='sluice_lab' and x['table'].get('family')=='inet' for x in tables): errors.append('laboratory firewall table remains')
 except Exception as error: errors.append('restoration could not be confirmed: '+str(error))
 if errors: raise RuntimeError('; '.join(errors)+'; ownership ledger retained')
 saved.unlink(); print(json.dumps({'restored':True})); sys.exit()
for name in ('dns','ra','portal'): stop(name)
p=r['plan']
# Desired parameters are re-derived from a closed scenario table at the controller and
# independently bounded here; no arbitrary nft/tc arguments come from an input JSON.
if p['mtu'] not in (1280,1500) or p['netem'] not in ([],['loss','20%'],['delay','200ms']) or p['dns'] not in ('normal','timeout','hijack'):
 raise RuntimeError('invalid scenario parameters')
run('ip','link','set','dev',iface,'mtu',str(p['mtu']))
run('ip','link','set','dev',iface,'up' if p['up'] else 'down')
run('tc','qdisc','del','dev',iface,'root',ok=False)
if p['netem']: run('tc','qdisc','add','dev',iface,'root','netem',*p['netem'])
run('nft','flush','table','inet','sluice_lab')
# Masquerading is limited to this laboratory's IPv4 subnet and selected uplink.
run('nft','add','chain','inet','sluice_lab','nat','{ type nat hook postrouting priority srcnat; policy accept; }')
run('nft','add','rule','inet','sluice_lab','nat','ip','saddr',str(gw.network),'oifname',wan,'masquerade')
run('nft','add','chain','inet','sluice_lab','input','{ type filter hook input priority -5; policy accept; }')
if p['dns']=='timeout':
 for proto in ('udp','tcp'): run('nft','add','rule','inet','sluice_lab','input','iifname',iface,proto,'dport','53','drop')
if not p['up']:
 (state/'desired.json').write_text(json.dumps(p)); print(json.dumps(snapshot())); sys.exit()
if not (state/'peer.pid').exists():
 peer_script=state/'peer.py'
 peer_script.write_text('from http.server import BaseHTTPRequestHandler,HTTPServer\nclass H(BaseHTTPRequestHandler):\n def do_GET(self):\n  data=b"Sluice network fixture\\n"*2048;self.send_response(200);self.send_header("Content-Length",str(len(data)));self.end_headers();self.wfile.write(data)\nHTTPServer(("'+original['peer']+'",80),H).serve_forever()\n')
 spawn('peer',[sys.executable,str(peer_script)])
dns=state/'dns.conf'
dns.write_text('interface='+iface+'\nbind-interfaces\nlisten-address='+str(gw.ip)+'\nno-resolv\nno-hosts\n'+
 ('address=/#/198.51.100.77\n' if p['dns']=='hijack' else 'host-record=sluice-probe.invalid,'+original['peer']+'\nserver='+str(upstream)+'\n'))
spawn('dns',['dnsmasq','--keep-in-foreground','--conf-file='+str(dns)])
ra=state/'ra.conf'
ra.write_text('interface '+iface+' { AdvSendAdvert on; MaxRtrAdvInterval 4; MinRtrAdvInterval 3; AdvDefaultLifetime 20; '+
 ('prefix '+str(prefix)+' { AdvOnLink on; AdvAutonomous on; AdvValidLifetime 30; AdvPreferredLifetime 10; };' if p['advertise_prefix'] else '')+' };\n')
spawn('ra',['radvd','-n','-C',str(ra),'-p',str(state/'ra-daemon.pid')])
if p['portal']:
 script=state/'portal.py'
 script.write_text('from http.server import BaseHTTPRequestHandler,HTTPServer\nclass H(BaseHTTPRequestHandler):\n def do_GET(self):\n  self.send_response(302);self.send_header("Location","http://'+str(gw.ip)+':18080/login");self.end_headers()\nHTTPServer(("'+str(gw.ip)+'",18080),H).serve_forever()\n')
 spawn('portal',[sys.executable,str(script)])
 run('nft','add','chain','inet','sluice_lab','portal','{ type nat hook prerouting priority dstnat; policy accept; }')
 run('nft','add','rule','inet','sluice_lab','portal','iifname',iface,'tcp','dport','80','redirect','to',':18080')
(state/'desired.json').write_text(json.dumps(p))
print(json.dumps(snapshot()))
'''


def matrix(c, core):
    for key in ('client_interface','client_service','client_core','client_uid','probe_ip'):
        if key not in c:raise ValueError('matrix requires '+key)
    client_source=Path(__file__).with_name('client.py').read_text()
    digest=hashlib.sha256(core.read_bytes()).hexdigest()
    def request(scenario,variant,nonce,**extra):
        return dict(config=c,scenario=scenario,variant=variant,nonce=nonce,core_sha256=digest,**extra)
    nonce=str(uuid.uuid4())
    ssh(c['client'],client_source,request('baseline','minimal',nonce,preflight=True),sudo=True)
    rows=[]
    prepared=False
    session=str(uuid.uuid4())
    try:
        # Mark cleanup necessary before prepare: a partial prepare must also be restored.
        prepared=True
        ssh(c['router'],AGENT,dict(config=c,action='prepare',session=session),sudo=True)
        for variant in ('minimal','full'):
            for scenario in SCENARIOS:
                nonce=str(uuid.uuid4())
                baseline=ssh(c['router'],AGENT,dict(config=c,action='scenario',plan=plan(c,'baseline'),session=session),sudo=True)
                verify_router(baseline,plan(c,'baseline'))
                with ThreadPoolExecutor(max_workers=1) as executor:
                    future=executor.submit(ssh,c['client'],client_source,request(scenario,variant,nonce),True,240)
                    try:
                        def wait_phase(phase):
                            for _ in range(120):
                                if future.done():
                                    future.result();raise RuntimeError('client exited before checkpoint')
                                checkpoint=ssh(c['client'],client_source,request(scenario,variant,nonce,action='checkpoint'),True)
                                seen=checkpoint.get('checkpoint')
                                if seen and seen.get('scenario')!=scenario:raise RuntimeError('client checkpoint describes a different scenario')
                                if seen and seen.get('phase')==phase:return
                                if seen and seen.get('phase') not in ('starting','core_ready','fault_observed'):raise RuntimeError('invalid client checkpoint phase')
                                time.sleep(.5)
                            raise RuntimeError('client did not reach checkpoint '+phase)
                        wait_phase('core_ready')
                        evidence=ssh(c['router'],AGENT,dict(config=c,action='scenario',plan=plan(c,scenario),session=session),sudo=True)
                        verify_router(evidence,plan(c,scenario))
                        ssh(c['client'],client_source,request(scenario,variant,nonce,action='observe'),sudo=True)
                        wait_phase('fault_observed')
                        baseline=ssh(c['router'],AGENT,dict(config=c,action='scenario',plan=plan(c,'baseline'),session=session),sudo=True)
                        verify_router(baseline,plan(c,'baseline'))
                        ssh(c['client'],client_source,request(scenario,variant,nonce,action='resume'),sudo=True)
                        row=future.result()
                        if not row.get('passed') or not row.get('recovered'):raise RuntimeError('client did not verify fault and recovery')
                        rows.append(dict(router=evidence,client=row))
                    except BaseException:
                        # Restore the data path promptly, then release the waiting client
                        # before the executor waits for its remote finally block.
                        try:ssh(c['router'],AGENT,dict(config=c,action='scenario',plan=plan(c,'baseline'),session=session),sudo=True)
                        except Exception as error:print('Baseline recovery also failed: '+str(error),file=sys.stderr)
                        if not future.done():
                            try:ssh(c['client'],client_source,request(scenario,variant,nonce,action='abort'),sudo=True)
                            except Exception as error:print('Client cancellation also failed: '+str(error),file=sys.stderr)
                        raise

        if len(rows)!=2*len(SCENARIOS):raise RuntimeError('laboratory matrix was not completed')
        return {'passed':True,'cases':rows}
    finally:
        if prepared:
            active_error=sys.exc_info()[0] is not None
            cleanup_errors=[]
            try:ssh(c['client'],client_source,request(scenario if 'scenario' in locals() else 'baseline',variant if 'variant' in locals() else 'minimal',nonce,action='cleanup'),sudo=True)
            except Exception as error:cleanup_errors.append('Client cleanup failed: '+str(error))
            # Always attempt router cleanup, even if the client cannot be reached.
            try:ssh(c['router'],AGENT,dict(config=c,action='restore',session=session),sudo=True)
            except Exception as error:cleanup_errors.append('Laboratory cleanup failed: '+str(error))
            if cleanup_errors:
                if not active_error:raise RuntimeError('; '.join(cleanup_errors))
                print('; '.join(cleanup_errors),file=sys.stderr)


def verify_router(evidence, desired):
    if evidence.get('desired')!=desired:raise RuntimeError('router did not apply the requested scenario')
    links=evidence.get('links',[])
    if not links or links[0].get('mtu')!=desired['mtu'] or ('UP' in links[0].get('flags',[]))!=desired['up']:
        raise RuntimeError('router link state differs from the requested scenario')
    qdisc=evidence.get('qdisc',[])
    netem=next((q for q in qdisc if q.get('kind')=='netem'),None)
    if desired['netem'] and not netem:raise RuntimeError('netem was not installed')
    text=evidence.get('qdisc_text','')
    if desired['netem']==['loss','20%'] and not re.search(r'loss 20(?:\.0+)?%',text):raise RuntimeError('actual loss differs from the scenario')
    if desired['netem']==['delay','200ms'] and not re.search(r'delay 200(?:\.0+)?ms',text):raise RuntimeError('actual delay differs from the scenario')
    if not desired['netem'] and netem:raise RuntimeError('previous network fault is still installed')
    if not evidence.get('firewall'):raise RuntimeError('router firewall evidence missing')


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('config', type=Path)
    ap.add_argument('action', choices=('plan', 'prepare', 'scenario', 'verify', 'restore', 'matrix'))
    ap.add_argument('--scenario', choices=SCENARIOS, default='baseline')
    ap.add_argument('--apply', action='store_true', help='explicitly modify the marked isolated router')
    ap.add_argument('--output', type=Path)
    ap.add_argument('--session',help='session returned by prepare; required for subsequent manual actions')
    ap.add_argument('--core',type=Path,default=Path('target/release/sluice'),help='local tested core whose SHA256 must match the dedicated client')
    args = ap.parse_args()
    c = config(json.loads(args.config.read_text()))
    desired = plan(c, args.scenario)
    if args.action == 'plan' or not args.apply:
        result = {'execute': False, 'config': c, 'plan': desired,
                  'requires': ['separate marked Linux router and macOS guest',
                               'LAN gateway configured; IPv4 forwarding already enabled',
                               'ip, tc, nft, dnsmasq, radvd; root SSH without prompts',
                               'macOS data path exclusively through this router; out-of-band management'],
                  'client': c['client']}
    elif args.action=='matrix':
        result=matrix(c,args.core)
    else:
        session=args.session or (str(uuid.uuid4()) if args.action=='prepare' else None)
        if not session:raise ValueError('--session from prepare is required')
        result = ssh(c['router'], AGENT, {'config': c, 'plan': desired, 'action': args.action,'session':session}, sudo=True)
        result['session']=session
        # This is evidence of the router's actual state, not proof of macOS/Sluice behavior.
        result['client_validation'] = 'required; run the minimal and full profile matrix separately'
    text = json.dumps(result, ensure_ascii=False, indent=2)
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(text + '\n')
    print(text)


if __name__ == '__main__':
    main()
