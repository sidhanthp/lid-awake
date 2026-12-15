# Lid Awake

Lid Awake is a macOS menu bar switch that keeps a Mac awake while its lid is closed and it is connected to AC power. By default it restores normal sleep as soon as you unplug. You can also keep it awake briefly on battery.

## Lid Buddy

The little laptop in the menu bar closes its eyes for normal sleep, opens them while keeping the Mac awake, and squints during a thermal pause. A battery timer shows the minutes remaining beside it. A warning triangle replaces the face when the monitor needs attention. The single blink on wake respects Reduce Motion.

## Build

Requirements: macOS 13 or later, Apple silicon, and a working Xcode or Command Line Tools Swift toolchain.

```sh
./Scripts/build.sh && open "build/Lid Awake.app"
```

Choose **Keep Awake While Plugged In** in the menu bar. The first enable asks for administrator authentication to install the system power monitor. The helper continues running if the menu bar app quits.

The local build is ad-hoc signed and is not notarized. macOS may require you to approve opening it. This repository does not include a prebuilt binary.

## Battery timer

With **Keep Awake While Plugged In** checked, choose **Battery Timer** and select 15 minutes, 30 minutes, 60 minutes, or 2 hours. The first selection on an older installation prompts for administrator authentication to upgrade the monitor.

- The timer starts when the monitor sees battery power, including when you select a duration while already unplugged. It counts down with the lid open or closed. The menu bar shows minutes left and the menu shows the end time.
- Timers run once by default. Expiry or plugging back in returns the checkmark to **Sleep Normally**. **Restart Last Timer** starts a fresh session of the previous length. The plugged-in switch stays on.
- Enable **Remember for Every Unplug** to reuse the duration automatically. Changing this option does not extend the current timer. **Sleep Normally** cancels the timer and clears automatic repeats.
- The helper records each request separately from its deadline so losing a session file cannot restart it. If the monitor cannot record expiration, it still tries to release its sleep override. Other apps may independently prevent idle sleep.
- At the deadline, at 20% battery or below, or if charge is unreadable, the monitor restores normal sleep. If the lid is closed it also asks macOS to sleep. A timer continues if you quit the menu bar app.
- Choose **Sleep Normally** before putting the laptop in a bag.

## Thermal protection and updates

If you already have a helper, choose **Update Background Monitor…** and authenticate once. The previous monitor keeps its old behavior until upgraded.

When macOS reports serious or critical thermal pressure, the monitor ends the current battery timer and allows sleep on either power source. It requests immediate sleep only with the lid closed. Lid Buddy keeps squinting until the Mac returns to nominal thermal pressure with the lid open. AC operation then resumes. Restart a one-time timer manually. Recurring timers resume on a subsequent unplug.

This feature uses system thermal pressure, not a specific temperature sensor. It cannot guarantee protection inside a bag. Turn off Lid Awake before packing the Mac.

## Behavior

- While enabled on AC, the monitor disables macOS system sleep, including idle sleep. The display can still turn off.
- Without a timer, unplugging with the lid closed restores normal lid sleep and requests immediate sleep.
- Reconnecting AC while the switch remains enabled restores the awake setting.
- Turning the switch off restores the system sleep setting captured when the switch was enabled. **Remove Background Monitor…** removes the helper and restores that saved setting.
- IOKit and Foundation deliver power and thermal changes. A directory watcher picks up preference changes. A one-minute fallback checks for missed changes, and a separate deadline shortens the wait when a timer is about to expire. Keep the Mac on a hard, ventilated surface while it runs with the lid closed; it may get warm and use more power.

The helper is installed per macOS system and the menu bar app opens at login only if the user configures that separately. This source build stores its state under the `Lid Awake (Public Build)` support directories so it does not overwrite state from a separately installed build. Only one Lid Awake monitor should be enabled at a time because all builds control the same macOS sleep setting. The code targets Apple silicon and macOS 13 or later.

## Test

Run the power monitor harness on macOS with Python 3:

```sh
python3 -m unittest discover -s Tests -v
```

The harness compiles the actual monitor logic with stubbed power and lid inputs. It does not change the Mac's power settings or request sleep.

## Remove

Choose **Remove Background Monitor…** in the menu bar app and confirm the administrator prompt. This restores the captured sleep setting and removes the privileged helper.
