import SwiftUI

struct AccountsView: View {
    @ObservedObject var vm: AppViewModel
    @State private var showAddAccount = false
    @State private var showAddCustom = false

    @State private var username = ""
    @State private var password = ""
    @State private var adding = false
    @State private var errorMsg = ""

    var body: some View {
        ZStack {
            CPTheme.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                // Header
                HStack(spacing: 10) {
                    if !vm.accounts.isEmpty || !vm.customDevices.isEmpty {
                        Button { vm.screen = .wall } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(CPTheme.textSub)
                                .frame(width: 36, height: 36)
                                .background(CPTheme.elevated)
                                .cornerRadius(9)
                        }
                    }

                    Text("Tài khoản")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(CPTheme.text)
                    Spacer()

                    Button {
                        errorMsg = ""
                        username = ""
                        password = ""
                        showAddAccount = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "plus").font(.system(size: 13, weight: .bold))
                            Text("Thêm").font(.system(size: 13, weight: .semibold))
                        }
                        .foregroundColor(CPTheme.accentFg)
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background(CPTheme.accent)
                        .cornerRadius(9)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .overlay(Rectangle().frame(height: 1).foregroundColor(CPTheme.border), alignment: .bottom)

                if vm.accounts.isEmpty {
                    Spacer()
                    VStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 14)
                                .fill(CPTheme.surface)
                                .overlay(RoundedRectangle(cornerRadius: 14).stroke(CPTheme.border, lineWidth: 1))
                                .frame(width: 48, height: 48)
                            Image(systemName: "person")
                                .font(.system(size: 20))
                                .foregroundColor(CPTheme.textSub)
                        }
                        Text("Chưa có tài khoản")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(CPTheme.text)
                        HStack(spacing: 8) {
                            Button {
                                errorMsg = ""
                                username = ""
                                password = ""
                                showAddAccount = true
                            } label: {
                                Text("Thêm tài khoản")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(CPTheme.accentFg)
                                    .padding(.horizontal, 16)
                                    .frame(height: 42)
                                    .background(CPTheme.accent)
                                    .cornerRadius(10)
                            }
                            Button {
                                showAddCustom = true
                            } label: {
                                Text("Thêm máy riêng")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundColor(CPTheme.text)
                                    .padding(.horizontal, 14)
                                    .frame(height: 42)
                                    .background(CPTheme.elevated)
                                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(CPTheme.border, lineWidth: 1))
                                    .cornerRadius(10)
                            }
                        }
                    }
                    Spacer()
                } else {
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(vm.accounts) { acc in
                                HStack(spacing: 10) {
                                    Circle()
                                        .fill(CPTheme.accountDot(acc.colorIndex))
                                        .frame(width: 9, height: 9)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(acc.username)
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundColor(CPTheme.text)
                                        if let err = vm.accountErrors[acc.id] {
                                            Text(err)
                                                .font(.system(size: 12))
                                                .foregroundColor(CPTheme.err)
                                        } else {
                                            let cnt = vm.accountCounts[acc.id]
                                            Text(cnt != nil ? "\(cnt!) máy" : (acc.enabled ? "Đang bật" : "Đã tắt"))
                                                .font(.system(size: 12))
                                                .foregroundColor(CPTheme.textSub)
                                        }
                                    }
                                    Spacer()
                                    Button {
                                        vm.toggleAccount(acc)
                                    } label: {
                                        Text(acc.enabled ? "Bật" : "Tắt")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundColor(acc.enabled ? CPTheme.ok : CPTheme.textSub)
                                            .padding(.horizontal, 11)
                                            .frame(height: 34)
                                            .background(CPTheme.elevated)
                                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(CPTheme.border, lineWidth: 1))
                                            .cornerRadius(8)
                                    }
                                    Button {
                                        vm.deleteAccount(acc)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.system(size: 14))
                                            .foregroundColor(CPTheme.err)
                                            .frame(width: 34, height: 34)
                                            .background(CPTheme.elevated)
                                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(CPTheme.border, lineWidth: 1))
                                            .cornerRadius(8)
                                    }
                                }
                                .padding(12)
                                .background(CPTheme.surface)
                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(CPTheme.border, lineWidth: 1))
                                .cornerRadius(12)
                            }
                        }
                        .padding(14)
                    }
                }
            }

            if showAddAccount {
                addAccountModal
            }
            if showAddCustom {
                CustomDeviceModal(vm: vm, isPresented: $showAddCustom)
            }
        }
    }

    private var addAccountModal: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea().onTapGesture {
                if !adding { showAddAccount = false }
            }

            VStack(spacing: 10) {
                HStack {
                    Text("Thêm tài khoản")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(CPTheme.text)
                    Spacer()
                }

                TextField("", text: $username, prompt: Text("Tên đăng nhập").foregroundColor(CPTheme.textSub))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .font(.system(size: 15))
                    .foregroundColor(CPTheme.text)
                    .padding(.horizontal, 12)
                    .frame(height: 44)
                    .background(CPTheme.elevated)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(CPTheme.border, lineWidth: 1))
                    .cornerRadius(10)

                SecureField("", text: $password, prompt: Text("Mật khẩu").foregroundColor(CPTheme.textSub))
                    .font(.system(size: 15))
                    .foregroundColor(CPTheme.text)
                    .padding(.horizontal, 12)
                    .frame(height: 44)
                    .background(CPTheme.elevated)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(CPTheme.border, lineWidth: 1))
                    .cornerRadius(10)

                if !errorMsg.isEmpty {
                    Text(errorMsg)
                        .font(.system(size: 12))
                        .foregroundColor(CPTheme.err)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                HStack(spacing: 8) {
                    Button {
                        showAddAccount = false
                    } label: {
                        Text("Hủy")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(CPTheme.text)
                            .frame(maxWidth: .infinity).frame(height: 42)
                            .background(CPTheme.elevated)
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(CPTheme.border, lineWidth: 1))
                            .cornerRadius(10)
                    }

                    Button {
                        Task {
                            adding = true
                            errorMsg = ""
                            do {
                                try await vm.addAccount(username: username, password: password)
                                showAddAccount = false
                            } catch {
                                errorMsg = error.localizedDescription
                            }
                            adding = false
                        }
                    } label: {
                        Text(adding ? "Đang đăng nhập..." : "Đăng nhập")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(CPTheme.accentFg)
                            .frame(maxWidth: .infinity).frame(height: 42)
                            .background(CPTheme.accent)
                            .cornerRadius(10)
                    }
                    .disabled(adding)
                }
            }
            .padding(14)
            .frame(maxWidth: 326)
            .background(CPTheme.surface)
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(CPTheme.border, lineWidth: 1))
            .cornerRadius(14)
            .padding(.horizontal, 16)
        }
    }
}
