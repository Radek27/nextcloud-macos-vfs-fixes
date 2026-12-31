#!/bin/zsh
# Run the tests of NextcloudFileProviderKit without leaving files behind.
#
#   local/test.sh                 the full suite, XCTest and Swift Testing side by side
#   local/test.sh <filter> …      only the tests matching the filters (as in `swift test --filter`)
#
# A full run leaves about 1300 files in the temporary folder. macOS ignores TMPDIR for that folder, but gives a process
# its own subfolder when DIRHELPER_USER_DIR_SUFFIX is set. The tests use that one; it is emptied at the end, also after
# Ctrl-C. The folder itself stays: macOS puts a protected, empty "TemporaryItems" in it. One run at a time.

setopt extended_glob
cd "${0:A:h}/../shell_integration/MacOSX/NextcloudFileProviderKit" || exit 1

suffix=nc-kit-tests
temp=$(getconf DARWIN_USER_TEMP_DIR)
cache=$(getconf DARWIN_USER_CACHE_DIR)
[[ $temp == /var/folders/* && $cache == /var/folders/* ]] || { print -u2 "Unexpected temporary folder: $temp $cache"; exit 1 }
work=${temp%/}/$suffix
mkdir -p $work

# The lock is released by the system when this script ends, however it ends.
zmodload zsh/system
: >> $work/lock
zsystem flock -t 0 $work/lock 2>/dev/null || { print -u2 "The tests are already running."; exit 1 }

empty() {
    rm -rf -- $work/^(TemporaryItems|lock)(DN) ${cache%/}/$suffix
}

pids=()
cleanup() {
    trap - EXIT INT TERM HUP
    if (( $#pids )); then
        # `swift test` starts the test process itself, so stop that one first.
        for pid in $pids; do pkill -P $pid; done
        kill $pids 2>/dev/null
        wait
    fi
    empty
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

# What a run that was killed left behind.
empty

filters=()
for filter in "$@"; do filters+=(--filter "$filter"); done

TMPDIR=$work/ swift build --build-tests -q || exit 1

logs=$work
export TMPDIR=$work/ # for SwiftPM's own files
export DIRHELPER_USER_DIR_SUFFIX=$suffix
# In the command line of each half, the other test library is switched off.
swift test --skip-build --no-parallel --disable-swift-testing $filters > $logs/xctest.log 2>&1 &
pids+=($!)
swift test --skip-build --no-parallel --disable-xctest $filters > $logs/swift-testing.log 2>&1 &
pids+=($!)

result=0
for pid in $pids; do wait $pid || result=1; done
pids=()

grep -hE 'error:|✘|Fatal error' $logs/xctest.log $logs/swift-testing.log
grep -E 'Executed [0-9]+ test' $logs/xctest.log | tail -1
grep -E 'Test run with' $logs/swift-testing.log | tail -1
(( result )) && { print "FAILED"; tail -5 $logs/xctest.log $logs/swift-testing.log }
exit $result
