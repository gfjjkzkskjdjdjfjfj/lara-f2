import SwiftUI
import Darwin
import Foundation
import Combine
import Dispatch

final class AniTimePortModel: ObservableObject {
    let mgr = laramgr.shared
    @Published var prepared = false
    @Published var rcBusy = false
    @Published var rcReady = false
    @Published var rcStatus = "RemoteCall not initialized"
    @Published var busy = false
    @Published var busyText = ""
    @Published var isStarted = false
    @Published var status = "Init KRW → Init RemoteCall → Start AniTime."
    @Published var lockSummary = "lockStatus: ?"
    @Published var keepaliveOn = false
    @Published var alertTitle: String?
    @Published var alertMessage: String?

    // Settings (applied on Start; Stop → change → Start again)
    @Published var style = "animated"
    @Published var clockSize = "normal"
    @Published var spacing = "tight"
    @Published var timeFormat = 0
    @Published var showSeconds = false
    @Published var hideDate = false

    private var preparedOnce = false
    private var engine: AniTimePortEngine?
    private var timer: DispatchSourceTimer?
    private let portQueue = DispatchQueue(label: "anitime.port.queue", qos: .userInitiated)
    private var keepaliveEnabledByPort = false
    private var lastReportedLocked: Bool?
    private var lastErrorText = ""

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

    private func updateLockSummary() {
        var locked: Int32 = 0
        var pass: Int32 = 0
        let ret = AniTimeProbeLockStatus(&locked, &pass)
        let eff = (locked != 0 || ret == 1) ? 1 : 0
        lockSummary = "lockStatus: locked=\(locked) passcode=\(pass) ret=\(ret) effective=\(eff)"
    }

    func prepareIfNeeded() {
        updateLockSummary()
        guard !preparedOnce else { return }
        preparedOnce = true
        let machine = Self.sysctlString("hw.machine")
        let build = Self.sysctlString("kern.osversion")
        print("[anitime-port] === AniTime port (iPhone15,4 / 24B119) ===")
        print("[anitime-port] target machine=\(machine) build=\(build)")
        _ = RemoteProfileUpdater.shared.ensureProfileForStartup()
        offsets_init()
        init_offsets()
        mgr.hasOffsets = true
        prepared = lara_profile_ready()
        print("[anitime-port] profile ready=\(prepared ? 1 : 0)")
    }

    func initKRW() {
        guard !mgr.dsrunning, !mgr.dsready else { return }
        guard prepared else {
            mgr.logmsg("[anitime-port] profile not ready")
            return
        }
        mgr.logmsg("=== AniTime Port: Init KRW ===")
        mgr.run { success in
            print("[anitime-port] krw init success=\(success ? 1 : 0) dsready=\(self.mgr.dsready ? 1 : 0)")
        }
    }

    func initRemoteCall() {
        guard mgr.dsready, !rcBusy, !mgr.rcready, !mgr.rcrunning else { return }
        rcBusy = true
        rcReady = false
        rcStatus = "Initializing RemoteCall on SpringBoard..."
        mgr.logmsg("=== AniTime Port: RemoteCall SpringBoard ===")
        mgr.rcinit(process: "SpringBoard", migbypass: false) { ok in
            self.rcBusy = false
            if ok {
                self.rcReady = true
                self.rcStatus = "RemoteCall ready on SpringBoard"
                self.mgr.logmsg("[anitime-port] RemoteCall SpringBoard ready")
            } else {
                self.rcReady = false
                var err = "unknown"
                if let e = self.mgr.rcLastError, !e.isEmpty { err = e }
                else if let e = RemoteCall.lastInitError(), !e.isEmpty { err = e }
                self.rcStatus = "RemoteCall init failed: \(err)"
                self.mgr.logmsg("[anitime-port] RemoteCall SpringBoard init failed: \(err)")
            }
        }
    }

