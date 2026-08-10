# FanBar

**Make your Mac quieter, or make it cooler. Pick one, and it drives the fans from numbers measured on your own machine.**

Apple Silicon · macOS 14+ · Apache-2.0 · [中文](README.md)

![Profiles](docs/img/en/default.png)

macOS never asks you which one you want. It runs a single fixed strategy and splits the difference between quiet and cool, and it is the same compromise whether you write code or cut video, whether you are plugged in or on battery.

FanBar asks once, then does what you said. The screenshot above is the first screen you get: six profiles, quietest to coolest, each with one line saying what it buys you and what it costs. Pick one, click Apply, done. Most people stop there and never need to learn what a fan curve is.

One sentence separates it from the other fan tools: **it measures what macOS runs this machine's fans at when nothing is interfering, and judges your curve against that measurement.** Not against constants copied off somebody else's laptop.

---

## Three things before anything else

A tool that installs a root daemon and fails Gatekeeper does not get to bury these at the bottom of the page.

**1. There is no Apple developer signature.** No paid Developer Program membership ($99/year), so the very first launch will be blocked, and you have to let it through by hand once. The old "right-click, then Open" trick **no longer works on current macOS**: measured on macOS 27, the dialog offers only "Done" and "Move to Trash", with no way through it at all. The only route is System Settings > Privacy & Security > **Open Anyway**. This is where most people give up, so it goes first, not halfway through the install.

**2. Apple Silicon only.** The binary is arm64-only. Intel Macs use different SMC key types (`fpe2` rather than `flt `) and a different service name; this is not a recompile away.

**3. Fully verified on exactly one machine: MacBook Pro 18,3 (M1 Pro), macOS 27.** On any other Mac the fan indices, the sensor-family judgements and the rpm ranges are all **unverified**. Calibration exists for exactly this reason -- it heats the machine and measures, instead of consulting a model table -- but "there is a way to measure it yourself" is not the same as "it has been tested". Multi-fan machines (iMac, Mac Studio, Mac Pro) especially have never been touched.

---

## What it looks like

### Curve

![Curve](docs/img/en/curvepane.png)

The blue line is your curve; drag the points to change temperature and rpm. The pale reference line behind it is **this machine's measured stock rpm**. The label reading "Measured stock 1311 rpm" is a number actually observed at the temperature where the curve starts, not an estimate, and going below it means running hotter than with nothing installed. (The table further down reads 1238 rpm for that band today; the baseline is a running measurement, and it moves as samples accumulate.) The pale band underneath is the floor, and any part of the curve that drops into it gets lifted back out. The orange dotted line is the force-max threshold.

The grey band on the left is "handed back to macOS", not "minimum rpm". macOS can stop these two fans completely, and once we have taken over we cannot. That is why the curve has to start at 0%. Plugged in and on battery can each have their own.

### Checkup

![Checkup](docs/img/en/checkup.png)

While the menu bar app is running, it appends a line to `history.csv` every 10 seconds. Checkup reads that file and puts your curve on **the temperature distribution the curve itself produced**: where your time actually goes, how long the curve was even in effect, whether any part of it ever commanded less air than stock, and a new curve derived from your own percentiles that drops into the curve editor with one click.

No other fan tool does this. Not because it is hard, but because none of them record how the machine is used.

### Fans

![Fans](docs/img/en/fans.png)

Each fan can follow the curve, hold a fixed rpm, or be left to macOS, each bound to its own sensor family. A fixed rpm is bound by the same floor: a fixed number is a preference about airflow, not permission to undercut the measured stock speed.

### Sensors

![Sensors](docs/img/en/sensors.png)

46 families and 185 temperature keys on this machine, grouped and refreshed live. The number after a family name is that family's **median**, not its hottest member -- one hot core is not the die temperature. Calibrated families carry the response measured under CPU and GPU load (TC1 here is CPU +7.0°, GPU +8.9°). Families it cannot vouch for show the bare FourCC and nothing else: **a guessed label is worse than no label.**

### Calibration

![Calibration](docs/img/en/calibrate.png)

About four minutes of heating, measuring which sensors actually move with load, then proposing the result into the config draft.

### Widgets

<img src="docs/img/en/w-large-light.png" width="31%"> <img src="docs/img/en/w-medium-light.png" width="31%"> <img src="docs/img/en/w-detail-large-light.png" width="31%">

Temperature, rpm and control state on the desktop and in Notification Centre, plus per-core usage, memory, processes and network. Light and dark.

### Rules

