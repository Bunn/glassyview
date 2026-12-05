# Fast Connection to a locked Mac

## Symptom

On a locked Mac, Fast Connection authenticated and then showed "Check Your Mac": first "Screen sharing is stopped", then "Waiting for the Mac display". Screens, which uses macOS Screen Sharing, showed the lock screen and its password field on the same Mac.

## Findings

Reproduced on a headless Mac mini (M1, macOS 27.2.1, `displaysleep 0`) that was locked during the investigation:

1. **The display is asleep, not hidden.** `CGSSessionScreenIsLocked` was true and the only display was online but `CGDisplayIsAsleep`. With the display asleep, `CGGetActiveDisplayList` returns 0 and `SCShareableContent` returns windows but **no displays**, so the host could never start capture.
2. **The lock screen turns the display off 30 seconds after the last activity**, even with `displaysleep 0` (`pmset -g log`: on at 14:42:19, off at 14:42:49; on at 14:43:33, off at 14:44:03).
3. **ScreenCaptureKit captures the lock screen once the display is on.** After `IOPMAssertionDeclareUserActivity(kIOPMUserActiveRemote)`, the display woke in under 0.5 s. A user-session process with Screen Recording access then listed the display and received 30 of 30 `complete` frames showing the clock, user and password field. No privileged helper or LoginWindow agent is needed for a locked (logged-in) session.
4. **`kIOPMAssertPreventUserIdleDisplaySleep` keeps the lock screen on**, held for 50 s past the 30-second timeout. **Explicit display sleep overrides it** (`pmset displaysleepnow`). Declaring remote activity again wakes the display immediately.
5. **The host declared remote activity only when the first viewer arrived.** Every later retry found no display and waited forever, without asking for the display again. The retry also published `captureFailed`, so viewers saw a capture error instead of the waiting message.
6. **The Mac where this was reported runs Glassy Desk for Mac 0.2.12 (16)**, which predates the remote-activity wake added for 0.2.14. Its log shows 12 retries with no power assertion in `pmset -g log`. It cannot update itself: 0.2.14 and later are signed with the recovered Sparkle key (`4Rre8…`), and 0.2.12 embeds the previous key (`ipAM…`), as [the release migration notes](../macos-release-migration.md) describe for 0.2.13 and earlier. Install the current release manually on such Macs.

Screens connects through macOS Screen Sharing (`screensharingd`), a system daemon. Its agent reports input activity to power management, which wakes the display. Glassy Desk's Standard VNC mode uses the same service.

## Change

- When a capture attempt finds no display, the host declares remote user activity again before the retry, and reports `displayUnavailable` while it waits.
- Blank or suspended frames during a session also declare remote activity again.
- A pipeline that stops while its display is unavailable keeps reporting the wait instead of `captureFailed`.
- Waking stays limited to authenticated viewers (`HostRemoteSessionPowerService.wakeDisplay()` is a no-op otherwise). The Mac still requires its password: the viewer sees the lock screen and types into it like a local user.

## Validation

- `swift test --package-path GlassyHost`: 182 tests passed, including new coverage for repeated wakes with the tracked activity ID and for the retry status.
- On the locked Mac, with the display asleep, a probe replayed the new sequence: attempt 1 found 0 displays, it declared remote activity, and attempt 2 found the display 0.31 s later, at the host's first 250 ms backoff.
- Not done here: installing a rebuilt host on this Mac. Replacing the signed app would reset its Screen Recording and Accessibility approvals, and stopping the running host would drop the remote access the investigation was using. Typing into the lock screen was not exercised, because the probe has no Accessibility access. The host posts input at `kCGHIDEventTap`, and nothing gates input on the lock state.

## Physical acceptance checks

With a current signed host and permissions in place:

1. Lock the Mac and wait more than 30 seconds for the display to turn off. Connect with Fast Connection and check that the lock screen appears within about a second.
2. Type the password from the device and check that the Mac unlocks and streaming continues.
3. During a session, press Control-Shift-Power (or run `pmset displaysleepnow`). Check that the stream resumes without a local wake.
4. Disconnect and confirm that `pmset -g assertions` lists no Glassy Desk assertions.

## References

- `IOKit/pwr_mgt/IOPMLib.h`, `IOPMAssertionDeclareUserActivity`: "causes the display to power on and postpone display sleep". Call it again with the returned ID "to report continuous user activity".
- [Apple: IOPMAssertionDeclareUserActivity](https://developer.apple.com/documentation/iokit/1557127-iopmassertiondeclareuseractivity)
- [Apple: SCFrameStatus](https://developer.apple.com/documentation/screencapturekit/scframestatus)
- [Sleep, screen saver, and Fast Connection recovery](sleep-wake-recovery-2026-09-12.md)
