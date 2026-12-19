import Foundation

/// 信令外层标识端点，内层数字与 SDP 类型必须一致。
enum Signal {
    case initialized(String)
    case description(String, offer: Bool)

    static let initial = #"{"type":0,"data":{"protocol":"webrtc"}}"#

    static func address(_ text: String) throws -> URL {
        guard let url = URL(string: text, encodingInvalidCharacters: false),
              ["ws", "wss"].contains(url.scheme), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil,
              (1...65535).contains(url.port ?? 443) else {
            throw CallError("请输入有效的 ws:// 或 wss:// 地址")
        }
        guard url.scheme == "wss" || host == "10.240.1.121" else {
            throw CallError("该主机需要使用 wss://")
        }
        return url
    }

    private struct Message<Body: Codable>: Codable {
        let type: Int
        let data: Body
    }
    private struct Endpoint: Codable {
        let id: String
        let data: Message<SDP>?
    }
    private struct SDP: Codable {
        let type: String
        let sdp: String
    }

    static func decode(_ text: String, endpoint: String?) throws -> Signal? {
        let message = try JSONDecoder().decode(Message<Endpoint>.self, from: Data(text.utf8))
        let id = message.data.id
        switch message.type {
        case 0:
            guard endpoint == nil, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CallError("端点初始化异常")
            }
            return .initialized(id)
        case 1 where id == endpoint:
            guard let body = message.data.data,
                  (body.type == 0 && body.data.type == "offer") || (body.type == 1 && body.data.type == "answer"),
                  !body.data.sdp.isEmpty else { throw CallError("无效的 SDP") }
            return .description(body.data.sdp, offer: body.type == 0)
        default: return nil
        }
    }

    static func encode(_ sdp: String, offer: Bool, endpoint: String) throws -> String {
        let body = Message(type: offer ? 0 : 1, data: SDP(type: offer ? "offer" : "answer", sdp: sdp))
        let message = Message(type: 1, data: Endpoint(id: endpoint, data: body))
        return String(decoding: try JSONEncoder().encode(message), as: UTF8.self)
    }
}

struct CallError: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}
