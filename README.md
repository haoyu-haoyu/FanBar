# FanBar

**让 Mac 更安静,或者更凉快。你选一个,它照办。**

Apple Silicon · macOS 14+ · Apache-2.0 · [English](README.en.md)

![方案](docs/img/zh/default.png)

macOS 调风扇有一套自己的想法,而且从来不问你。它在安静和凉快之间取了个折中,写代码的人和剪片子的人拿到的是同一个折中,插着电和用电池也是同一个。

FanBar 问你一次,然后照你说的办。上面这张就是打开设置的第一屏:六个方案,从最安静排到最凉,每个旁边写清楚它换来了什么、代价是什么。选一个,点应用,完事。

大多数人到这就够了。想细调再往下看。

## 曲线

![曲线](docs/img/zh/curvepane.png)

蓝线是你的曲线,拖着点改。背景那条浅色的是**这台机器实测的原厂转速** —— 不是从别人机器上抄来的数,是守护进程自己量的。

怎么量的:曲线起点以下,它本来就把风扇交还给 macOS 了。那段时间它顺手记一笔,这把风扇现在多少转、当时多少度,按 5°C 一档存起来。不用你做任何事,也不用跑分。

左边灰色那段是「交还给 macOS」,不是「最低转速」。这两个不一样:macOS 能让风扇彻底停转,而一旦被接管就做不到了。所以曲线起点必须是 0%。

外接电源和电池可以各配一条曲线。

## 体检

![体检](docs/img/zh/checkup.png)

菜单栏图标在的时候,App 每 10 秒记一行温度和转速。体检读的就是这份记录。

它不告诉你「温度正常」,它告诉你**你的曲线跟你的实际使用配不配**:你的时间到底花在哪个温度段、曲线有多少时候真的在起作用、有没有哪一段命令的转速还不如不装。然后按你自己的分布推一条新曲线出来,一键填进编辑器。

别的风扇工具做不了这个。不是因为难,是因为它们不记录你怎么用这台机器。

新装的话这页是空的,需要攒够 2 小时。二十分钟的数据能得出什么结论,那个结论不要也罢。

## 风扇 / 传感器 / 标定

![风扇](docs/img/zh/fans.png)

每把风扇可以单独设:跟曲线、恒定转速、或者交给系统,各自绑不同的传感器。

![传感器](docs/img/zh/sensors.png)

这台机器上有 46 组、185 个温度传感器。族名后面那个数是**中位数**,不是最热的那个 —— 某个核心飙一下不代表芯片热了。

SMC 的传感器编号没有公开文档,而且逐机型不同。所以有把握的族才给中文名,没把握的就显示原始 FourCC。猜一个标签比不给标签更糟。

![标定](docs/img/zh/calibrate.png)

想知道你这台机器上哪些传感器是真的?跑一次标定。它把 CPU 和 GPU 拉满约 4 分钟,看哪些传感器真的跟着动,然后把结果**提议**给你 —— 提议,不是直接改。

顺便一提,标定期间风扇整段交还给 macOS(不然机器根本热不起来),所以它也是唯一能量到高温段原厂转速的时候。

## 小组件

<img src="docs/img/zh/w-large-light.png" width="31%"> <img src="docs/img/zh/w-medium-light.png" width="31%"> <img src="docs/img/zh/w-detail-large-light.png" width="31%">

温度、转速、谁在控制风扇,还有逐核占用、内存、进程和网络。深浅色都有。

## 自动规则

按**正在跑什么**切方案,不是按温度。

温度触发天生就晚了,等热量进了散热器才开始转。你一打开 Xcode 或者 Final Cut,它就已经在升速了。

## 装它