Switches profiles by **which process is running**, not by temperature. A temperature trigger is late by definition: the heat is already in the heatsink before anything spins up. The rule engine looks every 5 seconds, and the condition has to hold for several consecutive checks in both directions before it acts. And whenever the current config is not one of the named profiles -- meaning you edited it by hand -- it stands down rather than overwrite something it did not write.

---

## Why it claims to beat installing nothing

### 1. Stock rpm is measured, on your machine

Every time the daemon hands a fan back to macOS, it takes a note: what this fan is doing right now, at what temperature, filed into `/etc/fanctl.stock.json` in 5°C buckets. No benchmark, nothing for you to do. Below the foot of your curve it hands the fans back anyway, so all of that time is free observation.

Sampling only starts 20 seconds after the handback. Anything read inside that coasting window is **our own previous command**, and recording it would be worse than having no baseline at all: it is a wrong number, and it would be believed. Each bucket needs at least 12 samples before it is trusted. On lookup, if the current bucket has no data, it falls back only to buckets at **lower** temperatures, never higher -- fan speed does not fall as temperature rises, so a colder measurement is a legitimate lower bound and a hotter one is not. With no data at all it returns "unknown", and the reference line in the UI **draws nothing** rather than draw a plausible-looking number.

What this machine actually measured (fan0, range 1200-5779 rpm):

| Temperature band | Measured stock rpm | Samples |
|---|---|---|
| 50-54°C | 0 rpm | 37 |
| 55-59°C | 1429 rpm | 971 |
| 60-64°C | 1222 rpm | 1459 |
| 65-69°C | 1313 rpm | 1498 |
| 70-74°C | 1238 rpm | 694 |
| 75-79°C | 1780 rpm | 86 |
| 80-84°C | 2320 rpm | 19 |
| 85-89°C | 2317 rpm | 13 |
| 90-94°C | 2317 rpm | 48 |
| 95-99°C | 2320 rpm | 12 |

Three things in that table are worth pulling out.

First, these numbers used to be hardcoded: 2310 rpm, measured by hand on one laptop, compiled into the daemon, into the app and into the widgets. The automatic measurement says 2317 rpm, a difference of **0.3%** -- and it independently confirms that the value is **flat from 80°C all the way to 99°C** (fan1 likewise: 2506 / 2499 / 2501 / 2505). Apple protects this chip by throttling, not by moving more air. That does not mean the constant was wrong. It means that on **any other** Mac it would not be roughly right, it would be **confidently wrong**.

Second, the 0 rpm in the first row is **data**, and it is the most important row here. It was once treated as an invalid reading and thrown away, which discarded every observation idle time produces, so the table stayed permanently empty. Only a **failed read** is not a sample. A stopped fan is macOS answering the question.

Third, the daemon rarely sees the hot end itself: above the foot of the curve it is holding the fans, not watching them. Those buckets come mostly from `calibrate`, which hands the fans back to macOS for the whole run (otherwise the machine never gets hot) and therefore measures stock rpm at high temperature as a side effect. Both writers use the same table and merge per bucket.

The model has a boundary, and saying so beats pretending otherwise: macOS picks fan speed from **sustained power**, not from temperature alone. At the same 67°C a machine on the way down may be at 0 rpm while a machine under load is at 2300. A table bucketed by temperature cannot describe that. It does not need to: the number is only ever used as a floor, so measuring low costs nothing, and measuring high cannot happen, because every entry was really observed on this fan on this machine.

### 2. The floor is held by measurement

The worst outcome of installing fan control is not "not cool enough". It is **hotter than with nothing installed**: you took the fans into manual mode, commanded a speed lower than the one macOS would have used, and the system no longer has any way to intervene.

So once it takes over, the daemon computes `max(your configured minimum, measured stock)` on every tick. The 30% default in the config was derived on one machine. The measured value belongs to this one. **The measurement wins.**

The order is deliberate too: precool lifts the curve's output, the floor lifts it again, force-max overrides both. Because a measurement can only ever **raise** the floor and never lower it, incomplete data is never dangerous. The worst case is falling back to the 30% in the config, which is exactly where you would be with no measurements at all.

### 3. It tells you whether your curve is any good

**101.7 hours and 33,444 samples** on this machine so far, judged like this:

