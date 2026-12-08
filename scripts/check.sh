#!/bin/bash
# Unit-test gate: swift test for Packages/SessionEngine (the only package with tests).
# At background priority. Xcode tests use one simulator (no parallel clones),
# shut down again afterwards if this script booted it.
# Exit 0 = green (or NO TESTS: nothing covers the change). Anything else = red,
# with the failing tests listed.
#
#   scripts/check.sh                       # tests related to the change
#   scripts/check.sh --all                 # every unit test (nightly)
#   scripts/check.sh FooTests              # only these test classes/suites
#
# "Related": Swift files changed against the default branch (committed,
# uncommitted or new) -> the types they declare -> test files that mention
# those types, plus changed test files. Project, packages, test plans or this
# script changing runs everything. UI tests never run here.
#
# Env:
#   CHECK_SIM_ID   simulator UDID to use (default: first available iPhone)
#   DEVELOPER_DIR  Xcode to use (default: xcode-select's)
set -uo pipefail

cd "$(dirname "$0")/.."

# --- repo config ----------------------------------------------------------
base_branch=origin/main
container=()
scheme=
test_plan=""                     # scheme's default plan
platform=sim                   # sim = iPhone simulator, mac = platform=macOS
xc_tests=()   # <test sources dir>:<test target>
pkg_tests=(Packages/SessionEngine/Tests:Packages/SessionEngine)   # <package Tests dir>:<package path>, run with swift test
prepare() { :; }
# ---------------------------------------------------------------------------

# Types declared at top level of test files: test classes and suites (helpers
# too, which match no test and are ignored).
test_types() {
    grep -hoE '^([a-z@A-Z]+ )*(final )?(class|struct) [A-Za-z_][A-Za-z0-9_]*' "$@" |
        awk '{print $NF}' | sort -u
}

# Prints ALL, or one "<kind> <name> <Type>" line per related test type,
# kind = xc (name = test target) or pkg (name = package path).
related_tests() {
    local base changed
    base=$(git merge-base HEAD "$base_branch")
    changed=$( { git diff --name-only "$base"; git ls-files --others --exclude-standard; } | sort -u)
    if echo "$changed" | grep -qE '\.xcdatamodel|\.pbxproj|project\.yml|Package\.(swift|resolved)|\.xctestplan|\.xcscheme|^scripts/check\.sh$'; then
        echo ALL
        return
    fi
    local types=() srcs=() f t
    while read -r f; do
        [ -f "$f" ] && [[ "$f" == *.swift ]] || continue
        srcs+=("$f")
        while read -r t; do types+=("$t"); done < <(grep -hoE \
            '^[[:space:]]*([a-z@A-Z]+ )*(class|struct|enum|actor|protocol|extension) [A-Za-z_][A-Za-z0-9_]*' "$f" |
            awk '{print $NF}' | grep -vxE 'func|var|let|init|subscript|case' | sort -u)
    done <<< "$changed"
    [ ${#srcs[@]} -gt 0 ] || return 0
    local pattern="" entry dir name kind hits
    [ ${#types[@]} -gt 0 ] && { pattern=$(printf '%s|' "${types[@]}"); pattern="${pattern%|}"; }
    for entry in ${xc_tests[@]+"${xc_tests[@]}"} ${pkg_tests[@]+"${pkg_tests[@]}"}; do
        dir="${entry%%:*}" name="${entry#*:}"
        case " ${pkg_tests[*]-} " in *" $entry "*) kind=pkg ;; *) kind=xc ;; esac
        hits=$( { printf '%s\n' "${srcs[@]}" | grep "^$dir/"
                  [ -n "$pattern" ] && grep -rlwE "$pattern" "$dir" --include='*.swift'; } | sort -u)
        [ -n "$hits" ] || continue
        echo "$hits" | tr '\n' '\0' | xargs -0 bash -c "$(declare -f test_types); test_types \"\$@\"" _ |
            sed "s|^|$kind $name |"
    done
    return 0
}

mode=related only=() pkg_filter=()
if [ "${1:-}" = "--all" ]; then
    mode=all
    echo "check: every unit test"
elif [ $# -gt 0 ]; then
    mode=named
else
    ids=$(related_tests)
    if [ "$ids" = "ALL" ]; then
        mode=all
        echo "check: project/package/test setup changed, every unit test"
    elif [ -z "$ids" ]; then
        echo "check: NO TESTS (no unit test mentions the changed types; nothing verified)"
        exit 0
    else
        echo "check: $(echo "$ids" | wc -l | tr -d ' ') related test types:"
        echo "$ids" | sed 's/^/  /'
    fi
fi

mkdir -p .build/check
status=0

# Local packages: swift test on the Mac, no simulator.
for entry in ${pkg_tests[@]+"${pkg_tests[@]}"}; do
    pkg="${entry#*:}" filter=""
    case $mode in
        named) filter=$(printf '%s|' "$@"); filter="${filter%|}" ;;
        related)
            filter=$(echo "$ids" | awk -v p="$pkg" '$1 == "pkg" && $2 == p {print $3}' | paste -sd'|' -)
            [ -n "$filter" ] || continue ;;
    esac
    echo "check: swift test $pkg"
    taskpolicy -b swift test --package-path "$pkg" --scratch-path ".build/check/spm-$(basename "$pkg")" \
        ${filter:+--filter "$filter"} || status=$?
done

# Xcode test targets.
for entry in ${xc_tests[@]+"${xc_tests[@]}"}; do
    target="${entry#*:}"
    case $mode in
        all) only+=("-only-testing:$target") ;;
        named) for t in "$@"; do only+=("-only-testing:$target/$t"); done ;;
        related)
            while read -r t; do [ -n "$t" ] && only+=("-only-testing:$target/$t"); done < <(
                echo "$ids" | awk -v n="$target" '$1 == "xc" && $2 == n {print $3}') ;;
    esac
