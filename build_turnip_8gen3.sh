#!/usr/bin/env bash
set -euo pipefail

MESA_REF="${MESA_REF:-2648b2059f}" # Turnip 27.0.0-R2 (known clean on Adreno 7xx in Peanuts KnownDrivers.java)
GEN8_MESA_REF="${GEN8_MESA_REF:-b6d490eaa1}" # Upstream Mesa 27.0.0-devel (native Adreno 810/812/825/829/830/831/840)
NDK_VER="${NDK_VER:-android-ndk-r29}"
VARIANT="${VARIANT:-standard}" # standard (Adreno 6xx/7xx) | gen8 (Adreno 810/812/825/829/830/831/840 via upstream Mesa 27)
PGO_MODE="${PGO_MODE:-none}"   # none | generate (instrumented training build) | use (PGO-optimized build)
PGO_PROFILE="${PGO_PROFILE:-}" # path to .profdata or .profdata.zst when PGO_MODE=use
WORKDIR="${WORKDIR:-$(pwd)/turnip_workdir}"
MESA_REPO="https://gitlab.freedesktop.org/mesa/mesa.git"
NDK_BIN="${WORKDIR}/${NDK_VER}/toolchains/llvm/prebuilt/linux-x86_64/bin"

if [ "${VARIANT}" = "gen8" ]; then
  SDK_VER="${SDK_VER:-34}"
  TARGET_MARCH="armv8.6-a+fp16+dotprod"
  TARGET_MTUNE="cortex-x4"
  ARCH_DESC="ARMv8.6-A+fp16+dotprod (no-SVE), tune=cortex-x4"
  PKG_PREFIX="Turnip-Peanuts-A8xx-Gen8"
  SRC_DIR="${WORKDIR}/mesa-gen8"
else
  SDK_VER="${SDK_VER:-31}"
  TARGET_MARCH="armv8.2-a+fp16+dotprod"
  TARGET_MTUNE="cortex-x4"
  ARCH_DESC="ARMv8.2-A+fp16+dotprod, tune=cortex-x4"
  PKG_PREFIX="Turnip-Peanuts-A6xx-A7xx"
  SRC_DIR="${WORKDIR}/mesa"
fi

if [ "${PGO_MODE}" = "generate" ]; then
  PKG_PREFIX="${PKG_PREFIX}-PGO-Generate"
fi

mkdir -p "${WORKDIR}"
cd "${WORKDIR}"

# 1. Android NDK r29
if [ ! -d "${WORKDIR}/${NDK_VER}" ]; then
  echo "Downloading ${NDK_VER}..."
  curl -sSL "https://dl.google.com/android/repository/${NDK_VER}-linux.zip" -o "${NDK_VER}-linux.zip"
  unzip -q "${NDK_VER}-linux.zip"
  rm -f "${NDK_VER}-linux.zip"
fi

# 2. Mesa source
if [ "${VARIANT}" = "gen8" ]; then
  if [ ! -d "${SRC_DIR}/.git" ]; then
    echo "Cloning upstream Mesa for Gen8 (shallow since 2026-12-01, full blobs)..."
    git clone --shallow-since="2026-12-01" --single-branch --branch main --no-checkout "${MESA_REPO}" "${SRC_DIR}"
  fi
  git -C "${SRC_DIR}" cherry-pick --abort 2>/dev/null || true
  if ! git -C "${SRC_DIR}" rev-parse --verify "${GEN8_MESA_REF}^{commit}" >/dev/null 2>&1; then
    git -C "${SRC_DIR}" fetch --shallow-since="2026-12-01" origin main || git -C "${SRC_DIR}" fetch origin
  fi
  git -C "${SRC_DIR}" reset --hard
  git -C "${SRC_DIR}" checkout -f "${GEN8_MESA_REF}"
  git -C "${SRC_DIR}" clean -fdx
else
  # Shallow clone with full blobs avoids GitLab promisor fetch failures during cherry-picks
  if [ ! -d "${SRC_DIR}/.git" ]; then
    echo "Cloning Mesa (shallow since 2026-10-01, full blobs)..."
    git clone --shallow-since="2026-10-01" --single-branch --branch main --no-checkout "${MESA_REPO}" "${SRC_DIR}"
  fi
  git -C "${SRC_DIR}" cherry-pick --abort 2>/dev/null || true
  if ! git -C "${SRC_DIR}" rev-parse --verify "${MESA_REF}^{commit}" >/dev/null 2>&1; then
    git -C "${SRC_DIR}" fetch --unshallow origin || git -C "${SRC_DIR}" fetch origin
  elif ! git -C "${SRC_DIR}" rev-parse --verify "d1ceff6dcc^{commit}" >/dev/null 2>&1; then
    echo "Fetching latest upstream Mesa commits for cherry-picks..."
    git -C "${SRC_DIR}" fetch --shallow-since="2026-10-01" origin main
  fi
  git -C "${SRC_DIR}" reset --hard
  git -C "${SRC_DIR}" checkout -f "${MESA_REF}"
  git -C "${SRC_DIR}" clean -fdx
fi

cd "${SRC_DIR}"

# 3. Variant-specific safety checks & cherry-picks
CHERRY_NOTE=""
if [ "${VARIANT}" = "gen8" ]; then
  # Verify upstream KGSL syncobj merge fix (MR 44838) is present
  grep -q "kgsl_syncobj_merge(struct tu_device \*device" src/freedreno/vulkan/tu_knl_kgsl.cc \
    || { echo "ERROR: Gen8 Mesa ref ${GEN8_MESA_REF} lacks upstream kgsl_syncobj_merge fix (MR 44838)"; exit 1; }

  # Audited Gen8 stability & perf patches on top of upstream Mesa 27.0.0-devel (b6d490eaa1):
  # (All 79 previous turnip/gen8 cherry-picks & supports_double_threadsize=False are already upstream)
  if [ "$(git rev-parse --short=10 HEAD)" = "b6d490eaa1" ]; then
    GEN8_CHERRY_PICKS=(
      5579a640 # freedreno,tu: Disable raytracing on A810/A812
      a1715ff7 # tu: Skip dynamic descriptor copies on purely static binds
      cc358607 # tu/lrz: Disable LRZ write when FS reads input attachments
    )
    for sha in "${GEN8_CHERRY_PICKS[@]}"; do
      echo "Cherry-picking (Gen8) ${sha}..."
      git cherry-pick --no-commit "${sha}"
    done
    python3 - <<'PY'
from pathlib import Path

p_dev = Path("src/freedreno/common/freedreno_devices.py")
s_dev = p_dev.read_text(encoding="utf-8")

# 2) A8XX GRAS_LRZ_COLOR_COMP_MASK in tu_pipeline.cc
p_pipe = Path("src/freedreno/vulkan/tu_pipeline.cc")
s_pipe = p_pipe.read_text(encoding="utf-8")
edits = [
    (
        "      MAX2(cb->attachment_count, 1) : cb->attachment_count;\n"
        "   return 8 + 5 * num_rts;\n",
        "      MAX2(cb->attachment_count, 1) : cb->attachment_count;\n"
        "   return 8 + (CHIP >= A8XX ? 2 : 0) + 5 * num_rts;\n",
    ),
    (
        "   unsigned num_remapped_rts = 0;\n"
        "   for (unsigned i = 0; i < num_rts; i++) {\n",
        "   unsigned num_remapped_rts = 0;\n"
        "   uint32_t lrz_color_comp_mask = 0;\n"
        "   for (unsigned i = 0; i < num_rts; i++) {\n",
    ),
    (
        "      if ((cb->color_write_enables & (1u << i)) && i < cb->attachment_count) {\n"
        "         const enum a3xx_rb_blend_opcode color_op",
        "      if ((cb->color_write_enables & (1u << i)) && i < cb->attachment_count) {\n"
        "         if (CHIP >= A8XX && remapped_idx < 8)\n"
        "            lrz_color_comp_mask |= (att->write_mask & 0xf) << (remapped_idx * 4);\n"
        "         const enum a3xx_rb_blend_opcode color_op",
    ),
    (
        "   tu_cs_emit_regs(cs, A6XX_RB_PS_MRT_CNTL(.mrt = num_remapped_rts));\n"
        "}\n",
        "   tu_cs_emit_regs(cs, A6XX_RB_PS_MRT_CNTL(.mrt = num_remapped_rts));\n"
        "   if (CHIP >= A8XX)\n"
        "      tu_cs_emit_regs(cs, GRAS_LRZ_COLOR_COMP_MASK(CHIP, .dword = lrz_color_comp_mask));\n"
        "}\n",
    ),
]
for old, new in edits:
    assert s_pipe.count(old) == 1, f"GRAS_LRZ_COLOR_COMP_MASK anchor not unique: {old[:50]}"
    s_pipe = s_pipe.replace(old, new, 1)
p_pipe.write_text(s_pipe, encoding="utf-8")
print("Patched (Gen8): A8XX GRAS_LRZ_COLOR_COMP_MASK in tu_pipeline.cc")

# 3) A8XX RB_RESOLVE_CR_CNTL = 1 in a8xx_base_raw_magic_regs (Vauzi-17 / DroidDeck)
old_rcr = (
    "        [A6XXRegs.REG_A7XX_RB_LRZ_CNTL2,      0x00000000],\n"
    "        [A6XXRegs.REG_A8XX_RB_RESOLVE_CNTL_5, 0x00000001],\n"
)
new_rcr = (
    "        [A6XXRegs.REG_A7XX_RB_LRZ_CNTL2,      0x00000000],\n"
    "        [A6XXRegs.REG_A8XX_RB_RESOLVE_CR_CNTL, 0x00000001],\n"
    "        [A6XXRegs.REG_A8XX_RB_RESOLVE_CNTL_5, 0x00000001],\n"
)
assert s_dev.count(old_rcr) == 1, "RB_RESOLVE_CR_CNTL anchor mismatch"
s_dev = s_dev.replace(old_rcr, new_rcr, 1)

# 4) A8XX cube_coord_hang_quirk = True in freedreno_devices.py (MaxsTechReview)
old_a8 = "a8xx_base = GPUProps(\n"
new_a8 = "a8xx_base = GPUProps(\n        cube_coord_hang_quirk = True,\n"
assert s_dev.count(old_a8) == 1, "a8xx_base GPUProps anchor mismatch"
s_dev = s_dev.replace(old_a8, new_a8, 1)
compile(s_dev, str(p_dev), "exec")
p_dev.write_text(s_dev, encoding="utf-8")
print("Patched (Gen8): RB_RESOLVE_CR_CNTL=1 & cube_coord_hang_quirk=True")

# 4b) Gen8: default sysmem (disable_gmem = True) on A810/A812 and A829 (small/buggy GMEM),
#     while allowing TU_DEBUG=gmem to override in tu_cmd_buffer.cc
for _a8_chip, _a8_old, _a8_new in (
    (
        "0xffff44010000",
        "            has_fs_tex_prefetch = False,\n",
        "            has_fs_tex_prefetch = False,\n            disable_gmem = True,\n",
    ),
    (
        "0xffff44030a20",
        "            shading_rate_matches_vk = True,  # TODO confirm this\n",
        "            shading_rate_matches_vk = True,  # TODO confirm this\n            disable_gmem = True,\n",
    ),
):
    _cidx = s_dev.find(f"chip_id={_a8_chip}")
    assert _cidx >= 0, f"Gen8 chip {_a8_chip} not found in freedreno_devices.py"
    _kidx = s_dev.find(_a8_old, _cidx)
    assert _kidx >= 0 and _kidx - _cidx < 1200, f"Gen8 anchor not found near {_a8_chip}"
    s_dev = s_dev[:_kidx] + _a8_new + s_dev[_kidx + len(_a8_old):]
compile(s_dev, str(p_dev), "exec")
p_dev.write_text(s_dev, encoding="utf-8")
print("Patched (Gen8): disable_gmem = True on A810/A812 & A829")

# 5) A8XX FORCE_BI_DIR_LRZ_DISABLE in sysmem/disabled-LRZ + SP hysteresis (Vauzi-17 / DroidDeck)
p_cmd = Path("src/freedreno/vulkan/tu_cmd_buffer.cc")
s_cmd = p_cmd.read_text(encoding="utf-8")
cmd_edits = [
    (
        "   bool cons_vis_in_binning;\n};\n",
        "   bool cons_vis_in_binning;\n   bool force_bi_dir_lrz_disable;\n};\n",
    ),
    (
        "                                 .cons_vis_in_binning = p.cons_vis_in_binning, ));\n",
        "                                 .cons_vis_in_binning = p.cons_vis_in_binning,\n"
        "                                 .force_bi_dir_lrz_disable = p.force_bi_dir_lrz_disable, ));\n",
    ),
    (
        "         .force_lrz_dis = CHIP >= A7XX && disable_lrz,\n      });\n",
        "         .force_lrz_dis = CHIP >= A7XX && disable_lrz,\n"
        "         .force_bi_dir_lrz_disable = CHIP >= A8XX && disable_lrz,\n      });\n",
    ),
    (
        "         cmd->device->physical_device->info->props.has_lrz_feedback\n"
        "            ? LRZ_FEEDBACK_EARLY_Z_OR_EARLY_Z_LATE_Z\n"
        "            : LRZ_FEEDBACK_NONE,\n   });\n",
        "         cmd->device->physical_device->info->props.has_lrz_feedback\n"
        "            ? LRZ_FEEDBACK_EARLY_Z_OR_EARLY_Z_LATE_Z\n"
        "            : LRZ_FEEDBACK_NONE,\n"
        "      .force_bi_dir_lrz_disable = CHIP >= A8XX,\n   });\n",
    ),
    (
        "   if (CHIP >= A8XX)\n      tu_cs_emit_regs(cs, SP_ALPHA_TEST_CNTL(CHIP));\n",
        "   if (CHIP >= A8XX) {\n"
        "      tu_cs_emit_regs(cs, SP_ALPHA_TEST_CNTL(CHIP));\n"
        "      tu_cs_emit_regs(cs, SP_PS_HYSTERESIS(CHIP, .dword = 0x00000c00));\n"
        "      tu_cs_emit_regs(cs, SP_VS_HYSTERESIS(CHIP, .dword = 0x00000400));\n"
        "      tu_cs_emit_regs(cs, SP_CS_HYSTERESIS(CHIP, .dword = 0x00000400));\n"
        "   }\n",
    ),
]
for old, new in cmd_edits:
    assert s_cmd.count(old) == 1, f"tu_cmd_buffer.cc anchor mismatch: {old[:45]}"
    s_cmd = s_cmd.replace(old, new, 1)
p_cmd.write_text(s_cmd, encoding="utf-8")

p_lrz = Path("src/freedreno/vulkan/tu_lrz.cc")
s_lrz = p_lrz.read_text(encoding="utf-8")
old_lrz = "      const struct tu_reg_value reg = GRAS_SC_BIN_CNTL(CHIP, .force_lrz_dis = true);\n"
new_lrz = (
    "      const struct tu_reg_value reg = GRAS_SC_BIN_CNTL(CHIP, .force_lrz_dis = true,\n"
    "                                                             .force_bi_dir_lrz_disable = CHIP >= A8XX);\n"
)
assert s_lrz.count(old_lrz) == 1, "tu_lrz.cc anchor mismatch"
p_lrz.write_text(s_lrz.replace(old_lrz, new_lrz, 1), encoding="utf-8")
if "props.disable_gmem" not in s_cmd:
    old_gmem_chk = (
        "   if (TU_DEBUG(SYSMEM)) {\n"
        "      cmd->state.rp.force_render_mode_reason = \"TU_DEBUG(SYSMEM)\";\n"
        "      return true;\n"
        "   }\n"
    )
    new_gmem_chk = old_gmem_chk + (
        "\n"
        "   if (cmd->device->physical_device->dev_info.props.disable_gmem && !TU_DEBUG(GMEM)) {\n"
        "      cmd->state.rp.force_render_mode_reason = \"disable_gmem\";\n"
        "      return true;\n"
        "   }\n"
    )
    assert s_cmd.count(old_gmem_chk) == 1, "tu_cmd_buffer.cc disable_gmem anchor mismatch"
    s_cmd = s_cmd.replace(old_gmem_chk, new_gmem_chk, 1)
    p_cmd.write_text(s_cmd, encoding="utf-8")
print("Patched (Gen8): FORCE_BI_DIR_LRZ_DISABLE, SP hysteresis & disable_gmem (TU_DEBUG=gmem overrides)")

# 6) A8XX cube-map NaN/zero coordinate sanitizer in freedreno_dev_info.h & ir3_nir.c
p_di = Path("src/freedreno/common/freedreno_dev_info.h")
s_di = p_di.read_text(encoding="utf-8")
old_di = "   } props;\n"
new_di = "      bool cube_coord_hang_quirk;\n      bool disable_gmem;\n   } props;\n"
assert s_di.count(old_di) == 1, "freedreno_dev_info.h props anchor mismatch"
p_di.write_text(s_di.replace(old_di, new_di, 1), encoding="utf-8")

p_nir = Path("src/freedreno/ir3/ir3_nir.c")
s_nir = p_nir.read_text(encoding="utf-8")
cube_fn = """static bool
ir3_nir_lower_cube_coord_cb(struct nir_builder *b, nir_tex_instr *tex,
                            void *_data)
{
   if (tex->sampler_dim != GLSL_SAMPLER_DIM_CUBE)
      return false;

   int src_idx = nir_tex_instr_src_index(tex, nir_tex_src_coord);
   if (src_idx < 0)
      return false;

   b->cursor = nir_before_instr(&tex->instr);

   nir_def *coord = tex->src[src_idx].src.ssa;
   unsigned bit_size = coord->bit_size;
   nir_def *dir = nir_trim_vector(b, coord, 3);
   nir_def *max = nir_imm_floatN_t(b, bit_size == 16 ? 65504.0 : FLT_MAX,
                                   bit_size);

   dir = nir_bcsel(b, nir_fisnan(b, dir), nir_imm_zero(b, 3, bit_size), dir);
   dir = nir_fclamp(b, dir, nir_fneg(b, max), max);

   nir_def *abs = nir_fabs(b, dir);
   nir_def *major = nir_fmax(b, nir_fmax(b, nir_channel(b, abs, 0),
                                         nir_channel(b, abs, 1)),
                             nir_channel(b, abs, 2));
   nir_def *z = nir_bcsel(b, nir_feq_imm(b, major, 0.0),
                          nir_imm_floatN_t(b, 1.0, bit_size),
                          nir_channel(b, dir, 2));

   nir_def *comps[4] = {
      nir_channel(b, dir, 0),
      nir_channel(b, dir, 1),
      z,
   };
   if (coord->num_components > 3)
      comps[3] = nir_channel(b, coord, 3);

   nir_src_rewrite(&tex->src[src_idx].src,
                   nir_vec(b, comps, coord->num_components));
   return true;
}

static bool
ir3_nir_lower_cube_coord(nir_shader *shader)
{
   return nir_shader_tex_pass(shader, ir3_nir_lower_cube_coord_cb,
                              nir_metadata_control_flow, NULL);
}

void
ir3_finalize_nir(struct ir3_compiler *compiler,"""
assert s_nir.count("void\nir3_finalize_nir(struct ir3_compiler *compiler,") == 1, "ir3_finalize_nir anchor mismatch"
s_nir = s_nir.replace("void\nir3_finalize_nir(struct ir3_compiler *compiler,", cube_fn, 1)

old_pass = (
    "   NIR_PASS(_, s, ir3_nir_lower_sparse_residency);\n"
    "   NIR_PASS(_, s, ir3_nir_min_lod_workaround);\n"
)
new_pass = (
    old_pass +
    "\n   if (compiler->info->props.cube_coord_hang_quirk)\n"
    "      NIR_PASS(_, s, ir3_nir_lower_cube_coord);\n"
)
assert s_nir.count(old_pass) == 1, "ir3_nir_min_lod_workaround pass anchor mismatch"
p_nir.write_text(s_nir.replace(old_pass, new_pass, 1), encoding="utf-8")
print("Patched (Gen8): A8XX cube_coord_hang_quirk in ir3_nir.c")

