// OpenVision - OnboardingView.swift
// First-run walkthrough for OpenVision v3 (voice-first, ultra-stable Bluetooth, live status cues).

import SwiftUI

struct OnboardingView: View {
    @State private var currentPage = 0
    @Binding var hasCompletedOnboarding: Bool

    var body: some View {
        ZStack {
            AnimatedBackground()

            VStack(spacing: 0) {
                TabView(selection: $currentPage) {
                    WelcomePage().tag(0)
                    FeaturesPage().tag(1)
                    SetupPage().tag(2)
                    GetStartedPage(hasCompletedOnboarding: $hasCompletedOnboarding).tag(3)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .animation(.easeInOut, value: currentPage)

                HStack(spacing: 8) {
                    ForEach(0..<4, id: \.self) { index in
                        Circle()
                            .fill(currentPage == index ? Color.white : Color.white.opacity(0.3))
                            .frame(width: 8, height: 8)
                            .scaleEffect(currentPage == index ? 1.2 : 1.0)
                            .animation(.spring(response: 0.3), value: currentPage)
                    }
                }
                .padding(.bottom, 20)

                HStack {
                    if currentPage > 0 {
                        Button("Quay lại") {
                            withAnimation { currentPage -= 1 }
                        }
                        .foregroundColor(Theme.textSecondary)
                    }

                    Spacer()

                    if currentPage < 3 {
                        Button {
                            withAnimation { currentPage += 1 }
                        } label: {
                            HStack {
                                Text("Tiếp")
                                Image(systemName: "arrow.right")
                            }
                            .foregroundColor(.black.opacity(0.9))
                            .padding(.horizontal, 24)
                            .padding(.vertical, 12)
                            .background(Capsule().fill(Theme.buttonGradient))
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 40)
            }
        }
        .ignoresSafeArea()
    }
}

private struct WelcomePage: View {
    @State private var logoScale: CGFloat = 0.5
    @State private var logoOpacity: CGFloat = 0

    var body: some View {
        VStack(spacing: 32) {
            Spacer()
            ZStack {
                ForEach(0..<3, id: \.self) { i in
                    Circle()
                        .stroke(
                            LinearGradient(
                                colors: [Theme.accentBright.opacity(0.3), Theme.accentDeep.opacity(0.3)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 2
                        )
                        .frame(width: CGFloat(120 + i * 40), height: CGFloat(120 + i * 40))
                        .opacity(logoOpacity * (1 - Double(i) * 0.3))
                }
                Circle()
                    .fill(Theme.buttonGradient)
                    .frame(width: 100, height: 100)
                    .shadow(color: Theme.glow.opacity(0.5), radius: 20)
                Image(systemName: "eyeglasses")
                    .font(.system(size: 44))
                    .foregroundColor(.white)
            }
            .scaleEffect(logoScale)
            .opacity(logoOpacity)

            VStack(spacing: 8) {
                Text("OpenVision")
                    .font(.system(size: 42, weight: .bold))
                    .foregroundColor(.white)
                Text("Chụp nhanh từ kính, báo tiến trình trực tiếp, nghe trọn lời giải qua loa kính.")
                    .font(.title3)
                    .foregroundColor(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .opacity(logoOpacity)

            Spacer()
            Spacer()
        }
        .onAppear {
            withAnimation(.spring(response: 0.8, dampingFraction: 0.6)) {
                logoScale = 1.0
                logoOpacity = 1.0
            }
        }
    }
}

private struct FeaturesPage: View {
    var body: some View {
        VStack(spacing: 28) {
            Spacer()
            Text("Điểm nổi bật")
                .font(.title.bold())
                .foregroundColor(.white)

            VStack(spacing: 18) {
                FeatureRow(
                    icon: "bolt.shield.fill",
                    title: "Kết nối Bluetooth siêu ổn định",
                    description: "Chụp nhanh ~1–2 giây, tự khôi phục loa kính và bộ tổng hợp giọng nói xuyên suốt 60+ lượt."
                )
                FeatureRow(
                    icon: "waveform.badge.magnifyingglass",
                    title: "Thông báo tiến trình từng bước",
                    description: "Kính báo rõ đang chụp, đang gửi ảnh, Agent đang phân tích, đổi key và Agent đang phản hồi."
                )
                FeatureRow(
                    icon: "speaker.wave.3.fill",
                    title: "Đọc toán tiếng Việt tự nhiên",
                    description: "Trắc nghiệm đọc gọn đáp án; tự luận đọc từng dòng có nghỉ, điều khiển chậm/nhanh hoặc đọc chép."
                )
                FeatureRow(
                    icon: "lock.shield.fill",
                    title: "Key lưu an toàn trong Keychain",
                    description: "Hỗ trợ nhiều API key Gemini, tự xoay khi gặp lỗi 429/503 và không bao giờ lưu trong mã nguồn."
                )
            }
            .padding(.horizontal, 24)
            Spacer()
            Spacer()
        }
    }
}

private struct FeatureRow: View {
    let icon: String
    let title: String
    let description: String

    var body: some View {
        HStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(Theme.accent.opacity(0.2))
                    .frame(width: 48, height: 48)
                Image(systemName: icon)
                    .font(.system(size: 20))
                    .foregroundColor(Theme.accent)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                    .foregroundColor(.white)
                Text(description)
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.65))
            }
            Spacer()
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.1), lineWidth: 1))
        )
    }
}

