import SwiftUI
import Darwin
import Foundation
import Combine
import Dispatch

final class AniTimeProbeModel: ObservableObject {
    let mgr = laramgr.shared
    @Published var prepared = false
    @Published var rcBusy = false
    @Published var rcReady = false
    @Published var rcStatus = "RemoteCall not initialized"
    @Published var probeBusy = false
    @Published var probeStatus = "Нажми Init KRW → Init RemoteCall → Run Read-Only Dump."
    @Published var dumpText = ""
    @Published var armedForLock = false
    @Published var keepaliveOn = false
    @Published var lockSummary = "lockStatus: ?"
    @Published var copied = false

    private var preparedOnce = false
    private var lockTimer: DispatchSourceTimer?
    private var lockDumpDone = false
    private var waitStart = Date()

    private static func sysctlString(_ name: String) -> String {
        var size: size_t = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "?" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return "?" }
        return String(cString: bytes)
    }

    private static var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    var targetLine: String {
        "\(Self.sysctlString("hw.machine")) / \(Self.sysctlString("kern.osversion"))"
    }

    private func writeDump(_ text: String, to name: String) {
        let url = Self.documentsURL.appendingPathComponent(name)
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func loadSavedDumps() {
        let lockedURL = Self.documentsURL.appendingPathComponent("anitime_probe_locked.log")
        let normalURL = Self.documentsURL.appendingPathComponent("anitime_probe.log")
        if let s = try? String(contentsOf: lockedURL, encoding: .utf8), !s.isEmpty {
            dumpText = s
            probeStatus = "Загружен сохранённый locked-дамп: Documents/anitime_probe_locked.log"
        } else if let s = try? String(contentsOf: normalURL, encoding: .utf8), !s.isEmpty {
            dumpText = s
            probeStatus = "Загружен сохранённый дамп: Documents/anitime_probe.log"
        }
    }

    func updateLockSummary() {
        var locked: Int32 = 0
        var pass: Int32 = 0
        let ret = AniTimeProbeLockStatus(&locked, &pass)
        lockSummary = "lockStatus: locked=\(locked) passcode=\(pass) (ret=\(ret))"
    }

    func prepareIfNeeded() {
        updateLockSummary()
        if dumpText.isEmpty { loadSavedDumps() }
        guard !preparedOnce else { return }
        preparedOnce = true
        let machine = Self.sysctlString("hw.machine")
        let build = Self.sysctlString("kern.osversion")
        print("[anitime-probe] === AniTime read-only lockscreen probe ===")
        print("[anitime-probe] target machine=\(machine) build=\(build)")
        _ = RemoteProfileUpdater.shared.ensureProfileForStartup()
        offsets_init()
        init_offsets()
        mgr.hasOffsets = true
        prepared = lara_profile_ready()
        print("[anitime-probe] profile ready=\(prepared ? 1 : 0)")
    }

    func initKRW() {
        guard !mgr.dsrunning, !mgr.dsready else { return }
        guard prepared else {
            mgr.logmsg("[anitime-probe] profile not ready")
            return
        }
        UIApplication.shared.isIdleTimerDisabled = true
        mgr.logmsg("=== AniTime Probe: Init KRW ===")
        mgr.run { success in
            UIApplication.shared.isIdleTimerDisabled = false
            print("[anitime-probe] krw init success=\(success ? 1 : 0) dsready=\(self.mgr.dsready ? 1 : 0)")
        }
    }

    func initRemoteCall() {
        guard mgr.dsready, !rcBusy, !mgr.rcready, !mgr.rcrunning else { return }
        rcBusy = true
        rcReady = false
        rcStatus = "Initializing RemoteCall on SpringBoard..."
        mgr.logmsg("=== AniTime Probe: RemoteCall SpringBoard (read-only) ===")
        mgr.rcinit(process: "SpringBoard", migbypass: false) { ok in
            self.rcBusy = false
            if ok {
                self.rcReady = true
                self.rcStatus = "RemoteCall ready on SpringBoard"
                self.mgr.logmsg("[anitime-probe] RemoteCall SpringBoard ready")
            } else {
                self.rcReady = false
                var err = "unknown"
                if let e = self.mgr.rcLastError, !e.isEmpty { err = e }
                else if let e = RemoteCall.lastInitError(), !e.isEmpty { err = e }
                self.rcStatus = "RemoteCall init failed: \(err)"
                self.mgr.logmsg("[anitime-probe] RemoteCall SpringBoard init failed: \(err)")
            }
        }
    }

    func runProbeNow() {
        guard rcReady, !probeBusy, let proc = mgr.sbProc else { return }
        probeBusy = true
        copied = false
        updateLockSummary()
        probeStatus = "Снимаю read-only дамп классов и view-иерархии SpringBoard..."
        DispatchQueue.global(qos: .userInitiated).async {
            let result = AniTimeProbeDump(proc)
            self.writeDump(result, to: "anitime_probe.log")
            DispatchQueue.main.async {
                self.dumpText = result
                self.probeBusy = false
                self.probeStatus = "Dump готов (\(result.count) символов). Сохранён в Documents/anitime_probe.log"
                self.updateLockSummary()
            }
        }
    }

    func toggleKeepalive() {
        toggleka()
        keepaliveOn = kaenabled
    }

    func armLockProbe() {
        if armedForLock {
            cancelLockProbe()
            return
        }
        guard rcReady, !probeBusy else { return }
        if !kaenabled { toggleka() }
        keepaliveOn = kaenabled
        armedForLock = true
        lockDumpDone = false
        waitStart = Date()
        probeStatus = "Жду блокировки до 120с. Keepalive \(kaenabled ? "включён" : "НЕ включён"). Заблокируй экран; после дампа разблокируй."
        let queue = DispatchQueue(label: "anitime.probe.lockwatch", qos: .userInitiated)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.3, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            self?.pollLockState()
        }
        lockTimer?.cancel()
        lockTimer = timer
        timer.resume()
    }

    private func stopLockTimer(disableKeepalive: Bool) {
        lockTimer?.cancel()
        lockTimer = nil
        armedForLock = false
        if disableKeepalive && keepaliveOn && kaenabled {
            toggleka()
            keepaliveOn = false
        }
    }

    private func pollLockState() {
        if !armedForLock {
            return
        }
        if Date().timeIntervalSince(waitStart) > 120 {
            DispatchQueue.main.async {
                self.stopLockTimer(disableKeepalive: true)
                self.probeStatus = "Таймаут ожидания блокировки (120с)."
                self.updateLockSummary()
            }
            return
        }
        var locked: Int32 = 0
        var pass: Int32 = 0
        let ret = AniTimeProbeLockStatus(&locked, &pass)
        let lockedNow = (locked != 0 || ret == 1)
        DispatchQueue.main.async {
            self.lockSummary = "lockStatus: locked=\(locked) passcode=\(pass) ret=\(ret) effective=\(lockedNow ? 1 : 0)"
        }
        guard lockedNow, !lockDumpDone else { return }
        lockDumpDone = true
        guard let proc = mgr.sbProc else {
            DispatchQueue.main.async {
                self.stopLockTimer(disableKeepalive: true)
                self.probeStatus = "Экран заблокирован, но RemoteCall уже не активен."
            }
            return
        }
        DispatchQueue.main.async {
            self.probeBusy = true
            self.probeStatus = "Экран заблокирован — жду 2.5с и снимаю read-only дамп SpringBoard..."
        }
        // Give SpringBoard a moment to bring up the lock screen hierarchy.
        Thread.sleep(forTimeInterval: 2.5)
        let result = AniTimeProbeDump(proc)
        self.writeDump(result, to: "anitime_probe_locked.log")
        DispatchQueue.main.async {
            self.dumpText = result
            self.probeBusy = false
            self.probeStatus = "Locked-дамп готов (\(result.count) символов). Сохранён в Documents/anitime_probe_locked.log. Разблокируй телефон и пришли результат."
            self.updateLockSummary()
            self.stopLockTimer(disableKeepalive: false)
        }
    }

    func handleForeground() {
        updateLockSummary()
        if lockDumpDone && armedForLock {
            stopLockTimer(disableKeepalive: true)
        }
        let lockedURL = Self.documentsURL.appendingPathComponent("anitime_probe_locked.log")
        if let s = try? String(contentsOf: lockedURL, encoding: .utf8), !s.isEmpty, dumpText != s {
            dumpText = s
            probeStatus = "Загружен locked-дамп после разблокировки."
        }
    }

    func cancelLockProbe() {
        stopLockTimer(disableKeepalive: true)
        probeStatus = "Ожидание блокировки отменено."
        updateLockSummary()
    }

    func copyResult() {
        UIPasteboard.general.string = dumpText
        copied = true
    }

    func cleanupAll() {
        stopLockTimer(disableKeepalive: true)
        guard mgr.dsready || mgr.rcready || mgr.dsrunning || mgr.rcrunning else { return }
        rcBusy = false
        rcReady = false
        mgr.teardownForLifecycle(reason: "manual", reinitAfter: false)
        rcStatus = "Destroyed / cleaned up"
    }
}

