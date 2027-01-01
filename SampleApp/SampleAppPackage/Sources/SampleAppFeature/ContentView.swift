import Hajime
import Observation
import SwiftUI

public struct ContentView: View {
    @State private var lab = BootLab()

    public init() {}

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    HeroCard(lab: lab)
                    planCard
                    traceCard
                    performanceCard
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 32)
            }
            .background(Color.secondary.opacity(0.05))
            .navigationDestination(isPresented: $lab.showAccount) {
                ContentUnavailableView(
                    "Account", systemImage: "person.crop.circle",
                    description: Text("Services and account access were both ready when the link opened.")
                )
                .navigationTitle("Account")
            }
        }
        .tint(.orange)
        .onOpenURL { url in
            guard url.scheme == "hajime-sample", url.host == "account" else { return }
            lab.openAccount()
        }
    }

    private var planCard: some View {
        DemoCard {
            CardHeading(
                number: "01",
                title: "Start and await readiness",
                detail: "The cache gets a 0.3-second readiness budget, then the same step continues without delaying the app."
            )

            VStack(spacing: 10) {
                StepRow(step: lab.step(.foundation))

                Image(systemName: "arrow.down")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.tertiary)

                ParallelGroup {
                    StepRow(step: lab.step(.session))
                    StepRow(step: lab.step(.flags))
                }

                Image(systemName: "arrow.down")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.tertiary)

                BackgroundStepGroup {
                    StepRow(step: lab.step(.cache))
                }

                Image(systemName: "arrow.down")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.tertiary)

                StepRow(step: lab.step(.routing))
            }

            Group {
                Toggle("Restore session", isOn: $lab.restoreSession)
                Toggle("Simulate a flag load failure", isOn: $lab.failFlags)
            }
            .disabled(lab.isRunning)

            Button {
                lab.run()
            } label: {
                HStack {
                    Image(systemName: lab.isRunning ? "hourglass" : "play.fill")
                    Text(lab.isRunning ? "Booting…" : lab.hasRun ? "Restart boot" : "Start boot")
                    Spacer()
                    if lab.isRunning {
                        ProgressView().tint(.white)
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryActionButtonStyle())
            .disabled(lab.isRunning)

            Toggle("Lock account", isOn: Binding(
                get: { lab.access.isLocked },
                set: { lab.access.setLocked($0) }
            ))
            if lab.access.isLocked {
                Label("Account links wait here until you unlock.", systemImage: "lock")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button("Open account", systemImage: "link") {
                    lab.openAccount()
                }
                Button("Reset", systemImage: "arrow.counterclockwise") {
                    lab.reset()
                }
                .disabled(!lab.hasRun)
            }
            .buttonStyle(.bordered)
        }
    }

    private var traceCard: some View {
        DemoCard {
            CardHeading(
                number: "02",
                title: "Inspect execution",
                detail: "Readiness appears before the cache step completes, making its one-way transition visible without relying on console output."
            )

            if lab.events.isEmpty {
                ContentUnavailableView(
                    "No execution yet",
                    systemImage: "point.3.connected.trianglepath.dotted",
                    description: Text("Start boot to populate its deterministic trace.")
                )
                .frame(minHeight: 150)
            } else {
                VStack(spacing: 0) {
                    ForEach(lab.events) { event in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(event.elapsed)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 62, alignment: .trailing)

                            Circle()
                                .fill(event.kind.tint)
                                .frame(width: 8, height: 8)

                            Text(event.message)
                                .font(.subheadline)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.vertical, 9)

                        if event.id != lab.events.last?.id {
                            Divider().padding(.leading, 82)
                        }
                    }
                }
            }
        }
    }

    private var performanceCard: some View {
        DemoCard {
            CardHeading(
                number: "03",
                title: "Inspect performance",
                detail: "These intervals come from Instrumentation, the same release-safe stream available to Instruments and telemetry."
            )

            if lab.measurements.isEmpty {
                ContentUnavailableView(
                    "No measurements yet",
                    systemImage: "gauge.with.dots.needle.50percent",
                    description: Text("Start boot to measure its orchestration boundaries.")
                )
                .frame(minHeight: 120)
            } else {
                VStack(spacing: 0) {
                    ForEach(
                        Array(lab.measurements.enumerated()),
                        id: \.offset
                    ) { index, measurement in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(measurement.formattedDuration)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 62, alignment: .trailing)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(measurement.scopeTitle)
                                    .font(.subheadline.weight(.semibold))
                                Text(measurement.scopeDetail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            Image(systemName: measurement.outcomeSymbol)
                                .foregroundStyle(measurement.outcomeTint)
                        }
                        .padding(.vertical, 9)

                        if index != lab.measurements.count - 1 {
                            Divider().padding(.leading, 74)
                        }
                    }
                }
            }
        }
    }
}

