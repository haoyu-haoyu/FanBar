# FanBar

**Make your Mac quieter, or cooler. Pick one; it does the rest.**

Apple Silicon · macOS 14+ · Apache-2.0 · [中文](README.md)

![Profiles](docs/img/en/default.png)

macOS has opinions about your fans and never asks for yours. It picks a middle
ground between quiet and cool, and it's the same middle ground whether you're
writing code or grading video, plugged in or on battery.

FanBar asks once, then does what you said. That screenshot is the first thing
you see: six profiles, quietest to coolest, each one telling you what it buys
you and what it costs. Pick one, hit Apply, done.

Most people can stop there. Read on if you want to tune it.

## Curve

![Curve](docs/img/en/curvepane.png)

The blue line is your curve — drag the points. The pale line behind it is what
macOS runs *this* machine's fans at, measured. Not a number copied off someone
else's laptop.

Here's how it gets measured. Below the curve's foot the daemon has already
handed the fans back to macOS, so it just writes down what it sees: this fan's
rpm, the temperature at the time, filed into 5 °C buckets. No benchmark, nothing
for you to do.

The grey band on the left is "handed back to macOS", which is not the same as
"minimum speed". macOS can stop these fans completely; once something takes
manual control, it can't. That's why the curve's foot has to be 0%.

You can set a separate curve for battery.

## Checkup

![Checkup](docs/img/en/checkup.png)

While the menu bar icon is running, the app writes a line of temperature and rpm
every 10 seconds. Checkup reads that.

It doesn't tell you your temperature is fine. It tells you whether **your curve
fits how you actually use this machine**: which temperature band you spend your
time in, how much of that time the curve was even doing anything, whether you
ever commanded less air than macOS would have. Then it derives a curve from your
own distribution and offers to fill it in.

No other fan tool can do this. Not because it's hard, but because none of them
record how the machine gets used.

It's empty on a fresh install and needs two hours of log. Whatever conclusion
twenty minutes of data supports, you don't want it.

## Fans / Sensors / Calibration

![Fans](docs/img/en/fans.png)

Each fan can follow the curve, hold a fixed rpm, or be left to macOS, and each
can watch a different sensor family.

![Sensors](docs/img/en/sensors.png)

There are 46 families and 185 temperature sensors on this machine. The number
next to a family name is its **median**, not its hottest member — one core
spiking doesn't mean the chip is hot.

SMC sensor keys are undocumented and differ between models, so only the families
I'm confident about get a name. The rest show their raw FourCC. A guessed label
is worse than no label.

![Calibration](docs/img/en/calibrate.png)

Want to know which sensors are real on *your* machine? Run a calibration. It
pegs the CPU and GPU for about four minutes, watches which sensors actually
follow the load, and then **suggests** the result. Suggests — it doesn't change
anything on its own.

Incidentally, the fans are handed to macOS for the whole burn (otherwise the
machine never gets hot), which makes calibration the only time anything here can
measure stock rpm at high temperatures.

## Widgets

<img src="docs/img/en/w-large-light.png" width="31%"> <img src="docs/img/en/w-medium-light.png" width="31%"> <img src="docs/img/en/w-detail-large-light.png" width="31%">

Temperature, rpm, who's driving the fans, plus per-core load, memory, processes
and network. Light and dark.

## Rules

Switch profiles based on **what's running**, not on temperature.

Temperature triggers are late by definition — the heat is already in the
heatsink before anything spins up. Open Xcode or Final Cut and the fans are
already ramping.

## Installing it

