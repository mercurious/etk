# ETK TRACK MANUAL — v1.0 (2026-08-11)

The ONE system manual for the **Emulation Tuning Kit (ETK / GTK Edition)**. It bootstraps every
session: the mission, the machinery, the method, and the laws — each law carrying the incident
and date that bought it. `AI_MANIFEST.md` was synthesized into this manual and retired on
2026-08-11 (its file is a tombstone pointer; git history is the archive). Where a claim is
load-bearing it carries its evidence (date, N, commit, or dossier).

**How to bootstrap a session:** read §0, then §1–§2 (the preludes), then the modality section
for today's workstream — and only that section, in depth:

- **§A. BUILDING the kit** — forging binaries, deploying, UI/Pitstop work, roadmap.
- **§B. USING the kit** — debugging a game: collecting, analyzing, and distrusting telemetry.
- **§C. RELEASING the kit** — public voice, evidence, naming, packaging.

§F is the falsified list (never re-propose); §Q is the quick reference.

---

## 0. OPERATOR LOOPS — what the kit is FOR

Everything below this section describes what the kit **is**. This describes what the operator
**does with it**. Read it first — it is short on purpose, and it is the part that has been
missing: every surface here was documented as a mechanism ("BUILD selector, reboot-gated")
and never as a purpose, so a change could satisfy every mechanism and still not reach the
person using it.

