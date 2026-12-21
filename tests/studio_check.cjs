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
await p.click('[data-part=recon] summary')
d.live.tokPerSec=345
await p.waitForTimeout(3200)
check(await p.locator('details[data-part=recon][open]').count()===1,'billing details survive polling')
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
const pages=['overview','traffic','modelcmp','budgets','prefs']
const routes={projects:'overview',timeline:'traffic',gateways:'prefs',logos:'prefs',intelligence:'overview',recon:'overview',sessions:'traffic',routing:'traffic',hardware:'traffic',fleet:'traffic',opscost:'traffic',routingrec:'modelcmp',runway:'budgets',plans:'budgets',meters:'prefs'}
async function jump(v){
 await p.click('#find4')
 await p.click('#matches4 [data-jump="'+v+'"]')
}
masked=false
d=base()
d.insights.projects={Codex:'Studio'}
d.insights.forecast=486
d.subscriptions.monthlyCapUSD=600
const series=Array.from({length:15},(_,i)=>({date:new Date(Date.UTC(2026,5,i+1)).toISOString().slice(0,10),usage:[{name:'Codex',tokens:i<7?100:i===14?90000:118}]}))
d.ranges['1 Month'].daily=series
await p.reload()
await p.waitForSelector('.hero4')
const overview=()=>p.innerText('#viewbody')
check((await overview()).includes('$114.00 below monthly budget'),'forecast margin')
check((await overview()).includes('60.0% of tokens'),'leader share')
check((await overview()).includes('Up 18.0%'),'two completed weeks excluding today')
await jump('projects')
check(await p.locator('.trend4 i').count()===14,'project trend')
series[4].usage=[]
d.insights.forecast=0
await p.reload()
await p.waitForSelector('.hero4')
check(!(await overview()).includes('vs prior 7'),'hide trend with missing attribution')
check(!(await overview()).includes('Month-end estimate'),'hide empty forecast')
await jump('routingrec')
const before=await p.innerText('[data-part=routingrec]')
await p.selectOption('#shift4','30')
check(before.includes('10% of tokens')&&(await p.innerText('[data-part=routingrec]')).includes('30% of tokens'),'routing scenario updates')
for(const variant of ['normal','empty']){
 masked=false
 d=variant==='empty'?{theme:'litellm-light',live:{offline:true},ranges:{},openApps:[],privacy:false}:base()
 d.theme='litellm-light'
 await p.reload()
 await p.waitForSelector('.hero4')
 await go('modelcmp')
 if(variant==='normal'){
  await p.click('#sort4')
  check((await p.innerText('#sort4')).includes('Latency'),'populated model sorting')
 }else check((await p.innerText('#viewbody')).includes('No models recorded')&&!await p.locator('#sort4').count(),'no redundant model controls')
 for(const width of [1160,390]){
  await p.setViewportSize({width,height:790})
  for(const key of pages){
   await jump(key)
   const body=await p.innerText('#viewbody')
   const clean=await p.evaluate(()=>document.documentElement.scrollWidth<=innerWidth+1)
   check(clean&&!!body.trim()&&!/\b(NaN|undefined|Infinity)\b/.test(body),variant+' '+width+' '+key)
   if(process.env.CAPTURE)await p.screenshot({path:process.env.CAPTURE+'/'+variant+width+key+'.png'})
  }
 }
 for(const width of [1160,390]){
 await p.setViewportSize({width,height:800})
 for(const [key,host] of Object.entries(routes)){
   await jump(key)
   const part=p.locator('[data-part='+key+']')
   const body=await part.innerText()
   if(process.env.CAPTURE)await p.screenshot({path:process.env.CAPTURE+'/'+variant+width+'detail'+key+'.png'})
   check(await p.evaluate(()=>document.documentElement.scrollWidth<=innerWidth+1)&&await part.isVisible()&&await part.evaluate(el=>el.tagName!=='DETAILS'||el.open)&&await p.locator('#subtabs').getAttribute('data-view')===host&&!!body.trim()&&!/\b(NaN|undefined|Infinity)\b/.test(body),variant+' '+width+' '+key+' → '+host)
 }
 for(const action of ['share','machines']){
   await jump(action)
   check(await p.locator('#report4').isVisible()&&await p.locator(action==='share'?'#save4[href^="data:image/png"]':'#load4').count()===1,variant+' '+width+' '+action)
   await p.keyboard.press('Escape')
 }
}
}
check(!errors.length,'JS errors '+errors.join(' / '))
assert.deepEqual(fail,[])
}finally{await b.close()}
})().catch(e=>{console.error(e);process.exit(1)})
