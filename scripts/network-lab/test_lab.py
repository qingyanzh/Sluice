import copy
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import lab

C = dict(router='root@lab-router',client='admin@lab-mac',interface='eth1',wan='eth0',
         gateway='192.0.2.1/24',prefix='fd73:6c75:6963::/64',dns_upstream='203.0.113.53')

class LabTests(unittest.TestCase):
    def test_every_fault_has_a_baseline_reverse(self):
        for scenario in lab.SCENARIOS:
            desired=lab.plan(C,scenario)
            baseline=lab.plan(C,'baseline')
            self.assertEqual(desired['interface'],'eth1')
            self.assertEqual(baseline['netem'],[])
            self.assertEqual(baseline['dns'],'normal')
            self.assertTrue(baseline['up'])
            self.assertTrue(baseline['advertise_prefix'])
            if scenario!='baseline': self.assertNotEqual(desired,baseline)
        self.assertEqual(lab.plan(C,'router-only')['advertise_prefix'],False)
        self.assertEqual(lab.plan(C,'small-mtu')['mtu'],1280)
        self.assertTrue(lab.plan(C,'portal')['portal'])

    def test_unsafe_targets_and_networks_are_rejected(self):
        for key,value in [('router','-oProxyCommand=evil'),('client',C['router']),('interface','eth0'),
                          ('interface','eth1;reboot'),('gateway','0.0.0.0/0'),('gateway','8.8.8.8/24'),('gateway','127.0.0.1/24'),
                          ('gateway','169.254.1.1/24'),('gateway','0.0.0.1/24'),('gateway','192.0.2.0/24'),
                          ('prefix','2001:db8::/64'),('prefix','fd00::/32'),('dns_upstream','192.0.2.2')]:
            c=dict(C);c[key]=value
            with self.assertRaises(ValueError,msg=key+':'+value): lab.config(c)
        with self.assertRaises(ValueError): lab.plan(C,'arbitrary-shell')

    def test_default_cli_is_offline_and_agent_is_valid_python(self):
        compile(lab.AGENT,'router-agent','exec')
        with tempfile.TemporaryDirectory() as folder:
            p=Path(folder)/'config.json';p.write_text(json.dumps(C))
            result=subprocess.run([sys.executable,str(Path(lab.__file__)),str(p),'scenario','--scenario','loss'],capture_output=True,text=True,check=True)
            self.assertFalse(json.loads(result.stdout)['execute'])
        with patch('lab.subprocess.run') as run:
            run.return_value.returncode=0;run.return_value.stdout='{}'
            lab.ssh('root@lab-router','print("test")',{'action':'verify'},True)
            self.assertEqual(run.call_args.args[0][0],'ssh')
            self.assertEqual(json.loads(run.call_args.kwargs['input']),{'action':'verify'})
            self.assertNotIn('shell',run.call_args.kwargs)


