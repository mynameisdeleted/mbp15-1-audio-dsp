# Plan: graph-driven spillover (tap the real compressor, bake delays, keep measured sync)

## 1. Problem

Today's spillover is a *parallel re-implementation* of the compressor:

- `echo-show-bass.sh` taps the **raw app audio** (before the main graph) and runs its own `rms_lim` + `spill_comp` (a second `mb_compressor_stereo` with different thresholds/knee).
- The sub gets `spill_ref − spill_comp` — i.e. what *that* compressor removed, **not** what `graph.json`'s `multiband_compressor` actually removed.

Because the main graph's compressor sits **after** the EQ boost, `virtualbass`, loudness comp, and woofer FIR, and uses much lower thresholds + wide knees, the two never agree (40/80 Hz are hammered in `graph.json` but silent in spillover until volume rises).

**Goal:** make the spillover output equal to the *actual* gain reduction of `graph.json`'s `multiband_compressor`, time-aligned, while keeping the mic-based Bluetooth↔laptop latency measurement.

## 2. Core algorithm

Spillover = the signal the compressor removes:

```
spill(t) = pre(t) − post(t)
```

where

- `pre`  = woofer signal **before** `multiband_compressor` (i.e. `convLW/RW` output),
- `post` = woofer signal **after** `multiband_compressor` (i.e. its output, before `wlim`).

**`L_comp = 0`** (see Phase 1 findings below), so no delay-compensation node is needed — `pre` and `post` are already sample-aligned.

This is exactly `dry − wet` of the compressor (the graph already runs `g_dry≈0, g_wet=1`), and it reproduces the removed bass **band-for-band**, because the tap is *after* the woofer FIR (already low-passed) and *after* the EQ/loudness/virtualbass (already boosted).

> **Makeup-gain requirement.** `pre − post` equals the removed bass **only if the compressor's per-band makeup gain `mk_N = 1.0`**. The current graph sets `mk_2…mk_7 = 1.1…1.5`, which is a constant post-compression gain; with it, `pre − post` goes *negative* (inverted) whenever the band is below threshold. Phase 2 must set `mk_N = 1.0` (and fold that gain into `g_out` / the EQ bells if the voicing needs preserving).

```mermaid
graph LR
    A[app audio] --> B[user_eq → equalizer → virtualbass → thermal_guard → ell/elr]
    B --> C[copy L/R]
    C --> D[woofer FIR convLW/RW]
    C --> E[tweeter FIR convLT/RT]
    D --> F["multiband_compressor"]
    F --> G[wlim → woofers]
    E --> H[tlim → tweeters]
    D -. pre tap .-> I[copy]
    F -. post tap .-> J[invert]
    I --> K[mixer: pre − post]
    J --> K
    K --> L[spillover out → sub HP/LP → Echo Show]
    F --> M["top_delayW (sync, laptop only)"]
    M --> G
    E --> N["top_delayT (sync, laptop only)"]
    N --> H
```

## 3. `graph.json` changes (add taps + outputs)

Add six builtin nodes and expose two new outputs. No new LV2 plugins needed.

**New nodes** (all `builtin`):

| node | label | purpose |
|---|---|---|
| `spill_invL/R` | `invert` | negate post |
| `spill_mixL/R` | `mixer` | `Gain 1 = 1.0` (pre), `Gain 2 = 1.0` (inverted post) → `pre − post` |

**New links** (wire the taps directly — do **not** use `copy` nodes; the filter-chain optimizer drops them and the tap goes silent):

```
convLW:Out → spill_mixL:In 1          convRW:Out → spill_mixR:In 1
multiband_compressor:out_l → spill_invL:In
multiband_compressor:out_r → spill_invR:In
spill_invL:Out → spill_mixL:In 2      spill_invR:Out → spill_mixR:In 2
```

**New outputs:** `spill_mixL:Out`, `spill_mixR:Out` (appended to the existing 4 → 6 total).

**Also required:** set `mk_0…mk_7 = 1.0` in the `multiband_compressor` control block (see Phase 1 findings).

### Move the sync delay into the main graph (laptop outputs only)

