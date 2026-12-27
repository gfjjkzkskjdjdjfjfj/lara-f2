import SwiftUI
import Darwin
import Foundation
import Combine

final class RebootProbeModel: ObservableObject {
    let mgr = laramgr.shared
    @Published var prepared = false
    @Published var rcBusy = false
    @Published var rcStatus = "Not run"
    @Published var launchdAlive: Bool? = nil
    private var preparedOnce = false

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

    func prepareIfNeeded() {
        guard !preparedOnce else { return }
        preparedOnce = true
        let machine = Self.sysctlString("hw.machine")
        let build = Self.sysctlString("kern.osversion")
        print("[probe] === Reboot Probe v3 (launchd wake + RemoteCall getpid test) ===")
        print("[probe] target machine=\(machine) build=\(build)")
        _ = RemoteProfileUpdater.shared.ensureProfileForStartup()
        offsets_init()
        init_offsets()
        mgr.hasOffsets = true
        prepared = lara_profile_ready()
        print("[probe] profile ready=\(prepared ? 1 : 0)")
    }

    func initKRW() {
        guard !mgr.dsrunning, !mgr.dsready else { return }
        guard prepared else {
            mgr.logmsg("[probe] profile not ready")
            return
        }
        UIApplication.shared.isIdleTimerDisabled = true
        mgr.logmsg("=== Reboot Probe v3: Init KRW ===")
        mgr.run { success in
            UIApplication.shared.isIdleTimerDisabled = false
            print("[probe] krw init success=\(success ? 1 : 0) dsready=\(self.mgr.dsready ? 1 : 0)")
        }
    }

    func runLaunchdTest() {
        guard mgr.dsready, !rcBusy, !mgr.rcready, !mgr.rcrunning else { return }
        rcBusy = true
        launchdAlive = nil
        rcStatus = "Initializing RemoteCall on launchd..."
        UIApplication.shared.isIdleTimerDisabled = true
        print("[probe] === launchd RemoteCall getpid test begin ===")
        mgr.logmsg("=== launchd RemoteCall read-only test (getpid only) ===")
        mgr.rcinit(process: "launchd", migbypass: false) { ok in
            if !ok {
                self.rcBusy = false
                UIApplication.shared.isIdleTimerDisabled = false
                var err = "unknown"
                if let e = self.mgr.rcLastError, !e.isEmpty { err = e }
                else if let e = RemoteCall.lastInitError(), !e.isEmpty { err = e }
                self.rcStatus = "RemoteCall init failed: \(err)"
                print("[probe] RemoteCall launchd init failed: \(err)")
                self.mgr.logmsg("[probe] RemoteCall launchd init failed: \(err)")
                return
            }
            self.rcStatus = "RemoteCall ready; calling getpid()..."
            DispatchQueue.global(qos: .userInitiated).async {
                let ret = self.mgr.rccall(name: "getpid", timeout: 5000)
                DispatchQueue.main.async {
                    let match = (ret == 1)
                    let before = "launchd".withCString { proc_find_by_name($0) }
                    self.rcStatus = "Remote getpid() = \(ret), expected 1 — \(match ? "PASS" : "MISMATCH")"
                    print("[probe] launchd getpid ret=\(ret) expected=1 match=\(match ? 1 : 0) launchdProc=\(String(format: "0x%llx", before))")
                    self.mgr.logmsg(String(format: "[probe] launchd RemoteCall getpid() = %llu (expected 1) -> %@", ret, match ? "PASS" : "MISMATCH"))
                    self.mgr.rcdestroy {
                        let after = "launchd".withCString { proc_find_by_name($0) }
                        let alive = (after != 0)
                        self.launchdAlive = alive
                        self.rcBusy = false
                        UIApplication.shared.isIdleTimerDisabled = false
                        self.rcStatus += " | destroyed | launchd alive: \(alive ? "YES" : "NO")"
                        let verdict = match && alive
                        print("[probe] cleanup done launchd alive=\(alive ? 1 : 0) final=\(verdict ? "PASS" : "FAIL")")
                        self.mgr.logmsg("[probe] remote call destroyed; launchd alive=\(alive ? "YES" : "NO"); final=\(verdict ? "PASS" : "FAIL")")
                    }
                }
            }
        }
    }

    func cleanupAll() {
        guard mgr.dsready || mgr.rcready || mgr.dsrunning || mgr.rcrunning else { return }
        rcBusy = false
        mgr.teardownForLifecycle(reason: "manual", reinitAfter: false)
        rcStatus = "Destroyed / cleaned up"
        launchdAlive = nil
    }
}

struct RebootProbeView: View {
    @StateObject private var model = RebootProbeModel()
    @ObservedObject private var logger = globallogger
    @Environment(\.scenePhase) private var scenePhase

    private var logText: String {
        let lines = logger.logs.suffix(400)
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

                Section {
                    Button("Init RemoteCall on launchd + getpid()") {
                        model.runLaunchdTest()
                    }
                    .disabled(!model.mgr.dsready || model.rcBusy || model.mgr.rcready || model.mgr.rcrunning)
                    if model.rcBusy || model.mgr.rcrunning {
                        HStack {
                            ProgressView()
                            Text("Working...")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                    Text(model.rcStatus)
                        .font(.footnote)
                        .foregroundColor(model.rcStatus.contains("PASS") ? .green : .secondary)
                    if let alive = model.launchdAlive {
                        Text("launchd alive after destroy: \(alive ? "YES" : "NO")")
                            .font(.footnote)
                            .foregroundColor(alive ? .green : .red)
                    }
                    Button("Destroy / Cleanup", role: .destructive) {
                        model.cleanupAll()
                    }
                    .disabled(!(model.mgr.dsready || model.mgr.rcready || model.mgr.dsrunning || model.mgr.rcrunning))
                } header: {
                    Text("2. launchd RemoteCall — getpid() only")
                } footer: {
                    Text("Это read-only тест RemoteCall: будим спящие потоки launchd, инициализируем RemoteCall и вызываем только getpid() (ожидается 1). Никаких reboot-вызовов. Если RemoteCall на launchd сломается — телефон может уйти в панику/перезагрузку.")
                }

                Section("Log (Documents/lara.log)") {
                    ScrollView {
                        Text(logText)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(minHeight: 260)
                }
            }
            .navigationTitle("Reboot Probe")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                model.prepareIfNeeded()
            }
            .onChange(of: scenePhase) { phase in
                if phase != .active && (model.mgr.dsready || model.mgr.rcready || model.mgr.dsrunning || model.mgr.rcrunning) {
                    model.cleanupAll()
                }
            }
        }
    }
}
