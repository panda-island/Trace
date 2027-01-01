import NetworkExtension
import SwiftUI

struct LimiterDashboard: View {
    @Environment(\.scenePhase) private var phase
    @StateObject private var controller = LimiterController()
    @State private var editingRates = false
    private let accent = Color.teal

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    statusPanel
                    bandwidthPanel
                    Label("流量由裝置上的 VPN 轉送。Trace Limiter 不解密 HTTPS、不安裝憑證，也不記錄流量或連線資訊。", systemImage: "lock.shield")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: 540)
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .background(alignment: .top) {
                LinearGradient(colors: [accent.opacity(0.18), .clear], startPoint: .topLeading, endPoint: .bottomTrailing)
                    .frame(height: 360)
                    .ignoresSafeArea()
                    .accessibilityHidden(true)
            }
            .navigationTitle("Trace Limiter")
        }
        .tint(accent)
        .onChange(of: phase, initial: true) { _, phase in
            if phase == .active { controller.activate() }
            if phase == .background { controller.pauseNetworkDisplay() }
        }
        .sheet(isPresented: $editingRates) { RateEditor(controller: controller) }
        .alert("Trace Limiter", isPresented: Binding(
            get: { controller.errorMessage != nil },
            set: { if !$0 { controller.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(controller.errorMessage ?? "")
        }
    }

    private var statusPanel: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(networkLabel, systemImage: networkIcon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(accent)
            Text(statusTitle)
                .font(.system(.largeTitle, design: .rounded, weight: .bold))
            Text(statusDetail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            activationButton
            if controller.enabled, !controller.onDemandConfigured, !controller.busy {
                Button("重新設定 VPN") {
                    Task { await controller.retryVPNSetup() }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(StatusSurface())
    }

    @ViewBuilder private var activationButton: some View {
        let button = Button {
            Task { await controller.setEnabled(!controller.enabled) }
        } label: {
            Label(controller.enabled ? "關閉自動限速" : "開啟自動限速", systemImage: "power")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
        }
        .disabled(controller.busy)
        .controlSize(.large)
        if #available(iOS 26, *) {
            button.buttonStyle(.glassProminent)
        } else {
            button.buttonStyle(.borderedProminent)
        }
    }

    private var bandwidthPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("LTE 頻寬上限").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("編輯", systemImage: "slider.horizontal.3") { editingRates = true }
                    .font(.subheadline.weight(.semibold))
                    .disabled(controller.busy)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { rateTiles }
                VStack(spacing: 12) { rateTiles }
            }
        }
    }

    @ViewBuilder private var rateTiles: some View {
        RateTile(title: "下載", icon: "arrow.down", value: controller.rates.download, color: accent)
        RateTile(title: "上傳", icon: "arrow.up", value: controller.rates.upload, color: accent)
    }

    private var statusTitle: String {
        if !controller.enabled, controller.onDemandConfigured { return "正在關閉自動限速" }
        guard controller.enabled else { return "自動限速已關閉" }
        guard controller.onDemandConfigured else {
            return controller.busy ? "正在設定 VPN" : "等待 VPN 設定"
        }
        switch controller.network {
        case .lte where controller.status == .connected: return "LTE 限速中"
        case .lte: return "等待 VPN 連線"
        case .wifi, .fiveG, .other, .otherCellular: return "自動限速待命"
        case .offline: return "等待網路連線"
        case .waiting, .unidentifiedCellular: return "正在確認網路類型"
        }
    }

    private var statusDetail: String {
        if !controller.enabled { return "開啟後，Trace Limiter 會在背景偵測 4G LTE 並套用頻寬上限。" }
        if !controller.onDemandConfigured { return "請允許 iOS 加入本機 VPN 設定，讓自動限速能在背景運作。" }
        switch controller.network {
        case .wifi: return "Wi‑Fi 目前不限速。切回 4G LTE 時會自動限速。"
        case .fiveG: return "5G 目前不限速。切回 4G LTE 時會自動限速。"
        case .unidentifiedCellular: return "iOS 尚未提供目前數據門號的網路類型。"
        default: return "頻寬上限只會在偵測到 4G LTE 時生效。"
        }
    }

    private var networkLabel: String {
        switch controller.network {
        case .waiting: "偵測中"
        case .offline: "離線"
        case .wifi: "Wi‑Fi"
        case .lte: "4G LTE"
        case .fiveG: "5G"
        case .otherCellular, .unidentifiedCellular: "行動數據"
        case .other: "其他網路"
        }
    }

    private var networkIcon: String {
        switch controller.network {
        case .wifi: "wifi"
        case .lte, .fiveG, .otherCellular, .unidentifiedCellular: "cellularbars"
        case .offline: "network.slash"
        case .other, .waiting: "network"
        }
    }
}

private struct StatusSurface: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            GlassEffectContainer {
                content.glassEffect(.regular, in: .rect(cornerRadius: 30))
            }
        } else {
            content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 30))
        }
    }
}

private struct RateTile: View {
    let title: String
    let icon: String
    let value: Double
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon).font(.subheadline).foregroundStyle(color)
            Text(value, format: .number.precision(.fractionLength(0 ... 2)))
                .font(.system(.title, design: .rounded, weight: .semibold))
                .monospacedDigit()
            Text("Mbps").font(.caption).foregroundStyle(.secondary)
        }
        .frame(minWidth: 86, maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 20))
        .accessibilityElement(children: .combine)
    }
}

private struct RateEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var controller: LimiterController
    @State private var download = ""
    @State private var upload = ""

    private var draft: LimiterSettings? {
        guard let down = try? Double(download, format: .number),
              let up = try? Double(upload, format: .number) else { return nil }
        let settings = LimiterSettings(download: down, upload: up)
        return settings.isValid ? settings : nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("下載（Mbps）", text: $download).keyboardType(.decimalPad)
                    TextField("上傳（Mbps）", text: $upload).keyboardType(.decimalPad)
                } header: {
                    Text("4G LTE")
                } footer: {
                    Text("下載與上傳可各自設定為 0.1 至 1,000 Mbps。")
                }
            }
            .navigationTitle("編輯頻寬")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("儲存") {
                        guard let draft else { return }
                        Task { if await controller.saveRates(draft) { dismiss() } }
                    }
                    .disabled(draft == nil || controller.busy)
                }
            }
            .onAppear {
                download = controller.rates.download.formatted(.number)
                upload = controller.rates.upload.formatted(.number)
            }
        }
    }
}
