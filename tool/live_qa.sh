#!/bin/bash
set -eu
qa_dir=$(mktemp -d)
export HERMES_QA_PIPE="$qa_dir/input"
trap 'rm -f "$HERMES_QA_PIPE"; rmdir "$qa_dir"' EXIT
mkfifo -m 600 "$HERMES_QA_PIPE"
read -r -s -p 'QA server password: ' pass
echo
printf '%s' "$pass" > "$HERMES_QA_PIPE" &
unset pass
flutter test --no-pub -r expanded "${1:-test/live_viewer.dart}"
