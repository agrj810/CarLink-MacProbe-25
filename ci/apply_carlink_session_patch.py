from pathlib import Path

p = Path("App/ReceiverViewController.swift")
s = p.read_text()

old1 = '''        let requiresWiFiCredentials = needsNetworkDetails
        guard !requiresWiFiCredentials || openNetworkSwitch.isOn || !(passwordField.text ?? "").isEmpty else {
            stopVehicleProjection()
            statusLabel.text = CWL("请输入 Wi-Fi 密码；开放网络请选择“无密码”。")
            revealSettings(wifi: true); return
        }
        let password = !requiresWiFiCredentials || openNetworkSwitch.isOn ? "" : (passwordField.text ?? "")'''
new1 = '''        let carLinkHandoff = outputMode == .carLinkDirect && manualCarLinkAddress.isEmpty ? pendingCarLinkHandoff : nil
        let requiresWiFiCredentials = needsNetworkDetails && carLinkHandoff == nil
        guard !requiresWiFiCredentials || openNetworkSwitch.isOn || !(passwordField.text ?? "").isEmpty else {
            stopVehicleProjection()
            statusLabel.text = CWL("请输入 Wi-Fi 密码；开放网络请选择“无密码”。")
            revealSettings(wifi: true); return
        }
        let password = carLinkHandoff.map(\\.psk) ?? (!requiresWiFiCredentials || openNetworkSwitch.isOn ? "" : (passwordField.text ?? ""))'''

old2 = '''        if outputMode == .carLinkDirect {
            config.carLinkHeadUnitAddress = manualCarLinkAddress.isEmpty ? nil : manualCarLinkAddress
            config.carLinkPairingCode = carLinkPairingCode
            config.carLinkHandoff = manualCarLinkAddress.isEmpty ? pendingCarLinkHandoff : nil
        }'''
new2 = '''        if outputMode == .carLinkDirect {
            config.carLinkHeadUnitAddress = manualCarLinkAddress.isEmpty ? nil : manualCarLinkAddress
            config.carLinkPairingCode = carLinkPairingCode
            config.carLinkHandoff = manualCarLinkAddress.isEmpty ? pendingCarLinkHandoff : nil
            if let handoff = config.carLinkHandoff {
                config.ssid = handoff.ssid
                config.password = handoff.psk
                if let channel = handoff.channel, (1...196).contains(channel) {
                    config.wifiChannel = UInt8(channel)
                }
            }
        }'''

old3 = '''    private func saveSettings(_ config: ReceiverConfiguration) -> Bool {
        let saveWiFi = needsNetworkDetails'''
new3 = '''    private func saveSettings(_ config: ReceiverConfiguration) -> Bool {
        let saveWiFi = needsNetworkDetails && config.carLinkHandoff == nil'''

for old, new in ((old1, new1), (old2, new2), (old3, new3)):
    if new in s:
        continue
    if old not in s:
        raise SystemExit("patch anchor not found:\n" + old[:120])
    s = s.replace(old, new, 1)

p.write_text(s)
print("CarLink handoff session patch applied")