# Droid-Deck/Drivers PR #29: skip unused A6XX load_state CS space on A7XX+ & trim pipeline/shader suballocs
p_sah = Path("src/freedreno/vulkan/tu_suballoc.h")
s_sah = p_sah.read_text(encoding="utf-8")
old_sah = "void\ntu_suballoc_bo_free(struct tu_suballocator *suballoc, struct tu_suballoc_bo *bo);"
new_sah = (
    "void\n"
    "tu_suballoc_bo_trim(struct tu_suballocator *suballoc,\n"
    "                    struct tu_suballoc_bo *suballoc_bo,\n"
    "                    uint32_t used_size);\n\n" + old_sah
)
assert s_sah.count(old_sah) == 1, "tu_suballoc.h anchor mismatch"
p_sah.write_text(s_sah.replace(old_sah, new_sah, 1), encoding="utf-8")

p_sac = Path("src/freedreno/vulkan/tu_suballoc.cc")
s_sac = p_sac.read_text(encoding="utf-8")
old_sac = "void\ntu_suballoc_bo_free(struct tu_suballocator *suballoc, struct tu_suballoc_bo *bo)"
new_sac = (
    "void\n"
    "tu_suballoc_bo_trim(struct tu_suballocator *suballoc,\n"
    "                    struct tu_suballoc_bo *suballoc_bo,\n"
    "                    uint32_t used_size)\n"
    "{\n"
    "   assert(used_size <= suballoc_bo->size);\n"
    "   if (!suballoc->bo || suballoc->bo != suballoc_bo->bo)\n"
    "      return;\n\n"
    "   uint64_t offset = suballoc_bo->iova - suballoc->bo->iova;\n"
    "   if (offset + suballoc_bo->size == suballoc->next_offset) {\n"
    "      suballoc_bo->size = used_size;\n"
    "      suballoc->next_offset = offset + used_size;\n"
    "   }\n"
    "}\n\n" + old_sac
)
assert s_sac.count(old_sac) == 1, "tu_suballoc.cc anchor mismatch"
p_sac.write_text(s_sac.replace(old_sac, new_sac, 1), encoding="utf-8")

p_tpc2 = Path("src/freedreno/vulkan/tu_pipeline.cc")
s_tpc2 = p_tpc2.read_text(encoding="utf-8")
tpc_edits = [
    (
        "         if (!binding->array_size)\n            continue;",
        "         if (!binding->array_size ||\n"
        "             (j == set_layout->binding_count - 1 &&\n"
        "              set_layout->has_variable_descriptors))\n"
        "            continue;",
    ),
    (
        "      if (set_combined_state(builder, pipeline,\n"
        "                             VK_GRAPHICS_PIPELINE_LIBRARY_PRE_RASTERIZATION_SHADERS_BIT_EXT |\n"
        "                             VK_GRAPHICS_PIPELINE_LIBRARY_FRAGMENT_SHADER_BIT_EXT)) {\n"
        "         size += tu6_load_state_size(pipeline, layout);\n"
        "      }\n"
        "   } else {\n"
        "      size += tu6_load_state_size(pipeline, layout);\n"
        "   }",
        "      if (dev->physical_device->info->chip == A6XX &&\n"
        "          set_combined_state(builder, pipeline,\n"
        "                             VK_GRAPHICS_PIPELINE_LIBRARY_PRE_RASTERIZATION_SHADERS_BIT_EXT |\n"
        "                             VK_GRAPHICS_PIPELINE_LIBRARY_FRAGMENT_SHADER_BIT_EXT)) {\n"
        "         size += tu6_load_state_size(pipeline, layout);\n"
        "      }\n"
        "   } else if (dev->physical_device->info->chip == A6XX) {\n"
        "      size += tu6_load_state_size(pipeline, layout);\n"
        "   }",
    ),
    (
        "   TU_RMV(cmd_buffer_suballoc_bo_create, dev, &pipeline->bo);\n"
        "   tu_cs_init_suballoc(&pipeline->cs, dev, &pipeline->bo);\n\n"
        "   return VK_SUCCESS;\n"
        "}",
        "   TU_RMV(cmd_buffer_suballoc_bo_create, dev, &pipeline->bo);\n"
        "   tu_cs_init_suballoc(&pipeline->cs, dev, &pipeline->bo);\n\n"
        "   return VK_SUCCESS;\n"
        "}\n\n"
        "static void\n"
        "tu_pipeline_trim_cs(struct tu_device *dev, struct tu_pipeline *pipeline)\n"
        "{\n"
        "   if (unlikely(dev->vk.memory_trace_data.is_enabled) ||\n"
        "       pipeline->cs.status != VK_SUCCESS || !pipeline->bo.bo)\n"
        "      return;\n\n"
        "   uint32_t *start = static_cast<uint32_t *>(tu_suballoc_bo_map(&pipeline->bo));\n"
        "   uint32_t used = (pipeline->cs.cur - start) * sizeof(uint32_t);\n"
        "   pipeline->cs.end = pipeline->cs.cur;\n\n"
        "   mtx_lock(&dev->pipeline_mutex);\n"
        "   tu_suballoc_bo_trim(&dev->pipeline_suballoc, &pipeline->bo, used);\n"
        "   mtx_unlock(&dev->pipeline_mutex);\n"
        "}",
    ),
    (
        "   tu_pipeline_builder_emit_state<CHIP>(builder, *pipeline);\n",
        "   tu_pipeline_builder_emit_state<CHIP>(builder, *pipeline);\n"
        "   tu_pipeline_trim_cs(builder->device, *pipeline);\n",
    ),
    (
        "   if (CHIP == A6XX) {\n"
        "      tu6_emit_load_state(dev, &pipeline->base, layout);\n"
        "   }\n\n"
        "   tu_append_executable(&pipeline->base, v, nir_initial_disasm);",
        "   if (CHIP == A6XX) {\n"
        "      tu6_emit_load_state(dev, &pipeline->base, layout);\n"
        "   }\n"
        "   tu_pipeline_trim_cs(dev, &pipeline->base);\n\n"
        "   tu_append_executable(&pipeline->base, v, nir_initial_disasm);",
    ),
]
for a, b in tpc_edits:
    assert s_tpc2.count(a) == 1, f"tu_pipeline.cc anchor mismatch: {a[:55]}"
    s_tpc2 = s_tpc2.replace(a, b, 1)
p_tpc2.write_text(s_tpc2, encoding="utf-8")

p_shc = Path("src/freedreno/vulkan/tu_shader.cc")
s_shc = p_shc.read_text(encoding="utf-8")
old_shc = (
    "      if (safe_const) {\n"
    "         tu_cs_begin_sub_stream(&shader->cs, vpc_size, &sub_cs);\n"
    "         TU_CALLX(dev, tu6_emit_vpc)(&sub_cs, NULL, NULL, NULL, safe_const, NULL);\n"
    "         shader->safe_const_binning_state =\n"
    "            tu_cs_end_draw_state(&shader->cs, &sub_cs);\n"
    "      }\n"
    "   }\n\n"
    "   return VK_SUCCESS;\n"
    "}"
)
new_shc = (
    "      if (safe_const) {\n"
    "         tu_cs_begin_sub_stream(&shader->cs, vpc_size, &sub_cs);\n"
    "         TU_CALLX(dev, tu6_emit_vpc)(&sub_cs, NULL, NULL, NULL, safe_const, NULL);\n"
    "         shader->safe_const_binning_state =\n"
    "            tu_cs_end_draw_state(&shader->cs, &sub_cs);\n"
    "      }\n"
    "   }\n\n"
    "   if (likely(!dev->vk.memory_trace_data.is_enabled) &&\n"
    "       shader->cs.status == VK_SUCCESS && shader->bo.bo) {\n"
    "      uint32_t *start = static_cast<uint32_t *>(tu_suballoc_bo_map(&shader->bo));\n"
    "      uint32_t used = (shader->cs.cur - start) * sizeof(uint32_t);\n"
    "      shader->cs.end = shader->cs.cur;\n"
    "      pthread_mutex_lock(&dev->pipeline_mutex);\n"
    "      tu_suballoc_bo_trim(&dev->pipeline_suballoc, &shader->bo, used);\n"
    "      pthread_mutex_unlock(&dev->pipeline_mutex);\n"
    "   }\n\n"
    "   return VK_SUCCESS;\n"
    "}"
)
assert s_shc.count(old_shc) == 1, "tu_shader.cc anchor mismatch"
p_shc.write_text(s_shc.replace(old_shc, new_shc, 1), encoding="utf-8")
print("Patched: Droid-Deck PR #29 (suballoc CS trim)")

# Droid-Deck lrz/0001: reset A8XX LRZ_CNTL after FD_LRZ_FLUSH at end of tiling
p_lrz2 = Path("src/freedreno/vulkan/tu_lrz.cc")
s_lrz2 = p_lrz2.read_text(encoding="utf-8")
old_lrz2 = (
    "   } else {\n"
    "      tu_emit_event_write<CHIP>(cmd, cs, FD_LRZ_FLUSH);\n"
    "   }\n"
    "}\n"
    "TU_GENX(tu_lrz_tiling_end);"
)
new_lrz2 = (
    "   } else {\n"
    "      tu_emit_event_write<CHIP>(cmd, cs, FD_LRZ_FLUSH);\n"
    "   }\n\n"
    "   if (CHIP >= A8XX)\n"
    "      tu6_write_lrz_cntl<CHIP>(cmd, cs, {});\n"
    "}\n"
    "TU_GENX(tu_lrz_tiling_end);"
)
assert s_lrz2.count(old_lrz2) == 1, "tu_lrz_tiling_end anchor mismatch"
p_lrz2.write_text(s_lrz2.replace(old_lrz2, new_lrz2, 1), encoding="utf-8")

# Droid-Deck tu/0001: emit pending cache flushes when starting a suspended render pass chain
p_cmd2 = Path("src/freedreno/vulkan/tu_cmd_buffer.cc")
s_cmd2 = p_cmd2.read_text(encoding="utf-8")
old_cmd2 = (
    "   cmd->state.suspending = suspending;\n"
    "   cmd->state.resuming = resuming;\n\n"
    "   if (!resuming && cmd->device->dbg_renderpass_stomp_cs) {"
)
new_cmd2 = (
    "   cmd->state.suspending = suspending;\n"
    "   cmd->state.resuming = resuming;\n\n"
    "   if (suspending && !resuming)\n"
    "      tu_emit_cache_flush<CHIP>(cmd);\n\n"
    "   if (!resuming && cmd->device->dbg_renderpass_stomp_cs) {"
)
assert s_cmd2.count(old_cmd2) == 1, "tu_CmdBeginRendering anchor mismatch"
p_cmd2.write_text(s_cmd2.replace(old_cmd2, new_cmd2, 1), encoding="utf-8")
print("Patched (Gen8): Droid-Deck lrz/0001 & tu/0001")
# Droid-Deck autotune_bandwidth: remove 10% GMEM bandwidth penalty (11 -> 10)
p_at = Path("src/freedreno/vulkan/tu_autotune.cc")
s_at = p_at.read_text(encoding="utf-8")
old_at = "         gmem_bandwidth = (gmem_bandwidth * 11 + total_draw_call_bandwidth) / 10;\n"
new_at = "         gmem_bandwidth = (gmem_bandwidth * 10 + total_draw_call_bandwidth) / 10;\n"
assert s_at.count(old_at) == 1, "tu_autotune.cc gmem_bandwidth anchor mismatch"
p_at.write_text(s_at.replace(old_at, new_at, 1), encoding="utf-8")
print("Patched: Droid-Deck autotune_bandwidth (11 -> 10)")

# Droid-Deck tu/0002: keep retained LTO NIR serialized (prevents Android ralloc mmap exhaustion)
import re
p_tph = Path("src/freedreno/vulkan/tu_pipeline.h")
s_tph = p_tph.read_text(encoding="utf-8")
if "struct tu_serialized_nir" not in s_tph:
    m_ns = re.search(
        r"struct tu_nir_shaders\n\{\n"
        r"   struct vk_pipeline_cache_object base;\n\n"
        r"   /\* This is optional, and is only filled out when a library pipeline is\n"
        r"    \* compiled with RETAIN_LINK_TIME_OPTIMIZATION_INFO\.\n"
        r"    \*/\n"
        r"   nir_shader \*nir\[(\w+)\];\n\};",
        s_tph,
    )
    m_lib = re.search(r"(   struct \{\n)      nir_shader \*nir;(\n      struct tu_shader_key key;\n)", s_tph)
    assert m_ns and m_lib, "tu_pipeline.h anchor missing for serialized retained NIR"
    s_tph = s_tph[:m_ns.start()] + (
        "struct tu_serialized_nir\n{\n   void *data;\n   size_t size;\n};\n\n"
        "struct tu_nir_shaders\n{\n"
        "   struct vk_pipeline_cache_object base;\n\n"
        "   /* This is optional, and is only filled out when a library pipeline is\n"
        "    * compiled with RETAIN_LINK_TIME_OPTIMIZATION_INFO.\n    */\n"
        f"   struct tu_serialized_nir nir[{m_ns.group(1)}];\n}};"
    ) + s_tph[m_ns.end():]
    s_tph = re.sub(r"(   struct \{\n)      nir_shader \*nir;(\n      struct tu_shader_key key;\n)",
                   r"\1      struct tu_serialized_nir nir;\2", s_tph, count=1)
    p_tph.write_text(s_tph, encoding="utf-8")

    p_tpc = Path("src/freedreno/vulkan/tu_pipeline.cc")
    s_tpc = p_tpc.read_text(encoding="utf-8")
    repls = [
        ("   for (unsigned i = 0; i < ARRAY_SIZE(shaders->nir); i++)\n      ralloc_free(shaders->nir[i]);",
         "   for (unsigned i = 0; i < ARRAY_SIZE(shaders->nir); i++)\n      free(shaders->nir[i].data);"),
        ("      if (shaders->nir[i]) {\n         blob_write_uint8(blob, 1);\n         nir_serialize(blob, shaders->nir[i], true);",
         "      if (shaders->nir[i].data) {\n         blob_write_uint8(blob, 1);\n         blob_write_uint64(blob, shaders->nir[i].size);\n         blob_write_bytes(blob, shaders->nir[i].data, shaders->nir[i].size);"),
        ("      if (blob_read_uint8(blob)) {\n         shaders->nir[i] =\n            nir_deserialize(NULL, ir3_get_compiler_options(dev->compiler), blob);\n      }",
         "      if (blob_read_uint8(blob)) {\n         size_t size = blob_read_uint64(blob);\n         const void *data = blob_read_bytes(blob, size);\n         if (blob->overrun || !(shaders->nir[i].data = malloc(size))) {\n            tu_nir_shaders_destroy(&dev->vk, &shaders->base);\n            return NULL;\n         }\n         memcpy(shaders->nir[i].data, data, size);\n         shaders->nir[i].size = size;\n      }"),
        ("static struct tu_nir_shaders *\ntu_nir_cache_lookup(",
         "static bool\ntu_serialize_nir(nir_shader *nir, struct tu_serialized_nir *out)\n{\n   struct blob blob;\n   blob_init(&blob);\n   nir_serialize(&blob, nir, true);\n   if (blob.out_of_memory) {\n      blob_finish(&blob);\n      return false;\n   }\n   blob_finish_get_buffer(&blob, &out->data, &out->size);\n   return true;\n}\n\nstatic nir_shader *\ntu_deserialize_nir(void *mem_ctx, struct tu_device *dev,\n                   const struct tu_serialized_nir *serialized)\n{\n   struct blob_reader reader;\n   blob_reader_init(&reader, serialized->data, serialized->size);\n   return nir_deserialize(mem_ctx, ir3_get_compiler_options(dev->compiler),\n                          &reader);\n}\n\nstatic struct tu_nir_shaders *\ntu_nir_cache_lookup("),
        ("   nir_shader *post_link_nir[ARRAY_SIZE(nir)] = { NULL };",
         "   nir_shader *post_link_nir[ARRAY_SIZE(nir)] = { NULL };\n   struct tu_serialized_nir retained_nir[ARRAY_SIZE(nir)] = {};"),
        ("            if (library->shaders[j].nir) {\n               assert(!nir[j]);\n               nir[j] = nir_shader_clone(builder->mem_ctx,\n                     library->shaders[j].nir);",
         "            if (library->shaders[j].nir.data) {\n               assert(!nir[j]);\n               nir[j] = tu_deserialize_nir(builder->mem_ctx, builder->device,\n                                           &library->shaders[j].nir);\n               if (!nir[j])\n                  return VK_ERROR_OUT_OF_HOST_MEMORY;"),
        ("         for (mesa_shader_stage stage = MESA_SHADER_VERTEX;\n              stage < ARRAY_SIZE(nir); stage = static_cast<mesa_shader_stage>(stage + 1)) {\n            if (!post_link_nir[stage])\n               continue;\n\n            nir_shaders->nir[stage] = post_link_nir[stage];\n         }",
         "         bool serialized = nir_shaders;\n         for (mesa_shader_stage stage = MESA_SHADER_VERTEX;\n              stage < ARRAY_SIZE(nir); stage = static_cast<mesa_shader_stage>(stage + 1)) {\n            if (!post_link_nir[stage])\n               continue;\n\n            if (serialized)\n               serialized = tu_serialize_nir(post_link_nir[stage],\n                                             &nir_shaders->nir[stage]);\n            ralloc_free(post_link_nir[stage]);\n            post_link_nir[stage] = NULL;\n         }\n\n         if (!serialized) {\n            result = VK_ERROR_OUT_OF_HOST_MEMORY;\n            goto fail;\n         }"),
        ("         if (nir_shaders->nir[stage]) {\n            post_link_nir[stage] = nir_shaders->nir[stage];\n         }",
         "         if (nir_shaders->nir[stage].data) {\n            retained_nir[stage] = nir_shaders->nir[stage];\n         }"),
        ("         if (!post_link_nir[stage] && library->shaders[stage].nir) {\n            post_link_nir[stage] = library->shaders[stage].nir;",
         "         if (!retained_nir[stage].data && library->shaders[stage].nir.data) {\n            retained_nir[stage] = library->shaders[stage].nir;"),
        ("         library->shaders[stage].nir = post_link_nir[stage];",
         "         library->shaders[stage].nir = retained_nir[stage];"),
    ]
    for a, b in repls:
        assert s_tpc.count(a) == 1, f"tu_pipeline.cc anchor missing: {a[:60]}"
        s_tpc = s_tpc.replace(a, b, 1)
    p_tpc.write_text(s_tpc, encoding="utf-8")
    print("Patched (Gen8): Droid-Deck tu/0002 serialized retained NIR")

PY

    echo "Applying (Gen8) KGSL VBO alias for A8xx command streams (prevents IB-free GPU hangs)..."
    git apply <<'A8XX_VBO_PATCH'
diff --git a/src/freedreno/vulkan/tu_knl.h b/src/freedreno/vulkan/tu_knl.h
index 27f035ff..6e72ffab 100644
--- a/src/freedreno/vulkan/tu_knl.h
+++ b/src/freedreno/vulkan/tu_knl.h
@@ -57,6 +57,9 @@ struct tu_bo {
     * export file descriptor.
     */
    int shared_fd;
+
+   /* Virtual BO the GPU accesses this BO through, or 0 if none. */
+   uint32_t alias_handle;
 #endif
 
    bool implicit_sync : 1;
diff --git a/src/freedreno/vulkan/tu_knl_kgsl.cc b/src/freedreno/vulkan/tu_knl_kgsl.cc
index a9998073..d76a9f9d 100644
--- a/src/freedreno/vulkan/tu_knl_kgsl.cc
+++ b/src/freedreno/vulkan/tu_knl_kgsl.cc
@@ -295,6 +295,95 @@ kgsl_align_flag(uint64_t align)
    return 0;
 }
 
