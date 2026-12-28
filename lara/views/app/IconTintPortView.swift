import SwiftUI
import Darwin
import Foundation
import Combine
import Dispatch

final class IconTintPortModel: ObservableObject {
    let mgr = laramgr.shared
    @Published var prepared = false
    @Published var rcBusy = false
    @Published var rcReady = false
    @Published var rcStatus = "RemoteCall not initialized"
    @Published var busy = false
    @Published var busyText = ""
    @Published var isStarted = false
    @Published var applied = false
    @Published var status = "Init KRW → Init RemoteCall → Start IconTint."
    @Published var color = Color(red: 0.35, green: 0.55, blue: 1.0)
    @Published var alertTitle: String?
    @Published var alertMessage: String?

    private var preparedOnce = false
    private var engine: IconTintPortEngine?
    private var syncTimer: DispatchSourceTimer?
    private let portQueue = DispatchQueue(label: "icontint.port.queue", qos: .userInitiated)

    private func startSyncTimer() {
        stopSyncTimer()
        let timer = DispatchSource.makeTimerSource(queue: portQueue)
        timer.schedule(deadline: .now() + 0.4, repeating: 0.6)
        timer.setEventHandler { [weak self] in
            guard let self, let eng = self.engine, eng.applied else { return }
            eng.syncVisibleIcons()
        }
        timer.resume()
        syncTimer = timer
    }

    private func stopSyncTimer() {
        syncTimer?.cancel()
        syncTimer = nil
    }

