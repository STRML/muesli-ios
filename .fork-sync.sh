# Config for ~/.claude/scripts/fork-sync.sh (the fork-sync skill). Sourced by bash.
# Fork main = Muesli-HQ/muesli-ios main + one layer per open STRML PR + the fork-local commits.
UPSTREAM_REPO="Muesli-HQ/muesli-ios"
AUTHOR="STRML"
EXTRA_PRS=()
# Upstream PRs never get force-pushed: a conflicting PR gets upstream/main merged in.
PR_UPDATE="merge"
# This checkout names upstream "origin" and the STRML fork "fork".
UPSTREAM_REMOTE="origin"
FORK_REMOTE="fork"

# CI's checks: the SwiftPM package tests, then the app, extensions and test bundle for a simulator.
# --test also runs the app's unit tests on that simulator.
fork_check() {
	local udid dd="$HOME/Library/Caches/muesli-ios-dd/fork-sync"
	swift test
	xcodegen generate
	udid="$(scripts/ci-select-simulator.sh)"
	xcodebuild build-for-testing -project MuesliiOS.xcodeproj -scheme Muesli \
		-destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$dd" \
		COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGNING_ALLOWED=NO -quiet
	if has_arg --test; then
		xcodebuild test-without-building -project MuesliiOS.xcodeproj -scheme Muesli \
			-destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$dd" \
			-only-testing:MuesliTests -quiet
	fi
}
