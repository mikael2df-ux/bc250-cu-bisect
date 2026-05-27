# bc250-cu-bisect

Tools and method for finding defective WGPs (Work Group Processors) on the AMD BC-250 GPU after the 40-CU unlock, so games run stable at 38 CU instead of crashing at 40 or being stuck at 24.

## What is the BC-250?

The BC-250 is a salvaged PlayStation 5 APU (Cyan Skillfish, gfx1013, RDNA2 family) sold by AMD as a compute accelerator. Layout:

- 2 Shader Engines (SE)
- 2 Shader Arrays per SE (SH)
- 5 WGPs per SH
- 2 CUs per WGP
- **Total: 40 CUs**

Sony's harvest config disables 8 CUs by default, leaving the chip at **24 CU**. The 40-CU unlock patch (`bc250_cc_write_mode=3` in the patched amdgpu module) overrides Sony's harvest mask and exposes all 40 CUs — but most chips have one or two genuinely defective WGPs that crash games or compute workloads. This repo finds them.

## TL;DR — result on this chip

```
options amdgpu bc250_cc_write_mode=3 disable_cu=0.1.3
```

- Method: live SPI-mask bisection while running OCCT 3D
- Defective WGP: **SE0.SH1.W3** (CUs 6,7) — confirmed by reproducible black-screen on inclusion, stable on exclusion
- Final config: **38 CU stable** (40 - the bad WGP's 2 CUs)
- Time to find: ~5 mask flips, no reboots required

## Files

```
scripts/
  bc250-mask-apply.sh        Live SPI-mask helper. Flip per-SH WGP masks at runtime via UMR, no reboot.
  bc250-cu-mask.sh           Generate/install /etc/modprobe.d/bc250-40cu-selective-mask.conf from findings.
  bc250-cu-live-loo.sh       Automated leave-one-out across all 20 WGPs using bc250-graphics-verify.
  bc250-graphics-verify.sh   Vulkan graphics-pipeline determinism test (vertex+fragment+ROP). ~2.5s per pass.
  bc250-compute-verify.sh    Vulkan compute-pipeline determinism test. Misses some flakes that graphics catches.

modprobe.d/
  bc250-40cu.conf                    Base 40-CU unlock options (no selective mask).
  bc250-40cu-selective-mask.conf     Selective mask installed on this chip — disable_cu=0.1.3.
```

## How to use on a fresh BC-250

The chip you're working with may have a different defective WGP. Recommended path:

### 1. Prerequisites

Patched `amdgpu` with `bc250_cc_write_mode` parameter (the 40-CU unlock — install from
[bc250-amdgpu](https://github.com/mikael2df-ux/bc250-40cu-unlock) or your distro's BC-250 package),
plus:

```bash
# Arch / CachyOS
paru -S umr vulkan-headers vulkan-tools mesa
# (umr = User Mode Register debugger for amdgpu — required for live SPI writes)
```

### 2. Confirm 40 CU is unstable

Boot with `/etc/modprobe.d/bc250-40cu.conf` containing `options amdgpu bc250_cc_write_mode=3` and nothing else. If a 3D game or OCCT 3D crashes the system to a black screen, you have a defective WGP and bisection will help. If 40 CU is stable for you, you don't need this repo.

### 3. Run an OCCT 3D session (or any reliable crasher)

Start your reproducer. Then in a TTY (Ctrl+Alt+F3), run live mask flips:

```bash
sudo ./scripts/bc250-mask-apply.sh show                      # confirm baseline 0x1F all SHs / 40 CU
sudo ./scripts/bc250-mask-apply.sh 0x07 0x07 0x07 0x07       # 24 CU — known-stable Sony stock equivalent
sudo ./scripts/bc250-mask-apply.sh 0x0f 0x0f 0x0f 0x0f       # 32 CU
sudo ./scripts/bc250-mask-apply.sh 0x0f 0x0f 0x07 0x07       # 28 CU — half of W3s on (SE0 only)
# ... continue bisecting
```

Each `bc250-mask-apply` write hits the live `mmSPI_PG_ENABLE_STATIC_WGP_MASK` register via UMR. The dispatcher picks up the new mask within microseconds; in-flight waves finish on whatever WGP they're on. No reboot, no driver reload.

**Critical safety rule:** never write `0x00` for a SH mask while live. Disabling a SH entirely hangs the display stack (the driver assumes it's there). Minimum safe value is `0x01` (one WGP per SH).

Bisection strategy that worked on this chip:

1. Verify 24 CU stable (`0x07 0x07 0x07 0x07`)
2. Try 32 CU stable? (`0x0f 0x0f 0x0f 0x0f`) — if no, the bad WGP is among W3 in one of the four SHs
3. Cut by SE: `0x0f 0x0f 0x07 0x07` — if stable, bad in SE1; if hangs, bad in SE0
4. Cut by SH: e.g. `0x0f 0x07 0x07 0x07` — narrows to one specific (SE,SH,W3)
5. Sanity check: full mask with only that WGP off, e.g. `0x1f 0x17 0x1f 0x1f` for SE0.SH1.W3 — should be stable (38 CU)

### 4. Persist the finding

```bash
sudo ./scripts/bc250-cu-mask.sh --bad 0.1.3 --install
```

This writes `/etc/modprobe.d/bc250-40cu-selective-mask.conf` and rebuilds the initramfs (mkinitcpio / update-initramfs / dracut auto-detected). After reboot the kernel applies the mask at module load.

**gfx_v10 quirk:** `disable_cu=SE.SH.N` is documented as a CU index, but on gfx_v10 the kernel parses N as a **WGP** index (0-4), not a CU index (0-9). Values N>=5 silently no-op. `bc250-cu-mask.sh` accepts WGP indices via `--bad` (recommended) or CU indices via `--bad-cu` (it converts).

## Optional: automated leave-one-out

`bc250-cu-live-loo.sh` cycles through all 20 WGPs disabling one at a time and runs `bc250-graphics-verify.sh` per iteration. Total ~10 minutes. Output goes to `/var/lib/bc250-cu-live-loo/results.tsv`.

```bash
sudo ./scripts/bc250-cu-live-loo.sh run
sudo ./scripts/bc250-cu-live-loo.sh show-results
```

**Caveat:** on this chip the leave-one-out signal was misleading — the headline "best baseline" run produced 796 errors, but later baselines produced 8 errors with no config change. The LOO defect signature was a one-shot artefact of GPU thermal/power state at first run. **Direct OCCT bisection turned out to be the reliable method on this chip.** LOO is included for completeness and as a pre-screen, but trust crash-based bisection over verify-error counts.

## Methodology summary

What worked:

- Live SPI mask flips via UMR (no reboot, ~1 second per try)
- Real workload (OCCT 3D, games) as the failure detector — synthetic verify is too lenient
- Bisection by SE first, then by SH within the suspect SE
- Always keep ≥1 WGP per SH (avoid 0x00 SH mask)

What didn't work or misled:

- LOO with synthetic Vulkan verify (`bc250-graphics-verify.sh`) — produced spurious "candidate" lists that didn't reproduce
- `bc250-compute-verify.sh` alone — misses graphics-pipeline-only flakes
- Treating `disable_cu` as a CU index — silently no-ops for indices ≥5

## Hardware register reference

| Register | Address (gfx1013) | Purpose |
|----------|-------------------|---------|
| `mmCC_GC_SHADER_ARRAY_CONFIG` | per-SH | Sony's harvest mask (read-only at runtime; the unlock writes it once via PCIe before driver init) |
| `mmGC_USER_SHADER_ARRAY_CONFIG` | per-SH | Where `disable_cu` ends up; ORs with the harvest mask |
| `mmSPI_PG_ENABLE_STATIC_WGP_MASK` | per-SH | **Live-controllable** WGP enable bits. Bit N = WGP N. 0x1F = all 5 on. |
| `mmRLC_PG_ALWAYS_ON_WGP_MASK` | global | Power-gating override; we keep it 0x1F |

The unlock patch sets all three to all-WGPs-on at module load. Live bisection writes only `mmSPI_PG_ENABLE_STATIC_WGP_MASK`.

## Credits

- 40-CU unlock: [mikael2df-ux/bc250-40cu-unlock](https://github.com/mikael2df-ux/bc250-40cu-unlock)
- Live SPI-mask idea: [WinnieLV/bc250-cu-live-manager](https://github.com/WinnieLV/bc250-cu-live-manager) — they require driver coordination; we skip it for one-shot bisection
- UMR: https://gitlab.freedesktop.org/tomstdenis/umr

## License

MIT
