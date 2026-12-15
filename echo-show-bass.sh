#!/usr/bin/env bash
# echo-show-bass.sh — Activate & tune 2.1 bass routing to a Bluetooth Echo Show
#
# Runs an isolated background `pipewire -c <generated.conf>` filter-chain +
# combine-stream client without restarting the main PipeWire daemon or dropping
# existing Bluetooth connections.

set -euo pipefail

STATE_DIR="${XDG_RUNTIME_DIR:-/tmp}/mbp-echo-bass"
CONF_FILE="$STATE_DIR/pipewire-echo-21.conf"
PID_FILE="$STATE_DIR/pipewire.pid"
LOG_FILE="$STATE_DIR/pipewire.log"
STATE_FILE="$STATE_DIR/state.env"
PREV_SINK_FILE="$STATE_DIR/prev_sink"

DEFAULT_FALLBACK_TARGET="bluez_output.7C_D5_66_36_ED_F4.1"
DEFAULT_LAPTOP_SINK="audio_effect.t2-151-speakers"

usage() {
    cat <<'EOF'
Usage:
  echo-show-bass.sh [on|start] [OPTIONS]
  echo-show-bass.sh off|stop
  echo-show-bass.sh status
  echo-show-bass.sh gain <dB>
  echo-show-bass.sh delay <ms>
  echo-show-bass.sh polarity

Options (for on/start):
  --mode <crossover|spillover>   Routing topology (default: crossover)
  --hp <Hz>                      Echo Show high-pass floor in Hz (default: 60.0)
  --lp <Hz>                      Crossover / low-pass ceiling in Hz (default: 150.0)
  --gain <dB>                    Echo Show acoustic gain trim in dB (default: 0.0)
  --delay <ms>                   Extra sync delay on laptop branch in ms (default: 0.0)
  --invert                       Invert Echo Show polarity
  --synth                        Enable Bankstown sub-bass harmonic synth (25 Hz -> hp)
  --threshold <dB>               Spillover compressor threshold in dB (default: -16.0)
  --target <node.name>           Override Echo Show sink node.name
  --laptop <node.name>           Override laptop sink node.name (default: audio_effect.t2-151-speakers)
  --dry-run                      Generate & validate config without starting PipeWire
  -h, --help                     Show this help message

Examples:
  ./echo-show-bass.sh
  ./echo-show-bass.sh on --mode crossover --hp 60 --lp 150 --gain 3.0 --delay 45
  ./echo-show-bass.sh on --mode spillover --threshold -18 --synth --gain 2.5
  ./echo-show-bass.sh gain 4.5
  ./echo-show-bass.sh delay 60
  ./echo-show-bass.sh polarity
  ./echo-show-bass.sh off
EOF
}

die() {
    echo "Error: $*" >&2
    exit 1
}

have() {
    command -v "$1" >/dev/null 2>&1
}

fmt_float() {
    python3 -c 'import sys; print(f"{float(sys.argv[1]):.6f}")' "$1"
}

ms_to_sec() {
    python3 -c 'import sys; print(f"{float(sys.argv[1])/1000.0:.6f}")' "$1"
}

find_node_state() {
    local node_name="$1"
    pw-dump 2>/dev/null | jq -r --arg name "$node_name" '
        first(.[] | select(.type == "PipeWire:Interface:Node" and .info.props["node.name"] == $name) | .info.state) // empty
    '
}

db_to_lin() {
    python3 -c 'import sys; db=float(sys.argv[1]); print(f"{10.0**(db/20.0):.6f}")' "$1"
}

signed_gain_lin() {
    python3 -c 'import sys; db=float(sys.argv[1]); pol=int(sys.argv[2]); print(f"{pol*(10.0**(db/20.0)):.6f}")' "$1" "$2"
}

