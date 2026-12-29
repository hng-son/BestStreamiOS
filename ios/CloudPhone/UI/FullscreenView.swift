import SwiftUI
import UIKit

struct FullscreenView: View {
    @ObservedObject var vm: AppViewModel
    let initialDevice: CloudDevice

    @State private var currentDevice: CloudDevice
    @State private var activeController: StreamController?

    @State private var menuOpen = false
    @State private var switcherOpen = false
    @State private var textModalOpen = false
    @State private var textDraft = ""

    @State private var bubblesDimmed = false
    @State private var dimWorkItem: DispatchWorkItem?

    init(vm: AppViewModel, device: CloudDevice) {
        self.vm = vm
        self.initialDevice = device
        self._currentDevice = State(initialValue: device)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()
                EdgeGestureDeferringHost()
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)

                if let ctrl = activeController {
                    FullscreenStreamCanvas(
                        controller: ctrl,
                        touchLocked: vm.lockedKeys.contains(currentDevice.key),
                        fitMode: vm.prefs.fsMode,
                        gpuMode: vm.prefs.gpuMode,
                        showHud: vm.prefs.showHud
                    )
                    .id(currentDevice.key)
                    .ignoresSafeArea()
                } else {
                    Text("Không có đường dẫn stream")
                        .font(.system(size: 13))
                        .foregroundColor(CPTheme.err)
                }