+/* On A8XX, freeing IB memory with a plain GPUMEM_FREE_ID leads to GPU hangs,
+ * even when the GPU is idle. Fetching IBs through a virtual BO alias whose
+ * range is unbound before the memory is freed avoids them.
+ */
+static bool
+kgsl_bo_needs_alias(struct tu_device *dev, enum tu_bo_alloc_flags flags)
+{
+   return (flags & TU_BO_ALLOC_NO_32B_ROLLOVER) &&
+          dev->physical_device->has_sparse &&
+          dev->physical_device->info->chip >= A8XX;
+}
+
+static VkResult
+kgsl_bo_create_alias(struct tu_device *dev, struct tu_bo *bo, uint64_t align)
+{
+   int fd = dev->physical_device->local_fd;
+
+   struct kgsl_gpuobj_alloc alloc = {
+      .size = bo->size,
+      .flags = KGSL_MEMFLAGS_VBO | KGSL_MEMFLAGS_VBO_NO_MAP_ZERO |
+               kgsl_align_flag(align),
+   };
+
+   if (safe_ioctl(fd, IOCTL_KGSL_GPUOBJ_ALLOC, &alloc)) {
+      return vk_errorf(dev, VK_ERROR_OUT_OF_DEVICE_MEMORY,
+                       "GPUOBJ_ALLOC failed (%s)", strerror(errno));
+   }
+
+   struct kgsl_gpumem_get_info info = {
+      .id = alloc.id,
+   };
+
+   struct kgsl_gpumem_bind_range range = {
+      .length = bo->size,
+      .child_id = bo->gem_handle,
+      .op = KGSL_GPUMEM_RANGE_OP_BIND,
+   };
+
+   struct kgsl_gpumem_bind_ranges bind = {
+      .ranges = (uint64_t)(uintptr_t)&range,
+      .ranges_nents = 1,
+      .ranges_size = sizeof(range),
+      .id = alloc.id,
+   };
+
+   if (safe_ioctl(fd, IOCTL_KGSL_GPUMEM_GET_INFO, &info) ||
+       safe_ioctl(fd, IOCTL_KGSL_GPUMEM_BIND_RANGES, &bind)) {
+      VkResult result =
+         vk_errorf(dev, VK_ERROR_OUT_OF_DEVICE_MEMORY,
+                   "binding IB alias failed (%s)", strerror(errno));
+
+      struct kgsl_gpumem_free_id req = {
+         .id = alloc.id,
+      };
+      safe_ioctl(fd, IOCTL_KGSL_GPUMEM_FREE_ID, &req);
+      return result;
+   }
+
+   bo->alias_handle = alloc.id;
+   bo->iova = info.gpuaddr;
+   return VK_SUCCESS;
+}
+
+static void
+kgsl_bo_destroy_alias(struct tu_device *dev, struct tu_bo *bo)
+{
+   int fd = dev->physical_device->local_fd;
+
+   struct kgsl_gpumem_bind_range range = {
+      .length = bo->size,
+      .child_id = bo->gem_handle,
+      .op = KGSL_GPUMEM_RANGE_OP_UNBIND,
+   };
+
+   struct kgsl_gpumem_bind_ranges unbind = {
+      .ranges = (uint64_t)(uintptr_t)&range,
+      .ranges_nents = 1,
+      .ranges_size = sizeof(range),
+      .id = bo->alias_handle,
+   };
+
+   safe_ioctl(fd, IOCTL_KGSL_GPUMEM_BIND_RANGES, &unbind);
+
+   struct kgsl_gpumem_free_id req = {
+      .id = bo->alias_handle,
+   };
+   safe_ioctl(fd, IOCTL_KGSL_GPUMEM_FREE_ID, &req);
+}
+
 static VkResult
 kgsl_bo_init(struct tu_device *dev,
              struct vk_object_base *base,
@@ -386,6 +475,10 @@ kgsl_bo_init(struct tu_device *dev,
       result = kgsl_sparse_vma_map(dev, lazy_vma, bo, 0);
    } else if (flags & TU_BO_ALLOC_REPLAYABLE) {
       result = kgsl_bo_user_map(dev, bo, client_iova);
+   } else if (kgsl_bo_needs_alias(dev, flags)) {
+      result = kgsl_bo_create_alias(dev, bo, align);
+      if (result != VK_SUCCESS)
+         kgsl_bo_finish(dev, bo);
    }
 
    if (result != VK_SUCCESS)
@@ -522,6 +615,9 @@ kgsl_bo_finish(struct tu_device *dev, struct tu_bo *bo)
 
    TU_RMV(bo_destroy, dev, bo);
 
+   if (bo->alias_handle)
+      kgsl_bo_destroy_alias(dev, bo);
+
    struct kgsl_gpumem_free_id req = {
       .id = bo->gem_handle
    };
A8XX_VBO_PATCH
    echo "Applying (Gen8) KGSL retired A8xx IB storage cache (StevenMXZ v39 0006)..."
    git apply <<'A8XX_IB_CACHE_PATCH'
--- a/src/freedreno/vulkan/tu_knl_kgsl.cc
+++ b/src/freedreno/vulkan/tu_knl_kgsl.cc
@@ -384,6 +384,89 @@
    safe_ioctl(fd, IOCTL_KGSL_GPUMEM_FREE_ID, &req);
 }
 
