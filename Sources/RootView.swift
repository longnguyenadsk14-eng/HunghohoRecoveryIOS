import SwiftUI
import UIKit

/// Compatibility helper to avoid Xcode 16+ deprecation warnings on `.onChange(of:)`
/// while maintaining full iOS 16.0 minimum deployment target support.
private struct OnChangeCompat<Value: Equatable>: ViewModifier {
    let value: Value
    let action: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.onChange(of: value) { _, _ in action() }
        } else {
            content.onChange(of: value) { _ in action() }
        }
    }
}

struct RootView: View {
    @StateObject private var model = BLEManager()

    @State private var showGuide: Bool = true
    @State private var logCollapsed: Bool = false
    @State private var pairingCodeInput: String = ""
    @State private var showEraseConfirmSheet: Bool = false
    @State private var eraseConfirmInput: String = ""
    @State private var showDiagnosticsSheet: Bool = false
    @State private var diagnosticsReport: String = ""

    private let bgTop = Color(red: 0.06, green: 0.07, blue: 0.10)
    private let bgBottom = Color(red: 0.03, green: 0.04, blue: 0.06)
    private let cardBG = Color.white.opacity(0.055)
    private let cardBorder = Color.white.opacity(0.09)

    var body: some View {
        ZStack {
            LinearGradient(colors: [bgTop, bgBottom], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()

            VStack(spacing: 10) {
                headerBar
                if showGuide {
                    guideBanner
                }
                if model.readyForErase || model.isEngineBusy || !model.lastSessionResult.isEmpty {
                    sessionBanner
                }
                deviceListCard
                logCard
                actionControls
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 8)
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $model.awaitingPairingCode) {
            pairingCodeSheet
                .interactiveDismissDisabled(true)
        }
        .sheet(isPresented: $showEraseConfirmSheet) {
            eraseConfirmationSheet
                .interactiveDismissDisabled(true)
        }
        .sheet(isPresented: $showDiagnosticsSheet) {
            diagnosticsSheet
        }
        .modifier(OnChangeCompat(value: model.awaitingPairingCode) {
            if model.awaitingPairingCode {
                pairingCodeInput = ""
            }
        })
        .modifier(OnChangeCompat(value: model.readyForErase) {
            if !model.readyForErase && showEraseConfirmSheet {
                showEraseConfirmSheet = false
                eraseConfirmInput = ""
            }
        })
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(LinearGradient(
                        colors: [Color(red: 0.20, green: 0.50, blue: 0.98),
                                 Color(red: 0.36, green: 0.28, blue: 0.90)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ))
                Image(systemName: "iphone.radiowaves.left.and.right")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                Text("Hunghoho Recovery")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                Text("iOS Nearby Recovery · 2 bước tách biệt")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
            }

            Spacer()

            Text(model.statusText)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(statusPillColor)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(statusPillColor.opacity(0.16), in: Capsule())
                .lineLimit(1)

            Button {
                diagnosticsReport = SKDiagnostics.runCompatibilityProbe(instantiate: true)
                showDiagnosticsSheet = true
            } label: {
                Image(systemName: "wrench.and.screwdriver.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 30, height: 30)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }

    private var statusPillColor: Color {
        if model.readyForErase { return Color(red: 0.25, green: 0.85, blue: 0.48) }
        if model.engineStage == .failed { return Color(red: 0.96, green: 0.36, blue: 0.36) }
        if model.engineStage == .succeeded { return Color(red: 0.25, green: 0.85, blue: 0.48) }
        if model.isAnyActivityRunning { return Color(red: 0.35, green: 0.68, blue: 1.0) }
        return Color.white.opacity(0.75)
    }

    // MARK: - Guide Banner

    private var guideBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(Color(red: 0.35, green: 0.68, blue: 1.0))
                .padding(.top, 1)

            Text("Đưa máy đích về màn hình hoạt ảnh \"Đưa lại gần iPhone/iPad khác\" (nhớ RÚT CÁP USB). Nếu Quét Recovery không hiện máy, bấm Quét tất cả rồi bấm Tự tìm GATT.")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.78))
                .fixedSize(horizontal: false, vertical: true)

            Button {
                withAnimation(.easeOut(duration: 0.15)) { showGuide = false }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.45))
                    .padding(4)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(red: 0.16, green: 0.34, blue: 0.62).opacity(0.24),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color(red: 0.35, green: 0.68, blue: 1.0).opacity(0.28), lineWidth: 0.7))
    }

    // MARK: - Active Session / Result Banner

    private var sessionBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.readyForErase {
                HStack {
                    Label("ĐÃ GHÉP ĐÔI — SẴN SÀNG XÓA", systemImage: "checkmark.shield.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color(red: 0.25, green: 0.88, blue: 0.50))
                    Spacer()
                    Text("Còn \(model.readySecondsRemaining)s")
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color(red: 1.0, green: 0.78, blue: 0.28))
                }
                if !model.validatedConfig.isEmpty {
                    Text(basicConfigOneLine)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.78))
                }
                Text("Nhập mã 6 số chỉ mới ghép đôi. Bấm nút đỏ XÓA THIẾT BỊ và gõ XOA để gửi lệnh xóa.")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.72))
            } else if model.isEngineBusy {
                HStack(spacing: 8) {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .scaleEffect(0.8)
                        .tint(.white)
                    Text("Phiên SetupKit: \(model.statusText)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                    Spacer()
                }
            } else if !model.lastSessionResult.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: model.lastSessionSucceeded == true ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(model.lastSessionSucceeded == true ? .green : .orange)
                        .font(.system(size: 14))
                    Text(model.lastSessionResult)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.88))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(10)
        .background(
            (model.readyForErase
             ? Color(red: 0.14, green: 0.42, blue: 0.24).opacity(0.32)
             : Color.white.opacity(0.06)),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(
                    model.readyForErase ? Color.green.opacity(0.45) : cardBorder,
                    lineWidth: 0.8
                )
        )
    }

    private var basicConfigOneLine: String {
        let intent = model.validatedConfig["NeRDIntent"] ?? "?"
        let ver = model.validatedConfig["NeRDVersionKey"] ?? "?"
        let msg = model.validatedConfig["NeRDSupportsMessaging"] ?? "?"
        let oob = model.validatedConfig["NeRDSupportsOOBMessaging"] ?? "?"
        let eacs = model.validatedConfig["NeRDSupportsEACS"] ?? "?"
        return "Intent=\(intent) · v\(ver) · Msg=\(msg) · OOB=\(oob) · EACS=\(eacs)"
    }

    // MARK: - Device List Card

    private var deviceListCard: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Thiết bị ở gần (\(model.devices.count))")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer()
                if let sel = model.selectedDevice {
                    Text("Đã chọn: \(sel.shortID)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color(red: 0.42, green: 0.72, blue: 1.0))
                } else {
                    Text("Chưa chọn máy")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider().overlay(Color.white.opacity(0.08))

            if model.devices.isEmpty {
                VStack(spacing: 5) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 20))
                        .foregroundStyle(.white.opacity(0.3))
                    Text("Chưa thấy thiết bị nào. Bấm Quét Recovery hoặc Quét tất cả.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.5))
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 22)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(model.devices) { dev in
                            deviceRow(dev)
                        }
                    }
                    .padding(8)
                }
                .frame(maxHeight: logCollapsed ? 320 : 195)
            }
        }
        .background(cardBG, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(cardBorder, lineWidth: 0.7))
    }

    private func deviceRow(_ dev: NearbyRecoveryDevice) -> some View {
        let isSelected = model.selectedID == dev.id
        return Button {
            guard !model.isEngineBusy else { return }
            model.selectedID = dev.id
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(dev.isRecoveryCandidate ? Color.green : (dev.isAppleManufacturer ? Color.blue : Color.gray))
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(dev.displayTitle)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        if dev.isRecoveryAdv {
                            badge("RECOVERY 0x25", color: .green)
                        } else if dev.isGattRecommended {
                            badge("GATT ĐỀ XUẤT", color: .mint)
                        } else if dev.hasHAPService {
                            badge("HAP", color: .cyan)
                        } else if dev.isAppleManufacturer {
                            badge("Apple", color: .blue)
                        }
                    }

                    Text(dev.id)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.48))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 4)

                Text("\(dev.rssi) dBm")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(rssiColor(dev.rssi))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                isSelected ? Color(red: 0.22, green: 0.46, blue: 0.90).opacity(0.28) : Color.white.opacity(0.03),
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(isSelected ? Color(red: 0.38, green: 0.68, blue: 1.0) : Color.white.opacity(0.06),
                                  lineWidth: isSelected ? 1.2 : 0.6)
            )
        }
        .buttonStyle(.plain)
    }

    private func badge(_ title: String, color: Color) -> some View {
        Text(title)
            .font(.system(size: 9.5, weight: .bold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(color.opacity(0.18), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private func rssiColor(_ rssi: Int) -> Color {
        if rssi >= -58 { return .green }
        if rssi >= -75 { return .yellow }
        return .white.opacity(0.5)
    }

    // MARK: - Log Card

    private var logCard: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Nhật ký phiên")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer()
                Button {
                    UIPasteboard.general.string = model.logText
                    model.appendLog("Đã sao chép nhật ký vào bộ nhớ tạm.")
                } label: {
                    Text("Chép")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(red: 0.42, green: 0.72, blue: 1.0))
                }
                .buttonStyle(.plain)
                .padding(.trailing, 8)

                Button {
                    model.clearLog()
                } label: {
                    Text("Xóa log")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.5))
                }
                .buttonStyle(.plain)
                .padding(.trailing, 8)

                Button {
                    withAnimation(.easeOut(duration: 0.15)) { logCollapsed.toggle() }
                } label: {
                    Image(systemName: logCollapsed ? "chevron.down" : "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if !logCollapsed {
                Divider().overlay(Color.white.opacity(0.08))
                ScrollViewReader { proxy in
                    ScrollView {
                        Text(model.logText.isEmpty ? "Chưa có nhật ký…" : model.logText)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.82))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(9)
                            .id("logEnd")
                    }
                    .background(Color.black.opacity(0.28))
                    .modifier(OnChangeCompat(value: model.logText) {
                        proxy.scrollTo("logEnd", anchor: .bottom)
                    })
                }
            }
        }
        .frame(maxHeight: logCollapsed ? nil : .infinity)
        .background(cardBG, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(cardBorder, lineWidth: 0.7))
    }

    // MARK: - Action Controls

    private var actionControls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                actionButton("Quét Recovery", icon: "dot.radiowaves.left.and.right",
                             color: Color(red: 0.20, green: 0.48, blue: 0.94),
                             disabled: model.isEngineBusy) {
                    model.startScan(allDevices: false)
                }
                actionButton("Quét tất cả", icon: "antenna.radiowaves.left.and.right",
                             color: Color(red: 0.14, green: 0.56, blue: 0.74),
                             disabled: model.isEngineBusy) {
                    model.startScan(allDevices: true)
                }
                actionButton("Tự tìm GATT", icon: "scope",
                             color: Color(red: 0.30, green: 0.40, blue: 0.86),
                             disabled: model.isEngineBusy || model.devices.isEmpty) {
                    model.autoFindRecoveryDevice()
                }
            }

            HStack(spacing: 8) {
                actionButton("Nhận diện", icon: "person.text.rectangle",
                             color: Color(red: 0.16, green: 0.58, blue: 0.48),
                             disabled: model.selectedID == nil || model.isEngineBusy) {
                    model.identifySelectedDevice()
                }
                actionButton("Dừng / Ngắt", icon: "stop.fill",
                             color: Color(red: 0.45, green: 0.45, blue: 0.50),
                             disabled: !model.isAnyActivityRunning) {
                    model.stopAll()
                }
            }

            /* Two-Stage Primary Actions */
            HStack(spacing: 8) {
                actionButton("1. GHÉP ĐÔI", icon: "link.badge.plus",
                             color: Color(red: 0.18, green: 0.58, blue: 0.36),
                             disabled: model.selectedID == nil || model.isEngineBusy) {
                    model.startPairingSelectedDevice()
                }
                actionButton("2. XÓA THIẾT BỊ", icon: "trash.fill",
                             color: Color(red: 0.85, green: 0.20, blue: 0.22),
                             disabled: !model.readyForErase) {
                    eraseConfirmInput = ""
                    showEraseConfirmSheet = true
                }
            }
        }
    }

    private func actionButton(_ title: String,
                              icon: String,
                              color: Color,
                              disabled: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                Text(title)
                    .font(.system(size: 12.5, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 11)
            .padding(.horizontal, 6)
            .background(disabled ? color.opacity(0.26) : color,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .foregroundStyle(disabled ? Color.white.opacity(0.45) : Color.white)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    // MARK: - Sheet 1: 6-Digit Pairing Code

    private var pairingCodeSheet: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 34))
                .foregroundStyle(Color(red: 0.30, green: 0.65, blue: 1.0))

            Text("Nhập mã ghép đôi 6 số")
                .font(.system(size: 19, weight: .bold))

            Text("Nhìn màn hình thiết bị đích và nhập đúng 6 chữ số đang hiển thị.\nBước này CHỈ ghép đôi & kiểm tra cấu hình — CHƯA xóa máy.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            TextField("000000", text: $pairingCodeInput)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.center)
                .font(.system(size: 30, weight: .bold, design: .monospaced))
                .padding(.vertical, 12)
                .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .modifier(OnChangeCompat(value: pairingCodeInput) {
                    let filtered = pairingCodeInput.filter { $0 >= "0" && $0 <= "9" }
                    if filtered.count > 6 {
                        pairingCodeInput = String(filtered.prefix(6))
                    } else if filtered != pairingCodeInput {
                        pairingCodeInput = filtered
                    }
                })

            HStack(spacing: 12) {
                Button("Hủy phiên") {
                    model.stopAll()
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .foregroundStyle(.white)

                Button("Gửi mã 6 số") {
                    model.submitPairingCode(pairingCodeInput)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(pairingCodeInput.count == 6 ? Color.blue : Color.blue.opacity(0.3),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .foregroundStyle(.white)
                .disabled(pairingCodeInput.count != 6)
            }
            .font(.system(size: 15, weight: .bold))
        }
        .padding(22)
        .preferredColorScheme(.dark)
        .presentationDetents([.medium])
    }

    // MARK: - Sheet 2: Explicit XOA Erase Confirmation

    private var eraseConfirmationSheet: some View {
        let isConfirmed = HHRecoveryEngine.isValidEraseConfirmation(eraseConfirmInput)
        return VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 34))
                .foregroundStyle(.red)

            Text("Xác nhận XÓA THIẾT BỊ")
                .font(.system(size: 19, weight: .bold))
                .foregroundStyle(.white)

            VStack(alignment: .leading, spacing: 5) {
                Text("• Xóa sạch toàn bộ dữ liệu trên máy đích (giữ nguyên phiên bản iOS hiện tại).")
                Text("• KHÔNG bỏ qua khóa kích hoạt iCloud (Activation Lock) — sau khi xóa vẫn cần tài khoản Apple của chính chủ.")
                Text("• Chỉ gửi duy nhất 1 lệnh NeRDCommandEACS, không tự thử lại.")
                Text("• Thời gian còn lại của phiên ghép đôi: \(model.readySecondsRemaining) giây.")
                    .foregroundStyle(.yellow)
            }
            .font(.system(size: 12))
            .foregroundStyle(.white.opacity(0.85))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            if let id = model.selectedID {
                Text("UUID: \(id)\n\(basicConfigOneLine)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Gõ chính xác chữ XOA (in hoa) để mở khóa nút xóa:")
                    .font(.system(size: 12.5, weight: .semibold))
                TextField("Nhập XOA", text: $eraseConfirmInput)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled(true)
                    .multilineTextAlignment(.center)
                    .font(.system(size: 20, weight: .bold, design: .monospaced))
                    .padding(.vertical, 10)
                    .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            HStack(spacing: 12) {
                Button("Hủy") {
                    showEraseConfirmSheet = false
                    eraseConfirmInput = ""
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .foregroundStyle(.white)

                Button("GỬI LỆNH XÓA") {
                    let ok = model.confirmAndSendErase(confirmationText: eraseConfirmInput)
                    if ok {
                        showEraseConfirmSheet = false
                        eraseConfirmInput = ""
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(isConfirmed ? Color.red : Color.red.opacity(0.28),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .foregroundStyle(isConfirmed ? .white : .white.opacity(0.45))
                .disabled(!isConfirmed)
            }
            .font(.system(size: 15, weight: .bold))
        }
        .padding(20)
        .preferredColorScheme(.dark)
        .presentationDetents([.large])
    }

    // MARK: - Sheet 3: System & SetupKit Diagnostics

    private var diagnosticsSheet: some View {
        NavigationStack {
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    actionButton("Chạy lại kiểm tra", icon: "arrow.clockwise", color: .blue) {
                        diagnosticsReport = SKDiagnostics.runCompatibilityProbe(instantiate: true)
                    }
                    actionButton("Dry-Run SetupKit", icon: "checkmark.seal", color: .green, disabled: model.isEngineBusy) {
                        showDiagnosticsSheet = false
                        model.runDryRunSelfCheck()
                    }
                }
                .padding(.horizontal, 14)

                ScrollView {
                    Text(diagnosticsReport)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.88))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 14)
            }
            .padding(.top, 10)
            .padding(.bottom, 14)
            .background(bgTop.ignoresSafeArea())
            .navigationTitle("Kiểm tra tương thích iOS")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Chép") {
                        UIPasteboard.general.string = diagnosticsReport
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Đóng") {
                        showDiagnosticsSheet = false
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
