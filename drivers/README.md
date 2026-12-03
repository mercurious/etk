# ETK Turnip driver catalog (staging)

This directory stages the Mesa/Turnip (and other Vulkan) driver builds ETK can
test. **Binaries here are never committed** (see `.gitignore`) — this is a local
staging area, same precedent as `vault/`. Only this README is tracked.

## The hard split: ROCKNIX glibc/msm vs Android bionic/kgsl

A Vulkan driver `.so` is built against **one** OS/ABI and cannot cross over. ETK
spans two targets, so the catalog is split:

```
drivers/
├── *.so            ← ROCKNIX ICDs (glibc + Wayland/DRM/msm). The Pitstop
│                      DRIVER-BUILD selector binds ONE of these over
│                      /usr/lib/libvulkan_freedreno.so on the RPCS3 rig.
│                      SONAME: libvulkan_freedreno.so
│                      NEEDED: libc.so.6, ld-linux-aarch64.so.1, libwayland-*, libdrm.so.2
└── android/        ← Android adrenotools packages (.adpkg.zip; bionic + kgsl).
                       For the aPS3e-on-Android side ONLY — loaded via aPS3e's
                       in-app adrenotools driver picker, NOT this selector.
                       NEEDED: libc.so, libcutils.so, libhardware.so, liblog.so,
                               libnativewindow.so  (Android framework libs)
```

**Why they don't cross:** the Android forks link Android framework libraries
(`libcutils`, `libhardware`, `libnativewindow`, `liblog`, bare `libc.so`) that
do not exist on ROCKNIX; the ROCKNIX driver links glibc + Wayland/X11/DRM that
do not exist on Android. Dropping an `android/*.so` into the ROCKNIX bind catalog
would fail to load — a *wrong-OS* failure, not a *bad-for-PS3* one. Keep them
segregated so a benchmark never confuses the two failure modes.

The install.sh staging glob is `drivers/*.so` (top level only), so `android/`
is never swept into the ROCKNIX catalog.

## This directory IS the catalog

Drop a ROCKNIX glibc/msm `.so` in here and `install.sh` stages it — no allowlist
to edit, no sha to register. The on-rig catalog **mirrors** this directory, so
moving a build out of it retires it from the rig too. Retire with
`mv <build>* drivers/retired/` (outside the top-level `*.so` glob; one `mv` reverses it).
A rig whose DRIVER-tab selection is retired binds **stock** from then on: the bind
resolver rewrites `selected` to `stock` and `install.sh` warns. Pick another build
in the DRIVER tab and reboot.

Use this rather than `scp`: hand-pushed files are wiped by the next reinstall.

`DRIVER_CATALOG` in `install.sh` is the **shipped catalog** and the bootstrap
manifest, not a gate. This directory is gitignored, so a fresh clone starts empty
and those builds are fetched from the latest GitHub release and sha256-verified
(a *download* can truncate or be swapped — a local build you made is never
checked or touched). A normal user install therefore ends up as "stock + the
two shipped drivers"; an operator with local builds just has more in the catalog.

**The release ships exactly two drivers** (operator, 2026-12-02 — the catalog is
no longer cumulative, and no longer "certified" — the first entry is simply the default): `[latest stable, latest dev]`. The first is the
default (== the `gtk_stack.json` turnip pin); the second is the dev arm, a
labelled pre-release (`-rc`/`-devel`/`-beta`/`-alpha`) or a newer Mesa minor series
(`26.2.8` + `26.3.1` is a valid pair). `tools/release_sanity.sh` gates the shape.
Older drivers stay downloadable from the older releases that carried them: to
run one, download it into this directory and re-run `install.sh`.

> This was previously an allowlist that pruned anything uncertified off the rig.
> That came from the 0.5.0 productization commit and was a *release-packaging*
> concern applied at install time, which also blocked local experimentation —
> backwards, since a build has to run on the rig before it can earn
> certification. Curate the shipped catalog via what goes in the release.

## Naming: the livery, and how devel builds order

`[house]_[driver]_[os]_[base-version]_[game-target]_[fork-version]` —
`etk_turnip_rocknix_26.2.1_gtk_0.7.so`. The trailing `gtk_0.N` is the **fork
patch-series generation**: it moves only when the gear series itself changes
(0.6 → 0.7 was the bit-allocation fix below), never for a base re-pin — two
devel builds at different Mesa pins legitimately share one `gtk_0.7`.

**Devel builds carry their pin date in the base-version field** (since
2026-08-31): `26.3.0-devel-YYYYMMDD-<sha>` — the date makes the DRIVER-tab
chooser (a lexical sort) list them chronologically, and the sha stays the
exact rebuild pointer (`git checkout <sha>` upstream). One grandfather:
`26.3.0-devel-e40d93a` (pinned 2026-08-07) keeps its sha-only name — it is
published under it and ledger rows attribute to it.

## Current catalog (0.12.0)