struct Application: Resident {
    let events: Events
}

private struct Unlocked: Sendable {}

private struct Unlock: Ephemeral {
    var steps: Steps<Void, Unlocked> {
        Awaiting { .handled($0) } then: { _ in Step("dismiss") {} }
    }
}

private struct OpenAccount: Sendable {
    let servicesID: UUID
}

private struct Access: Resident {
    let prompt: Execution<Unlock>?

    var steps: Startup {
        if let prompt {
            Step("unlock") { try await prompt.value }
        }
    }
}

@Observable
@MainActor
final class AccountAccess {
    let application: Execution<Application>

    var isLocked: Bool {
        guard let prompt = application[current: Unlock.self] else { return false }
        return !prompt.hasAcceptedAnswer
    }

    init(events: Application.Events, instrumentation: Instrumentation) {
        application = Hajime.start(Application(events: events), instrumentation: instrumentation)
        application.spawn(Access(prompt: nil))
    }

    func setLocked(_ locked: Bool) {
        guard locked != isLocked else { return }
        if locked {
            let prompt = application.spawn(Unlock())
            application.spawn(Access(prompt: prompt))
        } else {
            application.send(Unlocked())
        }
    }
}

@Observable
@MainActor
final class BootLab {
    enum StepID: String, Sendable {
        case foundation = "configure-foundation"
        case session = "restore-session"
        case flags = "load-feature-flags"
        case cache = "warm-disk-cache"
        case routing = "prepare-routing"
    }

    private let steps: [StepID: LabStep] = [
        .foundation: LabStep(
            id: .foundation,
            title: "Configure foundation",
            detail: "Sequential · 0.6 seconds"
        ),
        .session: LabStep(
            id: .session,
            title: "Restore session",
            detail: "Parallel · 1.2 seconds"
        ),
        .flags: LabStep(
            id: .flags,
            title: "Load feature flags",
            detail: "Parallel · 0.8 seconds"
        ),
        .cache: LabStep(
            id: .cache,
            title: "Warm disk cache",
            detail: "Utility · 2 seconds total"
        ),
        .routing: LabStep(
            id: .routing,
            title: "Prepare routing",
            detail: "Sequential · 0.5 seconds"
        ),
    ]
    private(set) var events: [LabEvent] = []
    private(set) var measurements: [Instrumentation.Measurement] = []
    private(set) var hasRun = false

    private var startedAt: ContinuousClock.Instant?
    private var runTask: Task<Void, Never>?
    private var progressTask: Task<Void, Never>?
    private var services: Execution<Services>?
    private var launchNumber = 0
    @ObservationIgnored lazy var access = makeAccess()
    private var resetTask: Task<Void, Never>?
    var showAccount = false
    var restoreSession = true
    var failFlags = false
    private enum DemoError: Error { case flagsUnavailable }

    var isRunning: Bool {
        if case .initializing = services?.state { return true }
        return resetTask != nil
    }

    var hasFailed: Bool {
        if case .failed = services?.state { return true }
        return false
    }

    func step(_ id: StepID) -> LabStep {
        var step = steps[id]!
        guard let progress = services?.startupProgress.first(where: { $0.name == id.rawValue }) else {
            return step
        }
        step.state = switch progress.phase {
        case .skipped: .skipped
        case .running: .running
        case .continuing: .continuing
        case .succeeded: .completed
        case .failed: .failed
        case .cancelled: .cancelled
        }
        return step
    }

