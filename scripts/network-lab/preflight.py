#!/usr/bin/env python3
"""Plan isolated guest provisioning, or run explicit read-only topology checks.

No dependency installation, bridge creation, forwarding change, address change or
route change is performed. The generated marker script must be reviewed and run
explicitly on each dedicated guest before --apply can pass.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shlex
import subprocess
import sys
import importlib.util
_spec=importlib.util.spec_from_file_location('sluice_network_lab',Path(__file__).with_name('lab.py'))
lab=importlib.util.module_from_spec(_spec);_spec.loader.exec_module(lab)


# Standalone root-side reader. Nothing in this agent changes a file or a network.
READER = r'''
import hashlib,ipaddress,json,os,pathlib,re,shutil,socket,stat,subprocess,sys
r=json.load(sys.stdin);c=r['config'];role=r['role'];checks=[]
def check(name,passed,detail):
 checks.append({'name':name,'passed':bool(passed),'detail':detail})
def run(*args):
 p=subprocess.run(args,text=True,capture_output=True,timeout=12)
 if p.returncode:raise RuntimeError(' '.join(args)+': '+p.stderr.strip())
 return p.stdout
def safe_file(path):
 s=pathlib.Path(path).lstat()
 return stat.S_ISREG(s.st_mode) and s.st_uid==0 and not s.st_mode&0o022
try:
 check('root',os.geteuid()==0,'root is required for complete read-only inspection')
 expected={'role':'router','interface':c['interface'],'wan':c['wan']} if role=='router' else dict(role='client',interface=c['client_interface'],service=c['client_service'],core=c['client_core'],uid=c['client_uid'])
 marker=pathlib.Path('/etc/sluice-network-lab.json')
 check('marker',safe_file(marker) and json.loads(marker.read_text())==expected,'root-owned marker must exactly match this plan')
 peer=os.environ.get('SLUICE_LAB_SSH_PEER','')
 ipaddress.ip_address(peer)
 if role=='router':
  check('platform',sys.platform=='linux','dedicated Linux router')
  if sys.platform!='linux':raise RuntimeError('wrong router platform')
  tools=['ip','tc','nft','dnsmasq','radvd','ss']
  check('dependencies',all(shutil.which(t) for t in tools),','.join(tools))
  if not all(shutil.which(t) for t in tools):raise RuntimeError('missing router dependencies')
  iface=c['interface'];wan=c['wan'];gw=ipaddress.ip_interface(c['gateway'])
  links=json.loads(run('ip','-j','address','show','dev',iface))
  uplink=json.loads(run('ip','-j','link','show','dev',wan))
  check('interfaces',bool(links and uplink) and iface!=wan,'management/uplink and laboratory LAN are distinct interfaces')
  check('gateway',any(a.get('local')==str(gw.ip) and a.get('prefixlen')==gw.network.prefixlen for a in links[0]['addr_info']),'isolated LAN address must already exist')
  routes=json.loads(run('ip','-j','route','get',peer))
  check('management-path',bool(routes) and routes[0].get('dev')!=iface,'SSH management path must not use the laboratory LAN')
  defaults=json.loads(run('ip','-j','route','show','default'))
  check('uplink',any(x.get('dev')==wan for x in defaults) and not any(x.get('dev')==iface for x in defaults),'default routes must use the independent uplink')
  for family,path in [('ipv4','/proc/sys/net/ipv4/ip_forward'),('ipv6','/proc/sys/net/ipv6/conf/all/forwarding')]:
   check(family+'-forwarding',pathlib.Path(path).read_text().strip()=='1','must be enabled by isolated guest provisioning')
  q=json.loads(run('tc','-j','qdisc','show','dev',iface))
  default=pathlib.Path('/proc/sys/net/core/default_qdisc').read_text().strip()
  check('pristine-qdisc',all(x.get('handle') in ('0:',None) and x.get('kind') in ('noqueue',default) for x in q),'only kernel-default qdisc may be temporarily replaced')
  tables=json.loads(run('nft','-j','list','tables')).get('nftables',[])
  check('firewall-ownership',not any(x.get('table',{}).get('name')=='sluice_lab' for x in tables),'laboratory firewall table must be unused')
  state=pathlib.Path('/run/sluice-network-lab')
  check('session-ownership',not state.exists() or stat.S_ISDIR(state.lstat().st_mode) and state.lstat().st_uid==0 and not state.lstat().st_mode&0o077 and not (state/'original.json').exists(),'no prepared session may be adopted')
  sockets=run('ss','-H','-lntu')
  ports=[]
  for line in sockets.splitlines():
   parts=line.split()
   if len(parts)>4:
    local=parts[4]
    try:ports.append(int(local.rsplit(':',1)[1]))
    except ValueError:pass
  check('service-conflicts',not set(ports)&{53,80,18080},'ports 53, 80, 18080 are reserved for lab fixtures')
  actual={a.get('local') for a in links[0]['addr_info']}
  v6=str(ipaddress.ip_network(c['prefix']).network_address+1)
  check('fixture-addresses',v6 not in actual and c['probe_ip'] not in actual,'laboratory fixture addresses must not exist before prepare')
 else:
  check('platform',sys.platform=='darwin','dedicated macOS client')
  if sys.platform!='darwin':raise RuntimeError('wrong client platform')
  iface=c['client_interface'];service=c['client_service'];core=pathlib.Path(c['client_core'])
  check('dependencies',all(shutil.which(t) for t in ('networksetup','ifconfig','route','lsof','pgrep')),'macOS network inspection tools')
  mapping=run('/usr/sbin/networksetup','-listnetworkserviceorder')
  check('service-interface',bool(re.search(re.escape(service)+r'\n[^\n]*Device: '+re.escape(iface)+r'\)',mapping)),'marked service must own the data adapter')
  check('automatic-ipv6','IPv6: Automatic' in run('/usr/sbin/networksetup','-getinfo',service),'static IPv6 is never replaced')
  gateway=str(ipaddress.ip_interface(c['gateway']).ip)
  data=run('/sbin/route','-n','get',c['probe_ip'])
  check('data-path',bool(re.search(r'interface: '+re.escape(iface)+r'\b',data) and re.search(r'gateway: '+re.escape(gateway)+r'\b',data)),'fixture route must use only the laboratory router')
  management=run('/sbin/route','-n','get',peer)
  check('management-path',not re.search(r'interface: '+re.escape(iface)+r'\b',management),'SSH management must survive data-path faults')
  check('core-file',safe_file(core),'root-owned nonwritable core')
  check('core-ancestors',all(x.stat().st_uid==0 and not x.stat().st_mode&0o022 for x in core.resolve(strict=True).parents),'root-owned nonwritable ancestors')
  check('core-digest',hashlib.sha256(core.read_bytes()).hexdigest()==r['core_sha256'],'same bytes as locally tested binary')
  check('core-idle',subprocess.run(['/usr/bin/pgrep','-x','sluice'],capture_output=True).returncode==1,'no existing core may be adopted or terminated')
  for port in (6178,6179):
   p=subprocess.run(['/usr/sbin/lsof','-nP','-iTCP:'+str(port),'-sTCP:LISTEN'],capture_output=True,text=True)
   check('port-'+str(port),p.returncode==1,'control and proxy ports must be free')
  check('client-ownership',not pathlib.Path('/var/run/sluice-network-lab-checkpoint.json').exists(),'no client checkpoint may be adopted')
except Exception as error:
 check('inspection-completed',False,str(error))
print(json.dumps({'role':role,'passed':bool(checks) and all(x['passed'] for x in checks),'checks':checks}))
'''


def require_matrix_config(c):
    c=lab.config(c)
    for key in ('probe_ip','client_interface','client_service','client_core','client_uid'):
        if key not in c:raise ValueError('deployment plan requires '+key)
    if not isinstance(c['client_service'],str) or not c['client_service'] or '\n' in c['client_service']:
        raise ValueError('invalid service name')
    return c


def marker_script(c,role):
    expected=dict(role='router',interface=c['interface'],wan=c['wan']) if role=='router' else dict(role='client',interface=c['client_interface'],service=c['client_service'],core=c['client_core'],uid=c['client_uid'])
    platform='linux' if role=='router' else 'darwin'
    return '''#!/usr/bin/env python3
# REVIEW FIRST: run only on the dedicated isolated guest named by this plan.
import json,os,pathlib,sys
if os.geteuid()!=0 or sys.platform!=PLATFORM:raise SystemExit('wrong guest platform or not root')
if os.environ.get('SLUICE_CONFIRM_ISOLATED_GUEST')!='YES':raise SystemExit('explicit isolated guest acknowledgement required')
path=pathlib.Path('/etc/sluice-network-lab.json')
fd=os.open(path,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600)
with os.fdopen(fd,'w') as stream:json.dump(MARKER,stream);stream.write('\\n')
print('Marker created; no dependencies, addresses, routes or forwarding were changed')
'''.replace('PLATFORM',repr(platform)).replace('MARKER',repr(expected))


def deployment_plan(c,core):
    c=require_matrix_config(c)
    return dict(execute=False,config=c,core_sha256=hashlib.sha256(core.read_bytes()).hexdigest() if core.exists() else None,
                prerequisites=['Independent management and laboratory data interfaces on both dedicated guests',
                               'LAN gateway and client data route configured by isolated guest provisioning',
                               'IPv4 and IPv6 forwarding already enabled on the dedicated router',
                               'Root-owned markers created only after reviewing the generated scripts',
                               'Router package plan (Debian/Ubuntu): iproute2 nftables dnsmasq-base radvd python3',
                               'Copy the locally tested core to the marked root-owned macOS path; preserve SHA256'],
                markers={role:marker_script(c,role) for role in ('router','client')})


def inspect(host,request):
    # Obtain the actual SSH peer before sudo filters the SSH_CONNECTION variable.
    command='sudo -n env SLUICE_LAB_SSH_PEER="${SSH_CONNECTION%% *}" python3 -c '+shlex.quote(READER)
    result=subprocess.run(['ssh','-o','BatchMode=yes','-o','ConnectTimeout=10',host,command],
                          input=json.dumps(request),text=True,capture_output=True,timeout=90)
    if result.returncode:raise RuntimeError(result.stderr.strip() or 'SSH inspection failed')
    return json.loads(result.stdout)


def preflight(c,core):
    c=require_matrix_config(c)
    digest=hashlib.sha256(core.read_bytes()).hexdigest()
    rows=[]
    for role in ('router','client'):
        try:rows.append(inspect(c[role],dict(config=c,role=role,core_sha256=digest)))
        except Exception as error:rows.append(dict(role=role,passed=False,checks=[dict(name='ssh-inspection',passed=False,detail=str(error))]))
    return dict(execute=True,read_only=True,passed=all(x.get('passed') for x in rows),guests=rows,
                limit='Preflight is not a fault/recovery matrix result or real NE validation')


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('config',type=Path)
    p.add_argument('--core',type=Path,default=Path('target/release/sluice'))
    p.add_argument('--apply',action='store_true',help='execute read-only SSH checks; no provisioning changes')
    p.add_argument('--output',type=Path)
    args=p.parse_args();c=require_matrix_config(json.loads(args.config.read_text()))
    result=preflight(c,args.core) if args.apply else deployment_plan(c,args.core)
    text=json.dumps(result,ensure_ascii=False,indent=2)
    if args.output:args.output.write_text(text+'\n')
    print(text)
    return 1 if args.apply and not result['passed'] else 0

if __name__=='__main__':sys.exit(main())