private struct SetupPage: View {
    var body: some View {
        VStack(spacing: 28) {
            Spacer()
            Text("Thiết lập nhanh")
                .font(.title.bold())
                .foregroundColor(.white)

            VStack(spacing: 18) {
                SetupStep(number: 1, title: "Dán API key Gemini", description: "Cài đặt → Gemini. Nên thêm 2–3 key từ nhiều project Google Cloud để tăng hạn mức.")
                SetupStep(number: 2, title: "Đăng ký kính Ray-Ban Meta", description: "Bật Developer Mode trong Meta AI, rồi vào Cài đặt → Kính → Đăng ký app.")
                SetupStep(number: 3, title: "Tải giọng tiếng Việt nâng cao", description: "Cài đặt iOS → Trợ năng → Nội dung được đọc → Giọng nói → tải giọng Enhanced/Premium.")
                SetupStep(number: 4, title: "Bấm chụp & nghe trực tiếp", description: "Nhấn nút trên kính để chụp nhanh và nghe toàn bộ tiến trình lẫn lời giải trên loa kính.")
            }
            .padding(.horizontal, 24)
            Spacer()
            Spacer()
        }
    }
}

private struct SetupStep: View {
    let number: Int
    let title: String
    let description: String

    var body: some View {
        HStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(Theme.buttonGradient)
                    .frame(width: 36, height: 36)
                Text("\(number)")
                    .font(.headline)
                    .foregroundColor(.black.opacity(0.9))
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                    .foregroundColor(.white)
                Text(description)
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.65))
            }
            Spacer()
        }
    }
}

private struct GetStartedPage: View {
    @Binding var hasCompletedOnboarding: Bool
    @State private var buttonScale: CGFloat = 1.0

    var body: some View {
        VStack(spacing: 32) {
            Spacer()
            ZStack {
                Circle()
                    .fill(RadialGradient(colors: [Theme.glow.opacity(0.3), .clear], center: .center, startRadius: 0, endRadius: 100))
                    .frame(width: 200, height: 200)
                Circle()
                    .fill(Theme.buttonGradient)
                    .frame(width: 100, height: 100)
                    .shadow(color: Theme.glow.opacity(0.5), radius: 20)
                Image(systemName: "checkmark")
                    .font(.system(size: 44, weight: .bold))
                    .foregroundColor(.white)
            }

            Text("Sẵn sàng!")
                .font(.title.bold())
                .foregroundColor(.white)

            Text("Dán API key Gemini trong Cài đặt, đăng ký kính, rồi nhấn nút chụp trên gọng kính.")
                .font(.body)
                .foregroundColor(.white.opacity(0.75))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            Spacer()

            Button {
                withAnimation { hasCompletedOnboarding = true }
            } label: {
                Text("Bắt đầu")
                    .font(.headline)
                    .foregroundColor(.black.opacity(0.9))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(Capsule().fill(Theme.buttonGradient))
                    .shadow(color: Theme.glow.opacity(0.3), radius: 10)
            }
            .scaleEffect(buttonScale)
            .padding(.horizontal, 32)
            .onAppear {
                withAnimation(.easeInOut(duration: 1.5).repeatForever(autoreverses: true)) {
                    buttonScale = 1.05
                }
            }
            Spacer()
        }
    }
}
