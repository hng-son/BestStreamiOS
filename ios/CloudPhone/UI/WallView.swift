import SwiftUI

struct WallView: View {
    @ObservedObject var vm: AppViewModel
    @State private var menuOpen = false
    @State private var showCustomModal = false

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            CPTheme.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                if vm.enabledAccounts.count > 1 {
                    accountChipsBar
                }

                let list = vm.filteredDevices
                if vm.isRefreshing && list.isEmpty {
                    Spacer()
                    VStack(spacing: 10) {
                        ProgressView().tint(CPTheme.accent)
                        Text("Đang tải...")
                            .font(.system(size: 14))
                            .foregroundColor(CPTheme.textSub)
                    }
                    Spacer()
                } else if list.isEmpty {
                    Spacer()
                    VStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 14)
                                .fill(CPTheme.surface)
                                .overlay(RoundedRectangle(cornerRadius: 14).stroke(CPTheme.border, lineWidth: 1))
                                .frame(width: 48, height: 48)
                            Image(systemName: "iphone")
                                .font(.system(size: 20))
                                .foregroundColor(CPTheme.textSub)
                        }
                        Text("Chưa có máy")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(CPTheme.text)
                        Button {
                            Task { await vm.refreshDevices(silent: false) }
                        } label: {
                            Text("Tải lại")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(CPTheme.accentFg)
                                .padding(.horizontal, 18)
                                .frame(height: 40)
                                .background(CPTheme.accent)
                                .cornerRadius(10)
                        }
                    }
                    Spacer()
                } else {
                    ScrollView {
                        let cols = Array(repeating: GridItem(.flexible(), spacing: 8), count: vm.prefs.gridColumns)
                        LazyVGrid(columns: cols, spacing: 8) {
                            ForEach(list) { dev in
                                DeviceCardView(
                                    device: dev,
                                    livePreview: vm.prefs.gridLive,
                                    isLocked: vm.lockedKeys.contains(dev.key),
                                    controller: (vm.prefs.gridLive && dev.online) ? vm.acquireStream(for: dev) : nil,
                                    onTap: { vm.openDevice(dev) }
                                )
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, 8)
                        .padding(.bottom, 76)
                    }
                }
            }

            // Wall FAB
            Button {
                menuOpen.toggle()
            } label: {
                Image(systemName: menuOpen ? "xmark" : "line.3.horizontal")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(CPTheme.accentFg)
                    .frame(width: 44, height: 44)
                    .background(CPTheme.accent)
                    .cornerRadius(12)
            }
            .padding(.trailing, 14)
            .padding(.bottom, 14)

            if menuOpen {
                Color.black.opacity(0.55)
                    .ignoresSafeArea()
                    .onTapGesture { menuOpen = false }

                wallMenuPopup
                    .padding(.trailing, 14)
                    .padding(.bottom, 66)
            }

            if showCustomModal {
                CustomDeviceModal(vm: vm, isPresented: $showCustomModal)
            }
        }
    }

    private var accountChipsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                chipButton(
                    title: "Tất cả (\(vm.devices.count + vm.customDevices.count))",
                    dot: nil,
                    active: vm.selectedAccountId == nil
                ) {
                    vm.selectedAccountId = nil
                }

                ForEach(vm.enabledAccounts) { acc in
                    let cnt = vm.accountCounts[acc.id] ?? vm.devices.filter { $0.accountId == acc.id }.count
                    let active = vm.selectedAccountId == acc.id
                    chipButton(
                        title: "\(acc.username) (\(cnt))",
                        dot: active ? CPTheme.accentFg : CPTheme.accountDot(acc.colorIndex),
                        active: active
                    ) {
                        vm.selectedAccountId = active ? nil : acc.id
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }

    private func chipButton(title: String, dot: Color?, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let dot = dot {
                    Circle().fill(dot).frame(width: 7, height: 7)
                }
                Text(title)
                    .font(.system(size: 12, weight: active ? .semibold : .medium))
            }
            .foregroundColor(active ? CPTheme.accentFg : CPTheme.textSub)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(active ? CPTheme.accent : CPTheme.surface)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(active ? CPTheme.accent : CPTheme.border, lineWidth: 1))
            .cornerRadius(8)
        }
    }

    private var wallMenuPopup: some View {
        VStack(spacing: 4) {
            wallMenuRow(icon: "person", label: "Tài khoản", value: "\(vm.enabledAccounts.count)") {
                menuOpen = false
                vm.screen = .accounts
            }
            wallMenuRow(icon: "iphone", label: "Máy riêng", value: "\(vm.customDevices.count)") {
                menuOpen = false
                showCustomModal = true
            }
            wallMenuRow(icon: "arrow.clockwise", label: "Tải lại", value: "") {
                menuOpen = false
                Task {
                    await vm.syncPersonalDevice(explicitToken: nil, silent: false)
                    await vm.refreshDevices(silent: false)
                }
            }
            wallMenuRow(
                icon: vm.prefs.gridLive ? "video" : "video.slash",
                label: "Xem trước",
                value: vm.prefs.gridLive ? "Bật" : "Tắt",
                valueGreen: vm.prefs.gridLive
            ) {
                menuOpen = false
                vm.prefs.gridLive.toggle()
                vm.savePrefs()
                if !vm.prefs.gridLive {
                    StreamSessionPool.shared.pauseAll()
                }
            }
            wallMenuRow(icon: "square.grid.2x2", label: "Hiển thị", value: "\(vm.prefs.gridColumns) cột") {
                menuOpen = false
                vm.prefs.gridColumns = vm.prefs.gridColumns == 2 ? 3 : 2
                vm.savePrefs()
            }
        }
        .padding(6)
        .frame(width: 226)
        .background(CPTheme.surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CPTheme.border, lineWidth: 1))
        .cornerRadius(14)
    }

    private func wallMenuRow(icon: String, label: String, value: String, valueGreen: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 15))
                    .foregroundColor(CPTheme.textSub)
                    .frame(width: 20)
                Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(CPTheme.text)
                Spacer()
                if !value.isEmpty {
                    Text(value)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(valueGreen ? CPTheme.ok : CPTheme.textSub)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 42)
            .contentShape(Rectangle())
        }
    }
}