    private static func makeFormatString(timeFormat: Int, showSeconds: Bool) -> String {
        let is24: Bool
        switch timeFormat {
        case 1: is24 = false
        case 2: is24 = true
        default:
            let f = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: Locale.current)
            is24 = !(f?.contains("a") ?? false)
        }
        if is24 { return showSeconds ? "HH:mm:ss" : "HH:mm" }
        return showSeconds ? "h:mm:ss" : "h:mm"
    }

    private static func timeString(format: String) -> String {
        let df = DateFormatter()
        df.locale = Locale.current
        df.dateFormat = format
        return df.string(from: Date())
    }

    private func presentAlert(title: String, message: String) {
        alertTitle = title
        alertMessage = message
    }

    func start() {
        guard mgr.dsready, rcReady, !busy, !isStarted, let proc = mgr.sbProc else { return }
        busy = true
        busyText = "Загрузка AniTime в SpringBoard..."
        status = "Подготовка: поиск локскрина и загрузка GIF..."
        if !kaenabled {
            toggleka()
            keepaliveEnabledByPort = true
        }
        keepaliveOn = kaenabled
        let engine = AniTimePortEngine(remoteCall: proc)
        engine.style = style
        engine.clockSize = clockSize
        engine.spacing = spacing
        engine.hideDate = hideDate
        self.engine = engine
        let formatString = Self.makeFormatString(timeFormat: timeFormat, showSeconds: showSeconds)
        let styleName = style
        let seconds = showSeconds
        let fmt = timeFormat

        portQueue.async { [weak self, weak engine] in
            guard let self, let engine else { return }
            if let errMsg = engine.start() {
                let msg = errMsg.isEmpty ? "unknown error" : errMsg
                DispatchQueue.main.async {
                    self.busy = false
                    self.busyText = ""
                    self.engine = nil
                    self.status = "Ошибка запуска: \(msg)"
                    self.presentAlert(title: "AniTime не запущен", message: msg)
                    if self.keepaliveEnabledByPort && kaenabled {
                        toggleka()
                        self.keepaliveOn = kaenabled
                    }
                    self.keepaliveEnabledByPort = false
                }
                return
            }
            print("[anitime-port] started style=\(styleName) format=\(fmt) seconds=\(seconds) fmt=\(formatString)")
            self.mgr.logmsg("[anitime-port] engine started; style=\(styleName), format=\(formatString)")
            DispatchQueue.main.async {
                self.busy = false
                self.busyText = ""
                self.isStarted = true
                self.status = "AniTime запущен. Заблокируй экран — часы должны появиться на локскрине."
            }
            self.startTimer(engine: engine, formatString: formatString)
        }
    }

    private func startTimer(engine: AniTimePortEngine, formatString: String) {
        let t = DispatchSource.makeTimerSource(queue: portQueue)
        t.schedule(deadline: .now() + 0.2, repeating: 0.25)
        t.setEventHandler { [weak self, weak engine] in
            guard let self, let engine else { return }
            var locked: Int32 = 0
            var pass: Int32 = 0
            let ret = AniTimeProbeLockStatus(&locked, &pass)
            let lockedNow = (locked != 0 || ret == 1)
            let ts = Self.timeString(format: formatString)
            if let errMsg = engine.updateLocked(lockedNow, timeString: ts) {
                let msg = errMsg.isEmpty ? "unknown error" : errMsg
                if msg != self.lastErrorText {
                    self.lastErrorText = msg
                    DispatchQueue.main.async {
                        self.status = "Ошибка обновления: \(msg)"
                        self.mgr.logmsg("[anitime-port] update error: \(msg)")
                    }
                }
            }
            if self.lastReportedLocked != lockedNow {
                self.lastReportedLocked = lockedNow
                DispatchQueue.main.async {
                    self.updateLockSummary()
                    self.status = lockedNow ? "Экран заблокирован — AniTime работает." : "Экран разблокирован — AniTime ждёт блокировки."
                }
            }
        }
        timer?.cancel()
        timer = t
        t.resume()
    }

    func stop() {
        guard isStarted || engine != nil, !busy else { return }
        busy = true
        busyText = "Остановка AniTime..."
        timer?.cancel()
        timer = nil
        let eng = engine
        engine = nil
        portQueue.async { [weak self] in
            eng?.stop()
            DispatchQueue.main.async {
                guard let self else { return }
                self.isStarted = false
                self.busy = false
                self.busyText = ""
                self.status = "AniTime остановлен; системные часы восстановлены."
                self.lastReportedLocked = nil
                self.lastErrorText = ""
                if self.keepaliveEnabledByPort && kaenabled {
                    toggleka()
                    self.keepaliveOn = kaenabled
                }
                self.keepaliveEnabledByPort = false
            }
        }
    }

    func cleanupAll() {
        guard !isStarted, engine == nil else {
            presentAlert(title: "Сначала Stop", message: "Нажми Stop AniTime перед Destroy / Cleanup.")
            return
        }
        guard mgr.dsready || mgr.rcready || mgr.dsrunning || mgr.rcrunning else { return }
        rcBusy = false
        rcReady = false
        mgr.teardownForLifecycle(reason: "manual", reinitAfter: false)
        rcStatus = "Destroyed / cleaned up"
        status = "RemoteCall/KRW cleaned up."
    }

    func handleForeground() {
        updateLockSummary()
    }
}

struct AniTimePortView: View {
    @StateObject private var model = AniTimePortModel()
    @ObservedObject private var logger = globallogger
    @Environment(\.scenePhase) private var scenePhase

    private var logText: String {
        let lines = logger.logs.suffix(200)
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
                    Text(model.lockSummary)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Text("Keepalive audio: \(model.keepaliveOn ? "ON" : "OFF")")
                        .font(.footnote)
                        .foregroundColor(model.keepaliveOn ? .green : .secondary)
                }

