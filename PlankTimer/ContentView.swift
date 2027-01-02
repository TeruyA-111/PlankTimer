//
//  ContentView.swift
//  PlankTimer
//
//  Drop this file into your Xcode project (drag into the navigator,
//  make sure "Copy items if needed" + your app target are checked).
//  Then in your App.swift, make sure the root view is `ContentView()`.
//
//  - Auto: fixed 10-exercise menu, all 30s (1 lap, 10s prep, 10s rest)
//  - Custom: configurable work / rest / sets (persisted via @AppStorage)
//  - Circular progress ring, voice (ja-JP), pause / resume / reset
//

import SwiftUI
import Combine
import AVFoundation
import AudioToolbox
import UIKit

// MARK: - Theme

enum Theme {
    static let background = Color.black
    static let accent = Color(red: 1.0, green: 0.84, blue: 0.0)
    static let text = Color.white
    static let muted = Color.white.opacity(0.7)
    static let card = Color.white.opacity(0.08)
    static let ringTrack = Color.white.opacity(0.15)

    static let restBackground = Color.white
    static let restText = Color.black
    static let restMuted = Color.black.opacity(0.55)
    static let restRingTrack = Color.black.opacity(0.12)
}

// MARK: - Menu

enum WorkoutMode: String, CaseIterable, Identifiable {
    case auto
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "自動"
        case .custom: return "カスタム"
        }
    }
}

struct ExerciseStep: Identifiable {
    let id: Int
    let name: String
    let seconds: Int
    let announcement: String
    let imageName: String?
}

enum WorkoutMenu {
    static let prepSeconds = 10
    static let autoRestSeconds = 10

    static let autoExercises: [ExerciseStep] = [
        ExerciseStep(id: 1, name: "フルプランク", seconds: 30, announcement: "フルプランク", imageName: "full-plank"),
        ExerciseStep(id: 2, name: "エルボープランク", seconds: 30, announcement: "エルボープランク", imageName: "elbow-plank"),
        ExerciseStep(id: 3, name: "ワイドスタンスプランク", seconds: 30, announcement: "ワイドスタンスプランク", imageName: "wide-stance-plank"),
        ExerciseStep(id: 4, name: "足上げプランク（右）", seconds: 30, announcement: "足上げプランク、右", imageName: "leg-raise-right"),
        ExerciseStep(id: 5, name: "足上げプランク（左）", seconds: 30, announcement: "足上げプランク、左", imageName: "leg-raise-left"),
        ExerciseStep(id: 6, name: "サイドプランク（右）", seconds: 30, announcement: "サイドプランク、右", imageName: "side-plank-right"),
        ExerciseStep(id: 7, name: "サイドプランク（左）", seconds: 30, announcement: "サイドプランク、左", imageName: "side-plank-left"),
        ExerciseStep(id: 8, name: "リバースプランク", seconds: 30, announcement: "リバースプランク", imageName: "elbow-reverse-plank"),
        ExerciseStep(id: 9, name: "エルボープランク", seconds: 30, announcement: "エルボープランク", imageName: "elbow-plank"),
        ExerciseStep(id: 10, name: "フルプランク", seconds: 30, announcement: "フルプランク", imageName: "full-plank"),
    ]

    static var autoWorkSeconds: Int {
        autoExercises.reduce(0) { $0 + $1.seconds }
    }
}

// MARK: - Phase model

enum PhaseKind {
    case prep
    case work
    case rest

    var color: Color {
        switch self {
        case .prep: return Theme.accent.opacity(0.75)
        case .work: return Theme.accent
        case .rest: return Theme.text
        }
    }

    var isWaiting: Bool {
        switch self {
        case .prep, .rest: return true
        case .work: return false
        }
    }
}

struct PlankPhase {
    let kind: PhaseKind
    let duration: TimeInterval
    let title: String
    let progressText: String
    let announcement: String
    let imageName: String?
}

// MARK: - View model

@MainActor
final class PlankTimerViewModel: ObservableObject {