    func openAccount() {
        if let resetTask {
            Task { [weak self] in
                await resetTask.value
                self?.openAccount()
            }
            return
        }
        if services == nil { run() }
        append("Account link received", kind: .plan)
        if hasFailed {
            append("Account unavailable", kind: .failure)
            return
        }
        guard let services else { return }
        access.application.send(OpenAccount(servicesID: services.info.id))
    }

    private struct Navigate: Ephemeral {
        weak var lab: BootLab?
        let app: Execution<Application>

        var steps: Steps<Void> {
            Step("open-account") { @MainActor in
                if lab?.access.isLocked == true {
                    lab?.append("Waiting for unlock", kind: .plan)
                }
                let (services, _) = try await Hajime.ready(
                    app[ready: Services.self],
                    app[ready: Access.self]
                )
                guard let lab, services === lab.services else { return }
                lab.showAccount = true
                lab.append("Account opened", kind: .completed)
            }
        }
    }

    func run() {
        guard resetTask == nil else { return }
        clearTrace()
        hasRun = true
        startedAt = .now
        launchNumber += 1
        append("Attempt \(launchNumber)", kind: .plan)
        let current = access.application.spawn(Services(lab: self, isRestart: launchNumber > 1))
        services = current
        let progress = current.progress
        progressTask = Task { [weak self] in
            for await step in progress {
                guard let self, !Task.isCancelled, services === current else { return }
                record(step)
            }
        }
        runTask = Task { [weak self] in
            do {
                try await current.ready()
                guard !Task.isCancelled, self?.services === current else { return }
                self?.append("App ready", kind: .plan)
            } catch {
                guard !Task.isCancelled, self?.services === current, !CancellationReason.isCancellation(error) else { return }
                let flagsUnavailable = error as? DemoError == .flagsUnavailable
                self?.append(flagsUnavailable ? "Feature flags unavailable" : "Initialization failed", kind: .failure)
            }
        }
    }

    func reset() {
        guard resetTask == nil else { return }
        let previous = access.application
        services = nil
        access = makeAccess()
        launchNumber = 0
        clearTrace()
        resetTask = Task { [weak self] in
            await previous.stop()
            self?.resetTask = nil
        }
    }

    private func clearTrace() {
        showAccount = false
        runTask?.cancel()
        progressTask?.cancel()
        runTask = nil
        progressTask = nil
        hasRun = false
        events = []
        measurements = []
        startedAt = nil
    }

    private func makeAccess() -> AccountAccess {
        let events: Application.Events = .on(OpenAccount.self) { [weak self] link in
            .handled { @MainActor [weak self] app in
                guard let services = app[current: Services.self], services.info.id == link.servicesID else { return }
                // The handler supplies a non-owning root handle. A restart stops navigation.
                services.spawn(Navigate(lab: self, app: app))
            }
        }
        return AccountAccess(events: events, instrumentation: .measurements { [weak self] measurement in
            guard measurement.execution.is(Services.self) else { return }
            Task { @MainActor [weak self] in
                guard let self, services?.info.id == measurement.execution.id else { return }
                record(measurement)
            }
        })
    }

    private struct Services: Resident {
        weak var lab: BootLab?
        let isRestart: Bool
        var name: String { isRestart ? "Services.Restart" : "Services.Start" }

        var steps: Startup {
            Step("configure-foundation") {
                try await Task.sleep(for: .milliseconds(600))
            }

            Parallel { launchInputs }

            Background(waitingUpTo: .milliseconds(300)) {
                Step("warm-disk-cache", priority: .utility) {
                    try await Task.sleep(for: .seconds(2))
                }
            }

            Step("prepare-routing") {
                try await Task.sleep(for: .milliseconds(500))
            }
        }

        @StepBuilder private var launchInputs: Steps<Void> {
            Step("restore-session") {
                try await Task.sleep(for: .milliseconds(1_200))
            }
            .when { @MainActor in lab?.restoreSession == true }

            Step("load-feature-flags") { @MainActor in
                try await Task.sleep(for: .milliseconds(800))
                if lab?.failFlags == true { throw DemoError.flagsUnavailable }
            }
        }
    }

