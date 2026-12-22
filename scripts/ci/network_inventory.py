#!/usr/bin/env python3
"""Audit register for asynchronous work and system/network access.

This is a review gate, not a proof that a task is correct. New or changed sites
must be classified and recorded after review.
"""
from collections import Counter
import argparse
import difflib
import hashlib
import json
from pathlib import Path
import re
import sys

ROOT=Path(__file__).resolve().parents[2]
REGISTER=ROOT/'resources/network-audit.json'
PATTERNS={
 'async':r'(?:\b(?:tokio::(?:task::spawn_blocking|spawn)|(?:std::)?thread::spawn|Task(?:\.detached)?(?:<[^>\n]+>)?|[A-Za-z_][\w.]*\.spawn)|\.task)\s*(?:\(|\{)',
 'timer':r'\b(?:Timer\.[A-Za-z_]+|DispatchSource\.makeTimerSource|tokio::time::interval|spawn_monitor|spawn_refresh)\s*\(',
 # configd writes are system writes, not reads: the DNS a tunnel publishes changes every resolver.
 'network-read':r'\b(?:NWPathMonitor|SCDynamicStore(?!(?:Add|Set|Remove|Notify)[A-Za-z_]*Value)[A-Za-z_]*|physical_network|read_physical_network|hasPrimaryService)\s*\(',
 'process':r'\b(?:Command::new|Process)\s*\(',
 'system-write':r'\b(?:sysnet::sh|privileged::exec|takeoverSystem|setKillSwitch|setTunnelNetworkSettings|setSystemProxy|pfctl|SCDynamicStore(?:Add|Set|Remove|Notify)[A-Za-z_]*Value)\s*\(',
 'socket-create':r'\b(?:TcpSocket::new(?:_v[46])?|UdpSocket::bind|socket2::Socket::new|libc::socket)\s*\(',
 'callback':r'\b(?:pathUpdateHandler\s*=\s*\{|setEventHandler\s*\(|[A-Za-z_][\w.]*\.(?:asyncAfter|async)\s*(?:\(|\{)|addObserver\s*\()',
 'network-request':r'(?:\b[\w.]+\.(?:data|bytes|upload|download)\s*\(\s*(?:for|from|with):|\b(?:reqwest::)?Client::new\s*\()',
}
OWNERS={
 'server/src/account.rs':('Service','process sweeper expires through Store; runtime shutdown drops task; password hashing is bounded blocking work and credentials are revalidated after await'),
 'server/src/':('server request/resource owner','authenticated request lifetime; mail/HTTP deadlines; Store transactions own durable changes; process tasks end with runtime'),
 'src/sysnet.rs':('sysnet','enhanced mode owns routes/DNS/forwarding; periodic repair; SystemGuard and netops restore'),
 'src/privileged.rs':('netops','root whitelist; owned descriptors/routes; ledger restores after disconnect'),
 'src/policy.rs':('policy','read-only physical snapshot; unknown retains prior reading; no system mutation'),
 'src/netstate.rs':('netstate','process monitor; physical generation and sleep gate; probe workers are bounded'),
 'src/router/':('Router.Maintenance','background work retires with synchronous poll barrier; data-plane tasks live with streams'),
 'src/router.rs':('Router.Maintenance','background router work retires; connection tasks live with their streams'),
 'src/reload.rs':('Reloader','control/config generation; startup cache and network readiness; failed build retains live state'),
 'src/tunnel_ffi.rs':('TunnelState','serialized start/stop; runtime joins; physical fact FFI is read-only'),
 'apps/macos/Sources/SluiceTunnel/':('PacketTunnelProvider','lifecycle token; serial confirmed settings; sleep closes runtime; system removes NE settings'),
 'apps/macos/Sources/SluiceHelper/BoundedTool.swift':('BoundedTool','one synchronous bounded invocation; nonblocking pipe I/O; deadline TERM/KILL; input/output caps'),
 'apps/macos/Sources/SluiceApp/Extensions/AccountUsageRefresh.swift':('AccountUsageRefresh','OptionalFeatures starts/stops both tasks; pause and network readiness gate; cancellation and active-account checks before publication'),
 'apps/macos/Sources/SluiceApp/App/License.swift':('LicenseManager','real-app startup and hourly/foreground sync; credential generation guards; local expiry timer does no networking'),
 'apps/macos/Sources/SluiceApp/App/Reports.swift':('ReportCenter','consented crash/diagnostic uploads; automatic-entry network gate; payload caps and redaction'),
 'apps/macos/Sources/SluiceApp/EgressGuard/GuardFlowFeed.swift':('GuardFlowFeed','core/control generation; collect only when core cannot inspect user sockets; payload is local authenticated API'),
 'apps/macos/Sources/SluiceApp/Extensions/TokenUsage.swift':('TokenUsageStore','OptionalFeatures recording gate; bounded horizon; append-only local ledger, no network'),
 'apps/macos/Sources/SluiceApp/Extensions/TokenUsageView.swift':('TokenUsageStore','recorder/page task owns refresh; cancellation suppresses late publication; local scan checks cancellation before ledger save'),
 'apps/macos/Sources/SluiceApp/Nodes/NodePicker.swift':('ExitMeasurement','explicit bounded measurement; current generation alone publishes; cancellation stops queued probes'),
 'apps/macos/Sources/SluiceApp/Takeover/NetworkExtensionController.swift':('NetworkExtensionController','explicit tunnel operations; wait for acknowledged NE lifecycle; no independent physical-network judgment'),
 'src/sysconfig.rs':('sysconfig','FFI storage adapter; reads release CoreFoundation values; Publisher writes only temporary keys for sysnet::tunnel_dns_local (root via netops) and configd drops them with the session; no routing policy'),
 'src/ipv6net.rs':('ipv6net','single IPv6 reach owner; unknown observation preserves prior state; settled gain and immediate loss'),
 'src/fakeip.rs':('fakeip::Installed','one shared pool; periodic persistence lives with installed pool; final write on drop'),
 'src/external.rs':('external program manager','trusted local executable; installed config owns lifetime; nonreaping exit check reserves group identity; bounded TERM/KILL and reap outside manager lock'),
 'src/script/events.rs':('ScriptHost/Router.Maintenance','event work retires with active router; cron follows stop token; request hooks live with their requests'),
 'src/ruleset.rs':('Router.Maintenance/RuleSet','refresh future bound to active router maintenance; retired configuration cannot publish old resource problems'),
 'apps/macos/Sources/SluiceHelper/':('Helper','authenticated owner; checked core identity; proxy lease and kill-switch policy; restore journals'),
 'apps/macos/Sources/SluiceApp/Core/Core':('Core','control/config generation; takeover state machine; background requests use NetworkGate'),
 'apps/macos/Sources/SluiceApp/Core/NetworkReading.swift':('Core.NetworkReading','core verdict reading and link fallback only; control/network generation; notice task cancelled on stop/sleep'),
 'apps/macos/Sources/SluiceApp/Takeover/System.swift':('SystemProxy/runTool','proxy status/startup fallback; writes delegated to Helper; command cancellation propagates to child with TERM/KILL and reap'),
 'apps/macos/Sources/SluiceApp/Takeover/TakeoverKeeper.swift':('Core.TakeoverKeeper','claimed proxy only; paced restoration; user controls release'),
 'apps/macos/Sources/SluiceApp/App/SluiceApp.swift':('AppDelegate','real app only; NWPath startup/old-core fallback; monitors cancelled at termination'),
 'apps/macos/Sources/SluiceApp/App/OptionalFeatures.swift':('OptionalFeatures','feature-specific background work starts/stops with feature settings'),
 'apps/macos/Sources/SluiceApp/EgressGuard/EgressGuard':('Core.Guard','config/control generation; network readiness; strict mode via KillSwitchPolicy'),
 'apps/macos/Sources/SluiceApp/EgressGuard/GuardAppScan.swift':('GuardAppScan/Reporter','process scan; path/control generation before update; reporters wait NetworkGate and recheck consent/cancellation before send/publication; concurrent sends coalesced'),
 'apps/macos/Sources/SluiceApp/EgressGuard/Guard':('Guard feed/scan','real app/feature opt-in; NetworkGate; bounded snapshots and refresh'),
 'apps/macos/Sources/SluiceApp/':('app command or feature owner','UI command/page or explicit feature lifecycle; no direct network-system mutation'),
 'apps/macos/Sources/':('helper/extension lifecycle owner','process or message lifecycle; signed peer identity; scoped streams and cleanup'),
 'src/':('core protocol/resource owner','stream/runtime/resource lifecycle; sockets via util; network gate for background resources'),
}