done

result=""
if [ ${#only[@]} -gt 0 ]; then
    prepare
    if [ "$platform" = mac ]; then
        destination='platform=macOS'
    else
        sim="${CHECK_SIM_ID:-$(xcrun simctl list devices available -j |
            jq -r '[.devices[][] | select(.name | test("iPhone"))][0].udid // empty')}"
        if [ -z "$sim" ]; then
            echo "check: no available iPhone simulator (set CHECK_SIM_ID)" >&2
            exit 2
        fi
        was_booted=$(xcrun simctl list devices -j |
            jq -r --arg u "$sim" '.devices[][] | select(.udid == $u) | .state')
        destination="id=$sim"
    fi
    result=".build/check/$(date +%Y%m%d-%H%M%S).xcresult"
    taskpolicy -b xcodebuild test \
        "${container[@]}" -scheme "$scheme" ${test_plan:+-testPlan "$test_plan"} \
        -destination "$destination" \
        -derivedDataPath .build/ClaudeDerivedData \
        -parallel-testing-enabled NO \
        -skipPackagePluginValidation -skipMacroValidation \
        -resultBundlePath "$result" \
        -quiet "${only[@]}"
    xc_status=$?
    [ $xc_status -ne 0 ] && status=$xc_status
    if [ "$platform" = sim ] && [ "$was_booted" != "Booted" ]; then
        xcrun simctl shutdown "$sim" 2>/dev/null
    fi
fi

if [ $status -eq 0 ]; then
    echo "check: GREEN${result:+ ($result)}"
    exit 0
fi

echo "check: RED (exit $status${result:+, $result})" >&2
if [ -n "$result" ]; then
    xcrun xcresulttool get test-results summary --path "$result" 2>/dev/null |
        jq -r '.testFailures[]? | "  \(.targetName)/\(.testIdentifierString): \(.failureText)"' >&2
fi
exit $status