    // Settings (persisted). @Published so the setup screen refreshes on change.
    @Published var mode: WorkoutMode {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "plank.mode") }
    }
    @Published var workSeconds: Int {
        didSet { UserDefaults.standard.set(workSeconds, forKey: "plank.workSeconds") }
    }
    @Published var restSeconds: Int {
        didSet { UserDefaults.standard.set(restSeconds, forKey: "plank.restSeconds") }
    }
    @Published var sets: Int {
        didSet { UserDefaults.standard.set(sets, forKey: "plank.sets") }
    }
    @Published var voiceEnabled: Bool {
        didSet { UserDefaults.standard.set(voiceEnabled, forKey: "plank.voiceEnabled") }
    }

    // Running state
    @Published var screen: Screen = .setup
    @Published var currentPhaseIndex: Int = 0
    @Published var remaining: TimeInterval = 0
    @Published var isPaused: Bool = false

    enum Screen { case setup, running, finished }

    private var phases: [PlankPhase] = []
    private var phaseEndDate: Date = .now
    private var remainingAtPause: TimeInterval = 0
    private var timer: Timer?
    private var lastSpokenSecond: Int?
    private var announcedIndex: Int = -1

    private let synthesizer = AVSpeechSynthesizer()

    init() {
        let defaults = UserDefaults.standard
        mode = WorkoutMode(rawValue: defaults.string(forKey: "plank.mode") ?? "") ?? .auto
        workSeconds = (defaults.object(forKey: "plank.workSeconds") as? Int) ?? 30
        restSeconds = (defaults.object(forKey: "plank.restSeconds") as? Int) ?? 15
        sets = (defaults.object(forKey: "plank.sets") as? Int) ?? 5
        voiceEnabled = (defaults.object(forKey: "plank.voiceEnabled") as? Bool) ?? true
    }

    var currentPhase: PlankPhase? {
        guard currentPhaseIndex < phases.count else { return nil }
        return phases[currentPhaseIndex]
    }

    var totalSeconds: Int {
        WorkoutMenu.prepSeconds + workSecondsTotal + restSecondsTotal
    }

    var totalDurationText: String {
        Self.format(minSec: totalSeconds)
    }

    var workSecondsTotal: Int {
        switch mode {
        case .auto:
            return WorkoutMenu.autoWorkSeconds
        case .custom:
            return sets * workSeconds
        }
    }

    var restSecondsTotal: Int {
        switch mode {
        case .auto:
            return max(0, WorkoutMenu.autoExercises.count - 1) * WorkoutMenu.autoRestSeconds
        case .custom:
            return max(0, sets - 1) * restSeconds
        }
    }

    var finishedSummary: String {
        switch mode {
        case .auto:
            return "\(WorkoutMenu.autoExercises.count)種目、合計\(Self.format(minSec: workSecondsTotal))のプランクを完了しました。"
        case .custom:
            return "\(sets)セット、合計\(Self.format(minSec: workSecondsTotal))のプランクを完了しました。"
        }
    }

    var progressFraction: Double {
        guard let phase = currentPhase, phase.duration > 0 else { return 0 }
        return max(0, min(1, remaining / phase.duration))
    }

    static func format(minSec totalSeconds: Int) -> String {
        let m = totalSeconds / 60
        let s = totalSeconds % 60
        if m <= 0 { return "\(s)秒" }
        if s == 0 { return "\(m)分" }
        return "\(m)分\(s)秒"
    }

    func clockText(_ seconds: TimeInterval) -> String {
        "\(max(0, Int(seconds.rounded(.up))))"
    }

    // MARK: Lifecycle

    func start() {
        phases = Self.buildPhases(mode: mode, work: workSeconds, rest: restSeconds, sets: sets)
        currentPhaseIndex = 0
        announcedIndex = -1
        isPaused = false
        screen = .running
        UIApplication.shared.isIdleTimerDisabled = true
        enterPhase(0)
        startTicking()
    }

    func togglePause() {
        guard screen == .running else { return }
        if isPaused {
            isPaused = false
            phaseEndDate = Date().addingTimeInterval(remainingAtPause)
            UIApplication.shared.isIdleTimerDisabled = true
        } else {
            isPaused = true
            remainingAtPause = phaseEndDate.timeIntervalSinceNow
            synthesizer.stopSpeaking(at: .immediate)
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    func reset() {
        timer?.invalidate()
        timer = nil
        synthesizer.stopSpeaking(at: .immediate)
        UIApplication.shared.isIdleTimerDisabled = false
        screen = .setup
        isPaused = false
    }

    // MARK: Private

    private static func buildPhases(mode: WorkoutMode, work: Int, rest: Int, sets: Int) -> [PlankPhase] {
        switch mode {
        case .auto:
            return buildExercisePhases(
                exercises: WorkoutMenu.autoExercises,
                prep: WorkoutMenu.prepSeconds,
                rest: WorkoutMenu.autoRestSeconds,
                progressNoun: "種目"
            )
        case .custom:
            let exercises = (1...max(1, sets)).map { index in
                ExerciseStep(id: index, name: "プランク中", seconds: work, announcement: "\(index)セット目", imageName: "full-plank")
            }
            return buildExercisePhases(
                exercises: exercises,
                prep: WorkoutMenu.prepSeconds,
                rest: rest,
                progressNoun: "セット"
            )
        }
    }

    private static func buildExercisePhases(
        exercises: [ExerciseStep],
        prep: Int,
        rest: Int,
        progressNoun: String
    ) -> [PlankPhase] {
        let total = max(1, exercises.count)
        let first = exercises[0]
        var result: [PlankPhase] = [
            PlankPhase(
                kind: .prep,
                duration: TimeInterval(prep),
                title: "準備",
                progressText: "\(progressNoun) 1 / \(total)",
                announcement: "準備してください",
                imageName: first.imageName
            )
        ]

        for (index, exercise) in exercises.enumerated() {
            let number = index + 1
            let next = index + 1 < exercises.count ? exercises[index + 1] : nil

            result.append(
                PlankPhase(
                    kind: .work,
                    duration: TimeInterval(exercise.seconds),
                    title: exercise.name,
                    progressText: "\(progressNoun) \(number) / \(total)",
                    announcement: "\(exercise.announcement)、スタート",
                    imageName: exercise.imageName
                )
            )

            if let next, rest > 0 {
                result.append(
                    PlankPhase(
                        kind: .rest,
                        duration: TimeInterval(rest),
                        title: "休憩中",
                        progressText: "\(progressNoun) \(number) / \(total)",
                        announcement: "休憩。次は、\(next.announcement)",
                        imageName: next.imageName
                    )
                )
            }
        }

        return result
    }

    private func enterPhase(_ index: Int) {
        guard index < phases.count else { return }
        let phase = phases[index]
        phaseEndDate = Date().addingTimeInterval(phase.duration)
        lastSpokenSecond = nil

        if announcedIndex != index {
            announcedIndex = index
            switch phase.kind {
            case .prep:
                speak(phase.announcement)
            case .work:
                beep(1103)
                speak(phase.announcement)
            case .rest:
                beep(1104)
                speak(phase.announcement)
            }
        }
    }

    private func startTicking() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        guard screen == .running, !isPaused, currentPhase != nil else { return }
        let remainingNow = phaseEndDate.timeIntervalSinceNow

        if remainingNow <= 0 {
            advance()
            return
        }

        remaining = remainingNow
        let remainingSecondsInt = Int(remainingNow.rounded(.up))
        if (1...3).contains(remainingSecondsInt), remainingSecondsInt != lastSpokenSecond {
            lastSpokenSecond = remainingSecondsInt
            beep(1057)
        }
    }

    private func advance() {
        currentPhaseIndex += 1
        if currentPhaseIndex >= phases.count {
            finish()
            return
        }
        enterPhase(currentPhaseIndex)
    }

    private func finish() {
        timer?.invalidate()
        timer = nil
        UIApplication.shared.isIdleTimerDisabled = false
        screen = .finished
        beep(1025)
        speak("お疲れさまでした。メニュー完了です")
    }

    private func beep(_ systemSoundID: SystemSoundID) {
        AudioServicesPlaySystemSound(systemSoundID)
    }

    private func speak(_ text: String) {
        guard voiceEnabled else { return }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "ja-JP")
        utterance.rate = 0.52
        synthesizer.speak(utterance)
    }
}