                Section("1. Exploit / RemoteCall") {
                    Button("Init KRW") {
                        model.initKRW()
                    }
                    .disabled(model.mgr.dsrunning || model.mgr.dsready || model.busy)
                    if model.mgr.dsrunning {
                        HStack {
                            ProgressView()
                            Text(model.mgr.dsstatus.isEmpty ? "Running..." : model.mgr.dsstatus)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                    if model.mgr.dsready {
                        Text(String(format: "KRW ready. base=0x%llx slide=0x%llx", model.mgr.kernbase, model.mgr.kernslide))
                            .font(.caption)
                            .foregroundColor(.green)
                    } else if model.mgr.dsfailed {
                        Text(model.mgr.dsstatus.isEmpty ? "KRW failed" : model.mgr.dsstatus)
                            .font(.caption)
                            .foregroundColor(.red)
                    }

                    Button {
                        model.initRemoteCall()
                    } label: {
                        HStack(spacing: 8) {
                            if model.rcBusy { ProgressView() }
                            Text("Init RemoteCall on SpringBoard")
                        }
                    }
                    .disabled(!model.mgr.dsready || model.rcBusy || model.mgr.rcready || model.mgr.rcrunning || model.isStarted || model.busy)
                    Text(model.rcStatus)
                        .font(.footnote)
                        .foregroundColor(model.rcReady ? .green : .secondary)
                        .textSelection(.enabled)
                    Button("Destroy / Cleanup", role: .destructive) {
                        model.cleanupAll()
                    }
                    .disabled(!(model.mgr.dsready || model.mgr.rcready || model.mgr.dsrunning || model.mgr.rcrunning) || model.rcBusy || model.isStarted || model.busy)
                }

                Section("2. Settings") {
                    Picker("Style", selection: $model.style) {
                        Text("Animated").tag("animated")
                        Text("Static").tag("static")
                    }
                    .pickerStyle(.segmented)
                    Picker("Clock Size", selection: $model.clockSize) {
                        Text("Small").tag("small")
                        Text("Compact").tag("compact")
                        Text("Normal").tag("normal")
                    }
                    .pickerStyle(.segmented)
                    Picker("Digit Spacing", selection: $model.spacing) {
                        Text("Very Tight").tag("veryTight")
                        Text("Tight").tag("tight")
                        Text("Normal").tag("normal")
                        Text("Wide").tag("wide")
                    }
                    Picker("Time Format", selection: $model.timeFormat) {
                        Text("System").tag(0)
                        Text("12-hour").tag(1)
                        Text("24-hour").tag(2)
                    }
                    Toggle("Show seconds", isOn: $model.showSeconds)
                    Toggle("Hide date", isOn: $model.hideDate)
                }
                .disabled(model.isStarted || model.busy)

                Section("3. AniTime") {
                    Button {
                        model.start()
                    } label: {
                        HStack(spacing: 8) {
                            if model.busy { ProgressView() }
                            Text("Start AniTime")
                        }
                    }
                    .disabled(!model.mgr.dsready || !model.rcReady || model.busy || model.isStarted)
                    Button(role: .destructive) {
                        model.stop()
                    } label: {
                        Label("Stop AniTime", systemImage: "stop.circle")
                    }
                    .disabled(!model.isStarted || model.busy)
                    Text(model.status)
                        .font(.footnote)
                        .foregroundColor(model.isStarted ? .green : .secondary)
                        .textSelection(.enabled)
                } header: {
                    Text("3. AniTime Control")
                } footer: {
                    Text("Порядок: Init KRW → Init RemoteCall on SpringBoard → Start AniTime → заблокируй экран. Пока AniTime запущен, приложение должно оставаться в фоне (silent audio keepalive включается автоматически). Не закрывай приложение принудительно — сначала нажми Stop AniTime. После перезагрузки устройства запуск нужно повторить заново. Настройки меняются через Stop → изменить → Start.")
                }

                Section("Important") {
                    Text("Это персональный порт AniTime через lara-f2 RemoteCall. Он не является джейлбрейк-твиком и не сохраняется после перезагрузки/убийства приложения. Не распространяй сборку: исходники и GIF-ассеты AniTime имеют ограничительную лицензию.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section("Log") {
                    ScrollView {
                        Text(logText)
                            .font(.system(size: 10, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(minHeight: 220)
                }
            }
            .navigationTitle("AniTime Port")
            .navigationBarTitleDisplayMode(.inline)
            .overlay {
                if model.busy && !model.busyText.isEmpty {
                    ProgressView(model.busyText)
                        .padding()
                        .background(.ultraThinMaterial)
                        .cornerRadius(12)
                }
            }
            .alert(model.alertTitle ?? "AniTime Port", isPresented: Binding(
                get: { model.alertMessage != nil },
                set: {
                    if !$0 {
                        model.alertMessage = nil
                        model.alertTitle = nil
                    }
                }
            )) {
                Button("OK", role: .cancel) {
                    model.alertMessage = nil
                    model.alertTitle = nil
                }
            } message: {
                Text(model.alertMessage ?? "")
            }
            .onAppear {
                model.prepareIfNeeded()
            }
            .onChange(of: scenePhase) { phase in
                if phase == .active {
                    model.handleForeground()
                }
            }
        }
    }
}
