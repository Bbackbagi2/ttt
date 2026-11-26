import AppKit

@MainActor
final class SyncAppDelegate: NSObject, NSApplicationDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let stateItem = NSMenuItem(title: "꺼짐", action: nil, keyEquivalent: "")
    private let startItem = NSMenuItem(title: "동기화 서버 켜기", action: #selector(startServer), keyEquivalent: "")
    private let stopItem = NSMenuItem(title: "동기화 서버 끄기", action: #selector(stopServer), keyEquivalent: "")
    private let addressItem = NSMenuItem(title: "주소 복사", action: #selector(copyAddress), keyEquivalent: "")
    private let keyItem = NSMenuItem(title: "연결 키 복사", action: #selector(copyKey), keyEquivalent: "")
    private let viewKeyItem = NSMenuItem(title: "연결 키 보기…", action: #selector(showKey), keyEquivalent: "")
    private let certificateItem = NSMenuItem(title: "인증서 파일 보기", action: #selector(showCertificate), keyEquivalent: "")

    private var server: Process?
    private var outputPipe: Pipe?
    private var outputBuffer = Data()
    private var address: String?
    private var pairingKey: String?
    private var certificate: URL?
    private var lastError: String?
    private var stopping = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if let button = statusItem.button {
            let icon = NSImage(systemSymbolName: "square.grid.3x3.fill", accessibilityDescription: "TTT Sync")
            icon?.isTemplate = true
            button.image = icon
            button.toolTip = "TTT Sync"
        }

        let heading = NSMenuItem(title: "TTT Sync", action: nil, keyEquivalent: "")
        heading.isEnabled = false
        menu.addItem(heading)
        menu.addItem(stateItem)
        menu.addItem(.separator())
        for item in [startItem, stopItem, addressItem, keyItem, viewKeyItem, certificateItem] {
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let webItem = NSMenuItem(title: "TTT 웹앱 열기", action: #selector(openWebApp), keyEquivalent: "")
        webItem.target = self
        menu.addItem(webItem)
        let helpItem = NSMenuItem(title: "처음 연결하는 방법…", action: #selector(showHelp), keyEquivalent: "")
        helpItem.target = self
        menu.addItem(helpItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "TTT Sync 종료", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        statusItem.menu = menu
        refreshMenu()
    }

    func applicationWillTerminate(_ notification: Notification) {
        server?.interrupt()
    }

    private func refreshMenu() {
        let running = server?.isRunning == true
        if running {
            stateItem.title = address == nil ? "켜는 중…" : "켜짐 · 같은 와이파이에서 연결 가능"
        } else {
            stateItem.title = lastError == nil ? "꺼짐" : "시작 실패 · 다시 시도하거나 도움말 확인"
        }
        startItem.isEnabled = !running
        stopItem.isEnabled = running && !stopping
        addressItem.title = address.map { "주소 복사: \($0)" } ?? "주소 복사"
        addressItem.isEnabled = running && address != nil
        keyItem.isEnabled = running && pairingKey != nil
        viewKeyItem.isEnabled = running && pairingKey != nil
        certificateItem.isEnabled = certificate != nil
    }

    private func pythonPath() -> String? {
        let candidates = [
            "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3"
        ]
        return candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    }

    @objc private func startServer() {
        guard server == nil else { return }
        guard let python = pythonPath(),
              let script = Bundle.main.url(forResource: "local_sync", withExtension: "py") else {
            showAlert(title: "서버를 켤 수 없습니다", message: "Python 3 또는 앱에 포함된 서버 파일을 찾지 못했습니다. Python 3을 설치한 뒤 다시 열어 주세요.")
            return
        }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: python)
        task.arguments = [script.path]
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PYTHONUNBUFFERED"] = "1"
        task.environment = environment
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        outputBuffer.removeAll()
        address = nil
        pairingKey = nil
        certificate = nil
        lastError = nil
        stopping = false
        outputPipe = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let bytes = handle.availableData
            if !bytes.isEmpty {
                DispatchQueue.main.async { self?.receive(bytes) }
            }
        }
        task.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async { self?.serverEnded(finished) }
        }
        do {
            try task.run()
            server = task
            refreshMenu()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            outputPipe = nil
            lastError = error.localizedDescription
            showAlert(title: "서버를 켤 수 없습니다", message: error.localizedDescription)
            refreshMenu()
        }
    }

    private func receive(_ bytes: Data) {
        outputBuffer.append(bytes)
        while let newline = outputBuffer.firstIndex(of: 10) {
            let line = String(decoding: outputBuffer[..<newline], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            outputBuffer.removeSubrange(...newline)
            if line.hasPrefix("TTT 동기화 주소: ") {
                address = String(line.dropFirst("TTT 동기화 주소: ".count))
            } else if line.hasPrefix("연결 키: ") {
                pairingKey = String(line.dropFirst("연결 키: ".count))
            } else if line.hasPrefix("아이폰에 설치해 신뢰할 인증서: ") {
                let path = String(line.dropFirst("아이폰에 설치해 신뢰할 인증서: ".count))
                certificate = URL(fileURLWithPath: path)
            } else if address == nil && !line.isEmpty && !line.hasPrefix("종료:") {
                lastError = line
            }
        }
        refreshMenu()
    }

    private func serverEnded(_ finished: Process) {
        guard server === finished else { return }
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        outputPipe = nil
        if !stopping && finished.terminationStatus != 0 {
            let detail = lastError ?? "서버가 종료되었습니다. 포트 8766이 이미 사용 중인지 확인해 주세요."
            showAlert(title: "TTT Sync를 켜지 못했습니다", message: detail)
        } else if stopping {
            lastError = nil
        }
        server = nil
        address = nil
        pairingKey = nil
        stopping = false
        refreshMenu()
    }

    @objc private func stopServer() {
        guard let server, server.isRunning else { return }
        stopping = true
        stateItem.title = "끄는 중…"
        stopItem.isEnabled = false
        server.interrupt()
    }

    @objc private func copyAddress() {
        guard let address else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(address, forType: .string)
    }

    @objc private func copyKey() {
        guard let pairingKey else { return }
        NSPasteboard.general.clearContents()
        let copied = NSPasteboard.general.setString(pairingKey, forType: .string)
        if !copied || NSPasteboard.general.string(forType: .string) != pairingKey {
            showAlert(title: "연결 키를 복사하지 못했습니다", message: "‘연결 키 보기…’에서 키를 직접 선택해 복사해 주세요.")
        }
    }

    @objc private func showKey() {
        guard let pairingKey else { return }
        let alert = NSAlert()
        alert.messageText = "TTT 연결 키"
        alert.informativeText = "키에 하이픈이 없어도 정상입니다. 표시된 값 전체를 폰과 맥의 TTT 웹앱에 입력하세요. 다른 사람에게 보내지 마세요."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        field.stringValue = pairingKey
        field.isEditable = false
        field.isSelectable = true
        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        alert.accessoryView = field
        alert.addButton(withTitle: "키 복사")
        alert.addButton(withTitle: "닫기")
        if alert.runModal() == .alertFirstButtonReturn {
            copyKey()
        }
    }

    @objc private func showCertificate() {
        guard let certificate else { return }
        NSWorkspace.shared.activateFileViewerSelecting([certificate])
    }

    @objc private func openWebApp() {
        NSWorkspace.shared.open(URL(string: "https://bbackbagi2.github.io/ttt/")!)
    }

    @objc private func showHelp() {
        showAlert(title: "처음 연결하는 방법", message: "1. 맥과 아이폰을 같은 와이파이에 연결합니다.\n2. 이 메뉴에서 서버를 켜고 인증서 파일을 찾습니다.\n3. 맥 키체인에서 인증서를 신뢰하고, AirDrop으로 아이폰에 보내 설치합니다. 아이폰 설정 → 일반 → 정보 → 인증서 신뢰 설정에서 전체 신뢰를 켭니다.\n4. 아이폰 Safari에서 메뉴의 HTTPS 주소를 열어 인증서 경고가 없는지 확인합니다.\n5. 폰과 맥의 TTT 웹앱 설정에 주소와 연결 키를 입력하고 ‘Sync now’를 누릅니다.\n\n편집 후 양쪽에서 직접 동기화합니다. 맥을 끄거나 서버를 끄면 연결이 멈춥니다.")
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "확인")
        alert.runModal()
    }
}

@main
struct TTTSyncMain {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = SyncAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