                // 3 Independent Draggable Auto-Dim Floating Bubbles
                draggableBubble(
                    pos: $vm.prefs.menuPos,
                    geo: geo,
                    dimmed: bubblesDimmed,
                    isLocked: false
                ) {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(CPTheme.text)
                            .frame(width: 40, height: 40)
                        if let ctrl = activeController {
                            MenuStatusDot(controller: ctrl)
                        } else {
                            Circle()
                                .fill(CPTheme.err)
                                .frame(width: 7, height: 7)
                                .overlay(Circle().stroke(CPTheme.surface, lineWidth: 1.5))
                                .offset(x: -5, y: 5)
                        }
                    }
                } onTap: {
                    Haptics.light()
                    switcherOpen = false
                    textModalOpen = false
                    menuOpen.toggle()
                    wakeBubbles()
                }

                let locked = vm.lockedKeys.contains(currentDevice.key)
                draggableBubble(
                    pos: $vm.prefs.lockPos,
                    geo: geo,
                    dimmed: bubblesDimmed,
                    isLocked: locked
                ) {
                    Image(systemName: locked ? "lock.fill" : "lock.open")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(locked ? CPTheme.accentFg : CPTheme.text)
                        .frame(width: 40, height: 40)
                } onTap: {
                    Haptics.medium()
                    vm.toggleLock(for: currentDevice.key)
                    wakeBubbles()
                }

                draggableBubble(
                    pos: $vm.prefs.switchPos,
                    geo: geo,
                    dimmed: bubblesDimmed,
                    isLocked: false
                ) {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(CPTheme.text)
                        .frame(width: 40, height: 40)
                } onTap: {
                    Haptics.light()
                    menuOpen = false
                    textModalOpen = false
                    switcherOpen.toggle()
                    wakeBubbles()
                }

                // Popups
                if menuOpen {
                    Color.black.opacity(0.56).ignoresSafeArea().onTapGesture {
                        menuOpen = false
                        wakeBubbles()
                    }
                    controlMenuCard(isLandscape: geo.size.width > geo.size.height)
                }

                if switcherOpen {
                    Color.black.opacity(0.56).ignoresSafeArea().onTapGesture {
                        switcherOpen = false
                        wakeBubbles()
                    }
                    switcherCard
                }

                if textModalOpen {
                    Color.black.opacity(0.56).ignoresSafeArea().onTapGesture {
                        textModalOpen = false
                        wakeBubbles()
                    }
                    textInputModal
                }
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            bindDevice(initialDevice, showToast: false)
            wakeBubbles()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            dimWorkItem?.cancel()
            activeController?.setAudioEnabled(false)
            activeController?.setWakeWanted(false)
            LowLatencyAudioEngine.shared.setLevel(.off)
            if vm.screen != .fullscreen {
                StreamSessionPool.shared.clearFocus()
            }
        }
    }

    private func bindDevice(_ dev: CloudDevice, showToast: Bool) {
        activeController?.setAudioEnabled(false)
        activeController?.setWakeWanted(false)

        currentDevice = dev
        vm.focusedDevice = dev

        StreamSessionPool.shared.focusOnly(dev.key)
        let ctrl = vm.acquireStream(for: dev)
        activeController = ctrl

        let wantAudio = dev.isCustom && vm.prefs.audioLevel != .off && ctrl != nil
        LowLatencyAudioEngine.shared.setLevel(wantAudio ? vm.prefs.audioLevel : .off)
        if let c = ctrl {
            if dev.isCustom { c.setWakeWanted(true) }
            c.setAudioEnabled(wantAudio)
        }

        if showToast {
            let locked = vm.lockedKeys.contains(dev.key)
            vm.showToast(locked ? "\(dev.name) (Đã khóa)" : dev.name, tone: locked ? CPTheme.warn : CPTheme.border)
        }
    }

    private func wakeBubbles() {
        dimWorkItem?.cancel()
        withAnimation(.easeOut(duration: 0.15)) {
            bubblesDimmed = false
        }
        if menuOpen || switcherOpen || textModalOpen { return }
        let work = DispatchWorkItem {
            if !menuOpen && !switcherOpen && !textModalOpen {
                withAnimation(.easeOut(duration: 0.25)) {
                    bubblesDimmed = true
                }
            }
        }
        dimWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func draggableBubble<Content: View>(
        pos: Binding<BubbleRatioPos>,
        geo: GeometryProxy,
        dimmed: Bool,
        isLocked: Bool,
        @ViewBuilder content: () -> Content,
        onTap: @escaping () -> Void
    ) -> some View {
        let size: CGFloat = 40
        let pad: CGFloat = 8
        let minX = geo.safeAreaInsets.leading + pad + size / 2
        let maxX = max(minX, geo.size.width - geo.safeAreaInsets.trailing - pad - size / 2)
        let minY = geo.safeAreaInsets.top + pad + size / 2
        let maxY = max(minY, geo.size.height - geo.safeAreaInsets.bottom - pad - size / 2)

        let curX = minX + (maxX - minX) * CGFloat(min(1, max(0, pos.wrappedValue.rx)))
        let curY = minY + (maxY - minY) * CGFloat(min(1, max(0, pos.wrappedValue.ry)))

        return content()
            .background(isLocked ? CPTheme.warn : CPTheme.surface.opacity(0.92))
            .overlay(Circle().stroke(isLocked ? CPTheme.warn : Color(hex: 0x3A3F4B), lineWidth: 1))
            .clipShape(Circle())
            .opacity(dimmed ? (isLocked ? 0.65 : 0.42) : 1.0)
            .position(x: curX, y: curY)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        wakeBubbles()
                        if abs(value.translation.width) > 4 || abs(value.translation.height) > 4 {
                            let nx = min(maxX, max(minX, value.location.x))
                            let ny = min(maxY, max(minY, value.location.y))
                            pos.wrappedValue.rx = maxX > minX ? Double((nx - minX) / (maxX - minX)) : 1
                            pos.wrappedValue.ry = maxY > minY ? Double((ny - minY) / (maxY - minY)) : 0.45
                        }
                    }
                    .onEnded { value in
                        if abs(value.translation.width) <= 5 && abs(value.translation.height) <= 5 {
                            onTap()
                        } else {
                            vm.savePrefs()
                            wakeBubbles()
                        }
                    }
            )
    }

    private func controlMenuCard(isLandscape: Bool) -> some View {
        ScrollView {
            VStack(spacing: isLandscape ? 8 : 10) {
                // Header
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(currentDevice.name)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(CPTheme.text)
                            .lineLimit(1)
                        if let ctrl = activeController {
                            LiveStatsSubtitle(controller: ctrl, device: currentDevice)
                        }
                    }
                    Spacer()
                    Button {
                        vm.prefs.showHud.toggle()
                        vm.savePrefs()
                        Haptics.light()
                    } label: {
                        Image(systemName: vm.prefs.showHud ? "speedometer" : "gauge.with.dots.needle.0percent")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(vm.prefs.showHud ? CPTheme.accentFg : CPTheme.textSub)
                            .frame(width: 34, height: 34)
                            .background(vm.prefs.showHud ? CPTheme.accent : CPTheme.elevated)
                            .cornerRadius(9)
                    }
                    Button {
                        menuOpen = false
                        wakeBubbles()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(CPTheme.textSub)
                            .frame(width: 34, height: 34)
                            .background(CPTheme.elevated)
                            .cornerRadius(9)
                    }
                }

                // Segmented Fit / Fill toggle
                HStack(spacing: 4) {
                    segButton(icon: "rectangle.inset.filled", title: "Màn: Vừa", active: vm.prefs.fsMode == .fit) {
                        Haptics.light()
                        vm.prefs.fsMode = .fit
                        vm.savePrefs()
                    }
                    segButton(icon: "rectangle.fill", title: "Màn: Tràn", active: vm.prefs.fsMode == .fill) {
                        Haptics.light()
                        vm.prefs.fsMode = .fill
                        vm.savePrefs()
                    }
                }
                .padding(3)
                .background(CPTheme.bg)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(CPTheme.border, lineWidth: 1))
                .cornerRadius(10)

                // Metal GPU CAS + Vivid OLED Enhancer (0% Main Thread blocking)
                HStack(spacing: 4) {
                    ForEach(GpuEnhanceMode.allCases, id: \.self) { m in
                        Button {
                            Haptics.light()
                            vm.prefs.gpuMode = m
                            vm.savePrefs()
                        } label: {
                            Text(m.label)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(vm.prefs.gpuMode == m ? CPTheme.accentFg : CPTheme.textSub)
                                .frame(maxWidth: .infinity)
                                .frame(height: 30)
                                .background(vm.prefs.gpuMode == m ? CPTheme.accent : Color.clear)
                                .cornerRadius(7)
                        }
                    }
                }
                .padding(3)
                .background(CPTheme.bg)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(CPTheme.border, lineWidth: 1))
                .cornerRadius(10)

                // Action Grid (3 cols portrait, 5 cols landscape)
                let cols = Array(repeating: GridItem(.flexible(), spacing: 6), count: isLandscape ? 5 : 3)
                LazyVGrid(columns: cols, spacing: 6) {
                    tile("arrow.uturn.backward", "Quay lại", isLandscape) {
                        Haptics.light()
                        activeController?.sendKeyPress(.back); menuOpen = false; wakeBubbles()
                    }
                    tile("house", "Home", isLandscape) {
                        Haptics.light()
                        activeController?.sendKeyPress(.home); menuOpen = false; wakeBubbles()
                    }
                    tile("square", "Đa nhiệm", isLandscape) {
                        Haptics.light()
                        activeController?.sendKeyPress(.recent); menuOpen = false; wakeBubbles()
                    }
                    tile("rotate.right", "Xoay", isLandscape) {
                        Haptics.light()
                        activeController?.sendRotate(); menuOpen = false; wakeBubbles()
                    }
                    tile("power", "Nguồn", isLandscape) {
                        Haptics.medium()
                        activeController?.sendKeyPress(.power); menuOpen = false; wakeBubbles()
                    }
                    tile("keyboard", "Nhập chữ", isLandscape) {
                        menuOpen = false; textDraft = ""; textModalOpen = true
                    }
                    tile("speaker.wave.1", "Âm -", isLandscape) {
                        Haptics.light()
                        activeController?.sendKeyPress(.volumeDown)
                    }
                    tile("speaker.wave.3", "Âm +", isLandscape) {
                        Haptics.light()
                        activeController?.sendKeyPress(.volumeUp)
                    }
                    tile("arrow.clockwise", "Kết nối lại", isLandscape) {
                        Haptics.light()
                        activeController?.reconnect(startIndex: 0); menuOpen = false; wakeBubbles()
                    }
                }

                // Pixel 3 Hardware Controls
                if currentDevice.isCustom {
                    // Live Quality Switcher: 1080p (Wi-Fi/LAN) / 720p (4G mượt) / 540p (4G nhẹ)
                    HStack(spacing: 4) {
                        ForEach(StreamQuality.allCases, id: \.self) { q in
                            Button {
                                Haptics.light()
                                vm.prefs.quality = q
                                vm.savePrefs()
                                activeController?.sendQualityProfile(UInt8(q.rawValue))
                                vm.showToast("Đổi chất lượng: \(q.label)", tone: CPTheme.ok)
                            } label: {
                                Text(q.label)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(vm.prefs.quality == q ? CPTheme.accentFg : CPTheme.textSub)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 30)
                                    .background(vm.prefs.quality == q ? CPTheme.accent : Color.clear)
                                    .cornerRadius(7)
                            }
                        }
                    }
                    .padding(3)
                    .background(CPTheme.bg)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(CPTheme.border, lineWidth: 1))
                    .cornerRadius(10)

                    HStack(spacing: 6) {
                        Button {
                            Haptics.light()
                            let next = vm.prefs.audioLevel.next
                            vm.prefs.audioLevel = next
                            vm.savePrefs()
                            LowLatencyAudioEngine.shared.setLevel(next)
                            activeController?.setAudioEnabled(next != .off)
                            vm.showToast(next.label, tone: next != .off ? CPTheme.ok : CPTheme.border)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: vm.prefs.audioLevel != .off ? "speaker.wave.2.fill" : "speaker.slash.fill")
                                    .font(.system(size: 13))
                                Text(vm.prefs.audioLevel.label)
                                    .font(.system(size: 12, weight: .semibold))
                                    .lineLimit(1)
                            }
                            .foregroundColor(vm.prefs.audioLevel != .off ? CPTheme.accentFg : CPTheme.text)
                            .frame(maxWidth: .infinity)
                            .frame(height: isLandscape ? 36 : 40)
                            .background(vm.prefs.audioLevel != .off ? CPTheme.accent : CPTheme.elevated)
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(CPTheme.border, lineWidth: 1))
                            .cornerRadius(10)
                        }

                        hwButton(icon: "moon", title: "Tắt màn", h: isLandscape ? 36 : 40) {
                            Haptics.light()
                            activeController?.sendScreenPowerMode(on: false)
                            vm.showToast("Đã tắt màn hình")
                            menuOpen = false; wakeBubbles()
                        }
                        hwButton(icon: "sun.max", title: "Bật màn", h: isLandscape ? 36 : 40) {
                            Haptics.light()
                            activeController?.sendScreenPowerMode(on: true)
                            vm.showToast("Đã bật màn hình", tone: CPTheme.ok)
                            menuOpen = false; wakeBubbles()
                        }
                    }

                    Button {
                        Haptics.medium()
                        activeController?.sendRestoreNormal()
                        LowLatencyAudioEngine.shared.setLevel(.off)
                        vm.showToast("Đã trả Pixel 3 về bình thường", tone: CPTheme.ok)
                        menuOpen = false
                        vm.exitFullscreen()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "power").font(.system(size: 13, weight: .semibold))
                            Text("Ngắt & trả máy về bình thường").font(.system(size: 13, weight: .semibold))
                        }
                        .foregroundColor(CPTheme.warn)
                        .frame(maxWidth: .infinity)
                        .frame(height: isLandscape ? 36 : 40)
                        .background(CPTheme.warn.opacity(0.14))
                        .cornerRadius(10)
                    }
                }

                Button {
                    Haptics.light()
                    menuOpen = false
                    vm.exitFullscreen()
                } label: {
                    Text("Về danh sách")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(CPTheme.err)
                        .frame(maxWidth: .infinity)
                        .frame(height: isLandscape ? 36 : 40)
                        .background(CPTheme.err.opacity(0.14))
                        .cornerRadius(10)
                }
            }
            .padding(14)
        }
        .frame(maxWidth: isLandscape ? 460 : 328)
        .fixedSize(horizontal: false, vertical: true)
        .background(CPTheme.surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CPTheme.border, lineWidth: 1))
        .cornerRadius(14)
        .padding(.horizontal, 14)
    }

    private func segButton(icon: String, title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 13))
                Text(title).font(.system(size: 12, weight: .semibold))
            }
            .foregroundColor(active ? CPTheme.accentFg : CPTheme.textSub)
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .background(active ? CPTheme.accent : Color.clear)
            .cornerRadius(7)
        }
    }

    private func tile(_ icon: String, _ label: String, _ compact: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: compact ? 4 : 5) {
                Image(systemName: icon).font(.system(size: 16))
                Text(label).font(.system(size: 11, weight: .medium)).lineLimit(1)
            }
            .foregroundColor(CPTheme.text)
            .frame(maxWidth: .infinity)
            .frame(height: compact ? 46 : 54)
            .background(CPTheme.elevated)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(CPTheme.border, lineWidth: 1))
            .cornerRadius(10)
        }
    }

    private func hwButton(icon: String, title: String, h: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 13))
                Text(title).font(.system(size: 12, weight: .medium))
            }
            .foregroundColor(CPTheme.text)
            .frame(maxWidth: .infinity)
            .frame(height: h)
            .background(CPTheme.elevated)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(CPTheme.border, lineWidth: 1))
            .cornerRadius(10)
        }
    }

    private var switcherCard: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Đổi máy")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(CPTheme.text)
                Spacer()
                Button {
                    switcherOpen = false
                    wakeBubbles()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(CPTheme.textSub)
                        .frame(width: 34, height: 34)
                        .background(CPTheme.elevated)
                        .cornerRadius(9)
                }
            }

            ScrollView {
                VStack(spacing: 6) {
                    ForEach(vm.switchableDevices) { dev in
                        let active = dev.key == currentDevice.key
                        let locked = vm.lockedKeys.contains(dev.key)
                        Button {
                            Haptics.light()
                            switcherOpen = false
                            wakeBubbles()
                            if !active { bindDevice(dev, showToast: true) }
                        } label: {
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(dev.online ? CPTheme.ok : CPTheme.err)
                                    .frame(width: 7, height: 7)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 5) {
                                        if locked {
                                            Image(systemName: "lock.fill")
                                                .font(.system(size: 11))
                                                .foregroundColor(CPTheme.warn)
                                        }
                                        Text(dev.name)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundColor(CPTheme.text)
                                            .lineLimit(1)
                                    }
                                    Text("\(dev.isCustom ? "Máy riêng" : dev.accountLabel) • \(dev.model)")
                                        .font(.system(size: 11))
                                        .foregroundColor(CPTheme.textSub)
                                }
                                Spacer()
                                if active {
                                    Text("Đang mở")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(CPTheme.text)
                                }
                            }
                            .padding(.horizontal, 10)
                            .frame(minHeight: 48)
                            .background(active ? CPTheme.pressed : CPTheme.elevated)
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(active ? CPTheme.accent : CPTheme.border, lineWidth: 1))
                            .cornerRadius(10)
                        }
                    }
                }
            }
            .frame(maxHeight: 300)
        }
        .padding(14)
        .frame(maxWidth: 320)
        .background(CPTheme.surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CPTheme.border, lineWidth: 1))
        .cornerRadius(14)
        .padding(.horizontal, 16)
    }

    private var textInputModal: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Nhập chữ")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(CPTheme.text)
                Spacer()
            }
            TextField("", text: $textDraft, prompt: Text("Gõ nội dung...").foregroundColor(CPTheme.textSub))
                .font(.system(size: 15))
                .foregroundColor(CPTheme.text)
                .padding(.horizontal, 12)
                .frame(height: 44)
                .background(CPTheme.elevated)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(CPTheme.border, lineWidth: 1))
                .cornerRadius(10)

            HStack(spacing: 8) {
                Button {
                    activeController?.sendKeyPress(.delete)
                } label: {
                    Text("Xóa")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(CPTheme.text)
                        .frame(maxWidth: .infinity).frame(height: 40)
                        .background(CPTheme.elevated).cornerRadius(10)
                }
                Button {
                    if !textDraft.isEmpty { activeController?.sendText(textDraft) }
                    textModalOpen = false; wakeBubbles()
                } label: {
                    Text("Gửi")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(CPTheme.text)
                        .frame(maxWidth: .infinity).frame(height: 40)
                        .background(CPTheme.elevated).cornerRadius(10)
                }
                Button {
                    if !textDraft.isEmpty { activeController?.sendText(textDraft) }
                    activeController?.sendKeyPress(.enter)
                    textModalOpen = false; wakeBubbles()
                } label: {
                    Text("Gửi + Enter")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(CPTheme.accentFg)
                        .frame(maxWidth: .infinity).frame(height: 40)
                        .background(CPTheme.accent).cornerRadius(10)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: 324)
        .background(CPTheme.surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(CPTheme.border, lineWidth: 1))
        .cornerRadius(14)
        .padding(.horizontal, 16)
    }
}

