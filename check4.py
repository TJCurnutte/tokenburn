from tokenburn import snapshot,handle
from peer import pull
import tempfile, json, time, datetime, pathlib, types
month=datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m')
def fake(cmd,**kw):
    assert '-oStrictHostKeyChecking=yes' in cmd and '-oBatchMode=yes' in cmd
    assert kw['timeout']==10
    return types.SimpleNamespace(stdout=json.dumps(dict(device='hidden',month=month,tokens=10,apiUSD=12,updated=time.time()-978307200)).encode())
with tempfile.TemporaryDirectory() as td:
    p=pathlib.Path(td)/'data.json'
    data=pull('mini.local',fake)
    p.write_text(json.dumps(dict(data,secret='hidden')))
    assert snapshot(p)==data
    for method in ['initialize','tools/list','tools/call']:
        res=handle(dict(method=method,id=1,params=dict(name='usage_snapshot')),p)
        assert 'result' in res and 'hidden' not in str(res)
    assert 'error' in handle(dict(id=3,method='tools/call',params=dict(name='usage_snapshot',arguments=dict(path='foo'))),p)
    for bad in ['-oControlPath=x','a b','b;ls','host@-test']:
        try:pull(bad,fake)
        except ValueError:continue
        raise AssertionError()
    for bad in [dict(at=1e14),dict(tokens=-1),dict(tokens=True),dict(spend=float('inf')),dict(period='x')]:
        p.write_text(json.dumps(dict(data,**bad)))
        try:snapshot(p)
        except ValueError:continue
        raise AssertionError()
    print('PASS offline snapshot, MCP, mock SSH pull and rejection tests')
