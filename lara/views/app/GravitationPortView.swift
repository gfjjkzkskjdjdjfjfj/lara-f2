import SwiftUI
import Foundation
import Combine
import Dispatch
import CoreMotion

final class GravitationPortModel: ObservableObject {
    let mgr = laramgr.shared
    @Published var prepared = false
    @Published var rcBusy = false
    @Published var rcReady = false
    @Published var rcStatus = "RemoteCall not initialized"
    @Published var busy = false
    @Published var busyText = ""
    @Published var isStarted = false
    @Published var gravityActive = false
    @Published var restoring = false
    @Published var status = "Init KRW → Init RemoteCall → Start Gravitation."
    @Published var motionSummary = "motion: —"
    @Published var keepaliveOn = false
    @Published var alertTitle: String?
    @Published var alertMessage: String?

    private var preparedOnce = false
    private var engine: GravitationPortEngine?
    private var timer: DispatchSourceTimer?
    private let portQueue = DispatchQueue(label: "gravitation.port.queue", qos: .userInitiated)
    private let motion = CMMotionManager()
    private var keepaliveEnabledByPort = false
    private var lastShakeTime: TimeInterval = 0
    private var startedAt: TimeInterval = 0
    private var lastGravitySentX = 999.0
    private var lastGravitySentY = 999.0
    private var lastMotionSummaryTime: TimeInterval = 0
    private var restoreGeneration = 0
    private var lastErrorText = ""
    private var appIsActive = true
    private var lastPageSyncTime: TimeInterval = 0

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

    func updateScenePhase(_ phase: ScenePhase) {
        appIsActive = (phase == .active)
    }

    private func presentAlert(title: String, message: String) {
        alertTitle = title
        alertMessage = message
    }

    func prepareIfNeeded() {
        guard !preparedOnce else { return }
        preparedOnce = true
        let machine = Self.sysctlString("hw.machine")
        let build = Self.sysctlString("kern.osversion")
        print("[gravitation-port] === Gravitation port (iPhone15,4 / 24B119) ===")
        print("[gravitation-port] target machine=\(machine) build=\(build)")
        _ = RemoteProfileUpdater.shared.ensureProfileForStartup()
        offsets_init()
        init_offsets()
        mgr.hasOffsets = true
        prepared = lara_profile_ready()
        print("[gravitation-port] profile ready=\(prepared ? 1 : 0)")
    }

    func initKRW() {
        guard !mgr.dsrunning, !mgr.dsready else { return }
        guard prepared else {
            mgr.logmsg("[gravitation-port] profile not ready")
            return
        }
        UIApplication.shared.isIdleTimerDisabled = true
        mgr.logmsg("=== Gravitation Port: Init KRW ===")
        mgr.run { success in
            UIApplication.shared.isIdleTimerDisabled = false
            print("[gravitation-port] krw init success=\(success ? 1 : 0) dsready=\(self.mgr.dsready ? 1 : 0)")
        }
    }

    func initRemoteCall() {
        guard mgr.dsready, !rcBusy, !mgr.rcready, !mgr.rcrunning else { return }
        rcBusy = true
        rcReady = false
        rcStatus = "Initializing RemoteCall on SpringBoard..."
        mgr.logmsg("=== Gravitation Port: RemoteCall SpringBoard ===")
        mgr.rcinit(process: "SpringBoard", migbypass: false) { ok in
            self.rcBusy = false
            if ok {
                self.rcReady = true
                self.rcStatus = "RemoteCall ready on SpringBoard"
                self.mgr.logmsg("[gravitation-port] RemoteCall SpringBoard ready")
            } else {
                self.rcReady = false
                var err = "unknown"
                if let e = self.mgr.rcLastError, !e.isEmpty { err = e }
                else if let e = RemoteCall.lastInitError(), !e.isEmpty { err = e }
                self.rcStatus = "RemoteCall init failed: \(err)"
                self.mgr.logmsg("[gravitation-port] RemoteCall SpringBoard init failed: \(err)")
            }
        }
    }

