const {chromium}=require(process.env.PW||'playwright'),fs=require('fs'),path=require('path'),assert=require('assert/strict')
const site=path.resolve(__dirname,'../site')
;(async()=>{
const b=await chromium.launch()
try{
const p=await b.newPage({viewport:{width:1350,height:920},deviceScaleFactor:2})
const errors=[]
p.setDefaultTimeout(3500)
p.on('pageerror',e=>errors.push(e.message))
await p.route('**/*',route=>{
 const u=new URL(route.request().url())
 if(u.host!=='localhost')return route.abort()
 const file=path.join(site,u.pathname==='/'?'index.html':u.pathname)
 if(!fs.existsSync(file)){errors.push('missing '+u.pathname);return route.abort()}
 const headers=u.pathname==='/'?{'Content-Security-Policy':JSON.stringify(require(site+'/vercel.json')).match(/default-src[^"]+/)[0]}:{}
 return route.fulfill({path:file,headers})
})
await p.goto('http://localhost/?skipIntro=1')
await p.locator('#hands-on').scrollIntoViewIfNeeded()
const frame=p.frameLocator('#hands-on')
await frame.locator('.hero4').waitFor()
await p.locator('.switch button').nth(2).click()
for(const fr of p.frames().slice(1)){
 await fr.waitForSelector('.hero4')
 for(const k of ['overview','traffic','modelcmp','budgets']){
 await fr.click('#tabs [data-page='+k+']')
 assert.ok((await fr.innerText('#viewbody')).length>50)
 }
 console.log('PASS Studio dashboard frame')
}
await p.click('#live-island')
assert.equal(await p.getAttribute('#live-island','aria-expanded'),'false')
assert.deepEqual(errors,[])
const page=await b.newPage({viewport:{width:1160,height:920},deviceScaleFactor:2})
const sample=await p.getAttribute('#hands-on','srcdoc')
await page.route('**/*',r=>new URL(r.request().url()).pathname==='/'?r.fulfill({body:sample,contentType:'text/html'}):r.fulfill({path:path.join(site,new URL(r.request().url()).pathname)}))
await page.goto('http://localhost/',{waitUntil:'domcontentloaded'})
await page.evaluate(()=>Promise.all(Array.from(document.images,i=>i.decode())))
await page.waitForSelector('.hero4')
await page.evaluate(()=>document.fonts.ready)
await page.screenshot({path:process.argv[2]||'out/audit/site-dashboard.png',fullPage:true})
console.log('PASS Island and dashboard capture')
}finally{await b.close()}
})().catch(e=>{console.error(e);process.exit(1)})
