import AVKit
import SwiftUI
import UIKit
import WebKit

/// 系统原生 AirPlay（隔空播放）设备选择器，优先列出支持视频投屏的设备。
struct AirPlayPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white
        picker.activeTintColor = UIColor(rose)
        picker.prioritizesVideoDevices = true
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// 精简画面内播放区（原生 AVPlayer + 内嵌网页播放器双模）：单击显隐控栏、双击左右 ±10 秒、长按 2x 倍速、WebVTT 字幕叠加、AirPlay 投屏与横屏全屏。
struct InlinePlayerStage: View {
    let film: Film
    @ObservedObject var session: Playback
    let immersive: Bool
    var isFullscreen: Bool = false
    @Binding var rate: Double
    let onBack: () -> Void
    let onFullscreen: () -> Void
    let onShowJump: () -> Void
    let onConfirmSite: () -> Void

    @State private var controlsVisible = true
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var scrub: Double?
    @State private var skipFeedback: (delta: Int, token: UUID)?
    @State private var skipFeedbackTask: Task<Void, Never>?
    @State private var boostingSpeed = false
    @State private var longPressTask: Task<Void, Never>?
    @State private var bottomBarHeight: CGFloat = 0

    private var canSeek: Bool { session.mode == .native && session.timeline.canSeek }
    private var showOverlay: Bool {
        controlsVisible || !session.playing || session.mode != .native || scrub != nil
    }
    private var subtitleBottomPadding: CGFloat {
        if showOverlay {
            let barHeight = bottomBarHeight > 0 ? bottomBarHeight : (isFullscreen ? 76 : 72)
            return barHeight + (isFullscreen ? 8 : 6)
        }
        return isFullscreen ? 16 : 12
    }
    private var subtitleHorizontalPadding: CGFloat {
        isFullscreen ? 24 : 16
    }

