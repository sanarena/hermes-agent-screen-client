# Native activity for Hermes managed workers

This optional plugin is for a Smart Picker installation that already passes structured JSON lines to its native runner's `on_event` callback. Standard Hermes tool calls already appear in ScreenRobin. A text-only provider cannot supply this extra detail.

## Enable

1. Check that everyone with access to the profile's Hermes session events may see assistant updates, task notes, commands, paths, edits and output. Masking catches some sensitive values and can miss others. Hermes controls access to the live feed. Review the separate history option below before enabling storage.
2. Copy this directory to `$HERMES_HOME/plugins/native-activity` in the relevant profile. Add `native-activity` to its existing `plugins.enabled` list. Keep the existing provider and other plugin entries intact.
3. Use a newly started managed worker. In ScreenRobin open **Activity**, select the task and click the command count to see the tool inputs and results together. Hover over a tool name to see the original `native.` event name. A command may already be finished when its runner first reports it.

Remove the entry from that profile's enabled list to disable forwarding for new workers. Already running workers keep their loaded code until they exit. The plugin cannot reconstruct calls that expired before they were recorded.

## Optional history

By default the observer forwards live updates only. To retain future native activity, install the included `dashboard` directory with the plugin on the dashboard profile and enable the plugin there. Create an empty `retain-history` file next to the worker plugin’s `__init__.py`. Profiles sharing a plugin directory share this setting. New managed workers then store filtered tool inputs, results and visible assistant updates under their own `$HERMES_HOME/screenrobin-history` directory. The observer writes SQLite records on its background thread. A completed call replaces its pending entry.

The authenticated dashboard route serves up to 32 records per page, newest first. It validates the profile and session through Hermes and accepts an earlier page cursor. Cross-profile reads require a dashboard session. ScreenRobin reads this endpoint alongside the normal transcript and live replay. There is no separate network service. An older Hermes installation without the required session API can still show the ordinary transcript and live events.

The archive contains potentially sensitive text. Files use local OS permissions and are not separately encrypted. Monitor disk usage and include the directory in your data retention policy. Files remain on disk until removed. Deleting a session in Hermes does not delete its separate archive file. To stop recording, remove the marker and allow current workers to finish. To purge the archive, remove the profile’s `screenrobin-history` directory after closing active readers and writers.

## Behavior and limits

The pre-request hook checks the current session, managed-worker callbacks and loaded runner interface. It wraps the runner's event callback in memory. It leaves the original files, requests, subprocess settings and return values alone. The provider callback runs first. The reader offers a line to a bounded queue without waiting for space. A background thread parses supported tool records and uses the worker's existing display callbacks. The optional archive uses only the filtered display fields.

The adapter checks for credential assignments and recognizable credential formats. Ordinary references to tokens, password features, search flags and URL parameters can appear in the feed. A matching line of output is masked while adjacent diagnostics usually remain readable. The adapter can withhold an entire result when a command supplies a credential that could be echoed, reads a protected file, or contains a multiline secret. Masking is best effort. A client cannot recover content that was already filtered before transmission.

The adapter attaches recent, visible, top-level assistant text to the next real tool event in a reserved display field. It repeats a snapshot every eight calls so viewers who join late can recover updates. Each snapshot holds at most six messages and 4,096 characters. The viewer separates this text from the arguments. There are no synthetic calls or changes to the agent’s reply. Text with no following call relies on the regular Hermes reply stream or saved history, including the optional archive. Earlier clients can display the extra field under tool arguments.

Recognized Kanban calls may include a comment, summary, result, note or reason. Arbitrary request bodies are excluded. The adapter skips reasoning, hidden messages, nested sessions and unrecognized records. It handles structured tool use and result blocks, command and file change items, and some tool state updates. It can miss events on overload, at worker exit, or when the provider changes its format. It skips lines over 131,072 characters and limits displayed inputs and outputs to about 8,192 characters each. Hermes can shorten them further. Treat this as a live aid, not a complete audit trail.

Run `python3 -B test_observer.py` from this directory with Python 3.11 or later for offline tests using synthetic events.
