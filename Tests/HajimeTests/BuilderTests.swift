import Testing

@testable import Hajime

@Test @MainActor func parallelFlattensOnlyDirectChildren() {
    struct Boot: Resident {
        @StepBuilder var inputs: Steps<Void> {
            Parallel {
                Step("one") {}
                Parallel { Step("two") {} }
            }
        }
        var steps: Startup {
            Parallel {
                Parallel { inputs }
                Background(waitingUpTo: .seconds(1)) {
                    inputs
                    Step("after") {}
                }
            }
        }
    }
    guard case .parallel(let branches) = Boot().steps.nodes.first,
        case .background(let budget, let sequence) = branches.last,
        case .parallel(let inner) = sequence.first
    else {
        Issue.record("Expected separate outer and background parallel groups")
        return
    }
    #expect(branches.count == 3)
    #expect(budget == .seconds(1))
    #expect(sequence.count == 2)
    #expect(inner.count == 2)
    #expect(branches.operations.map(\.name) == ["one", "two", "one", "two", "after"])
}

@Test @MainActor func continuationIsLazy() {
    struct Link: Ephemeral {
        var steps: Steps<Int, Int> {
            Awaiting { .handled($0) } then: { answer in
                if answer == 1 { Step("first") {} }
                Step("last") { answer }
            }
        }
    }
    guard case .awaiting(let interceptor) = Link().steps.nodes.first else {
        Issue.record("missing boundary")
        return
    }
    #expect(interceptor.match(0)?().count == 1)
    #expect(interceptor.match(1)?().count == 2)
}