// MARK: - Root view

struct ContentView: View {
    @StateObject private var vm = PlankTimerViewModel()

    private var isWaiting: Bool {
        vm.screen == .running && (vm.currentPhase?.kind.isWaiting ?? false)
    }

    var body: some View {
        ZStack {
            (isWaiting ? Theme.restBackground : Theme.background)
                .ignoresSafeArea()
            switch vm.screen {
            case .setup:
                SetupView(vm: vm)
            case .running:
                RunningView(vm: vm)
            case .finished:
                FinishedView(vm: vm)
            }
        }
        .foregroundStyle(isWaiting ? Theme.restText : Theme.text)
        .tint(Theme.accent)
        .preferredColorScheme(isWaiting ? .light : .dark)
        .animation(.easeInOut(duration: 0.25), value: isWaiting)
    }
}

// MARK: - Setup screen

struct SetupView: View {
    @ObservedObject var vm: PlankTimerViewModel

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("プランクタイマー")
                        .font(.system(size: 30, weight: .bold, design: .rounded))
                        .foregroundStyle(Theme.accent)
                    Text(vm.mode == .auto
                         ? "決まった10種目を、1周だけ行います。"
                         : "ワーク・休憩・セット数を自分で決めます。")
                        .font(.subheadline)
                        .foregroundStyle(Theme.muted)
                        .padding(.bottom, 4)

