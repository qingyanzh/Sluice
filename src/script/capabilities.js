(() => {
  const notify=globalThis.__notify, bridge=globalThis.__cap;
  delete globalThis.__notify; delete globalThis.__cap;
  const cap=(name,...args)=>JSON.parse(bridge(name,JSON.stringify(args)));
  globalThis.$notification={post:(title='',subtitle='',body='',options={})=>{const error=notify(JSON.stringify({title:String(title),subtitle:String(subtitle),body:String(body),options}));if(error)throw Error(error);}};
  globalThis.$utils={geoip:ip=>cap('geoip',ip),ipasn:ip=>cap('ipasn',ip),ipaso:ip=>cap('ipaso',ip),ungzip:bytes=>new Uint8Array(cap('ungzip',Array.from(bytes)))};
  globalThis.$network=cap('network')||{wifi:{ssid:null,bssid:null},v4:{primaryAddress:null},v6:{primaryAddress:null},dns:[]};
  globalThis.$sluice={groups:()=>cap('groups'),select:(group,policy)=>cap('select',group,policy),mode:()=>cap('mode'),setMode:mode=>cap('set-mode',mode),guard:()=>cap('guard')};
  globalThis.$surge={setSelectGroupPolicy:(group,policy)=>cap('select',group,policy),selectGroupDetails:()=>cap('groups'),setOutboundMode:mode=>cap('set-mode',String(mode).toLowerCase()),retestGroup:group=>cap('retest',group),setEnhancedModeEnabled:()=>false};
  globalThis.$httpAPI=(method,path,body,callback)=>{
    let result=null; method=String(method).toUpperCase();
    if(method==='GET'&&(path==='/v1/policies'||path==='/v1/policy_groups'))result=cap('groups');
    else if(method==='GET'&&(path==='/v1/mode'||path==='/v1/outbound'))result={mode:cap('mode')};
    else if(method==='GET'&&path==='/v1/guard')result=cap('guard');
    else if(method==='POST'&&(path==='/v1/mode'||path==='/v1/outbound'))result={ok:cap('set-mode',body.mode)};
    else if(method==='POST'&&path==='/v1/policies/select')result={ok:cap('select',body.group,body.policy)};
    else result={error:'unsupported script API endpoint'};
    if(typeof callback==='function')setTimeout(()=>callback(result),0);return result;
  };
})();