The measured sync delay must apply to the **woofer and tweeter outputs but NOT the spillover output**. Since the spillover tap lives inside the main graph, the sync delay must move from the standalone instance's top branch into the main graph, **after the spillover tap**, on the laptop output paths:

| node | label | purpose |
|---|---|---|
| `top_delayW_L/R` | `delay` | sync delay on woofer path (after spillover tap, before `wlim`) |
| `top_delayT_L/R` | `delay` | sync delay on tweeter path (before `tlim`) |

Replace these existing links:

```
multiband_compressor:out_l → wlim:in_1
multiband_compressor:out_r → wlim:in_2
convLT:Out → tlim:in_1
convRT:Out → tlim:in_2
```

with:

```
multiband_compressor:out_l → top_delayW_L:In
multiband_compressor:out_r → top_delayW_R:In
top_delayW_L:Out → wlim:in_1
top_delayW_R:Out → wlim:in_2
convLT:Out → top_delayT_L:In
convRT:Out → top_delayT_R:In
top_delayT_L:Out → tlim:in_1
top_delayT_R:Out → tlim:in_2
```

The spillover tap (`spill_pre*`/`spill_post*`) is taken **before** `top_delayW_*`, so the spillover output is never delayed by the sync loop. The standalone instance's top branch becomes a plain pass-through (its `top_delayL/R` nodes are removed / left at 0).

## 4. Delay model — what's baked vs. measured

| Latency | Value | Where it lives | Baked or measured |
|---|---|---|---|
| `multiband_compressor` (Modern) | **0 ms** (no lookahead, no xover latency) | n/a | none needed |
| `wlim`/`tlim` lookahead | 5 ms | laptop path | baked constant (already known) |
| woofer FIR lead | ~5 ms | common to pre & post | cancels in the difference |
| sub `sub_lim` lookahead | 5 ms | sub path | baked constant (already known) |
| spillover tap latency `L_mg_tap` | main-graph latency up to the tap (EQ + virtualbass + loudness + woofer FIR + compressor) | sub path (tap is inside the main graph) | **baked** — add to the sync loop's `sub_lv2_ms` |
| Bluetooth A2DP vs laptop | varies per connection | `top_delayW_L/R` + `top_delayT_L/R` (main graph, laptop outputs only) | **measured** (calibrate/auto-sync) |

So the **new graph** bakes all deterministic DSP latencies, and the init script's measurement loop only corrects the non-deterministic Bluetooth delta — which is exactly the split you asked for.

**Which outputs get the measured delay?** The **woofer and tweeter outputs** (the laptop path), via `top_delayW_L/R` + `top_delayT_L/R` in the main graph — **not** the spillover output, which is tapped before those delay nodes. Bluetooth A2DP is naturally much slower than the laptop path, so the sync loop computes `diff = sub_total − lap_total > 0` and sets `target_top = diff` — the laptop speakers are delayed to wait for the Bluetooth sub. The sub-branch delay (`sub_delayL/R`) is only used when the laptop path is the slower one (e.g. `--jack` mode). This is the existing behavior of `start_sync_loop` / `cmd_calibrate`; only the *location* of the delay nodes changes (standalone top branch → main graph, after the spillover tap).

## 5. Routing decision (the one real design fork)

The blocker: a PipeWire `filter-chain` has **one playback target**, and the main graph currently targets 4-ch `RawSpeakers`. The spillover must reach a *different* sink (Echo Show / jack).

**Empirical finding (Phase 2 smoke test):** the filter-chain's playback stream only carries `audio.channels` from `playback.props`. With the graph at 6 outputs and `playback.props` at 4 channels, the node loads fine and the 4 speaker outputs work, but the 2 spillover outputs are **dropped** — they are not exposed as a source. So a second filter-chain cannot simply "consume the main graph's spillover outputs"; the spillover must be part of a playback stream to be routable.

Two viable options:

**Option B — 6-channel main graph + channel split.**
Set `playback.props` to 6 channels (`audio.channels = 6`, positions `[FL FR RL RR SL SR]`) targeting a 6-ch virtual sink, then split channels 1–4 → RawSpeakers and 5–6 → Echo Show (loopback / channelmap / a second filter-chain with channel mapping). Keeps one compressor and uses the real tap. The fiddly part is the channel split.

