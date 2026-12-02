"""Root agent used only on a marked, otherwise unused macOS test guest."""
import hashlib
import http.client
import ipaddress
import json
import os
from pathlib import Path
import pwd
import re
import secrets
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import time


def run(*args):
    p=subprocess.run(args,text=True,capture_output=True,timeout=20)
    if p.returncode:raise RuntimeError(' '.join(args)+': '+p.stderr)
    return p.stdout


def parse_dns(query,wire):
    if len(wire)<12 or wire[:2]!=query[:2] or not wire[2]&128 or wire[2]&0x7a or wire[3]&15:
        raise RuntimeError('invalid DNS response header')
    qd,an=struct.unpack('!HH',wire[4:8])
    question=query[12:]
    if qd!=1 or an>64 or wire[12:12+len(question)]!=question:
        raise RuntimeError('DNS question does not match the probe')
    def name(offset):
        labels=[];end=None;seen=set()
        for _ in range(128):
            if offset in seen or offset>=len(wire):raise RuntimeError('invalid DNS name')
            seen.add(offset);count=wire[offset];offset+=1
            if count==0:return '.'.join(labels).lower(),end if end is not None else offset
            if count&192==192:
                if offset>=len(wire):raise RuntimeError('truncated DNS pointer')
                if end is None:end=offset+1
                offset=((count&63)<<8)|wire[offset];continue
            if count>63 or offset+count>len(wire):raise RuntimeError('invalid DNS label')
            try:labels.append(wire[offset:offset+count].decode('ascii'))
            except UnicodeDecodeError:raise RuntimeError('non-ASCII DNS label')
            offset+=count
        raise RuntimeError('oversized DNS name')
    pos=12+len(question);values=[]
    for _ in range(an):
        owner,pos=name(pos)
        if pos+10>len(wire):raise RuntimeError('truncated DNS record')
        kind,cls,ttl,size=struct.unpack('!HHIH',wire[pos:pos+10]);pos+=10
        if pos+size>len(wire):raise RuntimeError('truncated DNS answer')
        if kind==1 and cls==1 and size==4:
            if owner!='sluice-probe.invalid':raise RuntimeError('unrelated DNS answer')
            values.append(socket.inet_ntoa(wire[pos:pos+4]))
        pos+=size
    return values


def dns(address):
    name=b'\x0csluice-probe\x07invalid\x00'
    query=struct.pack('!HHHHHH',secrets.randbits(16),256,1,0,0,0)+name+struct.pack('!HH',1,1)
    with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as s:
        s.settimeout(2);s.connect((address,53));s.send(query)
        return parse_dns(query,s.recv(4096))


def http_probe(timeout):
    conn=http.client.HTTPConnection('127.0.0.1',6178,timeout=timeout)
    try:
        conn.request('GET','http://sluice-probe.invalid/payload',headers={'Host':'sluice-probe.invalid'})
        response=conn.getresponse()
        return response.status,response.read(65536)
    finally:conn.close()


def profile_fixture(gateway,variant):
    files={}
    profile='[General]\nenhanced-mode = true\nhttp-listen = 127.0.0.1:6178\napi-listen = 127.0.0.1:6179\nfake-ip-range = 100.100.0.0/16\ndns-server = '+gateway+'\n[Rule]\nFINAL,DIRECT\n'
    if variant=='full':
        files['event.js']='$done();'
        files['fixture.sgmodule']='[Rule]\nDOMAIN,unused-module.invalid,REJECT\n'
        profile+='[Proxy]\nUnavailable=http,127.0.0.1,9\n[Egress Guard]\nech=true\nfixture=domains=unused-guard.invalid,mode=route,policy=Unavailable,expect-ip=198.51.100.9,udp=quic\n[Script]\nfixture=type=event,event-name=network-changed,script-path=event.js\n[Module]\nfixture=fixture.sgmodule\n'
    return profile,files


def write_checkpoint(path,payload,initial=False):
    pending=path.with_name(path.name+'.'+payload['nonce']+'.pending')
    fd=os.open(pending,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600)
    try:
        with os.fdopen(fd,'w') as stream:
            json.dump(payload,stream);stream.flush();os.fsync(stream.fileno())
        if initial:os.link(pending,path)
        else:os.replace(pending,path)
    finally:
        try:pending.unlink()
        except FileNotFoundError:pass