    var body: some View {
        ZStack {
            if session.mode == .webPlayer {
                SiteView(webView: session.webView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                VStack {
                    HStack(spacing: 10) {
                        Button(action: onBack) {
                            Image(systemName: "chevron.left")
                                .font(.headline.weight(.semibold))
                                .frame(width: 34, height: 34)
                                .background(.black.opacity(0.52), in: .circle)
                                .contentShape(.circle)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("返回")

                        Spacer()

                        Button {
                            session.switchToNativePlayer()
                        } label: {
                            Label("切回原生播放器", systemImage: "play.circle")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(.black.opacity(0.58), in: .capsule)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    Spacer()
                }
            } else {
                if session.mode == .native {
                    if session.externalPlaybackActive {
                        externalPlaybackView
                    }
                } else {
                    Cover(film: film, bucket: .hero)
                        .overlay(Color.black.opacity(0.55))
                }

                if session.mode == .native {
                    gestureLayer
                }

                if session.mode == .native, !session.externalPlaybackActive, let subtitle = session.activeSubtitleText {
                    VStack {
                        Spacer(minLength: 0)
                        Text(subtitle)
                            .font(isFullscreen ? .system(size: 18, weight: .medium) : .footnote.weight(.medium))
                            .lineSpacing(2)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .foregroundStyle(.white)
                            .padding(.horizontal, isFullscreen ? 12 : 8)
                            .padding(.vertical, isFullscreen ? 5 : 4)
                            .background(.black.opacity(0.68), in: .rect(cornerRadius: 6))
                            .padding(.horizontal, subtitleHorizontalPadding)
                            .padding(.bottom, subtitleBottomPadding)
                    }
                    .animation(.easeInOut(duration: 0.2), value: showOverlay)
                    .allowsHitTesting(false)
                }

                if let feedback = skipFeedback {
                    HStack {
                        if feedback.delta > 0 { Spacer() }
                        Label(feedback.delta < 0 ? "后退 10 秒" : "快进 10 秒",
                              systemImage: feedback.delta < 0 ? "gobackward.10" : "goforward.10")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(.black.opacity(0.68), in: .capsule)
                            .padding(.horizontal, 24)
                        if feedback.delta < 0 { Spacer() }
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }

                if boostingSpeed {
                    VStack {
                        Label("2.0×", systemImage: "forward.fill")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.black.opacity(0.72), in: .capsule)
                            .padding(.top, 12)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }

                switch session.mode {
                case .loading:
                    VStack(spacing: 10) {
                        ProgressView()
                            .tint(.white)
                        Text(session.status)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.88))
                    }
                    .allowsHitTesting(false)
                case .error(let message):
                    VStack(spacing: 10) {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.9))
                            .multilineTextAlignment(.center)
                        HStack(spacing: 10) {
                            if session.needsSiteConfirmation {
                                Button("前往站点确认", action: onConfirmSite)
                                    .buttonStyle(.glassProminent)
                            }
                            Button("网页播放器", action: session.switchToWebPlayer)
                                .buttonStyle(.glassProminent)
                            Button("重新载入", action: session.reloadFilm)
                                .buttonStyle(.glass)
                        }
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 20)
                case .native:
                    if session.buffering && !showOverlay {
                        VStack(spacing: 8) {
                            ProgressView()
                                .tint(.white)
                            Text("正在缓冲")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.9))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(.black.opacity(0.55), in: .rect(cornerRadius: 12))
                        .allowsHitTesting(false)
                    }
                case .webPlayer:
                    EmptyView()
                }

                if showOverlay {
                    overlayControls
                        .transition(.opacity)
                } else if !isFullscreen && session.mode == .native {
                    collapsedProgressBar
                }
            }
        }
        .background {
            ZStack {
                Color.black
                // 保持 AVPlayerLayer 在非全屏态全程常驻挂载，防止 AirPlay 握手中断；全屏态由自定义全屏宿主独占渲染层并铺满整屏。
                if session.mode != .webPlayer && (isFullscreen || !immersive) {
                    VideoLayer(player: session.player)
                }
            }
            .ignoresSafeArea(isFullscreen ? .all : [])
        }
        .modifier(InlineClipModifier(clipped: !isFullscreen))
        .foregroundStyle(.white)
        .accessibilityElement(children: .contain)
        .overlay {
            Color.clear
                .accessibilityElement(children: .ignore)
                .accessibilityIdentifier("playbackStatus")
                .accessibilityLabel(session.status)
                .allowsHitTesting(false)
        }
        .onAppear {
            if isFullscreen && session.playing {
                scheduleAutoHide()
            }
        }
        .onChange(of: session.playing) { _, playing in
            if playing { scheduleAutoHide() } else { cancelAutoHide(); controlsVisible = true }
        }
        .onChange(of: session.mode) { _, mode in
            if mode == .native && session.playing { scheduleAutoHide() }
            else { cancelAutoHide(); controlsVisible = true }
        }
        .onDisappear {
            cancelAutoHide()
            skipFeedbackTask?.cancel()
            endSpeedBoost()
        }
    }

    private var externalPlaybackView: some View {
        ZStack {
            Cover(film: film, bucket: .hero)
                .overlay(Color.black.opacity(0.68))
            VStack(spacing: 8) {
                Image(systemName: "airplayvideo")
                    .font(.title)
                    .foregroundStyle(rose)
                Text("正在通过隔空播放投屏")
                    .font(.subheadline.weight(.medium))
            }
        }
    }

