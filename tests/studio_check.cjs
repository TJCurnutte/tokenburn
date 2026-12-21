// Run with PW pointing to a local playwright installation. No network.
const {chromium}=require(process.env.PW||'playwright'),assert=require('node:assert/strict'),fs=require('node:fs')
const html=fs.readFileSync(__dirname+'/../main.swift','utf8').split('static let dashboardHTML: String = #"""')[1].split('"""#')[0]
const fixture=fs.readFileSync(__dirname+'/ops_views_check.mjs','utf8')
const base=Function(fixture.slice(fixture.indexOf('function dailyEntry'),fixture.indexOf('// --- Assertions'))+';return baseData()')
;(async()=>{
const b=await chromium.launch()
try{
const p=await b.newPage({viewport:{width:1100,height:820}})
p.setDefaultTimeout(3200)
let errors=[],fail=[],d=base(),masked=false,hold=false
const check=(ok,name)=>{console.log(ok?'PASS':'FAIL',name);if(!ok)fail.push(name)}
p.on('pageerror',e=>errors.push(e.message))
d.openApps=[{name:'Factory',linked:['Factory Droid','Factory (Direct)'],running:true,streaming:true,tokPerSec:80}]
d.liveApps=[{name:'Factory Droid',tokPerSec:75},{name:'Factory (Direct)',tokPerSec:5}]
d.timeline=[{app:'Factory Droid',model:'SecretModel',tokens:50,at:1,localLog:false}]
d.privacy=false
await p.route('**/*',async r=>{
const u=new URL(r.request().url())
if(u.pathname==='/')return r.fulfill({body:html,contentType:'text/html'})
if(u.pathname==='/api/icon')return r.fulfill({status:204})
if(u.pathname==='/api/privacy'){masked=true;hold=true;return r.fulfill({json:{ok:true,privacy:true}})}
if(u.pathname==='/api/stats'){
 if(hold)await new Promise(res=>setTimeout(res,700))
 return r.fulfill({body:masked?JSON.stringify({...d,privacy:true}).replaceAll('Factory','Alias').replaceAll('SecretModel','Masked'):JSON.stringify(d)})
}
return r.fulfill({json:{}})
})
await p.goto('http://localhost/')
await p.waitForSelector('.hero4')
const go=key=>p.click('#tabs [data-page='+key+']')
await go('traffic')
check(await p.locator('.mid4').count()===1,'linked sources count once')
check(await p.locator('.node4').nth(2).innerText().then(x=>x.includes('SecretModel')),'linked source connects to model')
await p.click('#privacybtn')
await p.waitForFunction(()=>document.querySelector('#privacybtn').textContent==='Masked')
await go('overview')
check(!(await p.innerText('#viewbody')).includes('Factory'),'navigation cannot re-expose cached identities during privacy refresh')
await p.waitForTimeout(900);hold=false
await p.click('#subtabs summary')
d.live.tokPerSec=345
await p.waitForTimeout(3200)
check(await p.locator('#subtabs details[open]').count()===1,'overflow menu survives polling')
await p.click('#find4')
await p.fill('#q4','timeline');await p.keyboard.press('Enter')
check((await p.innerText('#viewbody')).includes('Masked'),'masked timeline')
for(const w of [1160,900,760,390]){
 await p.setViewportSize({width:w,height:780})
 for(const key of ['overview','traffic','modelcmp','budgets']){
 await go(key)
 check(await p.evaluate(()=>document.documentElement.scrollWidth<=innerWidth+1),key+' width '+w)
 }}
await p.setViewportSize({width:1160,height:780})
for(const key of ['overview','traffic','modelcmp','budgets']){
 await go(key)
 for(const v of await p.locator('#subtabs [data-page]').evaluateAll(els=>els.map(x=>x.dataset.page))){
 const target=p.locator('#subtabs [data-page='+v+']')
 if(!await target.isVisible())await p.click('#subtabs summary')
 await target.click()
 const body=await p.innerText('#viewbody')
 check(!!body.trim()&&!/\b(NaN|undefined|Infinity)\b/.test(body),'view '+v)
 }}
check(!errors.length,'JS errors '+errors.join(' / '))
assert.deepEqual(fail,[])
}finally{await b.close()}
})().catch(e=>{console.error(e);process.exit(1)})
