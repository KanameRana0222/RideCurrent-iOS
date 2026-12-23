import SwiftUI

@main
struct RideCurrentApp: App {
    @StateObject private var bluetooth = Bluetooth()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            TabView {
                VehicleView().tabItem { Label("车辆信息", systemImage: "scooter") }
                AdjustView().tabItem { Label("功能调整", systemImage: "slider.horizontal.3") }
                SettingsView().tabItem { Label("设置", systemImage: "gearshape") }
            }
            .tint(.accentColor)
            .environmentObject(bluetooth)
            .onChange(of: phase) { state in
                if state == .background {
                    bluetooth.stopScan()
                    bluetooth.session?.close("应用进入后台，已断开连接")
                }
            }
        }
    }
}

private struct StatusView: View {
    @EnvironmentObject var ble: Bluetooth
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(ble.session?.name ?? "闪骑调校", systemImage: "bolt.fill")
                .font(.headline).foregroundStyle(Color.accentColor)
            HStack {
                if ble.scanning || ble.session?.ready == false { ProgressView().controlSize(.small) }
                Text(ble.status).font(.subheadline)
            }
        }.padding(.vertical, 6)
    }
}

private struct VehicleView: View {
    @EnvironmentObject var ble: Bluetooth
    @State private var editKey = false
    var body: some View {
        NavigationStack {
            List {
                Section { StatusView() }
                if let session = ble.session {
                    Section {
                        HStack(alignment: .firstTextBaseline) {
                            Text("电流上限")
                            Spacer()
                            Text(Field.current.describe(session.amps)).font(.largeTitle.bold()).monospacedDigit()
                        }
                        Button("重新读取") { session.refresh() }.disabled(!session.ready)
                        Button("断开连接", role: .destructive) { session.close() }
                    }
                    Readings(info: session.info)
                } else {
                    Section {
                        Button { ble.scanning ? ble.stopScan() : ble.scan() } label: {
                            Label(ble.scanning ? "停止扫描" : "扫描车辆", systemImage: "antenna.radiowaves.left.and.right")
                        }
                        Button(ble.key == nil ? "使用自定义密钥" : "已设置密钥 · 编辑或清除") { editKey = true }
                    } footer: {
                        Text("首次配对请等待提示后按车端配对键。操作期间请保持应用在前台。")
                    }
                    if !ble.candidates.isEmpty {
                        Section("核对序列号后连接") {
                            ForEach(ble.candidates) { item in
                                Button { ble.connect(item) } label: {
                                    LabeledContent(item.name, value: "\(item.rssi) dBm")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("车辆信息")
            .sheet(isPresented: $editKey) { KeyEditor() }
        }
    }
}

private struct KeyEditor: View {
    @EnvironmentObject var ble: Bluetooth
    @Environment(\.dismiss) var dismiss
    @State private var text = ""
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("32 或 64 位十六进制字符", text: $text)
                        .autocorrectionDisabled()
                    Button("使用密钥") {
                        ble.key = parseKey(text)
                        dismiss()
                    }.disabled(parseKey(text) == nil)
                    Button("清除密钥", role: .destructive) { ble.key = nil; dismiss() }
                } footer: { Text("密钥仅在内存中保留。清除后使用车端按键配对。") }
            }
            .navigationTitle("自定义配对密钥")
            .toolbar { Button("取消") { dismiss() } }
        }
    }
}

private struct Readings: View {
    let info: VehicleInfo
    var body: some View {
        Section("仪表与计量") {
            ForEach([Field.dis,.profile,.soc,.battery,.volts,.core,.remain,.energy], id: \.self) { field in
                LabeledContent(field.label, value: field.describe(info[field]))
            }
            LabeledContent("推算电压（参考）", value: info.estimated.map { "\($0) V" } ?? "—")
            LabeledContent("校验模式", value: info.mode ?? "未知")
        }
        Section("固件信息") {
            ForEach([Field.dash,.color,.center,.meter], id: \.self) { field in
                LabeledContent(field.label, value: field.describe(info[field]))
            }
            NavigationLink("只读诊断") {
                List {
                    Section("寄存器原始值") {
                        ForEach(Field.basic, id: \.self) { field in
                            LabeledContent(field.label, value: info[field].map { String(format: "0x%04X", $0) } ?? "—")
                        }
                    }
                    Section("容量兼容扫描 · 至少两次一致") {
                        ForEach(Field.scan, id: \.self) { field in
                            LabeledContent(field.label, value: info.scanned[field].map(String.init) ?? "—")
                        }
                    }
                }.navigationTitle("只读诊断")
            }
        }
    }
}

private struct AdjustView: View {
    @EnvironmentObject var ble: Bluetooth
    var body: some View {
        NavigationStack {
            List {
                Section { StatusView() }
                if let session = ble.session, session.ready {
                    Controls(session: session, originals: ble.originals)
                        .id(ObjectIdentifier(session))
                } else {
                    Text("请在「车辆信息」连接车辆，等待读取完成。")
                }
            }.navigationTitle("功能调整")
        }
    }
}

private struct Controls: View {
    let session: Session
    let originals: [Field:Int]
    @State private var amps: Int
    @State private var dash: Int
    @State private var profile: Int
    @State private var pending: Change?
    @State private var confirming = false

    init(session: Session, originals: [Field:Int]) {
        self.session = session
        self.originals = originals
        _amps = State(initialValue: min(85, max(40, session.amps ?? 40)))
        _dash = State(initialValue: session.info[.dis] ?? 1)
        _profile = State(initialValue: session.info[.profile] ?? 0)
    }

    private func submit(_ field: Field, _ target: Int, _ title: String) -> some View {
        let change = Change(field: field, target: target)
        return Button(title) {
            pending = change
            confirming = true
        }.disabled(!change.allowed(session.name, session.info, session.amps))
    }

    private func warning(_ change: Change) -> String {
        let field = change.field
        let old = field == .current ? session.amps : session.info[field]
        let risk: String
        switch field {
        case .current: risk = "电流不备份，请记录原值。超出额定限制可能导致过热、设备损坏或人身伤害。"
        case .dis: risk = "设置可能断电保持。配置错误可能损坏模块或导致车辆无法启动。"
        default: risk = "请核对电池规格。错误档位会影响电量显示，断电后档位可能恢复。"
        }
        return "\(session.name)\n\(field.describe(old)) → \(field.describe(change.target))\n\(risk)\n请保持车辆停稳，等待回读完成。"
    }

    var body: some View {
        Group {
            Section {
                LabeledContent("当前上限", value: Field.current.describe(session.amps))
                Stepper("目标 \(amps) A", value: $amps, in: Field.range)
                Slider(value: Binding(get: { Double(amps) }, set: { amps = Int($0.rounded()) }), in: 40...85, step: 1)
                submit(.current, amps, "应用设置")
            } header: { Text("控制器调整") } footer: {
                Text("40–85 A 是界面范围。请记录原值，并遵守车辆、电池和控制器的额定限制。")
            }.disabled(session.amps == nil)
            ForEach(Field.writable, id: \.self) { field in
                Section(field.label) {
                    LabeledContent("当前", value: field.describe(session.info[field]))
                    if let reason = session.info.blocked(session.name, field) {
                        Text(reason).foregroundStyle(.secondary)
                    } else if field == .dis {
                        Picker("目标电压", selection: $dash) {
                            ForEach(1...3, id: \.self) { i in
                                Text("\(Field.voltages[i-1]) V").tag((dash & 0xf0) | i)
                            }
                        }
                        submit(.dis, dash, "写入仪表电压")
                    } else {
                        Picker("目标电压", selection: Binding(get: { profile & 15 }, set: { profile = (profile & 0xf0) | $0 })) {
                            ForEach(0..<3, id: \.self) { i in Text("\(Field.voltages[i]) V").tag(i) }
                        }
                        Picker("容量档", selection: $profile) {
                            ForEach(0..<16, id: \.self) { i in
                                let value = i * 16 + (profile & 15)
                                Text(Field.profile.describe(value)).tag(value)
                            }
                        }
                        submit(.profile, profile, "写入计量档位")
                    }
                    if let raw = originals[field], Change(field: field, target: raw).allowed(session.name, session.info, session.amps) {
                        submit(field, raw, "恢复原值 · \(field.describe(raw))")
                    }
                }
            }
        }
        .alert("确认写入\(pending?.field.label ?? "")？", isPresented: $confirming, presenting: pending) { change in
            Button("取消", role: .cancel) {}
            Button("确认写入", role: .destructive) { session.apply(change) }
        } message: { Text(warning($0)) }
    }
}

private struct SettingsView: View {
    var body: some View {
        NavigationStack {
            List {
                Section("闪骑调校 · RideCurrent") {
                    Text("面向 M5、M3、MZ330 闪骑。车型和固件兼容性待实车验证。仅通过本地蓝牙通信。")
                    Text("仪表和计量首次可识别的配置按车保存在本机。卸载会删除备份，不会恢复车辆设置。")
                }
                Section("免责声明") {
                    Text("仅供学习研究，限本人所有或获授权车辆，禁止商业及违法使用。请遵守当地法规，安装后 24 小时内卸载并删除安装包。")
                    Text("错误配置可能导致过热、车辆损坏或人身伤害。项目按现状提供，请自行评估风险。")
                }
                Section("开源致谢") {
                    Link("BFGCalibration", destination: URL(string: "https://github.com/NYK555/BFGCalibration")!)
                    Link("Ninebot-BFG-Calibration", destination: URL(string: "https://github.com/sunce66666666/Ninebot-BFG-Calibration")!)
                    Link("Material Icons · Apache 2.0", destination: URL(string: "https://github.com/google/material-design-icons")!)
                }
            }.navigationTitle("设置")
        }
    }
}
