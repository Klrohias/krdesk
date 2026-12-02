import SwiftUI

struct DeviceTrustView: View {
    let device: ClientController.DeviceConfirmation
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("信任这台远程设备？", systemImage: "checkmark.shield")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            LabeledContent("远程地址", value: device.address)
                .textSelection(.enabled)
            DeviceFingerprintView(pin: device.pin)
            Text("请与对方 krdesk 中显示的设备指纹核对。确认后，krdesk 会记住该指纹并发送验证码。")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("取消", action: cancel).keyboardShortcut(.cancelAction)
                Button("信任并连接", action: confirm).buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 480)
    }
}

struct DeviceFingerprintView: View {
    let pin: DevicePin

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("设备指纹（SHA-256）").font(.caption).foregroundStyle(.secondary)
            Text(pin.fingerprint)
                .monospaced()
                .textSelection(.enabled)
                .fixedSize(horizontal: true, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 10))
    }
}
