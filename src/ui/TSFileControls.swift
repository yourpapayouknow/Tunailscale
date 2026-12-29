// 主应用、分享面板和长时间保存时的浮窗共用进度显示。
import SwiftUI

// 设备名和发送状态在两个入口保持一致。
struct TSFilePeerLabel: View {
    let peer: TSTailscalePeer
    var body: some View {
        HStack {
            Label { TSScrollText(text: peer.displayName, font: TSTheme.menuFont) } icon: { Image(systemName: peer.deviceSymbol) }
                .accessibilityLabel(peer.name)
            Spacer()
            Text(peer.online ? (peer.canSend ? "在线" : "不可用") : "离线")
                .font(TSTheme.detailFont).foregroundColor(TSTheme.textSecondary).fixedSize()
        }
    }
}

// 主应用和分享面板共用重发入口，未获回执时先请用户核对收件端。
struct TSFileRetry: View {
    @ObservedObject var transfer: TSFileTransfer
    let peers: [TSTailscalePeer]
    var body: some View {
        if !transfer.busy, let item = transfer.retryName {
            Section {
                Button { transfer.rtry() } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(transfer.unconfirmed ? "未收到，重新发送" : "重新发送").font(TSTheme.menuFont)
                            TSScrollText(text: item, font: TSTheme.detailFont).foregroundColor(TSTheme.textSecondary)
                        }
                    } icon: { Image(systemName: "arrow.clockwise") }
                }.disabled(!transfer.cnrtry(peers))
                Button(transfer.unconfirmed ? "无需重发" : "放弃重试", role: transfer.unconfirmed ? nil : .destructive) { transfer.dscrd() }
            }
        }
    }
}

struct TSFileProgressView: View {
    @ObservedObject var transfer: TSFileTransfer

    // 保留零字节文件的实际大小。
    private func amt(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file, spellsOutZero: false))
    }

    var body: some View {
        let value = transfer.progress
        if value.total > 0 {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(value.done == value.total ? "正在确认" : value.title)
                    Spacer()
                    if let speed = value.speed, value.done < value.total {
                        Text("\(amt(speed))/秒").foregroundColor(TSTheme.textSecondary)
                    }
                }
                ProgressView(value: Double(value.done), total: Double(value.total))
                Text("\(amt(value.done)) / \(amt(value.total))").foregroundColor(TSTheme.textSecondary)
            }
            .font(TSTheme.detailFont).monospacedDigit()
            .accessibilityElement(children: .combine)
        } else {
            ProgressView(value.title)
        }
    }
}
