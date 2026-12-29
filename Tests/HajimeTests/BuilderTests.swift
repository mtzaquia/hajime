import Testing

@testable import Hajime

@Test @MainActor func continuationIsLazy() {
    struct Link: Ephemeral {
        var steps: Steps<Int, Int> {
            Awaiting { answer in
                if answer == 1 { Step("first") {} }
                Step("last") { answer }
            }
        }
    }
    guard case .awaiting(let build) = Link().steps.nodes.first else {
        Issue.record("missing boundary")
        return
    }
    #expect(build(0).count == 1)
    #expect(build(1).count == 2)
}