    private var gestureLayer: some View {
        HStack(spacing: 0) {
            Color.clear
                .contentShape(.rect)
                .onTapGesture(count: 2) { triggerSkip(-10, showFeedback: !showOverlay) }
                .onTapGesture(count: 1) { toggleControlsVisibility() }
            Color.clear
                .contentShape(.rect)
                .onTapGesture(count: 2) { triggerSkip(10, showFeedback: !showOverlay) }
                .onTapGesture(count: 1) { toggleControlsVisibility() }
        }
        .onLongPressGesture(minimumDuration: 0.35, maximumDistance: 36, pressing: { pressing in
            if pressing {
                longPressTask?.cancel()
                longPressTask = Task {
                    try? await Task.sleep(for: .milliseconds(350))
                    guard !Task.isCancelled, session.mode == .native, session.playing else { return }
                    withAnimation(.easeOut(duration: 0.15)) { boostingSpeed = true }
                    session.setRate(2.0)
                }
            } else {
                endSpeedBoost()
            }
        }, perform: {})
    }

    private var overlayControls: some View {
        ZStack {
            VStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(0.68), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 60)
                Spacer()
                if session.mode == .native {
                    LinearGradient(colors: [.clear, .black.opacity(0.76)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 92)
                }
            }
            .ignoresSafeArea(isFullscreen ? .all : [])
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                if session.mode == .native {
                    centerControls
                    Spacer(minLength: 0)
                    bottomBar
                }
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .font(.headline.weight(.semibold))
                    .frame(width: 36, height: 36)
                    .background(.black.opacity(0.35), in: .circle)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isFullscreen ? "退出全屏" : "返回")

