// One in-memory simulation for the desktop, Island and both Studio frames.
(()=>{
 const $=s=>document.querySelector(s), settings=$('#sandbox'), form=settings.querySelector('form');
 const apps=['Factory','Antigravity','Grok Bot','Codex','Claude','Cursor'];
 const icons=['factory','antigravity','grokbot','codex','claude','cursor'];
 const state=window.burnDemo={cap:600,fees:430,alerts:true,theme:'litellm-light',privacy:false,
  mode:m=>{
   previewMode(m==='island'?0:m==='pill'?1:2);
   if(m==='browser'){if(!win.matches(':modal'))toggleDashboard()}
   else $('.switch').scrollIntoView({block:'start'});
  }};
 let tick=0,scenario=0,period=1,models=false;
 const controls=[...document.querySelectorAll('.sim button')],meters=[island,$('#live-island')];
 function icon(i){return '<img class="'+(state.rates?.[i]?'lit':'')+'" alt="" src="icons/'+(state.privacy?'category-agent':icons[i])+'.png">'}
 function row(i){
  const tag=state.privacy?'App '+(i+1):apps[i];
  return '<button class="hrow" data-app="'+i+'">'+icon(i)+'<strong>'+tag+'</strong><svg viewBox="0 0 88 24" aria-hidden="true"><polyline fill="none" stroke="currentColor" stroke-width="2"/></svg><b></b></button>';
 }
 const tools='<div class="mtools"><button data-alert></button><button data-settings>Settings</button></div>';
 for(const el of meters){
  el.innerHTML='<div class="mhead"><button class="readout" aria-label="Toggle live harness list"><img src="tokenburn-glass.png" alt=""><b></b><span class="signal">'+ '<i></i>'.repeat(11)+'</span><span class="badges"></span></button><button data-open title="Open dashboard">↗</button><button data-pill title="Menu bar pill">◫</button><button data-fold title="Collapse activity">−</button></div><div class="mdrawer">'+apps.map((_,i)=>row(i)).join('')+tools+'</div>';
  function fold(open){
   el.setAttribute('aria-expanded',open);
   el.querySelector('.readout').setAttribute('aria-expanded',open);
   const btn=el.querySelector('[data-fold]');btn.textContent=open?'−':'+';
   btn.title=open?'Collapse activity':'Expand activity';
  }
  fold(el!==island);
  el.querySelectorAll('.readout,[data-fold]').forEach(b=>b.onclick=()=>fold(el.getAttribute('aria-expanded')!=='true'));
  el.querySelector('[data-pill]').onclick=()=>state.mode('pill');
 }
 const periods=['1D','1W','1M','1Y'];
 function menu(){
  popover.innerHTML='<span class="mhead"><strong>TokenBurn</strong>'+periods.map((p,i)=>'<button data-period="'+i+'" aria-pressed="'+(period===i)+'">'+p+'</button>').join('')+'</span><small>Tokens burned · '+['Today','Last 7 days','Last 30 days','Last year'][period]+'</small><strong class="mtotal">'+['1.66B','11.64B','49.89B','606.94B'][period]+'</strong><svg viewBox="0 0 280 52" width="100%"><path fill="#e2e9ff" stroke="#0117be" stroke-width="2" d="'+['M0 42L24 30 65 35 99 10 120 24 152 32 176 12 216 24 254 8 280 18','M0 40L47 22 93 32 140 4 187 9 233 19 280 29','M0 39L22 24 50 40 90 8 125 31 166 16 192 39 245 5 280 22','M0 44L38 39 60 42 94 22 134 31 157 15 192 24 232 8 280 4'][period]+'V55H0"/></svg><span class="msum">'+['Billed','API est.','Savings'].map((l,i)=>'<span>'+l+'<b>$'+([12.49,395.66,383.17][i]*[1,7,30,365][period]/7).toFixed(2)+'</b></span>').join('')+'</span><span class="mhead"><strong>Live activity</strong><button data-list>Apps ⇄ Models</button></span>'+apps.map((_,i)=>row(i)).join('')+'<span class="mtools"><button data-open>Open dashboard ↗</button><button data-settings>Settings</button></span>';
 }
 menu();
 function notify(){for(const f of document.querySelectorAll('iframe'))f.contentWindow?.refreshDemo?.()}
 function draw(){
  const rates=(state.local?[0,207,0,0,0,71]:[214,129,16,53,0,0]).map((v,i)=>scenario===2?0:Math.round(v*(1+.12*Math.sin(tick*.81+i*2))*(scenario===1&&i===0?7:1)));
  state.rates=rates;state.cents=state.local||scenario===2?0:Math.round(rates[0]*.035+rates[2]*.1+rates[3]*.04)*(scenario===1?6:1);
  state.spike=scenario===1;
  const reading=rates.reduce((a,b)=>a+b,0)+' tok/s · $'+(state.cents/100).toFixed(2)+'/hr';
  trigger.textContent='⚡ '+reading;
  for(const el of meters){
   el.querySelector('.readout b').textContent=reading;
   el.querySelector('.badges').innerHTML=icons.slice(0,3).map((_,i)=>icon(i)).join('')+' +3';
   el.querySelectorAll('i').forEach((x,i)=>x.style.height=(scenario===2?10:24+72*Math.abs(Math.sin(i*.71+tick)))+'%');
   const a=el.querySelector('[data-alert]');a.textContent=state.alerts?(scenario===1?'Spend spike · Alerts ✓':'Spike Alerts ✓'):'Spike Alerts off';
   a.classList.toggle('warn',scenario===1&&state.alerts);
  }
  document.querySelectorAll('.hrow').forEach(x=>{
   const i=+x.dataset.app,r=rates[i];
   x.querySelector('strong').textContent=state.privacy?'App '+(i+1):models&&popover.contains(x)?['GLM-5.3','Gemini','Grok','GPT-5','Sonnet','Qwen'][i]:apps[i];
   x.querySelector('img').src='icons/'+(state.privacy?'category-agent':icons[i])+'.png';
   x.classList.toggle('on',!!r);
   x.querySelector('b').textContent=r?r+' tok/s':'idle';
   x.querySelector('polyline').setAttribute('points',r?Array.from({length:17},(_,j)=>[j*5.5,12+5*Math.sin((j+tick)*(.7+i))+4*Math.cos(j*3+i+tick)].join(',')).join(' '):'');
  });
 }
 function update(){draw();notify()}
 state.update=update;
 state.select=(i,local=false)=>{state.local=local;scenario=i;const b=controls[i];controls.forEach(c=>c.setAttribute('aria-pressed',c===b));update()};
 controls.forEach((b,i)=>b.onclick=()=>window.pickStory(i===1?1:0,i));
 settings.addEventListener('close',()=>{
  if(settings.returnValue==='save'){
   state.cap=+form.cap.value;state.fees=+form.fees.value;state.alerts=form.alerts.checked;update()
  }
 });
 state.prefs=()=>{settings.returnValue='';form.cap.value=state.cap;form.fees.value=state.fees;form.alerts.checked=state.alerts;settings.showModal()};
 for(const el of [...meters,popover])el.addEventListener('click',e=>{
  const b=e.target.closest('button');if(!b)return;
  if(b.hasAttribute('data-alert')){state.alerts=!state.alerts;draw()}
  if(b.hasAttribute('data-settings'))state.prefs();
  if(b.hasAttribute('data-open'))state.mode('browser');
  if(b.hasAttribute('data-app')){
   const target=$('#hands-on');target.scrollIntoView({block:'center'});
   const open=()=>target.contentWindow.openSample?.(+b.dataset.app);
   if(target.contentWindow.openSample)open();else target.addEventListener('load',open,{once:true});
  }
  if(b.hasAttribute('data-period')){period=+b.dataset.period;menu();draw();popover.querySelector('[data-period="'+period+'"]').focus()}
  if(b.hasAttribute('data-list')){models=!models;draw()}
 });
 draw();setInterval(()=>{if(!document.hidden){tick++;update()}},3000);
})();
