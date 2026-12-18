# Turnip for Peanuts Native

Automated Adrenotools Turnip Vulkan driver builds tuned and tested primarily for **Peanuts Native** on Qualcomm Adreno GPUs (`DriverZip` / `GpuDriver` / `libadrenotools`), with standard `schemaVersion: 1` Adrenotools packaging and zero Peanuts-only runtime dependencies so they also work with other Android native ports and `libadrenotools`-based apps.

## Release Variants

* **`Turnip_A6xx_A7xx_*.zip` (Adreno 6xx / 7xx ONLY):**

  * **GPUs:** Snapdragon 8 Gen 3 (750), 8s Gen 3 (735), 8 Gen 2 / G3x Gen 2 (740/A32), 8 Gen 1 / 8+ Gen 1 (730), 7+ Gen 2/3 (725/732), 7 Gen 4 / Q7790 (722), 7 Gen 3 (720), 6 Gen 1 / 7s Gen 2 / 6 Gen 3 (710), 865/870/888 (650/660)

  * **Base:** Mesa `2648b2059f` (`Turnip 27.0.0-R2`, verified clean on Adreno 7xx in Peanuts Native `KnownDrivers.java`) + 137 audited upstream `tu`/`ir3`/`nir` & A722 stability, perf & occlusion-query patches

  * **Flags:** `-O3 -march=armv8.2-a+fp16+dotprod -mtune=cortex-x4 -fno-plt -fno-math-errno -fno-trapping-math -fno-rtti -flto=full -Wl,-O3,--lto-O3,-Bsymbolic-functions,--icf=safe,--gc-sections,--as-needed` (`SDK_VER=31` / `minApi: 31`)

* **`Turnip_A8xx_*.zip` (Adreno 8xx / Gen 8):**

  * **GPUs:** Snapdragon 8 Elite (Adreno 830/831), 8 Elite Gen 5 (840), 8s Gen 4 (825), 7s Gen 3 / 7s Gen 4 / 6 Gen 4 (810/812), Adreno 829

  * **Base:** Upstream Mesa `27.0.0-devel` (`b6d490eaa1`, native Adreno 8xx support) + 23 audited `tu`/`kgsl`/`a8xx`/`ir3` patches + Peanuts Native tunings

  * **Flags:** `-O3 -march=armv8.6-a+fp16+dotprod -mtune=cortex-x4 -fno-plt -fno-math-errno -fno-trapping-math -fno-rtti -flto=full -Wl,-O3,--lto-O3,-Bsymbolic-functions,--icf=safe,--gc-sections,--as-needed` (`SDK_VER=34` / `minApi: 34`, no SVE/SVE2)

## Peanuts Native Tunings (Both Variants)

* **GPU clock floor fix:** Adds `KGSL_CONTEXT_PWR_CONSTRAINT` (with fallback) in `kgsl_submitqueue_new()` so Peanuts Native's `DM_VK_GPU_FLOOR` (`KGSL_PROP_PWR_CONSTRAINT`) raises GPU clocks natively without root

* **Adreno 740 UBWC compatibility:** Packaged as `vulkan.ad0xxx.so` without hardcoding `enable_tp_ubwc_flag_hint`, so Peanuts Native's `vka_driver.c` auto-detects the device's Qualcomm system driver (`V@ >= 700` → `1`, `V@ < 700` → `0`) and avoids UBWC corruption / second-screen flicker on `V@0676` devices (e.g. AYN Thor Max)

* **Small-GMEM sysmem default:** Defaults to `sysmem` (`disable_gmem = True`) on **Adreno 710 / 720 / 722** and **Adreno 810 / 812 / 829** to fix GMEM flicker and binning stalls (overridable per-game with `TU_DEBUG=gmem`)

* **Adreno 7xx divergent UBO fix (`TU_UBO_SUBVEC4_LDC`):** Widens indirect sub-vec4 fragment-shader UBO loads to vec4 `ldc.offset0.4` on Adreno 7xx (default on; set `TU_UBO_SUBVEC4_LDC=0` to disable) to prevent 8-row staircase corruption

