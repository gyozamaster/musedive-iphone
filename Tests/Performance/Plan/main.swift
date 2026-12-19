import Foundation

let plan = try PlanText.parse("ADVPILOT 1; OPEN Settings | 設定; TAP Battery | バッテリー; SEE Low Power Mode | View All Battery Usage; END")
for name in ["normal", "retry", "scroll", "deep", "retry+scroll"] {
    let phone = SimPhone(showing: .app(.chat))
    if name.contains("retry") { phone.faults.shortHomeStrokes = 1 }
    if name.contains("scroll") { phone.settings.pages["Settings"]?.rows.swapAt(5, 14) }
    if name == "deep" { phone.settings.path = ["Settings", "General", "About"] }
    let executor = PlanExecutor(hands: phone, eyes: phone, clock: phone, calibration: SimPhone.calibration,
                                policy: SafetyPolicy(allowTyping: false))
    executor.onStep = { phone.step = $0 }
    let began = phone.now
    let report = await executor.run(plan, deadline: began + 150)
    precondition(report.outcome == .verified && phone.settings.path == ["Settings", "Battery"])
    print(name, String(format: "%.2f", phone.now - began))
}