    private static func sysctlString(_ name: String) -> String {
        var size: size_t = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "?" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return "?" }
        return String(cString: bytes)
    }

    var targetLine: String {
        "\(Self.sysctlString("hw.machine")) / \(Self.sysctlString("kern.osversion"))"
    }

    private func presentAlert(title: String, message: String) {
        alertTitle = title
        alertMessage = message
    }

    private func rgba(_ color: Color) -> (Double, Double, Double, Double) {
        let ui = UIColor(color)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        if ui.getRed(&r, green: &g, blue: &b, alpha: &a) {
            return (Double(r), Double(g), Double(b), Double(a))
        }
        var w: CGFloat = 0
        if ui.getWhite(&w, alpha: &a) {
            return (Double(w), Double(w), Double(w), Double(a))
        }
        return (0.35, 0.55, 1.0, 1.0)
    }

    func prepareIfNeeded() {
        guard !preparedOnce else { return }
        preparedOnce = true
        let machine = Self.sysctlString("hw.machine")
        let build = Self.sysctlString("kern.osversion")
        print("[icontint-port] === IconTint Port (iPhone15,4 / 24B119) ===")
        print("[icontint-port] target machine=\(machine) build=\(build)")
        _ = RemoteProfileUpdater.shared.ensureProfileForStartup()
        offsets_init()
        init_offsets()
        mgr.hasOffsets = true
        prepared = lara_profile_ready()
        print("[icontint-port] profile ready=\(prepared ? 1 : 0)")
    }

    func initKRW() {
        guard !mgr.dsrunning, !mgr.dsready else { return }
        guard prepared else {
            mgr.logmsg("[icontint-port] profile not ready")
            return
        }
        UIApplication.shared.isIdleTimerDisabled = true
        mgr.logmsg("=== IconTint Port: Init KRW ===")
        mgr.run { success in
            UIApplication.shared.isIdleTimerDisabled = false
            print("[icontint-port] krw init success=\(success ? 1 : 0) dsready=\(self.mgr.dsready ? 1 : 0)")
        }
    }

    func initRemoteCall() {
        guard mgr.dsready, !rcBusy, !mgr.rcready, !mgr.rcrunning else { return }
        rcBusy = true
        rcReady = false
        rcStatus = "Initializing RemoteCall on SpringBoard..."
        mgr.logmsg("=== IconTint Port: RemoteCall SpringBoard ===")
        mgr.rcinit(process: "SpringBoard", migbypass: false) { ok in
            self.rcBusy = false
            if ok {
                self.rcReady = true
                self.rcStatus = "RemoteCall ready on SpringBoard"
                self.mgr.logmsg("[icontint-port] RemoteCall SpringBoard ready")
            } else {
                self.rcReady = false
                var err = "unknown"
                if let e = self.mgr.rcLastError, !e.isEmpty { err = e }
                else if let e = RemoteCall.lastInitError(), !e.isEmpty { err = e }
                self.rcStatus = "RemoteCall init failed: \(err)"
                self.mgr.logmsg("[icontint-port] RemoteCall SpringBoard init failed: \(err)")
            }
        }
    }

    func start() {
        guard mgr.dsready, rcReady, !busy, !isStarted, let proc = mgr.sbProc else { return }
        busy = true
        busyText = "Поиск нативного icon style в SpringBoard..."
        status = "Подготовка IconTint..."
        portQueue.async { [weak self] in
            guard let self else { return }
            let eng = IconTintPortEngine(remoteCall: proc)
            if let errMsg = eng.start() {
                let msg = errMsg.isEmpty ? "unknown error" : errMsg
                DispatchQueue.main.async {
                    self.busy = false
                    self.busyText = ""
                    self.status = "Ошибка запуска: \(msg)"
                    self.presentAlert(title: "IconTint не запущен", message: msg)
                }
                return
            }
            self.engine = eng
            print("[icontint-port] engine started")
            self.mgr.logmsg("[icontint-port] engine started; choose color and Apply")
            DispatchQueue.main.async {
                self.busy = false
                self.busyText = ""
                self.isStarted = true
                self.applied = false
                self.status = "Готово. Выбери цвет и нажми Apply Tint Color."
            }
        }
    }

    func applyColor() {
        guard isStarted, !busy else { return }
        let comps = rgba(color)
        busy = true
        busyText = "Применяю цвет иконок..."
        status = String(format: "Применяю tint RGB(%.2f, %.2f, %.2f)...", comps.0, comps.1, comps.2)
        portQueue.async { [weak self] in
            guard let self, let eng = self.engine else { return }
            let err = eng.applyTint(red: comps.0, green: comps.1, blue: comps.2, alpha: comps.3)
            let msg = err ?? ""
            if !msg.isEmpty {
                self.mgr.logmsg("[icontint-port] apply error: \(msg)")
            } else {
                self.mgr.logmsg(String(format: "[icontint-port] applied tint RGB(%.2f, %.2f, %.2f)", comps.0, comps.1, comps.2))
            }
            DispatchQueue.main.async {
                self.busy = false
                self.busyText = ""
                if msg.isEmpty {
                    self.applied = true
                    self.status = "Цвет применён нативно через per-icon override (iOS 27)."
                    self.startSyncTimer()
                } else {
                    self.status = "Ошибка применения: \(msg)"
                    self.presentAlert(title: "Не удалось применить цвет", message: msg)
                }
            }
        }
    }

    func restore() {
        guard isStarted, !busy else { return }
        stopSyncTimer()
        busy = true
        busyText = "Возвращаю исходный стиль иконок..."
        portQueue.async { [weak self] in
            guard let self, let eng = self.engine else { return }
            let err = eng.restoreOriginal()
            let msg = err ?? ""
            if !msg.isEmpty { self.mgr.logmsg("[icontint-port] restore error: \(msg)") }
            DispatchQueue.main.async {
                self.busy = false
                self.busyText = ""
                if msg.isEmpty {
                    self.applied = false
                    self.status = "Исходный стиль иконок восстановлен."
                } else {
                    self.status = "Ошибка восстановления: \(msg)"
                    self.presentAlert(title: "Не удалось восстановить стиль", message: msg)
                }
            }
        }
    }

    func stop() {
        guard isStarted, !busy else { return }
        stopSyncTimer()
        busy = true
        busyText = "Остановка IconTint..."
        portQueue.async { [weak self] in
            guard let self else { return }
            self.engine?.stop()
            self.engine = nil
            DispatchQueue.main.async {
                self.isStarted = false
                self.applied = false
                self.busy = false
                self.busyText = ""
                self.status = "IconTint остановлен; исходный стиль восстановлен."
            }
        }
    }

    func cleanupAll() {
        guard !isStarted, engine == nil else {
            presentAlert(title: "Сначала Stop", message: "Нажми Stop IconTint перед Destroy / Cleanup.")
            return
        }
        guard mgr.dsready || mgr.rcready || mgr.dsrunning || mgr.rcrunning else { return }
        rcBusy = false
        rcReady = false
        mgr.teardownForLifecycle(reason: "manual", reinitAfter: false)
        rcStatus = "Destroyed / cleaned up"
        status = "RemoteCall/KRW cleaned up."
    }
}

