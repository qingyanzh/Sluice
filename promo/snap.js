const puppeteer=require('puppeteer-core');const path=require('path');
(async()=>{
 const b=await puppeteer.launch({executablePath:'/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',headless:'new',args:['--allow-file-access-from-files','--force-color-profile=srgb','--hide-scrollbars']});
 const p=await b.newPage();await p.setViewport({width:1920,height:1080,deviceScaleFactor:1});
 p.on('pageerror',e=>console.log('ERR',e.message));
 await p.goto('file://'+path.resolve('film.html'));await p.evaluate(()=>document.fonts.ready);
 const ts=process.argv.slice(2).map(Number);
 for(const t of ts){await p.evaluate((t)=>render(t,Math.round(t*60)),t);await p.screenshot({path:`snap/${t}.jpg`,type:'jpeg',quality:80});}
 await b.close();})();