    func start() {
        guard mgr.dsready, rcReady, !busy, !isStarted, let proc = mgr.sbProc else { return }
        busy = true
        busyText = "Подготовка Gravitation в SpringBoard..."
        status = "Поиск SBIconListView и иконок..."
        if !kaenabled {
            toggleka()
            keepaliveEnabledByPort = true
        }
        keepaliveOn = kaenabled
        if motion.isDeviceMotionAvailable {
            motion.deviceMotionUpdateInterval = 1.0 / 60.0
            motion.startDeviceMotionUpdates()
        }
        startedAt = Date().timeIntervalSinceReferenceDate
        lastShakeTime = startedAt
        lastGravitySentX = 999.0
        lastGravitySentY = 999.0
        lastErrorText = ""
        lastPageSyncTime = startedAt

        portQueue.async { [weak self] in
            guard let self else { return }
            let eng = GravitationPortEngine(remoteCall: proc)
            if let errMsg = eng.start() {
                let msg = errMsg.isEmpty ? "unknown error" : errMsg
                self.motion.stopDeviceMotionUpdates()
                DispatchQueue.main.async {
                    self.busy = false
                    self.busyText = ""
                    self.status = "Ошибка запуска: \(msg)"
                    self.presentAlert(title: "Gravitation не запущен", message: msg)
                    if self.keepaliveEnabledByPort && kaenabled {
                        toggleka()
                        self.keepaliveOn = kaenabled
                    }
                    self.keepaliveEnabledByPort = false
                }
                return
            }
            self.engine = eng
            print("[gravitation-port] engine prepared icons=\(eng.iconCount)")
            self.mgr.logmsg("[gravitation-port] engine prepared; icons=\(eng.iconCount); shake to toggle gravity")
            DispatchQueue.main.async {
                self.busy = false
                self.busyText = ""
                self.isStarted = true
                self.gravityActive = false
                self.restoring = false
                self.status = "Готово. Сверни приложение на домашний экран и встряхни телефон: иконки начнут падать. Второй встрях — плавный возврат."
            }
            self.startTimer()
        }
    }

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: portQueue)
        t.schedule(deadline: .now() + 0.02, repeating: 0.016)
        t.setEventHandler { [weak self] in
            self?.motionTick()
        }
        timer?.cancel()
        timer = t
        t.resume()
    }

    private func motionTick() {
        guard let eng = engine else { return }
        let now = Date().timeIntervalSinceReferenceDate
        guard let dm = motion.deviceMotion else {
            if now - lastMotionSummaryTime > 0.5 {
                lastMotionSummaryTime = now
                DispatchQueue.main.async { self.motionSummary = "motion: waiting for deviceMotion..." }
            }
            return
        }
        let g = dm.gravity
        let ua = dm.userAcceleration
        let mag = sqrt(ua.x * ua.x + ua.y * ua.y + ua.z * ua.z)

        if now - lastMotionSummaryTime > 0.2 {
            lastMotionSummaryTime = now
            let summary = String(format: "motion: g=(%.2f, %.2f) |ua|=%.2f", g.x, g.y, mag)
            DispatchQueue.main.async {
                self.motionSummary = summary
            }
        }

        // Shake detection: first shake starts gravity, second shake starts smooth restore.
        // Ignore shakes while our own app is foreground; engine also verifies
        // SpringBoard is on the same home-screen page and no other app is open.
        if !appIsActive && now - startedAt > 0.7 && now - lastShakeTime > 1.1 && mag > 1.7 {
            lastShakeTime = now
            toggleGravityLocked(engine: eng, gx: Double(g.x), gy: Double(g.y), strict: true)
            return
        }

        if eng.active && !eng.restoring {
            let gx = Double(g.x), gy = Double(g.y)
            if now - lastPageSyncTime > 0.35 {
                lastPageSyncTime = now
                if let err = eng.syncActivePage(withGravityX: gx, gravityY: gy) {
                    let msg = err.isEmpty ? "unknown error" : err
                    self.mgr.logmsg("[gravitation-port] page sync error: \(msg)")
                    DispatchQueue.main.async {
                        self.status = "Страница: \(msg)"
                        self.gravityActive = eng.active
                    }
                }
            }
            if eng.active && !eng.restoring &&
                (fabs(gx - lastGravitySentX) > 0.01 || fabs(gy - lastGravitySentY) > 0.01) {
                lastGravitySentX = gx
                lastGravitySentY = gy
                eng.updateGravityX(gx, gravityY: gy)
            }
        }
    }

    private func toggleGravityLocked(engine eng: GravitationPortEngine, gx: Double, gy: Double, strict: Bool) {
        if eng.restoring {
            return
        }
        if eng.active {
            // Follow page changes even if the shake arrives before the timer sync.
            if let err = eng.syncActivePage(withGravityX: gx, gravityY: gy) {
                let msg = err.isEmpty ? "unknown error" : err
                self.mgr.logmsg("[gravitation-port] page sync error: \(msg)")
                lastErrorText = msg
                DispatchQueue.main.async {
                    self.status = "Пропущено: \(msg)"
                    self.gravityActive = eng.active
                }
                return
            }
            if let reason = eng.checkContext(strict: strict) {
                let msg = reason.isEmpty ? "Context changed" : reason
                if msg != lastErrorText {
                    lastErrorText = msg
                    print("[gravitation-port] toggle blocked: \(msg)")
                    self.mgr.logmsg("[gravitation-port] toggle blocked: \(msg)")
                    DispatchQueue.main.async {
                        self.status = "Пропущено: \(msg)"
                    }
                }
                return
            }
            restoreGeneration += 1
            let gen = restoreGeneration
            if let err = eng.beginRestore() {
                let msg = err.isEmpty ? "unknown error" : err
                DispatchQueue.main.async {
                    self.status = "Ошибка возврата: \(msg)"
                    self.mgr.logmsg("[gravitation-port] beginRestore error: \(msg)")
                }
                return
            }
            DispatchQueue.main.async {
                self.gravityActive = false
                self.restoring = true
                self.status = "Иконки возвращаются на место..."
            }
            portQueue.asyncAfter(deadline: .now() + 1.15) { [weak self] in
                guard let self, self.restoreGeneration == gen, let current = self.engine else { return }
                current.finishRestore()
                DispatchQueue.main.async {
                    self.restoring = false
                    self.gravityActive = false
                    self.status = "Готово. Встряхни телефон ещё раз — иконки снова упадут."
                }
            }
        } else {
            if let err = eng.startGravity(withGravityX: gx, gravityY: gy, strict: strict) {
                let msg = err.isEmpty ? "unknown error" : err
                if msg != lastErrorText {
                    lastErrorText = msg
                    DispatchQueue.main.async {
                        self.status = "Ошибка гравитации: \(msg)"
                        self.mgr.logmsg("[gravitation-port] startGravity error: \(msg)")
                    }
                }
                return
            }
            let dir = String(format: "g=(%.2f, %.2f)", gx, gy)
            print("[gravitation-port] gravity ON icons=\(eng.iconCount) \(dir)")
            self.mgr.logmsg("[gravitation-port] gravity ON icons=\(eng.iconCount) \(dir)")
            DispatchQueue.main.async {
                self.gravityActive = true
                self.restoring = false
                self.status = "Гравитация включена! Второй встрях — плавный возврат иконок."
            }
        }
    }

    func manualToggle() {
        portQueue.async { [weak self] in
            guard let self, let eng = self.engine else { return }
            let dm = self.motion.deviceMotion
            let gx = Double(dm?.gravity.x ?? 0.0)
            let gy = Double(dm?.gravity.y ?? -1.0)
            self.toggleGravityLocked(engine: eng, gx: gx, gy: gy, strict: false)
        }
    }

    func stop() {
        guard isStarted, !busy else { return }
        busy = true
        busyText = "Остановка Gravitation..."
        timer?.cancel()
        timer = nil
        restoreGeneration += 1
        motion.stopDeviceMotionUpdates()
        portQueue.async { [weak self] in
            guard let self else { return }
            self.engine?.stop()
            self.engine = nil
            DispatchQueue.main.async {
                self.isStarted = false
                self.gravityActive = false
                self.restoring = false
                self.busy = false
                self.busyText = ""
                self.status = "Gravitation остановлен; иконки возвращены на место."
                self.motionSummary = "motion: stopped"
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
            presentAlert(title: "Сначала Stop", message: "Нажми Stop Gravitation перед Destroy / Cleanup.")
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

struct GravitationPortView: View {
    @StateObject private var model = GravitationPortModel()
    @ObservedObject private var logger = globallogger
    @Environment(\.scenePhase) private var scenePhase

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
                    Text("Keepalive audio: \(model.keepaliveOn ? "ON" : "OFF")")
                        .font(.footnote)
                        .foregroundColor(model.keepaliveOn ? .green : .secondary)
                    Text(model.motionSummary)
                        .font(.footnote)
                        .foregroundColor(.secondary)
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
                            if model.busy { ProgressView() }
                            Text("Start Gravitation")
                        }
                    }
                    .disabled(!model.rcReady || model.busy || model.isStarted)
                    Button {
                        model.manualToggle()
                    } label: {
                        Label(model.gravityActive ? "Toggle Gravity (сейчас ON)" : "Toggle Gravity (вручную)",
                              systemImage: "arrow.down.circle")
                    }
                    .disabled(!model.isStarted || model.busy || model.restoring)
                    Button("Stop Gravitation", role: .destructive) {
                        model.stop()
                    }
                    .disabled(!model.isStarted || model.busy)
                    Button("Destroy / Cleanup", role: .destructive) {
                        model.cleanupAll()
                    }
                    .disabled(!(model.mgr.dsready || model.mgr.rcready || model.mgr.dsrunning || model.mgr.rcrunning) || model.busy || model.isStarted)
                    Text(model.status)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                } header: {
                    Text("2. Gravitation")
                } footer: {
                    Text("Start → сверни приложение на домашний экран → встряхни телефон: иконки начнут падать в сторону наклона. Второй встрях — плавный возврат. Если встряска в фоне не сработает, вернись в приложение и нажми Toggle Gravity (потом сразу на домашний экран).")
                }

                if !model.alertMessage.isNilOrEmpty {
                    Section("Error") {
                        Text(model.alertMessage ?? "")
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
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
            .navigationTitle("Gravitation Port")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                model.prepareIfNeeded()
            }
            .onChange(of: scenePhase) { phase in
                model.updateScenePhase(phase)
            }
        }
    }
}

private extension Optional where Wrapped == String {
    var isNilOrEmpty: Bool {
        guard let s = self else { return true }
        return s.isEmpty
    }
}
