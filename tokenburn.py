"""Read-only TokenBurn 4 snapshot API and MCP stdio server. No network."""
import argparse, json, math, sys, time
from pathlib import Path

def snapshot(path):
    with Path(path).open('rb') as f:
        raw=f.read(2049)
    if len(raw)>2048:
        raise ValueError("oversize")
    s=json.loads(raw)
    if not isinstance(s,dict) or s.get('version')!=4 or s.get('period') not in ('1 Day','1 Week','1 Month','1 Year','All Time'):
        raise ValueError("invalid snapshot")
    for k in ('at','tokens','spend'):
        x=s.get(k)
        if type(x) not in (float,int) or not 0<=x<1e15 or not math.isfinite(x):
            raise ValueError("invalid metric")
    if s['at']>time.time()*1000+60000:
        raise ValueError("invalid time")
    return {k:s[k] for k in ('version','period','at','tokens','spend')}

def handle(req,path):
    mid=req.get('id')
    out={'jsonrpc':'2.0','id':mid}
    method=req.get('method')
    if 'id' not in req:
        return
    p=req.get('params') or {}
    if method=='initialize':
        versions=('2025-06-18','2025-03-26','2024-11-05')
        result={'protocolVersion':p.get('protocolVersion') if p.get('protocolVersion') in versions else versions[0],
                'capabilities':{'tools':{}},'serverInfo':{'name':'TokenBurn','version':'4.0.0'}}
    elif method=='ping':
        result={}
    elif method=='tools/list':
        result={'tools':[{'name':'usage_snapshot','description':'Read the selected offline TokenBurn totals. at is epoch milliseconds, spend is USD.',
          'inputSchema':{'type':'object','properties':{},'additionalProperties':False}}]}
    elif method=='tools/call' and p.get('name')=='usage_snapshot' and p.get('arguments',{})=={}:
        try:
            result={'content':[{'type':'text','text':json.dumps(snapshot(path))}]}
        except (OSError,ValueError):
            result={'isError':True,'content':[{'type':'text','text':'Snapshot unavailable'}]}
    else:
        return dict(out,error={'code':-32602 if method=='tools/call' else -32601,'message':'Unsupported request'})
    return dict(out,result=result)

if __name__=='__main__':
    ap=argparse.ArgumentParser()
    ap.add_argument('file')
    ap.add_argument('--mcp',action='store_true')
    args=ap.parse_args()
    if not args.mcp:
        print(json.dumps(snapshot(args.file)))
    else:
        for line in sys.stdin:
            try:
                reply=handle(json.loads(line),args.file)
            except (AttributeError,ValueError,TypeError):
                reply={'jsonrpc':'2.0','id':None,'error':{'code':-32600,'message':'Invalid request'}}
            if reply is not None:
                print(json.dumps(reply),flush=True)
