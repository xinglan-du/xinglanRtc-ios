import SwiftUI

@MainActor @Observable
final class CallViewModel {
    var address = "ws://10.240.1.121:8080/xinglan"
    private(set) var session: CallSession?
    private(set) var message = ""
    private(set) var active = false
    private var retries = 0
    private var reconnect: Task<Void, Never>?

    func join() {
        guard !active else { return }
        do {
            let url = try Signal.address(address.trimmingCharacters(in: .whitespacesAndNewlines))
            active = true
            retries = 0
            start(url, Publication())
        } catch { message = (error as? CallError)?.reason ?? "地址无效" }
    }

    private func start(_ url: URL, _ intent: Publication) {
        message = ""
        let current = CallSession(url: url, publication: intent)
        session = current
        current.start(connected: { [weak self] in self?.retries = 0 }) { [weak self] reason, publication in
            guard let self else { return }
            session = nil
            if retries >= 3 {
                message = reason
                active = false
                return
            }
            retries += 1
            message = "\(reason)，重连 \(retries)/3"
            reconnect = Task { [weak self, retries] in
                do { try await Task.sleep(for: .seconds(retries)) } catch { return }
                self?.start(url, publication)
            }
        }
    }

    func leave() {
        reconnect?.cancel()
        reconnect = nil
        session?.close()
        session = nil
        active = false
        message = ""
    }
}