**Option C — duplicate the chain in the standalone instance.**
Replicate `user_eq → … → woofer FIR → multiband_compressor` in the sub branch with the *same* `graph.json` parameters, tap pre/post there. No system-config change and no channel split, but duplicates the FIR + compressor (CPU) and risks parameter drift.

**Recommendation:** spike **Option B** first (it keeps one compressor and uses the real tap). Fall back to **Option C** if the 6-channel split proves unreliable. The Phase 2 graph already has the 6 outputs; Phase 3 decides how to route them.

**Phase 3 spike results (verified in a standalone `pipewire -c` instance):**

- A 6-channel playback stream only negotiates 6 channels when it has a **6-channel target**. With no target it falls back to stereo (2 ports). So the main graph must target a 6-channel bus sink.
- A 6-channel filter-chain sink (`bus6`, pass-through graph) receives all 6 channels and exposes them on its monitor ports (`monitor_FL/FR/RL/RR/SL/SR`).
- `pw-link` cleanly splits the bus monitor into a 4-channel speaker sink (`FL/FR/RL/RR`) and a 2-channel sub sink (`SL/SR`). All links established with `rc=0`.
- `target.object` in a filter-chain's `capture.props` does **not** auto-link the split sinks to the bus monitor. Use explicit `pw-link` (from the init script) or `libpipewire-module-link-factory` / WirePlumber rules.

**Refined Option B architecture (simplified — no separate bus):**

The main graph's own 6-channel playback source (`effect_output.t2-151-speakers`) is the sub tap. Its `output_SL`/`output_SR` ports carry the spillover and are linked directly to the sub branch. The speaker split filter-chain (`spk_split`) is only the 6-ch → 4-ch speaker path.

- **System instance (always on):** main graph (6-ch playback, `target.object = "spk_split"`) → `spk_split` (6-ch sink; graph routes channels 0–3 to a 4-ch playback → `RawSpeakers`). The main graph's `output_SL`/`output_SR` ports are the spillover tap.
- **Standalone instance (`echo-show-bass.sh`):** sub split (2-ch filter-chain) captures `effect_output.t2-151-speakers:output_SL/SR` via `pw-link` → sub HP/LP → `sub_eq` → gain/polarity → `sub_delay` → `sub_lim` → Echo Show / jack.
- **Links:** the main graph → `spk_split` link is automatic (`target.object`). The sub split links (`effect_output.t2-151-speakers:output_SL/SR` → sub branch) are created by `echo-show-bass.sh` via `pw-link` after the pipeline starts.
- The main graph's `top_delayW/T` nodes sit after the spillover tap, so the sync delay still hits only the speaker outputs.

> **Why not the `spk_split` monitor?** The filter-chain monitor is post-graph (4-channel), so its SL/SR ports are silent. The spillover must be tapped from the main graph's own 6-channel playback source, not from `spk_split`'s monitor.
- The standalone top branch (`mbp_top_echo`) becomes a plain pass-through (its `rms_lim`/`spill_comp`/`top_delayL/R` are removed); the combine-stream only feeds the top branch. The sub branch is fed by the main graph's `output_SL`/`output_SR` ports, not the combine-stream.

## 6. Keeping the measurement sync

The existing `cmd_calibrate` / `start_sync_loop` machinery stays, with two changes:

1. **Calibration no longer needs to zero the spillover compressor** (`cal_spill_zero_params`). In the new design the spillover is a *tap*, not a thresholded compressor, so the cal chirps pass through unchanged — the laptop/sub chirps already exercise the real path. (Keep the mute-soloing and FFT matched-filter analysis as-is.)
2. **The sync loop's delay targets** now adjust only the *external* BT delta, and as before the correction is applied to the **laptop outputs** (woofer + tweeter) so the laptop speakers wait for the slower Bluetooth sub. Concretely:
   - `start_sync_loop` / `cmd_calibrate` set `top_delayW_L/R` and `top_delayT_L/R` on the **main graph node** (by name) instead of `top_delayL/R` on `mbp_top_echo`.
   - The delay nodes use `config = { "latency" = 0.0 }`, so they do **not** inflate the main graph's reported latency — `lap_raw` stays the pure DSP latency and there is no feedback loop.
   - `sub_lv2_ms` becomes `L_mg_tap + 5.0` (spillover tap latency + `sub_lim` lookahead), so the sub path's extra latency from tapping inside the main graph is accounted for.
   - The spillover output is tapped **before** the delay nodes, so it is never delayed by the sync loop.

