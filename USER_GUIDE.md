# Turnip Peanuts Native — User Guide

Quick guide to choosing the right Turnip driver ZIP, installing it in **Peanuts Native**, tuning settings for your Adreno GPU, and reporting issues with useful logs.

## 1. Which Driver ZIP Should I Download?

Download the ZIP matching your Snapdragon / Adreno GPU from the [Releases](https://github.com/Alliance-Sky/turnip-peanuts-native/releases) page:

| Driver ZIP | Supported GPUs / Snapdragons | Minimum Android |
| :--- | :--- | :--- |
| **`Turnip_A6xx_A7xx_*.zip`** | **Adreno 6xx & 7xx** — SD 865 / 870 / 888 (650/660), 6 Gen 1 / 7s Gen 2 / 6 Gen 3 (710), 7 Gen 3 (720), 7 Gen 4 / Q7790 (722), 7+ Gen 2/3 (725/732), 8 Gen 1 / 8+ Gen 1 (730), 8s Gen 3 (735), 8 Gen 2 / G3x Gen 2 (740/A32), 8 Gen 3 (750) | Android 12+ (API 31) |
| **`Turnip_A8xx_*.zip`** | **Adreno 8xx (Gen 8)** — SD 6 Gen 4 & 7s Gen 3/4 (810/812), 8s Gen 4 (825), Adreno 829, 8 Elite (830/831), 8 Elite Gen 5 (840) | Android 14+ (API 34) |

> Do not install the `Turnip_A8xx_*.zip` package on an Adreno 6xx/7xx phone, or the `Turnip_A6xx_A7xx_*.zip` package on an Adreno 8xx phone.

## 2. How to Install in Peanuts Native

1. Download the `.zip` matching your GPU (do **not** extract it).
2. Open **Peanuts Native**.
3. Go to **Settings → GPU driver → Install… → Pick a zip…** and select the downloaded `.zip`.
4. Select the newly installed driver as your active GPU driver (globally or per-game).

## 3. Recommended Settings & Per-GPU Tips

- **Leave `Classic render passes` OFF (`DM_VK_CLASSIC_RP=0`):** Turnip uses Vulkan dynamic rendering natively; classic render passes are meant for Qualcomm's stock driver.
- **Small-GMEM GPUs (Adreno 710 / 720 / 722 and Adreno 810 / 812 / 829):** These GPUs default to `sysmem` automatically to prevent GMEM flicker and binning stalls. If you want to test GMEM in a specific game, add `TU_DEBUG=gmem` under **Game settings → Extra environment**.
- **Low-end Adreno 6xx (e.g., Adreno 619):** Switch **Game settings → Upscaler** from `SGSR 1` to `Bilinear` or `Nearest neighbor`. If a game is still GPU-bound, try `DM_VK_CHUNK_PASS=0`, `DM_VK_CHUNK=600`, or `DM_VK_OCCLUSION=0` in **Extra environment**.
- **Frame rate cap & pacing:** On mid-range GPUs (such as Adreno 710) in heavy 3D games, keep the **Frame rate cap at 30 fps** rather than 60 fps for smoother frame pacing.
- **Adreno 7xx divergent UBO fix (`TU_UBO_SUBVEC4_LDC`):** Enabled by default on Adreno 7xx fragment shaders to prevent white 8-row staircase artifacts (e.g., hair edges in Pokémon Scarlet/Violet). Add `TU_UBO_SUBVEC4_LDC=0` under **Extra environment** only if you want to A/B test or disable it.
- **Keep file-backed memory enabled on 6–8 GB phones:** Do not disable `DM_MEM_FILEBACK` on 8 GB or smaller RAM devices, or Android's low-memory killer may terminate the game (`SIGKILL`).

## 4. Troubleshooting Checklist

Before reporting a bug, check these common causes first:

1. **Confirm the new driver is actually selected:** After installing an updated ZIP, make sure the game's per-game driver override isn't still pointing at an older Turnip ZIP.
2. **Test the same settings when comparing FPS:** Comparing two drivers only works if the **Peanuts Native version**, **frame rate cap**, **upscaler**, and **LSFG** setting are identical in the same in-game area.
3. **Graphical glitches after updating:** If a new driver introduces flicker, striping, or corruption that did not happen on the previous release, roll back to the previous ZIP and open an issue with the details below.

## 5. How to Report a Driver Issue

Open an issue on [GitHub Issues](https://github.com/Alliance-Sky/turnip-peanuts-native/issues) and include:

```text
- Device & Android version: (e.g., AYN Thor Max / Android 13, or Poco F7 / Android 16)
- Snapdragon / Adreno GPU: (e.g., Adreno 740, Adreno 825)
- Driver ZIP filename: (exact filename you installed)
- Peanuts Native version: (e.g., 0.2.1)
- Game & version: (e.g., Breath of the Wild 1.9.0)
- Issue summary: (flicker / striping / crash / FPS drop + where it happens)
- Last working driver ZIP (if any):
- Attachments: Peanuts Native runtime .log file (+ screenshot/video for visual bugs)
```