* **Vulkan-only KGSL Meson strip:** `-Dbuildtype=release -Db_ndebug=true -Dstrip=true -Dvulkan-drivers=freedreno -Dfreedreno-kmds=kgsl`, with GL/GLES/EGL/GLX/GBM/LLVM/Perfetto/gpuvis/xmlconfig/libunwind/valgrind/tests disabled; strict IEEE FP preserved

* **Verification & Packaging:** Checks `HMI` (Android Vulkan HAL) export, `DT_NEEDED` deps, and `meta.json` before creating flat Adrenotools ZIPs

## Latest Release (`P1-Fix`)

* **Reverted `TU_IR3_SCHED_LOWER_LIVE` (`3c3c4a3`):** Removed the custom `ir3_sched` `live_effect()` tie-breaker from both `standard` and `gen8` builds after A/B logs confirmed a ~3× GPU busy regression on Adreno 650 (*Trails in the Sky 1st Chapter*).
* **Adreno 7xx divergent UBO fix (`TU_UBO_SUBVEC4_LDC`):** Kept active on Adreno 7xx fragment shaders with verified clean performance.

## Usage

1. Go to **Actions → Build Turnip (Peanuts Native) → Run workflow**.

2. Download the matching `.zip` for your GPU from the GitHub Release (or workflow artifact).

3. In **Peanuts Native**: **Settings → GPU driver → Install… → Pick a zip…** and select the downloaded `.zip`.

## Peanuts Native Tips & Troubleshooting

* **Leave `Classic render passes` OFF on Turnip:** `DM_VK_CLASSIC_RP=1` is intended for Qualcomm's stock driver; Turnip uses dynamic rendering natively.

* **Small-GMEM GPUs (A710 / A720 / A722 / A810 / A812 / A829):** Default to `sysmem` to prevent GMEM flicker and binning stalls. To test GMEM per-game, add `TU_DEBUG=gmem` in **Game settings → Extra environment**.

* **GPU-bound low-end Adreno 6xx (e.g. Adreno 619):** Switch **Game settings → Upscaler** from `SGSR 1` to `Bilinear` or `Nearest neighbor`, and test `DM_VK_CHUNK_PASS=0`, `DM_VK_CHUNK=600`, or `DM_VK_OCCLUSION=0` in **Extra environment**.

## Documentation

* **Users:** See [`USER_GUIDE.md`](USER_GUIDE.md) for GPU-to-ZIP selection, Peanuts Native setup tips, and bug-reporting instructions.
* **Maintainers / Developers:** See [`CONTRIBUTING.md`](CONTRIBUTING.md) for hard build invariants, Mesa bump checklists, CI staging rules, and rollback steps.

## Credits

* **Alliance Sky** — Repository owner, build maintainer, Peanuts Native tunings, and Snapdragon 8 Gen 3 (Adreno 750) PGO profile data

* **cLancy** — Snapdragon 870 (Adreno 650) PGO profile data

* **Mesa / Freedreno / Turnip Developers** — Upstream Turnip Vulkan driver (`tu`, `ir3`, `nir`, `kgsl`)

* [whitebelyash](https://www.google.com/search?q=https%3A%2F%2Fgithub.com%2Fwhitebelyash%2Fmesa-unified) — `u_gralloc` UBWC detection fix & prior Adreno 8xx (`turnip/gen8`) bringup

* **Peanuts Native** — Emulator & custom Vulkan driver integration (`DriverZip`, `DM_VK_GPU_FLOOR`, UBWC auto-hint)

* [**bmdhacks (`armsx2-turnip`)**](https://github.com/bmdhacks/armsx2-turnip) — Command-stream BO retention (`tu_cs_reset`) & KGSL `IOCOHERENT` cached-coherent memory for A722/A8xx

* **bylaws (`libadrenotools`)** — Android custom Adreno driver loading framework