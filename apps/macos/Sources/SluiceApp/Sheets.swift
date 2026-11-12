import AppKit
import Charts
import ServiceManagement
import SwiftUI

/// Header shared by every sheet: an accent tile, a title and one line on what to do.
struct SheetHeader: View {
    let icon: String
    let title: String
    let detail: String
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            IconTile(symbol: icon, on: true, size: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(DS.sheetTitle)
                Text(detail).font(DS.small).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A labelled input on a soft well, used inside sheets.
struct SheetField: View {
    let label: String
    let prompt: String
    @Binding var text: String
    var multiline = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(DS.caption).foregroundStyle(DS.ink2)
            Group {
                if multiline {
                    ZStack(alignment: .topLeading) {
                        if text.isEmpty { Text(prompt).foregroundStyle(DS.ink3).lineLimit(1).truncationMode(.tail).allowsHitTesting(false) }
                        TextField("", text: $text, axis: .vertical).lineLimit(4...8)
                            .font(.system(size: 12.5, design: .monospaced))
                    }
                } else {
                    ZStack(alignment: .leading) {
                        if text.isEmpty { Text(prompt).foregroundStyle(DS.ink3).lineLimit(1).truncationMode(.tail).allowsHitTesting(false) }
                        TextField("", text: $text)
                    }
                }
            }
            .textFieldStyle(.plain)
            .font(DS.label)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .wellSurface(DS.well, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).strokeBorder(DS.wellStrong, lineWidth: 0.5))
        }
    }
}

/// Sheet footer: an error line if any, then cancel and the primary action.
struct SheetFooter: View {
    let error: String?
    var example: String?
    let primary: String
    let enabled: Bool
    var cancelEnabled = true
    let cancel: () -> Void
    let action: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let error { ErrorText(raw: error, example: example) }
            HStack(spacing: 8) {
                Spacer()
                Button("取消", action: cancel).keyboardShortcut(.cancelAction).disabled(!cancelEnabled).glassButton()
                Button(primary, action: action).disabled(!enabled).glassButton(prominent: true)
            }
        }
    }
}

struct AddNodeSheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "server.rack", title: "添加节点",
                        detail: "支持 SOCKS5、HTTP(S)、SS、Trojan、VMess、VLESS、AnyTLS 和 Hysteria2 分享链接或代理配置")
            SheetField(label: "分享链接或代理行", prompt: "例如 HK = ss, hk.example.com, 8388, encrypt-method=aes-256-gcm, password=…",
                       text: $input, multiline: true)
            SheetFooter(error: error, example: "HK = ss, hk.example.com, 8388, encrypt-method=aes-256-gcm, password=你的密码",
                        primary: busy ? "检查中…" : "添加", enabled: !busy && !input.isEmpty, cancel: { dismiss() }) {
                busy = true
                Task {
                    error = await core.addNode(input)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }
        .padding(28).fittedSheet(width: 540)
    }
}

struct AddSubscriptionSheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var filter = ""
    @State private var userAgent = ""
    @State private var intervalHours = 24
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "link", title: "添加订阅", detail: "只导入节点与流量、到期信息")
            SheetField(label: "订阅地址", prompt: "https://…", text: $url)
            HStack(alignment: .top, spacing: 12) {
                SheetField(label: "名称", prompt: "Subscription", text: $name)
                SheetField(label: "节点过滤（正则，可选）", prompt: "例如 香港|HK", text: $filter)
            }
            HStack(alignment: .top, spacing: 12) {
                SheetField(label: "User-Agent（可选）", prompt: "留空使用默认值", text: $userAgent)
                SubscriptionIntervalPicker(hours: $intervalHours)
            }
            SheetFooter(error: error, primary: busy ? "下载中…" : "添加", enabled: !busy && !url.isEmpty, cancel: { dismiss() }) {
                busy = true
                Task {
                    error = await core.addSubscription(name: name, url: url, filter: filter, userAgent: userAgent, intervalHours: intervalHours)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }
        .padding(28).fittedSheet(width: 560)
    }
}

// MARK: requests