                    Picker("モード", selection: $vm.mode) {
                        ForEach(WorkoutMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.bottom, 8)

                    if vm.mode == .auto {
                        AutoMenuCard()
                    } else {
                        StepperField(title: "ワーク時間", hint: "プランクを保持する時間",
                                     value: $vm.workSeconds, step: 5, range: 5...300, unit: "秒")
                        StepperField(title: "休憩時間", hint: "セットの間の休憩",
                                     value: $vm.restSeconds, step: 5, range: 0...180, unit: "秒")
                        StepperField(title: "セット数", hint: "繰り返す回数",
                                     value: $vm.sets, step: 1, range: 1...20, unit: "")
                    }

                    Toggle(isOn: $vm.voiceEnabled) {
                        VStack(alignment: .leading) {
                            Text("音声アナウンス").font(.body.weight(.medium))
                            Text("開始・終了・種目名を読み上げ")
                                .font(.caption).foregroundStyle(Theme.muted)
                        }
                    }
                    .padding(16)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 16))
                }
                .padding(20)
            }

            VStack(spacing: 12) {
                HStack {
                    Text("合計時間")
                    Spacer()
                    Text(vm.totalDurationText)
                        .fontWeight(.bold)
                        .monospacedDigit()
                        .foregroundStyle(Theme.accent)
                }
                .font(.subheadline)
                .foregroundStyle(Theme.muted)

                Button {
                    vm.start()
                } label: {
                    Text("スタート")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .foregroundStyle(Theme.background)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(Theme.background)
        }
    }
}

struct PoseImage: View {
    let name: String?
    var height: CGFloat = 140
    var bordered: Bool = false

    var body: some View {
        if let name {
            Image(name)
                .resizable()
                .scaledToFit()
                .padding(8)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 16))
                .overlay {
                    if bordered {
                        RoundedRectangle(cornerRadius: 16)
                            .stroke(Color.black.opacity(0.12), lineWidth: 1)
                    }
                }
        }
    }
}

struct AutoMenuCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("1周メニュー").font(.body.weight(.medium))
            Text("開始前に準備10秒、種目のあいだは休憩10秒")
                .font(.caption)
                .foregroundStyle(Theme.muted)

            ForEach(WorkoutMenu.autoExercises) { exercise in
                HStack(spacing: 12) {
                    if let imageName = exercise.imageName {
                        Image(imageName)
                            .resizable()
                            .scaledToFit()
                            .padding(4)
                            .frame(width: 52, height: 40)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                    }
                    Text("\(exercise.id). \(exercise.name)")
                    Spacer()
                    Text("\(exercise.seconds)秒")
                        .fontWeight(.bold)
                        .monospacedDigit()
                        .foregroundStyle(Theme.accent)
                }
                .font(.subheadline)
            }
        }
        .padding(16)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16))
    }
}