is_running() {
    if [[ -f "$PID_FILE" ]]; then
        local pid
        pid="$(cat "$PID_FILE" 2>/dev/null || true)"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

find_node_id() {
    local node_name="$1"
    pw-dump 2>/dev/null | jq -r --arg name "$node_name" '
        first(.[] | select(.type == "PipeWire:Interface:Node" and .info.props["node.name"] == $name) | .id) // empty
    '
}

detect_echo_show_sink() {
    pw-dump 2>/dev/null | jq -r '
        [ .[]
          | select(.type == "PipeWire:Interface:Node"
                   and .info.props["media.class"] == "Audio/Sink"
                   and (((.info.props["node.description"] // "") | ascii_downcase | contains("echo show"))
                        or ((.info.props["media.name"] // "") | ascii_downcase | contains("echo show"))))
        ]
        | sort_by(((.info.props["node.name"] // "") | startswith("bluez_output.") | not))
        | .[0].info.props["node.name"] // empty
    '
}

get_default_sink_name() {
    local id
    id="$(wpctl inspect @DEFAULT_AUDIO_SINK@ 2>/dev/null | awk -F'"' '/node\.name =/{print $2; exit}' || true)"
    printf '%s' "$id"
}

save_state() {
    cat >"$STATE_FILE" <<EOF
MODE=$(printf '%q' "$MODE")
HP_HZ=$(printf '%q' "$HP_HZ")
LP_HZ=$(printf '%q' "$LP_HZ")
GAIN_DB=$(printf '%q' "$GAIN_DB")
DELAY_MS=$(printf '%q' "$DELAY_MS")
MAX_DELAY_MS=$(printf '%q' "${MAX_DELAY_MS:-10000}")
POLARITY=$(printf '%q' "$POLARITY")
SYNTH=$(printf '%q' "$SYNTH")
THRESHOLD_DB=$(printf '%q' "$THRESHOLD_DB")
ECHO_SINK=$(printf '%q' "$ECHO_SINK")
LAPTOP_SINK=$(printf '%q' "$LAPTOP_SINK")
EOF
}

load_state() {
    [[ -f "$STATE_FILE" ]] || die "No active state found at $STATE_FILE"
    # shellcheck disable=SC1090
    source "$STATE_FILE"
}

generate_config() {
    local hp_f lp_f delay_s max_delay_s synth_floor thr_lin gain_signed
    hp_f="$(fmt_float "$HP_HZ")"
    lp_f="$(fmt_float "$LP_HZ")"
    delay_s="$(ms_to_sec "$DELAY_MS")"
    max_delay_s="$(ms_to_sec "${MAX_DELAY_MS:-10000}")"
    synth_floor="$(python3 -c 'import sys; hp=float(sys.argv[1]); print(f"{max(10.0, min(25.0, hp)):.6f}")' "$HP_HZ")"
    thr_lin="$(db_to_lin "$THRESHOLD_DB")"
    gain_signed="$(signed_gain_lin "$GAIN_DB" "$POLARITY")"

    local top_nodes top_links top_inputs top_outputs
    local sub_nodes sub_links sub_inputs sub_outputs

    if [[ "$MODE" == "crossover" ]]; then
        top_nodes=$(cat <<EOF
                    { type = builtin label = bq_highpass name = hpfL1 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_highpass name = hpfL2 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_highpass name = hpfR1 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_highpass name = hpfR2 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = delay name = top_delayL config = { "max-delay" = $max_delay_s "latency" = 0.000000 } control = { "Delay (s)" = $delay_s "Feedback" = 0.000000 "Feedforward" = 0.000000 } }
                    { type = builtin label = delay name = top_delayR config = { "max-delay" = $max_delay_s "latency" = 0.000000 } control = { "Delay (s)" = $delay_s "Feedback" = 0.000000 "Feedforward" = 0.000000 } }
EOF
)
        top_links=$(cat <<'EOF'
                    { output = "hpfL1:Out" input = "hpfL2:In" }
                    { output = "hpfR1:Out" input = "hpfR2:In" }
                    { output = "hpfL2:Out" input = "top_delayL:In" }
                    { output = "hpfR2:Out" input = "top_delayR:In" }
EOF
)
        top_inputs='[ "hpfL1:In" "hpfR1:In" ]'
        top_outputs='[ "top_delayL:Out" "top_delayR:Out" ]'
    else
        top_nodes=$(cat <<EOF
                    { type = builtin label = copy name = inL }
                    { type = builtin label = copy name = inR }
                    { type = builtin label = bq_highpass name = hpfL1 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_highpass name = hpfL2 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_highpass name = hpfR1 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_highpass name = hpfR2 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = lpfL1 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = lpfL2 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = lpfR1 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = lpfR2 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    {
                        type   = lv2
                        plugin = "http://lsp-plug.in/plugins/lv2/compressor_stereo"
                        name   = spill_comp
                        control = {
                            "enabled" = 1 "g_in" = 1.000000 "g_out" = 1.000000
                            "ssplit" = 0 "sct" = 0 "scm" = 1 "sla" = 0.000000
                            "shpm" = 2 "shpf" = $hp_f "cm" = 0
                            "al" = $thr_lin "at" = 10.000000 "rt" = 100.000000
                            "cr" = 20.000000 "kn" = 0.350000 "mk" = 1.000000
                            "cdr" = 0.000000 "cwt" = 1.000000 "cdw" = 100.000000
                        }
                    }
                    { type = builtin label = mixer name = sumL control = { "Gain 1" = 1.000000 "Gain 2" = 1.000000 } }
                    { type = builtin label = mixer name = sumR control = { "Gain 1" = 1.000000 "Gain 2" = 1.000000 } }
                    { type = builtin label = delay name = top_delayL config = { "max-delay" = $max_delay_s "latency" = 0.000000 } control = { "Delay (s)" = $delay_s "Feedback" = 0.000000 "Feedforward" = 0.000000 } }
                    { type = builtin label = delay name = top_delayR config = { "max-delay" = $max_delay_s "latency" = 0.000000 } control = { "Delay (s)" = $delay_s "Feedback" = 0.000000 "Feedforward" = 0.000000 } }
EOF
)
        top_links=$(cat <<'EOF'
                    { output = "inL:Out" input = "hpfL1:In" }
                    { output = "inR:Out" input = "hpfR1:In" }
                    { output = "hpfL1:Out" input = "hpfL2:In" }
                    { output = "hpfR1:Out" input = "hpfR2:In" }
                    { output = "hpfL2:Out" input = "sumL:In 1" }
                    { output = "hpfR2:Out" input = "sumR:In 1" }
                    { output = "inL:Out" input = "lpfL1:In" }
                    { output = "inR:Out" input = "lpfR1:In" }
                    { output = "lpfL1:Out" input = "lpfL2:In" }
                    { output = "lpfR1:Out" input = "lpfR2:In" }
                    { output = "lpfL2:Out" input = "spill_comp:in_l" }
                    { output = "lpfR2:Out" input = "spill_comp:in_r" }
                    { output = "spill_comp:out_l" input = "sumL:In 2" }
                    { output = "spill_comp:out_r" input = "sumR:In 2" }
                    { output = "sumL:Out" input = "top_delayL:In" }
                    { output = "sumR:Out" input = "top_delayR:In" }
EOF
)
        top_inputs='[ "inL:In" "inR:In" ]'
        top_outputs='[ "top_delayL:Out" "top_delayR:Out" ]'
    fi

    local sub_tail_nodes sub_tail_links
    sub_tail_nodes=$(cat <<EOF
                    { type = builtin label = mixer name = sub_gain control = { "Gain 1" = $gain_signed } }
                    { type = builtin label = copy  name = sub_split }
                    {
                        type   = lv2
                        plugin = "http://plugin.org.uk/swh-plugins/fastLookaheadLimiter"
                        name   = sub_lim
                        control = { "ingain" = 0.000000 "limit" = -1.000000 "release" = 0.250000 }
                    }
EOF
)
    sub_tail_links=$(cat <<'EOF'
                    { output = "sub_gain:Out"  input = "sub_split:In" }
                    { output = "sub_split:Out" input = "sub_lim:in_1" }
                    { output = "sub_split:Out" input = "sub_lim:in_2" }
EOF
)
    sub_outputs='[ "sub_lim:out_1" "sub_lim:out_2" ]'

    local synth_nodes="" synth_links=""
    if [[ "$SYNTH" -eq 1 ]]; then
        synth_nodes=$(cat <<EOF
                    { type = builtin label = bq_lowpass name = synth_lp1 control = { "Freq" = $hp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass name = synth_lp2 control = { "Freq" = $hp_f "Q" = 0.707100 } }
                    { type = builtin label = copy       name = synth_dup }
                    {
                        type   = lv2
                        plugin = "https://chadmed.au/bankstown"
                        name   = echo_synth
                        control = {
                            "bypass" = 0 "amt" = 0.500000 "floor" = $synth_floor
                            "ceil" = $hp_f "final_hp" = $hp_f
                            "sat_second" = 1.000000 "sat_third" = 0.600000 "blend" = 0.650000
                        }
                    }
                    { type = builtin label = bq_lowpass name = synth_clean1 control = { "Freq" = 180.000000 "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass name = synth_clean2 control = { "Freq" = 180.000000 "Q" = 0.707100 } }
                    { type = builtin label = mixer      name = sub_recombine control = { "Gain 1" = 1.000000 "Gain 2" = 1.000000 } }
EOF
)
        synth_links=$(cat <<'EOF'
                    { output = "synth_lp1:Out"    input = "synth_lp2:In" }
                    { output = "synth_lp2:Out"    input = "synth_dup:In" }
                    { output = "synth_dup:Out"    input = "echo_synth:in_l" }
                    { output = "synth_dup:Out"    input = "echo_synth:in_r" }
                    { output = "echo_synth:out_l" input = "synth_clean1:In" }
                    { output = "synth_clean1:Out" input = "synth_clean2:In" }
                    { output = "synth_clean2:Out" input = "sub_recombine:In 2" }
                    { output = "sub_recombine:Out" input = "sub_gain:In 1" }
EOF
)
    fi

    if [[ "$MODE" == "crossover" ]]; then
        if [[ "$SYNTH" -eq 0 ]]; then
            sub_nodes=$(cat <<EOF
                    { type = builtin label = mixer       name = mono_sum control = { "Gain 1" = 0.500000 "Gain 2" = 0.500000 } }
                    { type = builtin label = bq_highpass name = sub_hp1  control = { "Freq" = $hp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_highpass name = sub_hp2  control = { "Freq" = $hp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = sub_lp1  control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = sub_lp2  control = { "Freq" = $lp_f "Q" = 0.707100 } }
$sub_tail_nodes
EOF
)
            sub_links=$(cat <<EOF
                    { output = "mono_sum:Out" input = "sub_hp1:In" }
                    { output = "sub_hp1:Out"  input = "sub_hp2:In" }
                    { output = "sub_hp2:Out"  input = "sub_lp1:In" }
                    { output = "sub_lp1:Out"  input = "sub_lp2:In" }
                    { output = "sub_lp2:Out"  input = "sub_gain:In 1" }
$sub_tail_links
EOF
)
        else
            sub_nodes=$(cat <<EOF
                    { type = builtin label = mixer       name = mono_sum control = { "Gain 1" = 0.500000 "Gain 2" = 0.500000 } }
                    { type = builtin label = copy        name = sub_src }
                    { type = builtin label = bq_highpass name = sub_hp1  control = { "Freq" = $hp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_highpass name = sub_hp2  control = { "Freq" = $hp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = sub_lp1  control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = sub_lp2  control = { "Freq" = $lp_f "Q" = 0.707100 } }
$synth_nodes
$sub_tail_nodes
EOF
)
            sub_links=$(cat <<EOF
                    { output = "mono_sum:Out" input = "sub_src:In" }
                    { output = "sub_src:Out"  input = "sub_hp1:In" }
                    { output = "sub_hp1:Out"  input = "sub_hp2:In" }
                    { output = "sub_hp2:Out"  input = "sub_lp1:In" }
                    { output = "sub_lp1:Out"  input = "sub_lp2:In" }
                    { output = "sub_lp2:Out"  input = "sub_recombine:In 1" }
                    { output = "sub_src:Out"  input = "synth_lp1:In" }
$synth_links
$sub_tail_links
EOF
)
        fi
        sub_inputs='[ "mono_sum:In 1" "mono_sum:In 2" ]'
    else
        local spill_sub_base_nodes spill_sub_base_links
        spill_sub_base_nodes=$(cat <<EOF
                    { type = builtin label = bq_lowpass  name = lpfL1 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = lpfL2 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = lpfR1 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = lpfR2 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = copy        name = loL }
                    { type = builtin label = copy        name = loR }
                    {
                        type   = lv2
                        plugin = "http://lsp-plug.in/plugins/lv2/compressor_stereo"
                        name   = spill_comp
                        control = {
                            "enabled" = 1 "g_in" = 1.000000 "g_out" = 1.000000
                            "ssplit" = 0 "sct" = 0 "scm" = 1 "sla" = 0.000000
                            "shpm" = 2 "shpf" = $hp_f "cm" = 0
                            "al" = $thr_lin "at" = 10.000000 "rt" = 100.000000
                            "cr" = 20.000000 "kn" = 0.350000 "mk" = 1.000000
                            "cdr" = 0.000000 "cwt" = 1.000000 "cdw" = 100.000000
                        }
                    }
                    { type = builtin label = mixer       name = diffL    control = { "Gain 1" = 1.000000 "Gain 2" = -1.000000 } }
                    { type = builtin label = mixer       name = diffR    control = { "Gain 1" = 1.000000 "Gain 2" = -1.000000 } }
                    { type = builtin label = mixer       name = mono_sum control = { "Gain 1" = 0.500000 "Gain 2" = 0.500000 } }
                    { type = builtin label = bq_highpass name = sub_hp1  control = { "Freq" = $hp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_highpass name = sub_hp2  control = { "Freq" = $hp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = sub_lp1  control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = sub_lp2  control = { "Freq" = $lp_f "Q" = 0.707100 } }
EOF
)
        spill_sub_base_links=$(cat <<'EOF'
                    { output = "lpfL1:Out"        input = "lpfL2:In" }
                    { output = "lpfR1:Out"        input = "lpfR2:In" }
                    { output = "lpfL2:Out"        input = "loL:In" }
                    { output = "lpfR2:Out"        input = "loR:In" }
                    { output = "loL:Out"          input = "spill_comp:in_l" }
                    { output = "loR:Out"          input = "spill_comp:in_r" }
                    { output = "loL:Out"          input = "diffL:In 1" }
                    { output = "spill_comp:out_l" input = "diffL:In 2" }
                    { output = "loR:Out"          input = "diffR:In 1" }
                    { output = "spill_comp:out_r" input = "diffR:In 2" }
                    { output = "diffL:Out"        input = "mono_sum:In 1" }
                    { output = "diffR:Out"        input = "mono_sum:In 2" }
                    { output = "mono_sum:Out"     input = "sub_hp1:In" }
                    { output = "sub_hp1:Out"      input = "sub_hp2:In" }
                    { output = "sub_hp2:Out"      input = "sub_lp1:In" }
                    { output = "sub_lp1:Out"      input = "sub_lp2:In" }
EOF
)
        if [[ "$SYNTH" -eq 0 ]]; then
            sub_nodes=$(cat <<EOF
$spill_sub_base_nodes
$sub_tail_nodes
EOF
)
            sub_links=$(cat <<EOF
$spill_sub_base_links
                    { output = "sub_lp2:Out" input = "sub_gain:In 1" }
$sub_tail_links
EOF
)
        else
            sub_nodes=$(cat <<EOF
$spill_sub_base_nodes
                    { type = builtin label = mixer name = synth_in_mix control = { "Gain 1" = 0.500000 "Gain 2" = 0.500000 } }
$synth_nodes
$sub_tail_nodes
EOF
)
            sub_links=$(cat <<EOF
$spill_sub_base_links
                    { output = "sub_lp2:Out"      input = "sub_recombine:In 1" }
                    { output = "loL:Out"          input = "synth_in_mix:In 1" }
                    { output = "loR:Out"          input = "synth_in_mix:In 2" }
                    { output = "synth_in_mix:Out" input = "synth_lp1:In" }
$synth_links
$sub_tail_links
EOF
)
        fi
        sub_inputs='[ "lpfL1:In" "lpfR1:In" ]'
    fi

    cat >"$CONF_FILE" <<EOF
# Auto-generated by echo-show-bass.sh — mode=$MODE hp=$HP_HZ lp=$LP_HZ synth=$SYNTH
context.properties = {
    log.level = 2
}

context.spa-libs = {
    audio.convert.* = audioconvert/libspa-audioconvert
    support.*       = support/libspa-support
}

context.modules = [
    { name = libpipewire-module-rt
        flags = [ ifexists nofail ]
    }
    { name = libpipewire-module-protocol-native }
    { name = libpipewire-module-client-node }
    { name = libpipewire-module-adapter }

    # 1) Laptop branch -> $LAPTOP_SINK
    { name = libpipewire-module-filter-chain
        args = {
            node.description = "MBP Top ($LP_HZ Hz+)"
            media.name       = "MBP Top ($LP_HZ Hz+)"
            filter.graph = {
                nodes = [
$top_nodes
                ]
                links = [
$top_links
                ]
                inputs  = $top_inputs
                outputs = $top_outputs
            }
            capture.props = {
                node.name      = "mbp_top_echo"
                media.class    = "Audio/Sink"
                audio.position = [ FL FR ]
            }
            playback.props = {
                node.name          = "mbp_top_echo_out"
                target.object      = "$LAPTOP_SINK"
                node.dont-fallback = true
                node.passive       = true
                audio.position     = [ FL FR ]
            }
        }
    }

    # 2) Echo Show branch -> $ECHO_SINK
    { name = libpipewire-module-filter-chain
        args = {
            node.description = "Echo Show Bass ($HP_HZ-$LP_HZ Hz)"
            media.name       = "Echo Show Bass ($HP_HZ-$LP_HZ Hz)"
            filter.graph = {
                nodes = [
$sub_nodes
                ]
                links = [
$sub_links
                ]
                inputs  = $sub_inputs
                outputs = $sub_outputs
            }
            capture.props = {
                node.name      = "echo_show_sub"
                media.class    = "Audio/Sink"
                audio.position = [ FL FR ]
            }
            playback.props = {
                node.name          = "echo_show_sub_out"
                target.object      = "$ECHO_SINK"
                node.dont-fallback = true
                node.passive       = true
                audio.position     = [ FL FR ]
            }
        }
    }

    # 3) Master 2.1 virtual sink combining both branches with latency compensation
    { name = libpipewire-module-combine-stream
        args = {
            combine.mode               = sink
            node.name                  = "mbp_echo_21"
            node.description           = "MBP + Echo Show 2.1"
            combine.latency-compensate = true
            combine.props = {
                audio.position = [ FL FR ]
            }
            stream.props = {
                stream.dont-remix = true
            }
            stream.rules = [
                {
                    matches = [
                        { media.class = "Audio/Sink" node.name = "mbp_top_echo" }
                    ]
                    actions = { create-stream = {} }
                }
                {
                    matches = [
                        { media.class = "Audio/Sink" node.name = "echo_show_sub" }
                    ]
                    actions = { create-stream = {} }
                }
            ]
        }
    }
]
EOF
}

stop_pipeline() {
    local restore_sink="$DEFAULT_LAPTOP_SINK"
    if [[ -f "$PREV_SINK_FILE" ]]; then
        local saved
        saved="$(cat "$PREV_SINK_FILE" 2>/dev/null || true)"
        if [[ -n "$saved" && "$saved" != "mbp_echo_21" ]]; then
            restore_sink="$saved"
        fi
    fi

    if have wpctl && have pw-dump && have jq; then
        local restore_id
        restore_id="$(find_node_id "$restore_sink")"
        if [[ -n "$restore_id" ]]; then
            wpctl set-default "$restore_id" >/dev/null 2>&1 || true
        fi
    fi

    if [[ -f "$PID_FILE" ]]; then
        local pid
        pid="$(cat "$PID_FILE" 2>/dev/null || true)"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            local waited=0
            while kill -0 "$pid" 2>/dev/null && [[ "$waited" -lt 20 ]]; do
                sleep 0.1
                waited=$((waited + 1))
            done
            if kill -0 "$pid" 2>/dev/null; then
                kill -9 "$pid" 2>/dev/null || true
            fi
            echo "Stopped Echo Show 2.1 pipeline (PID $pid)."
        else
            echo "Pipeline was not running (stale PID file cleaned)."
        fi
        rm -f "$PID_FILE"
    else
        echo "Echo Show 2.1 pipeline is not running."
    fi

    if [[ -n "${restore_sink:-}" ]]; then
        echo "Default audio sink restored to: $restore_sink"
    fi
}

cmd_on() {
    MODE="crossover"
    HP_HZ="60.0"
    LP_HZ="150.0"
    GAIN_DB="0.0"
    DELAY_MS="0.0"
    POLARITY="1"
    SYNTH="0"
    THRESHOLD_DB="-16.0"
    ECHO_SINK=""
    LAPTOP_SINK="$DEFAULT_LAPTOP_SINK"
    DRY_RUN="0"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --mode)
                [[ $# -ge 2 ]] || die "--mode requires a value"
                MODE="$2"; shift 2 ;;
            --hp)
                [[ $# -ge 2 ]] || die "--hp requires a value"
                HP_HZ="$2"; shift 2 ;;
            --lp)
                [[ $# -ge 2 ]] || die "--lp requires a value"
                LP_HZ="$2"; shift 2 ;;
            --gain)
                [[ $# -ge 2 ]] || die "--gain requires a value"
                GAIN_DB="$2"; shift 2 ;;
            --delay)
                [[ $# -ge 2 ]] || die "--delay requires a value"
                DELAY_MS="$2"; shift 2 ;;
            --invert)
                POLARITY="-1"; shift ;;
            --synth)
                SYNTH="1"; shift ;;
            --threshold)
                [[ $# -ge 2 ]] || die "--threshold requires a value"
                THRESHOLD_DB="$2"; shift 2 ;;
            --target)
                [[ $# -ge 2 ]] || die "--target requires a value"
                ECHO_SINK="$2"; shift 2 ;;
            --laptop)
                [[ $# -ge 2 ]] || die "--laptop requires a value"
                LAPTOP_SINK="$2"; shift 2 ;;
            --dry-run)
                DRY_RUN="1"; shift ;;
            -h|--help)
                usage; exit 0 ;;
            *)
                die "Unknown option: $1 (try --help)" ;;
        esac
    done

    case "$MODE" in
        crossover|spillover) ;;
        *) die "Invalid --mode '$MODE' (expected crossover or spillover)" ;;
    esac

    have python3 || die "python3 is required"
    MAX_DELAY_MS="$(python3 -c '
import math, sys
d = float(sys.argv[1])
if not math.isfinite(d) or d < 0:
    sys.exit(1)
print(max(10000, int(math.ceil(d + 1000))))
' "$DELAY_MS")" || die "Invalid --delay '$DELAY_MS' (must be >= 0 ms)"
    mkdir -p "$STATE_DIR"

    if [[ -z "$ECHO_SINK" ]]; then
        if have pw-dump && have jq; then
            ECHO_SINK="$(detect_echo_show_sink || true)"
        fi
        if [[ -z "$ECHO_SINK" ]]; then
            if [[ "$DRY_RUN" -eq 1 ]]; then
                ECHO_SINK="$DEFAULT_FALLBACK_TARGET"
            else
                die "Could not find an Echo Show Audio/Sink in PipeWire (is it connected via Bluetooth?). Pass --target <node.name> to override."
            fi
        fi
    fi

    if [[ "$DRY_RUN" -eq 0 ]]; then
        have pipewire || die "pipewire binary not found"
        have pw-dump  || die "pw-dump is required"
        have jq       || die "jq is required"
        have wpctl    || die "wpctl is required"
        have pw-cli   || die "pw-cli is required"

        local laptop_id echo_id
        laptop_id="$(find_node_id "$LAPTOP_SINK")"
        [[ -n "$laptop_id" ]] || die "Laptop sink '$LAPTOP_SINK' not found in PipeWire"
        echo_id="$(find_node_id "$ECHO_SINK")"
        [[ -n "$echo_id" ]] || die "Echo Show sink '$ECHO_SINK' not found in PipeWire"
    fi

    generate_config
    if have spa-json-dump; then
        spa-json-dump "$CONF_FILE" >/dev/null || die "Generated PipeWire config failed spa-json-dump validation: $CONF_FILE"
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "Dry run complete (no PipeWire changes made)."
        echo "  Config:     $CONF_FILE"
        echo "  Mode:       $MODE"
        echo "  Band:       $HP_HZ Hz - $LP_HZ Hz (synth=$SYNTH)"
        echo "  Gain:       $GAIN_DB dB (polarity=$POLARITY)"
        echo "  Delay:      $DELAY_MS ms"
        echo "  Threshold:  $THRESHOLD_DB dB"
        echo "  Laptop:     $LAPTOP_SINK"
        echo "  Echo Show:  $ECHO_SINK"
        return 0
    fi

    # Capture current default sink only if not already on mbp_echo_21
    local cur_default
    cur_default="$(get_default_sink_name)"
    if [[ -n "$cur_default" && "$cur_default" != "mbp_echo_21" ]]; then
        printf '%s\n' "$cur_default" >"$PREV_SINK_FILE"
    elif [[ ! -f "$PREV_SINK_FILE" ]]; then
        printf '%s\n' "$LAPTOP_SINK" >"$PREV_SINK_FILE"
    fi

    # Capture current master volume & mute state before switching sinks
    local vol_line saved_vol="" is_muted=0
    vol_line="$(wpctl get-volume @DEFAULT_AUDIO_SINK@ 2>/dev/null || true)"
    if [[ -n "$vol_line" ]]; then
        saved_vol="$(awk '{print $2}' <<<"$vol_line")"
        if grep -qi "MUTED" <<<"$vol_line"; then
            is_muted=1
        fi
    fi

    if is_running; then
        local old_pid
        old_pid="$(cat "$PID_FILE")"
        kill "$old_pid" 2>/dev/null || true
        sleep 0.3
        rm -f "$PID_FILE"
    fi

    save_state

    nohup pipewire -c "$CONF_FILE" >"$LOG_FILE" 2>&1 &
    local new_pid=$!
    printf '%s\n' "$new_pid" >"$PID_FILE"

    local master_id="" i
    for ((i = 0; i < 40; i++)); do
        if ! kill -0 "$new_pid" 2>/dev/null; then
            rm -f "$PID_FILE"
            echo "PipeWire client exited unexpectedly. Log ($LOG_FILE):" >&2
            cat "$LOG_FILE" >&2 || true
            exit 1
        fi
        master_id="$(find_node_id "mbp_echo_21")"
        if [[ -n "$master_id" ]]; then
            break
        fi
        sleep 0.1
    done

    [[ -n "$master_id" ]] || die "Timed out waiting for mbp_echo_21 sink to appear (see $LOG_FILE)"

    local top_node_id sub_node_id top_state sub_state
    top_node_id="$(find_node_id "mbp_top_echo")"
    sub_node_id="$(find_node_id "echo_show_sub")"
    top_state="$(find_node_state "mbp_top_echo")"
    sub_state="$(find_node_state "echo_show_sub")"
    if [[ -z "$top_node_id" || -z "$sub_node_id" || "$top_state" == "error" || "$sub_state" == "error" ]]; then
        echo "PipeWire branch failed to initialize (mbp_top_echo=${top_node_id:-missing}:${top_state:-none}, echo_show_sub=${sub_node_id:-missing}:${sub_state:-none}). Log ($LOG_FILE):" >&2
        cat "$LOG_FILE" >&2 || true
        kill "$new_pid" 2>/dev/null || true
        rm -f "$PID_FILE"
        exit 1
    fi

    local laptop_id echo_id
    laptop_id="$(find_node_id "$LAPTOP_SINK")"
    echo_id="$(find_node_id "$ECHO_SINK")"

    # Keep downstream physical/DSP sinks at unity so mbp_echo_21 owns master volume
    if [[ -n "$laptop_id" ]]; then
        wpctl set-mute "$laptop_id" 0 >/dev/null 2>&1 || true
        wpctl set-volume "$laptop_id" 1.0 >/dev/null 2>&1 || true
    fi
    if [[ -n "$echo_id" ]]; then
        wpctl set-mute "$echo_id" 0 >/dev/null 2>&1 || true
        wpctl set-volume "$echo_id" 1.0 >/dev/null 2>&1 || true
    fi

    if [[ -n "$saved_vol" ]]; then
        wpctl set-volume "$master_id" "$saved_vol" >/dev/null 2>&1 || true
        wpctl set-mute "$master_id" "$is_muted" >/dev/null 2>&1 || true
    fi
    wpctl set-default "$master_id" >/dev/null 2>&1 || die "Failed to set default sink to mbp_echo_21 ($master_id)"

    echo "Echo Show 2.1 active (PID $new_pid, default sink ID $master_id: mbp_echo_21)"
    echo "  Mode:       $MODE | Band: $HP_HZ-$LP_HZ Hz | Synth: $SYNTH"
    echo "  Gain:       $GAIN_DB dB (polarity=$POLARITY) | Laptop delay: $DELAY_MS ms"
    echo "  Laptop:     $LAPTOP_SINK"
    echo "  Echo Show:  $ECHO_SINK"
}

cmd_status() {
    if is_running; then
        echo "Status: RUNNING (PID $(cat "$PID_FILE"))"
    else
        echo "Status: STOPPED"
    fi

    if [[ -f "$STATE_FILE" ]]; then
        load_state
        echo "  Mode:       $MODE"
        echo "  Band:       $HP_HZ Hz - $LP_HZ Hz (synth=$SYNTH)"
        echo "  Gain:       $GAIN_DB dB (polarity=$POLARITY)"
        echo "  Delay:      $DELAY_MS ms"
        echo "  Threshold:  $THRESHOLD_DB dB"
        echo "  Laptop:     $LAPTOP_SINK"
        echo "  Echo Show:  $ECHO_SINK"
    fi

    if have pw-dump && have jq; then
        local m_id t_id s_id def_sink
        m_id="$(find_node_id "mbp_echo_21")"
        t_id="$(find_node_id "mbp_top_echo")"
        s_id="$(find_node_id "echo_show_sub")"
        def_sink="$(get_default_sink_name)"
        echo "  Nodes:      mbp_echo_21=${m_id:-none} mbp_top_echo=${t_id:-none} echo_show_sub=${s_id:-none}"
        echo "  Default:    ${def_sink:-unknown}"
    fi
}

cmd_gain() {
    [[ $# -ge 1 ]] || die "Usage: $0 gain <dB>"
    is_running || die "Echo Show 2.1 pipeline is not running"
    load_state
    GAIN_DB="$1"

    local sub_id signed_lin
    sub_id="$(find_node_id "echo_show_sub")"
    [[ -n "$sub_id" ]] || die "echo_show_sub node not found"
    signed_lin="$(signed_gain_lin "$GAIN_DB" "$POLARITY")"

    pw-cli set-param "$sub_id" Props "{ params = [ \"sub_gain:Gain 1\" $signed_lin ] }" >/dev/null
    save_state
    echo "Updated Echo Show gain to $GAIN_DB dB (linear=$signed_lin, polarity=$POLARITY)"
}

cmd_delay() {
    [[ $# -ge 1 ]] || die "Usage: $0 delay <ms>"
    is_running || die "Echo Show 2.1 pipeline is not running"
    load_state
    local max_ms="${MAX_DELAY_MS:-10000}"
    if ! python3 -c '
import math, sys
d = float(sys.argv[1])
m = float(sys.argv[2])
if not math.isfinite(d) or d < 0 or d > m:
    sys.exit(1)
' "$1" "$max_ms"; then
        die "Delay '$1' ms is out of range (0..${max_ms} ms for current buffer). Restart with: $0 on --delay $1"
    fi
    DELAY_MS="$1"

    local top_id delay_s
    top_id="$(find_node_id "mbp_top_echo")"
    [[ -n "$top_id" ]] || die "mbp_top_echo node not found"
    delay_s="$(ms_to_sec "$DELAY_MS")"

    pw-cli set-param "$top_id" Props "{ params = [ \"top_delayL:Delay (s)\" $delay_s \"top_delayR:Delay (s)\" $delay_s ] }" >/dev/null
    save_state
    echo "Updated laptop sync delay to $DELAY_MS ms (${delay_s}s)"
}

cmd_polarity() {
    is_running || die "Echo Show 2.1 pipeline is not running"
    load_state
    if [[ "$POLARITY" == "1" ]]; then
        POLARITY="-1"
    else
        POLARITY="1"
    fi

    local sub_id signed_lin
    sub_id="$(find_node_id "echo_show_sub")"
    [[ -n "$sub_id" ]] || die "echo_show_sub node not found"
    signed_lin="$(signed_gain_lin "$GAIN_DB" "$POLARITY")"

    pw-cli set-param "$sub_id" Props "{ params = [ \"sub_gain:Gain 1\" $signed_lin ] }" >/dev/null
    save_state
    echo "Flipped Echo Show polarity to $POLARITY (gain=$GAIN_DB dB, linear=$signed_lin)"
}

main() {
    local subcmd="${1:-on}"
    case "$subcmd" in
        -h|--help|help)
            usage
            ;;
        on|start)
            shift || true
            cmd_on "$@"
            ;;
        --*)
            cmd_on "$@"
            ;;
        off|stop)
            stop_pipeline
            ;;
        status)
            cmd_status
            ;;
        gain)
            shift
            cmd_gain "$@"
            ;;
        delay)
            shift
            cmd_delay "$@"
            ;;
        polarity)
            cmd_polarity
            ;;
        *)
            die "Unknown command '$subcmd' (try --help)"
            ;;
    esac
}

main "$@"