struct AniTimeProbeView: View {
    @StateObject private var model = AniTimeProbeModel()
    @ObservedObject private var logger = globallogger
    @Environment(\.scenePhase) private var scenePhase

    private var laraLogText: String {
        let lines = logger.logs.suffix(120)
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
                    Text("Keepalive: \(model.keepaliveOn ? "ON" : "OFF")")
                        .font(.footnote)
                        .foregroundColor(model.keepaliveOn ? .green : .secondary)
                }

                Section("1. Kernel R/W") {
                    Button("Init KRW") {
                        model.initKRW()
                    }
                    .disabled(model.mgr.dsrunning || model.mgr.dsready)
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
                }

                Section("2. RemoteCall on SpringBoard") {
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
                    Button("Destroy / Cleanup", role: .destructive) {
                        model.cleanupAll()
                    }
                    .disabled(!(model.mgr.dsready || model.mgr.rcready || model.mgr.dsrunning || model.mgr.rcrunning) || model.rcBusy || model.armedForLock)
                }

                Section {
                    Button {
                        model.toggleKeepalive()
                    } label: {
                        Label(model.keepaliveOn ? "Disable Keepalive Audio" : "Enable Keepalive Audio", systemImage: "waveform")
                    }
                    Button {
                        model.runProbeNow()
                    } label: {
                        HStack(spacing: 8) {
                            if model.probeBusy { ProgressView() }
                            Text("Run Read-Only Dump")
                        }
                    }
                    .disabled(!model.rcReady || model.probeBusy)
                    Button {
                        model.armLockProbe()
                    } label: {
                        Label(model.armedForLock ? "Cancel Wait For Lock" : "Arm: Wait For Lock & Dump", systemImage: "lock")
                    }
                    .disabled(!model.rcReady || model.probeBusy)
                    Text(model.probeStatus)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                } header: {
                    Text("3. Read-Only Probe")
                } footer: {
                    Text("Только чтение: проверка классов/методов/ivar'ов и дерева view SpringBoard. Ничего не меняет и не вызывает setters. Для дампа именно экрана блокировки нажми Arm, включится silent audio keepalive, заблокируй экран, подожди дамп и разблокируй.")
                }

                Section("Result (Documents/anitime_probe*.log)") {
                    HStack {
                        Button("Copy Result") {
                            model.copyResult()
                        }
                        .disabled(model.dumpText.isEmpty)
                        Spacer()
                        Text(model.copied ? "Скопировано" : "\(model.dumpText.count) символов")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    ScrollView {
                        Text(model.dumpText.isEmpty ? "(результата пока нет)" : model.dumpText)
                            .font(.system(size: 10, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(minHeight: 320)
                }

                Section("Lara Log (last 120 lines)") {
                    ScrollView {
                        Text(laraLogText)
                            .font(.system(size: 10, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(minHeight: 160)
                }
            }
            .navigationTitle("AniTime Probe")
            .navigationBarTitleDisplayMode(.inline)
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