            if isFullscreen {
                Text(film.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .foregroundStyle(.white.opacity(0.92))
            }

            Spacer()

            AirPlayPicker()
                .frame(width: 36, height: 36)
                .background(.black.opacity(0.35), in: .circle)
                .accessibilityLabel("隔空播放投屏")

            Menu {
                Menu {
                    Picker("播放倍速", selection: $rate) {
                        ForEach(PlayerPreferences.rates, id: \.self) {
                            Text(PlayerPreferences.rateLabel($0)).tag($0)
                        }
                    }
                } label: {
                    Label("播放速度（\(PlayerPreferences.rateLabel(rate))）", systemImage: "speedometer")
                }

                if !session.qualityOptions.isEmpty {
                    Menu {
                        ForEach(session.qualityOptions) { option in
                            Button {
                                session.selectQuality(option)
                            } label: {
                                if session.selectedQuality?.id == option.id {
                                    Label(option.label, systemImage: "checkmark")
                                } else {
                                    Text(option.label)
                                }
                            }
                        }
                    } label: {
                        Label("清晰度（\(session.selectedQuality?.shortLabel ?? "最高清")）", systemImage: "sparkles.tv")
                    }
                }

                Button("跳至指定时间", systemImage: "clock", action: onShowJump)
                    .disabled(!canSeek)
                Button("切换网页播放器", systemImage: "globe", action: session.switchToWebPlayer)
                Button("重新载入影片", systemImage: "arrow.clockwise", action: session.reloadFilm)
            } label: {
                Image(systemName: "gearshape")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 36, height: 36)
                    .background(.black.opacity(0.35), in: .circle)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("播放选项")
        }
        .padding(.horizontal, isFullscreen ? 20 : 14)
        .padding(.top, isFullscreen ? 14 : 10)
    }

    private var centerControls: some View {
        HStack(spacing: 44) {
            Button { triggerSkip(-10, showFeedback: false) } label: {
                Image(systemName: "gobackward.10")
                    .font(.title2.weight(.medium))
                    .frame(width: 46, height: 46)
                    .background(.black.opacity(0.35), in: .circle)
                    .contentShape(.circle)
            }
            .disabled(!canSeek)
            .accessibilityLabel("后退 10 秒")

            if session.buffering {
                VStack(spacing: 6) {
                    ProgressView()
                        .tint(.white)
                    Text("正在缓冲")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.9))
                }
                .frame(width: 72, height: 72)
                .background(.black.opacity(0.5), in: .circle)
                .accessibilityLabel("正在缓冲")
            } else {
                Button {
                    session.togglePlayback()
                    if session.playing { scheduleAutoHide() }
                } label: {
                    Image(systemName: session.ended ? "arrow.counterclockwise" : (session.playing ? "pause.fill" : "play.fill"))
                        .font(.title.weight(.semibold))
                        .frame(width: 58, height: 58)
                        .background(.black.opacity(0.45), in: .circle)
                        .contentShape(.circle)
                }
                .accessibilityLabel(session.ended ? "重播" : (session.playing ? "暂停" : "播放"))
            }

            Button { triggerSkip(10, showFeedback: false) } label: {
                Image(systemName: "goforward.10")
                    .font(.title2.weight(.medium))
                    .frame(width: 46, height: 46)
                    .background(.black.opacity(0.35), in: .circle)
                    .contentShape(.circle)
            }
            .disabled(!canSeek)
            .accessibilityLabel("快进 10 秒")
        }
        .buttonStyle(.plain)
    }

    private var bottomBar: some View {
        let time = session.timeline
        let shown = scrub ?? time.elapsed
        let upper = max(time.end, time.start + 0.01)
        return VStack(spacing: 2) {
            Slider(
                value: Binding(
                    get: { min(max(time.start, scrub ?? time.elapsed), upper) },
                    set: { scrub = $0 }
                ),
                in: time.start...upper,
                onEditingChanged: { editing in
                    if editing {
                        cancelAutoHide()
                    } else {
                        if let target = scrub {
                            session.seek(to: target, source: .slider)
                            scrub = nil
                        }
                        scheduleAutoHide()
                    }
                }
            )
            .tint(rose)
            .controlSize(.mini)
            .disabled(!canSeek)
            .accessibilityLabel("播放进度")
            .accessibilityValue(PlayerPreferences.clock(shown))

            HStack(spacing: 14) {
                Button(action: onShowJump) {
                    HStack(spacing: 4) {
                        Text(PlayerPreferences.clock(shown))
                        Text("/").foregroundStyle(.white.opacity(0.5))
                        Text(PlayerPreferences.clock(time.duration > 0 ? time.duration : time.end))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    .font(.caption.monospacedDigit())
                    .padding(.vertical, 6)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(!canSeek)
                .accessibilityLabel("跳至指定时间，当前 " + PlayerPreferences.clock(shown))

                Spacer(minLength: 8)

                if let currentQuality = session.selectedQuality {
                    Menu {
                        ForEach(session.qualityOptions) { option in
                            Button {
                                session.selectQuality(option)
                            } label: {
                                if session.selectedQuality?.id == option.id {
                                    Label(option.label, systemImage: "checkmark")
                                } else {
                                    Text(option.label)
                                }
                            }
                        }
                    } label: {
                        Text(currentQuality.shortLabel)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.black.opacity(0.42), in: .rect(cornerRadius: 6))
                            .frame(minWidth: 40, minHeight: 36)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("切换清晰度，当前 " + currentQuality.label)
                }

                Button(action: onFullscreen) {
                    Image(systemName: isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 44, height: 36)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isFullscreen ? "退出横屏全屏" : "横屏全屏播放")
            }
        }
        .padding(.horizontal, isFullscreen ? 20 : 14)
        .padding(.bottom, isFullscreen ? 8 : 6)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if height > 0 {
                bottomBarHeight = height
            }
        }
    }

    private var collapsedProgressBar: some View {
        let time = session.timeline
        let span = max(0.01, time.end - time.start)
        let ratio = min(1, max(0, (time.elapsed - time.start) / span))
        return VStack {
            Spacer()
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle().fill(.white.opacity(0.22))
                    Rectangle().fill(rose).frame(width: geo.size.width * ratio)
                }
            }
            .frame(height: 2.5)
        }
        .allowsHitTesting(false)
    }

    private func toggleControlsVisibility() {
        withAnimation(.easeInOut(duration: 0.2)) {
            controlsVisible.toggle()
        }
        if controlsVisible { scheduleAutoHide() } else { cancelAutoHide() }
    }

    private func triggerSkip(_ delta: Int, showFeedback: Bool) {
        guard canSeek else { return }
        session.skip(delta)
        if showFeedback {
            let token = UUID()
            withAnimation(.easeOut(duration: 0.15)) {
                skipFeedback = (delta, token)
            }
            skipFeedbackTask?.cancel()
            skipFeedbackTask = Task {
                try? await Task.sleep(for: .milliseconds(750))
                guard !Task.isCancelled, skipFeedback?.token == token else { return }
                withAnimation(.easeIn(duration: 0.2)) { skipFeedback = nil }
            }
        }
        if controlsVisible { scheduleAutoHide() }
    }

    private func endSpeedBoost() {
        longPressTask?.cancel()
        longPressTask = nil
        guard boostingSpeed else { return }
        withAnimation(.easeOut(duration: 0.15)) { boostingSpeed = false }
        session.setRate(rate)
    }

    private func scheduleAutoHide() {
        cancelAutoHide()
        guard session.playing, session.mode == .native, scrub == nil else { return }
        hideControlsTask = Task {
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled, session.playing, scrub == nil else { return }
            withAnimation(.easeInOut(duration: 0.25)) { controlsVisible = false }
        }
    }

    private func cancelAutoHide() {
        hideControlsTask?.cancel()
        hideControlsTask = nil
    }
}