def main():
    request=json.load(sys.stdin);c=request['config'];scenario=request['scenario'];variant=request['variant']
    if scenario not in ('baseline','offline','dns-timeout','dns-hijack','loss','latency','small-mtu','router-only','portal'):raise RuntimeError('invalid scenario')
    marker=Path('/etc/sluice-network-lab.json');s=marker.lstat()
    if sys.platform!='darwin' or os.geteuid()!=0:raise RuntimeError('dedicated macOS guest and root required')
    if not stat.S_ISREG(s.st_mode) or s.st_uid or s.st_mode&0o022:raise RuntimeError('unsafe client marker')
    identity=json.loads(marker.read_text())
    for key in ('interface','service','core','uid'):
        if identity.get(key)!=c.get('client_'+key):raise RuntimeError('client marker mismatch: '+key)
    if identity.get('role')!='client':raise RuntimeError('client marker role mismatch')
    interface=c['client_interface'];service=c['client_service'];core=Path(c['client_core']);uid=c['client_uid']
    if not re.fullmatch('en[0-9]+',interface) or not core.is_absolute() or not isinstance(uid,int) or uid<501:
        raise RuntimeError('invalid client identity')
    for parent in core.resolve(strict=True).parents:
        meta=parent.stat()
        if meta.st_uid!=0 or meta.st_mode&0o022:raise RuntimeError('core ancestors must be root-owned and nonwritable')
    mode=core.lstat()
    if not stat.S_ISREG(mode.st_mode) or mode.st_uid!=0 or mode.st_mode&0o022:raise RuntimeError('core must be a root-owned nonwritable regular file')
    nonce=request['nonce']
    if not re.fullmatch(r'[0-9a-f-]{36}',nonce):raise RuntimeError('invalid run nonce')
    checkpoint=Path('/var/run/sluice-network-lab-checkpoint.json')
    cancel=Path('/var/run/sluice-network-lab-cancel-'+nonce)
    action=request.get('action','run')
    if action=='abort':
        try:
            fd=os.open(cancel,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600);os.close(fd)
        except FileExistsError:
            meta=cancel.lstat()
            if not stat.S_ISREG(meta.st_mode) or meta.st_uid!=0:raise RuntimeError('unsafe cancellation marker')
        print(json.dumps({'cancelled':True}));return
    if action in ('checkpoint','observe','resume','cleanup'):

        data=None
        if checkpoint.exists():
            meta=checkpoint.lstat()
            if not stat.S_ISREG(meta.st_mode) or meta.st_uid!=0 or meta.st_mode&0o077:raise RuntimeError('unsafe checkpoint')
            data=json.loads(checkpoint.read_text())
            if data.get('nonce')!=nonce:data=None
        if action=='cleanup':
            if subprocess.run(['/usr/bin/pgrep','-x','sluice'],capture_output=True).returncode==0:
                raise RuntimeError('core still running; cancellation ledger retained')
            if data:
                run('/usr/sbin/networksetup','-setv6automatic',service)
                checkpoint.unlink()
            if cancel.exists():
                meta=cancel.lstat()
                if not stat.S_ISREG(meta.st_mode) or meta.st_uid!=0:raise RuntimeError('unsafe cancellation marker')
                cancel.unlink()
            print(json.dumps({'cleaned':True}));return
        if action in ('observe','resume'):
            if not data:raise RuntimeError('no matching checkpoint')
            directory=Path(data['work'])
            if directory.parent!=Path('/private/tmp') or not directory.name.startswith('sluice-lab-'):raise RuntimeError('invalid checkpoint directory')
            fd=os.open(directory,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
            try:
                if os.fstat(fd).st_uid!=uid:raise RuntimeError('workspace owner mismatch')
                signal_fd=os.open('observe' if action=='observe' else 'resume',os.O_CREAT|os.O_EXCL|os.O_WRONLY|os.O_NOFOLLOW,0o600,dir_fd=fd);os.close(signal_fd)
            finally:os.close(fd)
        print(json.dumps({'checkpoint':data}));return
    if hashlib.sha256(core.read_bytes()).hexdigest()!=request['core_sha256']:raise RuntimeError('client core differs from tested controller core')
    if cancel.exists():
        cancel.unlink();raise RuntimeError('controller cancelled this run')
    if checkpoint.exists():raise RuntimeError('a prior laboratory checkpoint requires cleanup')
    if subprocess.run(['/usr/bin/pgrep','-x','sluice'],capture_output=True).returncode==0:
        raise RuntimeError('existing core must not be stopped or adopted')
    mapping=run('/usr/sbin/networksetup','-listnetworkserviceorder')
    if not re.search(re.escape(service)+r'\n[^\n]*Device: '+re.escape(interface)+r'\)',mapping):
        raise RuntimeError('service does not own the marked data interface')
    if 'IPv6: Automatic' not in run('/usr/sbin/networksetup','-getinfo',service):
        raise RuntimeError('data service must start with automatic IPv6; static settings are never replaced')
    target=c['probe_ip'];gateway=str(ipaddress.ip_interface(c['gateway']).ip)
    route=run('/sbin/route','-n','get',target)
    if not re.search(r'interface: '+re.escape(interface)+r'\b',route) or not re.search(r'gateway: '+re.escape(gateway)+r'\b',route):
        raise RuntimeError('fixture traffic does not exclusively use the isolated router')
    if request.get('preflight'):
        print(json.dumps({'client_ready':True}));return
    if variant not in ('minimal','full'):raise RuntimeError('invalid profile variant')
    user=pwd.getpwuid(uid)
    work=Path(tempfile.mkdtemp(prefix='sluice-lab-',dir='/private/tmp'))
    os.chown(work,uid,user.pw_gid)
    proc=None
    write_checkpoint(checkpoint,{'nonce':nonce,'work':str(work),'phase':'starting','scenario':scenario},initial=True)
    def write(name,text):
        path=work/name;path.write_text(text);os.chown(path,uid,user.pw_gid);return path
    try:
        if cancel.exists():raise RuntimeError('controller cancelled this run')
        profile,files=profile_fixture(gateway,variant)
        for name,text in files.items():write(name,text)
        path=write('profile.conf',profile)
        run(str(core),'check','--structure',str(path))
        log=open(work/'core.log','wb')
        proc=subprocess.Popen([str(core),'run','--as-owner',str(path)],stdout=log,stderr=log,start_new_session=True)
        token_path=Path(user.pw_dir)/'Library/Application Support/Sluice/api-token-6179'
        status={}
        for _ in range(80):
            if cancel.exists():raise RuntimeError('controller cancelled this run')
            if proc.poll() is not None:raise RuntimeError('core exited: '+(work/'core.log').read_text(errors='replace')[-4000:])
            try:
                token=token_path.read_text().strip()
                conn=http.client.HTTPConnection('127.0.0.1',6179,timeout=.5)
                conn.request('GET','/v1/status',headers={'Authorization':'Bearer '+token})
                status=json.loads(conn.getresponse().read());conn.close()
                if status.get('ready') and status.get('pid')==proc.pid and status.get('config')==str(path):break
            except (OSError,ValueError):pass
            time.sleep(.5)
        else:raise RuntimeError('core did not become ready')
        payload={'nonce':nonce,'work':str(work),'phase':'core_ready','scenario':scenario}
        write_checkpoint(checkpoint,payload)
        for _ in range(120):
            if cancel.exists():raise RuntimeError('controller cancelled this run')
            if (work/'observe').exists():break
            time.sleep(.5)
        else:raise RuntimeError('controller did not apply the requested fault')
        run('/usr/sbin/networksetup','-setv6off',service)
        run('/usr/sbin/networksetup','-setv6automatic',service)
        ipv6='';routes6=''
        for _ in range(20):
            if cancel.exists():raise RuntimeError('controller cancelled this run')
            ipv6=run('/sbin/ifconfig',interface);routes6=run('/usr/sbin/netstat','-rn','-f','inet6')
            addresses=[ipaddress.ip_address(x.split('%')[0]) for x in re.findall(r'inet6 ([0-9a-f:%]+)',ipv6)]
            global6=[a for a in addresses if not a.is_link_local and not a.is_loopback]
            router6=any(line.startswith('default') and line.split()[-1]==interface for line in routes6.splitlines())
            if scenario=='router-only' and router6 and not global6:break
            if scenario=='offline':break
            if scenario!='router-only' and router6 and global6:break
            time.sleep(1)
        else:raise RuntimeError('the requested IPv6 topology was not observed on the client')
        # IPv6 reconciliation has its own maintenance cadence after RA changes.
        if scenario=='router-only':
            for _ in range(20):
                conn=http.client.HTTPConnection('127.0.0.1',6179,timeout=2)
                try:
                    conn.request('GET','/v1/status',headers={'Authorization':'Bearer '+token})
                    status=json.loads(conn.getresponse().read())
                finally:conn.close()
                if status.get('capabilities',{}).get('ipv6',{}).get('state')=='held':break
                time.sleep(.5)
        if scenario=='router-only' and status.get('capabilities',{}).get('ipv6',{}).get('state')!='held':
            raise RuntimeError('router without a prefix was not held by enhanced mode')
        try:answers=dns(gateway)
        except (TimeoutError,socket.timeout):answers='timeout'
        except OSError as error:
            if scenario!='offline':raise
            answers='unreachable:'+str(error.errno)
        if scenario=='dns-timeout' and answers!='timeout':raise RuntimeError('DNS timeout was not created')
        if scenario=='dns-hijack' and answers!=['198.51.100.77']:raise RuntimeError('DNS hijack was not observed')
        if scenario not in ('dns-timeout','dns-hijack','offline') and target not in answers:raise RuntimeError('fixture DNS was not observed')
        began=time.monotonic();http_status=None;body_size=0;http_error=None
        for _ in range(3):
            if cancel.exists():raise RuntimeError('controller cancelled this run')
            try:
                http_status,body=http_probe(8);body_size=len(body)
                if http_status==200 and body_size>=16384:break
                if scenario in ('portal','offline','dns-timeout','dns-hijack'):break
            except (OSError,http.client.HTTPException) as error:http_error=str(error)
        expected=scenario not in ('offline','dns-timeout','dns-hijack','portal')
        if expected and (http_status!=200 or body_size<16384):raise RuntimeError('fixture HTTP body did not pass through the real core')
        if not expected and http_status==200:raise RuntimeError('fault scenario unexpectedly returned success')
        if scenario=='portal' and http_status not in (301,302,303,307,308):raise RuntimeError('captive redirect was not observed')
        elapsed=time.monotonic()-began
        if scenario=='latency' and elapsed<.15:raise RuntimeError('configured latency was not observed')
        if cancel.exists():raise RuntimeError('controller cancelled this run')
        # Let the controller restore baseline only after this client observed the fault.
        payload={'nonce':nonce,'work':str(work),'phase':'fault_observed','scenario':scenario}
        write_checkpoint(checkpoint,payload)
        for _ in range(120):
            if cancel.exists():raise RuntimeError('controller cancelled this run')
            if (work/'resume').exists():break
            time.sleep(.5)
        else:raise RuntimeError('controller did not acknowledge baseline restoration')
        recovered=False
        for _ in range(12):
            try:
                recovered_status,body=http_probe(3)
                if recovered_status==200 and len(body)>=16384:recovered=True;break
            except (OSError,http.client.HTTPException):pass
            time.sleep(1)
        if not recovered:raise RuntimeError('the running core did not recover after baseline returned')
        if proc.poll() is not None:raise RuntimeError('core stopped during recovery')
        recovered_ipv6=None
        if scenario=='router-only':
            for _ in range(35):
                if cancel.exists():raise RuntimeError('controller cancelled this run')
                conn=http.client.HTTPConnection('127.0.0.1',6179,timeout=2)
                try:
                    conn.request('GET','/v1/status',headers={'Authorization':'Bearer '+token})
                    fresh=json.loads(conn.getresponse().read())
                finally:conn.close()
                if fresh.get('pid')!=proc.pid:raise RuntimeError('core identity changed during recovery')
                recovered_ipv6=fresh.get('capabilities',{}).get('ipv6',{}).get('state')
                if recovered_ipv6=='captured':break
                time.sleep(1)
            else:raise RuntimeError('IPv6 did not return to captured after the prefix returned')
        print(json.dumps({'passed':True,'scenario':scenario,'variant':variant,'dns':answers,
                         'http_status':http_status,'body_size':body_size,'http_error':http_error,
                         'elapsed':elapsed,'recovered':recovered,'recovered_ipv6':recovered_ipv6,'status':status,'ifconfig':ipv6,'ipv6_routes':routes6}))
    finally:
        if proc is not None:
            proc.terminate()
            try:proc.wait(timeout=25)
            except subprocess.TimeoutExpired:
                proc.kill();proc.wait(timeout=5)
        run('/usr/sbin/networksetup','-setv6automatic',service)
        if cancel.exists():cancel.unlink()
        if subprocess.run(['/usr/bin/pgrep','-x','sluice'],capture_output=True).returncode==0:raise RuntimeError('laboratory core is still running after cleanup')
        if checkpoint.exists() and json.loads(checkpoint.read_text()).get('nonce')==nonce:checkpoint.unlink()
        # Preserve logs and fixture configs for diagnostics; no user data is copied or deleted.



if __name__=='__main__':
    # pgrep's no-match status is expected; avoid treating an absent process as an error.
    try:main()
    except Exception as error:print(str(error),file=sys.stderr);sys.exit(1)
