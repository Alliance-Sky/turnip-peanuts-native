# Turnip Peanuts Native — Maintainer & Contributor Guidelines

Verified guardrails for maintaining `build_turnip_8gen3.sh`, `.github/workflows/build_turnip_8gen3.yml`, `README.md`, and `pgo/` in `Alliance-Sky/turnip-peanuts-native` without introducing regressions across Adreno A6xx, A7xx, and A8xx (Gen 8) builds.

## 1. Hard Invariants (Do Not Break)

Every commit must preserve these verified invariants from the live build pipeline and past regressions. Never reintroduce a reverted workaround without a proven root-cause fix and multi-device verification.

| Area | Rule / Invariant | Why (Verified Source / History) |
| :--- | :--- | :--- |
| Driver soname & `meta.json` | Keep `LIB_NAME="vulkan.ad0xxx.so"` (`patchelf --set-soname` + `meta.json` `libraryName`). | Peanuts Native's `vka_driver.c` requires a `vulkan.ad0` prefix to auto-set `FD_DEV_FEATURES=enable_tp_ubwc_flag_hint` (`V@ >= 700` → `1`, `V@ < 700` → `0`). Renaming it broke Adreno 740 (`520e5c7`). |
| A740 / A7xx UBWC | Do **not** hardcode `enable_tp_ubwc_flag_hint` or reintroduce the `CP_REG_RMW` UBWC patch (`d6d8f92`). | Caused graphical corruption and second-screen flicker on `V@0676` Adreno 740 devices such as AYN Thor Max (`520e5c7`). |
| A8xx (Gen 8) swapchain UBWC | Do **not** set the A8xx UBWC swapchain usage bit (`0x10000000`). | Caused striping artifacts on Adreno 8xx devices such as Adreno 825 (`654fd3f`, Issue #4). |
| Per-variant isolation | Keep `VARIANT=standard` (A6xx/A7xx, `SDK_VER=31`, `armv8.2-a+fp16+dotprod`) and `VARIANT=gen8` (A8xx, `SDK_VER=34`, `armv8.6-a+fp16+dotprod`, no SVE/SVE2) strictly separated. | Prevents Gen 8 workarounds or API 34 symbols from breaking A6xx/A7xx (and vice versa). |
| Required Peanuts tunings | Preserve: (1) `kgsl_syncobj_merge` MR 44838 guard, (2) `KGSL_CONTEXT_PWR_CONSTRAINT` in `kgsl_submitqueue_new()`, (3) small-GMEM `disable_gmem = True` on A710/A720/A722 and A810/A812/A829, (4) `u_gralloc_fallback.c` `numInts >= 2` UBWC guard, and (5) strict IEEE FP (no `-ffast-math`). | Required for `DM_VK_GPU_FLOOR`, flicker-free small-GMEM rendering, newer Qualcomm gralloc UBWC detection, and shader accuracy. |
| Binary & ZIP verification | Never remove the `llvm-readelf` `HMI`/`vk_icdGetInstanceProcAddr` export check, `DT_NEEDED` printout, or `meta.json` validation (`schemaVersion: 1`, name ≤ 64 chars, flat ZIP). | Matches Peanuts Native `DriverZip.java` + `GpuDriver.java` loader checks and `libadrenotools` requirements. |
| Upstream Mesa patching | Patch moved/refactored files (e.g., `freedreno_devices.py`) with Python scripts that assert the exact anchor match (`d785dfb`). | Prevents silent no-ops or corrupted patches when upstream Mesa shifts lines. |
| `ir3` instruction scheduling | Do **not** reintroduce `TU_IR3_SCHED_LOWER_LIVE` (`live_effect()` ahead of `nearest_use()` in `ir3_sched.c` `choose_instr_inc()`). | Caused a ~3x shader-specific GPU busy regression (`10.9/22.2 ms` -> `32.1/66.1 ms`, 59.9 fps -> 28.6 fps on Adreno 650 in *Trails in the Sky 1st Chapter*) in cold-cache A/B testing (`3c3c4a3`). |

## 2. Current Verified Baselines

Track the active pinned refs and audited patch counts across `build_turnip_8gen3.sh` (`CHERRY_NOTE`), `.github/workflows/build_turnip_8gen3.yml`, and `README.md`:

| Variant (`VARIANT`) | Artifact Prefix | Base Mesa Ref | Min API / ISA | Audited Patch Count | PGO Profile (`PGO_MODE=use`) |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `standard` (A6xx/A7xx) | `Turnip_A6xx_A7xx` | `2648b2059f` (Turnip `27.0.0-R2`) | API 31 / `armv8.2-a+fp16+dotprod` | **137** | `pgo/turnip-a6xx-a7xx.profdata.zst` (present) |
| `gen8` (A8xx) | `Turnip_A8xx` | `b6d490eaa1` (Mesa `27.0.0-devel`) | API 34 / `armv8.6-a+fp16+dotprod` (no SVE) | **23** | `pgo/turnip-gen8.profdata[.zst]` (**not yet present**) |

## 3. Commit & Patching Discipline

1. **One logical change per commit.** Never bundle a Mesa ref bump, an A6xx/A7xx backport, and a Gen 8 patch into one commit. Atomic commits keep `git revert <sha>` clean.
2. **Scoped conventional commits.** Name the GPU family and issue number when relevant:
   - `fix(a740): ...` / `fix(a6xx): ...` / `fix(a7xx): ...`
   - `fix(gen8): ... (#4)`
   - `fix(build): ...`
   - `docs: ...` / `chore(mesa): ...`
3. **Fail loudly on patch mismatch.** Every Python patch block in `build_turnip_8gen3.sh` must `assert` the expected anchor count (e.g., `assert s.count(old) == 1`) so CI stops immediately if upstream Mesa changes the context.
4. **Keep patch counts synced in all three places.** Whenever you add or remove a patch in `build_turnip_8gen3.sh`, update the hardcoded counts (`137` / `23`) in:
   - `build_turnip_8gen3.sh` (`CHERRY_NOTE`, embedded in `meta.json`)
   - `README.md`
   - `.github/workflows/build_turnip_8gen3.yml` (release-notes generator)
5. **No speculative flags.** Do not add unverified Vulkan extensions, UBWC bits, compiler flags (`-ffast-math`, SVE), or `FD_DEV_FEATURES` overrides without hardware verification on the target GPU family.

## 4. Safe CI Testing vs. Public Releases

`.github/workflows/build_turnip_8gen3.yml` is `workflow_dispatch`-only and only publishes a **GitHub Release** when `pgo_mode != 'generate' && variant == 'both'`:

- **Test a risky change safely first (artifact only, no GitHub Release):** Dispatch a single variant (`-f variant=standard` or `-f variant=gen8`) and download the ZIP from the workflow artifact to test on device before cutting a public release.
- **PGO training builds:** Dispatch with `-f pgo_mode=generate` (uploads `turnip-peanuts-pgo-generate` artifact only; never creates a Release).
- **PGO `use` constraint:** Because `build_turnip_8gen3.sh` exits if `PGO_PROFILE` is missing and `pgo/turnip-gen8.profdata[.zst]` is not yet in the repo, only run `-f pgo_mode=use` with `-f variant=standard` until a Gen 8 profile is added.
- **Public release:** Dispatch `-f variant=both -f pgo_mode=none` (or `-f pgo_mode=use` once both PGO profiles exist) after verification passes.

## 5. Upstream Mesa Bump Checklist

Before changing `MESA_REF` (standard) or `GEN8_MESA_REF` (Gen 8) in `build_turnip_8gen3.sh` and `.github/workflows/build_turnip_8gen3.yml`:

- [ ] Audit upstream Mesa commits between the old pin and new pin touching:
  - `src/freedreno/common/freedreno_devices.py` (GPU IDs, `disable_gmem`, UBWC/prefetch/subpass quirks)
  - `src/freedreno/vulkan/tu_knl_kgsl.cc` (KGSL syncobj merge, `kgsl_submitqueue_new`, BO/IB cache)
  - `src/freedreno/vulkan/tu_wsi*` and `src/util/u_gralloc*` (Android swapchain / AHB / UBWC detection)
  - `src/freedreno/vulkan/tu_pipeline.cc`, `tu_cmd_buffer.cc`, `tu_image.cc`, and `src/freedreno/ir3/`
- [ ] Drop any downstream cherry-pick or Python patch that has been upstreamed instead of stacking duplicate patches, and update the shallow clone `--shallow-since` date if needed.
- [ ] Confirm `bash -n build_turnip_8gen3.sh` passes with zero syntax errors.
- [ ] Run a single-variant artifact build first if only one track changed; verify `HMI` export, `DT_NEEDED`, and `meta.json` logs pass.

## 6. Pre-Release Smoke-Test Matrix

Verify both tracks before announcing a release as stable:

| Track | Reference Hardware | Required Checks |
| :--- | :--- | :--- |
| **A6xx–A7xx (`standard`)** | Adreno 740 (incl. `V@0676` dual-screen e.g. AYN Thor Max) + small-GMEM A7xx (e.g. Adreno 710) | Peanuts `[readiness] PASS`; no main-screen corruption or second-screen flicker; `KGSL_CONTEXT_PWR_CONSTRAINT` active; no `GPU busy p50/p90` regression in heavy scenes (e.g., BOTW overworld). |
| **A8xx (`gen8`)** | Adreno 825 / 830 / 840 | Peanuts `[readiness] PASS`; no swapchain striping or color-band artifacts; clean present across 30/60/120 Hz. |

### Valid A/B Comparison Rules

Hold every non-driver variable constant when validating a performance or visual report:
- Same **Peanuts Native** app version and game pack.
- Same **in-game location** and camera view.
- Same **frame rate cap** (30 vs 60 fps), **upscaler**, **LSFG** setting (`DM_LSFG`), and **Classic render passes OFF** (`DM_VK_CLASSIC_RP=0`, since Turnip uses dynamic rendering natively).
- **Clear the shader cache** (`vk_pipelines-*-fp0.bin*`) when toggling compiler env vars (e.g., `TU_IR3_*`), since they are not part of Turnip's pipeline cache key.

## 7. Regression Triage & Fast Rollback

### Separating Driver Regressions from Emulator Issues

Always inspect a Peanuts runtime log before reverting a driver commit:
1. **Confirm the loaded driver hash** in the `[readiness]` line (testers often run an older cached ZIP by mistake).
2. **Check GPU vs. CPU/memory metrics:**
   - **`GPU busy p50/p90` jumped or visual corruption appeared** on the same Peanuts version → **Driver regression**.
   - **`replay recording` / `vk-enc`, placed-memory `give-back`, or minor page-fault spikes jumped** while `GPU busy` stayed flat → **Peanuts Native / settings / RAM issue**, not a Turnip bug.

### Rollback Procedure

If a release has a confirmed driver regression:
1. Revert only the offending commit (`git revert <bad-sha>`).
2. Update any affected patch count in `build_turnip_8gen3.sh` (`CHERRY_NOTE`), `README.md`, and `.github/workflows/build_turnip_8gen3.yml`.
3. Push to `main` and dispatch `build_turnip_8gen3.yml` immediately.
4. Record the root cause in Section 1 of this file before attempting a second fix.

## 8. Standard Release Commands

Run from `~/turnip-peanuts-build`:

```bash
# 1. Verify clean tree and script syntax
git status
bash -n build_turnip_8gen3.sh
git diff --stat

# 2. Push atomic commits to main
git push origin main

# 3a. Test build only (single variant -> artifact only, no GitHub Release)
gh workflow run build_turnip_8gen3.yml --ref main -f variant=standard -f pgo_mode=none
# or: -f variant=gen8

# 3b. Full release build (both variants -> creates GitHub Release)
gh workflow run build_turnip_8gen3.yml --ref main -f variant=both -f pgo_mode=none

# 3c. Named hotfix release (both variants -> custom tag, e.g. P1-Fix)
gh workflow run build_turnip_8gen3.yml --ref main -f variant=both -f pgo_mode=none -f release_version=P1-Fix

# 4. Monitor workflow run
gh run list --workflow="build_turnip_8gen3.yml" --limit 5
gh run view <run-id>
```