private struct FullscreenStreamCanvas: View {
    @ObservedObject var controller: StreamController
    let touchLocked: Bool
    let fitMode: DisplayFitMode
    let gpuMode: GpuEnhanceMode
    let showHud: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            NativeVideoSurface(
                controller: controller,
                interactive: true,
                touchLocked: touchLocked,
                fitMode: fitMode,
                gpuMode: gpuMode,
                videoWidth: controller.telemetry.videoWidth,
                videoHeight: controller.telemetry.videoHeight
            )

            let t = controller.telemetry

            if showHud && t.state == .streaming {
                let mbps = String(format: "%.1fM", Double(t.bitrateKbps) / 1000.0)
                let ping = t.latencyMs >= 0 ? "\(t.latencyMs)ms" : "--"
                let route = t.route.isEmpty ? "CLOUD" : t.route
                Text("\(route) • \(t.fps)fps • \(ping) • \(mbps)")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundColor(CPTheme.text)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.62))
                    .cornerRadius(6)
                    .padding(.top, 52)
                    .padding(.leading, 10)
                    .allowsHitTesting(false)
            }

            if t.state == .error {
                ZStack {
                    Color.black.opacity(0.78)
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.circle")
                            .font(.system(size: 26))
                            .foregroundColor(CPTheme.err)
                        Text(t.message)
                            .font(.system(size: 13))
                            .foregroundColor(CPTheme.text)
                            .multilineTextAlignment(.center)
                        Button {
                            controller.reconnect(startIndex: 0)
                        } label: {
                            Text("Thử lại")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(CPTheme.accentFg)
                                .padding(.horizontal, 18)
                                .frame(height: 40)
                                .background(CPTheme.accent)
                                .cornerRadius(10)
                        }
                    }
                    .padding(24)
                }
            } else if t.state != .streaming && !t.hasConnectedOnce {
                ZStack {
                    Color.black.opacity(0.72)
                    ProgressView().tint(CPTheme.accent)
                }
            }
        }
    }
}

private struct LiveStatsSubtitle: View {
    @ObservedObject var controller: StreamController
    let device: CloudDevice

    var body: some View {
        let t = controller.telemetry
        let ping = t.latencyMs >= 0 ? "\(t.latencyMs)ms" : "--"
        let mbps = t.bitrateKbps > 0 ? String(format: " • %.1f Mbps", Double(t.bitrateKbps) / 1000.0) : ""
        let src = device.isCustom ? (t.route.isEmpty ? "Máy riêng" : "Máy riêng (\(t.route))") : device.accountLabel
        Text("\(src) • \(t.fps)fps • \(ping)\(mbps)")
            .font(.system(size: 11.5).monospacedDigit())
            .foregroundColor(CPTheme.textSub)
            .lineLimit(1)
    }
}

private struct MenuStatusDot: View {
    @ObservedObject var controller: StreamController

    private var color: Color {
        switch controller.telemetry.state {
        case .streaming: return CPTheme.ok
        case .error: return CPTheme.err
        default: return CPTheme.warn
        }
    }

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
            .overlay(Circle().stroke(CPTheme.surface, lineWidth: 1.5))
            .offset(x: -5, y: 5)
    }
}
