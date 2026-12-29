#!/bin/bash
# Run after swift test. Verify rejected consumer programs against the built module.
set -eu
dir=$(mktemp -d)
trap 'rm -f "$dir"/{Probe.swift,log}; rmdir "$dir"' EXIT
typecheck() {
    swiftc -swift-version 6 -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$PWD/.build/ModuleCache" \
        -I .build/debug -I .build/debug/Modules -typecheck "$dir/Probe.swift" > "$dir/log" 2>&1
}
# The guide builds on the quick start. Exclude the SwiftPM manifest fragments.
awk '
    /^```swift$/ { swift = 1; next }
    /^```$/ { swift = 0; next }
    swift && !/^\.package\(/ { print }
' README.md docs/*.md > "$dir/Probe.swift"
typecheck || { cat "$dir/log"; exit 1; }

check() {
    printf 'import Hajime\nstruct Probe: Ephemeral { var steps: %s { %s } }\n' "$1" "$2" > "$dir/Probe.swift"
    typecheck
}
reject() {
    if check "$@" || ! grep -q 'Probe.swift:2:.*error:' "$dir/log"; then
        cat "$dir/log"
        echo "Expected declaration to be rejected: $*" >&2
        exit 1
    fi
}
check 'Steps<Int, String>' 'Awaiting { reply in Step("count") { reply.count } }' || { cat "$dir/log"; exit 1; }
reject 'Steps<Void>' 'Background { Step("oops") {} }'
reject 'Steps<Void>' 'Parallel { Background { Step("oops") {} } }'
reject 'Steps<Int>' 'Step("output") { 1 }.when { false }'
reject 'Steps<Int>' 'if Bool.random() { Step("output") { 1 } }'
reject 'Steps<Void, Int>' 'Awaiting { _ in Step("a") {} }; Step("b") {}'
reject 'Steps<Void, Int>' 'Awaiting { _ in Step("a") {} }; Awaiting { _ in Step("b") {} }'
reject 'Steps<Void, Int>' 'Awaiting { _ in Awaiting { _ in Step("a") {} } }'
reject 'Steps<Void, Int>' 'Step("missing") {}'
reject 'Steps<Void, Int>' 'Awaiting { (reply: String) in Step("bad") {} }'
reject 'Steps<Void, Int>' 'if Bool.random() { Awaiting { _ in Step("bad") {} } }'
reject 'Steps<Void, Int>' 'Parallel { Awaiting { _ in Step("bad") {} } }'