struct IconTintPortView: View {
    @StateObject private var model = IconTintPortModel()
    @ObservedObject private var logger = globallogger

    private var logText: String {
        let lines = logger.logs.suffix(160)
        return lines.isEmpty ? "(лог пуст)" : lines.joined(separator: "\n")
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Target") {
                    Text(model.targetLine)
                        .font(.system(.body, design: .monospaced))
                    Text("Profile: \(model.prepared ? "ready" : "not ready")")
                        .font(.footnote)
                        .foregroundColor(model.prepared ? .green : .orange)
                }

                Section("1. Exploit / RemoteCall") {
                    Button("Init KRW") { model.initKRW() }
                        .disabled(model.mgr.dsrunning || model.mgr.dsready || model.busy)
                    if model.mgr.dsrunning {
                        HStack { ProgressView(); Text(model.mgr.dsstatus.isEmpty ? "Running..." : model.mgr.dsstatus) }
                    }
                    if model.mgr.dsready {
                        Text(String(format: "KRW ready. base=0x%llx slide=0x%llx", model.mgr.kernbase, model.mgr.kernslide))
                            .font(.caption).foregroundColor(.green)
                    } else if model.mgr.dsfailed {
                        Text(model.mgr.dsstatus.isEmpty ? "KRW failed" : model.mgr.dsstatus)
                            .font(.caption).foregroundColor(.red)
                    }
                    Button {
                        model.initRemoteCall()
                    } label: {
                        HStack(spacing: 8) {
                            if model.rcBusy { ProgressView() }
                            Text("Init RemoteCall on SpringBoard")
                        }
                    }
                    .disabled(!model.mgr.dsready || model.rcBusy || model.mgr.rcready || model.mgr.rcrunning)
                    Text(model.rcStatus)
                        .font(.footnote)
                        .foregroundColor(model.rcReady ? .green : .secondary)
                        .textSelection(.enabled)
                }

                Section {
                    Button {
                        model.start()
                    } label: {
                        HStack(spacing: 8) {
                            if model.busy && !model.isStarted { ProgressView() }
                            Text("Start IconTint")
                        }
                    }
                    .disabled(!model.rcReady || model.busy || model.isStarted)

                    ColorPicker("Цвет иконок", selection: $model.color, supportsOpacity: false)
                        .disabled(!model.isStarted)

                    Button {
                        model.applyColor()
                    } label: {
                        HStack(spacing: 8) {
                            if model.busy && model.isStarted { ProgressView() }
                            Text("Apply Tint Color")
                        }
                    }
                    .disabled(!model.isStarted || model.busy)

                    Button("Restore Original Style") { model.restore() }
                        .disabled(!model.isStarted || model.busy || !model.applied)

                    Button("Stop IconTint", role: .destructive) { model.stop() }
                        .disabled(!model.isStarted || model.busy)

                    Button("Destroy / Cleanup", role: .destructive) { model.cleanupAll() }
                        .disabled(!(model.mgr.dsready || model.mgr.rcready || model.mgr.dsrunning || model.mgr.rcrunning) || model.busy || model.isStarted)

                    Text(model.status)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                } header: {
                    Text("2. IconTint (нативный tint)")
                } footer: {
                    Text("Использует нативные классы iOS 27: SBHIconImageAppearance.tintedLightAppearanceWithTintColor: + SBHIconImageStyleConfiguration.styleConfigurationWithIconImageAppearance: и per-icon override на SBIconView/SBIconImageView (без изменения глобального стиля SpringBoard). Start → выбери цвет → Apply. Restore/Stop возвращают исходный вид.")
                }

                Section("Lara Log (last 160 lines)") {
                    ScrollView {
                        Text(logText)
                            .font(.system(size: 10, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(minHeight: 180)
                }
            }
            .navigationTitle("IconTint Port")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { model.prepareIfNeeded() }
            .alert(model.alertTitle ?? "IconTint Port", isPresented: Binding(
                get: { model.alertMessage != nil },
                set: { if !$0 { model.alertMessage = nil; model.alertTitle = nil } }
            )) {
                Button("OK", role: .cancel) { model.alertMessage = nil; model.alertTitle = nil }
            } message: {
                Text(model.alertMessage ?? "")
            }
        }
    }
}
