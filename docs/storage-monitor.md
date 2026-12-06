# Storage monitor

The storage monitor shows how much space is available on your Mac's disk in the menu bar, and can notify you when it runs low. It's off until you turn it on in **Settings → Storage Monitor**. It only reads how full the disk is: it never lists folders, never scans, and never removes anything.

## What it reads

The monitor reads the disk that holds your home folder: its UUID, its name as Finder shows it, its size, the space free right now, and the space available, which also counts what macOS can free up by itself when it needs room (purgeable space). The menu bar shows the space available, the same figure Finder shows, in decimal units. A reading that macOS answers without the disk's identity or size counts as failed: the menu bar then shows a dash and the menu says why, and a failed reading never counts as a full disk.

It reads once when Raker opens, then every 5 minutes, and whenever you open its menu. Opening the menu also reads the other connected disks that are local and shown in Finder, such as external drives and opened disk images, and lists each with its space available; network volumes are left out, because reading them can wait on the network. Only each disk's capacity is read. Asking macOS how much it can purge takes it a few milliseconds of work each time, so the monitor doesn't ask more often than a low-space warning needs. macOS may delay a reading by up to a minute to group it with other work, and while Raker runs without a window, App Nap can delay it further.

## The menu

The menu shows the disk that holds your home folder: a small ring of used and available space, the space available, a chart of the space available over the kept readings (up to 7 days), and how it changed since the oldest of them. Below that come the other connected disks, the alert threshold (the same setting as in Settings), live cards for CPU, memory pressure, network and battery, and the actions: Open Raker, Scan Now (opens Raker's window and scans the place chosen there, Downloads at first), Review Downloads, these settings, and Quit.

The live cards are read every two seconds only while the panel is on screen, the way the Monitor is read while its view is on screen, and stop when it closes. Nothing from them is saved.

## Opening at login

**Open Raker in the menu bar when you log in** (Settings → Storage Monitor, available while the monitor is on) registers Raker with `SMAppService.mainApp`. Raker then appears under Open at Login in System Settings → General → Login Items, where you can also remove it; the switch reads its state from macOS each time Settings opens. Turning the monitor off turns this off too, since Raker opened at login would otherwise show nothing.

macOS marks the open-application event of a login item (`keyAELaunchedAsLogInItem`). Opened that way, a SwiftUI app opens no window by itself, and Raker, with the monitor on, switches to the accessory activation policy: it's in the menu bar only, with no Dock icon, until you open its window.

**Spike S5, answered for this self-signed build (checked on the owner's Mac, macOS 27.2.1, 2026-12-06):** `SMAppService.mainApp` works with an app signed by the local "Raker Development" identity, which has no team ID. Registering succeeds and Background Task Management lists the app as enabled and allowed; a rebuild with a new code hash, signed with the same identity and copied over the old one as `make install` does, stays enabled as the same single record; unregistering returns it to not registered. So no LaunchAgent is needed. A test app with Raker's scenes, opened with a login item's open-application event, showed no window and could read the mark once launching had finished. A real logout and login wasn't part of this check: after one, Raker should be in the menu bar only. If it opens with a window instead, the fallback S5 names is a LaunchAgent in `~/Library/LaunchAgents` that opens Raker with a `--background` argument, which Raker would then have to honor.

## Without a window

With the monitor on, closing Raker's last window keeps Raker running in the menu bar, without a Dock icon. Raker then lets go of the last scan and of What Grew's comparison, which only a window shows; a scan or cleanup that's under way finishes first and keeps its scan. The Tray stays as it is. The menu opens Raker's window (bringing it forward when it's already open), opens Downloads & Installers without scanning, opens these settings, and quits Raker.

Turning the monitor off, or dragging its item out of the menu bar while holding Command, brings back the Dock icon, or quits Raker when no window is open, so Raker never keeps running with nothing on screen.

## Notifications

Turn on **Notify me when space runs low** and choose a threshold: 5, 10, 20 or 50 GB available, counting purgeable space. Turning notifications on is the only thing that asks macOS for permission, and macOS shows its question only the first time. If notifications for Raker are off in System Settings, the setting says so.

You're notified once when the space available drops below the threshold. Another notification can follow only after the space has risen well above the threshold (a tenth of it, at least 1 GB more) and dropped again, and never within a day of the last one, so space that hovers around the threshold notifies once. Raker remembers the last notification across relaunches. A notification that couldn't be shown doesn't count and is tried again at the next reading. Clicking it opens Raker's window. Notifications need Raker.app; Raker started with `swift run` says so instead of asking.

## What's kept, and where

- **Settings** (on or off, notifications, the threshold) and what Raker remembers of the last notification are preferences, in Raker's UserDefaults.
- **Readings for the trend** go in the `storageSample` table of Raker's database, `~/Library/Application Support/<bundle id>/raker.sqlite`: the first reading of each hour, kept for 7 days, so at most 169 per disk. It's a STRICT table without rowids, keyed by the disk's UUID and the time, with the sizes in bytes and the time in milliseconds since 1970 in UTC, each in its own column, and CHECK constraints that refuse impossible readings, such as more free space than the disk holds. Readings dated after a newer one, which a clock that was set back leaves behind, are removed.

The menu shows how the space available changed since the oldest kept reading of the same disk, once that's at least an hour old. A new installation has no week of history yet, so the menu names the time it compares with. Notifications never wait for the database: if a reading can't be kept, Raker says so in Settings and goes on reading and notifying. Nothing is sent anywhere.

## Not built yet

The Trash's size and an Empty Trash button in the menu (wave 3), and low-space notifications for disks other than the one with the home folder.

Checked by hand, because tests can't: how the menu bar item and its menu look, closing and reopening the window, the live cards stopping when the panel closes, VoiceOver, macOS's permission question, a notification and its click, and logging out and back in with Opening at login on.