RAW_STRING=re.compile(r'(?:br|r)(#*)"')
LITERAL_START=re.compile(r'[/"\']|b?r#*"')
CHAR_LITERAL=re.compile(r"'(?:[^'\\\n]|\\(?:[^\n]|u\{[0-9a-fA-F]+\}))'")


def code_mask(text):
    """Mask comments and string/character literals, preserving all source offsets.

    This is a conservative lexical scanner, not a Rust/Swift semantic parser.
    Source expressions (including literal contents) are fingerprinted afterwards.
    """
    out=list(text);i=0;n=len(text)
    def hide(start,end):
        for j in range(start,end):
            if out[j] != '\n':out[j]=' '
    while i<n:
        start=i
        if text.startswith('//',i):
            end=text.find('\n',i);i=n if end<0 else end;hide(start,i);continue
        if text.startswith('/*',i):
            i+=2;depth=1
            while i<n and depth:
                if text.startswith('/*',i):depth+=1;i+=2
                elif text.startswith('*/',i):depth-=1;i+=2
                else:i+=1
            hide(start,i);continue
        # Rust raw strings; Swift # strings are covered from their quote below.
        # Match in place: slicing text[i:] at every offset copied the file per character.
        raw=RAW_STRING.match(text,i) if i==0 or not (text[i-1].isalnum() or text[i-1]=='_') else None
        if raw:
            end_token='"'+raw[1];end=text.find(end_token,raw.end())
            i=n if end<0 else end+len(end_token);hide(start,i);continue
        if text.startswith('"""',i):
            end=text.find('"""',i+3);i=n if end<0 else end+3;hide(start,i);continue
        if text[i]=='"':
            i+=1
            while i<n:
                if text[i]=='\\':i=min(n,i+2)
                elif text[i]=='"':i+=1;break
                else:i+=1
            hide(start,i);continue
        # Do not consume Rust lifetime annotations such as 'a and 'static.
        if text[i]=="'":
            char=CHAR_LITERAL.match(text,i)
            if char:i=char.end();hide(start,i);continue
        # Skip to the next place a comment or literal can start; every other character is kept.
        following=LITERAL_START.search(text,i+1);i=following.start() if following else n
    return ''.join(out)