| The operator is… | Surface they touch | What must be true |
|---|---|---|
| trying a new **Turnip** as Mesa ships it | Pitstop **DRIVER** tab | catalog = the release's TWO drivers (stable default + dev arm, 2026-12-02) + stock **and present on the device** — installed rig *and* flashed card; cold boot to load; `loaded` is boot-stamped ground truth, `selected` is only intent (a retired pick reads and binds `stock`) |
| **minting without the cloud** — the local node (`etk-local`: a Lima VM under macOS, or the M1 Max itself under Asahi with rootless podman behind a `docker` shim, §A.1) | `FORGE_HOST=etk-local tools/forge/provision_node.sh check` (a lane is ready when its row reads READY) · `tools/forge/local_node.sh status` · `./forge.sh --local <lanes>` · `state/forge/status.tsv` | every row READY after `up` + `checkouts seed inputs`; a run's ssh reaches only `etk-local`; a pinned kernel, core or Turnip name is refused before any ssh (a local mint takes a NEW name); hunts stay on etk-cloud (`--hunt` refuses `--local`) |
| **A/B-ing an emulator core** | **TUNING → CORE** | `default (<version>)` + the release's two cores by version (`CORE_CATALOG`: the default + the previous release's, published, 2026-12-02) + host `emulators/` extras + `stock` (ROCKNIX's own `rpcs3-sa` via the bind script's `/run/etk-rpcs3-stock` handle); a per-title pin is never pruned; a legacy `certified` pin reads as `default` |
| **moving / swapping the default emulator core** | install.sh **NEXT-BOOT BIND** block (STEP 6.553) + the first post-boot ledger row's `core=` | `CORE_CATALOG[0]` (the default — no separate certification since 2026-12-02) resolves to a REAL source (local catalog copy or published asset — release_sanity gates it); a staging failure NEVER downgrades a staged rig; `loaded=stock` on a custom-expecting rig is a RED headline, not an OK |
| **tuning a title** | **TUNING** | atomic write + read-back; `tune_tag` reaches the ledger, or the A/B is unattributable |
| **racing at fixed clocks** (POWER `race` / any governor choice) | Pitstop **POWER** footer `… + games: <gov>` · `grep ps3.cpugovernor /storage/.config/system/configs/system.cfg` · DURING a game: `cat /sys/devices/system/cpu/cpufreq/policy*/scaling_governor` | the governor is judged IN THE GAME, never at boot: ROCKNIX's `runemu.sh` applies `cpugovernor` for the platform at EVERY launch (fallback `system.cpugovernor=ondemand`), after the kit. POWER hands its governor to ROCKNIX's own `ps3.cpugovernor` (Pitstop APPLY + the boot applier, via ROCKNIX's bash-only `set_setting`); uninstall `del_setting`s it. **Paid for 2026-10-11 (GT5 hunt):** every RACE game had silently run `ondemand` -- the silver cluster (CPU0's, which carries every device IRQ) DVFS'd with an RPMh bandwidth vote per step, and GT5's mid-race CPU0 hard lockup died on that path; pinned for real, GT5 raced 12.3 min (vs 4 and 8) |
| **surviving a wedge** | `L1`+`R3` | fires INSTANTLY — no hold, no gate, no queue, ever |
| **capturing what just happened** | in-game chords | the chord must not collide with a control the game itself binds |
| **installing a game** | **TOOLS** | runs in the background; a game launch outranks an install |
| **updating from the couch** | **TOOLS → Check for ETK Updates** | every `gtk_stack.json` asset is fetchable from `releases/latest` · on a GTK CARD (`disk=LABEL=GTKSTOR` live) the kernel step says *reflash the next card image* and stages nothing (`kernel_stage.sh` exit 3 `card-labels`; osguard gates its re-stage the same way, 0.11.0) — a card must never bank the STORAGE-labelled asset |
| **judging whether a change helped** | the ledger · `etk_dyno` · charts | the row is attributable and every claim carries its N |
| **talking to the rig** (voice chat, the Flip 2's built-in mic or a headset) | PipeWire source `alsa_input…sound_card0…` ports **Internal Microphone** / **Headphone Microphone** · install lines `Flip 2 internal mic: …` (STEP 6.4 DTB, STEP 6.76 UCM) · `journalctl -u etk-ucm` at boot (the bind's verdict; the Sentry rewrites the tripwire log later in boot) | judged after a COLD boot, never at install: the booted DT carries `Internal Mic` (`/proc/device-tree/sound/widgets`), the UCM overlay is bound, capture runs S16 (`pactl list sources short`); a headset in the jack takes the port by priority; any gate failure = stock mic set + a named reason, never a silent half-state |
| **putting the game on a TV / capture card** (USB-C → HDMI/DP adapter; the Anker's working face is logo-down) | the picture on the TV · the pad driving ES **on the TV** · install lines `USB-C video/power out: …` + `Flip 2 internal mic: …` (STEP 6.4 kit DTB) · `/dev/shm/etk_shm/dpmirror.log` (`pad-heal:` / `focus-guard:` lines) | judged after a COLD boot, adapter plugged at ES: regulator `usb_vbus` enabled (`/sys/class/regulator/*/num_users` = 1), partner `supports_usb_power_delivery=yes` with an `ff01` alt-mode, `DP-1 connected`, picture — then the pad moves ES on the TV. A pad that is "dead" while `gamepad_probe.py /dev/input/event10` shows presses = ES without sway focus, not InputPlumber. **Paid for 2026-09-30:** mainline 7.2 moved `vdd-vbus-supply` onto the connector (`b5817fa4026c`) and the 20260901 DT carried it nowhere — VBUS rode a DUMMY regulator for the whole 0.5.x cycle and nothing re-checked DP after the rebase |
| **cold-booting the rig** (the first thing on the glass) | the ROCKNIX logo on the panel before ES · `dmesg \| grep -E "<storage dev>\): mounted\|bound ae94000.dsi"` (the device `/storage` sits on: `mmcblk0p2` card-booted, `sda25` internal UFS) | msm binds BEFORE init's `load_splash` (≈2.2 s): `bound ae94000.dsi` precedes the STORAGE `mounted` line (GRUB era 1.1–1.3 s). **Never judge `mmcblk0p2` on an internal unit** — on car8 it is the GAMES card, mounted by userspace at 6.1 s, and read a false "drawn" on stock 20261001 (2026-10-09). **Stock 20261001 does not** — `CONFIG_TYPEC_MUX_GPIO_SBU=m` makes the USB-C connector defer past switch_root, msm binds at 3.9 s and the splash draws into a `/dev/fb0` that doesn't exist (text survives via fbcon, logo doesn't). Upstream `187eb24f2e`; GTK kernel ≥ 0.6.3 carries it as a config delta (`ETK_GPIO_SBU_BUILTIN`); 50 modules, not 51, is the tell. **VALIDATED car12 2026-10-08 20:30 on 0.6.3:** logo on the glass (operator), DSI bound 1.21 s, root mounted 1.84 s, 50 modules, `gpio_sbu_mux builtin`, verify 11/11 — the certified October ABL kernel is 0.6.3. **Instrument:** `tools/abl_slot.sh verify <car>-usb --car carN` judges it (`boot logo: … BEFORE the root mount` / `boot logo MISSING`; FAILS on 0.6.2, by design) — the logo is a verify check, not a dmesg grep |
| **taking a ROCKNIX OS update in place** (ES updater, stable branch — the end-user path; prove releases this way, not by reflash) | ES update screen · the first boot after it · `tools/abl_slot.sh status <car> --car carN` | `/storage` ≥ 2 GB free (the updater refuses below; the 20261001 `.tar` is 1.52 GB) and battery ≥ 50 % on the charger (the update flashes `abl_a`+`abl_b`); a GRUB-era rig must boot `/KERNEL` first (uninstall.sh, or the slot trap). **20260901 → 20261001 (car8, 2026-10-09):** the first ABL boot stops at `DEVICE MODEL NOT SET` → hold Vol− → Set device model → **Retroid Pocket Flip2** (Visionox ONLY on 12 GB units — a wrong pick = black panel); `KERNEL.md5`/`SYSTEM.md5` stay stale (the slot is judged by the pinned official sha) |
| **pre-staging the OpenABL entry** — before a 20261001 rig takes the 20261101 update (OpenABL v1.2 + Boot Loader Spec; the stock `rocknix.conf` names NO `devicetree`, so a unit whose Device model was never set boots DARK — `etk-dossiers/BuildPlan_0110_OpenABL_20261030.md` §3 P3 steps 0–1, §4) | `tools/abl_bank.sh --car carN` FIRST (read-only `dd` of `abl_a`/`abl_b` by PARTLABEL → `state/abl/<car>/{abl_a,abl_b}.img` + `SHA256SUMS` + `README`; sha agreed rig↔host) · `tools/bls_prestage.sh --plan --car carN` (prints the set, writes nothing) then the same without `--plan` — it writes ONLY `/flash/loader/loader.conf` (`default etk-stock.conf`) + `/flash/loader/entries/etk-stock.conf` (stock `/KERNEL`, the rig's `options` line VERBATIM, `devicetree /dtbs/<model>.dtb`), plus `etk-gtk.conf` + `KERNEL.gtk` + `dtbs/etk/` only with `--gtk … --dtbs …` · after the update's first COLD boot: **the panel LIT with no model ever set** · Vol-Down menu lists `etk-stock` (and `etk-gtk`) beside ROCKNIX · `cat /proc/device-tree/model` names the Flip 2 (this proves the entry's `devicetree` was taken ONLY if the menu reads Device model unset: OpenABL v1.2 carries rocknix-abl's `ModelSelection` over from devinfo, so a unit that ever set it boots the right tree from `rocknix.conf` too. `/proc/cmdline` can't say which stock entry booted either, because `etk-stock.conf` and `rocknix.conf` carry the SAME `options` line, and `/sys/firmware/efi/efivars` is empty on this rig, so there is no `LoaderEntrySelected`. Only `etk-gtk` shows on the cmdline, by its keepalive, so `default etk-gtk.conf` + a plain power-on is the test that `loader.conf` is honoured) | the bank exists BEFORE the update (`updateabl` flashes BOTH slots with OpenABL, no backup; the bank is the only way back) · `KERNEL`, `KERNEL.md5`, `rocknix.conf`, `dtbs/*.dtb`, `openabl/` byte-identical after the stage (the tool hashes KERNEL + rocknix.conf before and after and refuses on a change) · `loader.conf` holds exactly ONE `default` line and is never taken over from a foreign owner · `--remove` returns `/flash` to the OS's own set, `rmdir`-ing only the dirs we made · car8 NEVER goes first (no screen to recover on; §3 P3 step 5). **Falsified by:** a dark first boot that Vol-Down → Device model → Start then fixes (OpenABL did not take our entry: plan fact 3/4 wrong on hardware, or the entry's `devicetree` path is not what `dtbs/` holds) · a boot picked as `etk-gtk` with no keepalive on `/proc/cmdline` (another entry booted) · a menu with no `etk-stock` row (the updater removed what fact 5 says it keeps). `boot_slot.sh verify`'s BLS branch (0.11.0, §6) becomes the instrument; until it exists the three reads above ARE the verify. **First hardware run 2026-11-01 (car12, in-place update to the official tag):** panel lit at the first OpenABL boot, model `Retroid Pocket Flip2 Visionox`, both ABL slots == the shipped ELF (`628dbff7…`), `/flash/KERNEL` == the tag (`96e0cab5…`), and every pre-staged file hash-identical to the pre-update snapshot; osguard took its PE branch and left the slot alone. The menu read Device model `Retroid Pocket Flip2 Visionox` (carried over), so an UNSET model was not tested. `etk-gtk` picked from the menu booted on a power-on (`pon_reason=80`): keepalive on the cmdline, 50 modules, `Internal Mic` + UCM bound, capture S16, 120 Hz, charging. The menu draws upside-down on this Visionox unit at Auto rotation. The heal still fired on this OS (HALF-CONFIGURED on 2 of 3 boots), so STEP 6.72 is not retired by the missing `settle` alone. **The default flip is proven both ways (car12, 2026-11-01):** `--default gtk` + a plain power-on came up GTK with keepalive, `--default stock` + a plain power-on came up stock, and the menu pick is one-shot. The two fallback trials are `tools/bls_trial.sh fallthrough` / `count [N]` / `restore`, read with `status`; the count needs no power cut, because nothing on the rig blesses a boot, so every plain power-on spends a try (harness `tools/test_bls_trial.sh`). Both PASSED on car12 2026-11-01: a missing `KERNEL.gtk` falls through to stock, and an exhausted `etk-gtk+0-1.conf` is skipped with the default still naming it. Harness `tools/test_bls_prestage.sh` (65 cases, both models × both layouts, `--against HEAD~` fails) |
| **running the GTK kernel on OpenABL** (ROCKNIX 20261101+) | install lines `Custom kernel … -> /flash/KERNEL.gtk` + `Flip 2 kit DTB …` · `tools/boot_slot.sh status` / `verify [artifact]` · the Vol-Down menu (ROCKNIX, the stock-kernel ETK entry, ROCKNIX-GTK) | judged after a COLD boot: `boot_slot.sh verify` PASS, whose entry proof is `/proc/cmdline` == `etk-gtk.conf`'s `options`, whole; no ETK OS GUARD toast on a live boot. The OS keeps `KERNEL`, `rocknix.conf` and `dtbs/*.dtb`; the kit adds `KERNEL.gtk`, `dtbs/etk/<model>.dtb` (derived on the rig from the OS's own tree), `etk-gtk.conf`, `etk-stock.conf` and one `loader.conf` line, and `bin/bls_deploy.sh` is the ONE writer of that set (install.sh STEP 6.4, osguard, the couch update). `loader.conf` is written last, so the default never names a payload that did not verify. After an OS update osguard re-renders what moved and toasts a reboot; a staged kernel for another module tree flips the default to stock and toasts once. A stock boot with the set in place is a menu pick or a fallthrough, so it is logged, not toasted. `./uninstall.sh` keeps `etk-stock.conf` (`--stock-entry-too` removes it). **VALIDATED car12 2026-11-01:** install → uninstall → install round trip (`verify` 19/19 both ways, no toast on a live boot), release gate live (`bls_trial.sh mismatch`), boot-time re-render (`drift` + power-on, toast, restart, 19/19, mic back); simulated, the first real ROCKNIX update on this path is the next release. **The one-liner's kernel:** `get-etk.sh` brings a checkout, not a kernel, so with `KERNEL_IMAGE` empty on an OpenABL rig STEP 6.4 fetches the manifest's kernel from `releases/latest` and holds it to the manifest's sha (`ETK_KERNEL_FETCH=0` turns it off; a named `KERNEL_IMAGE` wins; a 20261001 rig is told to update ROCKNIX). **The GTK card (image lane, walked car12 2026-11-01):** the card ships `KERNEL.gtk`, an `etk-gtk.conf` with its own labels and NO devicetree (one card boots both Flip 2 panels; OpenABL's Device model picks the tree) and the seeded bundle; osguard's first boot renders the rest through `bls_deploy.sh` and toasts one reboot. `bls_deploy.sh` keeps the labels the unit booted with, because an OS update copies a stock `rocknix.conf` over the card's. A card has its own host key at `169.254.170.2`: pair with `ssh-copy-id` and a throwaway known-hosts file, because `etk_pair.sh` clears that address's entry, which is car8's pin. `tools/bls_trial.sh` must be `restore`d before a deploy: the writer refuses a trial in place. Harnesses `tools/test_kernel_bls.sh`, `tools/test_boot_slot.sh`. A counted entry (`etk-gtk+N.conf`) is not shipped: nothing blesses a good boot, so a healthy rig would run out of tries |
| **driving ES the moment it appears** (cold boot, the pad in the menus) | the d-pad moves ES on its first frame, with NO "`<pad>` connected" popup · `ls /storage/.config/autostart/` · `journalctl -b \| grep -E "inputplumber\|autostart"` | InputPlumber starts ONCE per boot (one `Starting InputPlumber` line); nothing in `/storage/.config/autostart/` restarts it. **Paid for 2026-10-09 (SM8250, 20261001):** pad frozen at ES for a few seconds, then ES's "connected" popup, then the d-pad worked. Culprit was neither ETK nor ROCKNIX: a stray third-party `GPcal.sh` (Kdog GPcal, written for the RP5/Mini's `mangmi_pocket_max` driver; the Flip 2's pad is `retroid-pocket-gamepad`, so all 27 sysfs writes fail) ran `systemctl restart inputplumber` from ROCKNIX's user autostart at 14.3 s, which recreated the virtual DualSense (`event10`) while sway and ES started. Parked to `/storage/.config/autostart.parked/` and fixed (operator, cold boot). A "connected" popup at boot means a pad was hot-plugged under ES, so look for whatever restarted InputPlumber |
| **plugging the rig into the host** (USB-net) | host `nmcli dev status` → the `enu*` row `connected` + a `169.254.170.x` lease · `ssh <car>-usb` · rig `ip addr show gadget` + `/storage/etk_usbnet_heal.log` | the rig's `gadget` is UP with its `network.conf` address and `udhcpd` runs — the host's carrier IS that (CDC-NCM reports "connected" only when the gadget's netdev is up). **Paid for 2026-10-08 (car12, 20261001):** ROCKNIX `usbgadget --start` binds the UDC, then dies on `udevadm wait --settle`'s 5 s timeout (`set -e` leaked from `prepare_usb_network`) — enumerated, no carrier, 7/7 boots. Heal = install.sh **STEP 6.72** `etk-usbnet-heal.service` (re-runs the OS's `usbgadget stop; start cdc`; kill-switch `ETK_USBNET_HEAL=0`; removed by uninstall.sh; `tools/usbnet_heal.sh` keeps `status`/`verify` and stages install.sh's own bodies; harness `tools/test_usbnet_heal.sh`, which also gates UNINSTALL COVERAGE of every unit/boot script install.sh writes — the audit that caught `etk-dpmirror.service` surviving uninstall); **cold-boot validated 2026-10-08 19:53** (HALF-CONFIGURED at 15 s → HEALED at 21 s, lease .6). **The queue culprit** (`usbnet_heal.sh status` → "events IN FLIGHT at the settle timeout"): ROCKNIX `99-hdmi.rules` runs `/usr/bin/hdmi_sense` on every `drm/card0` add|change; at 3.87 s its `pactl` reaches the pulse socket before `pipewire-pulse` is up (socket 3.2 s, service started 4.3 s) and libpulse gives up only at its 30 s connection timeout (reproduced live: `pactl list short sinks` = 30.045 s `Connection failure: Timeout` when PipeWire is unreachable, 0.09 s when it is), so the worker holds every `card0` event until 34 s and `udevadm wait --settle` can never succeed in a 5 s window — upstream's bug (a `timeout 2 pactl` or an is-active guard in `hdmi_sense` fixes it), our heal; the host is never the suspect until the rig side reads healthy |
| **reaching the rig by name** (`ssh etk-rig` = `SM8250.local`; install.sh's `RIG_SSH`) | host `getent ahostsv4 sm8250.local` · rig `busctl call org.freedesktop.Avahi / org.freedesktop.Avahi.Server GetHostName` · `/storage/etk_mdns_heal.log` · `systemctl list-timers etk-mdns-heal.timer` · install line `mDNS name heal …` (STEP 6.78) | avahi's name equals `hostname`; after a forced rename (`avahi-set-host-name SM8250-2`) the timer takes it back within ~30 s with a `RECLAIMED` line, and a name really held by ANOTHER address is never taken (`REAL CONFLICT … answered by <addr>`, logged once). **Paid for 2026-10-13 (car8):** `ssh etk-rig` stopped resolving; avahi had renamed itself `SM8250-2` at 11:59:04, the second wlan0 took its DHCP lease after an iwd reason-15 re-join (WiFiHandshakeFix spec), and stock avahi never takes a name back. Nothing else on either link answered `SM8250.local`, and `avahi-set-host-name SM8250` reclaimed it with no new conflict, so avahi had conflicted with its own echo. Kill-switch `ETK_MDNS_HEAL=0`; harness `tools/test_mdns_heal.py`. The WiFi re-join that triggers it is a separate fix |
| **putting the rig to sleep** (lid close / power key, USB-C cable in) | the rig stays dark with the lid shut · `journalctl -b \| grep -E "suspend entry\|suspend exit\|Lid "` · `/storage/etk_usb_nowake.log` · install line `USB wake off …` (STEP 6.77) | judged after a COLD boot with a cable in: `journalctl -u etk-usb-nowake` shows a run at EACH suspend leaving every `*.usb` `disabled`, two lid closes in a row each hold minutes (wall-clock entry→exit; dmesg time stops in s2idle, so never judge the gap from dmesg), and the power key and lid still wake it. **Paid for 2026-10-11 (car12):** with a cable in, every s2idle suspend woke within 0–3 s (5 of 6, and 2 of 2 with only the glue `a6f8800.usb` off); nothing in userspace held it (the only inhibitor was NetworkManager's *delay* lock). The dwc3 controller woke the SoC, its PHY never reaching L2 (`port-1 HS-PHY not in L2` at every suspend). Unplugged = held; cable in with BOTH glue and core (`a600000.usb`) wake off = held, charging. `wakeup_count` stays 0 on every source (nothing arms it), so the counters never name the waker: bisect by cable and flag. **And every UDC bind re-arms the core's wake** (`usbgadget start`, the USB-net heal, Pitlink's attach, a Pitstop Pitlink toggle: convicted live the same night): Pitlink binds right AFTER a boot oneshot, so the first cold-boot "pass" ran wake-ARMED and held by luck (a 45 s hold; one armed run had held 158 s) — judge the FLAG in the log, not one quiet lid. `etk-usb-nowake.service` runs at boot AND before every suspend (`WantedBy=sleep.target`, `Before=sleep.target`, no `RemainAfterExit`), so its log gains a line at each suspend; kill-switch `ETK_USB_NOWAKE=0`; removed by uninstall.sh; harness `tools/test_usb_nowake.py`. **Paid for again 2026-10-13 (car12, UNCABLED):** the bounce returned with both `*.usb` off -- the tsens thermal sensors woke it. The fan's first step (cluster1 active trip 45 C, hyst 5 C) parks the tsens low threshold at 40 C, the idle temperature; the SoC cools through it in s2idle, the suspended thermal core never re-programs it, and the level IRQ storms (`c263000.thermal-sensor` +4k..+47k): 4 of 4 suspends at fan step 1 back in 0.0 s, and with `c263000`/`c265000` wake off the same rig at the same fan step held 57.8 s to the RTC. So the unit also disables `*.thermal-sensor` wake. Lid looking dead is the bounce's shadow: logind ignores the lid for 30 s after every resume (`HoldoffTimeoutSec`). Name a waker with `tools/sleep_probe.py --rig <host> start|report` (per-suspend IRQ/wakeup-source deltas, slept seconds, lid, cable, cluster1 temp + fan step) -- this kernel has no PM_SLEEP_DEBUG |
| **leaving the rig asleep or idle on battery** (lid shut in a bag, ES left on, an unattended hunt) | the toast at the next boot `Powered off by the battery guard: <when> <why>` · `/storage/etk_battery_guard.log` (`armed:` before every suspend, `resume: RTC check …` + `resleep:` every check, `POWER OFF (awake|asleep): …`) · install line `Battery guard …` (STEP 6.79) · `python3 tools/battery_guard.py --rig <host> status` | judged after a COLD boot, uncabled, lid shut: an `armed:` line at each suspend, a `resume: RTC check` + `resleep` pair every `ETK_BATTERY_CHECK_MIN`, each hold lasting to its alarm (`tools/sleep_probe.py report`, which also gives s2idle's drain in %/h); at the floor the rig powers itself off (awake: a warning toast, then one more poll; asleep: at the next RTC wake) and the next boot shows why; a charger plugged in stands the warning down, but a cell still FALLING on a weak port trips. Judged by `capacity` + `voltage_now` (backstop 3400 mV), never `status`/`current_now`. **Paid for 2026-10-21 (car12, the second deep drain):** a lid closed without a shutdown; s2idle (this SoC has no deep sleep) drained the cell into the PMIC's battery-recovery mode, unreachable over USB until a wall charger revived it. STEP 6.77 is what made lid sleep HOLD, so unattended sleeps were new. ROCKNIX only flashes an LED / speaks at 25 % (`powerstate`). Kill-switch `ETK_BATTERY_GUARD=0`; knobs `ETK_BATTERY_FLOOR` (10 %), `ETK_BATTERY_CHECK_MIN` (30); harness `tools/test_battery_guard.py`; disposable trial `tools/battery_guard.py`. **VALIDATED car12 2026-10-21** (disposable trial, then install + cold boot): 8 RTC check/resleep cycles held 118 s each, uncabled; a forced floor (99 %) powered off at the first RTC wake and stayed off; after the cold boot both hooks fired on a lid close (`armed: RTC wake in 1800 s`, lid open = `woken … before the alarm`). **Paid for in the trial:** a `systemctl poweroff` enqueued from inside the resume unit's own start job is REFUSED (`Transaction for poweroff.target/start is destructive`, 3 of 3, `--no-block` no help), so every power-off and re-suspend leaves through a `systemd-run` timer (`AccuracySec=100ms`: the default 1 min made a "5 s" timer 6-21 s). **Open:** whether a power-off with a cable in stays off, or ABL boots on the charger (a loop on a weak port); the PS port runs it by marker (6.74/6.77/6.78 too, 2026-10-21). **Sleep-quality lead:** in every held s2idle `qcom_stats` aosd/cxsd/ddr stayed at Count 0 while cluster0 entered `cluster-sleep-0` — the SoC never reaches its deep states (`sleep_probe.py` `soc` row) |
| **handing the wheel to the Engineer** — Pitlink (`docs/PITLINK_SPEC.md`; core ≥ 0.10.0) | Pitstop **TOOLS → Pitlink (Engineer link): on/off** · `/storage/.config/profile.d/095-etk-pitlink` · RPCS3.log `PITLINK` lines · host `tools/pitlink/pitlink.py --addr 169.254.170.2:47500 status` | applies at the NEXT game launch (profile.d) and survives a cold boot; no file = off; the footer reports the state read back from disk; a core without the feature ignores it; an etk.conf `RPCS3_ENV_FLAGS` `GTK_PITLINK*` (096, sourced later) overrides it; uninstall.sh removes it. Judged on the rig: HELLO_OK over USB-net, GT5P obeys X/d-pad/stick/pressure from HANDS, frames arrive, and Pitlink on does not move `perfect_pct` (dyno A/B, N≥3). **Paid for 2026-10-10:** an OS-layer pad (uinput → SDL, InputPlumber `SendEvent`) reached RPCS3's overlays but GT5P ignored every pressure-class button — the agent's hands belong at the cellPad boundary **No USB host (car8 over WiFi, 2026-10-24):** the core refuses `0.0.0.0` by design, so tunnel it: `ssh -f -N -L 47500:169.254.170.2:47500 etk-rig` then `pitlink.py --addr 127.0.0.1:47500 …`; launch with ES's own API over ssh (`curl -X POST --data-binary '<rom path>' http://127.0.0.1:1234/launch`, what the garage daemon calls). **Trap:** a `profile.d` edit does NOT reach a game launched by the already-running ES (its environment was built at boot) -- restart ES or reboot before judging an env change. **And read `core_map.tsv` before judging a new default core:** a per-title pin outranks the NEXT-BOOT BIND (car8 had all three titles pinned to 0.10.0; the GT6-mirror 0.10.1 trial needed the pin repointed) |
| **letting the Engineer hunt** — hunt grants (`docs/AUTONOMY_SPEC.md`) | `./hunt start GAME [HOURS]` / `status` / `stop` (the operator's front door over `tools/hunt/grant.sh issue` + `hunt.py`; `sudo` is the signature) · Pitstop **TOOLS → Autonomy (Engineer hunts): on/off** · `tools/hunt/hunt.py status --probe` (host + car view) · the ledger's `core=hunt:<name>` | default OFF and inert: Autonomy on alone changes nothing; a hunt acts on the car only while a signed grant names THIS car's USB serial and the title, unexpired by the car's own clock. Off stops put/pin at once and the next launch runs the pinned/certified core. The switch lives in `/storage/.config` (survives a cold boot); uninstall removes it, the rig grant and `emulators|drivers/hunt/`. Judged on the rig: with no grant or the switch off, `hunt_status` refuses and a launch reads the normal core token. **A hunt that kills the kernel (GT5, `tools/autopilot/gt5_trial.py`, a grant with `--panics N`)** ends at `blackbox/pon-<epoch>.txt` + the tripwire line `PON last reset = <class>` (the PMIC's own reset reason, read at every boot by `blackbox_d`): `SOC_RESET` = Linux asked for a cold reset (a reboot: car8 2026-10-11 `pon_reason=01`; a power-key boot reads `81` = COLD), `WARM` = a firmware warm reset (warm_reset=PS_HOLD: the GT5 death 2026-10-11 17:12, 11.4 s after a healthy sample under panic=30 -- Linux never panicked), `BROWNOUT`/`OVERTEMP`/`PMIC_WD` = the PMIC cut power, a hardware stop |
| **doubting the card itself** — TREADWEAR (odd stalls, "is it dying?") | `tools/card_doctor.py` verdict card + `state/card_doctor/<run>/report.md` + the `treadwear` table (a row per run per card) | the verdict names its evidence (errors · two-pass hash agreement · latency tail · write class); a read-only tier never claims write endurance; `scan`/`quick`/`write` need `sudo` and the OPERATOR runs them; a reader fault is ruled out with a known-good card in the same reader (`--baseline`, `treadwear --vs`); wear is a TREND per tyre, never one report |
| **moving a card to another car** — CARD TRANSPLANT (a car out of commission, its big card into the car that boots from its own card) | `tools/card_transplant.py plan` (no root) → `sudo … apply` (the OPERATOR) · `state/card_transplant/<run>/plan.md` + `apply.log` · the card's `/.etk_transplant.json` · then the recipient's cold boot + `tools/abl_slot.sh verify <car> --car carN` | both cards in the Air's two-slot reader, the recipient powered off from ES (its ext4 must be clean — `needs_recovery` refuses). The donor card becomes the recipient's boot card IN PLACE: p1 takes the recipient's `/flash` payload, labels follow the KERNEL's baked cmdline and change LAST; NOTHING is deleted (losers renamed into `/storage/parked-<donor>-<date>/`; the one opt-in exception is `--drop-verified-archives`) and NOTHING of the operator's leaves ES: the donor root's `roms/` is LIBRARY (merged into `games-internal/roms`, full-set archives unpacked + CRC32-verified), the plan prints what every move MOVES, a park holding game files is `⚠ NEEDS DECISION` (apply refuses until `--allow-park <path>`), and VERIFY runs a **library census** (every game name from both cards must be in `games-internal/roms`, or the labels stay); the source is mounted `ro,noload`; saves move as whole dirs (newest file wins), `etk/` is the recipient's (donor's parked whole: its ledger stays intact), `gamelist.xml` is the library's; an interrupted apply resumes the persisted plan. **Paid for 2026-10-23:** car8 dark (display module), car12 the driver — car8's 1 TB was a crash card (UFS boot, `SDGAMES`) whose root still held a June /storage and car8's games-external projects; car12 boots from its 256 GB card (`ROCKNIX`/`STORAGE`), so the 1 TB could not simply be swapped in. **Paid for again 2026-10-24:** v1 filed the donor root's `roms/` as storage furniture and parked it — 166 GB, ~1,980 games in 20 full-set archives (Genesis, Saturn, Dreamcast, GameCube…): nothing deleted, every Sega system gone from ES, and a verify that checked boot/saves/kit but never the game list passed it. Restored on car12 by unpack + CRC32. A byte that survived in a park dir is not a game the operator can play: judge the migration by the census. Harness `tools/test_card_transplant.py` (`--against 176bdad` fails 6) |
| **moving a game to another car** — TOW (car to car, no card pulls; a USB-C cable between two Flip 2s is the tow line) | `tools/tow.sh --from <donor> --to <recipient> [--plan] [--settings] ID|/storage/roms/path…` (pit wall TUI, `tools/tui.sh`) · `state/tow/<stamp>/tow.log` · the recipient's ES list (`curl 127.0.0.1:1234/systems/ps3/games` on the car) | a title ID tows what the game IS: `ps3/` files named `(ID)`, a `.psn` stub holding the ID, the files its `.m3u` names, `dev_hdd0/game/ID*` (update + install data), `home/*/savedata/ID*`, `custom_configs/config_ID.yml` — **and its ES settings**: a game's per-game ES settings live in `system.cfg` keyed on its LAUNCHER's file name (`ps3["Name.psn"].rocknix.mangohud.enabled=1`), not in its files, so until 2026-10-27 a towed game came up with MangoHud off until set in ES's advanced game settings; TOW now carries the donor's `ps3["<launcher>"].*` lines for each towed `.psn`/`.m3u`/`.ps3`, never over a key the recipient has (literal key compare: the `[ ] "` are regex metacharacters), and a launcher with no MangoHud key on either car gets it ON, as a PKG install or ISO onboarding writes it; `--settings` carries only that, for a game already towed (`--plan` counts); the donor is only READ (scratch in `/tmp`); every stream is md5'd in flight on BOTH ends and an image lands as `<name>.part`, renamed only on a match; data items must match the donor's file count; a collision on the recipient refuses (`--replace` to overwrite); the run ends by reloading ES and finding the game in the list (ES is never reloaded under a running game). **The line:** whichever car takes the USB host + power-source role enumerates the other's USB-net gadget (CDC-NCM, high speed) and POWERS it (~2.5 A out of its battery); TOW gives the host's `cdc_ncm` iface `169.254.170.250/32` plus a `/32` route to the peer, proves the route leaves by that iface, and removes both at the end; no cable = WiFi. **Measured 2026-10-25, car12 → car8:** line 31.8–35 MB/s (to /dev/null and to UFS), car-to-car WiFi 18.4 MB/s (same AP: every byte crosses the air twice) — but the RECIPIENT'S CARD sets the real rate: car8's worn SanDisk 256 GB (TREADWEAR seq write 12.7–16.3 MB/s) held GT5 (27 GB: 6.8 GB data in 9m13s, the 20.6 GB image in 31m26s, ~11–13 MB/s; both md5s matched, 31,372/31,372 files, ES listed it) — the line pays off into a healthy card (Lexar 42 MB/s). **Paid for in the trial:** (1) the host car kept its own dead `gadget` iface with a `169.254.170.x/16` address, so packets for the peer left by it: a "1 GiB at 17970 MB/s" send delivered 0 bytes — a stream with no recipient hash, or the empty-stream md5, is a FAIL, never a pass; (2) scratch on `/storage` of a UFS-booted car is the 6 GB SYSTEM partition — a 3 GB stream copy filled it (scratch now lives on the card, `/storage/roms/.tow`); (3) a sender that starts before the listener gets BusyBox `nc`'s `punt!` (all listeners come up first, TOW waits for them in `netstat`). Into car8 the Engineer runs it (lift, §1.1); into any other car, the operator. Harness `tools/test_tow.sh [--rig <host>]` (20/20 with `--rig` on car8 BusyBox 2026-10-25; 31/31 on car12 2026-10-27 with the ES-settings leg) (`--against 37cd0b169` fails; `--against fdd0a04fa` fails the ES-settings leg) |
| **picking the in-game HUD** — the HUD dash (G-INSTR / BASIC / LEAN / COMPACT) | Pitstop **TOOLS → HUD dash** · `etk_telemetry/hud_dash.txt` · in a game: the HUD itself (R1+L3 still moves/hides it) | applies at the NEXT game launch, no reinstall; a picked dash outranks `etk.conf`'s `ETK_HUD_MODE` (the default until one is picked, so a reinstall never undoes it); COMPACT = `config/MangoHud.compact.conf` + the LEAN body. LEAN fills the bar: `BATT icon|frametime graph|VK|60FPS 16.6ms|ETK|TEMP|ANTI-LOCK|VAULT|RAM bar %|LOAD bar X.X`, with 5-slot `»»»··` gauges (a slot per 20 % of RAM, per 2.0 of load). **Width law:** at font 44 the panel holds 43 ETK-field characters and the 44th clips (shot live on car12, 2026-11-01), so LEAN's growing field gives way (100+ new shaders drop their space, 1000+ read `1k+`, RAM caps at 99) and FULL, two characters wider, keeps no ms readout (`hud_apply.sh`). Verdict from the HUD on the panel, never from the file. Harness `tools/test_hud_dash.py` (`--against fdd0a04fa` fails every suite) |
| **seeing a car's screen from the pit wall** — ONBOARD (the onboard camera: a scrcpy-class live mirror, car → host over the Pitlink USB function; car8's substitute screen; `etk-dossiers/Onboard_LiveMirror_20261025.md`) | `./onboard` (window: PANEL = what the panel shows, the lobby cam; GAME = Pitlink EYES as an observer) · `./onboard --panel` (never touches the wheel) · `./onboard --wheel` (eyes on a headless car with no driver — holds the wheel, so quit it before a hunt) · `./onboard --snap OUT.png` · `--ring DIR` → `ring/{index.tsv,frames.bin,last.png,sheet.png,meta.json}` when the CAR dies (a link death the car's garage survives = a game exit, nothing written; frames JPEG; default `state/onboard/` kept to `--keep-mb` 3072) · rig `journalctl -u etk-pitlink-usb \| grep onboard` · install line `ONBOARD live mirror: on` + `VPU firmware armed … verify OK` | **the operator reads ES / Pitstop on the host** (lobby cam ~5 fps JPEG, `grim` on the car) and, with a game up, the game at the EYES rate; **while a game RUNS the lobby cam sends NOTHING and no `grim` runs on the car** (`ETK_ONBOARD_RUNNING_FPS=0` — the hunts own the silvers); a daemon with no open channel runs nothing; the iris H.264 encoder (`/dev/video1`) opens after every boot (`bin/etk_vpu_fw.sh verify`; unit `etk-vpu-fw`, STEP 6.86 — the OS ships the blob under the venus name, the 7.2 iris driver asks for `qcom/vpu/vpu20_p4.mbn`). **Paid for 2026-10-25 (car8, build day):** a black PANEL snap = ES's screensaver (a d-pad chord wakes it); after a long idle every `grim` blocked > 10 s until `swaymsg output DSI-1 power on` — the daemon now nudges and retries once; a PANEL END beside a streaming GAME re-flushed a 1 GB ring every 0.25 s until the review caught it (never flush on END); **2026-10-26:** every game relaunch is a link death too, and each wrote a ~600 MB zstd dump with no retention — 14 GB in two days, all relaunches/resets alike (now: car-alive verdict, JPEG, budget); PLNK v1 has no observer-only HELLO, so the viewer holds the wheel for a few ms every 5 s while nobody drives — start it after the hunt's driver, or `--panel`. **The dyno A/B (§8.8): the observer costs nothing measurable, and GT6's Apricot Hill load SoC-stopped car8 3/3 WITHOUT it and 0/3 WITH it** — a hunt lead (quiet-USB-bus idle state or a Pitlink server-thread race), never ONBOARD's fix; an observer-attached session is unattributable until the ledger carries an observer token |

> **THE RULE THIS TABLE EXISTS FOR: every loop ends at a SURFACE, and a change is not done
> until that surface shows it.**
>
> Paid for on 2026-08-10. The Turnip catalog was made cumulative in `install.sh`, in
> `gtk_stack.json`, in the PowerShell port and in the release assets — four places, all
> correct, all gated — and a freshly flashed card still offered a **one-entry chooser**. The
> image lane staged one driver, and nothing connected "cumulative catalog" to "the thing the
> operator looks at." A host install hid it completely, because STEP 6.5 fetches the catalog
> to the rig; only the card was crippled. Three image rebuilds in one release.
>
> **Verify the surface on the ARTIFACT, not the pipeline that fed it.**

*(This table is deliberately incomplete — it lists the loops known to have bitten. Add the
ones you find; a missing row is how the last gap got missed.)*

---

## 1. NON-NEGOTIABLES (every session, every modality)

### 1.1 BYTES-TO-ATOMS — always defer to the humans at the threshold (Law #9; canonical text)

The Engineer works in **bytes** — repo, analysis, staged candidate, gate output — cheap,
private, reversible. There are **exactly three moments where our bytes reach real atoms**,
and each one gets a **human**, not because the human reasons better about it, but because
a human is the only thing that can be accountable for the consequence (operator rationale,
2026-08-10):

- **Deploy** — `./install.sh`, `./uninstall.sh`, `windows_installer/etk-install.ps1`.
  *Why:* **the rig can be bricked** — a physical device the operator holds, already
  frankenbooted once by an unattended kernel write.
- **Mint** — `./forge.sh`, `tools/forge/lane_*.sh`, `tools/rocknix-bin/build_*.sh`, any
  build on `etk-cloud` or in a colima container. *Why:* it runs on **someone else's
  computer** and can **trigger an invoice. Money is atoms.**
- **Publish** — `gh release create|upload|edit|delete`, moving a tag, `git tag` on a release
  version (cutting the tag IS the release), any upload to a fetch path. *Why:* **our bytes
  land on other humans' machines** — unreviewed, unrecallable once fetched.
  ⚠️ **SCOPE — the PRODUCT, not the SOURCE (operator, 2026-08-10):** an ordinary development
  `git push` to public `origin/main` is normal and permitted as usual, governed by the trunk
  protocol (§1.6), not by this law. The threshold is what a user CONSUMES.

**The test for a tool that does not exist yet** — do not ask "is it on the list," ask:
could this brick hardware? could it spend someone's money or consume someone else's machine?
could it reach another human's computer? Any yes = threshold = hand it to the operator.
The incident that made this a class, not a list (2026-08-10): every document named only
`install.sh`; three-day-old `forge.sh` inherited nothing and was run three times — its own
header ("NEVER contacts the rig, NEVER publishes") misread as reassurance — before the
operator stopped it. **When unsure whether a command crosses into atoms: it does. Ask.**

**`--dry-run`, `--status`, `--check` are NOT exemptions** — `forge.sh --dry-run` opens ssh
to the build node in preflight; a dry run is a hand on the control. Read the source instead.

**THE HANDOFF IS PART OF THE LAW (operator-directed 2026-08-10).** Deferring means putting
the control **in the operator's hand ready to press** — not going quiet. Close every handoff
with the exact command in its own ```` ```bash ```` fenced block (ONE command, no `$`, no
output interleaved) — Claude.app renders a Run button on it, the operator fires it, and both
watch the TUI live. This is the pit wall: Driver's hand on the control, Engineer reading the
instruments. Say what the command does, what to watch, and what would falsify it. **A
handoff without a runnable prompt is an unfinished handoff.**

**Still allowed (the carve-out matters as much as the prohibition):** read-only `ssh` to rig
or build node; every host-side gate/analysis tool (`release_sanity.sh`, `tools/test_*.py`,
`etk_dyno.py`); staging artifacts; editing `etk.conf` knobs; `git` under the trunk protocol.
Preparing a bytes-to-atoms tool's inputs is the whole job — running it is not part of it.

**CAR8 LIFT ACCESS (operator, 2026-10-24) — the one standing exception.** car8 is the
headless test car: dead panel and touch, nobody can see or change Pitstop on it, out of
commission — **nothing on it to protect**. So the deploy threshold and the no-reboot rule do
not apply to car8, with no grant and no signing step: the Engineer runs `install.sh` /
`uninstall.sh` against car8, reboots and powers it, swaps kernels, DTBs, cores and Turnip
builds, flips any Pitstop or rig setting (Autonomy, hunt state, debug env), and mints for
car8 on the always-free node — to test any part of the stack, for any reason, without
handing it over. The guard (`tools/hunt/guard.py`, LIFT_HOSTS / LIFT_CAR) enforces the
scope: a remote command is lifted only when it reaches car8's pinned ssh names
(`etk-rig-usb`, `etk-rig`, `169.254.170.2`, `SM8250.local`; known_hosts holds car8's key, so
another car at that address fails the handshake), and the deploy and mint scripts run freely
only while `etk.conf` says `CAR="car8"` (install.sh's own car check refuses any other
unit). **Not lifted:** publish (other humans' machines), and anything aimed at car12, this
host or another machine. The one thing car8 can't do for itself is power-cycle a hard wedge.

**CAR8 STATUS (operator, 2026-10-31): unavailable until further notice.** This goes past the
dead panel above: car8 can't be used at all. Don't reach for it, and don't plan a test, hunt,
mint or first boot on it; car12 is the only live car. The lift rule stands for when the
operator brings car8 back, and only the operator lifts this status. `./hunt start` follows
`etk.conf` `CAR=`, so it hunts car12, and comes out supervised because car8 can't verify as the
reserve. The hunt grant rules below still apply there, and car12 has no lift access.

**HUNT GRANTS (operator, 2026-10-10; `docs/AUTONOMY_SPEC.md`).** Because etk-cloud is sized
inside the always-free tier (a mint costs no money) and the garage holds a reserve car (losing
the hunt car is survivable), the operator may, for an autonomous crash hunt, sign one grant
(`tools/hunt/grant.sh issue`, at their terminal, signed with `sudo`) that moves the human
moment from each mint and deploy to the grant itself: one game, one rig, bounded in hours (cap
12), the rpcs3 lane (turnip when granted), injection only into `hunt/` paths and the debug env,
R3 recovery only. **Publish, tags, reboots, kernel/image lanes, certified pins and
install/uninstall are never grantable.** Both facts are enforced, not assumed: `issue` refuses a
node outside the always-free shape, and `hunt.py mint` re-checks its fingerprint; an overnight
grant needs the reserve verified at issue, otherwise it is `--supervised`. Under a valid grant
the Engineer acts only through `tools/hunt/hunt.py` (every action validated and hash-chain
audited); without one, nothing here changes. Revocation: `grant.sh revoke`, Pitstop TOOLS →
Autonomy off, or expiry. **Panic budget (spec v0.7, operator 2026-10-11, GT5):** a grant may carry
`--panics N` (cap 6; default 0 = stop at the first panic). With N > 0 the hunt rides through
up to N kernel panics: the car's own `panic=30` reboots it (the Engineer still never reboots),
the trial harvests the dead boot and the next may launch; `hunt.py check --panic` refuses the
N+1th. A PMIC power cut (BROWNOUT/OVERTEMP/PMIC_WD) or a car dark > 10 min stops it at any
count. **The concept's approval is not a grant**: until `hunt.py status`
says VALID, every mint and deploy is the operator's, as above. The PreToolUse guard
`tools/hunt/guard.py` denies the Engineer the raw controls (forge, lanes, builds,
install/uninstall, release, tags, reboots) whether or not a grant exists.

### 1.2 Always-reboot gate
Every tune/config change must survive a COLD boot; reboot is the only honest validation.
`/storage` persists; nothing else does (`/dev/shm` and `/tmp` die every boot).

### 1.3 Use the kit — including skill automation; and HARNESS vs TOOLING
Prefer ETK tools (install/uninstall, Pitstop, `etk_telemetry`, `recovery.sh`) and the
**cockpit skill's own loops** over hand-rolled ssh surgery. Concrete miss (2026-06-18):
hand-rolled per-freeze grim grabs while `rocknix_spotter_loop.sh` — a purpose-built
crash-watch — sat unused. "Prefer the kit's tools" names the MECHANISM a change travels
through; it is never permission to run a bytes-to-atoms tool yourself (§1.1).
**HARNESS vs TOOLING (2026-07-10, operator-directed):** disposable on-rig state is licensed
for tuning **values** only. Any script that watches, measures, toggles, or captures is a
**tool** and enters through the kit from its first run — file in the repo, on install.sh's
push list, driven from an existing surface. A `/tmp` hand-push died to two cold boots and
was re-pushed three times before this became law. *If a temporary script is worth running
twice, it is a tool.*

### 1.4 Validate before integrate
Prove speculative tuning on a disposable on-rig harness, cold-booted, before touching
locked-down core (install.sh, daemons, ledger schema, the R3 panic path).

### 1.5 Never reboot the rig remotely; the operator runs install.sh — always
Claude prepares and hands off (§1.1). No `reboot`/`systemctl reboot` over ssh, no
host-driven power actions. When a cold boot is needed, ask the operator (on-device or the
DRIVER-tab REBOOT row) and wait. A mid-race install on 2026-07-05 cost the operator a
race's credits and its telemetry (guard: `49a0aa1`). Read-only ssh is always fine.

### 1.6 Git — TRUNK-BASED protocol (2026-06-30, operator-directed)
Work on `main`; no feature branches by default (parked branches are how the 0.5.0 chords
were lost). Commit+push to `origin/main` **pre-authorized** for operator-validated changes,
same session — done-bar = *pushed*, not committed. Origin receives out-of-band web edits →
`git fetch` + `rebase`, **never force-push**. `garage` (private) never pushes to `origin`.
Still ask before: force-push, anything touching `garage`, history rewrites, destructive ops.

### 1.7 Identity, legal, and the dossiers
Public artifacts under the **mercurious** pseudonym only; docs stay development/tuning-
focused (public history was legal-scrubbed — keep it that way). Live `etk.conf` holds a
real GitHub PAT — never republish it. `dossiers/` is a private, gitignored clone: cite
freely, never commit here; **citations are expected to dangle in public checkouts** — a
missing `dossiers/…` file is provenance, not a bug; never "restore" one into the repo.

### 1.8 Session start
`git status` scope-check first: uncommitted/untracked files may be parked experiments
(e.g. pad-movie B-fork). When the task and the diff diverge, ask which files are in scope.
The rig is **always ready** (USB-net `169.254.170.2` + WiFi `root@SM8250.local`) — don't
burn a call confirming reachability.

---

## 2. THE RIG MAP (mission, machine, machinery)

### 2.1 Mission, KPI, roles

**Mission:** specialize ONE SM8250 handheld (Retroid Pocket Flip 2) to run the PS3 Gran
Turismo series at race stability approaching console quality — RPCS3 + Mesa Turnip on
ROCKNIX, the **whole stack fair game**: kernel, driver, emulator, middleware, OS image
(`dossiers/MissionBrief.md`). Honest-outcome clause: if a ceiling is truly unmovable, the
deliverable is a reasoned account of SM8250 class limits. Current verdict: **silicon is not
the wall** — every crash class mapped to fixable software; the true adversary is
non-determinism, treated as an instrument-calibration problem.

**THE KPI — Fable's Challenge (operator-set 2026-07-04):** locked **60 FPS / 16.7 ms at
NATIVE 720p (res 100)**. Judged by **`perfect_pct`** (ledger col 29), never fps averages.
Resolution-lowering = cheating. The crash-net is the **tax** that makes racing for the KPI
free — not the mission. Per-title lock targets (never compare across titles): GT HD =
locked-60, frametime [15.5, 18.0] ms; GT5P family = locked-30, [31.0, 36.0] ms.

**Roles — Garage-to-Car:** Claude = **Engineer** (preps, arms, analyzes, builds); operator
= **Driver** (at the rig: reboots on-device, runs install.sh, presses R3, races, gives the
feel verdict). *Verdict from the operator's screen, mechanism from the log.*

**Client orientation (2026-07-03):** the kit has real users. Expertise ships **as defaults**
(anti-lock, flicker fix, golden dials — default-ON, kill-switchable); user surfaces get
plain language and fail-soft behavior ("it still plays"); jargon stays in dossiers and this
manual's A/B sections.

### 2.2 The machine and the owned stack

| Layer | What runs | Fork repo | Deploy key (etk.conf → install.sh) |
|---|---|---|---|
| Hardware | Retroid Pocket Flip 2 — SM8250: 4×A55 @1.80 + 3×A77 @2.42 + prime A77 @2.84, Adreno 650, 8 GB | — | — |
| OS | ROCKNIX **official 20260801** (read-only root, BusyBox, sway/foot, InputPlumber DS5 pad; kernel 7.1.2) | — | — |
| Kernel | **rocknix-gtk -0.3** (7.1.2 rebase) — `msm.context_keepalive` KGSL-parity + q6afe audio-probe-race fix | mercurious/rocknix-gtk | `KERNEL_IMAGE`/`KERNEL_CONTEXT_KEEPALIVE`/`KERNEL_DEPLOY_MODE` → STEP 6.4 |
| Driver | Mesa Turnip **gtk** — `TU_ETK_QUERY_SURVIVE` default-on | mercurious/etk-turnip-gtk | `TURNIP_SO` → STEP 6.5 |
| Emulator | **RPCS3 GTK Edition** — anti-lock nets + #11912 fix default-on | mercurious/etk-rpcs3-gtk | `RPCS3_APPIMAGE` (+`RPCS3_ENV_FLAGS`) → STEP 6.55/6.56 |
| Middleware | The ETK itself (Sentry, daemons, Pitstop, vault, telemetry) | mercurious/etk | `./install.sh` |

- The OS supplies substrate only; ETK **bind-mounts its own emulator and driver** over the
  stock squashfs binaries at boot (`etk-rpcs3.service`, `etk-turnip.service`) and boots its
  own kernel from a separate grub entry (`/flash/KERNEL.gtktest`; pristine
  `/flash/KERNEL.etk-stock` fallback always present). Stock is one grub pick or one
  `"stock"` knob away. **ROCKNIX 20261001+ (ROCKNIX-ABL, car12 first):** no grub — the kit
  owns the single slot `/flash/KERNEL` with a boot.img; stock is parked beside it and
  comes back via `uninstall.sh` or the card in a PC (§A.2 "ABL-era kernel deploy").
- **Doctrine: never build a distro's package inside the distro** — warm cross-build
  containers off-rig (§A.1). Every fork feature is a **runtime flag** (default-off, or
  default-on with `=0` kill-switch) so A/B needs no rebuild.
- Primary title: GT5P Spec III `NPEA00050`; actives: GT HD `NPEA90002`, GT5P US
  `NPUA80075`, + vaulted IDs. **Games arrive as `.pkg` or `.iso` — format is a first-class
  variable** (§B.3); validate fixes on both.

### 2.3 The ecosystem (how the pieces interlock)

**The Sentry** (`01-etk-sentry.sh`, generated by install.sh STEP 6, `etk.service`, 2 s
tick) is the state machine everything hangs off: seeds SHM at boot, pre-links the shader
vault, re-injects Pitstop into the boot-volatile Tools menu (**the active tripwire** — ROCKNIX
wipes `/storage/.config/modules/` asynchronously during boot, often *after* systemd units
have run, so persistence there is a polling re-inject, never a one-shot deploy), detects
ignition, resolves the game ID and **commits it to SHM before spawning workers** (race-proof
identity; 4 s settle after RUNNING), atomically resets `vault_new.txt` at ignition, `pkill`s
the workers on return to IDLE, and on shutdown fires the postmortem. At boot it synthesizes
**PANIC** ledger rows from an orphaned `session_anchor.txt` breadcrumb — kernel panics are
accounted for even though nothing survived them.

| Component | Role (state model) | Key I/O |
|---|---|---|
| `bin/vault_d.sh` | Shader accountant (spawned at ignition) | `vault_count`, `vault_new.txt`, `vault_size.txt` (2 s, atomic) |
| `bin/thermal_d.sh` | Thermal governor v14: RACE→PIT at 92 °C, auto-recover at 80 °C, no reboot; re-asserts GRID masks | `etk_mode.txt`, `thermal_stat`, `telemetry.log` |
| `bin/mango_bridge.sh` | The DDU: sole writer of `live_stat.txt`; GINSTR gauges + ANTI-LOCK gauge | MangoHud CSV in `$SHM/mangolog/`, dmesg survive counter |
| `bin/input_d.py` | The Shifter: pass-through evdev chords, **in-game only** (the Sentry spawns it only in RUNNING; ES owns the pad in menus), Sentry-watchdogged; **nothing may break the R3 path** (all side-file I/O fail-silent); never `EVIOCGRAB`s | chords → recovery.sh / hud_apply.sh / bog_profile.sh / CMD_QUEUE |
| `bin/recovery.sh` | Nuclear recovery (R3 chord + commander both call it): grim the frozen frame → kill emulator → flush SHM w/ preserve-list | `r3_pressed.txt`, `crash_shot.txt` |
| `bin/session_postmortem.sh` | Ledger writer on RUNNING→IDLE (<2 s budget): status ladder, dmesg windowing, FPS/KPI cols, archives | `sessions.tsv` row + `mango_logs/ audio_logs/ perf_logs/` |
| `bin/blackbox_d.py` | Panic flight recorder: pstore harvest + `/dev/kmsg` tail (1 s fsync, 8 MB × 12) | `etk_telemetry/blackbox/` |
| `bin/bog_profile.sh` | Chord-triggered perf sampler (§2.4) | `perf_samples/bog_<epoch>.*` |
| `bin/grid_apply.sh` | big.LITTLE affinity rungs off/A/B/C (§2.4) | `grid_mark` + `grid_marks.log` |
| `bin/etk_pitstop.py` | The native app (§A.3) | — |
| `scripts/commander.sh` | Remote pit-wall TUI (manual overrides, diagnostics): split-pane — top live telemetry, bottom raw ANSI-free forensic text for copy-paste into analysis | `etk_cmd_queue` |
| `scripts/probe.sh` | Crash-report dump; uses `strings` on anything from /storage or SHM (binary-flood shield) | — |
| `scripts/env.sh` | THE single source of env truth — all scripts `source` it, none redefine; exports absolute or `:-default` only (the env-bomb law: a self-appending PYTHONPATH re-sourced per tick hit E2BIG at ~1h45m, 2026-07-03) | sources `etk.conf`, profile `SM8250.sh` |

**Chord map** (input_d, in-game only; R1 = the mid-race modifier): `L1+R3` = RECOVERY
PANIC · `R1+L3` = HUD punchbox cycle · `L1` = screenshot (3-state mode) · `R1+DPAD-Down` =
bog profiler · `R1+DPAD-Up` = RSX frame capture · `SELECT+DPAD-Right/Left/Up` = vault
backup / HUD toggle / screenshot fallback.

**SHM map** (`/dev/shm/etk_shm/`, wiped every boot; daemons rebuild it instantly on start;
**never persist or "unify" these paths** — it is the IPC backbone): `active_id.txt`,
`etk_mode.txt`, `live_stat.txt`, `vault_count`, `vault_new.txt`, `vault_size.txt`,
`thermal_stat`, `etk_cmd_queue`, `session_start.txt`, `r3_pressed.txt`, `crash_shot.txt`,
`bog_sample`, `grid_mark`, `mangolog/`, `etk_install_lock`, `install_queue/`. Fork-side
channels: `/dev/shm/rpcs3_audio_stat`, `rpcs3_audio_log`, `rpcs3_perf_stat`,
`rpcs3_perf_log`.

**The attribution chain (the keystone):** Pitstop DRIVER tab APPLY → writes
`profile.d/097-etk-turnip-dials` AND `active_tune.txt` **atomically** → postmortem stamps
ledger `tune_tag` (col 15); POWER tab APPLY → `/storage/etk-power/profile` → `pwr` (col
22); config edits → `config_changes.tsv`. Every session is self-labeled with the exact tune
that produced it — this is what makes the ledger an experiment log instead of a diary.

**The ledger** — `etk_telemetry/sessions.tsv`, 31 append-only-trailing columns (**never
insert mid-row** — readers index positionally, so an inserted column silently shears every
prior row): `epoch duration_s build game_id status peak_load peak_ram_mb peak_temp avg_temp
crash_sig fence_at_crash shaders_harvested drain_pct thermal_overrides tune_tag crash_shot
fps_med fps_1low ft_p99_ms res_scale gpu_mhz pwr ft_jitter_ms gpu_fault_status
gpu_fault_fence_hex aud snd lock_pct perfect_pct rescues perf`. **`epoch` (col 1) is
stamped at session END** — a row covers `[epoch − duration_s, epoch]`; join samples/events
by that interval (bog metas carry `session_start=`), never by treating `epoch` as ignition
(the 2026-07-22 "identity misfire" dissolved under this rule). Status ladder: `PANIC` >
`RECOVERY:*` > `SURVIVED:*` (keepalive absorbed every hang — counts as clean) > `CLEAN` >
`ABORTED` (<60 s, excluded from all denominators). Host mirror under `state/etk_telemetry/`.

### 2.4 The mechanism catalog (what has been built, with its evidence)

- **The full-stack GTK Anti-Lock (the flagship).** A GPU wedge on stock ROCKNIX is a
  **dmesg-only soft-freeze** (a6xx fault → hangcheck → `rsx::thread` parks; no core, no
  fatal, state S). Ledger proof of the gap: 81% of 318 RECOVERY:Adreno rows had a kernel
  fault that never surfaced as `VK_ERROR_DEVICE_LOST`; all 318 needed a human R3. Four
  wedge classes, one net per layer: **#1** query park `00C5xxxx` → `TU_ETK_QUERY_SURVIVE`
  (driver); **#2** fence park `00E5xxxx` (dominant) → kernel `msm.context_keepalive` +
  `GTK_FENCE_FORCE_SIGNAL`; **#3** FIFO-desync rsx-death → `GTK_FIFO_RESYNC` (a watchdog
  can't ride the thread it guards); **#4** post-rescue guest-state deadlock → 
  `GTK_RSX_WATCHDOG` (fingerprint: mango CSV mtime freezes while live_stat stays fresh).
  All default-ON since v0.7.0 with `=0` kill-switches. Observability: `mango_bridge`
  counts dmesg `context_keepalive: surviving hang` deltas → HUD ANTI-LOCK gauge; postmortem
  writes `rescues` (col 30) and reclassifies `SURVIVED:*`. Evidence: N≥9 live bosses over
  two days; a 32-min GT5P run absorbed 13 rescues and finished; first fully-autonomous
  recovery 2026-07-05 (row 1783262636).
- **Attributable tuning: tune_tag + ETK Dyno.** `tools/etk_dyno.py` groups warm race
  sessions by (tune_tag, res, clk, pwr), scores by `perfect_pct`, with discipline in code:
  bake runs excluded, ABORTED dropped, **no verdicts at N<3**, medians never means. Born
  from the near-crowning of `TU_DEBUG=sysmem`; delivered the sddepth verdict (4–5×
  wedge-rate cut at equal fps, 2026-07-10) and the dial-era result (median duration +67%).
- **The shader vault + homologation.** Per-game vault (`vault/$CHIPSET/$ID/shaders`)
  live-symlinked over Mesa's cache, re-pointed by **atomic rename** (temp link + `mv -fT`) —
  the cache path is never missing; **never rsync the live cache — the symlink is the
  mechanism** (install.sh works around it). **The self-loop** (`<ID>/shaders/shaders` →
  itself; 06-21, then 08-31 and 09-27 *under* `ln -sfn`): whenever the old rm-then-`ln`
  re-point or the squatter fold left the path missing, RPCS3 bringing up Vulkan let Mesa
  `mkdir` a REAL cache dir there; `rm -f` can't remove a dir, so `ln -sfn` wrote
  `shaders -> <vault>` INSIDE it (`-n` guards a symlink, not a dir) and logged LINKED; the
  next fold's `rsync -a` carried the link into the vault, and the `--copy-links` PULL wrote
  it out on the host 40 levels deep (21.9 GB, 14 games). The tell: all 32 `.pre-etk`
  squatters on the rig held that stray link. Fixed 2026-09-30 (`9bbbeb4`): squatters are
  renamed aside, the link goes live, THEN they fold with symlinks stripped; LINKED only after
  read-back (else `CACHE LINK FAILED`); `etk_heal_vault_loops` at Sentry boot + STEP 2
  (`[HEAL]`/`[OK]` line); both vault syncs exclude `/*/shaders/shaders`. Harness
  `tools/test_vault_link.sh` (host + `--rig`; `--against 38f27e1` must fail). A new
  squatter is `.pre-etk.<epoch>.<try>`. Staleness keys on the **Mesa VERSION-string
  fingerprint** (`vault/.last_mesa.hash`); `vault_sweep.sh` prunes dead-epoch files (first
  run reclaimed 174,954 files / 1.2 GB). Stage III lifts Mesa's silent 1 GB LRU cap to 10 G.
  Sharing gates on a **homologation hash** (sha256 of the live driver's first 64 KB);
  bundles are pure data.
- **The #11912 road-flicker fix (`GTK_REMAP0_ONE`).** 5-year-open upstream RPCS3 bug,
  root-caused headlessly from 2023 RenderDoc captures: dim frames park the shadow sampler
  on a 1×1 texture with zeroed `TEXTURE_CONTROL1` → remap force-ZERO → black roads; the
  fork decodes remap 0x00 as ONE×4. Field-validated on four platforms. Operator's PS3
  hwtest: the console renders black too — so this is a **patch-not-fix**, default-ON; root
  cause reopened at the constants/shader layer. Upstream lane: psl1ght hardware test.
  **Upstream closed #11912 on 2026-09-30 (PR #19653, a stale cached texture view); our
  patch is not yet resolved against it — TODO in §A.4 Upstream lanes.**
- **Kernel-root fixes over workarounds (the audio precedent).** The SM8250 ~1-in-4
  silent-boot coin flip (q6afe clock-vote error never woke the waiter; every LPASS device
  parked in `devices_deferred` forever) was bridged by a userspace watchdog, then **fixed
  in the kernel** (Patch #2 `q6afe-vote-probe-race`: in-place retry, 250 ms/15 s bound) —
  and the watchdog was actively **retired** (STEP 6.57 tears it down). The template:
  workaround → root fix → tear the workaround down. Emergency revive on a pre-fix kernel:
  `echo 3370000.codec > /sys/bus/platform/drivers_probe` (validated live, N=1).
- **The Flip 2 microphones (2026-09-29, ollamadreno retro-voice work).** Both mics were
  "broken" on ROCKNIX, for two different reasons. **Headset jack:** the hardware path was
  fine all along — every capture PCM on this card is the q6 bit-exact passthrough with a
  backend FIXED at S16/48k/2ch, PipeWire opened it at S24, and the capture was white noise
  (same route: S24 −17.7 dBFS garbage, S16 a clean −67 dBFS floor). Fix: WirePlumber
  capture S16 pin (STEP 6.75, `ETK_CAPTURE_S16`). **Built-in mic:** a WCD938x DMIC (data
  slot 3 on the DMIC3/4 clock pair, MIC BIAS3 — the AYN Thor's wiring) that the stock DT
  never powers (mainline gives WCD DMIC ADCs no DAPM source). Found by a DT hunt on a
  one-shot grub entry (1 kHz loopback 86 dB above neighbours on slot 3 only; the no-bias
  path dead at −57 dBFS; speech ASR-transcribed word-exact). Fix, no kernel change: a
  card-level `"Internal Mic"` widget + `DMIC4 ← Internal Mic`, `DMIC4 ← MIC BIAS3` —
  `bin/etk_dtb_mic.py` splices exactly those two `/sound` properties into the OS's own
  stock DTB (no dtc: decompiling this DTB turns vreg_l11c's `<0x324b00>` into `"\02K"`,
  which recompiles WRONG), refusing anything it is not sure of (byte-identical no-op
  round-trip, node-for-node post-verify). STEP 6.4 boots the kit slot
  `/boot/grub/etk-flip2.dtb` from the GTK UFS entries only when it verifies; osguard Phase B
  keeps the slot coherent across OS updates (re-derive, or stock bytes, never a missing
  devicetree — grub does not abort an entry on a failed `devicetree`). The UCM half (STEP
  6.76) binds an overlay HiFi-RP.conf with an "Internal Microphone" device (conflicts with
  Headset; the jack wins when plugged) at boot, gated on the booted DT's widget and the
  stock file's sha. Kill-switch `ETK_INTERNAL_MIC=0`. Harnesses: `tools/test_dtb_mic.py`,
  `test_dtb_slot.sh`, `test_ucm_bind.sh`, `test_osguard.sh` scenarios 8–13 (host + rig
  BusyBox). Not yet on the flashable card (image lane) or the PowerShell port (no 6.4).
- **USB-C VBUS — the kit DTB's second delta (2026-09-30).** Symptom: no picture from a
  USB-C→HDMI adapter on every 0.5.x kernel. Mechanism: mainline 7.2 moved the PM8150B VBUS
  supply from the Type-C block (`vdd-vbus-supply`, `pm8150b.dtsi`) to the connector
  (`vbus-supply`, `b5817fa4026c`) and the driver now reads the connector first
  (`506927b6bf29`) — but only in-tree boards got the property; the ROCKNIX 20260901 Flip 2
  DT has neither, and the fallback `devm_regulator_get("vdd-vbus")` hands out a DUMMY
  regulator. Signature: boot `supply vdd-vbus not found, using dummy regulator`; per plug
  `vbus vsafe5v fail`, tcpm `SRC_SEND_CAPABILITIES` TX status 2 (no GoodCRC — the adapter
  is unpowered), partner `supports_usb_power_delivery=no`, zero partner alt-modes,
  `usb_vbus state=disabled users=0`. Fix: `etk_dtb_mic.py` splices `vbus-supply =
  <&pm8150b_vbus>` after `self-powered` (= ROCKNIX `1dc63e1531`), standing down when the
  stock DT wires VBUS either way; not behind the mic knob (`--no-mic` still carries it).
  Operator-validated by cold boot (DTB `4c968bf8…` — the golden check in
  `test_dtb_mic.py`). Also blocks OTG for any bus-powered USB device.
- **ONBOARD (2026-10-25) — the car's screen on the pit wall.** Two sources, one window (`./onboard`, `tools/onboard/`):
  GAME = Pitlink EYES frames as a PLNK observer (flip-stamped, 640×360@30, the fork's async tap); PANEL = a `grim`
  JPEG per frame of `DSI-1` (ES, Pitstop, RPCS3's own screens, toasts) captured by `bin/onboard_cap.sh` under the
  Pitlink USB daemon's `onboard` channel (ONBD v1: `<4sBBBBHHIQ` + `<I`; INFO/FRAME/CTRL/END; the car is latest-wins,
  back-pressure waits for the USB queue to drain, so the lobby cam yields to a streaming Pitlink session). A 60 s host-
  side ring flushes on link death — the record of a death the car's own log loses (a WARM reset zero-fills RPCS3.log's
  last ~30 s); it caught GT6's attract-demo SoC stop at 13:20 the day it was built. The hardware encoder for P2
  (screencopy + H.264 at ~1 MB/s, 1080p30) is live: `/dev/video1` encodes NV12 → H.264/HEVC in 0.06 s per 60 frames
  once `etk-vpu-fw` feeds it the venus blob under the iris name (input height aligned to 32; the stream comes out at
  the padded size). Built in one day by three Opus builders + an Opus reviewer off a §8 brief with a normative wire
  table, exclusive file ownership and tests that fail on the old tree; the review's one HIGH (the END flush storm)
  never reached a rig. Laws: observer-only on PLNK (no PAUSE/STEP ever — a PAUSE > 30 s is killed by anti-lock stage
  2); never touches `output_monitor`, DP-1 or `input_d`; PANEL off while RUNNING by default.
- **ES focus guard (`dpmirror_d`, 2026-09-30).** ROCKNIX's `for_window [app_id=
  "emulationstation"] move output DP-1` leaves the seat focus on the bare workspace when ES
  maps while DP is connected; SDL drops pad events for an unfocused window
  (`SDL_JOYSTICK_ALLOW_BACKGROUND_EVENTS` unset) — pad "dead" while evdev flows. Hit live
  when the plug's DP bring-up flapped DP-1 + tore down the USB root hubs → InputPlumber
  tripwire → pad-heal → essway restart with DP back. Guard (per reconcile, DP connected,
  no game): ES + wl-mirror the only windows and focus on nothing/the mirror → focus ES.
  Knob `ETK_DP_ESFOCUS` (live, default 1). Harness `tools/test_dpmirror_focus.sh`.
- **The bog profiler.** `R1+DPAD-Down` mid-race → `perf record -F 199 -g` for
  `BOG_PROFILE_SECS` (default 30), **symbolized AT CAPTURE TIME** — the AppImage dwarfs
  mount dies with the session, so a later `perf script` resolves nothing. Meta sidecar
  self-labels with `fps_end`. One 33 K-sample capture (2026-07-10) named two pure-waste
  thieves: pad-poll at 1 kHz ≈ 8% of all cycles (→ Pad Poll Interval dial, golden 4000 µs)
  and the ZCULL query poll ≈ 5% (→ Relaxed ZCULL fields) — ~a full core reclaimed.
- **GRID mode (big.LITTLE affinity).** POWER-tab rung → `grid_apply.sh` pins by
  comm-prefix (rsx→prime, PPU/SPU→golds, cellAudio→silvers); thermal_d re-asserts every
  60 s; attribution rides `pwr=race+gB`. Honest split verdict: on GT5P pack it cut
  contention but moved fps not at all (banked: "contention is INSIDE RPCS3"); on GT HD
  Eiger it relieved the serialized rsx chain (min-fps 25→39). Standing: GRID-B for GT HD,
  off for GT5P.
- **The Panic Black Box.** `/dev/kmsg` flight recorder fsync'd ≤1 s behind, `panic=10` on
  all grub lines, Sentry orphan-detection synthesizes the PANIC row. Diagnosis = lead-up
  kmsg + PANIC rows + deterministic narrowing, not backtraces (ramoops falsified — §F).
- **The DDU HUD (G-INSTR).** MangoHud custom-text as a racing Driver Data Unit; sole
  writer `mango_bridge.sh`, atomic tmp+mv, raw string (no config keys inside
  `live_stat.txt`). **Format strict-lock:** dense, space-trimmed, punctuation-as-gauge —
  no decorative bloat. Mode-switched bodies (`ETK_HUD_MODE`): BASIC =
  `TEMP|LOAD|RAM%|shaders`; LEAN = `TEMP|shaders` (BASIC minus LOAD+RAM); GINSTR = `TEMP|JITTER|SLIP|shaders` with animated fixed-width
  5-slot gauges (0.5 s refresh) + the persistent ANTI-LOCK gauge (idle `·×NN·` per-session
  rescue count; alert `·«!»·` ~8 s). **GLYPH LAW: Latin-1 ONLY** (`·`=B7 `×`=D7 `«`=AB
  `»`=BB) — anything beyond renders as tofu on the rig font (proven on-rig 2026-07-06).
  Companion instruments: `lock_pct`/`perfect_pct` KPI cols; fork perfstat channel → col 31
  (MangoHud-independent, closes the "HUD off = ledger blind" gap).
  **The HUD dash (2026-10-27):** the body is picked on the rig in Pitstop TOOLS → HUD dash
  (`etk_telemetry/hud_dash.txt`, read live by `env.sh`; absent = `etk.conf`'s `ETK_HUD_MODE`)
  among G-INSTR / BASIC / LEAN / **COMPACT** — the LEAN body in MangoHud's compact view
  (`config/MangoHud.compact.conf`: `hud_compact`, battery icon + % + watts, GPU load + core
  clock, RAM; `hud_apply.sh` builds top/bottom/off from it). Every ETK dash carries MangoHud's
  own `battery_icon` (autogamer's look: an icon-font glyph, so outside the glyph law, which
  governs `live_stat.txt`) and keeps the control socket, the ETK field and the per-frame CSV
  the ledger's fps columns read.
- **ps3lift / ps3probe / gdb_rig** (PRIVATE, `~/ps3lift/`, never pushed):
  question-scoped PS3 guest-code analysis; `ps3probe.py NPEA00050 --lens flip` decodes
  firmware-import call sites lift-free; `gdb_rig.sh` breaks on guest PPC addresses via
  RPCS3's gdb stub.

---

## A. BUILDING THE KIT (forging, deploying, UI, roadmap)

### A.1 Forging the binaries (the build fleet + the forge)

#### WHERE A CHANGE MUST LAND — read this FIRST (2026-08-11, after a patch landed one layer too low)

Every lane builds from a **canonical committed input**, not from whatever tree you just
edited — each lane's fingerprint hashes exactly that input, so a change in the wrong layer
produces `SKIP … fresh`, *correctly*. (The 2026-08-11 case: an RPCS3 net applied to the
node's `~/rpcs3` working tree; the lane does `reset --hard` + re-applies the committed
patch, so the edit was invisible AND would have been wiped.)

| Lane | Canonical input (what the build actually uses) | Land your change HERE | Edits that are INVISIBLE/wiped |
|---|---|---|---|
| `rpcs3` | pinned base (`FORGE_RPCS3_BASE`) + **newest `patches/*-dev.patch` in the host's `~/etk-rpcs3-gtk` checkout** (lane resets hard, then applies it) | a new **cumulative** `*-dev.patch` (version-only name, §C.4), committed+pushed to the fork; generate as `git diff` from a node tree at base+patches, reverse-check it | node `~/rpcs3` working tree |
| `turnip` | prepared `/work/mesa-<V>` trees in the node's container (base tag + fork patches as commits; `tu_etk_gears.h` is the generation tripwire) | fork patches via `prepare-fork-branch` into each `mesa-<V>` tree; bump `FORGE_TURNIP_VERS`/`GTKVER` | ad-hoc container edits outside the prepared trees |
| `kernel` | node `~/rocknix-gtk` checkout at its tip (`build_712.sh`, KCC=gcc-15 enforced) | commit+push to rocknix-gtk, pull on node | — (but never re-run over a validated kernel) |
| `chiaki`/`wlmirror` | **pinned refs** in the fork repos (recipes live in the forks; cloud builds published commits only) | fork commit, then bump the pin the stager passes | unpushed fork commits |
| `image` | `config/gtk_stack.json` pins + the node's `~/etk` checkout at `APP_VERSION`+`HEAD` + `TURNIP_CATALOG` | the manifest + the five-places catalog table (§C.4); push etk `main` and pull the node | a stale node kit (now refused, not silently baked) |

**The test before any forge handoff:** name the lane's canonical input and confirm your
change is IN it (committed, pushed, pulled where the lane reads it). If the answer involves
the phrase "working tree", it isn't landed. A `SKIP … fresh` after a change you believe you
made is this table telling you it never saw the change.

#### The fleet

**Two build hosts, one rule: the rig is only ever reached from the LAN-local Mac.** The
cloud node builds; the Mac stages and relays; the rig never faces the internet.

| Node | Spec | Owns | Reached by |
|---|---|---|---|
| **The host** (M1 Max, 64 GB; it replaced the M1 MacBook Air, now retired) | **Asahi Linux (Fedora aarch64), 16K pages**; macOS boot retained (the Lima `etk-local` VM lives there) | staging, `install.sh` handoff, **all rig contact**, quick warm rebuilds; **native card work**: `dd` etches the card directly (runbook §6, no Etcher) and the card's own partitions (`ROCKNIX-GTK` vfat / `GTKSTOR` ext4) mount natively — direct ROM management, no Samba/ssh detour. Card out of the rig only; hand-manage `roms/` content, never `etk_telemetry/` or the RPCS3 config trees | local |
| **etk-cloud** (Oracle Always-Free Ampere A1) | 4 cores / 23 GB / 145 GB, Ubuntu 24.04 aarch64, native docker | long/heavy builds — toolchain images, clean rebuilds, sanitizer builds | `ssh etk-cloud` (alias in `~/.ssh/config`; IP is **reserved/static** since 2026-08-30 — survives stop/start, no console re-read) |
| **etk-local** (Lima VM on the daily-driver M1 Max, macOS; added 2026-10-30) | 8 cores / 32 GB / 150 GB sparse, Ubuntu 24.04 aarch64, 4K pages, docker on the VM's own ext4 | the same lanes, no cloud in the loop | `ssh etk-local` (loopback alias, port 60022); `tools/forge/local_node.sh up\|down\|status` |
| **etk-local, Linux shape** (the same M1 Max booted into Asahi Fedora; added 2026-10-31) | the host itself: 10 cores / 62 GB / btrfs (case-sensitive), **16K pages**, SELinux enforcing, rootless podman 5.x behind `~/.local/bin/docker` (a shim that execs podman) | the kernel lane first (`rocknix-gtk-kernel-sid` in this user's podman storage, gcc-15 + gcc-16); the rpcs3/turnip images only by `seed` from etk-cloud | `ssh etk-local` (loopback alias to 127.0.0.1 as this user, port 22, own key in own `authorized_keys`, `loginctl enable-linger`); the same `tools/forge/local_node.sh up\|down\|status` picks the shape by `uname` |

**The local node, Linux shape (2026-10-31).** Under Asahi there is no Virtualization.framework and
no docker, so `etk-local` is this host: the forge only ever sees an ssh alias and docker verbs, and
both are satisfied by a loopback alias (`Host etk-local` → 127.0.0.1, this user, this user's own key
in its `authorized_keys`) and a two-line `docker` shim over rootless podman. `local_node.sh up`
writes all of it and enables lingering so containers outlive the ssh session; `status` reports the
shape, the shim, the alias, the kernel container and its compilers. Differences a lane can feel: the
host runs **16K pages** (fine for gcc and a kernel build; an rpcs3/LLVM image built here would be
untested on it), SELinux is enforcing (the container recipe labels its `/work` bind mount `:z`), and
the paths are `$HOME`, not `/home/ubuntu` (`provision_node.sh` spells the node's GT as `$HOME/gt72`).
Fill the kernel container with `rocknix-gtk scripts/provision-build-container.sh` run locally (no
`ETK_BUILD_HOST`), place the ground truth in `~/gt72`, stage with `stage_72.sh`, and mint with
`./forge.sh --local kernel` — a mint, the operator's, as everywhere. The macOS shape below is
unchanged and still the one `seed` was proven on.

**The local node (2026-10-30).** `etk-local` is an etk-cloud twin on purpose: same OS, arch, user
(`ubuntu`) and home, reached only through its ssh alias, so forge.sh, the lanes and
provision_node.sh run unchanged (`./forge.sh --local`, or `FORGE_HOST=etk-local`; `etk.conf`'s
`FORGE_HOST` stays etk-cloud, which hunts require). No host mounts: this Mac's APFS is
case-insensitive and the colima-virtiofs trap class stays closed. It REPLACES the old `--local`
(bash on the Mac + colima, unmaintained since the host moved to Asahi). The template is
`tools/forge/etk-local.lima.yaml`. **Fill it by cloning, not rebuilding:** `checkouts seed inputs`
moves the rpcs3 image and the turnip/kernel containers from etk-cloud, so both nodes hold the same
compiler bytes; a fresh `containers` rides sid's gcc-15 of the day (unvalidated, below), and
`groundtruth` does not produce the ABL-era staging at all (that staging was built by hand on the
node). Never run `containers` over a seeded node: its `apt-get install` upgrades gcc-15 in place.
A local mint never takes a pinned name: the node has no fingerprint history to SKIP on, so
`--local kernel` would otherwise replace the certified kernel with same-named, different bytes.
Don't split an A/B's arms across the two nodes. **Not host-tuned:** the mint path passes
`USE_NATIVE_INSTRUCTIONS=OFF` and an explicit `armv8.2-a+dotprod+fp16`, so an M1 cannot leak
features the SM8250 lacks. By the letter of §1.1 a build here is still a mint: the operator runs
it (bringing the empty VM up is not a build). **Turnip lane PROVEN 2026-10-30** (first local mint,
run 20261030-183558): 26.2.3 from the seeded tree vs etk-cloud's own `26.2.3_gtk_0.8`, same tree,
same container, same `git-781275e482`: 10,758 of 10,766 symbols identical in name and size; the 8
that differ are all `snippet__instruction_N` (+5 vs +6 erratum 843419 stubs follow). Mechanism, and
part of why Mesa is "not byte-reproducible": `src/compiler/isaspec/encode.py` walks a hash-ordered
collection, so `encode.h` changes with `PYTHONHASHSEED` (seeds 1/2/3 and the real build all differ,
yet sort to the same lines: reordering only). rpcs3, kernel, image and chiaki/wl-mirror have not
built on this node yet.

**IP no longer drifts (2026-08-30).** etk-cloud's public address used to be an
Oracle *ephemeral* IP: it was reassigned on every stop/start, so `ssh etk-cloud`
would silently point at nothing and the operator had to re-read the address from
the OCI console. It is now an Oracle **reserved** IP, so it persists across
stop/start and the alias stays valid. Nothing in this manual needs the literal
address — always go through the `etk-cloud` alias. (Address, OCIDs and the
swap procedure live in the private dossiers repo, not here.)

Caveat if the instance is ever rebuilt: a reserved IP must be re-attached to the
new instance, and an unattached reservation can bill — delete it with the
instance if the node is retired for good.

**Rebuilt 2026-10-04 — `tools/forge/provision_node.sh` is the recipe.** The trial
lapsed before the PAYG conversion landed and Oracle destroyed the instance (now
PAYG; the A1 4/24 shape stays inside Always-Free). The audit of a fresh box
found the 2026-08-05 lesson recurred one layer down: the turnip `/work/mesa-<V>`
trees, the `etk-imgtool` container, the kernel 7.2 ground truth, the base img
and the image `seed_config` existed ONLY on the dead node. The tool rebuilds all
of it, phase by phase (`checkouts containers inputs groundtruth trees toolchain`,
or `all`); its default `check` is read-only and is the surface — a lane is ready
when its row reads READY. Three facts it encodes: (1) the kernel ground truth is
NOT the public image's (found 2026-10-05). The rig was migrated to the 20260827
nightly and kept that build's KERNEL (`ea10fd21…` md5) under the 20260901 SYSTEM;
every certified GTK kernel — `20260901-0.5` and `-0.5.1` included — embeds THAT
kernel's initramfs (`b1a45ea0…`, built 08-27), not the official release's
(`b986ecda…`; same 67 files, busybox/avfsd rebuilt). Config is identical. The
nightly is gone from ROCKNIX's retention, so the rig's `/flash/KERNEL.etk-stock`,
pulled once to `~/rocknix-gtk/groundtruth/KERNEL.rig-stock-20260901`, is the
source; the public image still supplies the firmware. The `groundtruth` phase GATES
on "staged initramfs == what the certified kernel embeds", and `check` shows it;
**Validated 2026-10-05:** an in-container `build_72.sh` on the rebuilt node gave the
certified 0.5's exact size (59,726,336 B), 269 modules, its embedded initramfs
(`b1a45ea0…`) and a config drift identical line-for-line to the 09-01 mint — except
gcc-15 **15.3.0-4** vs the certified **15.3.0-2** (sid moved; binutils 2.47 both). Per the
toolchain law that combination is unvalidated: a kernel minted here is cold-boot gated;
pin 15.3.0-2 from snapshot.debian.org for strict parity. Turnip minted green the same
day (symbol-identical modulo toolchain padding — see the Mesa note above);
(2) the card's seed is
no longer an input: since 0.11.0 the image lane renders it on the node from the
checkout's install.sh (`gen_seed.sh`; the old gitignored `seed_config` snapshot is
retired); (3) the baked binaries are pushed
from the host, never re-minted on the node (not byte-reproducible; the image lane
refuses them). Running any phase but `check` is MINT (§1.1) — operator runs it.
**After a rebuild, `./forge.sh --status` lies:** its fingerprints are host-side and
the kernel/image lanes can SKIP "fresh" against an empty node. Prove the image
lane with `--force`; NEVER the kernel lane at the certified name (it would replace
the cold-boot-validated kernel) — build it in-container and compare, or mint a new
`FORGE_KERNEL_VER`.

Why it exists (2026-08-05): the LLVM-22 toolchain image took ~30 h across two failed
attempts on the M1 MacBook Air, the host of the day (ENOSPC, memory overload), and built unattended on etk-cloud first try.
Native docker also removes the colima-virtiofs trap class. All six lanes validated
end-to-end 2026-08-05 (chiaki + wl-mirror byte-identical; kernel exact shipped size, same
237 modules; Turnip within 296 B — **Mesa builds are not byte-reproducible across hosts:
don't split an A/B's arms across boxes**). **Judge a cross-host Turnip by SYMBOLS, not file
size** (2026-10-05, first mint on the rebuilt node): +65,728 B vs the 09-28 build of the
same series was 7.7 KB of inter-function `.text` padding crossing ONE 64 KiB
`align 0x10000` segment boundary (+65,536 B of file padding); `nm -S` showed ~15 symbols
differing by ~4 B. Diff `size -A` + `nm -S --defined-only`; a real source change shows as
grown functions, not as padding. The audit's real finding: four lanes' recipes
had lived only on the laptop (one `docker rm` from gone) — all now in git and installed by
provisioning scripts. Lanes: **rpcs3** (`etk-rpcs3-jammy-aarch64:llvm22`, `~/rpcs3`) ·
**turnip** (`~/etk-turnip-gtk` + `turnip-rocknix` container) · **kernel** (`~/rocknix-gtk`
+ `rocknix-gtk-kernel-sid`) · **image** (`etk-imgtool`, unprivileged mtools/mke2fs; base
img fetched sha-verified on the node) · **chiaki** / **wl-mirror** (the fork model:
recipes live IN the forks, base pinned by digest, cloud builds published commits only —
byte-identical parity proven) · **aPS3e APK** (`aps3e-ndk`, recipe in the fork's
`cloud-forge` branch; the Mac's `aps3e-build.sparseimage` is RETIRED — a second compiler
in the fleet; **trap:** aPS3e work spans branches with no canonical integration branch —
`git cherry HEAD origin/<branch>` before building; 2026-08-07 shipped without the flicker
fix off a wrong tip, caught only by the operator at the Daytona start line).

**TOOLCHAIN PARITY IS NOT AUTOMATIC — pin it.** On 2026-08-05 the host and etk-cloud held
different images behind the same `ubuntu:24.04` tag, and sid's default gcc had moved to 16
while every validated kernel was gcc-15 (**gcc-14 and gcc-16 kernels black-screen
pre-userspace; failure is silent** — clean build, clean verify) — `build_stock.sh`
defaults `KCC=gcc-15`. Chiaki pins its base by digest and gates on the NEEDED manifest (an
ffmpeg-7 noble emits an undeployable `libavcodec.so.61`).

**Artifact flow:** build on etk-cloud → stream to the host → the host stages per §A.2 → operator
runs `install.sh`. Only what a build needs goes up; game dumps and rig-derived assets stay
home.

#### The forge (`forge.sh`) — the conductor

**⚠️ THE OPERATOR RUNS IT. ALWAYS** (the "mint" threshold, §1.1; `--dry-run` opens ssh in
preflight and is not a loophole; its header "NEVER contacts the rig / NEVER publishes"
describes its contract toward the rig, not its safety for Claude — misread exactly that way
on 2026-08-10). Claude prepares: stage inputs, set `FORGE_*` knobs in `etk.conf`, reconcile
pins with `config/gtk_stack.json`, run host-side gates, write the handoff with the runnable
command. Never edit forge.sh mid-run.

A conductor, not a second install.sh: lane logic lives in the fork repos and
`tools/forge/lane_*.sh`; forge sequences, polls, verifies, stages. Heavy builds run
DETACHED on the node (`setsid nohup` + rc marker) — a dropped ssh can't kill a build, and
re-running **reattaches** rather than restarts.

| Lane | Builds | ~Time | Its own gates |
|---|---|---|---|
| `rpcs3` | the emulator AppImage | 25 m | `rpcs3_perf_stat` marker + VERIFY (loads without system ffmpeg) |
| `turnip` | one `.so` per `MESA_VER` | 5 m ea | unstripped + `ETK-GTK` version-string |
| `kernel` | the GTK kernel | 15 m | config-drift diff SURFACED; **cold-boot gated** (rocknix-gtk BUILDING.md §7) — a cloud kernel is unvalidated until the operator boots it |
| `chiaki` / `wlmirror` | rig-native helpers | 2 m | delegate to the proven stagers; byte-identical rebuilds must not churn `.buildinfo` |
| `image` | the flashable SD card | 40 m | **LAST**; input shas + node-kit version + labels + baked-kernel hash |

Use cases: middleware-only release (the common 0.8.x case) = `./forge.sh image` · driver
A/B = set `FORGE_TURNIP_VERS`, `./forge.sh turnip` (the image lane reads `gtk_stack.json`,
not this knob, so an experiment can't ship by accident) · after a failed lane just re-run
(fresh lanes skip; a `WORK` row means reattach) · check state with `./forge.sh --status`
(no ssh) · node down = `--local` (etk-local, above) · **never re-run the kernel lane over a
cold-boot-validated kernel** — it would replace it with a same-named, different-sha,
unvalidated binary.

**Freshness is a fingerprint, and it is only as good as what it hashes.** A lane cannot
notice an input its fingerprint does not include. The four image-lane defects (all
2026-08-10, all the same shape — *a name or a path looked right and nothing hashed the
content*): (1) node-side artifact drift → inputs now sha-verified against `gtk_stack.json`;
(2) a verify that printed OK without running (`strings` absent + `set -e` only sees a
pipeline's last element) → the baked kernel is read back out of the FAT partition and
**hashed**; (3) the middleware travelled by git ungated → a 0.8.5 cut etched a 0.8.4 card;
the lane now asserts node `APP_VERSION`+`HEAD` match the cut; (4) the fingerprint hid the
repair → corrective rebuild skipped as fresh; `kit=` term added. **The standing lesson:
verify what the card CONTAINS, not what the build was TOLD.**

Reading a run: `state/forge/status.tsv` (`lane state pct runid note`); logs in
`state/forge/logs/<runid>/`. **Hunt mints** (`forge.sh --hunt <id>`, started only by
`tools/hunt/hunt.py mint` under a valid hunt grant, §1.1) keep their own status/logs under
`state/hunt/<id>/forge/`, build in the node worktree `~/rpcs3-hunt`, and stage to
`emulators/hunt/`. They never touch the certified tree, the catalog or `release_sanity`, and
never run beside a certified build (`docs/AUTONOMY_SPEC.md` §3.4). **A run that finishes in seconds built nothing** — check for
`SKIP … fresh` before trusting a fast result.

#### The mint loop against etk-cloud — recoveries, not surprises (2026-08-27: the 0.9.0.1 mint took FIVE runs)

Every failure was minutes-recoverable once named; the cost was the ~25-min round-trips.
Walk this list BEFORE handing the operator `./forge.sh rpcs3`:

1. **Base bump? Fetch the node first.** The rpcs3 lane does NO fetch, and the node's
   remote is named `armsx3`, not origin — `git reset --hard <new-base>` dies on an
   unknown object. Handoff step 0: `ssh etk-cloud 'git -C ~/rpcs3 fetch armsx3'`.
2. **Preflight recognizes exactly two tree states** — clean, or incoming-patch-applied.
   The previous release's resting state (old base + old patch) is neither, so EVERY
   version bump fails `tree-has-UNKNOWN-changes` with the diff banked. Recovery:
   byte-compare the banked diff against the published previous patch in the fork's
   `patches/` (2026-08-27: matched exactly), then the operator clears with
   `ssh etk-cloud 'git -C ~/rpcs3 reset --hard'`. The same reset is needed whenever the
   PATCH REVISION changes between failed runs (a failed lane rests at base + the
   superseded revision); a re-run with an UNCHANGED patch needs none — that resting
   state is the one preflight recognizes.
3. **The lane bundles from the host's fork checkout** — the patch, `package-appimage.sh`
   AND `verify-markers.sh`, from whatever branch is CHECKED OUT. Preflight asserts the
   packager but not the gate script (bit 2026-08-27: verify-markers.sh existed only on a
   stale side branch; the bundle went up one file short and the lane died at install).
   Before any mint: fork checkout on pushed `main`, both scripts present.
4. **An ARMSX3 base bump means a fresh Linux-build-fix commit series** — nobody
   desktop-builds ARMSX3 but us, and the rot surfaces in build-phase order: SCAN (a
   header that exists nowhere in their repo — their Android releases build from dirty
   trees), COMPILE (config members declared `#ifdef __ANDROID__`, referenced ungated by
   desktop TUs), LINK (a desktop stub whose signature drifted from its header). Three
   pre-mint static sweeps, each of which would have saved a run: resolve every quoted
   `#include` across new/changed desktop sources; list Android-gated config members and
   grep desktop TUs for ungated references; diff every `#else` stub signature against
   its header declaration. Know the sweeps' limit — they prove resolution and
   declaration, not semantics; **lld's undefined-symbol list is the only exhaustive
   check**, so a link failure names the complete remaining debt in one shot.
5. **release_sanity gates the CORE catalog by the list, not the folder** — install.sh
   `CORE_CATALOG` is 1–2 AppImages, `[default, previous release's default]` (operator
   2026-12-02; it replaced the bare count cap of 3 on `emulators/*.AppImage`), the first
   == the manifest pin == `CERT_RPCS3` (derived from it), each pinned by `core_sha()` and
   each with a source (staged locally or a `releases/latest` asset). Other cores in
   `emulators/` are NOTEd as this host's own. Retire an outgoing core into
   `emulators/retired/` (invisible to the gate AND to install.sh's staging loop; one `mv`
   reverses it) — **but NEVER retire a core `CORE_CATALOG` names before the release that
   publishes it is out.** The auto-fetch exists only after a release publishes the asset;
   between a pin bump and its release cut, the local catalog copy is the ONLY source.
   Retiring it orphans AUTO — 2026-08-27: the next install 404'd,
   deleted `rpcs3-sa.custom`, and the rig silently ran STOCK all evening (a "0.9.0.1
   Spec II regression" that dissolved once attributed). Closed the same day:
   release_sanity FAILs a catalog core with zero sources, install.sh keeps the staged
   custom through any staging failure, and STEP 6.553 prints the NEXT-BOOT BIND
   verdict — read it at every install; `loaded=stock` unrequested is the falsifier.
6. **Turnip: a NAMING change must be re-proven against the lane's own gates before the
   mint.** `lane_turnip.sh` derives the expected `Mesa <ver>` string from the entry name by
   stripping the devel pin; the dated scheme (`26.3.0-devel-YYYYMMDD-<sha7>`, 2026-08-31)
   was adopted in the catalog and docs but never run through that regex — an 8-digit date
   is all hex, so the sha-only strip left `-YYYYMMDD` attached and the first dated mint
   (2026-09-02) would have FATAL'd as a foreign version string. Caught by a host-side
   discriminating test (old regex fails the new name, new regex passes all shapes) BEFORE
   the run, not by a wasted lane. Same shape as the fingerprint lesson: a name looked
   right and nothing exercised the code that parses it. Also: upstream `main` can move
   under a series patch that WRITES a field, not just its context (df96a4da renamed
   `gmem_disable_reason`) — `patch -F3 --dry-run` "succeeds" on that and the build would
   not; read the failing hunk's payload lines before calling a drift trivial.

#### Build-loop traps (Stage IV garage learnings)

- **Iterate loop:** if the build dir survives, incremental
  `ninja -C build-rocknix -j4 src/freedreno/vulkan/libvulkan_freedreno.so` (~1–2 min vs
  full). **NEVER pipe ninja to `tail`** — it masks the failure exit (`set -e` doesn't catch
  a piped command) and the script then copies the STALE prior `.so` and reports "BUILT".
- Turnip 26.1.x source is **`.cc` (C++)**: a `BitmaskEnum` member rejects aggregate
  brace-init — copy-init from an existing instance and override fields. The
  `/work/mesa-<V>` tarball tree has **no `.git`** — keep manual `*.etk-stock` backups.
- `deploy_rocknix.sh` **bind-mounts STACK** across iterate-deploys — unstack to one clean
  bind (`while mount | grep -q " $TGT "; do umount "$TGT"; done`). The bind is
  RUNTIME-only; a cold boot reverts to the persistent driver.
- **Verify the live fork driver by SIZE or hash, never `vulkaninfo`** — patched and stock
  both report the same `driverInfo` string. `stat -c %s /usr/lib/libvulkan_freedreno.so`.

### A.2 Deploying to the rig (`install.sh` and persistence)

**Naming cars.** `etk.conf` `CARS="name,ssh[,ramGB] ..."` lists the rigs and `CAR=` picks this
checkout's. Names are free (letters, digits, `-`, `_`). `install.sh`, the hunt and the host tools
read both, and `scripts/etk_car.sh verify` is the check: the RAM must match when `CARS` gives one,
and the name on the unit must match when it has been `assign`ed. With no RAM given, an unassigned
unit is refused, because nothing proves which car it is. `CAR<N>_SSH=` still works. A host shell
tool gets its target from `scripts/etk_car.sh target` (`ETK_RIG` overrides); a Python tool from
`tools/autopilot/etkconf.py`. Never a literal host. The guard's `LIFT_HOSTS` stays pinned on
purpose: it is a security scope.

**Everything reaches the rig through `install.sh`** (idempotent repair/update/sync; ~2,200
lines, 8 TUI steps). The operator runs it (§1.1); Claude stages artifacts, sets `etk.conf`
knobs, writes the handoff, verifies afterward from read-only telemetry.

- **Step map (abridged):** wizard/pairing/live-session guard → 0 quiesce + Mesa
  fingerprint → 1 dirs → 2 vault self-loop heal + PULL + Tier-B state backup + forensics offload → 3
  bin/scripts deploy → 4 vault PUSH → 5 Pitstop → 6 Sentry heredoc + `etk.service` → 6.4
  kernel (grub twins, snapshot, device guard, Flip 2 mic DTB) → 6.5 Turnip catalog (sha-pinned; never
  prunes the rig's `selected`) → 6.55 RPCS3 AppImage (sha-verified; free-space preflight)
  → 6.553 NEXT-BOOT BIND verdict → 6.56 env flags → 6.57 watchdog teardown → 6.6 power
  applier → 6.65 black box (+ grub-drift tripwire) → 6.7 DP-mirror → 6.72 USB-net heal → 6.77 USB + thermal wake off → 6.78 mDNS heal → 6.79 battery guard → 6.75 S16 pins (DP + capture) → 6.76 internal-mic UCM → 6.8 Stage III →
  6.85 SD rebind (label-based v3) → 6.86 VPU firmware (`etk-vpu-fw`: seed the OS's `venus.mbn` under the iris name, set `firmware_class.path`, rebind `qcom-iris` only if `/dev/video1` will not open; cold-boot proven 2026-10-25) → 7 PADDOCK link. **SD REBIND PREFLIGHT** (after the beacon,
  before STEP 0): on a crash-card rig (an SDGAMES card with `games-internal/`) ETK_ROOT lives
  ON THE CARD, so install.sh runs STEP 6.85's own script (extracted by marker; idempotent by
  device:inode, never `mountpoint -q` — 20261001 already mounts `/storage/roms`) and judges it
  in `REBINDPRE` before the first push; a card it cannot bind REFUSES the install. **Paid for
  2026-10-09 (car8):** uninstall removed the rebind, the OTA + install boots ran unbound, the
  kit landed on the INTERNAL `/storage/games-internal`, and the next cold boot hid it under the
  card's copy — no env.sh → no Sentry/SHM/HUD/input_d (L1+R3 dead)/ledger. Harness
  `tools/test_sd_rebind.sh` (`--rig`; `--against ac40b4a` fails). PS port runs the same bodies.
- **The emulator lane's deploy surface is STEP 6.553 NEXT-BOOT BIND** — printed at
  every install, read from the rig AFTER the bind service restarts (truth, not
  prediction): what `rpcs3-sa` binds next boot, which default build, wrapper
  presence, pin count, rig-copy sha vs the staged source. RED on any stock
  resolution the operator didn't ask for. The ledger self-announces too:
  `core=stock` when the bind is stock, `core=<token>?stale` when a session never
  passed the launch wrapper (2026-08-27: 17 stock sessions stamped `core=0.8.5` by a
  marker that had rotted five hours earlier; the `r?` stack field was the only
  tell). "Install validated" for this lane MEANS this block plus the first
  post-boot row — step exit codes lied once already (`RPCS3_OK loaded=stock`
  printed green during the nuke).
- **Persistence vectors — the ONLY things that survive a cold boot:**
  `/storage/.config/system.d/` units (enable by absolute path; **never** `/etc/systemd/`,
  never `mount -o remount,rw /` — read-only root rejects both) · `custom_scripts/` boot
  scripts · `profile.d/09x-etk-*` env injections. **The profile.d vector:** `start_rpcs3.sh`
  sources `/etc/profile` → `profile.d` at **every game launch**, so `export VAR=value` in
  `/storage/.config/profile.d/09x-etk-<name>` reaches RPCS3 (096 rpcs3-flags, 097
  turnip-dials, 098 stage3). ROCKNIX regenerates only its OWN profile.d entries and leaves
  foreign ones intact — so these persist like real config, **and because they live OUTSIDE
  `$ETK_ROOT`, `uninstall.sh` must delete them explicitly** or ETK keeps altering the
  driver after it's "uninstalled." `/storage/.config/autostart/` is for none of this: its
  scripts run **synchronously before the UI**, so a long-running script stalls boot — a
  supervisor belongs in its own system.d unit. (The old "autostart races MangoHud" claim
  was disproven 2026-06-01 — §F.) `modules/` is boot-VOLATILE (Sentry tripwire re-injects).
- **`install.sh` pushes `tools/` SELECTIVELY** — exactly `etk_drift.py`, `vault_sweep.sh`,
  `wl-mirror`. Any new rig-runtime dependency MUST be added to the push list: a one-off
  `scp` does not survive uninstall/reinstall (the Manage-Shaders trap — `vault_sweep.sh`
  had only ever been hand-pushed, and a plain reinstall cycle silently dropped it). When
  you find a rig daemon that isn't in the repo, flag it for the push list.
- **uninstall.sh** restores stock governors, removes every unit/script/profile.d entry and
  the full kernel deploy, preserves the vault by default (`--zap-vault` to remove).
  **The kernel restore lives in QUOTED heredocs** — `GRUBRESTORE` (GRUB era: both twins
  rebuilt from the SYSTEM's canonical grub.cfg + the numeric pin on the device's own entry,
  the KERNELCFGREMOTE transform; a kernel file the menu still boots is never deleted) and
  `ABLRESTORE` (ABL era); the PowerShell port runs both by marker. **Paid for 2026-10-09:**
  the grub block sat inside the UNQUOTED `CLEAN` heredoc, the host expanded `$CFG`/`$GE`/awk
  `$0` to nothing, so every bash uninstall since at least c56c6a1 edited no grub.cfg and then
  deleted `KERNEL.gtktest` — the default entry's kernel (the PS port, running CLEAN verbatim
  on the rig, was spared). Rig-side `$` in an unquoted heredoc is a bug unless escaped.
  Harness `tools/test_uninstall_grub.sh` (car8's real 20260901 files; `--rig` BusyBox leg;
  `--against 43741cd` fails 24).
- **Config = `etk.conf`** (gitignored; `etk.conf.example` is the template). Knobs:
  `RIG_SSH`, `ETK_BUILD_TYPE` (FULL/LITE/RAW — tier-aware: FULL→LITE kills HUD/thermal
  daemons), `VAULT_SYNC`, `TURNIP_SO`, `KERNEL_*`, `RPCS3_APPIMAGE` (empty=default-core
  auto-fetch / `stock` / dev path), `RPCS3_ENV_FLAGS`, `DEFAULT_MODE`, `ETK_HUD_MODE`,
  `HUD_HEADER_HOLD_S`, `ETK_DP_MIRROR` (the daemon's LIVE mode: 1 mirror · 0 record-only) / `ETK_DP_MIRROR_DAEMON` (install-time kill-switch — two knobs since 2026-10-09; `edd93d8` had put the kill-switch on the mode knob, so record-only removed the daemon it needs), `ETK_USBNET_HEAL`, `ETK_USB_NOWAKE`, `ETK_DP_AUDIO_S16`/`ETK_CAPTURE_S16`, `ETK_INTERNAL_MIC`, `ETK_ONBOARD` (the Pitlink USB daemon's `onboard` channel; on only when exactly `1`, an empty value is on) / `ETK_ONBOARD_RUNNING_FPS` (lobby-cam rate while a game runs; 0 = nothing captures) / `ETK_ONBOARD_QUALITY` (JPEG q, the car's default unless the viewer sends one) / `ETK_VPU_FW` (the iris encoder firmware unit), `BOG_PROFILE_SECS`, `PADDOCK_TOKEN`/`PADDOCK_REPO`,
  `FORGE_*`. Its comment block is the fork-build provenance changelog.
- **⚠️ THE OS-UPDATER TRAP (cost a frankenboot):** the ROCKNIX in-place updater writes the
  new kernel over **whatever file the running boot used** (`BOOT_IMAGE=`) — on a rig booted
  from `/flash/KERNEL.gtktest` the update clobbers the GTK build THERE while `/flash/KERNEL`
  keeps the old kernel, and it regenerates both grub twins (ETK entries stripped) AND
  grubenv (observed seeded to the wrong device). An old-kernel boot on the new system loads
  ZERO modules. After ANY OS update: verify `/flash` slot contents via
  `strings | grep "Linux version"`, restore `saved_entry`, re-run install.sh with a kernel
  built for the new module tree, and re-arm the black box (`panic=10` grub lines — STEP
  6.65 warns on drift). In-place updates only — never reflash. **20260901+:** the
  regenerated grub.cfg gains an ABL model auto-select (`fdtdump` → `set abl_dev=`) that
  runs AFTER `load_env` and **overrides `saved_entry`** — left stock in default mode it
  silently dissolves the GTK auto-boot AND the panic=10 crash-reboot return. STEP 6.4
  is a moot problem on the 20260901 stack: default resolution is now NUMERIC (below),
  and the abl block's string default is one of the things it overrides. **The default-
  boot mechanism, root-caused live 2026-08-28 on the migrated 4Kn internal ESP** — three
  stock mechanisms all fail here: (a) grubenv `load_env` is unreliable on the internal
  4096-byte-sector FAT (`saved_entry` did not drive the boot); (b) the generator's abl
  block DOES fire (`fdtdump` reads the DT model = `Retroid Pocket Flip2`) and runs
  `set default="${abl_dev}"` — a STRING id — AFTER every other default-setter; (c) a
  string-id default does NOT resolve on this grub, so it falls to menu **entry 0** (rp5,
  the first device). Every string fix was clobbered by (b) and/or failed at (c). **The
  fix: a NUMERIC `set default=<index>` injected AFTER the abl block** (`feature_menuentry_id`
  line is the anchor) — numeric resolves, last-writer-wins makes it decisive. The index
  is the 0-based menu position of the target entry (`etk-gtk-test` in default mode —
  index 0, prepended; `rpflip2` in test/stock) **computed from the built cfg with `n+0`
  to force numeric (a bare `print n` yields ""for index 0 — a real bug the harness
  caught)**. Two more STEP 6.4 properties from the same recovery: it converges from the
  **SYSTEM's baked canonical grub.cfg** (`/usr/share/bootloader/boot/grub/`, exactly what
  update.sh deploys) rather than editing the live file — every install heals hand edits
  and diagnostic states to stock-plus-ETK-deltas; and with KERNEL_IMAGE empty + no ETK
  entries, a stock-convergence pass (`KERNELCFG_OK base=system default_idx=1`) does the
  same minus the entries, so a recovered rig is a replica of a real install, kit-owned.
  Verdict fields: `default_idx=`/`default_entry=` in `KERNEL_OK` (RED when a default-mode
  index doesn't resolve to a `ROCKNIX-GTK` entry). Harness `tools/test_grub_default.sh`
  (host + rig-BusyBox). **4Kn law:** any FAT image built for the internal ESP MUST be
  `mkfs.fat -S 4096` — a 512-sector FAT crashes U-Boot itself (Synchronous Abort loop;
  fastboot `flash ROCKNIX` is the proven recovery rung).
- **ABL-era kernel deploy (ROCKNIX 20261001+, built AND cold-boot validated on car12 2026-10-08 — `KERNEL.rocknix-gtk-20261001-0.6.1` live: `/proc/cmdline` == the baked cmdline, so the ABL appends nothing — hardware-confirmed; keepalive param `Y`; 51 modules; Visionox at 120 Hz; GPU/audio up; osguard logged "slot holds the staged GTK boot.img and this boot runs it"):**
  upstream replaced GRUB with ROCKNIX-ABL on SM8250 — the ABL loads exactly ONE file,
  `/flash/KERNEL`, an Android boot.img (gzip Image + the 9 device DTBs + the cmdline BAKED
  IN; the ABL appends nothing), and `/flash/EFI` + `/flash/boot` are gone. STEP 6.4 probes
  the chain once (`K_CHAIN`=grub|abl) and on an ABL unit runs the `KERNELABLREMOTE` branch
  instead of the grub one: `KERNEL_IMAGE` must be a parity-gated GTK boot.img (rocknix-gtk
  `build_72.sh` BASEDATE≥20261001 → `pack_bootimg.sh` + `bootimg_parity.py`, DTBs 9/9
  byte-identical to stock since `DTC_FLAGS=-@`); `KERNEL_CONTEXT_KEEPALIVE=1` REQUIRES the
  keepalive in the baked cmdline (it is mint-time now, with `panic=30`); the first deploy
  parks the OS's boot.img as `KERNEL.etk-stock` and proves it stock against the OS's
  `KERNEL.md5` **or the official stock sha pinned per release in `gtk_stack.json`
  (`kernel.stock_os_sha256`, hashed from the upstream image's `KERNEL`)** — the pin is
  load-bearing: **the ROCKNIX in-place updater checks its payload against the `.md5` files
  but never writes them to `/flash`**, so after an OTA `KERNEL.md5` names the PREVIOUS
  kernel (car8 20260901 → 20261001, 2026-10-09; md5-only proof refused every OTA'd rig).
  Pin each new ROCKNIX release before certifying it. A parked copy that is not a boot.img
  (a GRUB-era raw Image left by a user who skipped uninstall) is replaced by the proven
  stock (`stock=replaced-grub-era`) — it was never a fallback the ABL can boot; a non-stock
  slot with no usable parked copy is refused; every write is
  sha-verified on read-back; the heal bundle gains `chain=abl`. `KERNEL_DEPLOY_MODE=test`
  = bundle staged, slot untouched (nothing in the ABL boots a second file). **No grub pick
  exists:** fallback = `./uninstall.sh` (`ABLRESTORE` puts the parked stock back) or the
  card in the host (`tools/abl_slot.sh restore --card <mount>`; the tool's `status`/`verify`
  are the read-only instrument panel — verify = slot sha vs the bundle, `/proc/cmdline` ==
  the baked cmdline, keepalive live, module tree, panel, GPU, audio). The OS updater writes
  its boot.img over `/flash/KERNEL` (init's `IMAGE_KERNEL` defaults to `KERNEL`): a silent
  revert to stock, never a brick — **osguard RE-STAGES it** (validated car12 2026-10-08:
  simulated revert → stock boot → parked the updater's boot.img as `KERNEL.etk-stock`,
  restored ours sha-verified, toast "REBOOT once" → second boot runs it) under ONE gate:
  the staged release == the new OS's module tree; a mismatch is named and left stock,
  because no grub pick exists to recover a dark boot. `ETK_OSGUARD_ABL_RESTAGE=0` = name
  only. Grub phases never run on this chain. **Kit DTB deltas ride inside the boot.img and are spliced at MINT**
  (rocknix-gtk `pack_bootimg.sh` runs `bin/etk_dtb_mic.py` on the Flip2 + Flip2-Visionox
  DTBs; the lane stages the splicer from the node's `~/etk`; gate strict + kit-aware;
  knobs `ETK_KIT_DTB`/`ETK_INTERNAL_MIC` via forge) — validated car12 2026-10-08 on 0.6.2:
  booted DT carries `Internal Mic`, UCM bound, PipeWire "Internal Microphone" source live
  (−35.8 dBFS RMS capture). install.sh reads the baked verdict (`kit DTB baked at mint:
  … =mic`, WARN on `=stock`). VBUS is upstream at 20261001. **Boot logo (2026-10-08):** stock 20261001 loses it
  (`gpio-sbu-mux` `=m` → msm binds after `load_splash`; rocknix-gtk `UPSTREAM_20261001.md`
  §3a); GTK ≥ 0.6.3 carries upstream `187eb24f2e` (`=y`) as a config delta, forge knob
  `ETK_GPIO_SBU_BUILTIN` (0 = parity arm). Verdict = logo on the glass at cold boot + `bound
  ae94000.dsi` before `mmcblk0p2): mounted` — `tools/abl_slot.sh verify` carries that ordering as
  a check (plus `gpio_sbu_mux module|builtin`; harness `test_abl_slot.sh` pins it, `--against
  e56f82a` fails the five logo cases; live on 0.6.2 it FAILS, as it must). **0.6.3 VALIDATED 2026-10-08
  (car12 cold boot via install.sh):** logo drawn, DSI 1.21 s before the root mount at 1.84 s, 50
  modules, 11/11; the remint taught the recipe to judge `modules.order`/`modules.builtin`, not a
  `find` for the .ko (a stale one from the incremental 0.6.2 build killed the first mint). Manifest
  + forge default + image-lane default pinned to 0.6.3 (sha 7254032f…). `etk-gtk-version.service` now
  gates on `KERNEL.gtktest|msm.context_keepalive=1`. **Operator ruling 2026-10-08: this
  slot-owned path (a) SHIPS for October; kexec (d) is PARKED as the fallback mechanism** —
  proven on car12 (`tools/kexec_spike.sh`, 9/9 after the jump, ~12 s to the new kernel;
  a kexec `--dtb` must derive from the running `/sys/firmware/fdt` — the build's tree has
  a zero-size memory node and kexec'd dark), not a boot path. Harnesses:
  `tools/test_kernel_abl.sh` (extracts the three rig bodies; `--against 6615699` fails),
  `tools/test_abl_slot.sh`. Lifted from the slot tool after the operator's correction
  ("USE THE KIT — update install.sh"): a side tool that writes the slot is the §1.3
  workaround class, however well gated.
- **OpenABL pre-stage (0.11.0 prep, 2026-10-31; §0 row "pre-staging the OpenABL entry"):** ROCKNIX 20261101
  replaces ROCKNIX-ABL with OpenABL v1.2 + BLS entries (`/flash/loader/entries/*.conf`, raw PE
  `/flash/KERNEL`, `/flash/dtbs/`). Two host tools, operator-run, no rig contact from the Engineer:
  `tools/abl_bank.sh` (read-only `dd` of `abl_a`/`abl_b` into `state/abl/<car>/`, sha both ends, a
  self-check refuses a remote body that gained a write) and `tools/bls_prestage.sh` (`--plan` /
  write / `--remove`: the owned set is `loader/loader.conf` + `loader/entries/etk-stock.conf` [+
  `etk-gtk.conf`, `KERNEL.gtk`, `dtbs/etk/`]; stock `options` line read verbatim from the rig's
  `rocknix.conf` else the 20261101 text; `devicetree` from `/proc/device-tree/model`; one tar stream
  into `etk-prestage.tmp`, `sha256sum -c` on the rig, then renames; `/flash` rw only for the write).
  Pre-staging on a 20261001 rig is the headless first-boot path (rocknix-abl ignores `loader/`, the
  updater removes nothing). Integration (`KERNELBLSREMOTE`, osguard bls block, `BLSRESTORE`,
  `boot_slot.sh`) follows in P3 step 3 once the entry is proven on car12's screen.
- **Default-boot contract (0.9.0 — `KERNEL_DEPLOY_MODE`):** the fallback is now
  **`default`**, not `test` — installing a custom kernel IS the intent to boot it (§0/§2.1
  client orientation: expertise ships as the default). STEP 6.4 withholds auto-boot (silent
  downgrade to `test` + a `[GUARD]` line) unless the rig is the verified Flip 2 **and**
  `/usr/lib/modules/<K_RELEASE>` exists on the target — a kernel/OS mismatch (a stale
  `KERNEL_IMAGE` left pointing at last month's build after an OS bump) can never auto-boot
  to a module-less system (the 2026-08-01 frankenboot class). `test` stays the explicit
  opt-in for an unvalidated kernel (the cold-boot gate). This mirrors the self-update lane,
  where osguard gates activation on the same `release == module-tree` match
  (`bin/kernel_stage.sh` → `bin/osguard.sh` Phase B). Prime-suspect flip + guard
  field-validated 2026-08-29 on the internal 4Kn rig (`default_idx=0` → `'ROCKNIX-GTK for
  Flip 2'`, held across cold boots; module tree `7.2.0` matched, guard stayed permissive).
- **Windows:** the PowerShell port (`windows_installer/`) is ACTIVE, kept in lockstep —
  **not retiring** (re-affirmed 2026-08-07). Rig-side bodies are pulled VERBATIM from
  install.sh heredoc markers at runtime, so daemon logic can't drift; only the PS-native
  host side needs manual sync — `release_sanity.sh` gates the cert pins (they HAD drifted
  two releases). Port debt: STEPs 6.45 / 6.552 / 6.554, and `--pair`'s stale-hostkey
  clear (bash-side only since 0.8.8; Windows ssh.exe shares known_hosts semantics, so
  a reflash strands the PS port the same way until ported). The install beacon is PORTED
  (v0.8.7, same labels/percents as install.sh so both installers draw a comparable
  card; `release_sanity.sh` gates the port's beacon roster, ungated call sites, and
  verdicts at every cut — beacon lockstep can no longer drift silently).
- **Flashable image lane:** `os-install/build/build_gtk_image_v2.sh` bakes base ROCKNIX +
  the three artifacts into `ROCKNIX-GTK-SM8250.aarch64-<date>.img.gz`. Since 0.8.0 the
  shipped image is the **v4 hostless lane** — UNIQUE labels `ROCKNIX-GTK`/`GTKSTOR` (safe
  beside an internal ROCKNIX, NOT an install.sh target), hostless two-phase hook via
  `/flash/mount-storage.sh`, `.seed_config` staged. **Since 0.11.0 the seed is RENDERED
  from install.sh at build time** (`os-install/build/gen_seed.sh`: every unit/boot script the
  installer writes, the `config/` files it ships, the wants-links it enables, `.kit_commit`;
  harness `tools/test_seed_gen.sh`) — the pre-0.11.0 static `seed_config` snapshot shipped
  the v0.10.0 card without the mic UCM bind, the USB-net heal, the battery guard… (car12
  2026-10-23). The lane log lines `seed units: …` and `seed wants-links kept: N` are the
  surface; a `pruned dangling seed wants-link` line on a generated seed means gen_seed.sh
  and the lane disagree — stop. Recover a previous image's labels by
  decompressing it before rebuilding — do not trust prose about which labels ship (a
  stale "standard labels" line stood for two releases after it stopped being true).
  **qcom-abl base (ROCKNIX 20261001+, built 2026-10-08, card walk PENDING):** the recipe
  detects the chain; on an ABL base there is no grub to edit — the certified boot.img goes
  into `::/KERNEL` with its two cmdline LABEL tokens rewritten to the card's labels
  (`os-install/build/relabel_bootimg.py`, byte-identical outside the 512-byte cmdline
  field, harness `tools/test_relabel_bootimg.sh`), the relabelled stock is parked as
  `KERNEL.etk-stock` (`KERNEL.md5` names it), and the osguard heal bundle (`chain=abl`) is
  seeded on STORAGE so a card-born install self-heals an OS-update revert. The lane's verify
  relabels the PINNED artifact itself and compares the slot to that (never the recipe's own
  number). **The etched card is judged in the host before it meets a rig:** `tools/abl_slot.sh
  verify --card /run/media/$USER/ROCKNIX-GTK --storage /run/media/$USER/GTKSTOR
  ~/rocknix-gtk/artifacts/<KNAME>` — slot == the certified boot.img relabelled, card labels +
  keepalive in the cmdline, relabelled stock parked and named by `KERNEL.md5`, heal bundle
  `chain=abl` with the slot's sha (harness `test_abl_slot.sh`, nine card cases). `gtk_stack.json` carries `format: boot.img` + `requires_os`; the self-update
  path (`kernel_stage.sh`) takes the release from the manifest (`KS_RELEASE`) for a boot.img.
  **A reflash mints new sshd host keys** — the first `ssh`/`--pair` after flashing hits
  REMOTE HOST IDENTIFICATION HAS CHANGED. Routine, not (necessarily) an attack:
  `etk_pair.sh` STEP 0 detects it, clears ONLY the rig's stale known_hosts entries, and
  prints the fingerprint the rig now offers; strict checking stays on. Never relax
  `StrictHostKeyChecking` globally for this.
  **Pairing routes BOTH links** (2026-10-05): the main block maps the target you paired
  against; a second marker block maps the USB gadget (`169.254.170.2`, alias
  `etk-rig-usb`; override `ETK_RIG_USB_HOST`) — written even on the "already reachable"
  early exit, but only once the rig is proven to accept `etk_rig`. Before this, a rig
  paired over WiFi prompted for a password on USB forever. Pinned by
  `tools/test_pair_usb.sh` (`--against 84474b3` must fail). The PowerShell port
  (`etk-common.ps1`) still writes only the main block.

### A.3 The UI layer (Pitstop, notifications, HUD, installs)

**The Pitstop app** (`bin/etk_pitstop.py`, ~9,500 lines, curses in a fullscreen `foot`
terminal, launched from the ROCKNIX Tools carousel; raw evdev pad input,
focus-independent; L1/R1 cycle tabs). The operator's interface to every subsystem — and
the reason no A/B session is ever mis-attributed.

**GAME SWITCHER (0.8.7):** hold **SELECT** on TELEMETRY/TUNING/TOOLS → overlay lists
every installed game (`.psn` stems > tagged `.iso`/`.m3u` > games.yml); right stick
picks; **releasing SELECT loads that ID into Pitstop** (atomic write to the last-played
anchor + in-place re-exec, so every per-game binding re-derives — unapplied TUNING edits
are discarded by design). No stick movement, or release on the current game = silent
dismiss. It REFUSES while a session is live **or its ledger row is not yet stamped**
(`_game_running()` OR the `session_anchor.txt` breadcrumb — postmortem reads `game_id`
from the same anchor the switcher writes, and the breadcrumb brackets exactly the unsafe
exit-edge window). Stick range is probed via `EVIOCGABS` at pad open; an unprobed pad
falls back to 0-255 with out-of-range samples disarming the overlay (rollback to the
opening highlight — a mis-ranged pad yields a visible cancel, never a wrong switch).
Works in `ETK_NO_TARGET` mode: a fresh rig binds its first game without the old
launch-then-R3 dance, which is also why the ledger no longer collects those ABORTED rows.

| Tab | What it does | Writes / drives |
|---|---|---|
| **TELEMETRY** (default) | career anchor + scrollable ledger merged with config-change rows; detail card decodes `crash_sig` → plain-language diagnosis + SUGGESTED FIX + TRACTION CONTROL advice; KPI gauges; crash-frame preview via swayimg | reads `sessions.tsv`, `career/`, `crash_signatures.json` |
| **TUNING** | schematic per-game RPCS3 YAML editor (36 schema fields; **section-aware injector** that refuses cross-section corruption; atomic save + read-back verify) | `config_<ID>.yml`; one row per change → `config_changes.tsv` |
| **TOOLS** | Manage Shaders & Caches (vault status + per-game/all-games RPCS3 cache clears + stale-vault sweep, over `vault_sweep.sh`; destructive ops refuse while ANY RPCS3 is alive — a background install writes `dev_hdd1/caches` too; a clear that removed nothing reports failure, never success) · background installs (below) · PKG install (uinput Enter-taps through RPCS3's GUI-only dialog; **waits for self-exit** — early kill truncates installs) · headless firmware install (`--installfw`, self-provisions dev_flash) · game uninstall (preserves saves + vault) · Trigger Calibration · screenshot mode | `etk_install_lock`, storage-coherence gate |
| **DRIVER** | BUILD selector (Turnip catalog; `selected` vs boot-stamped `loaded` ground truth; reboot-gated) + ROAD FEEL dial (Max Stability=`zlatez` — the SHIPPED default since 0.9.0, seeded by install.sh STEP 6.565 + the card seed, never over an existing dial; Balanced=`sddepth` / Max Performance=none; `syncdraw` and the falsified gears live in Advanced) | `/storage/turnip/selected`; `097-etk-turnip-dials` + `active_tune.txt` **atomically** → `tune_tag` |
| **POWER** | schema-driven gov/floor knobs (no OC — OPP cap 800 MHz), presets, **grid** rung | `/storage/etk-power/profile` → `pwr` col; live sysfs |
| **PADDOCK** | private-repo vault sync (homologation-gated; only tab that touches the network, deliberately last) | `paddock_sync.sh` |

**The Tools-menu architecture:** ROCKNIX builds its Tools carousel by scraping
`/storage/.config/modules/*.sh` (must be `chmod +x`), spawning each via `/usr/bin/foot
%ROM%`. High-DPI font sizing = nested breakout `foot -F -o font="monospace:size=XX"
<target>` (foot has `-F`, not `-f`). The modules dir is boot-volatile → Sentry tripwire.

**Sway laws (a tiling compositor — launching ANY window splits Pitstop):** the instant a
second window maps (RPCS3 install dialog, swayimg preview), sway tiles it and knocks foot
out of fullscreen. The proven pattern: (a) fullscreen the new window yourself via
`swaymsg '[app_id="X"] fullscreen enable'` **after it maps** (poll `get_tree`; the app's
own `--fullscreen` flag still tiles); (b) on close, **re-assert foot** the same way.
`swaymsg` needs `SWAYSOCK` derived from `$XDG_RUNTIME_DIR/sway-ipc.*.sock`; any Wayland
tool from a Sentry-spawned context also needs `XDG_RUNTIME_DIR=/var/run/0-runtime-dir` +
`WAYLAND_DISPLAY=wayland-1` set explicitly (`screenshot.sh` is the reference).

**Notification laws (mako):**
- mako renders **TEXT ONLY** on this build — the gdk-pixbuf loader `.so`s are stripped, so
  `app_icon`/`image-path`/`file://` all come up blank (diagnosed 2026-06-18; do not
  re-attempt — §F). To show an image, use `swayimg` (decodes PNG itself; launch with
  `--class=<app_id>`; the gamepad cannot close it — trap the next pad event and
  `pkill -x swayimg`, with a `timeout` backstop). Keep notification copy ASCII.
- Styling keys on app-name with **byte-exact strcmp** — a wrong name silently falls through
  to stock black. TWO ETK surfaces, aligned to EmulationStation's own: `app_name="ETK"` =
  top-center verdict popup; `app_name="ETK Progress"` = top-right card with a real progress
  bar, dismissed at job end. `tools/test_notify.py` pins senders to install.sh's criteria.
  Shell senders go through `bin/etk_notify.sh` (there is no `notify-send` on the rig).
- mako 1.10.0 DOES render a progress bar (the old belief was false): standard `value` hint,
  **int32 only** (`v`/`i` — a uint32 fails the whole Notify call), via `busctl --user call`
  (`dbus-send` can't send nested containers; `gdbus` is absent). Use
  `progress-color=over #RRGGBBAA` translucent; a replace that omits the hint clears the bar.
- **A virgin rig has NO mako config, and mako's default layer is UNDER fullscreen ES
  (2026-09-03, 0.9.0 card walk).** ROCKNIX's `mako-notify` generates
  `/storage/.config/mako/config` (`layer=overlay` is the load-bearing line) on first use;
  until then every toast is accepted by the bus (id returned, rc 0) and invisible —
  screenshot-proven with `grim`. The kit seeds the stock style itself (rig_toast's first
  beacon, STEP 1, the card's `.seed_config/mako/config`, the PS port), byte-identical to
  mako-notify's template; `tools/test_notify.py` pins all four. Diagnostic: `makoctl` needs
  `DBUS_SESSION_BUS_ADDRESS=unix:path=/var/run/0-runtime-dir/bus`; verdict from a `grim`
  screenshot, never from the sender's exit status.
- **The install beacon (0.8.7) is ALWAYS-ON by design — do not add a switch.** While
  `install.sh` runs, the rig carries an "ETK INSTALL" progress card (overall % + stage,
  nothing else), opened BEFORE the first daemon is killed, closed on an explicit
  COMPLETE/STOPPED verdict; an abandoned card self-dismisses (45 s expire, refreshed per
  beacon; long transfers carry in-loop heartbeats under a 10-min bulk window). Its point
  is anti-silent-install: a kill-switch is exactly what a silent installer would flip, so
  there is none — not in etk.conf, not in env (`tools/test_notify.py` pins the roster,
  the backstop map, and the absence of any gate). Honest limit: it announces OUR
  installer, cooperatively — it is not foreign-installer detection. Fail-soft: a rig
  with no notification bus installs exactly as before; a dead rig latches a give-up
  sentinel on ssh 255 so exit never hangs on doomed verdicts.
- **A bad mako config is a rig-wide outage:** one invalid option and the next boot mako
  exits, killing every notification ROCKNIX-wide. `max-visible` is illegal inside an
  `[app-name=…]` criteria; `sort`/`max-history` are global-only. install.sh backs up,
  reloads, rolls back on rejection. Two different anchors DO work on 1.10.0 (do not
  backport to older mako).
- **EmulationStation's HTTP API** (`127.0.0.1:1234`, IPv4 numeric address only): ETK uses
  exactly `GET /reloadgames` after install/uninstall — queued onto ES's UI thread, runs on
  the first ES frame after Pitstop exits. `POST /notify` is deliberately NOT used (ES
  destroys its SDL window while a Tools module is foreground); `/emukill` is dead on
  ROCKNIX.

**Input architecture:** Pitstop reads the pad via **raw evdev**, focus-independent — that
is how "press any button to dismiss the preview" works (trap, pkill, swallow the event).
`input_d` does NOT run here (in-game only — §2.3); the reading app handles its own pad. On
this pad the **D-pad is a HAT axis** (`ABS_HAT0X/Y`), not `EV_KEY` — "any button" logic
covers both and gates on PRESS (`val != 0`), since the release arrives immediately after.
Pitstop and input_d share `PAD_HINTS`/`PAD_EXCLUDE` — keep in sync. Pad matching is by
NAME, never node index. All schema/config writes are atomic with read-back verify;
unresolved game → inert TOOLS-only mode.

**Background installs (0.8.4) — an installer and a game are both RPCS3:** installs run out
of process (`bin/etk_install_worker.py` drains a SHM queue, calling Pitstop's own
`_run_install` — no second copy of the verdict-from-the-log contract; default-ON,
`ETK_BG_INSTALL=0`). The laws that make it safe:
- **Identify the emulator by `argv[0]`, never "any argument mentions rpcs3"** — the
  AppImage spawns a dwarfs FUSE helper whose argv carries the image's path; a
  whole-cmdline test read it as a game and made the worker kill its own install on the
  live rig (2026-08-06). This trap bites anywhere a match is made against a whole cmdline.
- **The discrimination law:** a headless installer's argv carries `--installpkg`/
  `--installfw` as **WHOLE argv TOKENS** (`grep -qxE`; a substring test misreads a ROM
  path containing the flag and silently costs the session its telemetry). The Sentry
  ignites only on a NON-installer RPCS3 (a race started during an install still gets its
  row); kills are **PID-scoped** (`pkill -f rpcs3-sa` would take the operator's game down).
- **A game launch outranks an install:** `start_rpcs3.sh` does `rm -rf` + `ln -sf` on the
  config dirs at every launch — the very tree an install writes into — so the worker polls,
  terminates its OWN emulator, requeues at head, toasts `INSTALL PAUSED`. Part-installed
  PKGs are re-runnable, which is why requeueing is safe.
- The queue is **volatile by design** (SHM); installs are operator-initiated and nothing
  resumes itself across a reboot. Retries cap at `MAX_YIELDS` so a false-positive fails
  visibly instead of thrashing. BusyBox `grep` floods the journal on `\-\-` escapes — write
  the pattern `'^(--installpkg|--installfw)$'`. Any change here goes through the harness
  first: `tools/test_install_queue.py` (11 fixture cases) holds sh and Python to the same
  answers.
- Both installers are headless and **log-first verdict**: PKG exits 143 on success.

**ISO first-class + onboarding (0.7.1/0.7.2 — the .pkg-bias closures):** `resolve_game_id`
falls back to games.yml path→serial then `Serial:` from the live RPCS3.log head (a bare
.iso cmdline has no serial). Pitstop's `_iso_onboard_sweep` (default-ON, `ETK_ISO_ONBOARD=0`;
idle-gated, fail-soft): generates a one-line `<stem>.m3u` per ISO (ES's ps3 extension list
is exactly `.ps3 .psn .m3u`); renames `[TAG]`→`(TAG)` (ROCKNIX's `get_setting` regex-escapes
`'()&` but NOT `[`/`]`, so bracketed ROM names silently kill every per-game setting incl.
MangoHud); upserts the MangoHud key against the .m3u filename; golden-seeds
`config_<serial>.yml`. **The golden-seed doctrine (operator, 2026-08-10): the seed is a
SAFE START, not a tune.** A setting earns a place only if it is (a) the emulator's default,
or (b) a generic win with a named mechanism (`MSAA: Disabled`; `Accurate ZCULL stats:
false` + `Minimum Scalable Dimension: 512`, from the bog profiler). A proven-but-
title-specific value is a **DIAL, not a default** (e.g. `Preferred SPU Threads` validated
at 3, but the template ships auto). Do not promote a GT-weighted session majority into the
template — ~86% of ledger weight is one series, and the seed exists for the titles that
are NOT it. Disc/ISO seeds additionally set `Strict Rendering Mode: true`. Seeds are
ledgered as GOLDEN SEED rows; existing configs never touched. **The notebook seed (0.9.0):**
a title that has a shipped `config/config_<ID>.yml` seeds from THAT (ledgered NOTEBOOK
SEED; `ETK_NOTEBOOK_SEED=0` kills it) — the doctrine above governs the TEMPLATE's content,
and a title's own settled tune applied to that title is the "dial", delivered. Found on the
0.9.0 card walk: 45 tunes rode the card and none reached `custom_configs/`.

**HUD work** obeys the DDU strict-lock and glyph law (§2.4). The mode bodies, gauge
animations, and anti-lock gauge history live with the mechanism entry; the operative laws:
Latin-1 only, atomic tmp+mv, raw string, no decorative expansion, `mango_bridge.sh` is the
sole writer.

### A.4 Roadmap & community signals

**Shipped ladder (the method compounds):** v0.1 (05-27) Pitstop+Sentry+vault → v0.2 Stage
III harness → v0.3 Private Paddock + thermal v14 → v0.4 DRIVER tab + tune_tag → v0.5 GTK
Turnip public → v0.6 GTK RPCS3 default + #11912 fix + official-ROCKNIX certification →
v0.7.0 full stack owned, anti-lock default-ON → v0.7.1/0.7.2 perf instruments + ISO
first-class → v0.8.0 (07-22) productization (ISO first-class + delivery triangle + GTK
KERS) → v0.8.3 full-stack edition + osguard → **v0.8.4 Cloud Forge Edition (08-07): every
binary minted on etk-cloud.**

**Live frontier:** the pack front is **CPU/SPU-oversubscription** (peak_load 9.6 on 8
cores; the "GPU-bound everywhere" era is over); resolution lever DEAD in pack racing.
Ranked: access-violation tax fork design (10–12% of cycles in locked GT HD sections —
highest-value KPI lever) · ffs-v5 flip-status force-retire · GRID-B accumulation to N≥3 ·
lap-mapping with 15 s bog samples. Campaign state lives in memory + dossiers, not here.

**Upstream lanes (operator posts all upstream comments):** #11912 psl1ght hardware test
for kd-11 — **TODO (2026-10-01): resolve `GTK_REMAP0_ONE` against the upstream fix.**
RPCS3 closed #11912 on 2026-09-30 with PR #19653 "RSX: Fix cached texture view remaps"
(`1331e307ce`, `texture_cache.h`, 6 lines): the temporary texture cache returned a cached
view without comparing its remap, so a request for ONE got the cached ZERO view. Not in
our tree yet (the fork is based before it). At the next rebase: (1) A/B GT5P on a base
that has `1331e307ce` with `GTK_REMAP0_ONE=0` vs default — if the road stays lit with our
patch off, retire it (workaround → root fix → tear the workaround down) and update the
README's "non-upstreamable patch" lines; (2) square the upstream explanation with the PS3
hwtest ("the console renders black too") before calling either one the root cause
· ROCKNIX audio-race patch not yet reported · aPS3e PRs #122/#127 open · ROCKNIX
EFI fix landed (#2874) · candidates: InputPlumber malformed-udev-remove wedge, DP-sink
default volume, `get_setting []` regex bug.

**On hold / shelved (don't resurrect without an operator pivot):** rig-native installer ·
full hostless-image delivery default · Grid Start cardless installer · "claudomatic"
auto-tuning + pad-movie autonomy (record works; replay injection dead-ends on
InputPlumber's grab).

---

## B. USING THE KIT (debugging a game with it)

### B.1 Collecting telemetry (track-testing protocol)

**The session shape (the SSX campaign is the template):** arm the watch at IDLE → operator
launches and drives → discriminator ladder (one variable per run) → capture on the wedge →
postmortem/ledger verdict. The engineering doctrine, each rule bought with an incident:

| Rule | Incident that set it |
|---|---|
| **Arm first, confirm later** — the auto-catch goes live at idle BEFORE launch; verify while it runs | 2026-06-23: spotter armed 25 s after the race-start hang; frozen telemetry misread as healthy |
| **Fast arming = ONE consolidated ssh call**, pre-staged before the driver is ready | 2026-06-28: a dozen sequential round-trips ≈ 10 min; rig crashed before the watch was up |
| **Dials via the Pitstop DRIVER tab, never a hand-written profile.d** | `_driver_apply` writes the export AND `active_tune.txt` atomically — a hand-write desyncs `tune_tag` and poisons the A/B |
| **Witness-first: no tuning to feel until the feel has a number** | SPURS paradox: operator felt better while every instrument read worse |
| **Verify the LIVE process/artifact** — `/proc/PID/environ`, gdb on the pid, sha256 on staged files | two builds size-collided at exactly 17,064,536 B; an ENOSPC silently kept the old emulator |
| **Pre-commit kill criteria; falsify cleanly and bank it** | GRID on GT5P: mechanism confirmed, fps unmoved → "PROVISIONAL KILL", redirect already named |

**The GPU-wedge capture chain (the crown jewel):**
1. **Arm at IDLE, before launch** — `cat /sys/kernel/debug/dri/0/hangrd > cap.rd &`. The
   node blocks until the *next* wedge; a post-hoc cat captures 0 bytes. A dmesg-only watch
   can never capture the redump — arming is the capture.
2. **Watch dmesg** — the dominant crash class is dmesg-ONLY. `rocknix_spotter_loop.sh`
   runs five detectors: ADRENO (a6xx fault) · **ADRENO-NOFAULT** (hangcheck newer than
   mark with NO fault line — the SSX class, 2026-08-11: forward-progress collapse both the
   fault watch and the SILENT watch are blind to) · SILENT (live_stat staleness +
   `emu_alive()` cmdline-walk, never pgrep; a graceful exit reports `>>> GRACEFUL EXIT`,
   no stub) · NEW CORE / RPCS3 fatal (scans the log's BYTE DELTA since last tick — a fatal
   can land pre-buried under the syscall-stats flush; on a size DROP it re-baselines so a
   relaunch can't re-fire on the previous session's fatal; the core dir is read from
   `core_pattern` — a fixed `/storage/cores` went blind when cores moved to the card) ·
   **EXIT-HANG / EXIT-CRASH** (2026-09-27: the process outlives RPCS3's last shutdown line,
   `gui_application: Deleting old game window`, by `EXITHANG_SECS`; 0.9.0.x left within
   0.5–4.6 s, N=30. Banks threads + kernel stacks + gdb bt, toasts the driver when to R3. A
   core after that line is EXIT-CRASH: core 0.9.1 aborted in a static destructor and the
   "hang" was the kernel writing a multi-GB core to the card — kstack `vfs_coredump`).
   `RESCUE_BREAK=0` keeps the watch up through keepalive rescues for late-session hunts.
3. **Finalize size-stable** — wait ~10 s of no growth, never a fixed timer (a 6 s kill
   truncated a capture to 211 MB undecodable; size-stable got 587 MB complete). Captures
   can still be node-truncated even when size-stable — `rd_repair.py` recovers them
   (synthesize `RD_CMDSTREAM_ADDR` from faultinfo ib1, sized to the FULL containing
   buffer — dmesg `ib1_size` is the *remaining* count).
4. **`.faultinfo` sidecar** — dmesg `fence/status/ib1/ib2` next to the capture; it aims
   the decode at the faulting draw. Write one alongside any manual capture or it is
   structurally-decodable only.
5. **Storm captures are CONCATENATED crashstates — slice before decoding.** On a
   keepalive-absorbed storm the armed cat appends a full crashstate per re-hang (SSX first
   catch: 95 hangchecks → 41 dumps → 5.26 GB). The FIRST dump is the original wedge: find
   the offset past the first ib1+ib2 `RD_CMDSTREAM_ADDR` pair and `head -c` a `.first.rd`
   ON THE RIG (118 MB travels; 5.26 GB doesn't). Verify with `rd_inspect.py`.
6. **Ledger join** — postmortem stamps `gpu_fault_status`/`gpu_fault_fence_hex` (cols
   24–25); `recovery.sh` binds the grim'd frozen frame as `crash_shot` (sway is a separate
   GPU client and still composites the last frame after kernel recovery).

**Warm-cache discipline for any driver A/B:** a new `.so` build-id invalidates the cache;
the vault recompiles at launch BEFORE the menu (no in-game stutter from this). Protocol:
launch once (cold recompile) → graceful-exit to bank the warm driver-matched cache →
relaunch warm and test (true warm-vs-warm).

**Audio sessions gate on card presence first** — a silent-boot session (pre-fix kernels,
§2.4) poisons audio data and masquerades as "audio broken." Detect: `/proc/asound/cards`
empty; RPCS3.log `DeviceID: "auto_null"`.

**Tool inventory:**

| Tool | Catches / does |
|---|---|
| `cockpit` skill (`.claude/skills/cockpit/`) | the live-rig instrument: SEE→READ→DECIDE→ACT; Spotter (read-only) / Engineer (guardrailed tuning) / Driver (opt-in pad injection); adb=Android, ssh=ROCKNIX; `preflight.sh` always first |
| `rocknix_spotter_loop.sh` | THE crash-watch loop (arm at idle; auto-break + capture + classify + self-repair). Use for any "watch until X" task |
| `contact_sheet.sh` | one tar-over-ssh pull → labeled montage of a run's screenshots |
| `grab_bog_sample.sh` | pulls newest bog perf samples + named-hotspot summary |
| `session_postmortem.sh` + `sessions.tsv` | the evidence spine; every claim scores against it |
| `etk_dyno.py` | knob A/B judge over the ledger (KPI-scored, N-disciplined); `--audio` ranks titles by skip/s, DROP/min alongside |
| `blackbox_d.py` + `arm_blackbox.sh` | panic lead-up recorder |
| `bog_profile.sh` | in-race CPU flame-graph, symbolized at capture |
| `etk_drift.py` | OS-migration drift detector (build_id-keyed profile of every ROCKNIX surface ETK touches) |
| `vault_sweep.sh` / `vault_doctor.sh` | Mesa-epoch shader pruning / vault chain diagnostic |
| `probe.sh` / `etk_probe.sh` | crash-report dump (binary-flood-shielded) / 1 Hz thermal-freq CSV |
| `rd_inspect.py` / `rd_repair.py` | redump triage & repair (also deployed on-rig for pre-pull slicing) |
| `cffdump` (etk-cloud `build-decode`) | redump decoder (§B.2); always `--once` |

### B.2 Analyzing telemetry (tooling and demystification)

**Ledger method:** headline = **duration + time-to-crash ceiling**, never raw crash-rate
(the row-unit drifted once — race-attempt vs whole sitting — and crash-rate compares
non-equivalent units); 5-day buckets against the noise floor; **medians/IQR** (a 4 h idle
row drags any mean); ABORTED and bake sessions excluded; every claim carries its N;
`SURVIVED:*` counts as clean. Companion analytics: `dossiers/etk_telemetry/_analyze.py` →
`ledger_timeseries.csv`, `feature_landings.csv`.

**The decode lane (redumps):** `rd_inspect.py` (truncation/section check) → `rd_repair.py`
→ `cffdump --once` **on etk-cloud** (per-tile default = 400 MB of noise; `-D N` for one
draw; `--dump-shaders`/`--bindless` at the faulting draw). Kernel **devcoredumps**
(`.devcd`, auto-expire in 5 min!) decode with `crashdec`, never cffdump (and vice versa).
cffdump lives in a tools-only Meson tree at `/work/mesa-<ver>/build-decode/` inside the
`turnip-rocknix` container — minted on demand, **a build on etk-cloud, so the operator
runs the mint** (§1.1); running the built tool on a capture is analysis (Claude-side,
fine). Match the `mesa-<ver>` tree to the ledger row's `build=` so the decode reads the
right register generation. Redump layout: `[u32 type][u32 size][bytes]`; `RD_GPUADDR=3`,
`RD_CMDSTREAM_ADDR=6`, `RD_BUFFER_CONTENTS=12`. Fault-code decode: `status` =
A6XX_RBBM_STATUS — `00C5*` = query park, `00E5*` = fence park; rptr<wptr = CP stalled with
work queued; zero SMMU faults = hang, not page fault.

**Config-dial semantics worth keeping straight:** `Time Stretching Threshold` is
BUFFER-FILL % (not fps) and is dead unless `Enable Time Stretching: true`; buffer size
absorbs jitter only — sustained production deficit is what time stretching exists for.

**Evidenced capture sets (what the method has decoded):** the 787B boss (armed-first +
size-stable → ONE depth-CCU-resolve wedge, lap-4/5 trigger, N=3) ·
`survive_00E51485_20260705` (first full-stack survive, race finished CLEAN) ·
`suzuka_wedge_1783305651` (wedge class #3 discovered live; the 58 MB devcd salvaged
seconds before expiry) · `defeat_1783367968` + `hslrev_wedge_1783369769` (class #4 found
twice in one evening, cross-title → ffs-v3 at N=2) · the env bomb (journalctl `Argument
list too long` → one-line fix onto the live wedge, Sentry resurrected mid-game,
`23df9d2`).

### B.3 The limits and skews of the data (confront them, every campaign)

- **The noise floor is huge:** GT5P clean-run range 77–2886 s. A single clean race — even
  a Gold Trophy — is variance, not a cure (bit us twice). **N≥3 before any crown**;
  contemporaneous control; saturated-vs-saturated.
- **Bake sessions lie:** a 7,423-shader run logged fps 30.8 that was really compile-stall
  cadence (real warm run: 20.0). Only warm runs (shd≈0) count for feel/fps. **They lie about
  crashes too (2026-10-27):** the first launches of a new core on a cold boot died while rebuilding
  the driver pipeline cache and the first warm run looked like a cure; it was not.
- **A GPU fault is not a death (2026-10-27).** The keepalive keeps the context on every a6xx fault;
  the emu dies only when RPCS3's FIFO never resumes (ETK RSX watchdog → ledger `RECOVERY`); a rescued
  fault is `SURVIVED` with `r=` rescues. Judge runs by those columns, never by "a fault line appeared".
  **Read the title's own baseline first:** GT5P on car12 carries 3–10 rescued faults per 10–30 min
  session (~1 per 2–3 min); HD Concept's distinguishing fact is that its faults rarely rescue (FIFO
  empty after the reset) — dossier `Audio_Crunch_HDConcept_20261027.md`. The ledger's epoch column is
  the row's WRITE time (session END).
- **Attribution outranks narrative:** verify `active_core`/`tune_tag` names the test
  BEFORE interpreting a run. An unattributed row is a diary entry, not evidence.
- **Attract-mode runs are invalid for crash-class studies** — the fault is
  live-race-path-specific (attract survived 1200 s+ where racing crashed in ~2 min).
- **Audio underruns are forensically invisible:** RPCS3 zero-fills silently (no log line
  at any level). Audible stutter leaves NO trace; objective measurement requires the
  fork-side counters (`aud=` col). **So are whole-block drops** (ARMSX3 `14e740513`): a
  5.33 ms block that does not fit the ring is discarded — a click with `ur=0`, the GT5P
  signature. Drop-counter builds append `drop=` (per guest boot, after `buf_ms`); a cell
  without it is UNKNOWN, never 0. **`sil=` is the sub-native-fps crunch** (car12
  2026-10-27, GT HD Concept at ~51 fps: `sil` ~40/s tracking the frame deficit, `ur`/`drop` 0;
  the game fills audio once per frame and stock cellAudio ships every unwritten 5.33 ms
  period as silence, which also keeps the ring full so time stretching never engages).
  Core 0.10.2 conceals those periods (`GTK_AUDIO_CONCEAL`, kill-switch `=0`) and appends
  `conc=` after `drop=`; a cell without it is a pre-conceal build, never 0. `etk_dyno.py --audio` prints DROP/min over the carrying
  cells only, with their own N; `tools/test_audio_stat.py` pins both line formats.
- **Observability bias (operator doctrine, 2026-06-12):** shader-storm pain filters which
  games stay in player rotation, so community evidence systematically under-represents
  exactly the titles ETK exists for. Absence of community reports on a shader-heavy-title
  bug is WEAK evidence of absence; weigh on-rig telemetry over compatibility lore.
- **The format axis hides bugs from fixers:** .pkg = DRM-spawn (EBOOT→EMAIN, TWO ppu/
  pipeline caches, scattered dev_hdd0 reads, `.rap`, `CELL_ESRCH` smell) vs .iso = direct
  boot (one cache, one 19 GB streaming read, decrypted image, `CELL_ENOTMOUNTED` smell).
  A teardown-save cache fix would have *appeared correct* on .iso and silently failed on
  .pkg. **Any emulator/cache/install fix is validated on BOTH models before being called
  done.** Untested path: an update-PKG over a disc-image base game.
- **Fix verdicts come from the operator's screen; mechanism from the log.** Rule out our
  own code before blaming hardware.

---

## C. RELEASING THE KIT (preparing to ship)

### C.1 Public-facing voice
Changelogs and UI copy are for real users: plain language, what-it-does-for-you, fail-soft
framing ("it still plays"). Expertise ships **as defaults** with kill-switches, not as
settings homework. Jargon and mechanism stay in this manual's A/B sections and the
dossiers. **Changelog contract:** `CHANGELOG.md` is canonical and gets the `[X.Y.Z]`
section; the release body EMBEDS it in a `<details>Full changelog</details>` block — v0.8.0
did only the release half and the repo file silently lost a release (backfilled at 0.8.1).

### C.2 Evidence with visual impact
Claims ship with their chart: `tools/chart_library.py` renders the ledger-derived
timeseries (feature-landing dates joined to per-day stability) and the README's dyno
section carries the N-disciplined verdicts. Every public number traces to a ledger query
someone could re-run; charts carry their N and their date window.

### C.3 The naming system (thematic metaphors)
Innovations ship under the racing metaphor, mechanism named beside it: **anti-lock**
(the GPU-wedge net stack), **KERS** (sync-economy cycle reclaim), **DDU** (the HUD),
**Pitstop / DRIVER / POWER / PADDOCK** (the app surfaces), **the vault** (shader bank),
**Fable's Challenge** (the KPI), **Garage-to-Car** (the roles), **TREADWEAR** (SD-card
wear — the tyres, the rig's one consumable; mechanism `tools/card_doctor.py`). In A/B sections:
mechanisms before metaphors. In user-facing copy the metaphor leads — it is how expertise
reads as a feature instead of a warning label.

### C.4 Packaging consistently for user trust (the release cut)
Full procedure: `dossiers/ReleaseRunbook.md`. The order of operations:

1. **First, walk §0's surfaces on the ARTIFACT itself** — flash the card, open the DRIVER
   tab, confirm the catalog is all there and the boot string names this release. A host
   install re-fetches everything and will hide a crippled image.
2. **The gates:** `tools/release_sanity.sh` (law #8 filename gate: version-only artifact
   names, digits/dots only — `-audiofix0` shipped once in a published kernel; never again)
   + `test_installers.py` + `test_paddock.py` + `test_notify.py` + `test_install_queue.py`
   + `test_stack_tag.sh` (ledger r-component parses every core lineage's banner;
   stock stays `r?` — the honest tell) + asset shas + pseudonym/PII sweep.
3. **ALL FOUR assets ship on EVERY release even when unchanged** — `install.sh` fetches
   from `releases/latest/download`, and publishing moves `latest`, so a missing asset
   breaks every fresh install. `APP_VERSION` == the tag (load-bearing: self-update
   compares them).
4. **Publishing is the third bytes-to-atoms threshold (§1.1)** — the operator cuts the
   tag, creates the release, uploads the assets.

**Two catalogs, one rule (operator, 2026-12-02 — fewer distributed binaries):** each
release ships `[default, one more]` per catalog, plus STOCK (ROCKNIX's own, never
distributed); older builds stay downloadable from the older releases that carried them.
TURNIP = exactly two drivers, `[default stable, latest dev]`: `DRIVER_CATALOG[0]` =
the default = the manifest's pin; the second is the dev arm (a `-rc/-devel/-beta/-alpha`
build or a newer Mesa minor series). Both ship as release assets (a dropped asset is
unfetchable for every fresh install).
Devel builds name their base as `26.X.0-devel-YYYYMMDD-<sha>` (date first so the DRIVER
tab's lexical sort is chronological; sha for exact rebuild) — the trailing `gtk_0.N` is the
fork GEAR-SERIES generation and never bumps for a base re-pin (`drivers/README.md` Naming;
`-e40d93a` is the one grandfathered sha-only name).
RPCS3 CORES = install.sh `CORE_CATALOG`, `[default, previous release's default]` (kept for
regression tests), both published, both fetched by install.sh STEP 6.552; its first entry IS
the default (no separate certified pin since 2026-12-02). `rpcs3-EXP-*` probes are campaign-transient, never in the list, and loudly
NOTEd by the gate — retire them when the campaign ends. Changing the driver pair means changing **FIVE places** (they had
drifted for two releases): `install.sh DRIVER_CATALOG` · `install.sh driver_sha()` ·
`config/gtk_stack.json` · the image-build default · the PowerShell `$driverCatalog` block
(**generate it, never sed it** — a hand-edit leaves the old sha attached and fails every
Windows fetch). The core pair the same way: `CORE_CATALOG` · `core_sha()` · the manifest ·
the image-build `APPIMAGE` default · the PowerShell `$defaultRpcs3` pair (the port fetches the
default only). `release_sanity.sh` gates them all; `release_v<ver>/draft.sh` uploads exactly
these lists. **The card bakes the WHOLE driver catalog** (one core: the default),
and any catalog change requires an image rebuild.

---

## F. FALSIFIED & RETIRED (never re-propose; the disproof is the asset)

ramoops/RAM-backed pstore on SM8250 (DDR scrambling re-keys per reset; efi_pstore persists
nothing) · the autostart/MangoHud race (disproven 2026-06-01 — they never share a time
window; re-run with `tools/probe_autostart_race.sh`) · the five boss-avoidance angles
(rtalign, CCU cache-cap, dsbypass/dsany, Patch #1 WFI, Patch #2 discriminator) ·
SPURS-ladder for audio · Thread Scheduler config on ARM (source-proven no-op) ·
noconstcheck · max_map_count · EVIOCSABS trigger cal · GRID as the GT5P pack fix ·
MangoHud as the teardown murderer · "Android survives" as a solution (diagnostic only) ·
non-Latin-1 HUD glyphs · mako image rendering · attract-mode trials for crash classes ·
SRM-on-disc for the ISO stutter · "mako has no progress widget" (it does — §A.3) · "no
headless install" (`--no-gui` ≠ `--headless`) · zfunc theory for road flicker (retracted;
console renders black too) · FIFO fetch-accuracy/reordering combos for RR7 (2026-08-21:
every rung worse than stock Atomic, menus unreachable — the fault is not FIFO ordering;
the PPU-decoder interpreter A/B is the indicated probe when RR7's turn comes) ·
`smartctl` through a USB card reader (2026-09-04: `-d scsi` stalled the Norelsys NS1081
bridge → kernel USB reset → an 80-minute card_doctor scan died on the probe's timeout; USB
readers expose no SMART anyway — card health is measured, never queried) · `ln -sfn` as the
vault self-loop fix (2026-06-21; the loop came back twice under it — `-n` only guards a
symlink, and the loop entered through a real dir Mesa recreated in a missing-link window.
Root cause and fix: §2.4).

---

## Q. QUICK REFERENCE

- **Repos:** `origin`=github.com/mercurious/etk · sisters: rocknix-gtk / etk-turnip-gtk /
  etk-rpcs3-gtk · aPS3e fork: mercurious/aps3e · `garage`=private, never to origin ·
  `dossiers/`=private clone, citations dangle by design.
- **Rig paths:** `ETK_ROOT=/storage/games-internal/roms/etk` · vault symlink
  `/storage/.cache/mesa_shader_cache` · RPCS3 configs
  `/storage/roms/bios/rpcs3/custom_configs/config_<ID>.yml` · saves
  `.../dev_hdd0/home/00000001/savedata/` (not the global `dev_hdd0/savedata` — that
  anchors empty vmc volumes) · `/storage/roms` == `/storage/games-internal/roms` on this
  single-card device (`games-external` is the second slot on two-slot devices).
- **The live process is `AppRun.wrapped`** (`rpcs3-sa` is a launcher stub). ⚠️ `pgrep -f`
  self-matches its own shell; `pgrep -x AppRun.wrapped` observed EMPTY for whole live
  runs — gate on `live_stat` freshness or cmdline-walk `/proc` and read each `environ`.
  **RPCS3 rewrites its config on exit** — edit `input_configs/`/`custom_configs/` only
  with RPCS3 closed.
- **Host dirs:** `state/` = Tier-B rig mirror · `vault/` = host shader vault ·
  `manual_forensics/` = wedge capture sets · build trees `~/rocknix-gtk`,
  `~/rpcs3-linux-build`, colima containers · `drivers/` gitignored (`drivers/android/` is
  aPS3e-only bionic — never sweeps).
- **Golden diagnostics:** `journalctl -u etk.service` (Sentry) · `dmesg | grep -E
  'a6xx|hangcheck|context_keepalive'` (wedges/rescues) · `tail sessions.tsv` (a wedged row
  is written BY R3/postmortem — don't look pre-recovery) · `/proc/PID/environ` (dial
  ground truth) · `stat -c %s /usr/lib/libvulkan_freedreno.so` (live driver — vulkaninfo
  lies) · **the card itself:** `tools/card_doctor.py` (card in the host's USB reader;
  `survey`/`files` unprivileged, `scan`/`write` need `sudo` → the operator runs them;
  verdict card + `state/card_doctor/<run>/report.md`; USB exposes no SD health registers,
  so health is MEASURED — errors, two-pass hash agreement, latency tail, write class;
  discriminate reader-vs-card with `--baseline` from a known-good card in the same reader) · **moving a card between cars:** `tools/card_transplant.py plan|apply` · **moving a game between cars:** `tools/tow.sh --from A --to B ID` (§0 TOW; USB-C car to car, WiFi fallback) · **seeing a car's screen:** `./onboard [--panel|--wheel|--snap OUT.png|--ring DIR]` (§0 ONBOARD; the car on the USB cable; beside the Engineer's one-shot `pitlink.py` taps, first `python3 tools/pitlink/pitlink.py serve &` — the held wheel — or the window refuses the wheel between taps and shows nothing in-game) · **encoder up?** `bin/etk_vpu_fw.sh verify` on the car
  (§0 CARD TRANSPLANT; apply needs `sudo` → the operator runs it).
- **BusyBox laws (POSIX only):** no `--long-options`, `grep -P`, `find -printf`,
  `find -regex`/complex `-exec`, `du -h` (use `-k`/`-m`), `stat --format` (use
  `readlink`) · **`cp -rn` is a silent no-op AND `tar -xkf` ABORTS at the first existing
  file** (both cost live data-loss bugs; content-addressed merge = plain `tar -xf` +
  verify the count) · `awk` for float math (`sh` can't do decimals; `bc` may be absent) ·
  foot has `-F` not `-f`.
- **Forge:** `./forge.sh [lanes] [--status|--force|--local|-v]` — OPERATOR RUNS IT (§1.1).
  Common case `./forge.sh image`. A run that finishes in seconds built nothing. Base-bump
  mints: node fetch first (`armsx3` remote) + the preflight UNKNOWN-changes reset — walk
  §A.1's mint-loop list before the handoff.
- **Core across titles (car8 lift):** `tools/autopilot/core_matrix.sh OUT SERIAL:CORE:MACRO:N|A-B ...`
  pins each run's core in car8's `core_map.tsv`, cools, runs one `gt5_trial`, records ledger row + new
  `cores/` files in `OUT/matrix.tsv`, restores the map. Never kill it mid-run (the trial survives it, the
  map is restored under the live game). GT5P route = `gt5p_hsr_drift.macro` / `gt5p_disc_hsr_drift.macro`
  (frame-driven `settle`/`wait_motion` + L3 wake: GT5P menus auto-hide). `CoreXTitle_0101_20261025.md`.

---

*v1.0, 2026-08-11: restructured onto the A/B/C modality spine and absorbed the retired
`AI_MANIFEST.md` (per-law dispositions in the synthesis commit message). §0 is the charter;
verify manual-only claims against code before building on them.*
