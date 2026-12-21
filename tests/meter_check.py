from privacy_check import FIXTURE
from pathlib import Path
from tempfile import TemporaryDirectory
import os, subprocess
src=Path(__file__).resolve().parents[1]/'main.swift'
body=src.read_text().split('\n// --export-csv <path>:')[0]
fixture=FIXTURE.replace('    let plain = app.dashboardStatsJSON()',r'''
    precondition(WorkspaceInsights.root.path.hasPrefix(testDir.path))
    try! FileManager.default.createDirectory(at:WorkspaceInsights.root,withIntermediateDirectories:true)
    let input = #"[{"app":"TestAgent","repository":"secret/repo","model":"PrivateModel","local":true,"tokens":4000,"seconds":20},{"app":"BadRow","model":"x","local":false,"tokens":-1,"seconds":1}]"#
    try! Data(input.utf8).write(to:WorkspaceInsights.root.appendingPathComponent("meters-v4.json"))
    let plain = app.dashboardStatsJSON()
    check(plain.contains("TestAgent") && plain.contains("PrivateModel") && !plain.contains("secret/repo") && !plain.contains("BadRow"),"meter filtering")
    let parsed = try! JSONSerialization.jsonObject(with:Data(plain.utf8)) as! [String:Any]
    check((parsed["meters"] as! [[String:Any]])[0]["speed"] as? Double == 200,"speed")
''').replace('    let stats = app.dashboardStatsJSON()',r'''
    let stats = app.dashboardStatsJSON()
    check(!stats.contains("TestAgent") && !stats.contains("PrivateModel"),"meter privacy")
''')
with TemporaryDirectory() as td:
    path=Path(td)/'main.swift'
    path.write_text(body+'\n'+fixture)
    subprocess.run(['swiftc','-swift-version','5',str(path),'-o',td+'/meter'],check=True)
    subprocess.run([td+'/meter',td,'--once'],env=dict(os.environ,TOKENBURN_HOME=td),check=True)
    print('PASS custom meters, speed, rejection and privacy')
