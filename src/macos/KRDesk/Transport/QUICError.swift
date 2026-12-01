import Foundation
import KRDeskCore

enum QUICError: LocalizedError {
    case identity, deviceChanged, channel, datagrams, timeout, disconnected, backpressure
    case setup(String, Error?), controlIO(String, Wire.Message?, Error), idle

    var errorDescription: String? {
        switch self {
        case .identity: "无法加载 QUIC 设备身份。"
        case .deviceChanged: "设备指纹与上次不同，连接已阻止。确认对方更换了设备后，可先忘记设备，再重新连接。"
        case .channel: "远程设备打开了无效的 QUIC 通道。"
        case .datagrams: "当前连接不支持 QUIC 数据报。"
        case .timeout: "连接超时。"
        case .disconnected: "远程会话已结束。"
        case .backpressure: "远程控制连接拥塞。"
        case .setup(let stage, let cause):
            cause.map { "\(stage)失败（\($0.localizedDescription)）。" } ?? "等待\(stage)超时。"
        case .controlIO(let operation, let message, let cause):
            "控制流\(operation)失败\(message.map { "（\($0)）" } ?? "")。\(cause.localizedDescription)"
        case .idle: "会话已超过 10 秒未收到对端数据。"
        }
    }
}