class MatrixTests(unittest.TestCase):
    def test_router_verification_rejects_wrong_or_unmeasured_faults(self):
        p=lab.plan(C,'loss')
        e={'desired':p,'links':[{'mtu':1500,'flags':['UP']}],'qdisc':[{'kind':'netem'}],
           'qdisc_text':'netem loss 20%','firewall':'fixture table'}
        lab.verify_router(e,p)
        for field,value in [('qdisc_text','netem loss 10%'),('firewall',''),('qdisc',[]),('links',[{'mtu':1280,'flags':['UP']}])]:
            wrong=dict(e);wrong[field]=value
            with self.assertRaises(RuntimeError):lab.verify_router(wrong,p)

    def test_generated_remote_python_and_profiles_are_valid(self):
        import ast
        import ipaddress
        import client
        tree=ast.parse(lab.AGENT)
        for node in ast.walk(tree):
            if isinstance(node,ast.Call) and isinstance(node.func,ast.Attribute) and node.func.attr=='write_text' and isinstance(node.func.value,ast.Name) and node.func.value.id in ('peer_script','script'):
                text=eval(compile(ast.Expression(node.args[0]),'fixture','eval'),{'original':{'peer':'198.51.100.10'},'gw':ipaddress.ip_interface(C['gateway'])})
                compile(text,'generated fixture','exec')
        for variant in ('minimal','full'):
            profile,files=client.profile_fixture('192.0.2.1',variant)
            self.assertIn('enhanced-mode = true',profile)
            self.assertEqual('[Egress Guard]' in profile,variant=='full')
            if variant=='full':self.assertEqual(set(files),{'event.js','fixture.sgmodule'})

    def test_matrix_starts_core_before_fault_and_recovers_the_same_core(self):
        import threading
        c=dict(C,probe_ip='198.51.100.10',client_interface='en1',client_service='Lab',client_core='/opt/sluice',client_uid=501)
        observe=threading.Event();resume=threading.Event();ready=threading.Event();observed=threading.Event()
        restored=[];calls=[]
        def fake(host,source,request,sudo=False,timeout=90):
            if host==c['router']:
                action=request['action']
                if action=='scenario':
                    p=request['plan'];calls.append(('router',p['scenario']))
                    if p['scenario']!='baseline':self.assertTrue(ready.is_set(),'fault precedes live core')
                    return dict(desired=p,links=[{'mtu':p['mtu'],'flags':['UP'] if p['up'] else []}],qdisc=[{'kind':'netem'}] if p['netem'] else [],qdisc_text='loss 20% delay 200ms',firewall='fixture table')
                if action=='restore':restored.append(True)
                return {}
            if request.get('preflight'):return {'client_ready':True}
            if request.get('action')=='cleanup':return {'cleaned':True}
            if request.get('action')=='checkpoint':
                self.assertTrue(ready.wait(2))
                return {'checkpoint':{'phase':'fault_observed' if observed.is_set() else 'core_ready','scenario':request['scenario']}}
            if request.get('action')=='observe':observe.set();return {}
            if request.get('action')=='resume':resume.set();return {}
            observe.clear();resume.clear();observed.clear();ready.set();calls.append(('core','ready'))
            self.assertTrue(observe.wait(2));observed.set()
            self.assertTrue(resume.wait(2));ready.clear()
            return {'passed':True,'recovered':True}
        with tempfile.TemporaryDirectory() as folder:
            core=Path(folder)/'core';core.write_bytes(b'fixture')
            with patch('lab.ssh',side_effect=fake):result=lab.matrix(c,core)
        self.assertTrue(result['passed']);self.assertEqual(len(result['cases']),2*len(lab.SCENARIOS))
        self.assertEqual(restored,[True])
        self.assertLess(calls.index(('core','ready')),calls.index(('router','offline')))

class ProfileParserTests(unittest.TestCase):
    def test_profile_matrix_is_accepted_by_the_real_structure_parser(self):
        import client
        binary=Path(__file__).resolve().parents[2]/'target/release/sluice'
        if not binary.exists():self.skipTest('build the core before checking laboratory profiles')
        for variant in ('minimal','full'):
            with tempfile.TemporaryDirectory() as folder:
                profile,files=client.profile_fixture('192.0.2.1',variant)
                for name,text in files.items():(Path(folder)/name).write_text(text)
                p=Path(folder)/'profile.conf';p.write_text(profile)
                result=subprocess.run([str(binary),'check','--structure',str(p)],capture_output=True,text=True,timeout=20)
                self.assertEqual(result.returncode,0,result.stderr+result.stdout)