private struct DeviceCardView: View {
    let device: CloudDevice
    let livePreview: Bool
    let isLocked: Bool
    let controller: StreamController?
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 0) {
                ZStack {
                    Color.black
                    if livePreview, let ctrl = controller {
                        DeviceLivePreviewContent(controller: ctrl, device: device)
                    } else {
                        VStack(spacing: 6) {
                            Image(systemName: device.online ? "play.fill" : "power")
                                .font(.system(size: 18))
                                .foregroundColor(CPTheme.textSub)
                            Text(device.online ? "Mở" : device.status)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(CPTheme.textSub)
                        }
                        VStack {
                            HStack {
                                cardSourcePill
                                Spacer()
                            }
                            .padding(6)
                            Spacer()
                        }
                    }
                }
                .aspectRatio(9.0 / 16.0, contentMode: .fit)
                .clipped()

                HStack(spacing: 5) {
                    if isLocked {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 11))
                            .foregroundColor(CPTheme.warn)
                    }
                    Text(device.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(CPTheme.text)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Text(device.model)
                        .font(.system(size: 10))
                        .foregroundColor(CPTheme.textSub)
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 8)
                .background(CPTheme.surface)
                .overlay(Rectangle().frame(height: 1).foregroundColor(CPTheme.border), alignment: .top)
            }
            .background(CPTheme.surface)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(CPTheme.border, lineWidth: 1))
            .cornerRadius(12)
        }
        .buttonStyle(.plain)
    }

    private var cardSourcePill: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(device.online ? CPTheme.ok : CPTheme.err)
                .frame(width: 6, height: 6)
            Text(device.isCustom ? "Máy riêng" : device.accountLabel)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(CPTheme.text)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(CPTheme.bg.opacity(0.78))
        .cornerRadius(6)
    }
}

private struct DeviceLivePreviewContent: View {
    @ObservedObject var controller: StreamController
    let device: CloudDevice