- median **70°C**, P90 **82°C**, P99 **97°C**, peak **108°C**
- the fans were under the curve's control **96%** of the time, so the curve was really in effect; mean duty while armed **76%**
- **98%** of the time it commanded more air than measured stock
- a further **3%** of samples land at temperatures the stock table does not cover -- reported **separately**, not quietly removed from the denominator, which would inflate every percentage above it
- the curve derived from this distribution is `67°->0%  75°->40%  82°->75%  97°->100%`, with the foot at P35 (hand back when idle) and the top at P99 (max out before the peak), one click to fill into the editor

The judgement is made **row by row**, each row compared against the stock reading for its own temperature. It did not start that way. Comparing 30,000 rows of history against the stock value for *right now* meant that the same log, opened while idle, said "99.8% above stock, nothing wrong", and opened thirty seconds later during a compile at 95°C said "50.3% below stock, raise your floor to 86%". A distribution can only be judged against a distribution.

With less than 2 hours of log it draws no conclusions at all. A confident verdict from twenty minutes of data is worse than no verdict.

### 4. Sensors come from calibration, not a name table

SMC four-character keys are undocumented and differ from model to model. The Linux `macsmc` driver puts it bluntly: the keys are "almost random". Any approach built on a hardcoded name table is therefore wrong the moment it meets a Mac nobody has seen.

`fanctl calibrate` does it by measurement instead. It stands the daemon down (using `standby`, which expires on its own, so a crashed calibration process cannot leave the machine uncooled), takes a baseline at rest, burns a stretch of all-core CPU load, cools for 25 seconds, then runs a stretch of Metal GPU load, scanning every key periodically throughout. The verdict is made per **family**, taking whichever of the CPU and GPU phases produced the larger response: a CPU-only run never moves the GPU families and vice versa, and that blind spot is the whole reason for the second phase. The verdict uses the family's **median**, not its strongest key: one key drifting out of range mid-run can manufacture a delta above 100°C and push the threshold past every real reading.

The result goes to `/etc/fanctl.calib.json`, and the settings UI uses it to annotate the sensor list. It also tells you explicitly which families your current config uses that this run did **not** select: a CPU-only calibration cannot pick GPU families, and pasting its result in wholesale would drop your GPU coverage.

### 5. Every failure path hands the fans back to the system

This is the first invariant in the program, ahead of any feature. A fan stuck at some speed is the worst thing it can do to you.

- **Normal stop** (reboot, `launchctl bootout`, uninstall, SIGTERM / SIGINT / SIGHUP): hand the fans back, then exit.
- **Not a single sensor readable**: hand back, keep polling, say so in the log periodically.
- **Three consecutive SMC write failures**: hand back, exit, let launchd try again later.
- **Wake from sleep, or a clock jump**: hand back, and clear the control state -- otherwise it blows away heat from before the sleep on a machine that has since gone cold.
- **A fan that will not reach the commanded speed** (jammed or dead): warn only, do not hand back. Handing back cannot rescue a jammed fan, but it would drag the healthy one back to stock and then take it over again on the next tick, which is a permanent oscillation.
- **`kill -9`**: the one window where the fans really do stick. They hold the last commanded speed until launchd restarts the process (`KeepAlive`, throttled to at most 30 seconds), and the first thing the new process does, before any decision, is hand every fan back. The worst case is tens of seconds of high rpm, not forever.
- **The handback decision asks the hardware, it does not trust our own cache.** Otherwise a fan left in manual mode by a SIGKILLed predecessor would never be rescued, and the log would keep claiming it had been handed back.

---

## Install

Download the DMG from Releases (about 1.8 MB). Budget five minutes, four of which go to explaining to the system that this app is allowed to open.

1. **Drag FanBar into the Applications folder next to it.**

2. **Double-click it, and it will not open.** The dialog says `"FanBar" Not Opened`, with only two buttons: "Done" and "Move to Trash".

   > **Click "Done". Do not click "Move to Trash".**
   >
   > Nothing has gone wrong and you did not download the wrong thing. This app has no Apple developer signature ($99/year), Gatekeeper does not recognise it by default, and this dialog is exactly the behaviour it should have.
   >
   > Plenty of guides online say you can get around it with "right-click, then Open". That stopped working on current macOS; measured, the dialog has no way through it at all. The next step is the only route.

3. **Open System Settings > Privacy & Security and scroll all the way down.** There is a line saying FanBar was blocked; click **"Open Anyway"** next to it, confirm once more, and the app launches. Only the first launch needs this.

4. **It offers to install the background component.** The interface that reads and writes fan speed is root-only, so this needs a program running as root. Agree, type your password once; the dialog lists verbatim what it installs (the list is in the next section too). You can decline and keep using the app, but then it only shows temperatures and cannot control the fans.

