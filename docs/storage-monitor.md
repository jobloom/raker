# Menu-bar storage monitor

Enable **Settings → Storage Monitor → Show storage in the menu bar**. The monitor is off by
default. It reads capacity metadata for the volume containing your home folder once a minute
while Raker runs; it does not walk directories or run cleanup. **Refresh** reads immediately.

The menu shows available space for important usage, including purgeable data, with immediately
free bytes and the purgeable estimate labeled separately. These are macOS capacity observations,
not a prediction of how many bytes cleanup would recover. If the important-usage estimate is
lower than the reported immediately free bytes, the known free bytes are used. Failures leave the previous reading
with its observation time and a visible error; they never appear as zero available bytes.

Up to seven days of hourly observations are kept in the local SQLite database, alongside the
monitor settings and notification suppression state. Each hour retains its latest reading. The
trend compares the oldest retained reading with the current one and labels the actual start date;
it does not imply a full seven days of history on a new installation. A changed volume identity
starts a new history. Nothing is uploaded.

Closing the last window keeps the enabled monitor running in the same process with no Dock icon.
It drops the idle exploration tree while keeping the Tray; active scans and cleanup are allowed
to finish. **Open Raker** restores a main window. **Review Downloads** opens that section without
starting a scan or cleanup. **Quit Raker** stops monitoring. Disabling the monitor restores the
usual close-last-window behavior. This does not register a login item or start Raker at login.

## Optional low-space alerts

Turn on **Notify when available space is low** to request notification permission. No permission
prompt occurs at launch or during ordinary polling. Choose a threshold of 5, 10, 20, or 50 GiB.
The threshold uses available capacity **including purgeable space**, matching the main menu value.

A successful notification suppresses further alerts for the same low-space episode, including
across relaunches. It rearms only after available capacity reaches the threshold plus 1 GiB;
a 24-hour cooldown also limits notifications after a short recovery. Failed notification requests
are reported and do not consume the episode. Delivery remains subject to macOS notification
settings and Focus. Notifications require the bundled `Raker.app`; launching the bare SwiftPM
executable reports that limitation instead of requesting permission.

A database error preserves existing data, pauses monitoring, and reports the failure. Restart
after resolving the database problem. The payload is versioned and bounded; an unreadable or
future payload is preserved rather than silently overwritten.

## Validation and remaining roadmap work

Tests cover consent, purgeable accounting, hysteresis/cooldown, suppression after reopening,
hourly retention, volume changes, missing readings, notification failures, persistence, and
releasing idle scan details without changing the Tray or source bytes. A native capacity-reader
test exercises real local volume metadata.

Manual review of the menu, closing/reopening windows, VoiceOver, notification permission, and
notification delivery on a signed app remains a release gate. Launch-at-login behavior (spike
S5), Trash measurement across volumes, and a chart of the complete storage trend remain separate
roadmap work. This feature does not change the existing performance-monitor PR.