def balanced_end(mask,start):
    """Return the end of a balanced expression, or EOF for malformed source."""
    pairs={'(':')','{':'}','[':']'}
    stack=[pairs[mask[start]]]
    for i in range(start+1,len(mask)):
        c=mask[i]
        if c in pairs:stack.append(pairs[c])
        elif c in ')}]':
            if not stack or c!=stack.pop():return len(mask)
            if not stack:return i+1
    return len(mask)


def production_mask(text):
    mask=code_mask(text);out=list(mask)
    # Exclude only the attributed test item. Production code after a test module
    # remains visible; truncating the file would silently exempt it from review.
    test_attr=re.compile(r'#\s*\[\s*(?:cfg\s*\(\s*test\s*\)|(?:tokio::)?test(?:\s*\([^]]*\))?)\s*\]')
    for attr in test_attr.finditer(mask):
        tail=mask[attr.end():]
        item=re.search(r'\b(?:mod|fn|static|const|use)\b',tail)
        if item is None:continue
        start=attr.end()+item.start()
        brace=mask.find('{',start);semi=mask.find(';',start)
        if semi>=0 and (brace<0 or semi<brace):end=semi+1
        elif brace>=0:end=balanced_end(mask,brace)
        else:end=len(mask)
        for j in range(attr.start(),end):
            if out[j]!='\n':out[j]=' '
    return ''.join(out)


