#!/bin/bash
# Run after swift test. Compile the guides and check invalid consumer declarations.
set -eu
dir=$(mktemp -d)
trap 'rm -f "$dir"/{Probe.swift,Native.swift,log,SharedBanking.*}; rmdir "$dir"' EXIT
compile() {
    swiftc -swift-version 6 -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$PWD/.build/ModuleCache" \
        -I .build/debug -I .build/debug/Modules -I "$dir" "$@"
}
typecheck() {
    compile -typecheck "$dir/Probe.swift" > "$dir/log" 2>&1
}
# Compile the banking declarations in their own module. The native example
# must be able to use them through an ordinary public import.
awk -v shared="$dir/SharedBanking.swift" -v native="$dir/Native.swift" '
    /^```swift$/ { swift = 1; block = ""; next }
    /^```$/ && swift {
        if (block ~ /import SharedBanking/) {
            print block > native
        } else if (FILENAME == "docs/scenarios.md") {
            print block > shared
        } else {
            print block
        }
        swift = 0
    }
    swift && !/^\.package\(/ { block = block $0 "\n" }
' README.md docs/*.md > "$dir/Probe.swift"
compile -emit-module -module-name SharedBanking -emit-module-path "$dir/SharedBanking.swiftmodule" "$dir/SharedBanking.swift"
compile -typecheck "$dir/Native.swift"
typecheck || { cat "$dir/log"; exit 1; }
printf 'import SharedBanking\nlet _ = RequireAccess.self\n' > "$dir/Probe.swift"
if typecheck || ! grep -q 'Probe.swift:2:.*error:' "$dir/log"; then
    echo "The shared access policy must stay private" >&2
    exit 1
fi

check() {
    printf 'import Hajime\nstruct Probe: %s { %s var steps: %s { %s } }\n' "${4:-Ephemeral}" "${3:-}" "$1" "$2" > "$dir/Probe.swift"
    typecheck
}
reject() {
    if check "$@" || ! grep -q 'Probe.swift:2:.*error:' "$dir/log"; then
        cat "$dir/log"
        echo "Expected declaration to be rejected: $*" >&2
        exit 1
    fi
}
check 'Steps<Int, String>' 'Awaiting { .handled($0) } then: { reply in Step("count") { reply.count } }' || { cat "$dir/log"; exit 1; }
reject 'Steps<Void>' 'Background { Step("oops") {} }'
reject 'Steps<Void>' 'Parallel { Background { Step("oops") {} } }'
reject 'Steps<Int>' 'Step("output") { 1 }.when { false }'
reject 'Steps<Int>' 'if Bool.random() { Step("output") { 1 } }'
reject 'Steps<Void, Int>' 'Awaiting { .handled($0) } then: { _ in Step("a") {} }; Step("b") {}'
reject 'Steps<Void, Int>' 'Awaiting { .handled($0) } then: { _ in Step("a") {} }; Awaiting { .handled($0) } then: { _ in Step("b") {} }'
reject 'Steps<Void, Int>' 'Awaiting { .handled($0) } then: { _ in Awaiting { .handled($0) } then: { _ in Step("a") {} } }'
reject 'Steps<Void, Int>' 'Step("missing") {}'
reject 'Steps<Void, Int>' 'Awaiting { (reply: String) in .handled(reply) } then: { _ in Step("bad") {} }'
reject 'Steps<Void, Int>' 'if Bool.random() { Awaiting { .handled($0) } then: { _ in Step("bad") {} } }'
reject 'Steps<Void, Int>' 'Parallel { Awaiting { .handled($0) } then: { _ in Step("bad") {} } }'

# Reusable declarations are inline and must match their owner and output.
check 'Steps<Int>' 'answer' '@StepBuilder var answer: Steps<Int> { Step("value") { 1 } };' || { cat "$dir/log"; exit 1; }
reject 'Steps<Void>' 'answer; Step("after") {}' '@StepBuilder var answer: Steps<Int> { Step("value") { 1 } };'
reject 'Steps<Void>' 'Other().helper' 'struct Other: Resident { @StepBuilder var helper: Steps<Void> { Step("other") {} } };'
reject 'Startup' 'helper' '@StepBuilder var helper: Steps<Void> { Background { Step("cache") {} } };' Resident
reject 'Startup' 'helper' '@StepBuilder var helper: Steps<Void> { Parallel { Background { Step("cache") {} } } };' Resident
reject 'Steps<Void, Int>' 'helper' '@StepBuilder var helper: Steps<Void, Int> { Awaiting { .handled($0) } then: { _ in Step("end") {} } };'
reject 'Steps<Void>' 'helper' '@Builder<Self, Steps<Void, Int>> var helper: Steps<Void, Int> { Awaiting { .handled($0) } then: { _ in Step("end") {} } };'
reject 'Startup' 'Background { helper }' '@Builder<Self, Startup> var helper: Steps<Void> { Background { Step("bad") {} } };' Resident
startup='@Builder<Self, Startup> func cache() -> Block<Self, Void> { Background { Step("cache") {} } };'
check 'Startup' 'Parallel(cache)' "$startup" Resident || { cat "$dir/log"; exit 1; }
reject 'Startup' 'Background { Parallel(cache) }' "$startup" Resident
reject 'Startup' 'helper' "$startup @StepBuilder var helper: Steps<Void> { Parallel(cache) };" Resident

# Child lookup uses the definition type alone. Only residents have readiness.
child='struct Child: Resident, Identifiable { let id: Int };'
check 'Startup' 'Step("lookup") { app in let _: Execution<Child> = try await app[ready: Child.self, timeout: .seconds(1)] }' "$child" Resident || { cat "$dir/log"; exit 1; }
check 'Steps<Void>' 'Step("lookup") { @MainActor app in let _: Execution<Self>? = app[current: Self.self] }' || { cat "$dir/log"; exit 1; }
check 'Startup' 'Step("one") { app in let child = try await app[ready: Child.self]; let _: Execution<Child> = child }' "$child" Resident || { cat "$dir/log"; exit 1; }
check 'Startup' 'Step("both") { app in let (a, b) = try await Hajime.ready(app[ready: Child.self], app[ready: Self.self]); let _: Execution<Child> = a; let _: Execution<Self> = b }' "$child" Resident || { cat "$dir/log"; exit 1; }
reject 'Steps<Void>' 'Step("bad") { app in _ = try await Hajime.ready(app[ready: Child.self], app[ready: Self.self]) }' "$child"
reject 'Startup' 'Step("bad") { app in _ = try await Hajime.ready(app[current: Child.self], app[ready: Self.self]) }' "$child" Resident
reject 'Startup' 'Step("bad") { app in _ = try await app[Child.self] }' "$child" Resident
reject 'Startup' 'Step("bad") { @MainActor app in _ = app[ready: Child.self] }' "$child" Resident
reject 'Startup' 'Step("bad") { app in _ = try await app[ready: Child.self, id: 1] }' "$child" Resident
reject 'Startup' 'Step("bad") { app in try await app.ready(Child.self) }' "$child" Resident
reject 'Steps<Void>' 'Step("bad") { work in _ = try await work[ready: Self.self] }'

# Conditional events accept typed resident lookups, including across multiple parents.
roots='struct Root: Resident {}; let app, entry: Execution<Root>; struct Session: Resident {};'
check 'Startup' '' "$roots var events: Events { .on(Int.self) { _ in .handle(when: app[ready: Session.self], entry[ready: Self.self]) { owner, session, run in let _: Execution<Session> = session; let _: Execution<Self> = run; _ = owner.isReady } } };" Resident || { cat "$dir/log"; exit 1; }
reject 'Startup' '' "$roots var events: Events { .on(Int.self) { _ in .handle(when: app[current: Session.self]) { _, _ in } } };" Resident
reject 'Startup' '' "$roots var events: Events { .on(Int.self) { _ in .handle(when: app[ready: Session.self]) { _ in } } };" Resident
reject 'Steps<Void>' 'Step("work") {}' "$roots var events: Events { .on(Int.self) { _ in .handle(when: app[ready: Self.self]) { _, _ in } } };"

# A split is the only legal restoration boundary. Matching is synchronous.
check 'Steps<Int, String>' 'Awaiting { event -> EventMatch<Int> in guard let n = Int(event) else { return .passed }; return .handled(n) } then: { n in Step("end") { n } }' || { cat "$dir/log"; exit 1; }
reject 'Steps<Void, Int>' 'Awaiting { value in await Task.yield(); return .handled(value) } then: { _ in Step("bad") {} }'
reject 'Steps<Void, Int>' 'Awaiting { .handled($0) } then: { (value: String) in Step("bad") {} }'
reject 'Steps<Int, Int>' 'Awaiting { n in Step("obsolete") { n } }'
check 'Startup' 'Step("restore") { app in await app.spawn(Child(), from: .awaiting) }' 'struct Child: Ephemeral { var steps: Steps<Void, Int> { Awaiting { .handled($0) } then: { _ in Step("end") {} } } };' Resident || { cat "$dir/log"; exit 1; }
reject 'Startup' 'Step("bad") { app in await app.spawn(Child(), from: .awaiting) }' 'struct Child: Ephemeral { var steps: Steps<Void> { Step("noop") {} } };' Resident
reject 'Startup' 'Step("bad") { app in await app.spawn(Child(), from: .awaiting) }' 'struct Child: Resident {};' Resident

# Acceptance is available only on split executions, including a single Void event.
check 'Steps<Void, Void>' 'Awaiting { .handled($0) } then: { _ in Step("end") {} }' '@MainActor func read(_ work: Execution<Self>) -> Bool { work.hasAcceptedAnswer };' || { cat "$dir/log"; exit 1; }
reject 'Steps<Void>' 'Step("run") {}' '@MainActor func read(_ work: Execution<Self>) -> Bool { work.hasAcceptedAnswer };'
reject 'Startup' 'Step("run") {}' '@MainActor func read(_ work: Execution<Self>) -> Bool { work.hasAcceptedAnswer };' Resident

# Requests require typed inputs and a registered provider. Local callbacks stay in Swift.
check 'Startup' 'Step("ask") { app in try await app.request(Prompt()) }' 'struct Prompt: Request {}; var requests: Requests { .handle(Prompt.self) { pending in pending.finish() } };' Resident || { cat "$dir/log"; exit 1; }
reject 'Startup' 'Step("bad") { app in try await app.request { $0.finish() } }' '' Resident
reject 'Startup' 'Step("bad") { app in try await app.request(key: "login") { $0.finish() } }' '' Resident
reject 'Startup' 'Step("bad") { app in try await app.request(Prompt()) { $0.finish() } }' 'struct Prompt: Request {};' Resident
reject 'Startup' 'Step("bad") { app in try await app.perform {} }' '' Resident
reject 'Startup' 'Step("bad") { app in try await app.perform { $0.finish() } }' '' Resident
