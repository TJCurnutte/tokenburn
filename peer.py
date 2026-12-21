"""Optional pull of an already paired Mac's opt-in monthly report. Never starts automatically."""
import argparse, datetime, json, math, re, subprocess, time, os, tempfile
from pathlib import Path

def pull(host,run=subprocess.run):
    if not re.fullmatch(r'(?:[a-zA-Z0-9_][a-zA-Z0-9_.-]*@)?[a-zA-Z0-9][a-zA-Z0-9.-]{0,252}',host):
        raise ValueError("Invalid host")
    month=datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m')
    cmd=['/usr/bin/ssh','-F','/dev/null','-T','-oBatchMode=yes','-oStrictHostKeyChecking=yes',
         '-oUpdateHostKeys=no','-oForwardAgent=no','-oClearAllForwardings=yes','-oConnectTimeout=5',
         host,'head -c 2049 "$HOME/Library/Application Support/TokenBurn/Reports/'+month+'.json"']
    raw=run(cmd,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,timeout=10,check=True).stdout
    if len(raw)>2048:
        raise ValueError("Oversize report")
    d=json.loads(raw)
    if d['month']!=month or any(type(d[k]) not in (int,float) or not 0<=d[k]<1e15 for k in ('updated','apiUSD','tokens')):
        raise ValueError("Invalid report")
    at=(d['updated']+978307200)*1000
    if not -60000<=time.time()*1000-at<=900000:
        raise ValueError("Stale report")
    return dict(version=4,at=at,period='1 Month',tokens=d['tokens'],spend=d['apiUSD'])

if __name__=='__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('host')
    parser.add_argument('output',type=Path)
    parser.add_argument('--watch',action='store_true')
    args=parser.parse_args()
    if args.output.exists() or args.output.is_symlink():
        parser.error("Choose an unused destination")
    while True:
        result=pull(args.host)
        with tempfile.NamedTemporaryFile(dir=args.output.parent,mode='w',delete=False) as f:
            json.dump(result,f)
        os.replace(f.name,args.output)
        if not args.watch:
            break
        time.sleep(300)