5. **Then it asks you one question: quieter, or cooler?** Three buttons, and it takes effect immediately. You can change it any time under Settings > Profiles.

Once installed, a menu bar item appears showing the hottest temperature and current rpm. From here it is already running the profile you picked.

If your Mac is set to Chinese, the dialog labels above read 未打开"FanBar" / 完成 / 移到废纸篓, and 系统设置 > 隐私与安全性 > 仍要打开.

---

## What it puts on your machine

| Path | What it is |
|---|---|
| `/usr/local/libexec/fanctl` | the daemon itself, root:wheel 0755, runs as root |
| `/Library/LaunchDaemons/com.local.fanctl.plist` | loads it at boot |
| `/etc/fanctl.json` | fan config (an existing one is never overwritten) |
| `/etc/sudoers.d/fanctl` | lets the four menu actions run without a password prompt each time |
| `/etc/fanctl.stock.json` | the measured stock baseline table |
| `/etc/fanctl.calib.json` | sensor calibration results (only after you run `calibrate`) |
| `/var/log/fanctl.log` | the log, size-capped by the daemon itself (measured growth: 763 KB/day) |
| `/var/run/fanctl/` | 0700 root-only, holds the deadlines and pids for precool / standby |
| `~/Library/Application Support/FanBar/` | history CSV, profiles, automation rules. None of this needs root |

It goes in `/usr/local/libexec` rather than `/usr/local/bin` because on any machine with Homebrew the latter is group-writable, which is no place for anything launchd runs as root. Config goes in `/etc` rather than `/usr/local/etc` for the same reason.

The app carries this list too, under Settings > About: anyone deciding whether to trust it should be able to look it up for themselves.

### What that sudoers rule grants

```
#<uid> ALL=(root) NOPASSWD: /usr/local/libexec/fanctl auto
#<uid> ALL=(root) NOPASSWD: /usr/local/libexec/fanctl precool *
#<uid> ALL=(root) NOPASSWD: /usr/local/libexec/fanctl standby *
#<uid> ALL=(root) NOPASSWD: /usr/local/libexec/fanctl apply
```

Four verbs, one fixed root-owned path, no wildcard in the command name. `#<uid>` is the installing user's numeric uid, written as a number because it survives a rename and needs no escaping for non-ASCII usernames. Worst case, one verb at a time:

- **`auto`** -- hands the fans back to macOS. No arguments. This is the escape hatch, not the attack surface.
- **`precool <duration> [percent]`** -- raises the minimum rpm for a while. The duration is parsed strictly (`30s` / `15m` / `1h`, capped at 12 hours), the percentage must be a finite number in 0-100, and anything else exits. Worst case: noise.
- **`standby <duration>`** -- tells the daemon to stay out entirely until a deadline. Same 12-hour cap, `0` cancels. It lives in a file rather than in memory, so a `kill -9` cannot wedge it, and it expires on its own. Worst case: the machine behaves as if this program were not installed.
- **`apply`** -- the only one of the four with real power: it reads a config from stdin, validates it, atomically replaces `/etc/fanctl.json` and sends the daemon `SIGUSR1`. The path is hardcoded, so no argument can point it at another file, and a single value outside its allowed range rejects the whole config and prints every offending key to stderr.

There is no fifth verb. `set` (pin the fans to a fixed speed) is never called by the app, so it is not granted. A permission you do not use is pure cost.

The worst an attacker with `apply` rights can do is run the fans flat out forever (noise) or make sure the curve never engages (equivalent to not installing this). Making the machine hotter than stock is not on the menu: the floor is `max(config, measured stock)`, and "leave to macOS" is itself a handback.

The installer runs `visudo -c` before it drops the file into `sudoers.d`. That step is not a formality: one syntax error in `sudoers.d` breaks `sudo` for the entire machine.

### No network

There is not a line of networking code in the daemon or the app. The history CSV records temperature, rpm, duty, system thermal pressure, disk and battery temperature and whole-machine power, and all of it stays in `~/Library/Application Support/FanBar/`. Nothing is sent anywhere.

The app itself is not sandboxed, because a sandboxed process cannot open `AppleSMCKeysEndpoint`. The widgets are sandboxed; they read the state mirror the daemon publishes and never touch `/etc`. Release builds explicitly strip `get-task-allow` (automatic signing adds it by default, and that entitlement lets any process attach a debugger to the app, which has no business being in something you hand to other people).

### Uninstall