+/* Repeatedly unbinding/freeing A8XX IB storage can invalidate the GPU context
+ * during gameplay even with virtual aliases. Reuse retired storage instead.
+ * This does not extend command-buffer execution lifetimes: only BOs whose last
+ * reference has been dropped enter the cache, just like the suballocator cache.
+ *
+ * Limit idle storage to 256 MiB; live BOs remain outside this cache. Entries own
+ * raw kernel objects, not bo_map pointers, so device-init error cleanup is safe.
+ */
+#define KGSL_IB_CACHE_MAX_BYTES (256ull * 1024 * 1024)
+struct kgsl_ib_cache_entry {
+   struct kgsl_ib_cache_entry *next;
+   uint32_t handle, alias;
+   uint64_t flags, size, iova, requested_size;
+};
+
+struct kgsl_ib_cache {
+   mtx_t mutex;
+   struct kgsl_ib_cache_entry *head;
+   uint64_t bytes;
+   uint32_t hits;
+};
+
+static bool
+kgsl_ib_cache_take(struct tu_device *dev, uint64_t size, uint64_t align,
+                   uint64_t flags, struct kgsl_ib_cache_entry *out)
+{
+   struct kgsl_ib_cache *cache = dev->kgsl_ib_cache;
+   if (!cache)
+      return false;
+   mtx_lock(&cache->mutex);
+   struct kgsl_ib_cache_entry **link = &cache->head;
+   while (*link) {
+      struct kgsl_ib_cache_entry *entry = *link;
+      if (entry->requested_size == size && entry->flags == flags &&
+          (!align || entry->iova % align == 0)) {
+         *link = entry->next;
+         cache->bytes -= entry->size;
+         *out = *entry;
+         free(entry);
+         if ((cache->hits++ % 1024) == 0)
+            mesa_logd("KGSL IB cache: reuses=%u idle_KiB=%llu",
+                      cache->hits, (unsigned long long)(cache->bytes / 1024));
+         mtx_unlock(&cache->mutex);
+         return true;
+      }
+      link = &entry->next;
+   }
+   mtx_unlock(&cache->mutex);
+   return false;
+}
+
+static bool
+kgsl_ib_cache_put(struct tu_device *dev, struct tu_bo *bo)
+{
+   struct kgsl_ib_cache *cache = dev->kgsl_ib_cache;
+   if (!cache || !bo->alias_handle)
+      return false;
+   struct kgsl_ib_cache_entry *entry = (struct kgsl_ib_cache_entry *)malloc(sizeof(*entry));
+   if (!entry)
+      return false;
+   mtx_lock(&cache->mutex);
+   if (cache->bytes + bo->size > KGSL_IB_CACHE_MAX_BYTES) {
+      mtx_unlock(&cache->mutex);
+      free(entry);
+      return false;
+   }
+   *entry = (struct kgsl_ib_cache_entry) {
+      .next = cache->head,
+      .handle = bo->gem_handle,
+      .alias = bo->alias_handle,
+      .flags = bo->kgsl_alloc_flags,
+      .size = bo->size,
+      .iova = bo->iova,
+      .requested_size = bo->kgsl_alloc_size,
+   };
+   /* Clear the sparse-array slot before publishing it to another thread. */
+   memset(bo, 0, sizeof(*bo));
+   cache->head = entry;
+   cache->bytes += entry->size;
+   mtx_unlock(&cache->mutex);
+   return true;
+}
+
 static VkResult
 kgsl_bo_init(struct tu_device *dev,
              struct vk_object_base *base,
@@ -445,11 +528,22 @@
    if (flags & TU_BO_ALLOC_NO_32B_ROLLOVER)
       kgsl_flags |= KGSL_MEMFLAGS_FORCE_32BIT;
 
+   /* KGSL may normalize returned flags; key by the original request. */
+   const uint64_t requested_flags = kgsl_flags;
+   struct kgsl_ib_cache_entry cached = {};
+   bool reused = !lazy_vma && !(flags & TU_BO_ALLOC_REPLAYABLE) &&
+      kgsl_bo_needs_alias(dev, flags) &&
+      kgsl_ib_cache_take(dev, size, align, requested_flags, &cached);
+
    uint32_t id;
    uint64_t mmapsize, gpuaddr;
    int ret;
 
-   if (kgsl_flags >> 32) {
+   if (reused) {
+      id = cached.handle;
+      mmapsize = cached.size;
+      gpuaddr = cached.iova;
+   } else if (kgsl_flags >> 32) {
       /* kgsl_gpumem_alloc_id only has a 32-bit flags field, which would
        * silently drop flags such as KGSL_MEMFLAGS_FORCE_32BIT.
        */
@@ -505,6 +599,9 @@
       .name = tu_debug_bos_add(dev, mmapsize, name),
       .refcnt = 1,
       .shared_fd = -1,
+      .alias_handle = cached.alias,
+      .kgsl_alloc_flags = requested_flags,
+      .kgsl_alloc_size = size,
       .base = base,
    };
 
@@ -516,7 +613,7 @@
       result = kgsl_sparse_vma_map(dev, lazy_vma, bo, 0);
    } else if (flags & TU_BO_ALLOC_REPLAYABLE) {
       result = kgsl_bo_user_map(dev, bo, client_iova);
-   } else if (kgsl_bo_needs_alias(dev, flags)) {
+   } else if (!reused && kgsl_bo_needs_alias(dev, flags)) {
       result = kgsl_bo_create_alias(dev, bo, align);
       if (result != VK_SUCCESS)
          kgsl_bo_finish(dev, bo);
@@ -655,6 +752,9 @@
       close(bo->shared_fd);
 
    TU_RMV(bo_destroy, dev, bo);
+
+   if (kgsl_ib_cache_put(dev, bo))
+      return;
 
    if (bo->alias_handle)
       kgsl_bo_destroy_alias(dev, bo);
@@ -1905,13 +2005,42 @@
 kgsl_device_init(struct tu_device *dev)
 {
    dev->fd = dev->physical_device->local_fd;
+   if (dev->physical_device->info->chip >= A8XX &&
+       dev->physical_device->has_sparse &&
+       debug_get_bool_option("TU_KGSL_IB_CACHE", true)) {
+      dev->kgsl_ib_cache = (struct kgsl_ib_cache *)calloc(1, sizeof(struct kgsl_ib_cache));
+      if (!dev->kgsl_ib_cache)
+         return vk_error(dev, VK_ERROR_OUT_OF_HOST_MEMORY);
+      if (mtx_init(&dev->kgsl_ib_cache->mutex, mtx_plain) != thrd_success) {
+         free(dev->kgsl_ib_cache);
+         dev->kgsl_ib_cache = NULL;
+         return vk_error(dev, VK_ERROR_OUT_OF_HOST_MEMORY);
+      }
+   }
    return VK_SUCCESS;
 }
 
 static void
 kgsl_device_finish(struct tu_device *dev)
 {
-   /* No-op */
+   struct kgsl_ib_cache *cache = dev->kgsl_ib_cache;
+   if (!cache)
+      return;
+   for (struct kgsl_ib_cache_entry *entry = cache->head; entry;) {
+      struct kgsl_ib_cache_entry *next = entry->next;
+      struct tu_bo bo = {};
+      bo.gem_handle = entry->handle;
+      bo.alias_handle = entry->alias;
+      bo.size = entry->size;
+      kgsl_bo_destroy_alias(dev, &bo);
+      struct kgsl_gpumem_free_id req = { .id = entry->handle };
+      safe_ioctl(dev->physical_device->local_fd, IOCTL_KGSL_GPUMEM_FREE_ID, &req);
+      free(entry);
+      entry = next;
+   }
+   mtx_destroy(&cache->mutex);
+   free(cache);
+   dev->kgsl_ib_cache = NULL;
 }
 
 static int
--- a/src/freedreno/vulkan/tu_knl.h
+++ b/src/freedreno/vulkan/tu_knl.h
@@ -60,6 +60,8 @@
 
    /* Virtual BO the GPU accesses this BO through, or 0 if none. */
    uint32_t alias_handle;
+   uint64_t kgsl_alloc_flags;
+   uint64_t kgsl_alloc_size;
 #endif
 
    bool implicit_sync : 1;
--- a/src/freedreno/vulkan/tu_device.h
+++ b/src/freedreno/vulkan/tu_device.h
@@ -360,6 +360,10 @@
     */
    struct tu_suballocator kgsl_profiling_suballoc;
    mtx_t kgsl_profiling_mutex;
+
+#ifdef TU_HAS_KGSL
+   struct kgsl_ib_cache *kgsl_ib_cache;
+#endif
 
    /* VkEvent BO suballocator.  Synchronized by event_mutex.
     */
A8XX_IB_CACHE_PATCH

    CHERRY_NOTE=" Gen8 (upstream Mesa 27.0.0-devel: Adreno 810/812/825/829/830/831/840) +25 audited tu/kgsl/a8xx/ir3 patches +KGSL pwr-constraint."
  else
    CHERRY_NOTE=" Gen8 (upstream Mesa 27.0.0-devel: Adreno 810/812/825/829/830/831/840) +KGSL pwr-constraint."
  fi
else
  # Verify upstream KGSL syncobj merge fix (MR 44838) is present
  grep -q "kgsl_syncobj_merge(struct tu_device \*device" src/freedreno/vulkan/tu_knl_kgsl.cc \
    || { echo "ERROR: Mesa ref ${MESA_REF} lacks upstream kgsl_syncobj_merge fix (MR 44838)"; exit 1; }

  # Cherry-pick verified upstream perf & occlusion-query commits onto 2648b2059f
  if [ "$(git rev-parse --short=10 HEAD)" = "2648b2059f" ]; then
    CHERRY_PICKS=(
      88b01a7c  # tu: Dirty shader consts on set bind only if shaders use set base addrs
      5de9701e  # tu: Don't load dynamic descriptor offsets for the empty FS
      9f257897  # tu,freedreno: Move CS workgroup tile height to an ir3 helper
      38c71656  # tu,freedreno: Speed up 3D image writes in CS by disabling Z-first
      be1c9063  # tu,freedreno: Align compute workgroup tiles to UBWC macrotiles
      905c8390  # ir3: only fuse imad24 if the imul24 is only used by iadd
      35043582  # ir3: fuse umad24
      62c89fff  # tu: Write occlusion query availability after the accumulated result
      98d11362  # tu: Wait for pending occlusion query writes before resetting the query
      008ca930  # ir3: count half registers when deciding to double the thread size
      1c87c601  # tu: WFI before reading registers that were just written
      82faea4f  # tu/autotune: Order dropping an RP history reference before its reaping
      bda4a677  # tu/autotune: Remove latency tracking entries once their spikes are old
      7c9b2268  # tu/autotune: Take one RP history reference per RP decided
      9b0a38ca  # ir3: Renormalize 1-bit results of shfl, movs and read_cond.macro
      91a36b06  # tu: Don't emit scissors when scissor_count = 0.
      cc656a6c  # tu: Avoid 32B rollover only for BOs which may be submitted as IB1
      09a0d205  # tu: Fix tu_descriptor_set UAF in tu_descriptor_set_create
      2860cb49  # ir3: don't align preamble allocs to const_upload_unit
      baa85bd0  # tu/kgsl: Fix single-queue timestamp waits in wait_any
      a21787b3  # tu: Properly wait for mem writes to finish in emit_copy_query_pool_results
      df84ca3e  # ir3/array_to_ssa: don't resolve readers to deleted phis
      497c9e9e  # tu: Use the empty FS when linking without a fragment shader library
      7e40a350  # ir3/ra: compare reloaded defs when merging live-in predicates
      a4a7807c  # ir3/legalize: keep (ss)/(sy) of jumps removed by opt_jump
      # Additional 19 audited A6xx/A7xx shader perf, quirk & hazard fixes
      3fb7bed4  # ir3: run late algebraic to a fixed point in ir3_context_init
      15d4459e  # tu/a6xx: Add and handle QCTDD05884411_stencil_toggle quirk
      07f3b0b4  # tu/a6xx: Limit combined image sampler preload to 16 per stage
      34d4699a  # tu: Disable UBWC for d24s8+msaa on A640
      8a494f24  # tu: Emit pending flushes when ending a command buffer in a s/r chain
      cd38201d  # tu: Fix descriptor set alignment after descriptor pool reset
      6d98187b  # tu: Skip zero sized inline uniform blocks
      1fbff266  # tu: Skip reserved bindings when updating inline uniform blocks
      78fd465c  # tu: Clear unused SP_xS_BASEs
      73334330  # ir3: do not force the doubled threadsize for a variable workgroup size
      046f0aea  # ir3: fix is_{ss,sy}_producer for local atomics
      923686d1  # ir3: fix is_ss_producer for resinfo/resbase
      5d986098  # ir3: fix is_ss_producer for non-ALU instruction writing uGPR
      dad0b94d  # ir3/legalize: use is_{ss,sy}_producer instead of custom logic
      8511f446  # ir3: don't emit alias.rt for relative const movs
      79cb5065  # ir3: add has_valid_alias_flags helper
      2bbd85f5  # ir3: check src flags of aliased collects
      1446d7f9  # ir3: don't create aliases for array srcs
      175382d0  # ir3/cf: check each use against the original opcode
      # Additional 6 audited ir3/sched register-pressure perf cherry-picks
      d0a176967  # ir3/sched: remove references to predicate registers
      944d5eccf  # ir3/sched: move split_addr up in its file
      fb3835436  # ir3/sched: move some common code into split_addr
      9fe3d908e  # ir3/sched: fix check for ready addr users
      f8f832edd  # ir3/sched: add ir to ctx
      9e285a37f  # ir3/sched: allow a0.x/a1.x writes to be scheduled earlier
      # Additional 6 audited tu/nir/ir3 perf, A740 quirk & robustness cherry-picks
      573625ed   # freedreno/common: Convert has_rt_workaround to quirk (prereq for 2cf3bd78/c6032750)
      2cf3bd78   # tu: Point to tu_program_state instead of copying it (~9 KB saved per pipeline bind)
      fa252c1c   # nir/lower_idiv: add an fp32 correction path for 32-bit udiv (prereq for 6259aefc)
      6259aefc   # ir3: use the fp32 udiv correction path
      c6032750   # ir3/a7xx: Add and handle QCTDD11168486_ep_ldc_k_sync quirk (A740)
      c8135a28   # tu: Actually advertise VK_EXT_pipeline_robustness
      # Additional 3 audited upstream stability/correctness cherry-picks
      93cf589e45 # ir3/ra: Fix spillall without merged regs
      3a8ab87f92 # vulkan: use the cloned initial sample locations in CmdBeginRenderPass2
      25b1b40162 # vulkan: only consider ds resolve modes if there is a ds attachment with MSRTSS
      # Additional safest upstream NIR correctness cherry-pick
      895b9ed8a5 # nir: require nnan and nsz for dot-product zero removal
      7a43431e65 # tu: Enable generic clear on all A7XX
      # Additional 10 audited upstream ir3/tu/nir perf & A740 stability cherry-picks
      7578f49e1f # ir3: allow (ei) in non-start blocks in uniform control flow
      0dd04efaaf # tu/autotune: Count samples passed per tile in GMEM
      5c8e91c069 # nir/opt_preamble: Avoid duplicate stores when building a preamble
      8b4443e756 # nir/opt_preamble: Avoid rallocing the remap table
      8159fedf1b # nir/opt_copy_prop_vars: don't create a copies array just to kill nothing
      de02d09b62 # nir/algebraic: optimize bcsel(, fmul(b, ), fmul(b, )) late too
      061fcb83eb # nir/algebraic: optimize ixor/ior(cmp, ncmp) -> true
      7752a81fbd # nir/algebraic: optimize fsub(fadd)/fadd(fsub) late
      e3386e5db1 # nir/algebraic: optimize bcsel(a, inot(b), b) -> ixor(a, b)
      c534b8df83 # freedreno: update SP_DBG_ECO_CNTL magic reg value on A740
      # Additional 5 audited zero-risk ir3/nir/tu compile-time, perf & A7xx gen1 quirk cherry-picks
      df4ac9017f # ir3: keep separate dominance stacks in merge_sets_interfere
      ebbab82c3f # nir: Stop iterating everything when lowering halt to return
      8086086e8f # nir/opt_intrinsics: optimize more bitwise alu of inverse_ballot
      f657bc3863 # tu: Lower optimalBufferCopy{Offset,RowPitch}Alignment
      51310ddae8 # ir3: Implement QCTDD07824087 quirk on a7xx gen1
      # Additional 6 audited zero-risk KGSL/LRZ/ir3 stability cherry-picks
      df911094d3 # tu/kgsl: Actually pass KGSL_MEMFLAGS_FORCE_32BIT to the kernel
      b10b47de3d # tu/kgsl: Fall back to a 256 GiB VA size without KGSL_PROP_GPU_VA64_SIZE
      50623f710a # tu: Disable LRZ for imported depth images
      71b1ea6361 # ir3/cf: only fold when all uses convert to the same size
      d1ceff6dcc # ir3: Add missing icsel_eqz to lower_bit_size
      c0eb605afd # ir3/sched: order kills after bary.f's with DAG edges
      0bcc50d880 # tu: Emit GPU-patched vis stream packets into IB2s (fixes secondary/simultaneous GMEM faults)
      # Additional 10 audited zero-risk ir3/tu/vulkan-runtime perf & stability cherry-picks
      d1e58e6a12 # nir: Add has_imad16 and has_imad8 options and imad fusion rules (prereq for dbb6d6d9)
      dbb6d6d963 # ir3: fuse 8/16bit imad
      b2b2bfc013 # nir: Add a lowering for find_lsb with ufind_msb_rev and bitfield_reverse (prereq for ed2c40e6)
      ed2c40e6e7 # ir3: Use NIR lowering for find_lsb instead of home-rolled
      b5578b09a8 # vulkan/runtime: Return both aspects in DS feedback loops helper (Turnip LRZ stencil feedback loop)
      5755e59f03 # vulkan: ignore cbAttachmentCount when needed (dynamic color blend crash/OOB fix)
      ed5259cc0f # vulkan/graphics_state: fix replacing incomplete render pass state (GPL rendering fix)
      6a26bd5032 # vulkan: fix rasterization order access tracking (prevent sticky ROA bits)
      793bc53b92 # tu: Update input attachment idx when MSRTSS internal is used
      c035bdfaa1 # vulkan/android: Force linear for depth AHBs when compression disabled
      # Additional 9 audited zero-risk NIR perf & compile-time cherry-picks
      750c3d39f2 # nir/opt_algebraic: collapse ishr into ubfe too
      d6767255ce # nir/opt_algebraic: don't rely on pattern order to make some bfe opts correct
      56b352a706 # nir/opt_uub: optimize iabs(not_negative)
      736033e2c9 # nir/opt_uub: optimize imax(0, not_negative)
      9d013bcc25 # nir/algebraic: optimize iand(fneo(0.0, a), flt(#b, fabs(a)))
      487d4ba493 # nir/opt_algebraic: Simplify conversion of index into strided address
      7ca342ccd6 # nir/range_analysis: remove fixed sized alloca
      2b2c962f62 # nir/range_analysis: allocate temporary set on the stack
      0d8f6690a7 # nir/opt_sink: Handle load_global_constant
      # Additional 2 audited upstream tu perf & LRZ correctness cherry-picks
      a1715ff7 # tu: Skip dynamic descriptor copies on purely static binds
      cc358607 # tu/lrz: Disable LRZ write when FS reads input attachments
      # Additional 11 audited NIR when() prereqs + BFE/shift perf cherry-picks
      ec317022   # nir/search: allow overwriting the components of replacement expressions
      5781cbb2   # nir/algebraic: use type_size/type_has_size helpers
      89a115a7   # nir/search: rename conditions to condition flags
      a8cbbb84   # nir/search: add more fields to nir_search_state
      353db483   # nir/algebraic: don't redefine variable_cond array
      1b09d639   # nir/search: add when() transform conditions
      92c4f960   # nir/algebraic: Fix a syntax error with Python < 3.12
      3ee26bfc   # nir/search: try transform condition for commutative variants
      73d0af6d0b # nir/opt_algebraic: create ubfe from ishr and iand
      9dd0088eae # nir/opt_algebraic: convert bfe to single shift if possible
      a9840eb282 # nir/opt_algebraic: combine more shifts followed by bfe into bfe
    )
    for sha in "${CHERRY_PICKS[@]}"; do
      echo "Cherry-picking ${sha}..."
      git cherry-pick --no-commit "${sha}"
    done
    echo "Applying scoped 245fb9d0 (tu: mark dynamic descriptor sizes of empty shaders unknown)..."
    git diff 245fb9d0^ 245fb9d0 -- src/freedreno/vulkan/tu_shader.cc | git apply
    echo "Applying scoped 51b547df (tu: Avoid GMEM blit-event resolves for 4444 and 1555 formats)..."
    git diff 51b547df^ 51b547df -- src/freedreno/vulkan/tu_clear_blit.cc | git apply
    echo "Applying scoped cd30db68fc (util/u_idalloc: keep sparse allocations inside their segment)..."
    git diff cd30db68fc^ cd30db68fc -- src/util/u_idalloc.c | git apply
    echo "Applying scoped c9ce420e (vulkan: fix lookup of VkRenderingAttachmentLocationInfo)..."
    git diff c9ce420e^ c9ce420e -- src/vulkan/runtime/vk_render_pass.c | git apply
    echo "Applying 4381ad6f (ir3: disable imul -> umul_16x16 so umul24 fuses to umad24)..."
    python3 - <<'PY_UMUL16'
from pathlib import Path
p_c = Path("src/freedreno/ir3/ir3_compiler.c")
s_c = p_c.read_text(encoding="utf-8")
old_u16 = "   .has_umul_16x16 = true,\n"
new_u16 = (
    "   /* umul24 can be fused to umad24 (4381ad6f); umul_16x16 cannot. */\n"
    "   .has_umul_16x16 = false,\n"
)
assert s_c.count(old_u16) == 1, "ir3_compiler.c has_umul_16x16 anchor mismatch"
p_c.write_text(s_c.replace(old_u16, new_u16, 1), encoding="utf-8")
print("Patched ir3_compiler.c: .has_umul_16x16 = false (4381ad6f)")
PY_UMUL16
    echo "Applying upstream MR !47005 d4fa0bb9 + e95c868c (a6xx gen1/gen2 CP_DRAW_INDIRECT_MULTI GMEM hang fix)..."
    git diff d4fa0bb9^ d4fa0bb9 -- src/freedreno/common/freedreno_dev_info.h src/freedreno/vulkan/tu_cmd_buffer.cc | git apply
    python3 - <<'PY_INDIRECT'
from pathlib import Path
p = Path("src/freedreno/common/freedreno_devices.py")
s = p.read_text(encoding="utf-8")
assert s.count("        predicated_binning_quirk = True,\n") == 3, "a6xx gen1/gen2 predicated_binning_quirk count mismatch"
s = s.replace(
    "        predicated_binning_quirk = True,\n",
    "        predicated_binning_quirk = True,\n        indirect_multi_binning_quirk = True,\n",
)
old_620 = "                                         predicated_binning_quirk = False)],\n"
new_620 = (
    "                                         predicated_binning_quirk = False,\n"
    "                                         indirect_multi_binning_quirk = False)],\n"
)
assert s.count(old_620) == 1, "a620 predicated_binning_quirk anchor mismatch"
s = s.replace(old_620, new_620, 1)
old_702 = "            predicated_binning_quirk = False,\n            )\n"
new_702 = (
    "            predicated_binning_quirk = False,\n"
    "            indirect_multi_binning_quirk = False,\n"
    "            )\n"
)
assert s.count(old_702) == 1, "a702 predicated_binning_quirk anchor mismatch"
s = s.replace(old_702, new_702, 1)
p.write_text(s, encoding="utf-8")
print("Patched freedreno_devices.py: indirect_multi_binning_quirk (d4fa0bb9)")
PY_INDIRECT
    git diff e95c868c^ e95c868c | git apply
    echo "Applying scoped 8d91b023 (ir3: Set the descriptor prefetch limit per GPU and per stage)..."
    git diff 8d91b023^ 8d91b023 -- src/freedreno/ir3/ir3_nir_opt_preamble.c | git apply
    python3 - <<'PY_PREFETCH'
from pathlib import Path

p_di = Path("src/freedreno/common/freedreno_dev_info.h")
s_di = p_di.read_text(encoding="utf-8")
old_di = "      bool prefetch_sam_helpers_quirk;\n"
new_di = (
    "      bool prefetch_sam_helpers_quirk;\n\n"
    "      /* Per-GPU, per-stage descriptor prefetch limits (MR !46648 / 8d91b023). */\n"
    "      uint32_t max_desc_prefetches_fs;\n"
    "      uint32_t max_desc_prefetches_non_fs;\n"
    "      uint32_t max_desc_prefetches_binning_vs;\n"
)
assert s_di.count(old_di) == 1, "freedreno_dev_info.h prefetch_sam_helpers_quirk anchor mismatch"
p_di.write_text(s_di.replace(old_di, new_di, 1), encoding="utf-8")

p_dv = Path("src/freedreno/common/freedreno_devices.py")
s_dv = p_dv.read_text(encoding="utf-8")
old_base = "        prefetch_sam_helpers_quirk = True,\n"
new_base = (
    "        prefetch_sam_helpers_quirk = True,\n\n"
    "        # Measured on a740, a750 and a830 (8d91b023).\n"
    "        max_desc_prefetches_fs = 16,\n"
    "        max_desc_prefetches_non_fs = 16,\n"
    "        max_desc_prefetches_binning_vs = 32,\n"
)
assert s_dv.count(old_base) == 1, "freedreno_devices.py a7xx_base prefetch anchor mismatch"
s_dv = s_dv.replace(old_base, new_base, 1)

old_g1 = "a7xx_gen1 = GPUProps(\n        supports_uav_ubwc = True,\n"
new_g1 = (
    "a7xx_gen1 = GPUProps(\n"
    "        supports_uav_ubwc = True,\n"
    "        # Measured on a725 (8d91b023).\n"
    "        max_desc_prefetches_fs = 4,\n"
    "        max_desc_prefetches_non_fs = 8,\n"
    "        max_desc_prefetches_binning_vs = 16,\n"
)
assert s_dv.count(old_g1) == 1, "freedreno_devices.py a7xx_gen1 prefetch anchor mismatch"
s_dv = s_dv.replace(old_g1, new_g1, 1)
p_dv.write_text(s_dv, encoding="utf-8")
print("Patched freedreno_dev_info.h & freedreno_devices.py: max_desc_prefetches_* (8d91b023)")
PY_PREFETCH
    echo "Applying scoped b3068ad7f0 (tu: Use SUBPASS_FENCE only on a7xx gen2+)..."
    git diff b3068ad7f0^ b3068ad7f0 -- src/freedreno/vulkan/tu_clear_blit.cc src/freedreno/vulkan/tu_cmd_buffer.cc src/freedreno/vulkan/tu_cmd_buffer.h src/freedreno/vulkan/tu_query_pool.cc | git apply
    python3 - <<'PY_SUBPASS_FENCE'
from pathlib import Path

p_di = Path("src/freedreno/common/freedreno_dev_info.h")
s_di = p_di.read_text(encoding="utf-8")
old_di = "      /* On a750+ SUBPASS_FENCE also implicitly does CCU_RESOLVE_CLEAN */\n      bool subpass_fence_cleans_resolve;\n"
new_di = (
    "      /* Whether SUBPASS_FENCE can be used as a lighter-weight GMEM-only\n"
    "       * UCHE invalidate and slice-local wait for by-region barriers (MR !47178 / b3068ad7f0).\n"
    "       */\n"
    "      bool has_subpass_fence;\n\n"
    "      /* On a750+ SUBPASS_FENCE also implicitly does CCU_RESOLVE_CLEAN */\n"
    "      bool subpass_fence_cleans_resolve;\n"
)
assert s_di.count(old_di) == 1, "freedreno_dev_info.h subpass_fence anchor mismatch"
p_di.write_text(s_di.replace(old_di, new_di, 1), encoding="utf-8")

p_dv = Path("src/freedreno/common/freedreno_devices.py")
s_dv = p_dv.read_text(encoding="utf-8")
old_dv = "        has_implicit_fragface_fragcoord_ij_linear = True,\n"
new_dv = (
    "        has_implicit_fragface_fragcoord_ij_linear = True,\n"
    "        has_subpass_fence = True,\n"
)
assert s_dv.count(old_dv) == 2, "freedreno_devices.py a7xx_gen2/gen3 anchor mismatch"
p_dv.write_text(s_dv.replace(old_dv, new_dv), encoding="utf-8")
print("Patched freedreno_dev_info.h & freedreno_devices.py: has_subpass_fence on a7xx gen2+ (b3068ad7f0)")
PY_SUBPASS_FENCE

    # Audited A6xx/A7xx stability fixes (Banners-Turnip / StevenMXZ / WinNative):
    # - A7xx gen1 (A720/A725/A730): disable has_early_preamble & has_scalar_predicates (prevents hangs/glitches)
    # - Keep upstream A630/A650 D32S8 EARLY_Z_LATE_Z -> LATE_Z workaround intact (avoids A650 GPU hangs)
    # Note: Do NOT hardcode enable_tp_ubwc_flag_hint on FD740 — Peanuts Native's vka_driver.c auto-sets
    # FD_DEV_FEATURES=enable_tp_ubwc_flag_hint=<1|0> (requires LIB_NAME starting with vulkan.ad0) to match the system driver (v7xx=1, v6xx=0).
    python3 - <<'PY'
import re
from pathlib import Path

# 1) A7xx gen1 (A720/A725/A730) quirks
p_devs = Path("src/freedreno/common/freedreno_devices.py")
s_devs = p_devs.read_text(encoding="utf-8")
m = re.search(r"^a7xx_gen1 = GPUProps\(\n((?:[ \t]+.*\n|\n)*?)^[ \t]*\)", s_devs, re.M)
assert m, "a7xx_gen1 block not found in freedreno_devices.py"
body = m.group(1)
for key in ("has_early_preamble", "has_scalar_predicates"):
    rx = re.compile(rf"^([ \t]*{key}[ \t]*=[ \t]*)\w+", re.M)
    if rx.search(body):
        body = rx.sub(r"\g<1>False", body, count=1)
    else:
        body += f"        {key} = False,\n"
s_devs = s_devs[:m.start(1)] + body + s_devs[m.end(1):]
compile(s_devs, str(p_devs), "exec")
p_devs.write_text(s_devs, encoding="utf-8")
print("Patched (A7xx gen1): disabled has_early_preamble & has_scalar_predicates")

# 2) Adreno 722 (SD 7 Gen 4 / Dragonwing Q7790 / Retroid Pocket Duo, chip_id 0x43020100):
#    Replace Mesa's A730-based A722 entry (num_ccu=1) with Vauzi-17/710 hardware-captured
#    raw_magic_regs and num_ccu=2. (A710 & A720 are already in upstream Mesa >= 4db0b15c.)
def _find_call_end(text, start):
    depth, started, quote, esc = 0, False, None, False
    for i in range(start, len(text)):
        ch = text[i]
        if quote:
            if esc:
                esc = False
            elif ch == "\\":
                esc = True
            elif ch == quote:
                quote = None
            continue
        if ch in ("'", '"'):
            quote = ch
            continue
        if ch == "(":
            depth += 1
            started = True
        elif ch == ")":
            depth -= 1
            if started and depth == 0:
                j = i + 1
                while j < len(text) and text[j] in " \t\r\n":
                    j += 1
                return j
    raise RuntimeError("Could not find end of add_gpus block")

fd722_block = """# BEGIN FD722_CUSTOM
a722_raw_magic_regs = [
        [A6XXRegs.REG_A6XX_UCHE_CACHE_WAYS, 0x00000000],
        [A6XXRegs.REG_A6XX_TPL1_DBG_ECO_CNTL, 0x03000000],
        [A6XXRegs.REG_A6XX_TPL1_DBG_ECO_CNTL1, 0x00000700],
        [A6XXRegs.REG_A6XX_SP_CHICKEN_BITS, 0x00000400],
        [A6XXRegs.REG_A7XX_SP_CHICKEN_BITS_1, 0x01400400],
        [A6XXRegs.REG_A7XX_SP_CHICKEN_BITS_2, 0x00000010],
        [A6XXRegs.REG_A7XX_SP_CHICKEN_BITS_3, 0x00000000],
        [A6XXRegs.REG_A7XX_UCHE_UNKNOWN_0E10, 0x00000000],
        [A6XXRegs.REG_A7XX_UCHE_UNKNOWN_0E11, 0x00000000],
        [A6XXRegs.REG_A7XX_SP_HLSQ_DBG_ECO_CNTL, 0x00000000],
        [A6XXRegs.REG_A6XX_SP_DBG_ECO_CNTL, 0x11000000],
        [A6XXRegs.REG_A6XX_PC_MODE_CNTL, 0x0000003f],
        [A6XXRegs.REG_A6XX_PC_DBG_ECO_CNTL, 0x20100000],
        [A6XXRegs.REG_A7XX_PC_UNKNOWN_9E24, 0x01fc7f00],
        [A6XXRegs.REG_A7XX_VFD_DBG_ECO_CNTL, 0x00000000],
        [A6XXRegs.REG_A7XX_SP_ISDB_CNTL, 0x00000000],
        [A6XXRegs.REG_A7XX_SP_UNKNOWN_AE6A, 0x00000000],
        [A6XXRegs.REG_A7XX_SP_HLSQ_TIMEOUT_THRESHOLD_DP, 0x00000080],
        [A6XXRegs.REG_A7XX_SP_HLSQ_DBG_ECO_CNTL_1, 0x00000000],
        [A6XXRegs.REG_A7XX_SP_HLSQ_MODE_CNTL, 0x00000000],
        [A6XXRegs.REG_A7XX_SP_UNKNOWN_AB01, 0x00000001],
        [A6XXRegs.REG_A7XX_SP_UNKNOWN_AB22, 0x00000000],
        [A6XXRegs.REG_A7XX_SP_UNKNOWN_B310, 0x00000000],
        [A6XXRegs.REG_A7XX_SP_UNKNOWN_0CE2,   0x00000000],
        [A6XXRegs.REG_A7XX_SP_UNKNOWN_0CE2+1, 0x00000000],
        [A6XXRegs.REG_A7XX_SP_UNKNOWN_0CE4,   0x00000000],
        [A6XXRegs.REG_A7XX_SP_UNKNOWN_0CE4+1, 0x00000000],
        [A6XXRegs.REG_A7XX_SP_UNKNOWN_0CE6,   0x00000000],
        [A6XXRegs.REG_A7XX_SP_UNKNOWN_0CE6+1, 0x00000000],
        [A6XXRegs.REG_A7XX_GRAS_ROTATION_CNTL, 0x00000000],
        [A6XXRegs.REG_A6XX_GRAS_DBG_ECO_CNTL,  0x00000800],
        [A6XXRegs.REG_A7XX_RB_UNKNOWN_8E79, 0x00000000],
        [A6XXRegs.REG_A7XX_RB_LRZ_CNTL2, 0x00000000],
        [A6XXRegs.REG_A7XX_RB_CCU_DBG_ECO_CNTL, 0x00080000],
        [A6XXRegs.REG_A6XX_VPC_DBG_ECO_CNTL, 0x02000000],
        [A6XXRegs.REG_A6XX_UCHE_UNKNOWN_0E12, 0x03200000],
        [A6XXRegs.REG_A6XX_RB_RBP_CNTL,     0x0],
        [A6XXRegs.REG_A6XX_RB_DBG_ECO_CNTL, 0x0],
]

add_gpus([
        GPUId(chip_id=0x43020100, name="FD722"),
        GPUId(chip_id=0xffff43020100, name="FD722"),
    ], A6xxGPUInfo(
        CHIP.A7XX,
        [a7xx_base, a7xx_gen1, GPUProps(disable_gmem = True)],
        num_ccu = 2,
        tile_align_w = 64,
        tile_align_h = 32,
        tile_max_w = 1024,
        tile_max_h = 1024,
        num_vsc_pipes = 32,
        cs_shared_mem_size = 32 * 1024,
        wave_granularity = 2,
        fibers_per_sp = 128 * 2 * 16,
        highest_bank_bit = 16,
        raw_magic_regs = a722_raw_magic_regs,
    ))
# END FD722_CUSTOM

"""
for _chip in ("0x43020100", "0xffff43020100"):
    _needle = f"chip_id={_chip}"
    while True:
        _idx = s_devs.find(_needle)
        if _idx < 0:
            break
        _st = s_devs.rfind("add_gpus([", 0, _idx)
        assert _st >= 0, f"Found {_needle}, missing add_gpus start"
        s_devs = s_devs[:_st] + s_devs[_find_call_end(s_devs, _st):]
_anc = s_devs.find("chip_id=0x07030002")
assert _anc >= 0, "FD725 anchor chip_id=0x07030002 not found"
_bst = s_devs.rfind("add_gpus([", 0, _anc)
assert _bst >= 0, "FD725 add_gpus start not found"
s_devs = s_devs[:_bst] + fd722_block + s_devs[_bst:]
compile(s_devs, str(p_devs), "exec")
p_devs.write_text(s_devs, encoding="utf-8")
print("Patched (A722): Vauzi-17 hardware raw_magic_regs & num_ccu=2")

# 2b) Default sysmem (disable_gmem = True) on A710, A720, and A722 (small/buggy GMEM);
#     overridable via TU_DEBUG=gmem. Leaves A6xx, A725, A730, A740, A750 untouched.
for _a7_chip in ("0x07010000", "0x43020000"):
    _cidx = s_devs.find(f"chip_id={_a7_chip}")
    assert _cidx >= 0, f"A7xx chip {_a7_chip} not found in freedreno_devices.py"
    _pidx = s_devs.find("[a7xx_base, a7xx_gen1],", _cidx)
    assert _pidx >= 0 and _pidx - _cidx < 400, f"A7xx props anchor not found for {_a7_chip}"
    s_devs = s_devs[:_pidx] + "[a7xx_base, a7xx_gen1, GPUProps(disable_gmem = True)]," + s_devs[_pidx + len("[a7xx_base, a7xx_gen1],"):]
compile(s_devs, str(p_devs), "exec")
p_devs.write_text(s_devs, encoding="utf-8")

p_di_std = Path("src/freedreno/common/freedreno_dev_info.h")
s_di_std = p_di_std.read_text(encoding="utf-8")
if "bool disable_gmem;" not in s_di_std:
    assert s_di_std.count("   } props;\n") == 1, "freedreno_dev_info.h props anchor mismatch (std)"
    s_di_std = s_di_std.replace("   } props;\n", "      bool disable_gmem;\n   } props;\n", 1)
    p_di_std.write_text(s_di_std, encoding="utf-8")

p_cmd_std = Path("src/freedreno/vulkan/tu_cmd_buffer.cc")
s_cmd_std = p_cmd_std.read_text(encoding="utf-8")
old_sysmem = (
    '   if (TU_DEBUG(SYSMEM)) {\n'
    '      cmd->state.rp.force_render_mode_reason = "TU_DEBUG(SYSMEM)";\n'
    '      return true;\n'
    '   }\n'
)
new_sysmem = old_sysmem + (
    '\n'
    '   if (cmd->device->physical_device->dev_info.props.disable_gmem && !TU_DEBUG(GMEM)) {\n'
    '      cmd->state.rp.force_render_mode_reason = "GPU default sysmem (TU_DEBUG=gmem to override)";\n'
    '      return true;\n'
    '   }\n'
)
assert s_cmd_std.count(old_sysmem) == 1, "tu_cmd_buffer.cc TU_DEBUG(SYSMEM) anchor mismatch (std)"
p_cmd_std.write_text(s_cmd_std.replace(old_sysmem, new_sysmem, 1), encoding="utf-8")
print("Patched (A710/A720/A722): disable_gmem = True (default sysmem, TU_DEBUG=gmem overrides)")

# 3) Droid-Deck tu/0002: keep retained LTO NIR serialized (prevents Android ralloc mmap exhaustion)
p_tph = Path("src/freedreno/vulkan/tu_pipeline.h")
s_tph = p_tph.read_text(encoding="utf-8")
if "struct tu_serialized_nir" not in s_tph:
    m_ns = re.search(
        r"struct tu_nir_shaders\n\{\n"
        r"   struct vk_pipeline_cache_object base;\n\n"
        r"   /\* This is optional, and is only filled out when a library pipeline is\n"
        r"    \* compiled with RETAIN_LINK_TIME_OPTIMIZATION_INFO\.\n"
        r"    \*/\n"
        r"   nir_shader \*nir\[(\w+)\];\n\};",
        s_tph,
    )
    m_lib = re.search(r"(   struct \{\n)      nir_shader \*nir;(\n      struct tu_shader_key key;\n)", s_tph)
    assert m_ns and m_lib, "tu_pipeline.h anchor missing for serialized retained NIR"
    s_tph = s_tph[:m_ns.start()] + (
        "struct tu_serialized_nir\n{\n   void *data;\n   size_t size;\n};\n\n"
        "struct tu_nir_shaders\n{\n"
        "   struct vk_pipeline_cache_object base;\n\n"
        "   /* This is optional, and is only filled out when a library pipeline is\n"
        "    * compiled with RETAIN_LINK_TIME_OPTIMIZATION_INFO.\n    */\n"
        f"   struct tu_serialized_nir nir[{m_ns.group(1)}];\n}};"
    ) + s_tph[m_ns.end():]
    s_tph = re.sub(r"(   struct \{\n)      nir_shader \*nir;(\n      struct tu_shader_key key;\n)",
                   r"\1      struct tu_serialized_nir nir;\2", s_tph, count=1)
    p_tph.write_text(s_tph, encoding="utf-8")

    p_tpc = Path("src/freedreno/vulkan/tu_pipeline.cc")
    s_tpc = p_tpc.read_text(encoding="utf-8")
    repls = [
        ("   for (unsigned i = 0; i < ARRAY_SIZE(shaders->nir); i++)\n      ralloc_free(shaders->nir[i]);",
         "   for (unsigned i = 0; i < ARRAY_SIZE(shaders->nir); i++)\n      free(shaders->nir[i].data);"),
        ("      if (shaders->nir[i]) {\n         blob_write_uint8(blob, 1);\n         nir_serialize(blob, shaders->nir[i], true);",
         "      if (shaders->nir[i].data) {\n         blob_write_uint8(blob, 1);\n         blob_write_uint64(blob, shaders->nir[i].size);\n         blob_write_bytes(blob, shaders->nir[i].data, shaders->nir[i].size);"),
        ("      if (blob_read_uint8(blob)) {\n         shaders->nir[i] =\n            nir_deserialize(NULL, ir3_get_compiler_options(dev->compiler), blob);\n      }",
         "      if (blob_read_uint8(blob)) {\n         size_t size = blob_read_uint64(blob);\n         const void *data = blob_read_bytes(blob, size);\n         if (blob->overrun || !(shaders->nir[i].data = malloc(size))) {\n            tu_nir_shaders_destroy(&dev->vk, &shaders->base);\n            return NULL;\n         }\n         memcpy(shaders->nir[i].data, data, size);\n         shaders->nir[i].size = size;\n      }"),
        ("static struct tu_nir_shaders *\ntu_nir_cache_lookup(",
         "static bool\ntu_serialize_nir(nir_shader *nir, struct tu_serialized_nir *out)\n{\n   struct blob blob;\n   blob_init(&blob);\n   nir_serialize(&blob, nir, true);\n   if (blob.out_of_memory) {\n      blob_finish(&blob);\n      return false;\n   }\n   blob_finish_get_buffer(&blob, &out->data, &out->size);\n   return true;\n}\n\nstatic nir_shader *\ntu_deserialize_nir(void *mem_ctx, struct tu_device *dev,\n                   const struct tu_serialized_nir *serialized)\n{\n   struct blob_reader reader;\n   blob_reader_init(&reader, serialized->data, serialized->size);\n   return nir_deserialize(mem_ctx, ir3_get_compiler_options(dev->compiler),\n                          &reader);\n}\n\nstatic struct tu_nir_shaders *\ntu_nir_cache_lookup("),
        ("   nir_shader *post_link_nir[ARRAY_SIZE(nir)] = { NULL };",
         "   nir_shader *post_link_nir[ARRAY_SIZE(nir)] = { NULL };\n   struct tu_serialized_nir retained_nir[ARRAY_SIZE(nir)] = {};"),
        ("            if (library->shaders[j].nir) {\n               assert(!nir[j]);\n               nir[j] = nir_shader_clone(builder->mem_ctx,\n                     library->shaders[j].nir);",
         "            if (library->shaders[j].nir.data) {\n               assert(!nir[j]);\n               nir[j] = tu_deserialize_nir(builder->mem_ctx, builder->device,\n                                           &library->shaders[j].nir);\n               if (!nir[j])\n                  return VK_ERROR_OUT_OF_HOST_MEMORY;"),
        ("         for (mesa_shader_stage stage = MESA_SHADER_VERTEX;\n              stage < ARRAY_SIZE(nir); stage = static_cast<mesa_shader_stage>(stage + 1)) {\n            if (!post_link_nir[stage])\n               continue;\n\n            nir_shaders->nir[stage] = post_link_nir[stage];\n         }",
         "         bool serialized = nir_shaders;\n         for (mesa_shader_stage stage = MESA_SHADER_VERTEX;\n              stage < ARRAY_SIZE(nir); stage = static_cast<mesa_shader_stage>(stage + 1)) {\n            if (!post_link_nir[stage])\n               continue;\n\n            if (serialized)\n               serialized = tu_serialize_nir(post_link_nir[stage],\n                                             &nir_shaders->nir[stage]);\n            ralloc_free(post_link_nir[stage]);\n            post_link_nir[stage] = NULL;\n         }\n\n         if (!serialized) {\n            result = VK_ERROR_OUT_OF_HOST_MEMORY;\n            goto fail;\n         }"),
        ("         if (nir_shaders->nir[stage]) {\n            post_link_nir[stage] = nir_shaders->nir[stage];\n         }",
         "         if (nir_shaders->nir[stage].data) {\n            retained_nir[stage] = nir_shaders->nir[stage];\n         }"),
        ("         if (!post_link_nir[stage] && library->shaders[stage].nir) {\n            post_link_nir[stage] = library->shaders[stage].nir;",
         "         if (!retained_nir[stage].data && library->shaders[stage].nir.data) {\n            retained_nir[stage] = library->shaders[stage].nir;"),
        ("         library->shaders[stage].nir = post_link_nir[stage];",
         "         library->shaders[stage].nir = retained_nir[stage];"),
    ]
    for a, b in repls:
        assert s_tpc.count(a) == 1, f"tu_pipeline.cc anchor missing: {a[:60]}"
        s_tpc = s_tpc.replace(a, b, 1)
    p_tpc.write_text(s_tpc, encoding="utf-8")
    print("Patched (A6xx/A7xx): Droid-Deck tu/0002 serialized retained NIR")

# Droid-Deck/Drivers PR #29: skip unused A6XX load_state CS space on A7XX+ & trim pipeline/shader suballocs
p_sah = Path("src/freedreno/vulkan/tu_suballoc.h")
s_sah = p_sah.read_text(encoding="utf-8")
old_sah = "void\ntu_suballoc_bo_free(struct tu_suballocator *suballoc, struct tu_suballoc_bo *bo);"
new_sah = (
    "void\n"
    "tu_suballoc_bo_trim(struct tu_suballocator *suballoc,\n"
    "                    struct tu_suballoc_bo *suballoc_bo,\n"
    "                    uint32_t used_size);\n\n" + old_sah
)
assert s_sah.count(old_sah) == 1, "tu_suballoc.h anchor mismatch"
p_sah.write_text(s_sah.replace(old_sah, new_sah, 1), encoding="utf-8")

p_sac = Path("src/freedreno/vulkan/tu_suballoc.cc")
s_sac = p_sac.read_text(encoding="utf-8")
old_sac = "void\ntu_suballoc_bo_free(struct tu_suballocator *suballoc, struct tu_suballoc_bo *bo)"
new_sac = (
    "void\n"
    "tu_suballoc_bo_trim(struct tu_suballocator *suballoc,\n"
    "                    struct tu_suballoc_bo *suballoc_bo,\n"
    "                    uint32_t used_size)\n"
    "{\n"
    "   assert(used_size <= suballoc_bo->size);\n"
    "   if (!suballoc->bo || suballoc->bo != suballoc_bo->bo)\n"
    "      return;\n\n"
    "   uint64_t offset = suballoc_bo->iova - suballoc->bo->iova;\n"
    "   if (offset + suballoc_bo->size == suballoc->next_offset) {\n"
    "      suballoc_bo->size = used_size;\n"
    "      suballoc->next_offset = offset + used_size;\n"
    "   }\n"
    "}\n\n" + old_sac
)
assert s_sac.count(old_sac) == 1, "tu_suballoc.cc anchor mismatch"
p_sac.write_text(s_sac.replace(old_sac, new_sac, 1), encoding="utf-8")

p_tpc2 = Path("src/freedreno/vulkan/tu_pipeline.cc")
s_tpc2 = p_tpc2.read_text(encoding="utf-8")
tpc_edits = [
    (
        "         if (!binding->array_size)\n            continue;",
        "         if (!binding->array_size ||\n"
        "             (j == set_layout->binding_count - 1 &&\n"
        "              set_layout->has_variable_descriptors))\n"
        "            continue;",
    ),
    (
        "      if (set_combined_state(builder, pipeline,\n"
        "                             VK_GRAPHICS_PIPELINE_LIBRARY_PRE_RASTERIZATION_SHADERS_BIT_EXT |\n"
        "                             VK_GRAPHICS_PIPELINE_LIBRARY_FRAGMENT_SHADER_BIT_EXT)) {\n"
        "         size += tu6_load_state_size(pipeline, layout);\n"
        "      }\n"
        "   } else {\n"
        "      size += tu6_load_state_size(pipeline, layout);\n"
        "   }",
        "      if (dev->physical_device->info->chip == A6XX &&\n"
        "          set_combined_state(builder, pipeline,\n"
        "                             VK_GRAPHICS_PIPELINE_LIBRARY_PRE_RASTERIZATION_SHADERS_BIT_EXT |\n"
        "                             VK_GRAPHICS_PIPELINE_LIBRARY_FRAGMENT_SHADER_BIT_EXT)) {\n"
        "         size += tu6_load_state_size(pipeline, layout);\n"
        "      }\n"
        "   } else if (dev->physical_device->info->chip == A6XX) {\n"
        "      size += tu6_load_state_size(pipeline, layout);\n"
        "   }",
    ),
    (
        "   TU_RMV(cmd_buffer_suballoc_bo_create, dev, &pipeline->bo);\n"
        "   tu_cs_init_suballoc(&pipeline->cs, dev, &pipeline->bo);\n\n"
        "   return VK_SUCCESS;\n"
        "}",
        "   TU_RMV(cmd_buffer_suballoc_bo_create, dev, &pipeline->bo);\n"
        "   tu_cs_init_suballoc(&pipeline->cs, dev, &pipeline->bo);\n\n"
        "   return VK_SUCCESS;\n"
        "}\n\n"
        "static void\n"
        "tu_pipeline_trim_cs(struct tu_device *dev, struct tu_pipeline *pipeline)\n"
        "{\n"
        "   if (unlikely(dev->vk.memory_trace_data.is_enabled) ||\n"
        "       pipeline->cs.status != VK_SUCCESS || !pipeline->bo.bo)\n"
        "      return;\n\n"
        "   uint32_t *start = static_cast<uint32_t *>(tu_suballoc_bo_map(&pipeline->bo));\n"
        "   uint32_t used = (pipeline->cs.cur - start) * sizeof(uint32_t);\n"
        "   pipeline->cs.end = pipeline->cs.cur;\n\n"
        "   mtx_lock(&dev->pipeline_mutex);\n"
        "   tu_suballoc_bo_trim(&dev->pipeline_suballoc, &pipeline->bo, used);\n"
        "   mtx_unlock(&dev->pipeline_mutex);\n"
        "}",
    ),
    (
        "   tu_pipeline_builder_emit_state<CHIP>(builder, *pipeline);\n",
        "   tu_pipeline_builder_emit_state<CHIP>(builder, *pipeline);\n"
        "   tu_pipeline_trim_cs(builder->device, *pipeline);\n",
    ),
    (
        "   if (CHIP == A6XX) {\n"
        "      tu6_emit_load_state(dev, &pipeline->base, layout);\n"
        "   }\n\n"
        "   tu_append_executable(&pipeline->base, v, nir_initial_disasm);",
        "   if (CHIP == A6XX) {\n"
        "      tu6_emit_load_state(dev, &pipeline->base, layout);\n"
        "   }\n"
        "   tu_pipeline_trim_cs(dev, &pipeline->base);\n\n"
        "   tu_append_executable(&pipeline->base, v, nir_initial_disasm);",
    ),
]
for a, b in tpc_edits:
    assert s_tpc2.count(a) == 1, f"tu_pipeline.cc anchor mismatch: {a[:55]}"
    s_tpc2 = s_tpc2.replace(a, b, 1)
p_tpc2.write_text(s_tpc2, encoding="utf-8")

p_shc = Path("src/freedreno/vulkan/tu_shader.cc")
s_shc = p_shc.read_text(encoding="utf-8")
old_shc = (
    "      if (safe_const) {\n"
    "         tu_cs_begin_sub_stream(&shader->cs, vpc_size, &sub_cs);\n"
    "         TU_CALLX(dev, tu6_emit_vpc)(&sub_cs, NULL, NULL, NULL, safe_const, NULL);\n"
    "         shader->safe_const_binning_state =\n"
    "            tu_cs_end_draw_state(&shader->cs, &sub_cs);\n"
    "      }\n"
    "   }\n\n"
    "   return VK_SUCCESS;\n"
    "}"
)
new_shc = (
    "      if (safe_const) {\n"
    "         tu_cs_begin_sub_stream(&shader->cs, vpc_size, &sub_cs);\n"
    "         TU_CALLX(dev, tu6_emit_vpc)(&sub_cs, NULL, NULL, NULL, safe_const, NULL);\n"
    "         shader->safe_const_binning_state =\n"
    "            tu_cs_end_draw_state(&shader->cs, &sub_cs);\n"
    "      }\n"
    "   }\n\n"
    "   if (likely(!dev->vk.memory_trace_data.is_enabled) &&\n"
    "       shader->cs.status == VK_SUCCESS && shader->bo.bo) {\n"
    "      uint32_t *start = static_cast<uint32_t *>(tu_suballoc_bo_map(&shader->bo));\n"
    "      uint32_t used = (shader->cs.cur - start) * sizeof(uint32_t);\n"
    "      shader->cs.end = shader->cs.cur;\n"
    "      pthread_mutex_lock(&dev->pipeline_mutex);\n"
    "      tu_suballoc_bo_trim(&dev->pipeline_suballoc, &shader->bo, used);\n"
    "      pthread_mutex_unlock(&dev->pipeline_mutex);\n"
    "   }\n\n"
    "   return VK_SUCCESS;\n"
    "}"
)
assert s_shc.count(old_shc) == 1, "tu_shader.cc anchor mismatch"
p_shc.write_text(s_shc.replace(old_shc, new_shc, 1), encoding="utf-8")
print("Patched: Droid-Deck PR #29 (suballoc CS trim)")
# Droid-Deck autotune_bandwidth: remove 10% GMEM bandwidth penalty (11 -> 10)
p_at = Path("src/freedreno/vulkan/tu_autotune.cc")
s_at = p_at.read_text(encoding="utf-8")
old_at = "         gmem_bandwidth = (gmem_bandwidth * 11 + total_draw_call_bandwidth) / 10;\n"
new_at = "         gmem_bandwidth = (gmem_bandwidth * 10 + total_draw_call_bandwidth) / 10;\n"
assert s_at.count(old_at) == 1, "tu_autotune.cc gmem_bandwidth anchor mismatch"
p_at.write_text(s_at.replace(old_at, new_at, 1), encoding="utf-8")
print("Patched: Droid-Deck autotune_bandwidth (11 -> 10)")
PY
    CHERRY_NOTE=" +138 audited tu/ir3/a6xx/a7xx perf/stability patches +KGSL pwr-constraint."
  else
    CHERRY_NOTE=" +KGSL pwr-constraint."
  fi
fi

# 3b. Shared audited A6xx/A7xx + A8xx perf patches:
#     - ir3/sched: prefer lower live_effect() in choose_instr_inc() (TU_IR3_SCHED_LOWER_LIVE, default true)
#     - tu: spec-safe vertex buffer binding deduplication (TU_VB_DEDUP, default true)
python3 - <<'PY_SHARED_PERF'
from pathlib import Path

# 1) ir3_sched.c: prefer lower live register effect when pressure increases
p_sc = Path("src/freedreno/ir3/ir3_sched.c")
s_sc = p_sc.read_text(encoding="utf-8")
old_inc = '#include "util/u_math.h"\n'
new_inc = (
    '#include "util/u_debug.h"\n'
    '#include "util/u_math.h"\n'
    '\n'
    'DEBUG_GET_ONCE_BOOL_OPTION(tu_ir3_sched_lower_live, "TU_IR3_SCHED_LOWER_LIVE", true)\n'
)
assert s_sc.count(old_inc) == 1, "ir3_sched.c include anchor mismatch"
s_sc = s_sc.replace(old_inc, new_inc, 1)

old_d = (
    "   unsigned chosen_distance = 0;\n"
    "\n"
    "   /* Pick the max delay of the remaining ready set. */\n"
)
new_d = (
    "   unsigned chosen_distance = 0;\n"
    "   int chosen_live = 0;\n"
    "   const bool prefer_lower_live = debug_get_option_tu_ir3_sched_lower_live();\n"
    "\n"
    "   /* Pick the max delay of the remaining ready set. */\n"
)
assert s_sc.count(old_d) == 1, "ir3_sched.c chosen_distance anchor mismatch"
s_sc = s_sc.replace(old_d, new_d, 1)

old_cmp = (
    "      unsigned distance = nearest_use(n->instr);\n"
    "\n"
    "      if (!chosen || rank > chosen_rank ||\n"
    "          (rank == chosen_rank && distance < chosen_distance)) {\n"
    "         chosen = n;\n"
    "         chosen_distance = distance;\n"
    "         chosen_rank = rank;\n"
    "      }\n"
)
new_cmp = (
    "      unsigned distance = nearest_use(n->instr);\n"
    "      int live = prefer_lower_live ? live_effect(n->instr) : 0;\n"
    "\n"
    "      bool better = !chosen || rank > chosen_rank;\n"
    "      if (!better && rank == chosen_rank) {\n"
    "         if (prefer_lower_live) {\n"
    "            better = (live < chosen_live) ||\n"
    "                     (live == chosen_live && distance < chosen_distance);\n"
    "         } else {\n"
    "            better = distance < chosen_distance;\n"
    "         }\n"
    "      }\n"
    "      if (better) {\n"
    "         chosen = n;\n"
    "         chosen_distance = distance;\n"
    "         chosen_rank = rank;\n"
    "         chosen_live = live;\n"
    "      }\n"
)
assert s_sc.count(old_cmp) == 1, "ir3_sched.c cmp anchor mismatch"
p_sc.write_text(s_sc.replace(old_cmp, new_cmp, 1), encoding="utf-8")
print("Patched: ir3_sched prefer lower live_effect (TU_IR3_SCHED_LOWER_LIVE)")

# 2) tu_cmd_buffer.cc: spec-safe vertex buffer draw-state deduplication
p_cb = Path("src/freedreno/vulkan/tu_cmd_buffer.cc")
s_cb = p_cb.read_text(encoding="utf-8")

old_rst = "   cmd_buffer->state.max_vbs_bound = 0;\n"
new_rst = (
    "   cmd_buffer->state.max_vbs_bound = 0;\n"
    "   cmd_buffer->state.vertex_buffers = {};\n"
)
assert s_cb.count(old_rst) == 1, "tu_cmd_buffer.cc max_vbs_bound anchor mismatch"
s_cb = s_cb.replace(old_rst, new_rst, 1)

old_vb = (
    "VKAPI_ATTR void VKAPI_CALL\n"
    "tu_CmdBindVertexBuffers2(VkCommandBuffer commandBuffer,\n"
    "                         uint32_t firstBinding,\n"
    "                         uint32_t bindingCount,\n"
    "                         const VkBuffer *pBuffers,\n"
    "                         const VkDeviceSize *pOffsets,\n"
    "                         const VkDeviceSize *pSizes,\n"
    "                         const VkDeviceSize *pStrides)\n"
    "{\n"
    "   VK_FROM_HANDLE(tu_cmd_buffer, cmd, commandBuffer);\n"
    "   struct tu_cs cs;\n"
    "\n"
    "   cmd->state.max_vbs_bound = MAX2(\n"
    "      cmd->state.max_vbs_bound, firstBinding + bindingCount);\n"
    "\n"
    "   if (pStrides) {\n"
    "      vk_cmd_set_vertex_binding_strides(&cmd->vk, firstBinding, bindingCount,\n"
    "                                        pStrides);\n"
    "   }\n"
)
new_vb = (
    '#include "util/u_debug.h"\n'
    '\n'
    'DEBUG_GET_ONCE_BOOL_OPTION(tu_vb_dedup, "TU_VB_DEDUP", true)\n'
    '\n'
    "VKAPI_ATTR void VKAPI_CALL\n"
    "tu_CmdBindVertexBuffers2(VkCommandBuffer commandBuffer,\n"
    "                         uint32_t firstBinding,\n"
    "                         uint32_t bindingCount,\n"
    "                         const VkBuffer *pBuffers,\n"
    "                         const VkDeviceSize *pOffsets,\n"
    "                         const VkDeviceSize *pSizes,\n"
    "                         const VkDeviceSize *pStrides)\n"
    "{\n"
    "   VK_FROM_HANDLE(tu_cmd_buffer, cmd, commandBuffer);\n"
    "   struct tu_cs cs;\n"
    "\n"
    "   /* Always update dynamic strides first so pipeline dirty bits stay spec-compliant. */\n"
    "   if (pStrides) {\n"
    "      vk_cmd_set_vertex_binding_strides(&cmd->vk, firstBinding, bindingCount,\n"
    "                                        pStrides);\n"
    "   }\n"
    "\n"
    "   if (debug_get_option_tu_vb_dedup() &&\n"
    "       cmd->state.vertex_buffers.iova != 0 &&\n"
    "       cmd->state.max_vbs_bound >= firstBinding + bindingCount) {\n"
    "      bool identical = true;\n"
    "      for (uint32_t i = 0; i < bindingCount; i++) {\n"
    "         uint32_t b = firstBinding + i;\n"
    "         uint64_t base = 0;\n"
    "         uint32_t size = 0;\n"
    "         if (pBuffers[i] != VK_NULL_HANDLE) {\n"
    "            struct tu_buffer *buf = tu_buffer_from_handle(pBuffers[i]);\n"
    "            base = vk_buffer_address(&buf->vk, pOffsets[i]);\n"
    "            size = vk_buffer_range(&buf->vk, pOffsets[i], pSizes ? pSizes[i] : VK_WHOLE_SIZE);\n"
    "         }\n"
    "         if (cmd->state.vb[b].base != base || cmd->state.vb[b].size != size) {\n"
    "            identical = false;\n"
    "            break;\n"
    "         }\n"
    "      }\n"
    "      if (identical)\n"
    "         return;\n"
    "   }\n"
    "\n"
    "   cmd->state.max_vbs_bound = MAX2(\n"
    "      cmd->state.max_vbs_bound, firstBinding + bindingCount);\n"
)
assert s_cb.count(old_vb) == 1, "tu_CmdBindVertexBuffers2 anchor mismatch"
p_cb.write_text(s_cb.replace(old_vb, new_vb, 1), encoding="utf-8")
print("Patched: spec-safe tu_CmdBindVertexBuffers2 dedup (TU_VB_DEDUP)")
PY_SHARED_PERF

echo "Applying shared Droid-Deck tu/0003 (release oversized CS BOs on reset)..."
git apply <<'DD_CS_RESET_PATCH'
From 0e04a882308f96ac4c971b3152f8b7c197e5cdb1 Mon Sep 17 00:00:00 2001
From: xlulx <92148312+xlulx@users.noreply.github.com>
Date: Sat, 28 Nov 2026 14:37:16 +0300
Subject: [PATCH] tu: Release oversized command stream BOs on reset

A command stream doubles the size of its next BO every time it runs out
of space and keeps the last, largest BO when it is reset, while the
next BO size never shrinks. A command buffer that is recycled for
smaller work therefore keeps the largest BO it ever needed. Counter-
Strike 2 recycles about 1,700 command buffers, and their streams grow
by about 150 MiB a minute while it sits in its main menu, past 900 MiB
within minutes.

On reset, release the kept BO when it is more than four times what the
stream recorded since the last reset, and size the next BO from that.
---
 src/freedreno/vulkan/tu_cs.cc | 40 ++++++++++++++++++++++++++++++-----
 src/freedreno/vulkan/tu_cs.h  |  1 +
 2 files changed, 36 insertions(+), 5 deletions(-)

diff --git a/src/freedreno/vulkan/tu_cs.cc b/src/freedreno/vulkan/tu_cs.cc
index 57508f8..3a8374a 100644
--- a/src/freedreno/vulkan/tu_cs.cc
+++ b/src/freedreno/vulkan/tu_cs.cc
@@ -9,6 +9,8 @@
 #include "tu_rmv.h"
 #include "tu_suballoc.h"
 
+#include "util/u_math.h"
+
 uint32_t tu_cs_fail_sink[TU_CS_FAIL_SINK_SIZE];
 
 /* There is a limit to IB size supported by HW,
@@ -35,6 +37,7 @@ tu_cs_init(struct tu_cs *cs,
 
    cs->device = device;
    cs->mode = mode;
+   cs->initial_size = initial_size;
    cs->next_bo_size = initial_size;
    cs->name = name;
 }
@@ -557,6 +560,15 @@ tu_cs_reset(struct tu_cs *cs)
       return;
    }
 
+   /* Dwords recorded since the last reset, when they can be counted. */
+   uint32_t used = UINT32_MAX;
+   if (cs->read_only.bo_count && !cs->read_write.bo_count &&
+       cs->start == cs->read_only.bos[cs->read_only.bo_count - 1]->map) {
+      used = cs->cur - cs->start;
+      for (uint32_t i = 0; i + 1 < cs->read_only.bo_count; ++i)
+         used += cs->read_only.bos[i]->size / sizeof(uint32_t);
+   }
+
    for (uint32_t i = 0; i + 1 < cs->read_only.bo_count; ++i) {
       TU_RMV(resource_destroy, cs->device, cs->read_only.bos[i]);
       tu_bo_finish(cs->device, cs->read_only.bos[i]);
@@ -570,12 +582,30 @@ tu_cs_reset(struct tu_cs *cs)
    assert(!cs->writeable);
 
    if (cs->read_only.bo_count) {
-      cs->read_only.bos[0] = cs->read_only.bos[cs->read_only.bo_count - 1];
-      cs->read_only.bo_count = 1;
+      struct tu_bo *last = cs->read_only.bos[cs->read_only.bo_count - 1];
+      uint32_t last_size = tu_sanitize_ib_size(last->size / sizeof(uint32_t));
+
+      /* The next BO's size doubles every time a stream runs out of space and
+       * the last, largest BO is kept, so without this a command buffer that
+       * is reused for smaller work keeps the largest BO it ever needed.
+       * Apps that recycle thousands of command buffers accumulate hundreds
+       * of MiB this way.
+       */
+      if (used != UINT32_MAX && last_size > cs->initial_size &&
+          last_size / 4 > used) {
+         TU_RMV(resource_destroy, cs->device, last);
+         tu_bo_finish(cs->device, last);
+         cs->read_only.bo_count = 0;
+         cs->start = cs->cur = cs->reserved_end = cs->end = NULL;
+         cs->next_bo_size = tu_sanitize_ib_size(
+            MAX2(cs->initial_size, util_next_power_of_two(MAX2(used, 1) * 2)));
+      } else {
+         cs->read_only.bos[0] = last;
+         cs->read_only.bo_count = 1;
 
-      cs->start = cs->cur = cs->reserved_end = static_cast<uint32_t *>(cs->read_only.bos[0]->map);
-      cs->end = cs->start + tu_sanitize_ib_size(cs->read_only.bos[0]->size /
-                                                sizeof(uint32_t));
+         cs->start = cs->cur = cs->reserved_end = static_cast<uint32_t *>(last->map);
+         cs->end = cs->start + last_size;
+      }
    }
 
    if (cs->read_write.bo_count) {
diff --git a/src/freedreno/vulkan/tu_cs.h b/src/freedreno/vulkan/tu_cs.h
index 4c1bef2..f9905c3 100644
--- a/src/freedreno/vulkan/tu_cs.h
+++ b/src/freedreno/vulkan/tu_cs.h
@@ -117,6 +117,7 @@ struct tu_cs
    bool writeable;
    /* Whether entries of this CS may be submitted to the kernel as IB1s. */
    bool ib1;
+   uint32_t initial_size;
    uint32_t next_bo_size;
    VkResult status;
 
-- 
2.53.0
DD_CS_RESET_PATCH
echo "Applying shared Droid-Deck nir/0001 (keep 32-bit offset wrap with offset_shift)..."
git apply <<'DD_OFFSET_WRAP_PATCH'
From 0000000000000000000000000000000000000000 Mon Sep 17 00:00:00 2001
From: K11MCH1 <81425424+K11MCH1@users.noreply.github.com>
Date: Sat, 31 Oct 2026 20:58:32 +0900
Subject: [PATCH] nir/lower_explicit_io: Keep the 32-bit offset wrap with
 offset_shift

With offset_shift, explicit_io_offset_from_deref() shifts the array
stride right before the multiply, so an array term becomes
index * (stride >> shift). The byte offset this replaces,
index * stride, is a 32-bit value that wraps. Pre-shifting keeps the
bits that the wrap would drop, so for a large index
(index * stride mod 2^32) >> shift and index * (stride >> shift)
differ by a multiple of 2^(32 - shift). Only ir3 sets
max_offset_shift, so this affects freedreno and Turnip.

vkd3d-proton emits raw buffer indices that rely on the wrap. Unreal
Engine 5 Nanite's cluster culling stores hardware-raster clusters from
the end of a uvec2 list, and its SPIR-V computes the slot as
0x1fffffff - k + MaxVisibleClusters, that is
(MaxVisibleClusters - 1 - k) + 2^29. Turnip turned that into the dword
offset 2 * (MaxVisibleClusters - 1 - k) + 2^30, 4 GiB past the
binding, so robust buffer access dropped every store. The hardware
rasterizer then read zero records and drew one cluster over and over,
and those surfaces were missing (Lords of the Fallen 2023, UE 5.1).

By SPIR-V rules that index is out of bounds, so dropping the store is
allowed. Masking the shifted term with UINT32_MAX >> shift for 32-bit
offsets gives back exactly the result of the wrapped byte offset, as
before offset_shift.

Tested on Adreno 840 (KGSL):
  A compute shader storing to uvec2[] at 0x1fffffff - k + n
  (n = 1024, robustBufferAccess on): 0/64 stores landed before,
  64/64 at element n - 1 - k after.
  A Lords of the Fallen frame capture replayed on the device:
  hardware-raster cluster records 0/1100 before, 1100/1100 after, and
  the missing geometry is drawn.
No VK-CTS run.

Fixes: 30716cc5243 ("nir/lower_explicit_io: add support for offset_shift")
Fixes: 7752cc26c45 ("ir3: use offset_shift for SSBO intrinsics")
---
 src/compiler/nir/nir_lower_explicit_io.c | 6 ++++++
 1 file changed, 6 insertions(+)

diff --git a/src/compiler/nir/nir_lower_explicit_io.c b/src/compiler/nir/nir_lower_explicit_io.c
index 9367150..f45ba13 100644
--- a/src/compiler/nir/nir_lower_explicit_io.c
+++ b/src/compiler/nir/nir_lower_explicit_io.c
@@ -1246,6 +1246,12 @@ explicit_io_offset_from_deref(nir_builder *b, nir_deref_instr *deref,
          offset = nir_amul_imm(b, index, stride);
       }
 
+      /* Keep ((index * stride) mod 2^32) >> shift: vkd3d-proton raw buffer
+       * indices rely on the 32-bit byte offset wrapping.
+       */
+      if (shift && offset_bit_size == 32)
+         offset = nir_iand_imm(b, offset, UINT32_MAX >> shift);
+
       return offset;
    }
 
-- 
2.43.0
DD_OFFSET_WRAP_PATCH
echo "Applying shared Droid-Deck ir3/0006 (ir3 shuffle broadcast optimization)..."
git apply <<'DD_SHUFFLE_PATCH'
diff --git a/src/freedreno/ir3/ir3_lower_subgroups.c b/src/freedreno/ir3/ir3_lower_subgroups.c
index c95780a..2a25cce 100644
--- a/src/freedreno/ir3/ir3_lower_subgroups.c
+++ b/src/freedreno/ir3/ir3_lower_subgroups.c
@@ -838,6 +838,67 @@ make_shuffle_uniform(nir_builder *b, nir_def *val, nir_def *index,
    return nir_load_var(b, result);
 }
 
+/* Variant of make_shuffle_uniform for shuffle(val, abs_index) with a divergent
+ * abs_index. Each iteration takes the absolute index and the relative offset
+ * of the first unserved invocation, and serves every invocation that wants the
+ * same absolute source (a broadcast through read_invocation_cond_ir3) as well
+ * as every invocation that wants the same relative offset (a uniform rotate).
+ * Each iteration retires all invocations of at least one distinct absolute
+ * index and one distinct relative offset, so the loop never takes more
+ * iterations than make_shuffle_uniform, and a broadcast with a divergent index
+ * (e.g. one source per half of the wave) takes one iteration per distinct
+ * source instead of roughly one per invocation. An iteration costs a few more
+ * instructions than in make_shuffle_uniform. All invocations stay active for
+ * the shfl, as in make_shuffle_uniform.
+ */
+static nir_def *
+make_shuffle_mixed(nir_builder *b, nir_def *val, nir_def *abs_index,
+                   nir_def *rel_index)
+{
+   nir_variable *done =
+      nir_local_variable_create(b->impl, glsl_bool_type(), "done");
+   nir_store_var(b, done, nir_imm_false(b), 1);
+   nir_variable *result =
+      nir_local_variable_create(b->impl, glsl_type_for_def(val), "result");
+   nir_store_var(b, result, nir_undef(b, 1, val->bit_size), 1);
+
+   nir_loop *loop = nir_push_loop(b);
+   {
+      nir_def *was_done = nir_load_var(b, done);
+      nir_def *pending = nir_inot(b, was_done);
+      nir_def *next_abs = nir_read_invocation_cond_ir3(
+         b, abs_index->bit_size, abs_index, pending);
+      next_abs->divergent = false;
+      nir_def *next_rel = nir_read_invocation_cond_ir3(
+         b, rel_index->bit_size, rel_index, pending);
+      next_rel->divergent = false;
+
+      nir_def *bcast = nir_read_invocation_cond_ir3(
+         b, val->bit_size, val,
+         nir_ieq(b, nir_load_subgroup_invocation(b), next_abs));
+      bcast->divergent = false;
+      nir_def *rot = shuffle_to_uniform(b, nir_intrinsic_shuffle, val, next_rel);
+
+      nir_def *hit_abs = nir_ieq(b, abs_index, next_abs);
+      nir_def *hit_rel = nir_ieq(b, rel_index, next_rel);
+      nir_def *take_abs = nir_iand(b, pending, hit_abs);
+      nir_def *take_rel =
+         nir_iand(b, pending, nir_iand(b, nir_inot(b, hit_abs), hit_rel));
+
+      nir_def *res = nir_load_var(b, result);
+      res = nir_bcsel(b, take_rel, rot, res);
+      res = nir_bcsel(b, take_abs, bcast, res);
+      nir_store_var(b, result, res, 1);
+
+      nir_def *now_done = nir_ior(b, was_done, nir_ior(b, hit_abs, hit_rel));
+      nir_store_var(b, done, now_done, 1);
+      nir_break_if(b, nir_vote_all(b, 1, now_done));
+   }
+   nir_pop_loop(b, loop);
+
+   return nir_load_var(b, result);
+}
+
 static nir_def *
 lower_shuffle(nir_builder *b, nir_instr *instr, void *data)
 {
@@ -846,11 +907,25 @@ lower_shuffle(nir_builder *b, nir_instr *instr, void *data)
    nir_def *index = intrin->src[1].ssa;
 
    if (intrin->intrinsic == nir_intrinsic_shuffle) {
+      nir_def *abs_index = index;
+      /* A uniform absolute index is a broadcast, which needs no loop. The new
+       * paths are only used for 32-bit values; other bit sizes keep the
+       * rotate-based lowering below.
+       */
+      if (!abs_index->divergent && val->bit_size == 32) {
+         nir_def *res = nir_read_invocation_cond_ir3(
+            b, val->bit_size, val,
+            nir_ieq(b, nir_load_subgroup_invocation(b), abs_index));
+         res->divergent = false;
+         return res;
+      }
       /* The hw only does relative shuffles/rotates so transform shuffle(val, x)
        * into rotate(val, x - gl_SubgroupInvocationID) which is valid since we
        * make sure to only use it with uniform indices.
        */
       index = nir_isub(b, index, nir_load_subgroup_invocation(b));
+      if (val->bit_size == 32)
+         return make_shuffle_mixed(b, val, abs_index, index);
    }
 
    if (!index->divergent) {
DD_SHUFFLE_PATCH

# 3c. Peanuts Native GPU clock floor fix (docs/reference/frame-rate.md):
#     Gen7 hwsched kernels only apply Peanuts Native's KGSL_PROP_PWR_CONSTRAINT
#     (DM_VK_GPU_FLOOR) when the KGSL context is created with KGSL_CONTEXT_PWR_CONSTRAINT.
#     Falls back cleanly without the flag if any kernel rejects it.
python3 - <<'PY'
from pathlib import Path

p = Path("src/freedreno/vulkan/tu_knl_kgsl.cc")
src = p.read_text(encoding="utf-8")

old = """   struct kgsl_drawctxt_create req = {
      .flags = KGSL_CONTEXT_SAVE_GMEM |
              KGSL_CONTEXT_NO_GMEM_ALLOC |
              KGSL_CONTEXT_PREAMBLE,
   };

   int ret = safe_ioctl(dev->physical_device->local_fd, IOCTL_KGSL_DRAWCTXT_CREATE, &req);"""

new = """   struct kgsl_drawctxt_create req = {
      .flags = KGSL_CONTEXT_SAVE_GMEM |
              KGSL_CONTEXT_NO_GMEM_ALLOC |
              KGSL_CONTEXT_PREAMBLE |
              KGSL_CONTEXT_PWR_CONSTRAINT,
   };

   int ret = safe_ioctl(dev->physical_device->local_fd, IOCTL_KGSL_DRAWCTXT_CREATE, &req);
   if (ret) {
      req.flags &= ~KGSL_CONTEXT_PWR_CONSTRAINT;
      ret = safe_ioctl(dev->physical_device->local_fd, IOCTL_KGSL_DRAWCTXT_CREATE, &req);
   }"""

assert old in src, "Failed to locate kgsl_submitqueue_new flags in tu_knl_kgsl.cc"
p.write_text(src.replace(old, new, 1), encoding="utf-8")
print("Patched kgsl_submitqueue_new with KGSL_CONTEXT_PWR_CONSTRAINT (+ fallback)")

# 3d. Safe u_gralloc UBWC detection for newer Android/Qualcomm grallocs (whitebelyash/Vauzi-17):
#     Newer Qualcomm gralloc versions omit the 'gmsm' magic; read the UBWC bit whenever numInts >= 2.
import re
p_ug = Path("src/util/u_gralloc/u_gralloc_fallback.c")
s_ug = p_ug.read_text(encoding="utf-8")
m_ug = re.search(r"#ifdef HAS_FREEDRENO\n.*?#endif", s_ug, re.S)
assert m_ug, "HAS_FREEDRENO block not found in u_gralloc_fallback.c"
new_ug = """#ifdef HAS_FREEDRENO
   /* Newer Qualcomm gralloc versions omit the 'gmsm' magic; read the UBWC
    * flag whenever the handle carries the extra ints (keeps numInts >= 2 guard).
    */
   if (hnd->handle->numInts >= 2) {
      /* This UBWC flag was introduced in a5xx. */
      bool ubwc = hnd->handle->data[hnd->handle->numFds + 1] & 0x08000000;
      out->modifier = ubwc ? DRM_FORMAT_MOD_QCOM_COMPRESSED : DRM_FORMAT_MOD_LINEAR;
   }
#endif"""
p_ug.write_text(s_ug[:m_ug.start()] + new_ug + s_ug[m_ug.end():], encoding="utf-8")
print("Patched u_gralloc_fallback.c: always-on UBWC detection with numInts >= 2 guard")

# 3e. ARMSX2 6c6e8bc1b6: allocate uncached host-visible memory as KGSL IOCOHERENT cached-coherent
#     on Adreno 722 (0x43020100) and Adreno 8xx under KGSL (matches Qualcomm stock driver).
p_td2 = Path("src/freedreno/vulkan/tu_device.cc")
s_td2 = p_td2.read_text(encoding="utf-8")
old_cc = "      if (instance->drirc.misc.override_uncached_as_cache_coherent) {"
new_cc = (
    "      const bool a722 = (device->dev_id.chip_id & 0xffffffff) == 0x43020100;\n"
    "      const bool a8xx_kgsl = device->info->chip >= A8XX && is_kgsl(instance);\n"
    "      if (instance->drirc.misc.override_uncached_as_cache_coherent ||\n"
    "          a722 || a8xx_kgsl) {"
)
assert s_td2.count(old_cc) == 1, "tu_device.cc override_uncached_as_cache_coherent anchor mismatch"
p_td2.write_text(s_td2.replace(old_cc, new_cc, 1), encoding="utf-8")
print("Patched tu_device.cc: KGSL IOCOHERENT cached-coherent memory for A722 & A8xx (ARMSX2 6c6e8bc1b6)")

PY

# 3f. ARMSX2 5f28b1d723: keep grown command-stream BOs across tu_cs_reset() (auto-freed after 128 recordings)
echo "Applying ARMSX2 5f28b1d723 (keep command-stream BOs across tu_cs_reset)..."
git apply <<'ARMSX2_CS_BO_PATCH'
diff --git a/src/freedreno/vulkan/tu_cs.cc b/src/freedreno/vulkan/tu_cs.cc
index 57508f82067..aeb01e9994f 100644
--- a/src/freedreno/vulkan/tu_cs.cc
+++ b/src/freedreno/vulkan/tu_cs.cc
@@ -93,12 +93,12 @@ tu_cs_init_suballoc(struct tu_cs *cs, struct tu_device *device,
 void
 tu_cs_finish(struct tu_cs *cs)
 {
-   for (uint32_t i = 0; i < cs->read_only.bo_count; ++i) {
+   for (uint32_t i = 0; i < cs->read_only.kept_count; ++i) {
       TU_RMV(resource_destroy, cs->device, cs->read_only.bos[i]);
       tu_bo_finish(cs->device, cs->read_only.bos[i]);
    }
 
-   for (uint32_t i = 0; i < cs->read_write.bo_count; ++i) {
+   for (uint32_t i = 0; i < cs->read_write.kept_count; ++i) {
       TU_RMV(resource_destroy, cs->device, cs->read_write.bos[i]);
       tu_bo_finish(cs->device, cs->read_write.bos[i]);
    }
@@ -168,8 +168,27 @@ tu_cs_add_bo(struct tu_cs *cs, uint32_t size)
 
    struct tu_bo_array *bos = cs->writeable ? &cs->read_write : &cs->read_only;
 
+   /* Take a BO kept by tu_cs_reset() if one is large enough. Its contents
+    * are stale, like those of the BO a reset stream starts in.
+    */
+   for (uint32_t i = bos->bo_count; i < bos->kept_count; ++i) {
+      struct tu_bo *kept_bo = bos->bos[i];
+      if (kept_bo->size < (uint64_t) size * sizeof(uint32_t))
+         continue;
+
+      bos->bos[i] = bos->bos[bos->bo_count];
+      bos->bos[bos->bo_count++] = kept_bo;
+
+      cs->start = cs->cur = cs->reserved_end =
+         static_cast<uint32_t *>(kept_bo->map);
+      cs->end = cs->start +
+                tu_sanitize_ib_size(kept_bo->size / sizeof(uint32_t));
+
+      return VK_SUCCESS;
+   }
+
    /* grow cs->bos if needed */
-   if (bos->bo_count == bos->bo_capacity) {
+   if (bos->kept_count == bos->bo_capacity) {
       uint32_t new_capacity = MAX2(4, 2 * bos->bo_capacity);
       struct tu_bo **new_bos = static_cast<struct tu_bo **>(
          realloc(bos->bos, new_capacity * sizeof(struct tu_bo *)));
@@ -201,6 +220,12 @@ tu_cs_add_bo(struct tu_cs *cs, uint32_t size)
 
    TU_RMV(cmd_buffer_bo_create, cs->device, new_bo);
 
+   /* The new BO goes after the ones in use; the kept BO in its place moves
+    * to the end.
+    */
+   if (bos->bo_count < bos->kept_count)
+      bos->bos[bos->kept_count] = bos->bos[bos->bo_count];
+   bos->kept_count++;
    bos->bos[bos->bo_count++] = new_bo;
 
    cs->start = cs->cur = cs->reserved_end = static_cast<uint32_t *>(new_bo->map);
@@ -541,6 +566,61 @@ tu_cs_reserve_space(struct tu_cs *cs, uint32_t reserved_size)
    return VK_SUCCESS;
 }
 
+/**
+ * Make the BOs of one array of \a cs ready for the next recording. \a cur is
+ * where the array's next packet would have gone.
+ *
+ * The last BO the recording used is kept and comes first, as it always did:
+ * it is the largest while the stream is still growing. The others are kept
+ * too if tu_cs_add_bo() can hand them out again, that is if they are as large
+ * as the next BO the stream would ask for. A recording that needs more than
+ * one BO of the largest size then takes the rest back instead of allocating
+ * them, and taking the kernel's page faults on them, every time.
+ *
+ * Kept BOs that TU_CS_KEPT_BO_RECORDINGS recordings in a row did not reach
+ * are freed. A reset with nothing recorded is not counted.
+ */
+static void
+tu_cs_reset_bos(struct tu_cs *cs, struct tu_bo_array *bos, uint32_t *cur)
+{
+   if (!bos->bo_count)
+      return;
+
+   const bool recorded =
+      bos->bo_count > 1 || cur != static_cast<uint32_t *>(bos->bos[0]->map);
+   bool free_unused = false;
+
+   if (bos->bo_count == bos->kept_count) {
+      if (recorded)
+         bos->unused_recordings = 0;
+   } else if (recorded &&
+              ++bos->unused_recordings >= TU_CS_KEPT_BO_RECORDINGS) {
+      free_unused = true;
+      bos->unused_recordings = 0;
+   }
+
+   struct tu_bo *last = bos->bos[bos->bo_count - 1];
+   bos->bos[bos->bo_count - 1] = bos->bos[0];
+   bos->bos[0] = last;
+
+   const uint64_t next_size = (uint64_t) cs->next_bo_size * sizeof(uint32_t);
+   uint32_t kept_count = 1;
+   for (uint32_t i = 1; i < bos->kept_count; ++i) {
+      struct tu_bo *bo = bos->bos[i];
+      const bool unused = i >= bos->bo_count;
+
+      if (bo->size < next_size || (unused && free_unused)) {
+         TU_RMV(resource_destroy, cs->device, bo);
+         tu_bo_finish(cs->device, bo);
+      } else {
+         bos->bos[kept_count++] = bo;
+      }
+   }
+
+   bos->kept_count = kept_count;
+   bos->bo_count = 1;
+}
+
 /**
  * Reset a command stream to its initial state.  This discards all comand
  * packets in \a cs, but does not necessarily release all resources.
@@ -557,33 +637,20 @@ tu_cs_reset(struct tu_cs *cs)
       return;
    }
 
-   for (uint32_t i = 0; i + 1 < cs->read_only.bo_count; ++i) {
-      TU_RMV(resource_destroy, cs->device, cs->read_only.bos[i]);
-      tu_bo_finish(cs->device, cs->read_only.bos[i]);
-   }
-
-   for (uint32_t i = 0; i + 1 < cs->read_write.bo_count; ++i) {
-      TU_RMV(resource_destroy, cs->device, cs->read_write.bos[i]);
-      tu_bo_finish(cs->device, cs->read_write.bos[i]);
-   }
-
    assert(!cs->writeable);
 
-   if (cs->read_only.bo_count) {
-      cs->read_only.bos[0] = cs->read_only.bos[cs->read_only.bo_count - 1];
-      cs->read_only.bo_count = 1;
+   /* cs->cur is the read-only array's while the stream is not writeable. */
+   tu_cs_reset_bos(cs, &cs->read_only, cs->cur);
+   tu_cs_reset_bos(cs, &cs->read_write, cs->read_write.start);
 
+   if (cs->read_only.bo_count) {
       cs->start = cs->cur = cs->reserved_end = static_cast<uint32_t *>(cs->read_only.bos[0]->map);
       cs->end = cs->start + tu_sanitize_ib_size(cs->read_only.bos[0]->size /
                                                 sizeof(uint32_t));
    }
 
-   if (cs->read_write.bo_count) {
-      cs->read_write.bos[0] = cs->read_write.bos[cs->read_write.bo_count - 1];
-      cs->read_write.bo_count = 1;
-
+   if (cs->read_write.bo_count)
       cs->read_write.start = static_cast<uint32_t *>(cs->read_write.bos[0]->map);
-   }
 
    cs->entry_count = 0;
 }
diff --git a/src/freedreno/vulkan/tu_cs.h b/src/freedreno/vulkan/tu_cs.h
index 4c1bef2f863..b58a3750e1e 100644
--- a/src/freedreno/vulkan/tu_cs.h
+++ b/src/freedreno/vulkan/tu_cs.h
@@ -71,10 +71,22 @@ struct tu_draw_state {
    bool writeable;
 };
 
+/* A stream that keeps BOs it is not using frees them after this many
+ * recordings in a row that did not need them.
+ */
+#define TU_CS_KEPT_BO_RECORDINGS 128
+
 struct tu_bo_array {
    struct tu_bo **bos;
+   /* BOs holding the current recording. */
    uint32_t bo_count;
+   /* BOs owned: the first bo_count in use, the rest kept from earlier
+    * recordings for tu_cs_add_bo() to hand out again.
+    */
+   uint32_t kept_count;
    uint32_t bo_capacity;
+   /* Recordings in a row that left kept BOs unused. */
+   uint32_t unused_recordings;
    uint32_t *start;
 };
 
ARMSX2_CS_BO_PATCH

# 3g. ARMSX2 bc093ad + 548e08f: skip unchanged dynamic-state groups in vk_dynamic_graphics_state_copy()
#     (bit-for-bit identical destination + dirty bits; cuts CPU overhead on frequent vkCmdBindPipeline)
echo "Applying ARMSX2 bc093ad+548e08f (skip unchanged groups in vk_dynamic_graphics_state_copy)..."
git apply <<'ARMSX2_DYN_COPY_PATCH'
diff --git a/src/vulkan/runtime/vk_graphics_state.c b/src/vulkan/runtime/vk_graphics_state.c
index f772d43..5bf6727 100644
--- a/src/vulkan/runtime/vk_graphics_state.c
+++ b/src/vulkan/runtime/vk_graphics_state.c
@@ -1,5 +1,7 @@
 #include "vk_graphics_state.h"
 
+#include <math.h>
+
 #include "vk_alloc.h"
 #include "vk_android.h"
 #include "vk_command_buffer.h"
@@ -2203,6 +2205,26 @@ vk_dynamic_graphics_state_fill(struct vk_dynamic_graphics_state *dyn,
    }                                                              \
 } while(0)
 
+/* Byte equality for the small fixed-size substructures below, in 8-byte words so
+ * the compiler unrolls it inline instead of calling memcmp.
+ */
+static inline bool
+dyn_bytes_equal(const void *a, const void *b, size_t size)
+{
+   const uint8_t *pa = a, *pb = b;
+   uint64_t diff = 0;
+   size_t i = 0;
+   for (; i + 8 <= size; i += 8) {
+      uint64_t wa, wb;
+      memcpy(&wa, pa + i, 8);
+      memcpy(&wb, pb + i, 8);
+      diff |= wa ^ wb;
+   }
+   for (; i < size; i++)
+      diff |= pa[i] ^ pb[i];
+   return diff == 0;
+}
+
 void
 vk_dynamic_graphics_state_copy(struct vk_dynamic_graphics_state *dst,
                                const struct vk_dynamic_graphics_state *src)
@@ -2219,6 +2241,16 @@ vk_dynamic_graphics_state_copy(struct vk_dynamic_graphics_state *dst,
 #define COPY_IF_SET(STATE, state) \
    if (IS_SET_IN_SRC(STATE)) SET_DYN_VALUE(dst, STATE, state, src->state)
 
+   /* Pipelines bound back to back usually carry the same values for most of
+    * the states below, so most of this function's compares find nothing to
+    * do.  Where a group's bytes are identical in src and dst, the group is
+    * skipped: every per-member copy in it would write the value dst already
+    * holds, and the set and dirty bits it would have set for a state dst did
+    * not have yet are set by the loop at the end of this function anyway.
+    * Bytes that differ, padding included, only send a group down the normal
+    * path.  NaN floats are excluded, because NaN != NaN makes the normal path
+    * mark dirty even when the bits match.
+    */
    if (IS_SET_IN_SRC(VI)) {
       assert(dst->vi != NULL);
       COPY_MEMBER(VI, vi->bindings_valid);
@@ -2250,34 +2282,63 @@ vk_dynamic_graphics_state_copy(struct vk_dynamic_graphics_state *dst,
    COPY_IF_SET(TS_PATCH_CONTROL_POINTS, ts.patch_control_points);
    COPY_IF_SET(TS_DOMAIN_ORIGIN, ts.domain_origin);
 
-   COPY_IF_SET(VP_VIEWPORT_COUNT, vp.viewport_count);
+   /* The viewport and scissor arrays keep their own path: they are usually
+    * dynamic, so their contents differ between src and dst.
+    */
+   const bool vp_scalars_unchanged =
+      dst->vp.viewport_count == src->vp.viewport_count &&
+      dst->vp.scissor_count == src->vp.scissor_count &&
+      dst->vp.depth_clip_negative_one_to_one ==
+         src->vp.depth_clip_negative_one_to_one &&
+      dst->vp.depth_clamp_mode == src->vp.depth_clamp_mode &&
+      dyn_bytes_equal(&dst->vp.depth_clamp_range, &src->vp.depth_clamp_range,
+                      sizeof(src->vp.depth_clamp_range)) &&
+      !isnan(src->vp.depth_clamp_range.minDepthClamp) &&
+      !isnan(src->vp.depth_clamp_range.maxDepthClamp);
+
+   if (!vp_scalars_unchanged)
+      COPY_IF_SET(VP_VIEWPORT_COUNT, vp.viewport_count);
    if (IS_SET_IN_SRC(VP_VIEWPORTS)) {
       assert(IS_SET_IN_SRC(VP_VIEWPORT_COUNT));
       COPY_ARRAY(VP_VIEWPORTS, vp.viewports, src->vp.viewport_count);
    }
 
-   COPY_IF_SET(VP_SCISSOR_COUNT, vp.scissor_count);
+   if (!vp_scalars_unchanged)
+      COPY_IF_SET(VP_SCISSOR_COUNT, vp.scissor_count);
    if (IS_SET_IN_SRC(VP_SCISSORS)) {
       assert(IS_SET_IN_SRC(VP_SCISSOR_COUNT));
       COPY_ARRAY(VP_SCISSORS, vp.scissors, src->vp.scissor_count);
    }
 
-   COPY_IF_SET(VP_DEPTH_CLIP_NEGATIVE_ONE_TO_ONE,
-               vp.depth_clip_negative_one_to_one);
+   if (!vp_scalars_unchanged)
+      COPY_IF_SET(VP_DEPTH_CLIP_NEGATIVE_ONE_TO_ONE,
+                  vp.depth_clip_negative_one_to_one);
 
-   if (IS_SET_IN_SRC(VP_DEPTH_CLAMP_RANGE)) {
+   if (!vp_scalars_unchanged && IS_SET_IN_SRC(VP_DEPTH_CLAMP_RANGE)) {
       COPY_MEMBER(VP_DEPTH_CLAMP_RANGE, vp.depth_clamp_mode);
       COPY_MEMBER(VP_DEPTH_CLAMP_RANGE, vp.depth_clamp_range.minDepthClamp);
       COPY_MEMBER(VP_DEPTH_CLAMP_RANGE, vp.depth_clamp_range.maxDepthClamp);
    }
 
+   const bool dr_unchanged =
+      dyn_bytes_equal(&dst->dr, &src->dr, sizeof(src->dr));
+   if (!dr_unchanged) {
    COPY_IF_SET(DR_ENABLE, dr.enable);
    COPY_IF_SET(DR_MODE, dr.mode);
    if (IS_SET_IN_SRC(DR_RECTANGLES)) {
       COPY_MEMBER(DR_RECTANGLES, dr.rectangle_count);
       COPY_ARRAY(DR_RECTANGLES, dr.rectangles, src->dr.rectangle_count);
    }
+   }
 
+   const bool rs_unchanged =
+      dyn_bytes_equal(&dst->rs, &src->rs, sizeof(src->rs)) &&
+      !isnan(src->rs.extra_primitive_overestimation_size) &&
+      !isnan(src->rs.depth_bias.constant_factor) &&
+      !isnan(src->rs.depth_bias.clamp) &&
+      !isnan(src->rs.depth_bias.slope_factor) &&
+      !isnan(src->rs.line.width);
+   if (!rs_unchanged) {
    COPY_IF_SET(RS_RASTERIZER_DISCARD_ENABLE, rs.rasterizer_discard_enable);
    COPY_IF_SET(RS_DEPTH_CLAMP_ENABLE, rs.depth_clamp_enable);
    COPY_IF_SET(RS_DEPTH_CLIP_ENABLE, rs.depth_clip_enable);
@@ -2301,17 +2362,27 @@ vk_dynamic_graphics_state_copy(struct vk_dynamic_graphics_state *dst,
    COPY_IF_SET(RS_LINE_STIPPLE_ENABLE, rs.line.stipple.enable);
    COPY_IF_SET(RS_LINE_STIPPLE, rs.line.stipple.factor);
    COPY_IF_SET(RS_LINE_STIPPLE, rs.line.stipple.pattern);
+   }
 
+   if (!dyn_bytes_equal(&dst->fsr, &src->fsr, sizeof(src->fsr))) {
    COPY_IF_SET(FSR, fsr.fragment_size.width);
    COPY_IF_SET(FSR, fsr.fragment_size.height);
    COPY_IF_SET(FSR, fsr.combiner_ops[0]);
    COPY_IF_SET(FSR, fsr.combiner_ops[1]);
+   }
 
+   /* Everything in ms before the sample locations pointer, which differs
+    * between src and dst by construction and keeps its own path.
+    */
+   if (!dyn_bytes_equal(&dst->ms, &src->ms,
+                        offsetof(struct vk_dynamic_graphics_state, ms.sample_locations) -
+                        offsetof(struct vk_dynamic_graphics_state, ms))) {
    COPY_IF_SET(MS_RASTERIZATION_SAMPLES, ms.rasterization_samples);
    COPY_IF_SET(MS_SAMPLE_MASK, ms.sample_mask);
    COPY_IF_SET(MS_ALPHA_TO_COVERAGE_ENABLE, ms.alpha_to_coverage_enable);
    COPY_IF_SET(MS_ALPHA_TO_ONE_ENABLE, ms.alpha_to_one_enable);
    COPY_IF_SET(MS_SAMPLE_LOCATIONS_ENABLE, ms.sample_locations_enable);
+   }
 
    if (IS_SET_IN_SRC(MS_SAMPLE_LOCATIONS)) {
       assert(dst->ms.sample_locations != NULL);
@@ -2333,6 +2404,10 @@ vk_dynamic_graphics_state_copy(struct vk_dynamic_graphics_state *dst,
       COPY_MEMBER(DS_DEPTH_BOUNDS_TEST_BOUNDS, ds.depth.bounds_test.max);
    }
 
+   const bool stencil_unchanged =
+      dyn_bytes_equal(&dst->ds.stencil, &src->ds.stencil,
+                      sizeof(src->ds.stencil));
+   if (!stencil_unchanged) {
    COPY_IF_SET(DS_STENCIL_TEST_ENABLE, ds.stencil.test_enable);
    if (IS_SET_IN_SRC(DS_STENCIL_OP)) {
       COPY_MEMBER(DS_STENCIL_OP, ds.stencil.front.op.fail);
@@ -2356,6 +2431,7 @@ vk_dynamic_graphics_state_copy(struct vk_dynamic_graphics_state *dst,
       COPY_MEMBER(DS_STENCIL_REFERENCE, ds.stencil.front.reference);
       COPY_MEMBER(DS_STENCIL_REFERENCE, ds.stencil.back.reference);
    }
+   }
 
    COPY_IF_SET(CB_LOGIC_OP_ENABLE, cb.logic_op_enable);
    COPY_IF_SET(CB_LOGIC_OP, cb.logic_op);
@@ -2399,7 +2475,8 @@ vk_dynamic_graphics_state_copy(struct vk_dynamic_graphics_state *dst,
 
    COPY_IF_SET(RP_ATTACHMENTS, rp.attachments);
 
-   if (IS_SET_IN_SRC(INPUT_ATTACHMENT_MAP)) {
+   if (IS_SET_IN_SRC(INPUT_ATTACHMENT_MAP) &&
+       !dyn_bytes_equal(&dst->ial, &src->ial, sizeof(src->ial))) {
       COPY_MEMBER(INPUT_ATTACHMENT_MAP, ial.color_attachment_count);
       COPY_ARRAY(INPUT_ATTACHMENT_MAP, ial.color_map,
                  MESA_VK_MAX_COLOR_ATTACHMENTS);
ARMSX2_DYN_COPY_PATCH

# 4. NDK r29 compatibility fixes
sed -i 's/typedef const native_handle_t\* buffer_handle_t;/typedef void\* buffer_handle_t;/g' include/android_stub/cutils/native_handle.h || true
sed -i 's/, hnd->handle/, (void \*)hnd->handle/g' src/util/u_gralloc/u_gralloc_fallback.c || true
sed -i -E 's/([a-z_]+)->handle->/((const native_handle_t *)\1->handle)->/g' src/vulkan/runtime/vk_android.c || true

# 5. Toolchain & Peanuts Native tuned flags
#    Strict IEEE FP preserved (no -ffast-math) for Peanuts Native shader/depth accuracy.
PGO_C_FLAGS=""
PGO_L_FLAGS=""
LTO_C_FLAG="'-flto=full', "
LTO_L_ARGS="'-flto=full', '-Wl,-O3,--lto-O3,-Bsymbolic-functions,--icf=safe,--gc-sections,--as-needed'"
PGO_DESC=""
if [ "${PGO_MODE}" = "generate" ]; then
  PGO_C_FLAGS="'-fprofile-generate', '-mllvm', '-vp-counters-per-site=8', "
  PGO_L_FLAGS="'-fprofile-generate', "
  LTO_C_FLAG=""
  LTO_L_ARGS="'-Wl,-O3,-Bsymbolic-functions,--icf=safe,--gc-sections,--as-needed'"
  PGO_DESC=", PGO-Generate"
  # Peanuts Native terminates its :game process via Process.killProcess() (SIGKILL) / _exit(),
  # bypassing atexit(). Inject a lightweight 15s periodic __llvm_profile_write_file() flusher
  # so .profraw is written reliably to LLVM_PROFILE_FILE during gameplay.
  cat <<'PGO_FLUSH' >> src/freedreno/vulkan/tu_knl_kgsl.cc

#include <pthread.h>
#include <stdlib.h>
#include <unistd.h>
extern "C" int __llvm_profile_write_file(void);
static void *tu_pgo_flush_thread(void *arg) {
   (void)arg;
   for (;;) {
      sleep(15);
      if (getenv("LLVM_PROFILE_FILE"))
         __llvm_profile_write_file();
   }
   return NULL;
}
__attribute__((constructor)) static void tu_pgo_flush_init(void) {
   pthread_t tid;
   if (pthread_create(&tid, NULL, tu_pgo_flush_thread, NULL) == 0)
      pthread_detach(tid);
}
PGO_FLUSH
  echo "Injected 15s periodic PGO flusher into tu_knl_kgsl.cc (SIGKILL-safe)"
elif [ "${PGO_MODE}" = "use" ]; then
  if [ -z "${PGO_PROFILE}" ] || [ ! -f "${PGO_PROFILE}" ]; then
    echo "ERROR: PGO_MODE=use requires an existing PGO_PROFILE (.profdata or .profdata.zst)"
    exit 1
  fi
  PROF_PATH="${PGO_PROFILE}"
  if [[ "${PROF_PATH}" == *.zst ]]; then
    PROF_PATH="${WORKDIR}/pgo-${VARIANT}.profdata"
    zstd -d -f -q "${PGO_PROFILE}" -o "${PROF_PATH}"
  else
    PROF_PATH="$(realpath "${PROF_PATH}")"
  fi
  PGO_C_FLAGS="'-fprofile-use=${PROF_PATH}', '-Wno-profile-instr-unprofiled', '-Wno-profile-instr-out-of-date', "
  PGO_DESC=", PGO"
elif [ "${PGO_MODE}" != "none" ]; then
  echo "ERROR: Unknown PGO_MODE=${PGO_MODE} (expected: none | generate | use)"
  exit 1
fi

cat <<CROSS > android-aarch64.txt
[binaries]
ar = '${NDK_BIN}/llvm-ar'
c = ['ccache', '${NDK_BIN}/aarch64-linux-android${SDK_VER}-clang']
cpp = ['ccache', '${NDK_BIN}/aarch64-linux-android${SDK_VER}-clang++', '-fno-exceptions', '-fno-unwind-tables', '-fno-asynchronous-unwind-tables', '--start-no-unused-arguments', '-static-libstdc++', '--end-no-unused-arguments']
c_ld = '${NDK_BIN}/ld.lld'
cpp_ld = '${NDK_BIN}/ld.lld'
strip = '${NDK_BIN}/llvm-strip'
pkg-config = ['env', 'PKG_CONFIG_LIBDIR=${NDK_BIN}/pkg-config', '/usr/bin/pkg-config']

[built-in options]
c_args = ['-D__ANDROID__', '-O3', '-march=${TARGET_MARCH}', '-mtune=${TARGET_MTUNE}', '-fno-plt', '-fno-semantic-interposition', '-fomit-frame-pointer', '-fno-math-errno', '-fno-trapping-math', '-ffunction-sections', '-fdata-sections', ${LTO_C_FLAG}${PGO_C_FLAGS}'-Wno-error', '-Wno-deprecated-declarations', '-Wno-incompatible-pointer-types-discards-qualifiers', '-Wno-incompatible-pointer-types']
cpp_args = ['-D__ANDROID__', '-O3', '-march=${TARGET_MARCH}', '-mtune=${TARGET_MTUNE}', '-fno-plt', '-fno-semantic-interposition', '-fomit-frame-pointer', '-fno-math-errno', '-fno-trapping-math', '-fno-rtti', '-fvisibility-inlines-hidden', '-ffunction-sections', '-fdata-sections', ${LTO_C_FLAG}${PGO_C_FLAGS}'-Wno-error', '-Wno-deprecated-declarations', '-Wno-incompatible-pointer-types-discards-qualifiers', '-Wno-incompatible-pointer-types']
c_link_args = [${PGO_L_FLAGS}${LTO_L_ARGS}]
cpp_link_args = [${PGO_L_FLAGS}${LTO_L_ARGS}]

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8'
endian = 'little'
CROSS

cat <<NATIVE > native.txt
[binaries]
c = ['ccache', '/usr/bin/clang']
cpp = ['ccache', '/usr/bin/clang++']
ar = '/usr/bin/llvm-ar'
strip = '/usr/bin/llvm-strip'
c_ld = '/usr/bin/ld.lld'
cpp_ld = '/usr/bin/ld.lld'

[build_machine]
system = 'linux'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'
NATIVE

STAGE_DIR="/tmp/turnip-${VARIANT}"
rm -rf "${STAGE_DIR}"

meson setup build-android-aarch64 \
  --cross-file android-aarch64.txt \
  --native-file native.txt \
  --prefix "${STAGE_DIR}" \
  -Dbuildtype=release \
  -Db_ndebug=true \
  -Dstrip=true \
  -Dplatforms=android \
  -Dplatform-sdk-version="${SDK_VER}" \
  -Dandroid-stub=true \
  -Dandroid-strict=false \
  -Dandroid-libbacktrace=disabled \
  -Dgallium-drivers= \
  -Dvulkan-drivers=freedreno \
  -Dvulkan-beta=true \
  -Dfreedreno-kmds=kgsl \
  -Dvideo-codecs= \
  -Dopengl=false \
  -Dgles1=disabled \
  -Dgles2=disabled \
  -Degl=disabled \
  -Dglx=disabled \
  -Dgbm=disabled \
  -Dllvm=disabled \
  -Dperfetto=false \
  -Dgpuvis=false \
  -Dxmlconfig=disabled \
  -Dvalgrind=disabled \
  -Dlibunwind=disabled \
  -Dbuild-tests=false

ninja -C build-android-aarch64 install

SO_PATH="${STAGE_DIR}/lib/libvulkan_freedreno.so"
[ -f "${SO_PATH}" ] || { echo "ERROR: libvulkan_freedreno.so not built"; exit 1; }

# 5b. Verify Android Vulkan HAL export (HMI) and clean NDK-only dynamic dependencies for libadrenotools
"${NDK_BIN}/llvm-readelf" --dyn-syms "${SO_PATH}" | grep -Eq "\b(HMI|vk_icdGetInstanceProcAddr)\b" \
  || { echo "ERROR: Android Vulkan HAL symbol (HMI) missing from ${SO_PATH}"; exit 1; }
echo "Dynamic dependencies (DT_NEEDED):"
"${NDK_BIN}/llvm-readelf" -d "${SO_PATH}" | grep NEEDED || true

# 6. Package flat Adrenotools ZIP verified against Peanuts DriverZip.java + GpuDriver.java
MESA_VER="$(tr -d '[:space:]' < VERSION)"
GITHASH="$(git rev-parse --short=10 HEAD)"
GITHASH_FULL="$(git rev-parse HEAD)"
VK_PATCH="$(grep -E '^#define VK_HEADER_VERSION ' include/vulkan/vulkan_core.h | awk '{print $3}' || true)"
DRIVER_VER="Vulkan 1.4.${VK_PATCH:-367}"
ZIP_NAME="${PKG_PREFIX}-${MESA_VER}-${GITHASH}.zip"

LIB_NAME="vulkan.ad0xxx.so"
OUT_STAGE="${WORKDIR}/pkg-${VARIANT}"
rm -rf "${OUT_STAGE}"
mkdir -p "${OUT_STAGE}"
cp "${SO_PATH}" "${OUT_STAGE}/${LIB_NAME}"
if command -v patchelf >/dev/null 2>&1; then
  patchelf --set-soname "${LIB_NAME}" "${OUT_STAGE}/${LIB_NAME}"
fi

cat <<META > "${OUT_STAGE}/meta.json"
{
  "schemaVersion": 1,
  "name": "${PKG_PREFIX}-${GITHASH}",
  "description": "Mesa ${MESA_VER} (${GITHASH_FULL}). Peanuts Native tuned (${ARCH_DESC}, O3, FullLTO${PGO_DESC}, KGSL-only, ndebug).${CHERRY_NOTE}",
  "author": "Alliance-Sky",
  "packageVersion": "1",
  "vendor": "Mesa",
  "driverVersion": "${DRIVER_VER}",
  "minApi": ${SDK_VER},
  "libraryName": "${LIB_NAME}"
}
META

# Validate meta.json is well-formed UTF-8 JSON and matches Peanuts DriverZip checks
python3 - <<PY
import json, os
p = "${OUT_STAGE}/meta.json"
m = json.load(open(p, encoding="utf-8"))
assert isinstance(m, dict)
name = m.get("name", "")
lib = m.get("libraryName", "")
assert name and len(name) <= 64 and not name.startswith((".", "_"))
assert lib and "/" not in lib and "\\\\" not in lib
assert os.path.isfile(os.path.join("${OUT_STAGE}", lib))
print("Verified meta.json for Peanuts Native:", name, "->", lib)
PY

rm -f "${WORKDIR}/${ZIP_NAME}"
(cd "${OUT_STAGE}" && zip -q -j "${WORKDIR}/${ZIP_NAME}" "${LIB_NAME}" meta.json)
echo "Built: ${WORKDIR}/${ZIP_NAME}"