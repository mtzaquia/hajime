import Hajime
import Testing

private let shared = Step("shared") {}
private struct Boot: Resident, Swappable {
    var steps: Startup {
        shared
        Parallel {
            Background { Step("side") {} }
            Step("required") { @MainActor app in _ = app.definition }
        }
        Background(waitingUpTo: .seconds(1)) {
            Parallel {
                Step("one") {}.when { false }
                Step("two") {}
            }
        }
    }
}

private struct Reply: Sendable { let code: Int }
private struct Link: Ephemeral, Swappable {
    let id: Int
    var steps: Steps<Int, Reply> {
        shared
        Awaiting { reply in
            Step("confirm") { flow in _ = flow.definition.id }
            Step("answer") { reply.code }
        }
    }
}

@Test func declarationsInferAnswerAndOwner() {
    let _: ByType = Boot().id
    let _: Int = Link(id: 1).id
    _ = Boot().steps
    _ = Link(id: 2).steps
}