private struct InlineClipModifier: ViewModifier {
    let clipped: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if clipped {
            content.clipped()
        } else {
            content
        }
    }
}

/// 居中站点访问确认浮层（与全局安全验证样式一致），用于片源需要站点确认时免跳出页面完成验证并续播。
struct FilmAccessConfirmationOverlay: View {
    @State private var site: WebSession
    let dismiss: () -> Void
    let resume: () -> Void

    init(url: URL, dismiss: @escaping () -> Void, resume: @escaping () -> Void) {
        _site = State(initialValue: WebSession(entry: url))
        self.dismiss = dismiss
        self.resume = resume
    }

    var body: some View {
        GeometryReader { geo in
            let cardWidth = min(geo.size.width * 0.90, 420)
            let cardHeight = min(geo.size.height * 0.72, 540)
            ZStack {
                Color.black.opacity(0.54)
                    .ignoresSafeArea()
                    .contentShape(.rect)
                    .onTapGesture(perform: dismiss)

                VStack(spacing: 0) {
                    SiteView(webView: site.webView)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Divider()
                    HStack {
                        Button("关闭", action: dismiss)
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("完成并续播", action: resume)
                            .buttonStyle(.glassProminent)
                            .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color(uiColor: .secondarySystemBackground))
                }
                .frame(width: cardWidth, height: cardHeight)
                .clipShape(.rect(cornerRadius: 18))
                .overlay {
                    RoundedRectangle(cornerRadius: 18)
                        .strokeBorder(.white.opacity(0.14))
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.45), radius: 22, y: 8)
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea()
        .onAppear {
            site.webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
            if site.webView.url == nil { site.open() }
        }
        .onDisappear { site.webView.stopLoading() }
    }
}

struct JumpToTimeSheet: View {
    let timeline: Playback.Timeline
    let seek: (Double) -> Void
    @State private var selection: Int
    @State private var typing = false
    @State private var input = ""
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    init(timeline: Playback.Timeline, seek: @escaping (Double) -> Void) {
        self.timeline = timeline
        self.seek = seek
        _selection = State(initialValue: Int(exactly: timeline.elapsed.rounded(.down)) ?? 0)
    }

    private var availableSeconds: ClosedRange<Int>? {
        guard timeline.canSeek, let first = Int(exactly: timeline.start.rounded(.up)),
              let last = Int(exactly: timeline.end.rounded(.down)), first <= last else { return nil }
        return first...last
    }