def sites(text):
    mask=production_mask(text)
    result=Counter()
    declarations=list(re.finditer(r'\b(?:fn|func)\s+([A-Za-z_][A-Za-z_0-9]*)',mask))
    for kind,pattern in PATTERNS.items():
        for match in re.finditer(pattern,mask):
            # A declaration is not an invocation (e.g. fn spawn_monitor()).
            if any(d.start(1)<=match.start()<d.end(1) for d in declarations):continue
            function=next((d[1] for d in reversed(declarations) if d.start()<match.start()),'file')
            line_start=text.rfind('\n',0,match.start())+1
            line_end=text.find('\n',match.start());line_end=len(text) if line_end<0 else line_end
            call=text[line_start:line_end].strip()
            # Request patterns also consume the Swift argument label (`for:`).
            opening=max(mask.rfind(c,match.start(),match.end()) for c in '({')
            end=balanced_end(mask,opening)
            # Swift calls may put their async/event handler in a trailing closure.
            if mask[opening]=='(':
                trailing=re.match(r'\s*\{',mask[end:])
                if trailing:end=balanced_end(mask,end+trailing.end()-1)
            fingerprint=hashlib.sha256(text[match.start():end].encode()).hexdigest()
            result[(kind,function,call,fingerprint)]+=1
    return [[kind,function,call,count,fingerprint] for (kind,function,call,fingerprint),count in sorted(result.items())]


def capture(root=ROOT):
    result={}
    paths=sorted([*root.joinpath('src').rglob('*.rs'),*root.joinpath('server/src').rglob('*.rs'),*root.joinpath('apps/macos/Sources').rglob('*.swift')])
    for path in paths:
        name=path.relative_to(root).as_posix()
        if path.name=='tests.rs' or path.stem.endswith('_tests') or '/tests/' in name:continue
        found=sites(path.read_text())
        if not found:continue
        # A folder prefix covers what is under it; a Rust module's entry covers its submodules
        # (src/sysnet.rs and src/sysnet/*.rs).
        owner=next((v for k,v in OWNERS.items() if name==k or not k.endswith(('.rs','.swift')) and name.startswith(k)
                    or k.endswith('.rs') and name.startswith(k[:-3]+'/')),None)
        if owner is None:owner=('unclassified','requires review')
        elif owner[0] in ('app command or feature owner','core protocol/resource owner','helper/extension lifecycle owner'):
            owner=(path.stem,owner[1]+'; lexical inventory only, detailed semantic review is not asserted')
        result[name]={'owner':owner[0],'lifecycle':owner[1],'sites':found}
    return {'scope':'lexical production async/timer/callback/network/process/socket/system-write occurrences and expression fingerprints; declaration labels are contextual, not an AST; not a complete security review','files':result}


def check(expected,actual):
    return list(difflib.unified_diff(json.dumps(expected,ensure_ascii=False,indent=2,sort_keys=True).splitlines(),
                                    json.dumps(actual,ensure_ascii=False,indent=2,sort_keys=True).splitlines(),
                                    fromfile='reviewed register',tofile='current sources',lineterm=''))


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--record-reviewed',action='store_true',help='record only after inspecting all changed sites and lifecycle owners')
    parser.add_argument('--summary',action='store_true')
    args=parser.parse_args();actual=capture()
    if args.record_reviewed:REGISTER.write_text(json.dumps(actual,ensure_ascii=False,indent=2)+'\n')
    if args.summary:
        counts=Counter()
        for name,row in actual['files'].items():
            for kind,_,_,n,_fingerprint in row['sites']:counts[kind]+=n
        print(json.dumps({'files':len(actual['files']),'sites':dict(counts)},ensure_ascii=False))
    if not REGISTER.exists():print('Missing audit register; inspect and classify sites before recording',file=sys.stderr);return 1
    diff=check(json.loads(REGISTER.read_text()),actual)
    if diff:print('\n'.join(diff));return 1
    print('Network ownership register matches production call sites.');return 0

if __name__=='__main__':sys.exit(main())
