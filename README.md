# tremorkey

A stand-in for a dead MacBook space bar. It uses the technique from
[ds-kimi/keytremor](https://github.com/ds-kimi/keytremor) (MIT): every key press shakes the chassis, and Apple
Silicon MacBooks expose an accelerometer and gyroscope (the SPU sensors, ~800 Hz) that any process can read.

keytremor tries to work out *which* of 31 keys was pressed. tremorkey only needs a yes/no, which is much easier:

| what happened | motion sensor | keyboard (HIDIdleTime) |
|---|---|---|
| you press a working key | impact | key-down event |
| you press the dead space bar | impact | **nothing** |

An impact that no keyboard or pointer event explains, strong enough to match what you taught it during
`calibrate`, and happening while you are typing, gets a Space key press posted.

## Build and run

```bash
swiftc -O -swift-version 5 tremorkey.swift -o tremorkey   # build (the binary is not in the repo)
./tremorkey probe        # sensors, HID timing, permission status
./tremorkey calibrate    # a few minutes, interactive, needs a real terminal (--keys "space,{" for several dead keys)
./tremorkey run --dry-run --verbose   # prints SPACE where it would post a space; posts nothing
./tremorkey run          # the real thing
```

`run` needs **Accessibility** permission for the terminal app you start it from (System Settings > Privacy &
Security > Accessibility), because posting a key press is gated by macOS. Detection itself needs no permission.
Use a normal Terminal/iTerm window; if you launch from another app, that app is the one to allow.

### `tremor` shell command (zsh)

`tremor.zsh` defines a `tremor` command so you can start it from any folder. Add this to `~/.zshrc` (with the path of
your clone) and open a new terminal:

```bash
source ~/Documents/Jony/tremorkey/tremor.zsh
```

```bash
tremor                      # start it (same as tremor run)
tremor --dry-run --verbose  # flags on their own go to run
tremor calibrate --keys "space,{"
tremor probe
tremor build                # compile the binary after cloning or pulling
```

## Calibration

1. Hands off for 4 s: measures sensor noise and sets the "something hit the laptop" trigger.
2. Type normal text (no space bar) for ~20 s: learns how big your ordinary impacts are (key releases, rustle) and how
   soon after a key-down the chassis impact shows up.
3. Press the dead space bar 20 times: learns what your space press looks like.

Step 2 also records the impacts the keyboard could not explain while you typed (mostly key releases). Those are what
could turn into stray keys. Calibration then:

- learns the *shape* of those stray impacts (how the shake splits across the sensor axes) and rejects look-alikes,
  but only if that loses fewer of your real presses than it saves (it tries both and reports which it kept);
- picks the threshold by weighing missed presses against stray keys, assuming a dead key comes up about 15 times
  per 100 keys and a stray key costs about twice a miss;
- reports what that means for you ("catches about N% of presses, about M stray keys per 100 typed") and prints
  `--threshold` values for the other trade-offs (no strays seen, or 90% of presses caught).

The samples behind this (strength and direction numbers, no typed text) are saved with the calibration. If the press
makes almost no vibration (key jammed), tap the chassis in one consistent spot instead (e.g. just below the space bar)
and calibrate on that.

Only numbers are saved, to `~/.config/tremorkey/calibration.json`. What you type is never stored or sent anywhere.

## Several dead keys (e.g. space and `{`)

```bash
./tremorkey calibrate --keys "space,{"     # one press-20-times round per key
./tremorkey run --dry-run --verbose
```

Names are US-layout characters (`space`, `[`, `{`, `]`, `}`, `;`, `comma`, letters, digits) or `kc:NN` for a raw macOS key
code. `[` and `{` are the same physical key: Shift is carried over from your fingers when it posts, so list it once and
press it with or without Shift. Use a different, consistent spot for each key if they are stuck.

With more than one key it has to tell them apart from the vibration alone, which is the hard problem keytremor studies:
a key near the middle and a key at the far right shake the chassis differently, keys next to each other do not.
Calibration measures this (leave-one-out accuracy) and warns below 85%. At 90% about one press in ten types the wrong key.
Each extra dead key makes this worse, so past two or three, remapping unused keys is the better fix.

## Guard rails

- A space is posted only if a real key was pressed in the last 3 s (`--typing-window S`), so a bump while you read
  does nothing.
- More than 8 spaces in a second pauses it for 3 s.
- Current Shift/Control/Option/Command are carried onto the posted key, so Shift+Space and Cmd+Space still work.
- A dead key named by its shifted character (`{`, `?`, `A`...) is only posted while Shift is held. Without Shift the
  impact can only become one of your other dead keys, so a space tap never comes out as `[`. Name it `[` instead if you
  also want the unshifted character (the vibration alone then decides, which is less reliable).
- It runs in the foreground; Ctrl-C stops it.

## Limits

- Tuning: `--threshold X` sets how strong an impact must be to count as a space (lower = lighter taps work, more stray
  spaces); `--candidate X` sets the weaker level at which it starts looking at an impact (normally follows the threshold).
  `--verbose` prints the score of every ignored impact so you can pick X between your light taps and your key releases.
- It is statistical, not a switch. Expect an occasional missed or stray space. Recalibrate if the surface changes
  (desk vs lap), and tune with `--threshold`.
- The space is posted about 15 ms after the press. Two keys pressed within ~50 ms of the space may arrive out of order.
- It relies on undocumented sensor interfaces that macOS updates can change. Tested here: M2, macOS 27.3, both
  sensors streaming at ~800 Hz, no sudo.
- Trackpad clicks and taps count as "explained", so they never trigger a space.

## Faster, certain alternative

If you also have a key you never use (say Right Command or Caps Lock), remapping it to Space is exact and needs no
sensors, e.g. `hidutil property --set '{"UserKeyMapping":[{"HIDKeyboardModifierMappingSrc":0x7000000E7,"HIDKeyboardModifierMappingDst":0x70000002C}]}'`
(lasts until reboot; Karabiner-Elements makes it permanent).

## Credits and use

Approach and sensor access follow keytremor's `kt-imu` and `kt-hidtime` helpers (Kimi Kuc, MIT), which in turn follow
olvvier/apple-silicon-accelerometer and taigrr/apple-silicon-accelerometer (MIT); their notices are in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). keytremor's acceptable-use note
applies here too: use it on your own typing on your own hardware.

## License

MIT, see [LICENSE](LICENSE). Parts adapted from other MIT projects keep their notices in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