class ValidationTests(unittest.TestCase):
    def test_hijack_address_and_peer_cannot_alias_the_same_target(self):
        for extra in ({'probe_ip':'198.51.100.77'}, {'gateway':'198.51.100.1/24','probe_ip':'198.51.100.10'}):
            with self.assertRaises(ValueError):lab.config(dict(C,**extra))

    def test_dns_parser_requires_the_transaction_question_and_bounded_records(self):
        import client, socket, struct
        question=b'\x0csluice-probe\x07invalid\x00'+struct.pack('!HH',1,1)
        query=struct.pack('!HHHHHH',42,256,1,0,0,0)+question
        header=struct.pack('!HHHHHH',42,0x8180,1,1,0,0)
        rr=b'\xc0\x0c'+struct.pack('!HHIH',1,1,0,4)+socket.inet_aton('198.51.100.10')
        wire=header+question+rr
        self.assertEqual(client.parse_dns(query,wire),['198.51.100.10'])
        malformed=[wire[:1],b'\x00\x29'+wire[2:],wire[:2]+b'\x83'+wire[3:],
                   wire[:4]+b'\x00\x00'+wire[6:],wire[:12]+b'X'+wire[13:],wire[:-1],
                   header+question+b'\xc0'+bytes([len(header+question)])+rr[2:]]
        for data in malformed:
            with self.assertRaises(RuntimeError):client.parse_dns(query,data)

    def test_generated_agent_retains_ledger_until_restoration_is_confirmed(self):
        import ast
        tree=ast.parse(lab.AGENT)
        restore=next(n for n in tree.body if isinstance(n,ast.If) and isinstance(n.test,ast.Compare) and ast.unparse(n.test)=="action == 'restore'")
        body=ast.unparse(restore)
        self.assertIn("'qdisc_kinds'",body)
        self.assertIn("'laboratory firewall table remains'",body)
        self.assertLess(body.index('if errors:'),body.index('saved.unlink()'))


class CleanupTests(unittest.TestCase):
    def test_router_cleanup_attempts_every_owned_resource_and_retains_failed_ledger(self):
        import ast
        import contextlib
        import io
        tree=ast.parse(lab.AGENT)
        restore=next(n for n in tree.body if isinstance(n,ast.If) and isinstance(n.test,ast.Compare) and ast.unparse(n.test)=="action == 'restore'")
        code=compile(ast.fix_missing_locations(ast.Module(body=[restore],type_ignores=[])),'validated router restore','exec')
        for fault in (None,'delete','table'):
            with tempfile.TemporaryDirectory() as folder:
                saved=Path(folder)/'original.json';saved.write_text('ownership')
                calls=[];stopped=[]
                def run(*args,ok=True):
                    calls.append(args)
                    if args[:3]==('tc','qdisc','del') and fault=='delete':raise TimeoutError('delete timeout')
                    if args[:4]==('ip','-j','address','show'):
                        return json.dumps([{'addr_info':[],'mtu':1500,'flags':['UP']}])
                    if args[:3]==('tc','-j','qdisc'):return '[{"kind":"noqueue"}]'
                    if args[:4]==('nft','-j','list','tables'):
                        return json.dumps({'nftables':[{'table':{'family':'inet','name':'sluice_lab'}}] if fault=='table' else []})
                    return ''
                env=dict(action='restore',json=json,run=run,stop=stopped.append,iface='eth1',
                         original=dict(v6='fd00::1',peer='198.51.100.10',mtu=1500,up=True,qdisc_kinds=['noqueue']),saved=saved,sys=sys)
                with contextlib.redirect_stdout(io.StringIO()):
                    if fault:
                        with self.assertRaisesRegex(RuntimeError,'ledger retained'):exec(code,env)
                        self.assertTrue(saved.exists())
                    else:
                        with self.assertRaises(SystemExit):exec(code,env)
                        self.assertFalse(saved.exists())
                self.assertEqual(stopped,['dns','ra','portal','peer'])
                self.assertTrue(any(a[:3]==('nft','delete','table') for a in calls))
                self.assertTrue(any(a[:3]==('ip','-6','addr') and 'del' in a for a in calls))
                self.assertTrue(any(a[:3]==('ip','addr','del') for a in calls))

    def test_bad_checkpoint_restores_baseline_before_cancelling_waiting_client(self):
        import threading
        c=dict(C,probe_ip='198.51.100.10',client_interface='en1',client_service='Lab',client_core='/opt/sluice',client_uid=501)
        stop=threading.Event();calls=[]
        def fake(host,source,request,sudo=False,timeout=90):
            if host==c['router']:
                action=request['action'];calls.append((action,request.get('plan',{}).get('scenario')))
                if action=='scenario':
                    p=request['plan'];return dict(desired=p,links=[{'mtu':p['mtu'],'flags':['UP']}],qdisc=[],qdisc_text='',firewall='table')
                return {}
            if request.get('preflight'):return {}
            if request.get('action')=='cleanup':return {'cleaned':True}
            if request.get('action')=='checkpoint':return {'checkpoint':{'phase':'wrong','scenario':'baseline'}}
            if request.get('action')=='abort':calls.append(('abort',None));stop.set();return {}
            self.assertTrue(stop.wait(2));return {'passed':False}
        with tempfile.TemporaryDirectory() as folder:
            core=Path(folder)/'core';core.write_bytes(b'fixture')
            with patch('lab.ssh',side_effect=fake):
                with self.assertRaisesRegex(RuntimeError,'checkpoint'):lab.matrix(c,core)
        self.assertLess(calls.index(('scenario','baseline'),2),calls.index(('abort',None)))
        self.assertEqual(calls[-1],('restore',None))


