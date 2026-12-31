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
spill(t) = pre(t − L_comp) − post(t)
```

where

- `pre`  = woofer signal **before** `multiband_compressor` (i.e. `convLW/RW` output),
- `post` = woofer signal **after** `multiband_compressor` (i.e. its output, before `wlim`),
- `L_comp` = the compressor's own latency (Modern mode), so `pre` is aligned to `post` before subtracting.

This is exactly `dry − wet` of the compressor (the graph already runs `g_dry≈0, g_wet=1`), and it reproduces the removed bass **band-for-band**, because the tap is *after* the woofer FIR (already low-passed) and *after* the EQ/loudness/virtualbass (already boosted).

```mermaid
graph LR
    A[app audio] --> B[user_eq → equalizer → virtualbass → thermal_guard → ell/elr]
    B --> C[copy L/R]
    C --> D[woofer FIR convLW/RW]
    C --> E[tweeter FIR convLT/RT]
    D --> F["multiband_compressor"]
    F --> G[wlim → woofers]
    E --> H[tlim → tweeters]
    D -. pre tap .-> I[delay L_comp]
    F -. post tap .-> J[invert]
    I --> K[mixer: pre − post]
    J --> K
    K --> L[spillover out → sub HP/LP → Echo Show]
```

## 3. `graph.json` changes (add taps + outputs)

Add six builtin nodes and expose two new outputs. No new LV2 plugins needed.

**New nodes** (all `builtin`):

| node | label | purpose |
|---|---|---|
| `spill_preL/R` | `copy` | tap `convLW/RW:Out` (pre-compressor) |
| `spill_dlyL/R` | `delay` | delay pre by `L_comp` |
| `spill_postL/R` | `copy` | tap `multiband_compressor:out_l/r` (post) |
| `spill_invL/R` | `invert` | negate post |
| `spill_mixL/R` | `mixer` | `Gain 1 = 1.0` (delayed pre), `Gain 2 = 1.0` (inverted post) → `pre − post` |

**New links:**

```
convLW:Out → spill_preL:In          convRW:Out → spill_preR:In
spill_preL:Out → spill_dlyL:In      spill_preR:Out → spill_dlyR:In
spill_dlyL:Out → spill_mixL:In 1    spill_dlyR:Out → spill_mixR:In 1
multiband_compressor:out_l → spill_postL:In
multiband_compressor:out_r → spill_postR:In
spill_postL:Out → spill_invL:In     spill_postR:Out → spill_invR:In
spill_invL:Out → spill_mixL:In 2    spill_invR:Out → spill_mixR:In 2
```

**New outputs:** `spill_mixL:Out`, `spill_mixR:Out` (appended to the existing 4 → 6 total).

> Note: `L_comp` is baked into `spill_dlyL/R`'s `"Delay (s)"`. Read the plugin's `out_latency` control port once (or measure with an impulse) and hardcode it; it's a few ms for Modern mode.

## 4. Delay model — what's baked vs. measured

| Latency | Value | Where it lives | Baked or measured |
|---|---|---|---|
| `multiband_compressor` (Modern) | `L_comp` (measure via `out_latency`) | `spill_dlyL/R` | **baked** (required for `pre−post` correctness) |
| `wlim`/`tlim` lookahead | 5 ms | laptop path | baked constant (already known) |
| woofer FIR lead | ~5 ms | common to pre & post | cancels in the difference |
| sub `sub_lim` lookahead | 5 ms | sub path | baked constant (already known) |
| Bluetooth A2DP vs laptop | varies per connection | runtime delay nodes | **measured** (calibrate/auto-sync) |

So the **new graph** bakes all deterministic DSP latencies, and the init script's measurement loop only corrects the non-deterministic Bluetooth delta — which is exactly the split you asked for.

## 5. Routing decision (the one real design fork)

The blocker: a PipeWire `filter-chain` has **one playback target**, and the main graph currently targets 4-ch `RawSpeakers`. The spillover must reach a *different* sink (Echo Show / jack). Three options:

**Option A — expose spillover as a dedicated source (recommended).**
Add a second `filter-chain` to the *system* WirePlumber config that shares the app audio with the main graph via a `combine-stream`, and outputs only the spillover. The standalone script's sub branch then connects to that source instead of computing its own. Cleanest separation; keeps `graph.json` as single source of truth. Cost: a small system-config change (a combine-stream + one extra filter-chain).

**Option B — 6-channel main graph + channel split.**
Make the main graph output 6 channels (4 speaker + 2 spillover) to a 6-ch virtual sink, then loopback channels 1–4 → RawSpeakers and 5–6 → Echo Show. No second filter-chain, but channel-splitting a source to two sinks is the fiddly part (loopback/channelmix rules) and changes the main graph's output topology.

**Option C — duplicate the chain in the standalone instance.**
Replicate `user_eq → … → woofer FIR → multiband_compressor` in the sub branch with the *same* `graph.json` parameters, tap pre/post there. No system-config change, but duplicates the FIR + compressor (CPU) and risks parameter drift.

**Recommendation:** Option A. It matches "use outputs of graph.json" literally, keeps one compressor, and the extra system filter-chain is small (just the tap + subtract + sub HP/LP). Validate the combine-stream→two-filter-chains wiring in a spike before committing.

## 6. Keeping the measurement sync

The existing `cmd_calibrate` / `start_sync_loop` machinery stays, with two changes:

1. **Calibration no longer needs to zero the spillover compressor** (`cal_spill_zero_params`). In the new design the spillover is a *tap*, not a thresholded compressor, so the cal chirps pass through unchanged — the laptop/sub chirps already exercise the real path. (Keep the mute-soloing and FFT matched-filter analysis as-is.)
2. **The sync loop's delay targets** now adjust only the *external* BT delta. The baked `L_comp`/limiter/FIR constants are folded into the graph, so `compute_offsets()` subtracts the known baked constants instead of the old `sub_lim 5 ms` only.

`--threshold` becomes obsolete for spillover (there's no separate detector anymore); it can be repurposed as a spillover *level trim* (gain on the spillover output) or dropped.

## 7. Phased implementation

1. **Measure `L_comp`** — instantiate `mb_compressor_stereo` (mode 1) and read `out_latency`, or impulse-test. Record the constant.
2. **Add taps to `graph.json`** (nodes/links/outputs above) with `spill_dly` = `L_comp`. Validate JSON + `spa-json-dump`.
3. **Spike the routing (Option A)** — a throwaway `pipewire -c` config: combine-stream → {main graph, spillover filter-chain}; confirm the spillover source appears and carries `pre−post`.
4. **Generate the new spillover graph** in `echo-show-bass.sh` — replace `spillover_rms_node`/`spillover_mb_node`/`spill_ref`/`spill_comp`/`diff` with a consumer of the spillover source + sub HP/LP/gain/polarity/delay/`sub_lim`.
5. **Bake delays** — pre-tap `L_comp`, sub `sub_lim` 5 ms, and the laptop `wlim` 5 ms as constants; leave BT delta to the sync loop.
6. **Update `cmd_calibrate`/`start_sync_loop`** — drop the spillover-zeroing, fold baked constants into `compute_offsets()`.
7. **Validate** — `--dry-run`, `spa-json-dump`, then a real `--calibrate` run; confirm the sub now reproduces 40/80 Hz spillover at low volume and stays time-aligned.

## 8. Risks / open questions

- **Exact `L_comp`** must be measured; if it drifts with sample rate, read `out_latency` at runtime instead of hardcoding.
- **PipeWire channel-split** (Option B) or **combine-stream→two-filter-chains** (Option A) needs a spike — this is the least-certain part.
- **`thermal_guard`/`wlim`** are also "compression" but are slow thermal / broadband backstops; scope v1 to `multiband_compressor` only and add `wlim` later if you want its reduction spilled too.
- **`virtualbass`** synthesizes harmonics in the 60–150 Hz window; since the tap is after it, the spillover will include those harmonics — verify that's what you want (it should be, since they're part of the woofer signal the compressor sees).