struct StepperField: View {
    let title: String
    let hint: String
    @Binding var value: Int
    let step: Int
    let range: ClosedRange<Int>
    let unit: String

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                Text(hint).font(.caption).foregroundStyle(Theme.muted)
            }
            Spacer()
            HStack(spacing: 14) {
                Button { value = max(range.lowerBound, value - step) } label: {
                    Image(systemName: "minus").frame(width: 34, height: 34)
                }
                .buttonStyle(.bordered)
                .tint(Theme.text)

                Text("\(value)\(unit)")
                    .font(.system(.body, design: .rounded).weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(Theme.accent)
                    .frame(minWidth: 54)

                Button { value = min(range.upperBound, value + step) } label: {
                    Image(systemName: "plus").frame(width: 34, height: 34)
                }
                .buttonStyle(.bordered)
                .tint(Theme.text)
            }
        }
        .padding(16)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16))
    }
}

// MARK: - Running screen

struct RunningView: View {
    @ObservedObject var vm: PlankTimerViewModel

    private var isWaiting: Bool {
        vm.currentPhase?.kind.isWaiting ?? false
    }

    private var primaryText: Color { isWaiting ? Theme.restText : Theme.text }
    private var secondaryText: Color { isWaiting ? Theme.restMuted : Theme.muted }
    private var clockColor: Color { isWaiting ? Theme.restText : Theme.accent }
    private var ringColor: Color { isWaiting ? Theme.restText : (vm.currentPhase?.kind.color ?? Theme.accent) }
    private var ringTrack: Color { isWaiting ? Theme.restRingTrack : Theme.ringTrack }

    var body: some View {
        VStack(spacing: 18) {
            HStack {
                Spacer()
                Button("設定を編集") { vm.reset() }
                    .font(.caption)
                    .foregroundStyle(secondaryText)
            }

            Text(vm.currentPhase?.progressText ?? "")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(secondaryText)

            PoseImage(name: vm.currentPhase?.imageName, height: 132, bordered: isWaiting)

            ZStack {
                Circle()
                    .stroke(ringTrack, lineWidth: 10)
                Circle()
                    .trim(from: 0, to: vm.progressFraction)
                    .stroke(ringColor, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 0.2), value: vm.progressFraction)

                Text(vm.clockText(vm.remaining))
                    .font(.system(size: 48, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(clockColor)
            }
            .frame(width: 220, height: 220)

            Text(vm.currentPhase?.title ?? "")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isWaiting ? Theme.restText : Theme.accent)

            HStack(spacing: 12) {
                Button(vm.isPaused ? "再開" : "一時停止") { vm.togglePause() }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                    .foregroundStyle(Theme.background)
                    .frame(maxWidth: .infinity)

                Button("リセット") { vm.reset() }
                    .buttonStyle(.bordered)
                    .tint(primaryText)
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .padding(.top, 10)

            Spacer()
        }
        .padding(20)
    }
}

// MARK: - Finished screen

struct FinishedView: View {
    @ObservedObject var vm: PlankTimerViewModel

    var body: some View {
        VStack(spacing: 10) {
            Spacer()
            Text("🪵").font(.system(size: 46))
            Text("お疲れさまでした")
                .font(.system(size: 26, weight: .bold, design: .rounded))
                .foregroundStyle(Theme.accent)
            Text(vm.finishedSummary)
                .font(.subheadline)
                .foregroundStyle(Theme.muted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
                .padding(.bottom, 20)

            Button("もう一度") { vm.start() }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .foregroundStyle(Theme.background)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 40)
            Spacer()
        }
        .padding(20)
    }
}

#Preview {
    ContentView()
}