Grab the DMG from [Releases](https://github.com/haoyu-haoyu/FanBar/releases).
About five minutes, four of which are spent convincing macOS this app is
allowed to open.

**1. Drag FanBar into Applications.**

**2. Double-click it. It won't open.** You get a dialog saying
`"FanBar" Not Opened` with two buttons: **Done** and **Move to Trash**.

Click **Done**. **Not Move to Trash.**

Nothing is wrong with your download. I haven't paid for Apple's $99/year
developer membership, so the app isn't notarised and Gatekeeper doesn't
recognise it.

One thing worth saying: the old "right-click → Open" trick doesn't work on
current macOS. I tested it on macOS 27 — that dialog has no bypass button at
all.

**3. Open System Settings → Privacy & Security and scroll to the bottom.**
There's a line saying FanBar was blocked, with an **Open Anyway** button next to
it. Click it, confirm, and the app launches. First time only.

**4. It offers to install the background component.** Reading and writing fan
speed is root-only, so it needs a small daemon. Say yes, enter your password
once; the dialog lists exactly what gets installed.

You can decline and still use it, but then it only shows temperatures — it
can't control anything.

**5. Then it asks you one question: quieter, or cooler?** Three buttons. Done.

A menu bar icon appears showing the hottest temperature and current rpm. At that
point it's already running.

> **Intel Macs won't work.** The binary is arm64-only, and Intel's SMC interface
> is different enough that recompiling won't fix it. Check before you download.

*(Chinese-locale macOS shows these as 未打开"FanBar" / 完成 / 移到废纸篓 /
隐私与安全性 / 仍要打开.)*

## What it puts on your machine

| Path | What it is |
|---|---|
| `/usr/local/libexec/fanctl` | the daemon, runs as root |
| `/Library/LaunchDaemons/com.local.fanctl.plist` | loads it at boot |
| `/etc/fanctl.json` | fan configuration |
| `/etc/sudoers.d/fanctl` | lets four menu actions skip the password prompt |
| `/etc/fanctl.stock.json` | the measured stock baseline |
| `/etc/fanctl.calib.json` | calibration results (only if you've run one) |
| `/var/log/fanctl.log` | log, size-capped by the daemon itself |
| `~/Library/Application Support/FanBar/` | history, profiles, rules (no root) |

Settings → About shows the same list. If you're deciding whether to trust this,
you should be able to go and look.

The sudoers rule grants exactly four verbs:

```
#<uid> ALL=(root) NOPASSWD: /usr/local/libexec/fanctl auto
#<uid> ALL=(root) NOPASSWD: /usr/local/libexec/fanctl precool *
#<uid> ALL=(root) NOPASSWD: /usr/local/libexec/fanctl standby *
#<uid> ALL=(root) NOPASSWD: /usr/local/libexec/fanctl apply
```

`auto` hands the fans back and takes no arguments. `precool` and `standby` take
a duration, capped at 12 hours, stored in a file so `kill -9` can't strand them
— they expire on their own. `apply` is the only one with real authority: it
reads a config from stdin, validates it, and only then replaces the file. The
path is hardcoded.

Worst case? Fans pinned at full speed (loud), or a curve that never engages
(same as not installing it). Making the machine *hotter* than stock isn't
reachable, because the floor once armed is `max(your setting, measured stock)`.

There's a fifth verb, `set`, that pins rpm directly. It isn't granted — the app
never calls it, and authority nobody uses is pure cost.

**No network.** There isn't a line of networking code in the project. The
history stays on your disk.

## Uninstalling

Menu bar → Settings → About → Uninstall background component. The fans go back
to macOS first, then things get removed; you choose whether to keep your config.
Then drag the app to the trash.

If you installed from source: `sudo ./install.sh uninstall`.

## Building it yourself

The daemon is a single Objective-C file and works without the app:

```bash
git clone https://github.com/haoyu-haoyu/FanBar
cd FanBar
sudo ./install.sh
```

Daemon only:

```bash
clang -O2 -mmacosx-version-min=14.0 -fobjc-arc \
      -framework IOKit -framework Foundation -framework Metal \
      -o fanctl fanctl.m
```

The app and widgets need Xcode and [xcodegen](https://github.com/yonaskolb/XcodeGen).
**Change `DEVELOPMENT_TEAM` in `FanBar/project.yml` to your own team ID first**
or signing will fail.

```bash
cd FanBar && ./deploy.sh   # builds and installs to /Applications
./Tests/run.sh             # behaviour checks
cd .. && ./release.sh      # full DMG
```

The CLI works on its own. It isn't on your PATH; the full path is
`/usr/local/libexec/fanctl`:

```bash
fanctl status              # fans and hottest sensor (no root)
fanctl stock               # the measured stock baseline table (no root)
sudo fanctl precool 15m    # raise the floor for a while
sudo fanctl standby 30m    # the opposite: hand the fans back until then
sudo fanctl calibrate 60s  # find this machine's sensors by measurement
sudo fanctl auto           # the escape hatch
```

## On reliability

Fans stuck at some speed is the worst thing this program can do. So every
failure path — clean exit, no readable sensor, SMC write failures, waking from
sleep — hands the fans back to macOS first.

The one case that really strands them is `kill -9`. Then they sit at the last
commanded speed until launchd restarts the process (30 seconds at most), and the
first thing the new process does, before deciding anything, is release every fan.

I should also be straight about this: **I have one Mac.** All of this was
written and tested on a MacBook Pro 18,3 (M1 Pro) running macOS 27.

**An M4 has now been confirmed working**, by someone who owns one. From M3
onward macOS holds the fans in system mode and refuses to hand them over until a
diagnostic flag is set; that code was written from two independent public
reports and then verified on real M4 hardware. I don't have an M4 myself, so no
test of mine will notice if a future change breaks it.

Other models are still unknowns — fan indices, sensor families, rpm ranges.
Calibration exists precisely for that, but "there's a way to measure it" isn't
the same as "it's been tested".

If you get it running on another model, or if you don't, open an issue and tell
me.

## Licence

Apache License 2.0, see [LICENSE](LICENSE).

The SMC interface is reverse-engineered; there's no official documentation. This
program writes registers in your machine's fan controller as root. The code is
all here — if that makes you uneasy, read it, or build it yourself.
