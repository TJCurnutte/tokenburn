// Synthetic offline adapter for the website's two dashboard frames.
(function(){
  const labels=['Factory','Antigravity','Grok Bot','Codex','Claude','Cursor'];
  const models=['GLM-5.3','Gemini','Grok','GPT-5','Sonnet','Qwen'];
  const tokens=[5.12,2.45,.86,1.89,1.32,0], spend=[6.10,0,.40,2.15,3.84,0], rates=[168,108,16,0,0,0];
  const data={theme:'litellm-light',privacy:false,live:{tokPerSec:292,perHour:.09,fiveMinTokPerSec:210},
    keyBudget:{spend:42.80,maxBudget:200,budgetDuration:'weekly'},
    subscriptions:{enabled:true,monthlySubsUSD:430,mtdAPISpendUSD:38.40,mtdTotalUSD:468.40,monthlyCapUSD:600,
      items:['Claude','Codex','Cursor','GitHub Copilot'].map((name,i)=>({name,tier:['Max','Pro','Pro','Pro'][i],monthlyUSD:[200,200,20,10][i]}))},
    insights:{forecast:486,projects:{Factory:'Studio',Codex:'Studio',Antigravity:'Research'}},
    openApps:labels.map((name,i)=>({name,running:true,streaming:rates[i]>0,tokPerSec:rates[i],perHour:[.07,0,.02,0,0,0][i]})),
    ranges:{},timeline:labels.map((app,i)=>({at:Math.floor(Date.now()/1000)-i*90,app,model:models[i],localLog:i===1||i===5,firstMS:145+20*i,seconds:5,output:rates[i]*5,tokens:1880,spend:spend[i]?spend[i]/100:null})),
    operations:{models:models.map((name,i)=>({name,avgLatency:340+i*100,requests:240,tokens:tokens[i]*1e9,spend:spend[i]})),sessions:[]}};
  data.liveApps=data.openApps.filter(a=>a.streaming);
  for(const [period,days] of Object.entries({'1 Day':1,'1 Week':7,'1 Month':30,'1 Year':365,'All Time':400})){
    const f=days/7, weights=Array.from({length:days},(_,i)=>[7,14,10,21,19,15,11][i%7]),sum=weights.reduce((a,b)=>a+b);
    const daily=weights.map((w,i)=>({date:new Date(Date.now()-(days-1-i)*86400000).toISOString().slice(0,10),tokens:11.64e9*f*w/sum,proxyTokens:9.19e9*f*w/sum,localTokens:2.45e9*f*w/sum,spend:12.49*f*w/sum}));
    const apps=labels.map((name,i)=>({name,tokens:tokens[i]*1e9*f,spend:spend[i]*f,route:spend[i]?'proxy':'local'}));
    if(days===30)daily.slice(0,-1).forEach((row,i)=>{
      const delta=(i-14.5)*.006;
      row.usage=apps.map((a,j)=>({name:a.name,tokens:row.tokens*(tokens[j]/11.64+(j===0?delta:j===4?-delta:0)),spend:row.spend*spend[j]/12.49}));
    });
    data.ranges[period]={dayCount:days,tokens:11.64e9*f,proxyTokens:9.19e9*f,localTokens:2.45e9*f,completion:2.84e9*f,spend:12.49*f,requests:20400*days,daily,apps,
      models:apps.map((a,i)=>({...a,name:models[i],costSource:a.spend?'billed':'local',billedSpend:a.spend||null})),directListPrice:395.66*f,coveredSpend:12.49*f,coveragePct:100,savings:383.17*f,savingsPct:96.84};
  }
  window.demoIcon=(name,id)=>id&&/^[a-z0-9-]+$/.test(id)?'icons/'+id+'.png':'icons/'+({'Factory':'factory','Antigravity':'antigravity','Grok Bot':'grokbot','Codex':'codex','Claude':'claude','Cursor':'cursor','GLM-5.3':'zai','Gemini':'gemini','Grok':'grokbot','GPT-5':'openai','Sonnet':'anthropic','Qwen':'qwen','GitHub Copilot':'github-copilot'}[name]||'tokenburn')+'.png';
  const plans=data.subscriptions.items;
  const sim=parent.burnDemo;
  data.meters=[{app:'Build agent',project:'Studio',model:'Qwen',speed:32,tokens:84000,billed:null,equivalent:.14}];
  data.ramGB=48;data.gpuPct=34;data.gpuBytes=4*1024**3;
  function snapshot(){
    if(sim){
      data.spikeEnabled=sim.alerts;data.privacy=sim.privacy;data.theme=sim.theme;
      const sub=data.subscriptions;
      sub.monthlyCapUSD=sim.cap;sub.monthlySubsUSD=sim.fees;sub.mtdTotalUSD=sim.fees+sub.mtdAPISpendUSD;
      sub.items=sim.fees===430?plans:[{name:'Sample plan',tier:'Custom',monthlyUSD:sim.fees}];
      data.insights.forecast=sim.fees+56;
      data.live.tokPerSec=sim.rates.reduce((a,b)=>a+b,0);
      data.live.perHour=sim.cents/100;
      data.live.fivePerHour=sim.spike?data.live.perHour*3:data.live.perHour;
      data.openApps.forEach((app,i)=>{
        app.tokPerSec=sim.rates[i];app.streaming=sim.rates[i]>0;
        app.perHour=i===0?Math.max(0,sim.cents-4)/100:i===2||i===3?Math.min(2,sim.cents/2)/100:0;
        data.timeline[i].output=sim.rates[i]*5;
      });
      data.liveApps=data.openApps.filter(a=>a.streaming);
    }
    let text=JSON.stringify(data);
    if(data.privacy){labels.forEach((n,i)=>text=text.replaceAll(n,'App '+(i+1)));models.forEach((n,i)=>text=text.replaceAll(n,'Model '+(i+1)))}
    return text;
  }
  window.fetch=async path=>{
    const u=new URL(path,document.baseURI),q=u.searchParams;
    if(u.pathname==='/api/stats')return new Response(snapshot());
    if(u.pathname==='/api/theme'){data.theme=q.get('set');if(sim){sim.theme=data.theme;sim.update()}}
    else if(u.pathname==='/api/privacy'){data.privacy=q.get('set')==='on';if(sim){sim.privacy=data.privacy;sim.update()}}
    else if(u.pathname==='/api/mode')sim?.mode(q.get('set'));
    else if(u.pathname==='/api/detail'){
      const name=q.get('name'),kind=q.get('kind'),snap=JSON.parse(snapshot()),ranges=snap.ranges;
      const rows=r=>kind==='model'?r.models:r.apps;
      const periods=Object.values(ranges).map(r=>{
        const a=rows(r).find(x=>x.name===name)||r;
        return {...a,days:r.dayCount,costSource:a.route==='local'?'local':'billed'};
      });
      const live=snap.openApps.find(x=>x.name===name);
      const ev=snap.timeline.find(x=>x.app===name||x.model===name);
      return new Response(JSON.stringify({...periods[1],kind,name,live,periods,avgTtftSec:ev?.firstMS/1000}));
    }else if(u.pathname==='/api/prefs')sim?.prefs();
    return new Response('{"ok":true}');
  };
  document.addEventListener('click',e=>{
    const link=e.target.closest('#exportjsonbtn,#exportbtn');
    if(!link)return;
    e.preventDefault();
    const a=document.createElement('a'),json=link.id==='exportjsonbtn';
    a.download='TokenBurn-sample.'+(json?'json':'csv');
    a.href=URL.createObjectURL(new Blob([json?snapshot():'model,tokens,spend\n'+JSON.parse(snapshot()).ranges[window.samplePeriod()].models.map(x=>[x.name,x.tokens,x.spend].join(',')).join('\n')]));
    a.click();setTimeout(()=>URL.revokeObjectURL(a.href),1000);
  });
})();