    private func record(_ progress: StepProgress) {
        guard hasRun, let id = StepID(rawValue: progress.name), let title = steps[id]?.title else { return }

        let message: String
        let kind: LabEvent.Kind
        switch progress.phase {
        case .skipped:
            message = "\(title) skipped"
            kind = .plan
        case .running:
            message = "\(title) started"
            kind = .started
        case .continuing:
            message = "\(title) released readiness"
            kind = .plan
        case .succeeded:
            message = "\(title) completed"
            kind = .completed
        case .failed(let failure):
            let outcome = progress.isNonFatalFailure ? "failed (non-fatal)" : "failed"
            message = "\(title) \(outcome) — \(failure.errorType)"
            kind = .failure
        case .cancelled:
            message = "\(title) cancelled"
            kind = .plan
        }

        append(message, kind: kind)
    }

    private func record(_ measurement: Instrumentation.Measurement) {
        measurements.append(measurement)
        measurements.sort { $0.interval.startOffset < $1.interval.startOffset }
    }

    private func append(_ message: String, kind: LabEvent.Kind) {
        let elapsed: Duration
        if let startedAt {
            elapsed = startedAt.duration(to: .now)
        } else {
            elapsed = .zero
        }

        events.append(LabEvent(message: message, kind: kind, duration: elapsed))
    }
}

private extension Instrumentation.Measurement {
    var scopeTitle: String {
        switch scope {
        case .startup: "Complete boot"
        case .execution: "Execution"
        case .step(let name, _): name
        case .request(let name): name
        case .awaiting: "Waiting for callback"
        case .readinessBudget: "Readiness budget"
        case .teardown: "Teardown"
        }
    }

    var scopeDetail: String {
        switch scope {
        case .step(_, let priority): "step · priority \(priority.sampleDescription)"
        case .readinessBudget: "time before startup can continue"
        default: execution.name
        }
    }

    var formattedDuration: String {
        let components = duration.components
        let milliseconds = components.seconds * 1_000
            + components.attoseconds / 1_000_000_000_000_000
        return String(format: "%.0f ms", Double(milliseconds))
    }

    var outcomeSymbol: String {
        switch outcome {
        case .succeeded: "checkmark.circle.fill"
        case .failed: "xmark.octagon.fill"
        case .cancelled: "slash.circle.fill"
        case .releasedReadiness: "arrow.up.right.circle.fill"
        }
    }

    var outcomeTint: Color {
        switch outcome {
        case .succeeded: .green
        case .failed: .red
        case .cancelled: .secondary
        case .releasedReadiness: .teal
        }
    }
}

private extension TaskPriority {
    var sampleDescription: String {
        if self == .userInitiated { return "user initiated" }
        if self == .medium { return "medium" }
        if self == .utility { return "utility" }
        if self == .background { return "background" }
        return "custom"
    }
}

struct LabStep: Identifiable {
    enum State: Equatable {
        case pending
        case skipped
        case running
        case continuing
        case completed
        case failed
        case cancelled

        var title: String {
            switch self {
            case .skipped: "Skipped"
            case .pending: "Pending"
            case .running: "Running"
            case .continuing: "Continuing"
            case .completed: "Complete"
            case .failed: "Failed"
            case .cancelled: "Cancelled"
            }
        }

        var symbol: String {
            switch self {
            case .skipped: "arrow.right.to.line.circle"
            case .pending: "circle.dashed"
            case .running: "arrow.trianglehead.2.clockwise.rotate.90"
            case .continuing: "arrow.turn.up.right"
            case .completed: "checkmark.circle.fill"
            case .failed: "xmark.octagon.fill"
            case .cancelled: "slash.circle.fill"
            }
        }

        var tint: Color {
            switch self {
            case .pending, .skipped: .secondary
            case .running: .orange
            case .continuing: .teal
            case .completed: .green
            case .failed: .red
            case .cancelled: .secondary
            }
        }
    }

