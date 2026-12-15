"""Native integration check. Only a private test home and loopback fixture are used."""
import http.server
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[1]
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        assert self.headers["Authorization"] == "Bearer fixture"
        assert self.path == "/key/info"
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'{"info":{"spend":5,"max_budget":10}}')

fixture = r"""
extension AppDelegate {
    func testWorkspace() {
        let monitor = insights
        monitor.load()
        let start = Date()
        for i in 0..<26 {
            monitor.observe(["test":i<21 ? 10: 100],now:start.addingTimeInterval(Double(i*5)))
        }
        precondition(monitor.warnings.count == 1)
        monitor.observe([:],now:start.addingTimeInterval(140))
        precondition(monitor.warnings.isEmpty)
        precondition(!WorkspaceInsights.valid("../foreign"))
        let ledger = SubscriptionLedger.shared
        ledger.setEnabled(true)
        ledger.setCatalogSubscription(id:"claude",tierLabel:"Annual",monthlyUSD:240/12)
        let stamp = HistoryStore.dayKey.string(from:start)
        var today = DayRec(tokens:100,completion:40,spend:5,requests:2)
        today.bySource = ["agent":SourceTotals(t:1e6,s:0)]
        history.applyLoaded([stamp:today])
        monitor.refresh(history:history,online:true,now:start)
        let deadline = Date().addingTimeInterval(5)
        while (monitor.team.isEmpty || monitor.gateways["lab"] != "$5.00 of $10.00") && Date() < deadline {
            RunLoop.current.run(until:Date().addingTimeInterval(0.05))
        }
        precondition(monitor.gateways["lab"] == "$5.00 of $10.00")
        precondition(monitor.gateways["bad"]!.hasPrefix("Unavailable"))
        precondition(monitor.team["Reported total"] == "$25.00 of $100.00")
        precondition(monitor.team["missing"] == "No current report")
        let report = WorkspaceInsights.root.appendingPathComponent("Reports/"+String(stamp.prefix(7))+".json")
        precondition(FileManager.default.fileExists(atPath:report.path))
        let str = dashboardStatsJSON()
        let payload = try! JSONSerialization.jsonObject(with:Data(str.utf8)) as! [String:Any]
        let info = payload["insights"] as! [String:Any]
        let m = history.currentCalendarMonthSpend()
        precondition(abs((info["forecast"] as! Double) - 20 - 5*Double(m.daysInMonth)/Double(m.daysElapsed)) < 0.001)
        precondition(str.contains("estimated ROI") && !str.contains("fixture"))
        print("PASS: spikes, recovery, gateways, invalid URL, privacy, monthly reports, team deduplication, forecast and plan ROI")
    }
}
_ = NSApplication.shared
NSApp.setActivationPolicy(.prohibited)
AppDelegate().testWorkspace()
"""
with tempfile.TemporaryDirectory() as tmp, http.server.HTTPServer(("127.0.0.1",0), Handler) as server:
    threading.Thread(target=server.serve_forever,daemon=True).start()
    root = Path(tmp)
    support = root / "Library/Application Support/TokenBurn"
    support.mkdir(parents=True)
    (root/"team.json").write_text(json.dumps(dict(devices=["test","test","missing"],budgetUSD=100)))
    (support/"insights.json").write_text(json.dumps(dict(
        device="test",sharedFolder=tmp,reports=True,
        plans={"Claude / Claude Code":dict(source="agent",equivalentPerMillion=4)},
        gateways=[dict(name="lab",url=f"http://127.0.0.1:{server.server_port}",keyVariable="TOKENBURN_GATEWAY_TEST"),
                  dict(name="bad",url="http://invalid.invalid",keyVariable="TOKENBURN_GATEWAY_TEST")])))
    src=(ROOT/"main.swift").read_text().split("// --export-csv <path>:")[0]
    (root/"main.swift").write_text(src+fixture)
    subprocess.run(["swiftc","-swift-version","5","main.swift","-o","test"],cwd=root,check=True)
    subprocess.run(["./test"],cwd=root,check=True,env=dict(os.environ,TOKENBURN_HOME=tmp,
        TOKENBURN_GATEWAY_TEST="fixture",TOKENBURN_DEFAULTS_SUITE="tb.insights."+str(os.getpid())))