    private var typedTarget: Double? {
        let parts = input.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "：", with: ":")
            .split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var seconds = 0.0
        for (index, part) in parts.enumerated() {
            guard !part.isEmpty, part.count <= 8, part.allSatisfy(\.isNumber),
                  let n = Int(part), index == 0 || n < 60 else { return nil }
            seconds = seconds * 60 + Double(n)
        }
        return timeline.canSeek && seconds >= timeline.start && seconds <= timeline.end ? seconds : nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    if let bounds = availableSeconds {
                        let position = min(max(selection, bounds.lowerBound), bounds.upperBound)
                        let hour = position / 3600
                        let minute = position / 60 % 60
                        let first = bounds.lowerBound, last = bounds.upperBound
                        let minutes = (hour == first / 3600 ? first / 60 % 60 : 0)...(hour == last / 3600 ? last / 60 % 60 : 59)
                        let seconds = (position / 60 == first / 60 ? first % 60 : 0)...(position / 60 == last / 60 ? last % 60 : 59)
                        HStack(spacing: 4) {
                            wheel("小时", values: (first / 3600)...(last / 3600), selected: hour) {
                                select($0 * 3600 + position % 3600, within: bounds)
                            }
                            wheel("分钟", values: minutes, selected: minute) {
                                select(hour * 3600 + $0 * 60 + position % 60, within: bounds)
                            }
                            wheel("秒", values: seconds, selected: position % 60) {
                                select(position - position % 60 + $0, within: bounds)
                            }
                        }
                        Text(PlayerPreferences.clock(Double(first)) + " – " + PlayerPreferences.clock(Double(last)))
                            .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                            .accessibilityLabel("可跳转范围，\(PlayerPreferences.clock(Double(first))) 至 \(PlayerPreferences.clock(Double(last)))")
                        Button("键盘输入", systemImage: "keyboard") {
                            input = ""
                            typing = true
                        }
                        .font(.subheadline)
                    } else {
                        Text("当前没有可跳转的时间").foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 8)
                .frame(maxWidth: 470)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .navigationTitle("跳至时间").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("跳转", systemImage: "checkmark") {
                        guard let bounds = availableSeconds else { return }
                        commit(Double(min(max(selection, bounds.lowerBound), bounds.upperBound)))
                    }
                    .labelStyle(.iconOnly).disabled(availableSeconds == nil)
                }
            }
        }
        .presentationBackground(Color(uiColor: .secondarySystemBackground))
        .presentationDragIndicator(.visible)
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(300)])
        .alert("输入时间", isPresented: $typing) {
            TextField("时:分:秒", text: $input).keyboardType(.numbersAndPunctuation)
            Button("取消", role: .cancel) {}
            Button("跳转") { if let typedTarget { commit(typedTarget) } }
                .disabled(typedTarget == nil)
                .keyboardShortcut(.defaultAction)
        } message: {
            Text("输入秒数、分:秒或时:分:秒")
        }
    }

    private func wheel(_ title: LocalizedStringKey, values: ClosedRange<Int>, selected: Int,
                       change: @escaping (Int) -> Void) -> some View {
        VStack(spacing: 0) {
            Text(title).font(.subheadline).foregroundStyle(.secondary).accessibilityHidden(true)
            Picker(title, selection: Binding(get: { selected }, set: change)) {
                ForEach(values, id: \.self) { value in
                    Text(verbatim: String(format: "%02d", value)).monospacedDigit().tag(value)
                }
            }
            .pickerStyle(.wheel).labelsHidden()
            .frame(maxWidth: .infinity).frame(height: 132)
            .clipped().contentShape(.rect)
            .accessibilityLabel(title)
        }
        .frame(maxWidth: .infinity)
    }

    private func select(_ seconds: Int, within bounds: ClosedRange<Int>) {
        selection = min(max(seconds, bounds.lowerBound), bounds.upperBound)
    }

    private func commit(_ seconds: Double) { seek(seconds); dismiss() }
}