    let id: BootLab.StepID
    let title: String
    let detail: String
    var state: State = .pending
}

struct LabEvent: Identifiable {
    enum Kind {
        case plan
        case started
        case completed
        case failure

        var tint: Color {
            switch self {
            case .plan: .indigo
            case .started: .orange
            case .completed: .green
            case .failure: .red
            }
        }
    }

    let id = UUID()
    let message: String
    let kind: Kind
    let duration: Duration

    var elapsed: String {
        let components = duration.components
        let milliseconds = components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000
        return String(format: "+%.2fs", Double(milliseconds) / 1_000)
    }
}

private struct HeroCard: View {
    let lab: BootLab

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Label("INTERACTIVE SAMPLE", systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.caption2.weight(.bold))
                    .tracking(1.2)
                Spacer()
                Text(status)
                    .font(.caption2.weight(.bold).monospaced())
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(.white.opacity(0.16), in: Capsule())
            }

            VStack(alignment: .leading, spacing: 7) {
                Text("Hajime Boot Lab")
                    .font(.largeTitle.bold())
                Text("Watch declaration order form a predictable boot timeline—and see independent work overlap.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.82))
            }

            HStack(spacing: 10) {
                Label("Sequence", systemImage: "arrow.down")
                Spacer()
                Label("Parallel", systemImage: "arrow.left.and.right")
                Spacer()
                Label("Background", systemImage: "arrow.turn.up.right")
            }
            .font(.caption.weight(.semibold))
            .padding(12)
            .background(.black.opacity(0.15), in: RoundedRectangle(cornerRadius: 14))
        }
        .foregroundStyle(.white)
        .padding(22)
        .background(
            LinearGradient(
                colors: [.orange, .pink, .indigo],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 24)
        )
        .shadow(color: .orange.opacity(0.18), radius: 20, y: 10)
        .padding(.top, 8)
    }

    private var status: String {
        if lab.isRunning { return "BOOTING" }
        if lab.hasFailed { return "FAILED" }
        if lab.hasRun { return "READY" }
        return "IDLE"
    }
}

private struct ParallelGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Parallel", systemImage: "arrow.left.and.right")
                .font(.caption.weight(.bold))
                .foregroundStyle(.indigo)
            content()
        }
        .padding(12)
        .background(.indigo.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18)
                .stroke(.indigo.opacity(0.2), style: StrokeStyle(lineWidth: 1, dash: [5]))
        }
    }
}

private struct BackgroundStepGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Background · waits up to 0.3s", systemImage: "arrow.turn.up.right")
                .font(.caption.weight(.bold))
                .foregroundStyle(.teal)
            content()
        }
        .padding(12)
        .background(.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18)
                .stroke(
                    .teal.opacity(0.25),
                    style: StrokeStyle(lineWidth: 1, dash: [3, 4])
                )
        }
    }
}

private struct StepRow: View {
    let step: LabStep

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: step.state.symbol)
                .font(.title3)
                .foregroundStyle(step.state.tint)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 3) {
                Text(step.title)
                    .font(.subheadline.weight(.semibold))
                Text(step.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Text(step.state.title)
                .font(.caption2.weight(.bold))
                .foregroundStyle(step.state.tint)
        }
        .padding(13)
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .stroke(.quaternary, lineWidth: 1)
        }
    }
}

private struct CardHeading: View {
    let number: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number)
                .font(.caption.bold().monospaced())
                .foregroundStyle(.orange)
                .padding(8)
                .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.title3.bold())
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct DemoCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            content()
        }
        .padding(18)
        .background(.background, in: RoundedRectangle(cornerRadius: 22))
        .overlay {
            RoundedRectangle(cornerRadius: 22)
                .stroke(.quaternary, lineWidth: 1)
        }
    }
}

private struct PrimaryActionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .frame(minHeight: 50)
            .background(
                configuration.isPressed ? Color.orange.opacity(0.72) : Color.orange,
                in: RoundedRectangle(cornerRadius: 15)
            )
    }
}