    var body: some View {
        ZStack {
            NativeVideoSurface(
                controller: controller,
                interactive: false,
                touchLocked: true,
                fitMode: .fit,
                gpuMode: .off,
                videoWidth: controller.telemetry.videoWidth,
                videoHeight: controller.telemetry.videoHeight
            )
            VStack {
                HStack(spacing: 4) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(device.online ? CPTheme.ok : CPTheme.err)
                            .frame(width: 6, height: 6)
                        Text(device.isCustom ? "Máy riêng" : device.accountLabel)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(CPTheme.text)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(CPTheme.bg.opacity(0.78))
                    .cornerRadius(6)

                    Spacer()

                    if controller.telemetry.state == .standby {
                        Text("Đang ngắt")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(CPTheme.warn)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(CPTheme.bg.opacity(0.78))
                            .cornerRadius(6)
                    } else if controller.telemetry.fps > 0 {
                        Text("\(controller.telemetry.fps)fps")
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundColor(CPTheme.ok)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(CPTheme.bg.opacity(0.78))
                            .cornerRadius(6)
                    }
                }
                .padding(6)
                Spacer()
            }
        }
    }
}

struct CustomDeviceModal: View {
    @ObservedObject var vm: AppViewModel
    @Binding var isPresented: Bool

    @State private var name: String = ""
    @State private var syncUrl: String = ""
    @State private var url: String = ""
    @State private var token: String = ""
    @State private var loading = false

    var body: some View {
        ZStack {
            Color.black.opacity(0.6)
                .ignoresSafeArea()
                .onTapGesture { isPresented = false }

            VStack(spacing: 10) {
                HStack {
                    Text("Máy riêng")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(CPTheme.text)
                    Spacer()
                    Button { isPresented = false } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(CPTheme.textSub)
                            .frame(width: 34, height: 34)
                            .background(CPTheme.elevated)
                            .cornerRadius(9)
                    }
                }

                styledField("Tên máy", text: $name)
                styledField("Link đồng bộ (tùy chọn)", text: $syncUrl)
                styledField("Link kết nối trực tiếp (nếu không dùng đồng bộ)", text: $url)
                styledField("Mã kết nối", text: $token)

                HStack(spacing: 8) {
                    Button { isPresented = false } label: {
                        Text("Đóng")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(CPTheme.text)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .background(CPTheme.elevated)
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(CPTheme.border, lineWidth: 1))
                            .cornerRadius(10)
                    }

                    Button {
                        Task { await saveAction() }
                    } label: {
                        Text(loading ? "Đang lấy link..." : "Lưu")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(CPTheme.accentFg)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .background(CPTheme.accent)
                            .cornerRadius(10)
                    }
                    .disabled(loading)
                }

                if !vm.customDevices.isEmpty {
                    Button {
                        vm.removeCustomDevices()
                        isPresented = false
                    } label: {
                        Text("Xóa máy")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(CPTheme.err)
                            .frame(maxWidth: .infinity)
                            .frame(height: 40)
                            .background(CPTheme.err.opacity(0.14))
                            .cornerRadius(10)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: 330)
            .background(CPTheme.surface)
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(CPTheme.border, lineWidth: 1))
            .cornerRadius(14)
            .padding(.horizontal, 16)
        }
        .onAppear {
            name = vm.customDevices.first?.name ?? "Pixel 3"
            syncUrl = ApiClient.syncEndpoint
            url = vm.customDevices.first?.domain ?? ""
            token = vm.customDevices.first?.token ?? ""
        }
    }

    private func styledField(_ placeholder: String, text: Binding<String>) -> some View {
        TextField("", text: text, prompt: Text(placeholder).foregroundColor(CPTheme.textSub))
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .font(.system(size: 15))
            .foregroundColor(CPTheme.text)
            .padding(.horizontal, 12)
            .frame(height: 44)
            .background(CPTheme.elevated)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(CPTheme.border, lineWidth: 1))
            .cornerRadius(10)
    }

    private func saveAction() async {
        let cleanSync = syncUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(cleanSync, forKey: "cp_sync_endpoint_v1")
        let rawUrl = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTok = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let dev: CloudDevice?
        if rawUrl.isEmpty && !rawTok.isEmpty {
            loading = true
            dev = await vm.syncPersonalDevice(explicitToken: rawTok, silent: false)
            loading = false
            if dev == nil {
                vm.showToast("Chưa có link hoặc sai mã", tone: CPTheme.err)
                return
            }
        } else {
            dev = vm.upsertCustomDevice(name: name, rawUrl: rawUrl, token: rawTok)
            if dev == nil {
                vm.showToast("Cần nhập link hoặc mã kết nối", tone: CPTheme.err)
                return
            }
        }
        isPresented = false
        if let d = dev {
            vm.openDevice(d)
        }
    }
}