class CheckpointTests(unittest.TestCase):
    def test_checkpoint_is_atomic_and_exclusive_per_client(self):
        import client
        nonce='12345678-1234-1234-1234-123456789abc'
        with tempfile.TemporaryDirectory() as folder:
            path=Path(folder)/'checkpoint.json'
            value={'nonce':nonce,'phase':'starting'}
            client.write_checkpoint(path,value,initial=True)
            self.assertEqual(json.loads(path.read_text()),value)
            with self.assertRaises(FileExistsError):client.write_checkpoint(path,value,initial=True)
            value['phase']='fault_observed';client.write_checkpoint(path,value)
            self.assertEqual(json.loads(path.read_text()),value)
            self.assertFalse(list(Path(folder).glob('*.pending')))


class PreflightTests(unittest.TestCase):
    def config(self):
        return dict(C,probe_ip='198.51.100.10',client_interface='en1',client_service='Lab',client_core='/opt/sluice',client_uid=501)
    def test_default_plan_does_not_contact_or_mutate_guests(self):
        import preflight
        with tempfile.TemporaryDirectory() as folder:
            core=Path(folder)/'core'
            with patch('preflight.inspect',side_effect=AssertionError('must not SSH')):
                result=preflight.deployment_plan(self.config(),core)
            self.assertFalse(result['execute']);self.assertIsNone(result['core_sha256'])
            for role,source in result['markers'].items():
                compile(source,'marker script','exec')
                self.assertIn('O_EXCL',source);self.assertIn('O_NOFOLLOW',source)
                self.assertIn('SLUICE_CONFIRM_ISOLATED_GUEST',source)
                self.assertNotIn('subprocess',source)
    def test_read_only_preflight_checks_both_guests_and_reports_real_failures(self):
        import preflight
        with tempfile.TemporaryDirectory() as folder:
            core=Path(folder)/'core';core.write_bytes(b'fixture')
            with patch('preflight.inspect',side_effect=[RuntimeError('unreachable'),dict(role='client',passed=True,checks=[])] ) as ssh:
                result=preflight.preflight(self.config(),core)
            self.assertFalse(result['passed']);self.assertEqual(ssh.call_count,2)
            self.assertIn('unreachable',result['guests'][0]['checks'][0]['detail'])
            self.assertTrue(result['read_only'])
        compile(preflight.READER,'preflight reader','exec')
    def test_no_apply_cli_writes_only_requested_plan(self):
        import preflight
        with tempfile.TemporaryDirectory() as folder:
            cfg=Path(folder)/'config.json';cfg.write_text(json.dumps(self.config()))
            result=subprocess.run([sys.executable,str(Path(preflight.__file__)),str(cfg)],text=True,capture_output=True,check=True)
            data=json.loads(result.stdout);self.assertFalse(data['execute'])
    def test_markers_match_runtime_contract(self):
        import ast,preflight
        for role in ('router','client'):
            source=preflight.marker_script(self.config(),role)
            tree=ast.parse(source)
            # Marker creation is the only mutation; all network configuration remains explicit.
            calls=[ast.unparse(n.func) for n in ast.walk(tree) if isinstance(n,ast.Call)]
            self.assertNotIn('subprocess.run',calls)
            self.assertNotIn('os.system',calls)
        with self.assertRaises(ValueError):preflight.require_matrix_config(dict(C))

if __name__=='__main__':unittest.main()