从 [Releases](https://github.com/haoyu-haoyu/FanBar/releases) 下 DMG,大概五分钟。说实话,其中四分钟是在跟系统解释这个 App 可以打开。

**1. 把 FanBar 拖进「应用程序」。**

**2. 双击,它打不开。** 弹框写着「未打开"FanBar"」,底下只有「完成」和「移到废纸篓」。

点「完成」。**别点「移到废纸篓」。**

这不是你下错了东西。我没买 Apple 每年 99 美元的开发者会员,所以拿不到公证,Gatekeeper 默认就不认识它。

顺便说一句:网上那种「右键 → 打开」的老办法,新版 macOS 上已经没用了。我实测过(macOS 27),弹框里压根没有放行按钮。

**3. 打开「系统设置 → 隐私与安全性」,滚到最底下。** 有一行说 FanBar 被阻止了,点右边的**「仍要打开」**,再确认一次。只有第一次要这样。

**4. 它会问要不要装后台组件。** 读写风扇的接口只对 root 开放,所以需要一个以 root 跑的后台程序。同意后输一次密码,装什么会原样列给你看。

不装也能用,但只能看温度,不能控制风扇。

**5. 最后它问你一个问题:偏安静还是偏凉快?** 三个按钮,点完就生效。

装完菜单栏会多个图标,显示当前最热的温度和转速。到这里就已经在跑了。

> **Intel Mac 跑不了。** 二进制是 arm64-only,Intel 的 SMC 接口不一样,不是重新编译能解决的事。下之前先确认一下。

## 它往你机器里放了什么

| 路径 | 是什么 |
|---|---|
| `/usr/local/libexec/fanctl` | 后台程序,以 root 运行 |
| `/Library/LaunchDaemons/com.local.fanctl.plist` | 开机加载它 |
| `/etc/fanctl.json` | 风扇配置 |
| `/etc/sudoers.d/fanctl` | 让菜单里那四个操作不用每次输密码 |
| `/etc/fanctl.stock.json` | 实测的原厂基线 |
| `/etc/fanctl.calib.json` | 标定结果(跑过才有) |
| `/var/log/fanctl.log` | 日志,自己限制大小 |
| `~/Library/Application Support/FanBar/` | 历史记录、方案、规则(不需要 root) |

设置 → 关于里也有同一份清单。要不要信任它,你应该能自己去看。

sudoers 那条规则只给了四个动词:

```
#<uid> ALL=(root) NOPASSWD: /usr/local/libexec/fanctl auto
#<uid> ALL=(root) NOPASSWD: /usr/local/libexec/fanctl precool *
#<uid> ALL=(root) NOPASSWD: /usr/local/libexec/fanctl standby *
#<uid> ALL=(root) NOPASSWD: /usr/local/libexec/fanctl apply
```

`auto` 是把风扇还给系统,没有参数。`precool` 和 `standby` 只接受时长,上限 12 小时,写在文件里所以 kill 不掉、到点自己失效。`apply` 是唯一有实质权限的:从 stdin 读配置,校验通过才替换,路径写死。

最坏能造成什么?要么风扇一直满转(吵),要么曲线不生效(等于没装)。让机器比不装更热这条路走不通,因为接管后的转速下限是 `max(你配的值, 实测原厂)`。

还有个 `set` 动词能直接钉死转速,没给。App 从来不调用它,用不到的权限只有成本。

**不联网。** 整个项目没有一行网络代码,历史记录留在本地。

## 卸载

菜单栏 → 设置 → 关于 → 卸载后台组件。风扇会先交还给 macOS 再删东西,配置可以选择留还是不留。然后把 App 拖进废纸篓。

源码装的用 `sudo ./install.sh uninstall`。

## 自己编译

守护进程是单文件 Objective-C,能脱离 App 单独用:

```bash
git clone https://github.com/haoyu-haoyu/FanBar
cd FanBar
sudo ./install.sh
```

只要守护进程的话:

```bash
clang -O2 -mmacosx-version-min=14.0 -fobjc-arc \
      -framework IOKit -framework Foundation -framework Metal \
      -o fanctl fanctl.m
```

App 和小组件需要 Xcode 和 [xcodegen](https://github.com/yonaskolb/XcodeGen)。**先把 `FanBar/project.yml` 里的 `DEVELOPMENT_TEAM` 改成你自己的 Team ID**,不然签不出来。

```bash
cd FanBar && ./deploy.sh   # 装到 /Applications
./Tests/run.sh             # 行为检查
cd .. && ./release.sh      # 完整 DMG
```

命令行也能直接用,完整路径是 `/usr/local/libexec/fanctl`:

```bash
fanctl status              # 风扇和最热传感器(不用 root)
fanctl stock               # 实测的原厂基线表(不用 root)
sudo fanctl precool 15m    # 临时提速
sudo fanctl standby 30m    # 反过来,交还给 macOS 一段时间
sudo fanctl calibrate 60s  # 找出这台机器的传感器
sudo fanctl auto           # 逃生口
```

## 关于可靠性

风扇卡在某个转速上,是这个程序能造成的最坏结果。所以任何一条失败路径,不管是正常退出、读不到传感器、SMC 写失败还是睡眠唤醒,都是先把风扇交还给 macOS。

唯一会真卡住的是 `kill -9`,那种情况下风扇停在最后一次命令的转速,直到 launchd 把它拉起来(最长 30 秒),而新进程做的第一件事就是交还所有风扇。

另外我得说清楚:**我只有一台 Mac。** 所有东西是在 MacBook Pro 18,3(M1 Pro)、macOS 27 上写的和测的。

**M4 上已经有人跑通了。** 从 M3 起 macOS 会把风扇锁在系统模式、拒绝接管,要先写一个诊断标志才放手;这段代码是按两份互相印证的公开资料写的,再由一位 M4 用户实测确认能用。但我手上没有 M4,所以以后任何改动都不会有测试替我发现它坏了。

其余机型仍然是未知数:风扇下标、传感器族、转速量程都没验证过。标定功能就是为这件事做的,但「有办法自己测」和「已经测过」不是一回事。

跑起来了,或者没跑起来,都欢迎开个 issue 告诉我。

## 许可证

Apache License 2.0,见 [LICENSE](LICENSE)。

SMC 接口是逆向出来的,没有官方文档。这个程序会以 root 往你机器的风扇控制器里写寄存器。代码全在这儿,不放心可以自己看、自己编。
