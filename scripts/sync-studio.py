"""Embed the Mac dashboard with an offline sample adapter in the website."""
from pathlib import Path
import textwrap
root=Path(__file__).resolve().parents[1]
page=root/'site/index.html'
src=(root/'main.swift').read_text().split('static let dashboardHTML: String = #"""',1)[1].split('"""#',1)[0]
demo=(root/'scripts/studio-demo.js').read_text()
src=textwrap.dedent(src).strip().split('</script>',1)[0].replace('__TB_PRIVACY__','0').replace('__TB_CSRF__','sample')
src=src.replace('/api/icon?id=tokenburn','tokenburn-glass.png').replace('<small>4.0</small>','<small style="display:inline!important">Demo</small>')
a=src.index('function iconSrc(')
b=src.index('var data = null',a)
src=src[:a]+'function iconSrc(name,bid,id){return window.demoIcon(name,id)}\n  '+src[b:]
src=src.replace('<script>','<script>\n'+demo,1)
assert 'function studio(' in src and '</script>' not in src
src=src.replace('  poll(true);\n  setInterval(function () { poll(false); }, 3000);', '''  window.samplePeriod=()=>period;
  window.refreshDemo=()=>poll(false);
  window.openSample=i=>{navigate('traffic');openDetail('app',data.openApps[i].name)};
  poll(true);''')
assert 'window.refreshDemo' in src
s=page.read_text()
tag='<script type="text/plain" id="dashboard-source">'
a=s.index(tag)+len(tag)
b=s.index('</script>',a)
page.write_text(s[:a]+src+s[b:])