| Build | Base | Status | Notes |
|---|---|---|---|
| `etk_turnip_rocknix_26.2.2_gtk_0.7.so` | mesa-26.2.2 | **default** (v0.9.0 – v0.12.0) | `DRIVER_CATALOG[0]` == the `gtk_stack.json` pin; what self-update and the flashed card take. Kept for 0.12.0 on the GT5P A/B (2026-12-02, core 0.12.0): 2 rescued hangs in 578 s, against 9 in 655 s for `26.2.8_gtk_0.9`. |
| `etk_turnip_rocknix_26.3.1_gtk_0.9.so` | mesa-26.3.1 | dev arm | Forged 2026-12-02 on etk-cloud (forge run 20261202-212810); embedded `git-1c8e063802`. 6/9: 0002–0004 skipped (dead gears, registered-but-inert); 0008 from `patches/rebased/26.3/`. **No `dsbypass`/`dsany` on this build.** |

`26.2.8_gtk_0.9` (same forge run, 9/9, sha `f489ceef…`) stays on this host as an experiment and is never published. Its GT5P
race fps matched the default's (fps_med 23.4 vs 24.3), but it hung in bursts, like `26.2.3_gtk_0.9` on 0.11.0. The cause is being bisected
with a 26.2.8 build that leaves out patch 0009. `26.3.0-devel-20260902-c0682c5_gtk_0.7` (the previous dev arm) is in `drivers/retired/`.

Off the catalog since 2026-12-02 (in `drivers/retired/` here; downloadable from v0.11.0 and
earlier releases): `26.2.1_gtk_0.7` (unvalidated), `26.2.0_gtk_0.7` (previous default,
v0.8.5–0.8.7), `26.3.0-devel-20260821-d2e56df_gtk_0.7` (the late-August daily driver),
`26.3.0-devel-e40d93a_gtk_0.7` (sha-only name, grandfathered), `26.2.0-rc3_gtk_0.7`,
`26.1.6_gtk_0.7`, `26.1.3_gtk_0.4` (the original track-validated build), and the local
`26.2.3_gtk_0.7/0.8/0.9` experiments (never published).

Retired: `gtk_0.1`, `gtk_0.2`, both `gtk_0.5` (2026-07-30) and both `gtk_0.6` (2026-08-03).

- **0.5** shipped with `TU_ETK_QUERY_SURVIVE` defaulted OFF.
- **0.6** predates the gear-registry decoupling. The **26.2 build of 0.6 had a real defect**:
  ETK's bits were hard-coded from 37, and upstream took bit 37 in 26.2
  (`TU_DEBUG_COMPUTE_ROUND_ROBIN`), so `sddepth` and `computeroundrobin` were the same bit and each
  enabled the other. C permits duplicate enum values, so it compiled clean and shipped in v0.8.3.
  **Any `sddepth` measurement taken on a 26.2 `gtk_0.6` driver is contaminated** — discard it. The
  `zlatez` A/B used a different bit and is unaffected, as are all 26.1 builds (bit 37 was free
  there). Fixed in 0.7: `ETK_GEAR_BIT` allocates from 63 downward so upstream and ETK grow toward
  each other and can only meet visibly. See the fork's `PATCHES.md`.

Ledger rows naming a retired build stay meaningful and correctly attributed — they simply no longer
have a binary to re-run.

> **Switching off a retired build.** `install.sh` prunes a retired build from the rig even when
> it is the DRIVER tab's current selection (it keeps the selection only while this directory
> still holds it). The rig then binds stock Turnip and `selected` reads `stock`; pick a build in
> the DRIVER tab and reboot before the next A/B.

> **Why the 0.5 → 0.6 bump rather than rebuilding 0.5 in place.** That ledger row already attributes
> a session to `26.1.6_gtk_0.5`. Reusing the name for a binary that behaves differently would make
> the recorded row ambiguous — exactly the problem the `build=` tag exists to prevent. Version
> numbers are cheap; ambiguous history isn't.

Every build from 0.4 on self-identifies — `vulkaninfo | grep driverInfo` reports
`Mesa <ver> (git-<sha>) ETK-GTK`, and `session_postmortem.sh` folds the loaded
build into the ledger's `tune_tag` (`build=26.1.6_gtk_0.5;tu_debug=…`) so
`etk_dyno` scores each driver as its own arm rather than pooling them.

## What belongs where

| Slot | Target | ABI | How to get it |
|---|---|---|---|
| ROCKNIX stock Turnip | RPCS3 rig | glibc/msm | already on-device; the selector's synthetic `stock` (no file) |
| Official Mesa Turnip (bumped) | RPCS3 rig | glibc/msm | build from Mesa source for ROCKNIX (`scripts/build_rocknix.sh`) |
| ETK GT/LSD patch forks | RPCS3 rig | glibc/msm | our builds → `drivers/*.so` |
| MrPurple / K11MCH1 / Whitebelyash forks | aPS3e Android | bionic/kgsl | `drivers/android/` (see its MANIFEST) |

To put the popular Android forks on the **same** RPCS3-rig footing as our fork,
their Mesa source revision must be **re-compiled for ROCKNIX glibc/msm** — which
nobody ships (the whole reason a PS3/GT-tuned ROCKNIX Turnip fork is warranted).
