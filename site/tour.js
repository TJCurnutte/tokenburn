(()=>{
 const stage=document.querySelector('#stage'),expand=document.querySelector('#expand'),frame=document.querySelector('#hands-on'),choices=[...document.querySelectorAll('.stories button')],demo=window.burnDemo;
 const hints=['Follow a session from Overview into Live.','Find the agent causing the spike in Live.','Compare monthly plan fees with metered API charges.','Inspect local sessions and GPU load under This Mac.','The forecast exceeds the sample limit. Try editing it.'];
 let saved=null,active=0;
 window.pickStory=(i,mode=i===1?1:0)=>{
   active=i;
   if(saved!==null){if(demo.cap===475)demo.cap=saved;saved=null}
   if(i===4){saved=demo.cap;demo.cap=475}
   choices.forEach((b,j)=>b.setAttribute('aria-pressed',i===j));
   document.querySelector('#story').textContent='Sample data · '+(mode===2?'All sessions idle.':hints[i]);
   demo.select(mode,i===3);
   frame.contentWindow.showStory?.(['overview','traffic','budgets','hardware','budgets'][i]);
 };
 choices.forEach((b,i)=>b.onclick=()=>pickStory(i));
 frame.addEventListener('load',()=>{if(active)pickStory(active)});
 function full(on){
   stage.classList.toggle('expanded',on);
   document.body.classList.toggle('presenting',on);
   expand.textContent=on?'Exit full screen ×':'Full screen ↗';
   expand.setAttribute('aria-pressed',on);
   for(const child of document.querySelectorAll('body > header,body > footer,main > section:not(#cost),#cost > h2,#fb-open'))child.inert=on;
   expand.focus({preventScroll:true});
 }
 expand.onclick=()=>full(!stage.classList.contains('expanded'));
 window.exitStory=()=>{if(stage.classList.contains('expanded')&&!document.querySelector('dialog:modal'))full(false)};
 document.addEventListener('keydown',e=>{if(e.key==='Escape')exitStory()});
 const copy=document.querySelector('#copyMac');
 copy.onclick=async()=>{
   const url='https://tokenburn.neural-forge.io/downloads/TokenBurn.zip';
   try{await navigator.clipboard.writeText(url);copy.textContent='Link copied ✓';setTimeout(()=>copy.textContent='Copy download link',2000)}
   catch{window.prompt('Copy download link',url)}
 };
})();