`--threshold` becomes obsolete for spillover (there's no separate detector anymore); it can be repurposed as a spillover *level trim* (gain on the spillover output) or dropped.

## 7. Subwoofer EQ (sub output)

Some subs have very non-flat frequency responses, so the sub output gets a dedicated 7-band parametric EQ (LSP `para_equalizer_x16_stereo`, node `sub_eq`) with bands at **20 / 40 / 60 / 80 / 120 / 160 / 200 Hz**.

- **Placement:** in the shared sub tail, after `sub_gainL/R` (polarity/gain trim) and before `sub_delayL/R` → `sub_lim`. This is after the sub HP/LP, so the EQ only shapes the sub band, and before the limiter, so any boost is caught by `sub_lim`.
- **Bands:** `ft_i = 1` (Bell), `q_i = 1.0`, `g_i = 10^(dB/20)`. Bands 7–15 are off.
- **Controls:**
  - CLI: `--sub-eq <g20,g40,g60,g80,g120,g160,g200>` (dB, default `0,0,0,0,0,0,0`).
  - Runtime: `echo-show-bass.sh sub-eq <g20,g40,g60,g80,g120,g160,g200>` (live `pw-cli set-param`, persisted to state).
  - `status` shows the current values.
- **State:** `SUB_EQ_GAINS` in `state.env`.
- The EQ is present in both `crossover` and `spillover` modes and in mono/stereo/synth variants (it lives in the shared `sub_tail`).

## 8. Phased implementation

1. ~~**Measure `L_comp`**~~ **DONE** — source-verified `L_comp = 0 ms` (Modern mode, no lookahead). See Phase 1 findings.
2. **Add taps to `graph.json`** (nodes/links/outputs above), set `mk_N = 1.0`, and move the sync delay nodes (`top_delayW_L/R`, `top_delayT_L/R`) into the main graph after the spillover tap. Validate JSON + `spa-json-dump`.
3. ~~**Spike the routing (Option B)**~~ **DONE** — verified in a standalone `pipewire -c` instance:
   - 6-channel playback → `spk_split` (6-ch sink) links automatically via `target.object`.
   - The `spk_split` monitor is post-graph (4-ch), so its SL/SR ports are silent — it cannot be the sub tap.
   - The main graph's own `output_SL`/`output_SR` ports carry the spillover and link directly to the sub branch via `pw-link` (`rc=0`).
   - No separate `bus6` sink needed.
   **Next:** implement the always-on system side (`spk_split` filter-chain in a `pipewire.conf.d` drop-in + `graph.json` 6-ch playback targeting it) and the standalone sub split in `echo-show-bass.sh`.
4. **Generate the new spillover graph** in `echo-show-bass.sh` — replace `spillover_rms_node`/`spillover_mb_node`/`spill_ref`/`spill_comp`/`diff` with a consumer of the spillover source + sub HP/LP/gain/polarity/delay/`sub_lim`. Keep the `sub_eq` stage (20/40/60/80/120/160/200 Hz) in the shared sub tail (already implemented).
5. **Bake delays** — sub `sub_lim` 5 ms, the laptop `wlim`/`tlim` 5 ms, and the spillover tap latency `L_mg_tap` as constants; leave BT delta to the sync loop.
6. **Update `cmd_calibrate`/`start_sync_loop`** — drop the spillover-zeroing; target the main graph's `top_delayW_L/R` + `top_delayT_L/R` (by name) instead of `mbp_top_echo`'s `top_delayL/R`; set `sub_lv2_ms = L_mg_tap + 5.0`; fold baked constants into `compute_offsets()`.
7. **Validate** — `--dry-run`, `spa-json-dump`, then a real `--calibrate` run; confirm the sub now reproduces 40/80 Hz spillover at low volume and stays time-aligned.

## 9. Risks / open questions

- **`L_comp = 0`** is source-verified for Modern mode with default lookahead, but re-confirm at runtime by reading `out_latency` (the sync loop already reads the laptop sink's total reported latency, which includes it).
- **Makeup gain** — `mk_N` must be `1.0` for the tap to be correct; folding the removed makeup into the EQ is approximate (the EQ is pre-crossover, so it also hits the tweeter path).
- **Spillover tap latency `L_mg_tap`** — the sub path now includes the main graph's latency up to the tap (EQ + virtualbass + loudness + woofer FIR + compressor). It must be measured/baked into `sub_lv2_ms`, otherwise the sub will be late by that amount. Re-measure if the chain changes.
- **Sync delay location** — moving `top_delayW/T` into the main graph means the sync loop must target the main graph node by name. The delay nodes must keep `config = { "latency" = 0.0 }` so they don't inflate the reported latency and cause a feedback loop in `start_sync_loop`.
- **PipeWire channel-split** (Option B) — spike passed: main graph (6-ch) → `spk_split` (6-ch sink → 4-ch → `RawSpeakers`), with the sub split tapping the main graph's own `output_SL`/`output_SR` ports via `pw-link`. The `spk_split` monitor is post-graph (4-ch), so it cannot be used as the sub tap.
- **`thermal_guard`/`wlim`** are also "compression" but are slow thermal / broadband backstops; scope v1 to `multiband_compressor` only and add `wlim` later if you want its reduction spilled too.
- **`virtualbass`** synthesizes harmonics in the 60–150 Hz window; since the tap is after it, the spillover will include those harmonics — verify that's what you want (it should be, since they're part of the woofer signal the compressor sees).

## 10. Implementation status

### Done

- **Phase 1 — `L_comp = 0 ms`** (source-verified).
- **Phase 2 — `graph.json` patched:**
  - `mk_0…mk_7 = 1.0`.
  - Spillover tap nodes (`spill_inv*`, `spill_mix*`) + 2 outputs. The taps are wired **directly** (no `copy` nodes — the filter-chain optimizer drops them and the tap goes silent).
  - `top_delayW_L/R` + `top_delayT_L/R` after the tap, on the woofer/tweeter paths.
  - `playback.props` → 6 channels `[FL FR RL RR SL SR]`, `target.object = "spk_split"`.
- **Phase 3 — routing spike + simplified architecture:**
  - 6-channel playback needs a 6-channel target (otherwise it falls back to stereo).
  - The speaker split filter-chain (`spk_split`) is the 6-channel sink for the speaker path; the sub tap is the main graph's own `output_SL`/`output_SR` ports (the `spk_split` monitor is post-graph and cannot be used). No separate `bus6` needed.
  - `target.object` on the capture side does not auto-link; use `pw-link`.
- **System drop-in:** `pipewire.conf.d/50-t2-151-speaker-split.conf` creates `spk_split` (6-ch sink → 4-ch → ALSA). Installed to `~/.config/pipewire/pipewire.conf.d/` by `apply.sh`, which restarts PipeWire when the drop-in changes. The playback positions must be `AUX0-3` to match the ALSA sink; using `FL FR RL RR` makes the stream negotiate stereo and leaves the tweeters unconnected.
- **Phase 4/5/6 — `echo-show-bass.sh` refactor:**
  - Top branch: crossover = HP filters (no delay); spillover = pass-through.
  - Sub branch: unified HP/LP + mono/synth + `sub_eq` + gain/polarity + `sub_delay` + `sub_lim` for both modes.
  - Spillover mode: sub branch fed by the main graph's `output_SL`/`output_SR` via `pw-link` (not the combine-stream); combine-stream only feeds the top branch.
  - Crossover mode: combine-stream still feeds both branches.
  - Sync loop targets the main graph's `top_delayW_L/R` + `top_delayT_L/R` (by node name); `sub_lv2_ms = 5.0` in crossover, `lap_raw` in spillover.
  - `cmd_calibrate` targets the main graph delay nodes; `sub_lv2_ms` is mode-dependent.
  - Old spillover compressor (`rms_lim`/`spill_comp`/`spill_ref`/`diff`) and `--threshold` removed.
  - Sub EQ (`--sub-eq`, runtime `sub-eq`, `SUB_EQ_GAINS`) added.

### Validation so far

- `bash -n` passes; `spa-json-dump` passes for `graph.json` and the drop-in.
- Dry-run configs for both modes have the expected topology (top pass-through / HP, unified sub branch, mode-dependent combine-stream rules).
- System side: `effect_output.t2-151-speakers` (6-ch) → `spk_split` (6-ch) links automatically; `spk_split_out` (4-ch, `AUX0-3`) → `alsa_output.hw_Audio_0` (4-ch) links all four channels (tweeters + woofers).
- Standalone pipeline starts in spillover mode; `pw-link effect_output.t2-151-speakers:output_SL/SR → echo_show_sub` succeeds; sync loop is stable and applies `top_delayW/T` to the main graph node.
- End-to-end signal test: a 60 Hz tone through the main graph produces a clean 60 Hz spillover at the sub branch output (`echo_show_sub_out`, ~0.64 RMS), confirming `pre − post` is the removed bass.
- Echo Show feed with real music: strong bass (20–60 Hz ≈ 0.026, 60–120 Hz ≈ 0.046) with the sub low-pass holding above 250 Hz; top peaks at 52/69/77/108 Hz.

### Remaining / follow-ups

- **Machine-specific ALSA sink name.** The drop-in targets `alsa_output.hw_Audio_0`. On this machine the WirePlumber `RawSpeakers` rename rule does not match (card name is "Apple Audio Device"), so the `alsa_output.platform-sound.RawSpeakers` name does not exist. For portability, replace the hardcoded target with a WirePlumber rule or a runtime-discovered sink name.
- **`print_latency_once`** is a diagnostic and may still show approximations; the sync loop itself is stable.
- **Crossover mode** needs an end-to-end test (top HP + combine-stream-fed sub) now that the sub branch is unified.
- **Listening test** with real music and the Echo Show / jack sub.

## 11. Phase 1 findings (measured / source-verified)

### `L_comp = 0 ms`

Source: `lsp-plugins-mb-compressor` `src/main/plug/mb_compressor.cpp`.

```cpp
// Update latency
size_t xover_latency = (enXOver == XOVER_LINEAR_PHASE) ? vChannels[0].sLPXOver.latency() : 0;
set_latency(latency + xover_latency);
```

- `latency = max over bands of nLookahead`, where `nLookahead = millis_to_samples(fSampleRate, pScLook->value())`.
- `pScLook` is the **sidechain lookahead** (`sla_N`), default **0 ms** (TTL: `lv2:minimum 0`, `lv2:default 0`), and `graph.json` does not set it.
- `xover_latency = 0` for **Classic** and **Modern** modes; only **Linear Phase** (FIR) has crossover latency. `graph.json` uses `mode: 1` = Modern.

So the compressor reports **0 latency** in the current configuration. The `pre − post` tap needs **no delay-compensation node**.

### Makeup gain must be `1.0`

The compressor output is `post = g_out · Σ mk_i · compress_i(band_i)`. The removed bass is `Σ (band_i − compress_i(band_i))`. Therefore:

- `pre − post = Σ (band_i − mk_i · compress_i(band_i))` — only equals the removed bass when **`mk_i = 1.0`** (and `g_out = 1.0`, already true).
- With the current `mk_2…mk_7 = 1.1…1.5`, `pre − post` goes **negative** (inverted) whenever a band is below threshold, because the makeup gain makes `post > pre`. The sub would play an inverted signal.

**Action:** set `mk_0…mk_7 = 1.0` in `multiband_compressor`. If the lost per-band level needs restoring, fold it into the EQ bells / `g_out` (approximate, since the EQ is pre-crossover and also feeds the tweeter path).
