const puppeteer=require('puppeteer-core');const path=require('path');const {spawn}=require('child_process');
const FPS=+process.env.FPS||60, SCALE=+process.env.SCALE||1, OUT=process.env.OUT||'video.mp4', T0=+process.env.T0||0, T1=process.env.T1?+process.env.T1:null;
(async()=>{
 const b=await puppeteer.launch({executablePath:'/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',headless:'new',args:['--allow-file-access-from-files','--force-color-profile=srgb','--hide-scrollbars']});
 const p=await b.newPage();await p.setViewport({width:1920,height:1080,deviceScaleFactor:1});
 p.on('pageerror',e=>console.log('ERR',e.message));
 await p.goto('file://'+path.resolve('film.html')+'?hd='+SCALE);await p.evaluate(()=>document.fonts.ready);
 const dur=T1??await p.evaluate(()=>DUR);
 const ff=spawn('ffmpeg',['-loglevel','error','-y','-f','image2pipe','-framerate',String(FPS),'-c:v','mjpeg','-i','-','-c:v','libx264','-preset','slow','-crf','14','-pix_fmt','yuv420p','-color_primaries','bt709','-color_trc','bt709','-colorspace','bt709','-movflags','+faststart',OUT],{stdio:['pipe','inherit','inherit']});
 const n=Math.round((dur-T0)*FPS);const st=Date.now();
 const cdp=await p.target().createCDPSession();
 for(let i=0;i<n;i++){const t=T0+i/FPS;await p.evaluate((t,f)=>render(t,f),t,Math.round(t*FPS));
  const {data}=await cdp.send('Page.captureScreenshot',{format:'jpeg',quality:96,optimizeForSpeed:true,clip:{x:0,y:0,width:1920,height:1080,scale:SCALE}});
  if(!ff.stdin.write(Buffer.from(data,'base64')))await new Promise(r=>ff.stdin.once('drain',r));
  if(i%300===0)console.log(`${i}/${n} ${((Date.now()-st)/1000).toFixed(0)}s`);}
 ff.stdin.end();await new Promise(r=>ff.on('close',r));await b.close();console.log('done',((Date.now()-st)/1000).toFixed(0)+'s');
})();