Menu bar > Settings > About > "Uninstall background component…". The fans are handed back to macOS first, then things are removed; you choose whether to keep the config or delete it too (a calibration costs several minutes of cooking the machine, so keeping it is the default). Then drag FanBar to the Trash.

If you installed from source:

```bash
sudo ./install.sh uninstall
```

Both paths **hand the fans back to macOS first, and only then delete the binary that knows how to hand them back**. The order is deliberate.

---

## Limits

- **Not notarised; the first launch has to be allowed by hand.** See install steps 2 and 3 above.
- **Apple Silicon only, arm64-only.** Intel Macs cannot run it.
- **Verified only on MacBook Pro 18,3 / macOS 27.** On other models the fan indices and sensor discovery are unverified. Calibration is the mechanism prepared for that; it is not a test that has been run.
- **Checkup needs at least 2 hours of log.** Right after installing, that pane is empty, and it tells you how much is still missing.
- **The temperature-bucketed stock model is an approximation.** Why, and why it does not affect safety, is at the end of section 1 above.
- **Any change to `hw.model` invalidates the measured baseline and the calibration.** New machine means measuring again.
- **No update mechanism and no support channel.** Installed is installed; new versions have to be downloaded by hand. Issues are welcome, but no response time is promised.

### When you should not use this

- You have an Intel Mac. It will not run. Do not download it.
- You just want to pin an rpm and watch temperatures. Macs Fan Control is free, notarised and installs by double-clicking. Getting past Gatekeeper and installing a root daemon for that is not worth it.
- You need somebody to be accountable for the outcome. TG Pro has a company and a support address behind it. This does not.
- You are not willing to go and look at what is written in `/etc/sudoers.d/fanctl` first. Then do not install it; that judgement is the right one.

---

## Building from source

The daemon is a single Objective-C file, about 3,200 lines, and works without the app:

```bash
git clone https://github.com/haoyu-haoyu/FanBar
cd FanBar
sudo ./install.sh          # compiles on your machine, validates the config, installs and starts
```

`install.sh` compiles as the user who invoked it (root never executes a file a normal user can write), stages the binary in a root-only directory, runs `status` once to confirm it can really talk to the SMC, and only then installs it into `/usr/local/libexec`. The sudoers rule it writes is word-for-word the one the app writes: two installers granting different privileges is the kind of difference nobody notices until it matters.

Daemon only:

```bash
clang -O2 -mmacosx-version-min=14.0 -fobjc-arc \
      -framework IOKit -framework Foundation -framework Metal \
      -o fanctl fanctl.m
```

The menu bar app and the widgets need Xcode and [xcodegen](https://github.com/yonaskolb/XcodeGen). **Set `DEVELOPMENT_TEAM` in `FanBar/project.yml` to your own Apple Team ID first**, or it will not sign:

```bash
cd FanBar && ./deploy.sh   # builds and installs to /Applications
./Tests/run.sh             # behaviour checks; every one of them is a bug that really happened
cd .. && ./release.sh      # full app + widgets + DMG
```

Your own build will not be notarised either, unless you have a Developer ID certificate. `release.sh` tells you which identity it signed with.

### Command line

The daemon is usable on its own. It is not on your PATH; the full path is `/usr/local/libexec/fanctl`:

```bash
fanctl status              # fan state and hottest sensors (no root needed)
fanctl stock               # print the measured stock baseline table with per-bucket sample counts (no root needed)
sudo fanctl precool 15m    # raise the floor for a while
sudo fanctl standby 30m    # the opposite: hand back to macOS until the deadline, 0 cancels
sudo fanctl calibrate 60s  # find this machine's sensor keys by measurement
sudo fanctl auto           # escape hatch: give control back to macOS
sudo fanctl apply < /etc/fanctl.json   # validate a config and make the daemon rediscover sensors
```

`stock` marks any bucket with fewer than 12 samples as not yet trusted, rather than folding it into the average. After editing `/etc/fanctl.json`, apply it with `apply`: it validates, unlike restarting the daemon, which will accept a broken config and silently fall back to defaults.

---

## License

Apache License 2.0, see [LICENSE](LICENSE).

The SMC interface is undocumented and reverse-engineered. This program writes registers into your machine's fan controller as root, and every one of those writes has been verified against `AppleSMCKeysEndpoint` on arm64. Every failure path in it hands the fans back to macOS -- but that is **an implementation tested on one machine**, not a guarantee. Use it at your own risk. The consolation is that all of this is checkable in the source, so you do not have to take my word for it.
