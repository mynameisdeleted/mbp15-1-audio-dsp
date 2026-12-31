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
PREV_PROFILE_FILE="$STATE_DIR/prev_card_profile"
SYNC_PID_FILE="$STATE_DIR/sync.pid"
SYNC_LOG_FILE="$STATE_DIR/sync.log"
SYNC_LIVE_FILE="$STATE_DIR/sync_live.env"

DEFAULT_FALLBACK_TARGET="bluez_output.7C_D5_66_36_ED_F4.1"
DEFAULT_LAPTOP_SINK="audio_effect.t2-151-speakers"
DEFAULT_JACK_ALSA_PATH="hw:Audio,2"
DEFAULT_MIC_SOURCE="audio_effect.t2-151-mic"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
WP_CLOCK_RULE_SRC="$SCRIPT_DIR/wireplumber.conf.d/52-t2-alsa-clock-priority.conf"
WP_CLOCK_RULE_FILE="$CONFIG_HOME/wireplumber/wireplumber.conf.d/52-t2-alsa-clock-priority.conf"
SPK_SPLIT_SRC="$SCRIPT_DIR/filter-chain.conf.d/50-t2-151-speaker-split.conf"
SPK_SPLIT_FILE="$CONFIG_HOME/pipewire/filter-chain.conf.d/50-t2-151-speaker-split.conf"
CONFIG_BACKUP_ROOT="$CONFIG_HOME/t2-audio-dsp-backups"

usage() {
    cat <<'EOF'
Usage:
  echo-show-bass.sh [on|start] [OPTIONS]
  echo-show-bass.sh off|stop
  echo-show-bass.sh status
  echo-show-bass.sh gain <dB>
  echo-show-bass.sh sub-eq <g20,g40,g60,g80,g120,g160,g200>
  echo-show-bass.sh woofer-limit <spec>
  echo-show-bass.sh delay <ms>
  echo-show-bass.sh polarity
  echo-show-bass.sh latency [--watch [sec]]
  echo-show-bass.sh offset-laptop <ms>
  echo-show-bass.sh offset-sub <ms>
  echo-show-bass.sh calibrate [--pairs N] [--mic <node.name>] [--volume <0.05-1.0>] [--dry-run]

Options (for on/start):
  --mode <crossover|spillover>   Routing topology (default: crossover)
  --hp <Hz>                      Sub high-pass floor in Hz (default: 60.0 BT, 25.0 --jack)
  --lp <Hz>                      Crossover / low-pass ceiling in Hz (default: 150.0)
  --gain <dB>                    Subwoofer acoustic gain trim in dB (default: 0.0)
  --delay <ms>                   Extra sync delay on laptop branch in ms (default: 0.0)
  --laptop-offset <ms>           Unreported laptop latency (ProcessLatency) for auto-sync/lip-sync (default: 0.0)
  --sub-offset <ms>              Unreported sub latency (ProcessLatency) for auto-sync/lip-sync (default: 0.0)
  --auto-sync                    Continuously match lower-latency branch to reported endpoint latency (default for BT)
  --no-auto-sync                 Disable continuous sync loop; use PipeWire combine.latency-compensate
  --sync-interval <sec>          Auto-sync poll interval in seconds (default: 1.0)
  --sync-deadband <ms>           Minimum latency change in ms before updating delay (default: 2.0)
  --calibrate                    Run mic-based alternating-pop delay calibration right after starting
  --pairs <1..15>                Number of calibration pop pairs (default: 3; for calibrate or on --calibrate)
  --volume <0.05..1.0>           Calibration pop amplitude scale (default: 1.0; for calibrate or on --calibrate)
  --mic <node.name>              Calibration mic source (default: audio_effect.t2-151-mic; for calibrate or on --calibrate)
  --invert                       Invert subwoofer polarity
  --synth                        Enable Bankstown sub-bass harmonic synth (25 Hz -> hp)
  --sub-eq <g20,g40,g60,g80,g120,g160,g200>
                             Subwoofer EQ band gains in dB (default: 0,0,0,0,0,0,0)
  --woofer-limit <spec>          Fast-lookahead bass limiter: ceiling dB (-20..0, default -1.0),
                                 excursion freq Hz (5..500, e.g. 40 = full @ 40 Hz, half @ 20 Hz,
                                 quarter @ 10 Hz), combined <dB>@<Hz> or <dB>,<Hz>, or off
  --woofer-limit-freq <Hz>       Excursion reference frequency in Hz (5..500, or 0/off)
  --jack                         Output bass over headphone jack (hw:Audio,2) + laptop speakers
  --jack-device <alsa_path>      Override ALSA PCM path for --jack (default: hw:Audio,2)
  --mono                         Mix both subwoofer channels to a 50/50 L+R mono sum (default for BT)
  --stereo                       Keep L/R stereo channels on subwoofer output (default for --jack)
  --target <node.name>           Override Bluetooth subwoofer sink node.name
  --laptop <node.name>           Override laptop sink node.name (default: audio_effect.t2-151-speakers)
  --dry-run                      Generate & validate config without starting PipeWire
  -h, --help                     Show this help message

Examples:
  ./echo-show-bass.sh
  ./echo-show-bass.sh on --jack --lp 120 --gain 2.0
  ./echo-show-bass.sh on --jack --mono --lp 120 --gain 2.0
  ./echo-show-bass.sh on --jack --mode spillover --lp 150
  ./echo-show-bass.sh on --mode crossover --hp 60 --lp 150 --gain 3.0 --delay 45
  ./echo-show-bass.sh on --mode spillover --synth --gain 2.5
  ./echo-show-bass.sh on --mode spillover --hp 30 --lp 600 --auto-sync --calibrate
  ./echo-show-bass.sh on --mode spillover --sub-eq 0,2,3,1,0,-1,-2
  ./echo-show-bass.sh on --jack --hp 10 --lp 150 --woofer-limit -1@40
  ./echo-show-bass.sh woofer-limit -3@50
  ./echo-show-bass.sh calibrate
  ./echo-show-bass.sh gain 4.5
  ./echo-show-bass.sh delay 60
  ./echo-show-bass.sh offset-sub 40
  ./echo-show-bass.sh latency --watch 0.5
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

ms_to_ns() {
    python3 -c '
import math, sys
ms = float(sys.argv[1])
if not math.isfinite(ms) or ms < 0:
    sys.exit(1)
print(int(round(ms * 1_000_000.0)))
' "$1"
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

polarity_gains() {
    local db="$1" pol="$2" g
    g="$(db_to_lin "$db")"
    if [[ "$pol" == "-1" ]]; then
        echo "0.000000 $g"
    else
        echo "$g 0.000000"
    fi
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

find_laptop_alsa_sink() {
    pw-dump 2>/dev/null | jq -r '
        [ .[]
          | select(.type == "PipeWire:Interface:Node"
                   and ((.info.props["media.class"] // "") | startswith("Audio/Sink"))
                   and ((.info.props["node.name"] // "") | startswith("alsa_output.")))
        ]
        | sort_by(((.info.props["node.description"] // "") | ascii_downcase | contains("apple")) | not)
        | .[0].info.props["node.name"] // empty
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

find_t2_card_id() {
    pw-dump 2>/dev/null | jq -r '
        first(
            .[]
            | select(.type == "PipeWire:Interface:Device"
                     and (.info.props["api.alsa.card.name"] == "Apple T2 Audio"
                          or .info.props["device.description"] == "Apple Audio Device"))
            | .id
        ) // empty
    '
}

get_card_profile_index() {
    local card_id="$1"
    pw-dump 2>/dev/null | jq -r --argjson cid "$card_id" '
        first(.[] | select(.id == $cid) | .info.params.Profile[0].index) // empty
    '
}

find_speaker_profile_index() {
    local card_id="$1"
    pw-dump 2>/dev/null | jq -r --argjson cid "$card_id" '
        first(
            .[]
            | select(.id == $cid)
            | .info.params.EnumProfile // []
            | (
                (map(select(.name == "HiFi (Mic, Speaker)")) | .[0].index)
                // (map(select((.name // "" | contains("Speaker")) and ((.name // "" | contains("Headphones")) | not))) | .[0].index)
              )
        ) // empty
    '
}

destroy_jack_node() {
    if have pw-dump && have jq && have pw-cli; then
        local jack_id
        jack_id="$(find_node_id "jack_sub_hw")"
        if [[ -n "$jack_id" ]]; then
            pw-cli destroy "$jack_id" >/dev/null 2>&1 || true
        fi
    fi
}

restore_card_profile() {
    if [[ -f "$PREV_PROFILE_FILE" ]]; then
        local saved card_id prev_idx
        saved="$(cat "$PREV_PROFILE_FILE" 2>/dev/null || true)"
        card_id="${saved%%:*}"
        prev_idx="${saved#*:}"
        if [[ -z "$card_id" ]] && have pw-dump && have jq; then
            card_id="$(find_t2_card_id)"
        fi
        if [[ -n "$card_id" && -n "$prev_idx" ]] && have wpctl; then
            wpctl set-profile "$card_id" "$prev_idx" >/dev/null 2>&1 || true
        fi
        rm -f "$PREV_PROFILE_FILE"
    fi
}

ensure_alsa_clock_priority() {
    local pw_changed=0 fc_changed=0 wp_changed=0 backup_dir=""
    local rel src dst
    local stale=(
        "wireplumber/wireplumber.conf.d/52-t2-dsp-fix.conf"
        "pipewire/pipewire.conf.d/50-t2-151-main-graph.conf"
        "pipewire/pipewire.conf.d/50-t2-151-speaker-split.conf"
        "pipewire/filter-chain.conf.d/50-t2-151-main-graph.conf"
    )

    for rel in "${stale[@]}"; do
        src="$CONFIG_HOME/$rel"
        if [[ -e "$src" ]]; then
            if [[ -z "$backup_dir" ]]; then
                backup_dir="$CONFIG_BACKUP_ROOT/removed-$(date +%Y%m%d-%H%M%S)"
            fi
            dst="$backup_dir/$rel"
            mkdir -p "$(dirname "$dst")"
            cp -a "$src" "$dst"
            rm -f "$src"
            echo "Backed up & removed stale config: $src -> $dst"
            case "$rel" in
                wireplumber/*)           wp_changed=1 ;;
                pipewire/filter-chain.*) fc_changed=1 ;;
                pipewire/*)              pw_changed=1 ;;
            esac
        fi
    done

    if [[ -f "$WP_CLOCK_RULE_SRC" ]]; then
        if ! cmp -s "$WP_CLOCK_RULE_SRC" "$WP_CLOCK_RULE_FILE" 2>/dev/null; then
            mkdir -p "$(dirname "$WP_CLOCK_RULE_FILE")"
            cp "$WP_CLOCK_RULE_SRC" "$WP_CLOCK_RULE_FILE"
            wp_changed=1
        fi
    elif ! ([[ -f "$WP_CLOCK_RULE_FILE" ]] \
        && grep -q 'priority\.driver = 2000' "$WP_CLOCK_RULE_FILE" 2>/dev/null \
        && grep -q 'monitor\.bluez\.rules' "$WP_CLOCK_RULE_FILE" 2>/dev/null); then
        mkdir -p "$(dirname "$WP_CLOCK_RULE_FILE")"
        cat >"$WP_CLOCK_RULE_FILE" <<'EOF'
# Keep the hardware ALSA crystal DAC as PipeWire's master clock driver
# instead of letting Bluetooth A2DP (default priority.driver = 1010) drive
# the internal speakers and cause adaptive-resampler pitch bend under CPU load.

monitor.alsa.rules = [
  {
    matches = [
      {
        api.alsa.card.name = "Apple T2 Audio"
        api.alsa.pcm.stream = "playback"
      }
    ]
    actions = {
      update-props = {
        priority.driver = 2000
      }
    }
  }
]

monitor.bluez.rules = [
  {
    matches = [
      { node.name = "~bluez_output.*" }
    ]
    actions = {
      update-props = {
        priority.driver = 900
      }
    }
  }
]
EOF
        wp_changed=1
    fi

    if [[ -f "$SPK_SPLIT_SRC" ]]; then
        if ! cmp -s "$SPK_SPLIT_SRC" "$SPK_SPLIT_FILE" 2>/dev/null; then
            mkdir -p "$(dirname "$SPK_SPLIT_FILE")"
            cp "$SPK_SPLIT_SRC" "$SPK_SPLIT_FILE"
            fc_changed=1
        fi
    fi

    if [[ "$pw_changed" -eq 0 && "$fc_changed" -eq 0 && "$wp_changed" -eq 0 ]]; then
        if have pw-dump && have jq && [[ -z "$(find_node_id "spk_split")" ]]; then
            fc_changed=1
        else
            return 0
        fi
    fi

    if have systemctl; then
        if [[ "$pw_changed" -eq 1 ]]; then
            echo "Restarting PipeWire after removing stale drop-ins..."
            systemctl --user restart pipewire pipewire-pulse 2>/dev/null || systemctl --user restart pipewire
            sleep 0.8
            fc_changed=1
            wp_changed=1
        fi

        if [[ "$fc_changed" -eq 1 ]]; then
            echo "Restarting filter-chain to load speaker-split ($SPK_SPLIT_FILE)..."
            systemctl --user reset-failed filter-chain 2>/dev/null || true
            systemctl --user restart filter-chain
            local j
            for ((j = 0; j < 30; j++)); do
                if have pw-dump && have jq && [[ -n "$(find_node_id "spk_split")" ]]; then
                    break
                fi
                sleep 0.1
            done
        fi

        if [[ "$wp_changed" -eq 1 ]]; then
            echo "Reloading WirePlumber for branch audio configs ($WP_CLOCK_RULE_FILE)..."
            systemctl --user reset-failed wireplumber 2>/dev/null || true
            systemctl --user restart wireplumber

            local i
            for ((i = 0; i < 60; i++)); do
                if have pw-dump && have jq && [[ -n "$(find_node_id "$LAPTOP_SINK")" ]]; then
                    break
                fi
                sleep 0.1
            done

            if [[ "${JACK:-0}" -eq 0 ]] && have pw-dump && have jq; then
                for ((i = 0; i < 30; i++)); do
                    if pw-dump 2>/dev/null | jq -e 'any(.[]; .type == "PipeWire:Interface:Node" and ((.info.props["node.name"] // "") | startswith("bluez_output.")))' >/dev/null 2>&1; then
                        break
                    fi
                    sleep 0.1
                done
            fi
        fi
    else
        echo "Updated branch audio configs ($WP_CLOCK_RULE_FILE, $SPK_SPLIT_FILE); restart PipeWire/filter-chain/WirePlumber to apply."
    fi
}

save_state() {
    cat >"$STATE_FILE" <<EOF
MODE=$(printf '%q' "$MODE")
HP_HZ=$(printf '%q' "$HP_HZ")
LP_HZ=$(printf '%q' "$LP_HZ")
GAIN_DB=$(printf '%q' "$GAIN_DB")
DELAY_MS=$(printf '%q' "$DELAY_MS")
MAX_DELAY_MS=$(printf '%q' "${MAX_DELAY_MS:-10000}")
LAPTOP_OFFSET_MS=$(printf '%q' "${LAPTOP_OFFSET_MS:-0.0}")
SUB_OFFSET_MS=$(printf '%q' "${SUB_OFFSET_MS:-0.0}")
AUTO_SYNC=$(printf '%q' "${AUTO_SYNC:-0}")
SYNC_INTERVAL=$(printf '%q' "${SYNC_INTERVAL:-1.0}")
SYNC_DEADBAND_MS=$(printf '%q' "${SYNC_DEADBAND_MS:-2.0}")
POLARITY=$(printf '%q' "$POLARITY")
SYNTH=$(printf '%q' "$SYNTH")
SUB_EQ_GAINS=$(printf '%q' "${SUB_EQ_GAINS:-0,0,0,0,0,0,0}")
WOOFER_LIMIT_DB=$(printf '%q' "${WOOFER_LIMIT_DB:--1.0}")
WOOFER_LIMIT_HZ=$(printf '%q' "${WOOFER_LIMIT_HZ:-0}")
WOOFER_LIMIT_HAS_EXCURSION=$(printf '%q' "${WOOFER_LIMIT_HAS_EXCURSION:-0}")
JACK=$(printf '%q' "${JACK:-0}")
MONO=$(printf '%q' "${MONO:-1}")
JACK_ALSA_PATH=$(printf '%q' "${JACK_ALSA_PATH:-$DEFAULT_JACK_ALSA_PATH}")
ECHO_SINK=$(printf '%q' "$ECHO_SINK")
LAPTOP_SINK=$(printf '%q' "$LAPTOP_SINK")
EOF
}

load_state() {
    [[ -f "$STATE_FILE" ]] || die "No active state found at $STATE_FILE"
    # shellcheck disable=SC1090
    source "$STATE_FILE"
}

sub_eq_gains_valid() {
    python3 -c '
import sys
parts = sys.argv[1].split(",")
if len(parts) != 7:
    sys.exit(1)
for p in parts:
    float(p)
' "$1"
}

sub_eq_node() {
    local gains_csv="$1"
    python3 -c '
import sys
gains = [float(x) for x in sys.argv[1].split(",")]
freqs = [20.0, 40.0, 60.0, 80.0, 120.0, 160.0, 200.0]
lines = [
    "                    {",
    "                        type   = lv2",
    "                        plugin = \"http://lsp-plug.in/plugins/lv2/para_equalizer_x16_stereo\"",
    "                        name   = sub_eq",
    "                        control = {",
    "                            \"enabled\" = 1 \"mode\" = 0 \"g_in\" = 1.000000 \"g_out\" = 1.000000",
]
for i, (f, db) in enumerate(zip(freqs, gains)):
    g = 10.0 ** (db / 20.0)
    lines.append(f"                            \"ft_{i}\" = 1 \"f_{i}\" = {f:.6f} \"g_{i}\" = {g:.6f} \"q_{i}\" = 1.000000")
for i in range(7, 16):
    lines.append(f"                            \"ft_{i}\" = 0")
lines.extend([
    "                        }",
    "                    }",
])
print("\n".join(lines))
' "$gains_csv"
}

sub_eq_params() {
    python3 -c '
import sys
gains = [float(x) for x in sys.argv[1].split(",")]
freqs = [20.0, 40.0, 60.0, 80.0, 120.0, 160.0, 200.0]
parts = []
for i, (f, db) in enumerate(zip(freqs, gains)):
    g = 10.0 ** (db / 20.0)
    parts.append(f"\"sub_eq:ft_{i}\" 1 \"sub_eq:f_{i}\" {f:.6f} \"sub_eq:g_{i}\" {g:.6f} \"sub_eq:q_{i}\" 1.000000")
print(" ".join(parts))
' "$1"
}

parse_woofer_limit_spec() {
    python3 -c '
import math, re, sys

spec = sys.argv[1].strip()
cur_db = float(sys.argv[2])
cur_hz = float(sys.argv[3])

def fail(msg):
    print(msg, file=sys.stderr)
    sys.exit(1)

def parse_token(tok):
    m = re.fullmatch(r"([+-]?(?:\d+(?:\.\d*)?|\.\d+))\s*(db|hz)?", tok.strip(), re.IGNORECASE)
    if not m:
        fail(f"Invalid woofer-limit token: {tok!r}")
    val = float(m.group(1))
    unit = (m.group(2) or "").lower()
    if not math.isfinite(val):
        fail(f"Non-finite woofer-limit value: {tok!r}")
    return val, unit

def check_db(v):
    if v < -20.0 or v > 0.0:
        fail(f"Woofer limit ceiling {v} dB out of range (-20..0 dB)")
    return v

def check_hz(v):
    if v == 0.0:
        return 0.0
    if v < 5.0 or v > 500.0:
        fail(f"Woofer limit excursion frequency {v} Hz out of range (5..500 Hz, or 0/off)")
    return v

low = spec.lower()
if low in ("off", "none", "disable", "disabled"):
    print("-1.0 0")
    sys.exit(0)

parts = re.split(r"[@,:]+", spec)
if len(parts) == 2:
    v1, u1 = parse_token(parts[0])
    v2, u2 = parse_token(parts[1])
    if u1 == "db" or u2 == "hz":
        db, hz = v1, v2
    elif u1 == "hz" or u2 == "db":
        hz, db = v1, v2
    elif v1 <= 0.0 and v2 >= 0.0:
        db, hz = v1, v2
    elif v1 > 0.0 and v2 <= 0.0:
        hz, db = v1, v2
    else:
        fail(f"Ambiguous woofer-limit spec: {spec!r} (expected <dB>@<Hz>, e.g. -1@40)")
    db = check_db(db)
    hz = check_hz(hz)
elif len(parts) == 1:
    v, u = parse_token(parts[0])
    if u == "db":
        db, hz = check_db(v), cur_hz
    elif u == "hz":
        db, hz = cur_db, check_hz(v)
    elif v <= 0.0:
        db, hz = check_db(v), cur_hz
    else:
        db, hz = cur_db, check_hz(v)
else:
    fail(f"Invalid woofer-limit spec: {spec!r} (expected dB, Hz, <dB>@<Hz>, or off)")

hz_str = "0" if hz == 0.0 else f"{hz:.1f}"
print(f"{db:.1f} {hz_str}")
' "$1" "$2" "$3"
}

format_woofer_limit() {
    python3 -c '
import sys
db = float(sys.argv[1])
hz = float(sys.argv[2])
if hz > 0.0:
    print(f"{db:.1f} dB ceiling | excursion {hz:.1f} Hz (0.5x @ {hz/2.0:.1f} Hz, 0.25x @ {hz/4.0:.1f} Hz)")
else:
    print(f"{db:.1f} dB ceiling (flat)")
' "$1" "$2"
}

woofer_sc_coeffs_block() {
    python3 -c '
import cmath, math
fp = 1.25
f_base = 40.0
entries = []
for fs in (48000, 44100):
    w = math.tan(math.pi * fp / fs)
    a1 = (w - 1.0) / (1.0 + w)
    b = w / (1.0 + w)
    w0 = 2.0 * math.pi * f_base / fs
    z0 = cmath.exp(-1j * w0)
    h = (b + b * z0) / (1.0 + a1 * z0)
    scale = 1.0 / abs(h)
    b0 = b * scale
    entries.append(f"{{ rate = {fs} b0 = {b0:.10f} b1 = {b0:.10f} b2 = 0.0 a1 = {a1:.10f} a2 = 0.0 }}")
print(" ".join(entries))
'
}

woofer_lim_scp() {
    python3 -c 'import sys; print(f"{float(sys.argv[1]) / 40.0:.6f}")' "$1"
}

woofer_lim_enabled_flag() {
    python3 -c 'import sys; print(1 if float(sys.argv[1]) > 0.0 else 0)' "$1"
}

link_spillover_tap() {
    local attempt
    for attempt in 1 2 3 4 5; do
        if pw-link "effect_output.t2-151-speakers:output_SL" "echo_show_sub:playback_FL" >/dev/null 2>&1 \
            && pw-link "effect_output.t2-151-speakers:output_SR" "echo_show_sub:playback_FR" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.2
    done
    return 1
}

generate_config() {
    local hp_f lp_f max_delay_s synth_floor gain_pos gain_neg sub_eq lim_db_f lim_al_lin lim_scp sc_coeffs
    hp_f="$(fmt_float "$HP_HZ")"
    lp_f="$(fmt_float "$LP_HZ")"
    max_delay_s="$(ms_to_sec "${MAX_DELAY_MS:-10000}")"
    synth_floor="$(python3 -c 'import sys; hp=float(sys.argv[1]); print(f"{max(10.0, min(25.0, hp)):.6f}")' "$HP_HZ")"
    read -r gain_pos gain_neg < <(polarity_gains "$GAIN_DB" "$POLARITY")
    sub_eq="$(sub_eq_node "${SUB_EQ_GAINS:-0,0,0,0,0,0,0}")"
    lim_db_f="$(fmt_float "${WOOFER_LIMIT_DB:--1.0}")"
    lim_al_lin="$(db_to_lin "${WOOFER_LIMIT_DB:--1.0}")"
    lim_scp="$(woofer_lim_scp "${WOOFER_LIMIT_HZ:-0}")"

    local top_nodes top_links top_inputs top_outputs
    local sub_nodes sub_links sub_inputs sub_outputs

    if [[ "$MODE" == "crossover" ]]; then
        top_nodes=$(cat <<EOF
                    { type = builtin label = bq_highpass name = hpfL1 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_highpass name = hpfL2 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_highpass name = hpfR1 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_highpass name = hpfR2 control = { "Freq" = $lp_f "Q" = 0.707100 } }
EOF
)
        top_links=$(cat <<'EOF'
                    { output = "hpfL1:Out" input = "hpfL2:In" }
                    { output = "hpfR1:Out" input = "hpfR2:In" }
EOF
)
        top_inputs='[ "hpfL1:In" "hpfR1:In" ]'
        top_outputs='[ "hpfL2:Out" "hpfR2:Out" ]'
    else
        top_nodes=$(cat <<'EOF'
                    { type = builtin label = copy name = top_passL }
                    { type = builtin label = copy name = top_passR }
EOF
)
        top_links=""
        top_inputs='[ "top_passL:In" "top_passR:In" ]'
        top_outputs='[ "top_passL:Out" "top_passR:Out" ]'
    fi

    local sub_tail_nodes sub_tail_links woofer_excursion_nodes="" woofer_excursion_links
    if [[ "${WOOFER_LIMIT_HAS_EXCURSION:-0}" -eq 1 ]]; then
        sc_coeffs="$(woofer_sc_coeffs_block)"
        woofer_excursion_nodes=$(cat <<EOF
                    { type = builtin label = bq_raw name = woofer_scL config = { coefficients = [ $sc_coeffs ] } }
                    { type = builtin label = bq_raw name = woofer_scR config = { coefficients = [ $sc_coeffs ] } }
                    {
                        type   = lv2
                        plugin = "http://lsp-plug.in/plugins/lv2/sc_compressor_stereo"
                        name   = woofer_lim
                        control = {
                            "enabled" = 1 "sct" = 2 "scm" = 0 "scs" = 5 "cm" = 0
                            "sla" = 5.000000 "at" = 0.000000 "hold" = 60.000000 "rt" = 200.000000
                            "cr" = 100.000000 "kn" = 1.000000 "al" = $lim_al_lin "scp" = $lim_scp
                            "mk" = 1.000000 "cdr" = 0.000000 "cwt" = 1.000000 "cdw" = 100.000000
                            "g_in" = 1.000000 "g_out" = 1.000000
                        }
                    }
EOF
)
        woofer_excursion_links=$(cat <<'EOF'
                    { output = "sub_delayL:Out"   input = "woofer_lim:in_l" }
                    { output = "sub_delayR:Out"   input = "woofer_lim:in_r" }
                    { output = "sub_delayL:Out"   input = "woofer_scL:In" }
                    { output = "sub_delayR:Out"   input = "woofer_scR:In" }
                    { output = "woofer_scL:Out"   input = "woofer_lim:sc_l" }
                    { output = "woofer_scR:Out"   input = "woofer_lim:sc_r" }
                    { output = "woofer_lim:out_l" input = "sub_lim:in_1" }
                    { output = "woofer_lim:out_r" input = "sub_lim:in_2" }
EOF
)
    else
        woofer_excursion_links=$(cat <<'EOF'
                    { output = "sub_delayL:Out" input = "sub_lim:in_1" }
                    { output = "sub_delayR:Out" input = "sub_lim:in_2" }
EOF
)
    fi

    sub_tail_nodes=$(cat <<EOF
                    { type = builtin label = copy   name = sub_preL }
                    { type = builtin label = copy   name = sub_preR }
                    { type = builtin label = invert name = sub_invL }
                    { type = builtin label = invert name = sub_invR }
                    { type = builtin label = mixer  name = sub_gainL control = { "Gain 1" = $gain_pos "Gain 2" = $gain_neg } }
                    { type = builtin label = mixer  name = sub_gainR control = { "Gain 1" = $gain_pos "Gain 2" = $gain_neg } }
$sub_eq
                    { type = builtin label = delay  name = sub_delayL config = { "max-delay" = $max_delay_s "latency" = 0.000000 } control = { "Delay (s)" = 0.000000 "Feedback" = 0.000000 "Feedforward" = 0.000000 } }
                    { type = builtin label = delay  name = sub_delayR config = { "max-delay" = $max_delay_s "latency" = 0.000000 } control = { "Delay (s)" = 0.000000 "Feedback" = 0.000000 "Feedforward" = 0.000000 } }
$woofer_excursion_nodes
                    {
                        type   = lv2
                        plugin = "http://plugin.org.uk/swh-plugins/fastLookaheadLimiter"
                        name   = sub_lim
                        control = { "ingain" = 0.000000 "limit" = $lim_db_f "release" = 0.250000 }
                    }
EOF
)
    sub_tail_links=$(cat <<EOF
                    { output = "sub_preL:Out"   input = "sub_gainL:In 1" }
                    { output = "sub_preL:Out"   input = "sub_invL:In" }
                    { output = "sub_invL:Out"   input = "sub_gainL:In 2" }
                    { output = "sub_preR:Out"   input = "sub_gainR:In 1" }
                    { output = "sub_preR:Out"   input = "sub_invR:In" }
                    { output = "sub_invR:Out"   input = "sub_gainR:In 2" }
                    { output = "sub_gainL:Out"  input = "sub_eq:in_l" }
                    { output = "sub_gainR:Out"  input = "sub_eq:in_r" }
                    { output = "sub_eq:out_l"   input = "sub_delayL:In" }
                    { output = "sub_eq:out_r"   input = "sub_delayR:In" }
$woofer_excursion_links
EOF
)
    sub_outputs='[ "sub_lim:out_1" "sub_lim:out_2" ]'

    local synth_nodes="" synth_links=""
    if [[ "${MONO:-1}" -eq 1 ]]; then
        sub_tail_nodes=$(cat <<EOF
                    { type = builtin label = copy  name = sub_split }
$sub_tail_nodes
EOF
)
        sub_tail_links=$(cat <<EOF
                    { output = "sub_split:Out" input = "sub_preL:In" }
                    { output = "sub_split:Out" input = "sub_preR:In" }
$sub_tail_links
EOF
)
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
                    { output = "sub_recombine:Out" input = "sub_split:In" }
EOF
)
        fi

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
                    { output = "sub_lp2:Out"  input = "sub_split:In" }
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
        if [[ "$SYNTH" -eq 1 ]]; then
            synth_nodes=$(cat <<EOF
                    { type = builtin label = bq_lowpass name = synth_lpL1 control = { "Freq" = $hp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass name = synth_lpL2 control = { "Freq" = $hp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass name = synth_lpR1 control = { "Freq" = $hp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass name = synth_lpR2 control = { "Freq" = $hp_f "Q" = 0.707100 } }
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
                    { type = builtin label = bq_lowpass name = synth_cleanL1 control = { "Freq" = 180.000000 "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass name = synth_cleanL2 control = { "Freq" = 180.000000 "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass name = synth_cleanR1 control = { "Freq" = 180.000000 "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass name = synth_cleanR2 control = { "Freq" = 180.000000 "Q" = 0.707100 } }
                    { type = builtin label = mixer      name = sub_recombineL control = { "Gain 1" = 1.000000 "Gain 2" = 1.000000 } }
                    { type = builtin label = mixer      name = sub_recombineR control = { "Gain 1" = 1.000000 "Gain 2" = 1.000000 } }
EOF
)
            synth_links=$(cat <<'EOF'
                    { output = "synth_lpL1:Out"     input = "synth_lpL2:In" }
                    { output = "synth_lpL2:Out"     input = "echo_synth:in_l" }
                    { output = "synth_lpR1:Out"     input = "synth_lpR2:In" }
                    { output = "synth_lpR2:Out"     input = "echo_synth:in_r" }
                    { output = "echo_synth:out_l"   input = "synth_cleanL1:In" }
                    { output = "synth_cleanL1:Out"  input = "synth_cleanL2:In" }
                    { output = "synth_cleanL2:Out"  input = "sub_recombineL:In 2" }
                    { output = "echo_synth:out_r"   input = "synth_cleanR1:In" }
                    { output = "synth_cleanR1:Out"  input = "synth_cleanR2:In" }
                    { output = "synth_cleanR2:Out"  input = "sub_recombineR:In 2" }
                    { output = "sub_recombineL:Out" input = "sub_preL:In" }
                    { output = "sub_recombineR:Out" input = "sub_preR:In" }
EOF
)
        fi

        if [[ "$SYNTH" -eq 0 ]]; then
            sub_nodes=$(cat <<EOF
                    { type = builtin label = bq_highpass name = sub_hpL1 control = { "Freq" = $hp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_highpass name = sub_hpL2 control = { "Freq" = $hp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_highpass name = sub_hpR1 control = { "Freq" = $hp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_highpass name = sub_hpR2 control = { "Freq" = $hp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = sub_lpL1 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = sub_lpL2 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = sub_lpR1 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = sub_lpR2 control = { "Freq" = $lp_f "Q" = 0.707100 } }
$sub_tail_nodes
EOF
)
            sub_links=$(cat <<EOF
                    { output = "sub_hpL1:Out" input = "sub_hpL2:In" }
                    { output = "sub_hpL2:Out" input = "sub_lpL1:In" }
                    { output = "sub_lpL1:Out" input = "sub_lpL2:In" }
                    { output = "sub_lpL2:Out" input = "sub_preL:In" }
                    { output = "sub_hpR1:Out" input = "sub_hpR2:In" }
                    { output = "sub_hpR2:Out" input = "sub_lpR1:In" }
                    { output = "sub_lpR1:Out" input = "sub_lpR2:In" }
                    { output = "sub_lpR2:Out" input = "sub_preR:In" }
$sub_tail_links
EOF
)
            sub_inputs='[ "sub_hpL1:In" "sub_hpR1:In" ]'
        else
            sub_nodes=$(cat <<EOF
                    { type = builtin label = copy        name = sub_srcL }
                    { type = builtin label = copy        name = sub_srcR }
                    { type = builtin label = bq_highpass name = sub_hpL1 control = { "Freq" = $hp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_highpass name = sub_hpL2 control = { "Freq" = $hp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_highpass name = sub_hpR1 control = { "Freq" = $hp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_highpass name = sub_hpR2 control = { "Freq" = $hp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = sub_lpL1 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = sub_lpL2 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = sub_lpR1 control = { "Freq" = $lp_f "Q" = 0.707100 } }
                    { type = builtin label = bq_lowpass  name = sub_lpR2 control = { "Freq" = $lp_f "Q" = 0.707100 } }
$synth_nodes
$sub_tail_nodes
EOF
)
            sub_links=$(cat <<EOF
                    { output = "sub_srcL:Out" input = "sub_hpL1:In" }
                    { output = "sub_hpL1:Out" input = "sub_hpL2:In" }
                    { output = "sub_hpL2:Out" input = "sub_lpL1:In" }
                    { output = "sub_lpL1:Out" input = "sub_lpL2:In" }
                    { output = "sub_lpL2:Out" input = "sub_recombineL:In 1" }
                    { output = "sub_srcL:Out" input = "synth_lpL1:In" }
                    { output = "sub_srcR:Out" input = "sub_hpR1:In" }
                    { output = "sub_hpR1:Out" input = "sub_hpR2:In" }
                    { output = "sub_hpR2:Out" input = "sub_lpR1:In" }
                    { output = "sub_lpR1:Out" input = "sub_lpR2:In" }
                    { output = "sub_lpR2:Out" input = "sub_recombineR:In 1" }
                    { output = "sub_srcR:Out" input = "synth_lpR1:In" }
$synth_links
$sub_tail_links
EOF
)
            sub_inputs='[ "sub_srcL:In" "sub_srcR:In" ]'
        fi
    fi

    local sub_desc master_desc combine_comp="true" combine_rules
    if [[ "${JACK:-0}" -eq 1 ]]; then
        sub_desc="Headphone Jack Sub ($HP_HZ-$LP_HZ Hz)"
        master_desc="MBP + Jack Sub 2.1"
    else
        sub_desc="Echo Show Bass ($HP_HZ-$LP_HZ Hz)"
        master_desc="MBP + Echo Show 2.1"
    fi
    if [[ "${AUTO_SYNC:-0}" -eq 1 ]]; then
        combine_comp="false"
    fi
    if [[ "$MODE" == "crossover" ]]; then
        combine_rules=$(cat <<'EOF'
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
EOF
)
    else
        combine_rules=$(cat <<'EOF'
                {
                    matches = [
                        { media.class = "Audio/Sink" node.name = "mbp_top_echo" }
                    ]
                    actions = { create-stream = {} }
                }
EOF
)
    fi

    cat >"$CONF_FILE" <<EOF
# Auto-generated by echo-show-bass.sh — mode=$MODE hp=$HP_HZ lp=$LP_HZ synth=$SYNTH jack=${JACK:-0} mono=${MONO:-1}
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

    # 2) Subwoofer branch -> $ECHO_SINK
    { name = libpipewire-module-filter-chain
        args = {
            node.description = "$sub_desc"
            media.name       = "$sub_desc"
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
            node.description           = "$master_desc"
            combine.latency-compensate = $combine_comp
            combine.props = {
                audio.position = [ FL FR ]
            }
            stream.props = {
                stream.dont-remix = true
            }
            stream.rules = [
$combine_rules
            ]
        }
    }
]
EOF
}

stop_pipeline() {
    stop_sync_loop

    local restore_sink="$DEFAULT_LAPTOP_SINK"
    if [[ -f "$PREV_SINK_FILE" ]]; then
        local saved
        saved="$(cat "$PREV_SINK_FILE" 2>/dev/null || true)"
        if [[ -n "$saved" && "$saved" != "mbp_echo_21" && "$saved" != "alsa_output.hw_Audio_0" && "$saved" != "spk_split" ]]; then
            restore_sink="$saved"
        fi
    fi

    if have pw-dump && have jq && have pw-cli; then
        local lap_id
        lap_id="$(find_node_id "${LAPTOP_SINK:-$DEFAULT_LAPTOP_SINK}")"
        if [[ -n "$lap_id" ]]; then
            pw-cli set-param "$lap_id" Props '{ params = [ "top_delayW_L:Delay (s)" 0.000000 "top_delayW_R:Delay (s)" 0.000000 "top_delayT_L:Delay (s)" 0.000000 "top_delayT_R:Delay (s)" 0.000000 ] }' >/dev/null 2>&1 || true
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
            echo "Stopped 2.1 subwoofer pipeline (PID $pid)."
        else
            echo "Pipeline was not running (stale PID file cleaned)."
        fi
        rm -f "$PID_FILE"
    else
        echo "2.1 subwoofer pipeline is not running."
    fi

    destroy_jack_node

    if [[ -f "$PREV_PROFILE_FILE" ]]; then
        restore_card_profile
        sleep 0.4
    fi

    if have wpctl && have pw-dump && have jq; then
        local restore_id
        restore_id="$(find_node_id "$restore_sink")"
        if [[ -n "$restore_id" ]]; then
            wpctl set-default "$restore_id" >/dev/null 2>&1 || true
        fi
    fi

    if [[ -n "${restore_sink:-}" ]]; then
        echo "Default audio sink restored to: $restore_sink"
    fi
}

cmd_on() {
    MODE="crossover"
    HP_HZ="60.0"
    HP_SET="0"
    LP_HZ="150.0"
    GAIN_DB="0.0"
    DELAY_MS="0.0"
    LAPTOP_OFFSET_MS="0.0"
    SUB_OFFSET_MS="0.0"
    AUTO_SYNC="1"
    AUTO_SYNC_SET="0"
    SYNC_INTERVAL="1.0"
    SYNC_DEADBAND_MS="2.0"
    POLARITY="1"
    SYNTH="0"
    SUB_EQ_GAINS="0,0,0,0,0,0,0"
    WOOFER_LIMIT_DB="-1.0"
    WOOFER_LIMIT_HZ="0"
    WOOFER_LIMIT_HAS_EXCURSION="0"
    local woofer_limit_spec="" woofer_limit_freq_arg=""
    JACK="0"
    MONO="1"
    MONO_SET="0"
    JACK_ALSA_PATH="$DEFAULT_JACK_ALSA_PATH"
    ECHO_SINK=""
    LAPTOP_SINK="$DEFAULT_LAPTOP_SINK"
    DRY_RUN="0"
    CALIBRATE="0"
    CAL_PAIRS=""
    CAL_VOLUME=""
    CAL_MIC=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --mode)
                [[ $# -ge 2 ]] || die "--mode requires a value"
                MODE="$2"; shift 2 ;;
            --hp)
                [[ $# -ge 2 ]] || die "--hp requires a value"
                HP_HZ="$2"; HP_SET="1"; shift 2 ;;
            --lp)
                [[ $# -ge 2 ]] || die "--lp requires a value"
                LP_HZ="$2"; shift 2 ;;
            --gain)
                [[ $# -ge 2 ]] || die "--gain requires a value"
                GAIN_DB="$2"; shift 2 ;;
            --delay)
                [[ $# -ge 2 ]] || die "--delay requires a value"
                DELAY_MS="$2"; shift 2 ;;
            --laptop-offset)
                [[ $# -ge 2 ]] || die "--laptop-offset requires a value"
                LAPTOP_OFFSET_MS="$2"; shift 2 ;;
            --sub-offset)
                [[ $# -ge 2 ]] || die "--sub-offset requires a value"
                SUB_OFFSET_MS="$2"; shift 2 ;;
            --auto-sync)
                AUTO_SYNC="1"; AUTO_SYNC_SET="1"; shift ;;
            --no-auto-sync)
                AUTO_SYNC="0"; AUTO_SYNC_SET="1"; shift ;;
            --sync-interval)
                [[ $# -ge 2 ]] || die "--sync-interval requires a value"
                SYNC_INTERVAL="$2"; shift 2 ;;
            --sync-deadband)
                [[ $# -ge 2 ]] || die "--sync-deadband requires a value"
                SYNC_DEADBAND_MS="$2"; shift 2 ;;
            --calibrate)
                CALIBRATE="1"; shift ;;
            --pairs)
                [[ $# -ge 2 ]] || die "--pairs requires a value"
                CAL_PAIRS="$2"; shift 2 ;;
            --pairs=*)
                CAL_PAIRS="${1#*=}"; shift ;;
            --volume)
                [[ $# -ge 2 ]] || die "--volume requires a value"
                CAL_VOLUME="$2"; shift 2 ;;
            --volume=*)
                CAL_VOLUME="${1#*=}"; shift ;;
            --mic)
                [[ $# -ge 2 ]] || die "--mic requires a value"
                CAL_MIC="$2"; shift 2 ;;
            --mic=*)
                CAL_MIC="${1#*=}"; shift ;;
            --invert)
                POLARITY="-1"; shift ;;
            --synth)
                SYNTH="1"; shift ;;
            --sub-eq)
                [[ $# -ge 2 ]] || die "--sub-eq requires a value"
                SUB_EQ_GAINS="$2"; shift 2 ;;
            --woofer-limit)
                [[ $# -ge 2 ]] || die "--woofer-limit requires a value"
                woofer_limit_spec="$2"; shift 2 ;;
            --woofer-limit=*)
                woofer_limit_spec="${1#*=}"; shift ;;
            --woofer-limit-freq)
                [[ $# -ge 2 ]] || die "--woofer-limit-freq requires a value"
                woofer_limit_freq_arg="$2"; shift 2 ;;
            --woofer-limit-freq=*)
                woofer_limit_freq_arg="${1#*=}"; shift ;;
            --jack)
                JACK="1"; shift ;;
            --jack-device)
                [[ $# -ge 2 ]] || die "--jack-device requires a value"
                JACK="1"; JACK_ALSA_PATH="$2"; shift 2 ;;
            --mono)
                MONO="1"; MONO_SET="1"; shift ;;
            --stereo)
                MONO="0"; MONO_SET="1"; shift ;;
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

    if [[ "$JACK" -eq 1 && "$HP_SET" -eq 0 ]]; then
        HP_HZ="25.0"
    fi
    if [[ "$MONO_SET" -eq 0 ]]; then
        if [[ "$JACK" -eq 1 ]]; then
            MONO="0"
        else
            MONO="1"
        fi
    fi
    if [[ "$AUTO_SYNC_SET" -eq 0 ]]; then
        if [[ "$JACK" -eq 1 ]]; then
            AUTO_SYNC="0"
        else
            AUTO_SYNC="1"
        fi
    fi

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
    ms_to_ns "$LAPTOP_OFFSET_MS" >/dev/null || die "Invalid --laptop-offset '$LAPTOP_OFFSET_MS' (must be >= 0 ms)"
    ms_to_ns "$SUB_OFFSET_MS" >/dev/null || die "Invalid --sub-offset '$SUB_OFFSET_MS' (must be >= 0 ms)"
    python3 -c '
import math, sys
iv = float(sys.argv[1]); db = float(sys.argv[2])
if not math.isfinite(iv) or iv <= 0:
    sys.exit(1)
if not math.isfinite(db) or db < 0:
    sys.exit(2)
' "$SYNC_INTERVAL" "$SYNC_DEADBAND_MS" || die "Invalid --sync-interval '$SYNC_INTERVAL' (>0s) or --sync-deadband '$SYNC_DEADBAND_MS' (>=0ms)"
    sub_eq_gains_valid "$SUB_EQ_GAINS" || die "Invalid --sub-eq '$SUB_EQ_GAINS' (expected 7 comma-separated dB values for 20,40,60,80,120,160,200 Hz)"
    if [[ -n "$woofer_limit_spec" ]]; then
        read -r WOOFER_LIMIT_DB WOOFER_LIMIT_HZ < <(parse_woofer_limit_spec "$woofer_limit_spec" "$WOOFER_LIMIT_DB" "$WOOFER_LIMIT_HZ") \
            || die "Invalid --woofer-limit '$woofer_limit_spec'"
    fi
    if [[ -n "$woofer_limit_freq_arg" ]]; then
        local freq_low="${woofer_limit_freq_arg,,}"
        if [[ "$freq_low" == "off" || "$freq_low" == "none" ]]; then
            WOOFER_LIMIT_HZ="0"
        else
            read -r _ WOOFER_LIMIT_HZ < <(parse_woofer_limit_spec "${woofer_limit_freq_arg}Hz" "$WOOFER_LIMIT_DB" "$WOOFER_LIMIT_HZ") \
                || die "Invalid --woofer-limit-freq '$woofer_limit_freq_arg'"
        fi
    fi
    WOOFER_LIMIT_HAS_EXCURSION="$(woofer_lim_enabled_flag "$WOOFER_LIMIT_HZ")"
    if [[ -n "$CAL_PAIRS" ]]; then
        python3 -c 'import sys; p=int(sys.argv[1]); sys.exit(0 if 1 <= p <= 15 else 1)' "$CAL_PAIRS" \
            || die "Invalid --pairs '$CAL_PAIRS' (expected integer 1..15)"
    fi
    if [[ -n "$CAL_VOLUME" ]]; then
        python3 -c 'import math, sys; v=float(sys.argv[1]); sys.exit(0 if math.isfinite(v) and 0.05 <= v <= 1.0 else 1)' "$CAL_VOLUME" \
            || die "Invalid --volume '$CAL_VOLUME' (expected 0.05..1.0)"
    fi
    mkdir -p "$STATE_DIR"

    # Capture current default sink & volume before any card-profile switch
    local cur_default="" vol_line="" saved_vol="" is_muted=0
    if [[ "$DRY_RUN" -eq 0 ]]; then
        have pipewire || die "pipewire binary not found"
        have pw-dump  || die "pw-dump is required"
        have jq       || die "jq is required"
        have wpctl    || die "wpctl is required"
        have pw-cli   || die "pw-cli is required"

        ensure_alsa_clock_priority

        cur_default="$(get_default_sink_name)"
        if [[ -n "$cur_default" && "$cur_default" != "mbp_echo_21" && "$cur_default" != "alsa_output.hw_Audio_0" && "$cur_default" != "spk_split" ]]; then
            printf '%s\n' "$cur_default" >"$PREV_SINK_FILE"
        elif [[ ! -f "$PREV_SINK_FILE" ]]; then
            printf '%s\n' "$LAPTOP_SINK" >"$PREV_SINK_FILE"
        fi

        vol_line="$(wpctl get-volume @DEFAULT_AUDIO_SINK@ 2>/dev/null || true)"
        if [[ -n "$vol_line" ]]; then
            saved_vol="$(awk '{print $2}' <<<"$vol_line")"
            if grep -qi "MUTED" <<<"$vol_line"; then
                is_muted=1
            fi
        fi
    fi

    if [[ "$JACK" -eq 1 ]]; then
        if [[ "$DRY_RUN" -eq 1 ]]; then
            ECHO_SINK="jack_sub_hw"
        else
            local card_id cur_prof speaker_prof laptop_id i hp_id jack_id jack_state
            card_id="$(find_t2_card_id)"
            [[ -n "$card_id" ]] || die "Apple T2 Audio card not found in PipeWire"

            if [[ ! -f "$PREV_PROFILE_FILE" ]]; then
                cur_prof="$(get_card_profile_index "$card_id")"
                if [[ -n "$cur_prof" ]]; then
                    printf '%s:%s\n' "$card_id" "$cur_prof" >"$PREV_PROFILE_FILE"
                fi
            fi

            laptop_id="$(find_node_id "$LAPTOP_SINK")"
            if [[ -z "$laptop_id" ]]; then
                speaker_prof="$(find_speaker_profile_index "$card_id")"
                [[ -n "$speaker_prof" ]] || {
                    restore_card_profile
                    die "Could not find Speaker profile for Apple T2 Audio card ($card_id)"
                }
                wpctl set-profile "$card_id" "$speaker_prof" >/dev/null 2>&1 || {
                    restore_card_profile
                    die "Failed to switch Apple T2 Audio card ($card_id) to Speaker profile ($speaker_prof)"
                }

                for ((i = 0; i < 50; i++)); do
                    laptop_id="$(find_node_id "$LAPTOP_SINK")"
                    hp_id="$(find_node_id "alsa_output.pci-0000_02_00.3.HiFi__Headphones__sink")"
                    if [[ -n "$laptop_id" && -z "$hp_id" ]]; then
                        if [[ ! -r /proc/asound/card0/pcm2p/info ]] || grep -q "subdevices_avail: 1" /proc/asound/card0/pcm2p/info 2>/dev/null; then
                            break
                        fi
                    fi
                    sleep 0.1
                done

                laptop_id="$(find_node_id "$LAPTOP_SINK")"
                if [[ -z "$laptop_id" ]]; then
                    restore_card_profile
                    die "Timed out waiting for laptop sink '$LAPTOP_SINK' after switching to Speaker profile"
                fi
            fi

            destroy_jack_node
            pw-cli create-node adapter "{ factory.name = api.alsa.pcm.sink node.name = jack_sub_hw node.description = \"Headphone Jack Sub ($JACK_ALSA_PATH)\" media.class = \"Audio/Sink\" api.alsa.path = \"$JACK_ALSA_PATH\" audio.channels = 2 audio.position = \"[ FL FR ]\" audio.rate = 48000 node.pause-on-idle = false object.linger = true }" >/dev/null

            jack_id=""
            for ((i = 0; i < 30; i++)); do
                jack_id="$(find_node_id "jack_sub_hw")"
                if [[ -n "$jack_id" ]]; then
                    break
                fi
                sleep 0.1
            done
            jack_state="$(find_node_state "jack_sub_hw")"
            if [[ -z "$jack_id" || "$jack_state" == "error" ]]; then
                destroy_jack_node
                restore_card_profile
                die "Failed to initialize headphone-jack ALSA sink 'jack_sub_hw' on $JACK_ALSA_PATH (state=${jack_state:-missing})"
            fi

            ECHO_SINK="jack_sub_hw"
        fi
    else
        if [[ "$DRY_RUN" -eq 0 ]]; then
            destroy_jack_node
        fi

        if [[ -z "$ECHO_SINK" ]]; then
            if have pw-dump && have jq; then
                ECHO_SINK="$(detect_echo_show_sink || true)"
            fi
            if [[ -z "$ECHO_SINK" ]]; then
                if [[ "$DRY_RUN" -eq 1 ]]; then
                    ECHO_SINK="$DEFAULT_FALLBACK_TARGET"
                else
                    die "Could not find an Echo Show Audio/Sink in PipeWire (is it connected via Bluetooth?). Pass --target <node.name> or --jack."
                fi
            fi
        fi
    fi

    if [[ "$DRY_RUN" -eq 0 ]]; then
        local laptop_id echo_id i
        # The DSP graph is created by a PipeWire drop-in at startup; wait for it
        # to appear (it can lag the user session by a moment after a reboot).
        for ((i = 0; i < 50; i++)); do
            laptop_id="$(find_node_id "$LAPTOP_SINK")"
            [[ -n "$laptop_id" ]] && break
            sleep 0.1
        done
        [[ -n "$laptop_id" ]] || die "Laptop sink '$LAPTOP_SINK' not found in PipeWire (is the DSP graph drop-in installed? run ./apply.sh)"
        echo_id="$(find_node_id "$ECHO_SINK")"
        [[ -n "$echo_id" ]] || die "Subwoofer sink '$ECHO_SINK' not found in PipeWire"
    fi

    generate_config
    if have spa-json-dump; then
        spa-json-dump "$CONF_FILE" >/dev/null || {
            if [[ "$DRY_RUN" -eq 0 && "$JACK" -eq 1 ]]; then
                destroy_jack_node
                restore_card_profile
            fi
            die "Generated PipeWire config failed spa-json-dump validation: $CONF_FILE"
        }
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "Dry run complete (no PipeWire changes made)."
        echo "  Config:     $CONF_FILE"
        echo "  Mode:       $MODE"
        echo "  Band:       $HP_HZ Hz - $LP_HZ Hz (synth=$SYNTH)"
        echo "  Gain:       $GAIN_DB dB (polarity=$POLARITY)"
        echo "  Woofer Lim: $(format_woofer_limit "$WOOFER_LIMIT_DB" "$WOOFER_LIMIT_HZ")"
        echo "  Delay:      $DELAY_MS ms (offsets: laptop=${LAPTOP_OFFSET_MS}ms sub=${SUB_OFFSET_MS}ms)"
        echo "  Laptop:     $LAPTOP_SINK"
        if [[ "$JACK" -eq 1 ]]; then
            echo "  Output:     jack ($JACK_ALSA_PATH -> $ECHO_SINK)"
        else
            echo "  Output:     bluetooth ($ECHO_SINK)"
        fi
        if [[ "$MONO" -eq 1 ]]; then
            echo "  Channels:   mono (50/50 L+R)"
        else
            echo "  Channels:   stereo (L/R)"
        fi
        return 0
    fi

    if is_running; then
        stop_sync_loop
        local old_pid
        old_pid="$(cat "$PID_FILE")"
        kill "$old_pid" 2>/dev/null || true
        sleep 0.3
        rm -f "$PID_FILE"
    else
        stop_sync_loop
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
            if [[ "$JACK" -eq 1 ]]; then
                destroy_jack_node
                restore_card_profile
            fi
            exit 1
        fi
        master_id="$(find_node_id "mbp_echo_21")"
        if [[ -n "$master_id" ]]; then
            break
        fi
        sleep 0.1
    done

    if [[ -z "$master_id" ]]; then
        kill "$new_pid" 2>/dev/null || true
        rm -f "$PID_FILE"
        if [[ "$JACK" -eq 1 ]]; then
            destroy_jack_node
            restore_card_profile
        fi
        die "Timed out waiting for mbp_echo_21 sink to appear (see $LOG_FILE)"
    fi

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
        if [[ "$JACK" -eq 1 ]]; then
            destroy_jack_node
            restore_card_profile
        fi
        exit 1
    fi

    if [[ "$MODE" == "spillover" ]]; then
        local spk_split_id
        spk_split_id="$(find_node_id "spk_split")"
        if [[ -z "$spk_split_id" ]]; then
            kill "$new_pid" 2>/dev/null || true
            rm -f "$PID_FILE"
            if [[ "$JACK" -eq 1 ]]; then
                destroy_jack_node
                restore_card_profile
            fi
            die "spk_split node not found (is the speaker-split drop-in installed?)"
        fi
        local spill_ports
        spill_ports="$(pw-link -o 2>/dev/null || true)"
        if ! grep -qx "effect_output.t2-151-speakers:output_SL" <<<"$spill_ports" \
            || ! grep -qx "effect_output.t2-151-speakers:output_SR" <<<"$spill_ports"; then
            kill "$new_pid" 2>/dev/null || true
            rm -f "$PID_FILE"
            if [[ "$JACK" -eq 1 ]]; then
                destroy_jack_node
                restore_card_profile
            fi
            die "Main DSP graph does not expose output_SL/output_SR (run './apply.sh' to install the 6-channel jack-subwoofer-v2 graph.json)"
        fi
        if ! link_spillover_tap; then
            kill "$new_pid" 2>/dev/null || true
            rm -f "$PID_FILE"
            if [[ "$JACK" -eq 1 ]]; then
                destroy_jack_node
                restore_card_profile
            fi
            die "Failed to link spillover tap (effect_output.t2-151-speakers:output_SL/SR -> echo_show_sub)"
        fi
    fi

    if [[ "$AUTO_SYNC" -eq 1 ]]; then
        start_sync_loop "$new_pid"
        sleep 0.3
    else
        apply_branch_offsets
        local init_lap_id init_delay_ms init_delay_s clamped
        init_lap_id="$(find_node_id "$LAPTOP_SINK")"
        if [[ -n "$init_lap_id" ]]; then
            read -r init_delay_ms init_delay_s clamped < <(python3 -c '
import sys
d = float(sys.argv[1])
if d > 2000.0:
    print(f"2000.0 2.000000 1")
elif d < 0.0:
    print(f"0.0 0.000000 1")
else:
    print(f"{d:.1f} {d/1000.0:.6f} 0")
' "$DELAY_MS")
            if [[ "$clamped" -eq 1 ]]; then
                echo "warn: clamping top_delayW/T from ${DELAY_MS} ms to ${init_delay_ms} ms (graph.json max-delay=2.0s)" >&2
            fi
            if [[ "$init_delay_s" != "0.000000" ]]; then
                pw-cli set-param "$init_lap_id" Props "{ params = [ \"top_delayW_L:Delay (s)\" $init_delay_s \"top_delayW_R:Delay (s)\" $init_delay_s \"top_delayT_L:Delay (s)\" $init_delay_s \"top_delayT_R:Delay (s)\" $init_delay_s ] }" >/dev/null || true
            else
                pw-cli set-param "$init_lap_id" Props "{ params = [ \"top_delayW_L:Delay (s)\" 0.000000 \"top_delayW_R:Delay (s)\" 0.000000 \"top_delayT_L:Delay (s)\" 0.000000 \"top_delayT_R:Delay (s)\" 0.000000 ] }" >/dev/null 2>&1 || true
            fi
        fi
    fi

    local laptop_id echo_id
    laptop_id="$(find_node_id "$LAPTOP_SINK")"
    echo_id="$(find_node_id "$ECHO_SINK")"

    # Keep internal branches and downstream physical/DSP sinks at unity so mbp_echo_21 owns master volume
    wpctl set-mute "$top_node_id" 0 >/dev/null 2>&1 || true
    wpctl set-volume "$top_node_id" 1.0 >/dev/null 2>&1 || true
    wpctl set-mute "$sub_node_id" 0 >/dev/null 2>&1 || true
    wpctl set-volume "$sub_node_id" 1.0 >/dev/null 2>&1 || true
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

    echo "2.1 subwoofer active (PID $new_pid, default sink ID $master_id: mbp_echo_21)"
    echo "  Mode:       $MODE | Band: $HP_HZ-$LP_HZ Hz | Synth: $SYNTH"
    if [[ "$AUTO_SYNC" -eq 1 ]]; then
        echo "  Gain:       $GAIN_DB dB (polarity=$POLARITY) | Delay: auto-sync managed"
    else
        echo "  Gain:       $GAIN_DB dB (polarity=$POLARITY) | Laptop delay: $DELAY_MS ms"
    fi
    echo "  Offsets:    laptop=${LAPTOP_OFFSET_MS} ms | sub=${SUB_OFFSET_MS} ms (ProcessLatency)"
    echo "  Sub EQ:     ${SUB_EQ_GAINS:-0,0,0,0,0,0,0} dB (20/40/60/80/120/160/200 Hz)"
    echo "  Woofer Lim: $(format_woofer_limit "${WOOFER_LIMIT_DB:--1.0}" "${WOOFER_LIMIT_HZ:-0}")"
    if [[ "$AUTO_SYNC" -eq 1 ]]; then
        echo "  Auto-Sync:  loop (PID $(cat "$SYNC_PID_FILE" 2>/dev/null || echo '?'), interval=${SYNC_INTERVAL}s, deadband=${SYNC_DEADBAND_MS}ms)"
    else
        echo "  Auto-Sync:  pipewire combine.latency-compensate"
    fi
    echo "  Laptop:     $LAPTOP_SINK"
    if [[ "$JACK" -eq 1 ]]; then
        echo "  Output:     jack ($JACK_ALSA_PATH -> $ECHO_SINK)"
    else
        echo "  Output:     bluetooth ($ECHO_SINK)"
    fi
    if [[ "$MONO" -eq 1 ]]; then
        echo "  Channels:   mono (50/50 L+R)"
    else
        echo "  Channels:   stereo (L/R)"
    fi
    echo ""
    print_latency_once || true
    if [[ "$CALIBRATE" -eq 1 ]]; then
        echo ""
        sleep 0.3
        local cal_args=()
        [[ -n "$CAL_PAIRS" ]] && cal_args+=(--pairs "$CAL_PAIRS")
        [[ -n "$CAL_VOLUME" ]] && cal_args+=(--volume "$CAL_VOLUME")
        [[ -n "$CAL_MIC" ]] && cal_args+=(--mic "$CAL_MIC")
        cmd_calibrate "${cal_args[@]}"
    fi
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
        echo "  Delay:      $DELAY_MS ms (offsets: laptop=${LAPTOP_OFFSET_MS:-0.0}ms sub=${SUB_OFFSET_MS:-0.0}ms)"
        echo "  Sub EQ:     ${SUB_EQ_GAINS:-0,0,0,0,0,0,0} dB (20/40/60/80/120/160/200 Hz)"
        echo "  Woofer Lim: $(format_woofer_limit "${WOOFER_LIMIT_DB:--1.0}" "${WOOFER_LIMIT_HZ:-0}")"
        echo "  Laptop:     $LAPTOP_SINK"
        if [[ "${JACK:-0}" -eq 1 ]]; then
            echo "  Output:     jack (${JACK_ALSA_PATH:-$DEFAULT_JACK_ALSA_PATH})"
        else
            echo "  Output:     bluetooth ($ECHO_SINK)"
        fi
        if [[ "${MONO:-1}" -eq 1 ]]; then
            echo "  Channels:   mono (50/50 L+R)"
        else
            echo "  Channels:   stereo (L/R)"
        fi
        if [[ "${AUTO_SYNC:-0}" -eq 1 ]]; then
            if is_sync_running; then
                echo "  Auto-Sync:  loop RUNNING (PID $(cat "$SYNC_PID_FILE"), interval=${SYNC_INTERVAL:-1.0}s, deadband=${SYNC_DEADBAND_MS:-2.0}ms)"
            else
                echo "  Auto-Sync:  loop STOPPED (interval=${SYNC_INTERVAL:-1.0}s, deadband=${SYNC_DEADBAND_MS:-2.0}ms)"
            fi
        else
            echo "  Auto-Sync:  pipewire combine.latency-compensate"
        fi
    fi

    if have pw-dump && have jq; then
        local m_id t_id s_id j_id def_sink
        m_id="$(find_node_id "mbp_echo_21")"
        t_id="$(find_node_id "mbp_top_echo")"
        s_id="$(find_node_id "echo_show_sub")"
        j_id="$(find_node_id "jack_sub_hw")"
        def_sink="$(get_default_sink_name)"
        if [[ -n "$j_id" ]]; then
            echo "  Nodes:      mbp_echo_21=${m_id:-none} mbp_top_echo=${t_id:-none} echo_show_sub=${s_id:-none} jack_sub_hw=${j_id}"
        else
            echo "  Nodes:      mbp_echo_21=${m_id:-none} mbp_top_echo=${t_id:-none} echo_show_sub=${s_id:-none}"
        fi
        echo "  Default:    ${def_sink:-unknown}"
    fi
}

cmd_gain() {
    [[ $# -ge 1 ]] || die "Usage: $0 gain <dB>"
    is_running || die "Echo Show 2.1 pipeline is not running"
    load_state
    GAIN_DB="$1"

    local sub_id gain_pos gain_neg gain_lin
    sub_id="$(find_node_id "echo_show_sub")"
    [[ -n "$sub_id" ]] || die "echo_show_sub node not found"
    read -r gain_pos gain_neg < <(polarity_gains "$GAIN_DB" "$POLARITY")
    gain_lin="$(db_to_lin "$GAIN_DB")"

    pw-cli set-param "$sub_id" Props "{ params = [ \"sub_gainL:Gain 1\" $gain_pos \"sub_gainL:Gain 2\" $gain_neg \"sub_gainR:Gain 1\" $gain_pos \"sub_gainR:Gain 2\" $gain_neg ] }" >/dev/null
    save_state
    echo "Updated Echo Show gain to $GAIN_DB dB (linear=$gain_lin, polarity=$POLARITY)"
}

cmd_sub_eq() {
    [[ $# -ge 1 ]] || die "Usage: $0 sub-eq <g20,g40,g60,g80,g120,g160,g200> (dB)"
    is_running || die "Echo Show 2.1 pipeline is not running"
    load_state
    sub_eq_gains_valid "$1" || die "Invalid sub-eq '$1' (expected 7 comma-separated dB values for 20,40,60,80,120,160,200 Hz)"
    SUB_EQ_GAINS="$1"

    local sub_id params
    sub_id="$(find_node_id "echo_show_sub")"
    [[ -n "$sub_id" ]] || die "echo_show_sub node not found"
    params="$(sub_eq_params "$SUB_EQ_GAINS")"
    pw-cli set-param "$sub_id" Props "{ params = [ $params ] }" >/dev/null
    save_state
    echo "Updated sub EQ (dB): 20/40/60/80/120/160/200 Hz = $SUB_EQ_GAINS"
}

cmd_woofer_limit() {
    [[ $# -ge 1 ]] || die "Usage: $0 woofer-limit <dB|Hz|<dB>@<Hz>|off>"
    is_running || die "Echo Show 2.1 pipeline is not running"
    load_state

    local spec="$1"
    if [[ $# -ge 2 ]]; then
        spec="${1}@${2}"
    fi

    local cur_db="${WOOFER_LIMIT_DB:--1.0}"
    local cur_hz="${WOOFER_LIMIT_HZ:-0}"
    local has_exc="${WOOFER_LIMIT_HAS_EXCURSION:-0}"
    local new_db new_hz
    read -r new_db new_hz < <(parse_woofer_limit_spec "$spec" "$cur_db" "$cur_hz") \
        || die "Invalid woofer-limit spec '$spec'"

    local sub_id lim_db_f lim_al_lin lim_scp new_exc
    sub_id="$(find_node_id "echo_show_sub")"
    [[ -n "$sub_id" ]] || die "echo_show_sub node not found"
    lim_db_f="$(fmt_float "$new_db")"
    new_exc="$(woofer_lim_enabled_flag "$new_hz")"

    pw-cli set-param "$sub_id" Props "{ params = [ \"sub_lim:limit\" $lim_db_f ] }" >/dev/null
    WOOFER_LIMIT_DB="$new_db"

    if [[ "$has_exc" -eq 1 ]]; then
        if [[ "$new_exc" -eq 1 ]]; then
            lim_al_lin="$(db_to_lin "$new_db")"
            lim_scp="$(woofer_lim_scp "$new_hz")"
            pw-cli set-param "$sub_id" Props "{ params = [ \"woofer_lim:enabled\" 1 \"woofer_lim:al\" $lim_al_lin \"woofer_lim:scp\" $lim_scp ] }" >/dev/null
        else
            pw-cli set-param "$sub_id" Props "{ params = [ \"woofer_lim:enabled\" 0 ] }" >/dev/null
        fi
        WOOFER_LIMIT_HZ="$new_hz"
        save_state
        echo "Updated woofer limit: $(format_woofer_limit "$WOOFER_LIMIT_DB" "$WOOFER_LIMIT_HZ")"
    else
        save_state
        if [[ "$new_exc" -eq 1 ]]; then
            die "Excursion limiter node was not enabled at startup; restart with '--woofer-limit $spec' to enable frequency-dependent excursion limiting."
        fi
        echo "Updated woofer limit: $(format_woofer_limit "$WOOFER_LIMIT_DB" "$WOOFER_LIMIT_HZ")"
    fi
}

cmd_delay() {
    [[ $# -ge 1 ]] || die "Usage: $0 delay <ms>"
    is_running || die "Echo Show 2.1 pipeline is not running"
    load_state
    if [[ "${AUTO_SYNC:-0}" -eq 1 ]]; then
        die "Auto-sync loop is actively managing delay. Use '$0 offset-sub <ms>' or '$0 offset-laptop <ms>' to trim sync while preserving A/V lip-sync, or restart with --no-auto-sync for manual delay."
    fi
    local max_ms="${MAX_DELAY_MS:-10000}"
    max_ms="$(python3 -c 'import sys; print(f"{min(float(sys.argv[1]), 2000.0):.0f}")' "$max_ms")"
    if ! python3 -c '
import math, sys
d = float(sys.argv[1])
m = float(sys.argv[2])
if not math.isfinite(d) or d < 0 or d > m:
    sys.exit(1)
' "$1" "$max_ms"; then
        die "Delay '$1' ms is out of range (0..${max_ms} ms for graph.json max-delay=2.0s)."
    fi
    DELAY_MS="$1"

    local top_id delay_s
    top_id="$(find_node_id "$LAPTOP_SINK")"
    [[ -n "$top_id" ]] || die "Laptop sink '$LAPTOP_SINK' node not found"
    delay_s="$(ms_to_sec "$DELAY_MS")"

    pw-cli set-param "$top_id" Props "{ params = [ \"top_delayW_L:Delay (s)\" $delay_s \"top_delayW_R:Delay (s)\" $delay_s \"top_delayT_L:Delay (s)\" $delay_s \"top_delayT_R:Delay (s)\" $delay_s ] }" >/dev/null
    save_state
    echo "Updated laptop sync delay to $DELAY_MS ms (${delay_s}s)"
}

is_sync_running() {
    if [[ -f "$SYNC_PID_FILE" ]]; then
        local spid
        spid="$(cat "$SYNC_PID_FILE" 2>/dev/null || true)"
        if [[ -n "$spid" ]] && kill -0 "$spid" 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

stop_sync_loop() {
    if [[ -f "$SYNC_PID_FILE" ]]; then
        local spid
        spid="$(cat "$SYNC_PID_FILE" 2>/dev/null || true)"
        if [[ -n "$spid" ]] && kill -0 "$spid" 2>/dev/null; then
            kill "$spid" 2>/dev/null || true
            local waited=0
            while kill -0 "$spid" 2>/dev/null && [[ "$waited" -lt 10 ]]; do
                sleep 0.1
                waited=$((waited + 1))
            done
            if kill -0 "$spid" 2>/dev/null; then
                kill -9 "$spid" 2>/dev/null || true
            fi
        fi
        rm -f "$SYNC_PID_FILE"
    fi
    rm -f "$SYNC_LIVE_FILE"
}

start_sync_loop() {
    local pw_pid="$1"
    stop_sync_loop
    : >"$SYNC_LOG_FILE"
    nohup python3 -u -c '
import json, os, shlex, signal, subprocess, sys, time

pw_pid = int(sys.argv[1])
state_path, live_path, log_path = sys.argv[2:5]
running = True

def handle_term(_sig, _frame):
    global running
    running = False

signal.signal(signal.SIGTERM, handle_term)
signal.signal(signal.SIGINT, handle_term)

def read_state(path):
    st = {}
    try:
        with open(path, "r", encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                parts = shlex.split(v)
                st[k.strip()] = parts[0] if parts else ""
    except Exception:
        pass
    return st

def pw_dump():
    try:
        p = subprocess.run(["pw-dump"], capture_output=True, text=True, timeout=3)
        if p.returncode != 0 or not p.stdout:
            return None
        return json.loads(p.stdout)
    except Exception:
        return None

def set_param(node_id, param, spec):
    subprocess.run(
        ["pw-cli", "set-param", str(node_id), param, spec],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=3,
    )

def input_lat_ms(node, quantum, rate):
    if not node:
        return None
    params = (node.get("info") or {}).get("params") or {}
    for entry in params.get("Latency") or []:
        if entry.get("direction") == "Input":
            q_min = float(entry.get("minQuantum", 0.0))
            q_max = float(entry.get("maxQuantum", 0.0))
            r_min = float(entry.get("minRate", 0.0))
            r_max = float(entry.get("maxRate", 0.0))
            n_min = float(entry.get("minNs", 0.0))
            n_max = float(entry.get("maxNs", 0.0))
            lo = (q_min * quantum / rate + r_min / rate) * 1000.0 + n_min / 1e6
            hi = (q_max * quantum / rate + r_max / rate) * 1000.0 + n_max / 1e6
            return 0.5 * (lo + hi)
    return None

def write_live(lap_raw, sub_raw, lap_total, sub_total, top_d, sub_d, av_ms):
    ts = time.strftime("%H:%M:%S")
    tmp = live_path + ".tmp"
    content = (
        f"SYNC_LAP_RAW_MS={lap_raw:.2f}\n"
        f"SYNC_SUB_RAW_MS={sub_raw:.2f}\n"
        f"SYNC_LAP_TOTAL_MS={lap_total:.2f}\n"
        f"SYNC_SUB_TOTAL_MS={sub_total:.2f}\n"
        f"SYNC_TOP_DELAY_MS={top_d:.2f}\n"
        f"SYNC_SUB_DELAY_MS={sub_d:.2f}\n"
        f"SYNC_AV_MS={av_ms:.2f}\n"
        f"SYNC_UPDATED_AT={ts}\n"
    )
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(content)
    os.replace(tmp, live_path)
    with open(log_path, "a", encoding="utf-8") as f:
        f.write(
            f"[{ts}] lap_raw={lap_raw:.1f}ms sub_raw={sub_raw:.1f}ms "
            f"lap_tot={lap_total:.1f}ms sub_tot={sub_total:.1f}ms "
            f"top_delay={top_d:.1f}ms sub_delay={sub_d:.1f}ms av_sync={av_ms:.1f}ms\n"
        )

first_apply = True
last_top = 0.0
last_sub = 0.0
last_lap_off = 0.0
last_sub_off = 0.0

while running:
    try:
        os.kill(pw_pid, 0)
    except ProcessLookupError:
        break
    except PermissionError:
        pass

    st = read_state(state_path)
    laptop_sink = st.get("LAPTOP_SINK", "audio_effect.t2-151-speakers")
    echo_sink = st.get("ECHO_SINK", "")
    lap_off = float(st.get("LAPTOP_OFFSET_MS", "0.0") or 0.0)
    sub_off = float(st.get("SUB_OFFSET_MS", "0.0") or 0.0)
    max_delay_ms = float(st.get("MAX_DELAY_MS", "10000") or 10000.0)
    interval = max(0.1, float(st.get("SYNC_INTERVAL", "1.0") or 1.0))
    deadband = max(0.0, float(st.get("SYNC_DEADBAND_MS", "2.0") or 2.0))

    objs = pw_dump()
    if objs:
        rate = 48000
        quantum = 1024
        for o in objs:
            if o.get("type") == "PipeWire:Interface:Metadata" and (o.get("props") or {}).get("metadata.name") == "settings":
                for m in o.get("metadata") or []:
                    k = m.get("key")
                    v = m.get("value")
                    if k == "clock.rate":
                        try:
                            rate = int(v)
                        except Exception:
                            pass
                    elif k == "clock.quantum":
                        try:
                            quantum = int(v)
                        except Exception:
                            pass

        nodes = {}
        for o in objs:
            if o.get("type") == "PipeWire:Interface:Node":
                info = o.get("info") or {}
                name = (info.get("props") or {}).get("node.name")
                if name:
                    nodes[name] = o

        lap_node = nodes.get(laptop_sink)
        sub_node = nodes.get(echo_sink) if echo_sink else None
        top_br = nodes.get("mbp_top_echo")
        sub_br = nodes.get("echo_show_sub")
        mode = st.get("MODE", "crossover")

        if top_br and sub_br and lap_node and sub_node:
            lap_raw = input_lat_ms(lap_node, quantum, rate)
            sub_raw = input_lat_ms(sub_node, quantum, rate)
            if lap_raw is not None and sub_raw is not None:
                # Skip Bluetooth cold-start 0 ms readings before A2DP delay reporting settles
                if echo_sink.startswith("bluez_output.") and sub_raw < 1.0:
                    pass
                else:
                    # echo_show_sub terminates in sub_lim (fastLookaheadLimiter = 5.0 ms lookahead),
                    # plus woofer_lim (sc_compressor_stereo, sla = 5.0 ms lookahead) when excursion limiting
                    # was enabled at startup. In spillover mode the sub is fed by the main graph
                    # spillover tap, so the sub path also includes main graph latency up to that tap
                    # (lap_raw - 5 ms of wlim/tlim lookahead), making sub_lv2_ms = lap_raw (+ extra).
                    extra_lim_ms = 5.0 if st.get("WOOFER_LIMIT_HAS_EXCURSION", "0") == "1" else 0.0
                    sub_lim_samples = int(round((0.005 + extra_lim_ms / 1000.0) * rate))
                    top_lv2_ms = 0.0
                    sub_lv2_ms = (5.0 + extra_lim_ms) if mode == "crossover" else (lap_raw + extra_lim_ms)
                    lap_total = lap_raw + top_lv2_ms + lap_off
                    sub_total = sub_raw + sub_lv2_ms + sub_off
                    diff = sub_total - lap_total
                    target_top = max(0.0, min(max_delay_ms, 2000.0, diff))
                    target_sub = max(0.0, min(max_delay_ms, -diff))
                    top_proc_samples = int(round((lap_off + target_top) / 1000.0 * rate))
                    sub_proc_samples = sub_lim_samples + int(round(target_sub / 1000.0 * rate))
                    sub_off_ns = int(round(sub_off * 1_000_000.0))

                    if (
                        first_apply
                        or abs(target_top - last_top) >= deadband
                        or abs(target_sub - last_sub) >= deadband
                        or abs(lap_off - last_lap_off) >= 0.05
                        or abs(sub_off - last_sub_off) >= 0.05
                    ):
                        s_top = f"{target_top / 1000.0:.6f}"
                        s_sub = f"{target_sub / 1000.0:.6f}"
                        top_id = top_br["id"]
                        sub_id = sub_br["id"]
                        lap_id = lap_node["id"]
                        set_param(lap_id, "Props", f"{{ params = [ \"top_delayW_L:Delay (s)\" {s_top} \"top_delayW_R:Delay (s)\" {s_top} \"top_delayT_L:Delay (s)\" {s_top} \"top_delayT_R:Delay (s)\" {s_top} ] }}")
                        set_param(sub_id, "Props", f"{{ params = [ \"sub_delayL:Delay (s)\" {s_sub} \"sub_delayR:Delay (s)\" {s_sub} ] }}")
                        set_param(top_id, "ProcessLatency", f"{{ rate = {top_proc_samples} ns = 0 }}")
                        set_param(sub_id, "ProcessLatency", f"{{ rate = {sub_proc_samples} ns = {sub_off_ns} }}")

                        av_ms = max(lap_total, sub_total)
                        write_live(lap_raw, sub_raw, lap_total, sub_total, target_top, target_sub, av_ms)

                        first_apply = False
                        last_top = target_top
                        last_sub = target_sub
                        last_lap_off = lap_off
                        last_sub_off = sub_off

    end_t = time.monotonic() + interval
    while running and time.monotonic() < end_t:
        time.sleep(min(0.1, max(0.0, end_t - time.monotonic())))
' "$pw_pid" "$STATE_FILE" "$SYNC_LIVE_FILE" "$SYNC_LOG_FILE" >/dev/null 2>&1 &
    printf '%s\n' "$!" >"$SYNC_PID_FILE"
}

apply_branch_offsets() {
    local laptop_ns sub_ns top_id sub_id
    laptop_ns="$(ms_to_ns "${LAPTOP_OFFSET_MS:-0.0}")" || die "Invalid LAPTOP_OFFSET_MS '${LAPTOP_OFFSET_MS:-}'"
    sub_ns="$(ms_to_ns "${SUB_OFFSET_MS:-0.0}")" || die "Invalid SUB_OFFSET_MS '${SUB_OFFSET_MS:-}'"

    top_id="$(find_node_id "mbp_top_echo")"
    sub_id="$(find_node_id "echo_show_sub")"
    if [[ -n "$top_id" ]]; then
        pw-cli set-param "$top_id" ProcessLatency "{ ns = $laptop_ns }" >/dev/null
    fi
    if [[ -n "$sub_id" ]]; then
        pw-cli set-param "$sub_id" ProcessLatency "{ ns = $sub_ns }" >/dev/null
    fi
}

print_latency_once() {
    pw-dump 2>/dev/null | python3 -c '
import json, sys

laptop_name, sub_name, lap_off_s, sub_off_s, delay_s, auto_sync_s, mode, has_exc_s = sys.argv[1:9]
lap_off_cfg = float(lap_off_s or 0.0)
sub_off_cfg = float(sub_off_s or 0.0)
manual_delay = float(delay_s or 0.0)
auto_sync = (auto_sync_s == "1")
extra_lim_ms = 5.0 if has_exc_s == "1" else 0.0

try:
    objs = json.load(sys.stdin)
except Exception as exc:
    print(f"Error parsing pw-dump output: {exc}", file=sys.stderr)
    sys.exit(1)

rate = 48000
quantum = 1024
for o in objs:
    if o.get("type") == "PipeWire:Interface:Metadata" and (o.get("props") or {}).get("metadata.name") == "settings":
        for m in o.get("metadata") or []:
            k = m.get("key")
            v = m.get("value")
            if k == "clock.rate":
                try:
                    rate = int(v)
                except Exception:
                    pass
            elif k == "clock.quantum":
                try:
                    quantum = int(v)
                except Exception:
                    pass

nodes = {}
for o in objs:
    if o.get("type") == "PipeWire:Interface:Node":
        info = o.get("info") or {}
        name = (info.get("props") or {}).get("node.name")
        if name:
            nodes[name] = o

def lat_ms(node, direction="Input"):
    if not node:
        return (None, None)
    params = (node.get("info") or {}).get("params") or {}
    for entry in params.get("Latency") or []:
        if entry.get("direction") == direction:
            q_min = float(entry.get("minQuantum", 0.0))
            q_max = float(entry.get("maxQuantum", 0.0))
            r_min = float(entry.get("minRate", 0.0))
            r_max = float(entry.get("maxRate", 0.0))
            n_min = float(entry.get("minNs", 0.0))
            n_max = float(entry.get("maxNs", 0.0))
            lo = (q_min * quantum / rate + r_min / rate) * 1000.0 + n_min / 1e6
            hi = (q_max * quantum / rate + r_max / rate) * 1000.0 + n_max / 1e6
            return (lo, hi)
    return (None, None)

def proc_ms(node):
    if not node:
        return 0.0
    params = (node.get("info") or {}).get("params") or {}
    plist = params.get("ProcessLatency") or []
    if not plist:
        return 0.0
    e = plist[0]
    q = float(e.get("quantum", 0.0))
    r = float(e.get("rate", 0.0))
    n = float(e.get("ns", 0.0))
    return (q * quantum / rate + r / rate) * 1000.0 + n / 1e6

def fmt_range(pair):
    lo, hi = pair
    if lo is None:
        return "n/a"
    if abs(hi - lo) < 0.05:
        return f"{hi:.1f} ms"
    return f"{lo:.1f}-{hi:.1f} ms"

def node_state(node):
    if not node:
        return "missing"
    return (node.get("info") or {}).get("state", "unknown")

q_ms = (quantum / rate) * 1000.0
print(f"Clock: {quantum} / {rate} Hz ({q_ms:.1f} ms/quantum)")

lap_node = nodes.get(laptop_name)
top_br = nodes.get("mbp_top_echo")
sub_node = nodes.get(sub_name) if sub_name else None
sub_br = nodes.get("echo_show_sub")
comb_node = nodes.get("mbp_echo_21")

lap_raw = lat_ms(lap_node, "Input")
top_tot = lat_ms(top_br, "Input")
top_off = proc_ms(top_br) if top_br else lap_off_cfg

sub_raw = lat_ms(sub_node, "Input")
sub_tot = lat_ms(sub_br, "Input")
sub_off = proc_ms(sub_br) if sub_br else sub_off_cfg

print(f"Laptop ({laptop_name}):")
print(f"  Endpoint:   state={node_state(lap_node)}  raw_reported={fmt_range(lap_raw)}")
if top_br:
    print(f"  Branch:     mbp_top_echo  state={node_state(top_br)}  offset={top_off:.1f} ms  total={fmt_range(top_tot)}")
else:
    print(f"  Branch:     mbp_top_echo  not running  (configured offset={lap_off_cfg:.1f} ms)")
if manual_delay > 0.0 and not auto_sync:
    print(f"  Note:       manual top_delay={manual_delay:.1f} ms (unreported by builtin delay)")

if lap_off_cfg < 1.0:
    try:
        with open("/usr/share/t2-linux-audio/15_1/graph.json", "r", encoding="utf-8") as gf:
            g = json.load(gf)
        for nd in (g.get("filter.graph") or {}).get("nodes") or []:
            if nd.get("label") == "convolver":
                cfg = nd.get("config") or {}
                fns = cfg.get("filename") or []
                if isinstance(fns, str):
                    fns = [fns]
                if any(("woofers-48k.wav" in f or "tweeters-48k.wav" in f) and "baked-" not in f for f in fns) and "latency" not in cfg:
                    print("  Hint:       installed graph.json uses unbaked FIRs (~85.3 ms unreported peak delay); try \x27offset-laptop 85\x27 or \x27./apply.sh --bake\x27")
                    break
    except Exception:
        pass

if sub_name:
    print(f"Sub ({sub_name}):")
    print(f"  Endpoint:   state={node_state(sub_node)}  raw_reported={fmt_range(sub_raw)}")
    if sub_name.startswith("bluez_output."):
        import re, subprocess
        m = re.match(r"bluez_output\.([0-9A-Fa-f_]{17})\.", sub_name)
        if m:
            mac = m.group(1).upper()
            try:
                tree = subprocess.run(
                    ["busctl", "tree", "org.bluez"],
                    capture_output=True, text=True, timeout=1.0
                ).stdout
                seps = sorted(set(re.findall(rf"/org/bluez/hci\d+/dev_{mac}/sep\d+", tree)))
                dr_vals = []
                for sep in seps:
                    p = subprocess.run(
                        ["busctl", "get-property", "org.bluez", sep, "org.bluez.MediaEndpoint1", "DelayReporting"],
                        capture_output=True, text=True, timeout=1.0
                    )
                    out = (p.stdout or "").strip()
                    if p.returncode == 0 and out.startswith("b "):
                        dr_vals.append(out.split()[1] == "true")
                if dr_vals:
                    if any(dr_vals):
                        print("  AVDTP Delay: supported (DelayReporting=true)")
                    else:
                        print("  AVDTP Delay: unsupported (DelayReporting=false; static host estimate — run \x27./echo-show-bass.sh calibrate\x27)")
            except Exception:
                pass
else:
    print("Sub (none detected):")
    print("  Endpoint:   not connected")
if sub_br:
    print(f"  Branch:     echo_show_sub  state={node_state(sub_br)}  offset={sub_off:.1f} ms  total={fmt_range(sub_tot)}")
else:
    print(f"  Branch:     echo_show_sub  not running  (configured offset={sub_off_cfg:.1f} ms)")

sub_lv2_ms = (5.0 + extra_lim_ms) if mode == "crossover" else ((lap_raw[1] if lap_raw[1] is not None else 0.0) + extra_lim_ms)
eff_top = (lap_raw[1] + (top_tot[1] if (top_br and top_tot[1] is not None) else 0.0) + lap_off_cfg) if lap_raw[1] is not None else None
eff_sub = (sub_raw[1] + sub_lv2_ms + sub_off_cfg) if sub_raw[1] is not None else None

if auto_sync:
    print("Auto-Sync (continuous loop, combine.latency-compensate=false):")
    if lap_raw[1] is not None and sub_raw[1] is not None:
        if sub_name.startswith("bluez_output.") and sub_raw[1] < 1.0:
            print("  Waiting:    Bluetooth sink reports 0.0 ms until A2DP playback starts")
        else:
            l_tot = lap_raw[1] + lap_off_cfg
            s_tot = sub_raw[1] + sub_lv2_ms + sub_off_cfg
            diff_ms = s_tot - l_tot
            if abs(diff_ms) < 0.05:
                print(f"  In sync:    laptop={l_tot:.1f} ms  sub={s_tot:.1f} ms  (0.0 ms delay)")
            elif diff_ms > 0:
                print(f"  Target:     laptop={l_tot:.1f} ms  sub={s_tot:.1f} ms  -> loop delays laptop by {diff_ms:.1f} ms")
            else:
                print(f"  Target:     laptop={l_tot:.1f} ms  sub={s_tot:.1f} ms  -> loop delays sub by {-diff_ms:.1f} ms")
    else:
        print("  Unavailable (waiting for both endpoints to report latency)")
else:
    print("Auto-Sync (combine.latency-compensate):")
    if eff_top is not None and eff_sub is not None:
        diff_ms = eff_top - eff_sub
        comp_ms = abs(diff_ms)
        comp_samp = int(round(comp_ms / 1000.0 * rate))
        if comp_ms < 0.05:
            print("  In sync:    0.0 ms (0 samples) compensation needed")
        elif diff_ms > 0:
            print(f"  Faster:     sub  -> PipeWire delays sub by {comp_ms:.1f} ms ({comp_samp} samples @ {rate} Hz)")
        else:
            print(f"  Faster:     laptop -> PipeWire delays laptop by {comp_ms:.1f} ms ({comp_samp} samples @ {rate} Hz)")
    else:
        print("  Unavailable (waiting for both endpoints to report latency)")

comb_state = node_state(comb_node)
comb_lat = lat_ms(comb_node, "Input")
print("Video Player Lip-Sync (mbp_echo_21):")
if not comb_node:
    print("  not running")
else:
    print(f"  state={comb_state}  reported_upstream={fmt_range(comb_lat)}")
    if comb_state != "running":
        print("  Note: PipeWire updates upstream lip-sync latency once an audio/video stream plays")
' "${LAPTOP_SINK:-$DEFAULT_LAPTOP_SINK}" "${ECHO_SINK:-}" "${LAPTOP_OFFSET_MS:-0.0}" "${SUB_OFFSET_MS:-0.0}" "${DELAY_MS:-0.0}" "${AUTO_SYNC:-0}" "${MODE:-crossover}" "${WOOFER_LIMIT_HAS_EXCURSION:-0}"
    if [[ "${AUTO_SYNC:-0}" -eq 1 ]]; then
        if is_sync_running; then
            echo "Sync Loop:  RUNNING (PID $(cat "$SYNC_PID_FILE"), interval=${SYNC_INTERVAL:-1.0}s, deadband=${SYNC_DEADBAND_MS:-2.0}ms)"
        else
            echo "Sync Loop:  STOPPED (interval=${SYNC_INTERVAL:-1.0}s, deadband=${SYNC_DEADBAND_MS:-2.0}ms)"
        fi
        if [[ -f "$SYNC_LIVE_FILE" ]]; then
            # shellcheck disable=SC1090
            source "$SYNC_LIVE_FILE"
            echo "  Applied:  top_delay=${SYNC_TOP_DELAY_MS:-0} ms  sub_delay=${SYNC_SUB_DELAY_MS:-0} ms  av_sync=${SYNC_AV_MS:-0} ms  (at ${SYNC_UPDATED_AT:-?})"
        fi
    fi
}

cmd_latency() {
    local watch=0 interval="0.5"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --watch|-w)
                watch=1
                if [[ $# -ge 2 && "$2" != -* ]]; then
                    interval="$2"
                    shift 2
                else
                    shift
                fi
                ;;
            -h|--help)
                usage; exit 0 ;;
            *)
                die "Unknown option for latency: $1" ;;
        esac
    done

    have pw-dump || die "pw-dump is required"
    have python3 || die "python3 is required"

    if [[ "$watch" -eq 1 ]]; then
        python3 -c '
import math, sys
v = float(sys.argv[1])
if not math.isfinite(v) or v <= 0:
    sys.exit(1)
' "$interval" || die "Invalid watch interval '$interval' (must be > 0 seconds)"
    fi

    if [[ -f "$STATE_FILE" ]]; then
        load_state
    else
        LAPTOP_SINK="$DEFAULT_LAPTOP_SINK"
        ECHO_SINK=""
        LAPTOP_OFFSET_MS="0.0"
        SUB_OFFSET_MS="0.0"
        DELAY_MS="0.0"
    fi

    if [[ -z "${ECHO_SINK:-}" ]] && have jq; then
        ECHO_SINK="$(detect_echo_show_sink || true)"
    fi

    if [[ "$watch" -eq 0 ]]; then
        print_latency_once
        return 0
    fi

    while true; do
        if [[ -t 1 ]]; then
            printf '\033[H\033[2J'
        fi
        printf '=== %s (refresh %ss, Ctrl-C to stop) ===\n' "$(date +%H:%M:%S)" "$interval"
        print_latency_once
        sleep "$interval"
    done
}

cmd_offset_laptop() {
    [[ $# -ge 1 ]] || die "Usage: $0 offset-laptop <ms>"
    ms_to_ns "$1" >/dev/null || die "Invalid offset '$1' (must be >= 0 ms)"
    is_running || die "Echo Show 2.1 pipeline is not running"
    load_state
    LAPTOP_OFFSET_MS="$1"
    save_state

    if [[ "${AUTO_SYNC:-0}" -eq 1 ]]; then
        local wait_s
        wait_s="$(python3 -c 'import sys; print(f"{min(1.5, float(sys.argv[1]) + 0.3):.2f}")' "${SYNC_INTERVAL:-1.0}")"
        echo "Updated laptop offset to $LAPTOP_OFFSET_MS ms (sync loop recomputing)"
        sleep "$wait_s"
    else
        local top_id laptop_ns
        top_id="$(find_node_id "mbp_top_echo")"
        [[ -n "$top_id" ]] || die "mbp_top_echo node not found"
        laptop_ns="$(ms_to_ns "$LAPTOP_OFFSET_MS")"
        pw-cli set-param "$top_id" ProcessLatency "{ ns = $laptop_ns }" >/dev/null
        echo "Updated laptop ProcessLatency offset to $LAPTOP_OFFSET_MS ms (${laptop_ns} ns)"
        sleep 0.1
    fi
    print_latency_once
}

cmd_offset_sub() {
    [[ $# -ge 1 ]] || die "Usage: $0 offset-sub <ms>"
    ms_to_ns "$1" >/dev/null || die "Invalid offset '$1' (must be >= 0 ms)"
    is_running || die "Echo Show 2.1 pipeline is not running"
    load_state
    SUB_OFFSET_MS="$1"
    save_state

    if [[ "${AUTO_SYNC:-0}" -eq 1 ]]; then
        local wait_s
        wait_s="$(python3 -c 'import sys; print(f"{min(1.5, float(sys.argv[1]) + 0.3):.2f}")' "${SYNC_INTERVAL:-1.0}")"
        echo "Updated sub offset to $SUB_OFFSET_MS ms (sync loop recomputing)"
        sleep "$wait_s"
    else
        local sub_id sub_ns
        sub_id="$(find_node_id "echo_show_sub")"
        [[ -n "$sub_id" ]] || die "echo_show_sub node not found"
        sub_ns="$(ms_to_ns "$SUB_OFFSET_MS")"
        pw-cli set-param "$sub_id" ProcessLatency "{ ns = $sub_ns }" >/dev/null
        echo "Updated sub ProcessLatency offset to $SUB_OFFSET_MS ms (${sub_ns} ns)"
        sleep 0.1
    fi
    print_latency_once
}

cmd_polarity() {
    is_running || die "Echo Show 2.1 pipeline is not running"
    load_state
    if [[ "$POLARITY" == "1" ]]; then
        POLARITY="-1"
    else
        POLARITY="1"
    fi

    local sub_id gain_pos gain_neg gain_lin
    sub_id="$(find_node_id "echo_show_sub")"
    [[ -n "$sub_id" ]] || die "echo_show_sub node not found"
    read -r gain_pos gain_neg < <(polarity_gains "$GAIN_DB" "$POLARITY")
    gain_lin="$(db_to_lin "$GAIN_DB")"

    pw-cli set-param "$sub_id" Props "{ params = [ \"sub_gainL:Gain 1\" $gain_pos \"sub_gainL:Gain 2\" $gain_neg \"sub_gainR:Gain 1\" $gain_pos \"sub_gainR:Gain 2\" $gain_neg ] }" >/dev/null
    save_state
    echo "Flipped Echo Show polarity to $POLARITY (gain=$GAIN_DB dB, linear=$gain_lin)"
}

cmd_calibrate() {
    local pairs=3 mic_target="$DEFAULT_MIC_SOURCE" vol="1.0" dry_run=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --pairs)
                [[ $# -ge 2 ]] || die "--pairs requires a value"
                pairs="$2"; shift 2 ;;
            --pairs=*)
                pairs="${1#*=}"; shift ;;
            --mic)
                [[ $# -ge 2 ]] || die "--mic requires a value"
                mic_target="$2"; shift 2 ;;
            --mic=*)
                mic_target="${1#*=}"; shift ;;
            --volume)
                [[ $# -ge 2 ]] || die "--volume requires a value"
                vol="$2"; shift 2 ;;
            --volume=*)
                vol="${1#*=}"; shift ;;
            --dry-run)
                dry_run=1; shift ;;
            -h|--help)
                usage; exit 0 ;;
            *)
                die "Unknown option for calibrate: $1" ;;
        esac
    done

    is_running || die "Echo Show 2.1 pipeline is not running (start it first with '$0 on ...')"
    have python3 || die "python3 is required"
    have pw-play || die "pw-play is required"
    have pw-record || die "pw-record is required"
    have wpctl || die "wpctl is required"
    have pw-cli || die "pw-cli is required"
    have pw-dump || die "pw-dump is required"
    have jq || die "jq is required"

    python3 -c 'import numpy' >/dev/null 2>&1 || die "python3 numpy is required for acoustic calibration"
    python3 -c '
import math, sys
p = int(sys.argv[1])
v = float(sys.argv[2])
if p < 1 or p > 15:
    sys.exit(1)
if not math.isfinite(v) or v < 0.05 or v > 1.0:
    sys.exit(2)
' "$pairs" "$vol" || die "Invalid --pairs '$pairs' (1..15) or --volume '$vol' (0.05..1.0)"

    load_state
    local master_id top_id sub_id mic_id graph_id laptop_alsa
    master_id="$(find_node_id "mbp_echo_21")"
    laptop_alsa="$(find_laptop_alsa_sink)"
    [[ -n "$laptop_alsa" ]] || die "Laptop ALSA speaker sink not found"
    top_id="$(find_node_id "$laptop_alsa")"
    graph_id="$(find_node_id "$LAPTOP_SINK")"
    sub_id="$(find_node_id "echo_show_sub")"
    [[ -n "$master_id" ]] || die "mbp_echo_21 node not found"
    [[ -n "$top_id" ]] || die "Laptop speaker sink '$laptop_alsa' node not found"
    [[ -n "$graph_id" ]] || die "Laptop sink '$LAPTOP_SINK' node not found"
    [[ -n "$sub_id" ]] || die "echo_show_sub node not found"

    mic_id="$(find_node_id "$mic_target")"
    if [[ -z "$mic_id" ]]; then
        local fallback_mic
        fallback_mic="$(wpctl inspect @DEFAULT_AUDIO_SOURCE@ 2>/dev/null | awk -F'"' '/node\.name =/{print $2; exit}' || true)"
        if [[ -n "$fallback_mic" ]]; then
            echo "Warning: mic '$mic_target' not found; falling back to default source '$fallback_mic'" >&2
            mic_target="$fallback_mic"
            mic_id="$(find_node_id "$mic_target")"
        fi
    fi
    [[ -n "$mic_id" ]] || die "Microphone source '$mic_target' not found in PipeWire (pass --mic <node.name>)"

    local play_wav="/tmp/mbp-cal-play-$$.wav"
    local rec_wav="/tmp/mbp-cal-rec-$$.wav"
    local ref_npz="/tmp/mbp-cal-ref-$$.npz"
    local snap_json="/tmp/mbp-cal-snap-$$.json"
    local result_env="/tmp/mbp-cal-result-$$.env"

    local was_sync=0 was_muted=0 prev_delay_ms="${DELAY_MS:-0.0}" prev_delay_s
    local cal_applied=0 rec_pid=""
    if [[ "${AUTO_SYNC:-0}" -eq 1 ]] && is_sync_running; then
        was_sync=1
    fi
    prev_delay_s="$(ms_to_sec "$prev_delay_ms")"

    local vol_line master_vol
    vol_line="$(wpctl get-volume "$master_id" 2>/dev/null || true)"
    if grep -qi "MUTED" <<<"$vol_line"; then
        was_muted=1
    fi
    master_vol="$(awk '{print $2}' <<<"$vol_line")"
    if [[ -n "$master_vol" ]]; then
        python3 -c '
import sys
try:
    if float(sys.argv[1]) < 0.15:
        print(f"Warning: master volume is low ({float(sys.argv[1]):.2f}); calibration pops may have low SNR.", file=sys.stderr)
except Exception:
    pass
' "$master_vol"
    fi

    local echo_id="" echo_vol_line="" echo_vol="" echo_was_muted=0
    echo_id="$(find_node_id "$ECHO_SINK")"
    if [[ -n "$echo_id" ]]; then
        echo_vol_line="$(wpctl get-volume "$echo_id" 2>/dev/null || true)"
        echo_vol="$(awk '{print $2}' <<<"$echo_vol_line")"
        if grep -qi "MUTED" <<<"$echo_vol_line"; then
            echo_was_muted=1
        fi
    fi

    _cal_cleanup() {
        if [[ -n "$rec_pid" ]] && kill -0 "$rec_pid" 2>/dev/null; then
            kill -INT "$rec_pid" 2>/dev/null || true
            wait "$rec_pid" 2>/dev/null || true
        fi
        wpctl set-mute "$top_id" 0 >/dev/null 2>&1 || true
        wpctl set-mute "$sub_id" 0 >/dev/null 2>&1 || true
        if [[ -n "$echo_id" ]]; then
            [[ -n "$echo_vol" ]] && wpctl set-volume "$echo_id" "$echo_vol" >/dev/null 2>&1 || true
            [[ "$echo_was_muted" -eq 1 ]] && wpctl set-mute "$echo_id" 1 >/dev/null 2>&1 || true
        fi
        wpctl set-mute "$master_id" "$was_muted" >/dev/null 2>&1 || true
        if [[ "$cal_applied" -eq 0 ]]; then
            if [[ "$was_sync" -eq 1 ]] && ! is_sync_running && is_running; then
                start_sync_loop "$(cat "$PID_FILE")"
            elif [[ "${AUTO_SYNC:-0}" -eq 0 ]]; then
                pw-cli set-param "$graph_id" Props "{ params = [ \"top_delayW_L:Delay (s)\" $prev_delay_s \"top_delayW_R:Delay (s)\" $prev_delay_s \"top_delayT_L:Delay (s)\" $prev_delay_s \"top_delayT_R:Delay (s)\" $prev_delay_s ] }" >/dev/null 2>&1 || true
            fi
        fi
        rm -f "$play_wav" "$rec_wav" "$ref_npz" "$snap_json" "$result_env"
    }
    trap '_cal_cleanup' EXIT
    trap '_cal_cleanup; trap - EXIT INT TERM; exit 130' INT TERM

    local warmup_s="1.50" slot_s="1.00" tail_s="0.80" fs="48000"
    if [[ "$was_sync" -eq 1 ]]; then
        stop_sync_loop
    fi
    wpctl set-volume "$top_id" 1.0 >/dev/null 2>&1 || true
    wpctl set-volume "$sub_id" 1.0 >/dev/null 2>&1 || true
    if [[ -n "$echo_id" ]]; then
        wpctl set-mute "$echo_id" 0 >/dev/null 2>&1 || true
        wpctl set-volume "$echo_id" 1.0 >/dev/null 2>&1 || true
    fi
    pw-cli set-param "$graph_id" Props "{ params = [ \"top_delayW_L:Delay (s)\" 0.000000 \"top_delayW_R:Delay (s)\" 0.000000 \"top_delayT_L:Delay (s)\" 0.000000 \"top_delayT_R:Delay (s)\" 0.000000 ] }" >/dev/null 2>&1 || true
    pw-cli set-param "$sub_id" Props "{ params = [ \"sub_delayL:Delay (s)\" 0.000000 \"sub_delayR:Delay (s)\" 0.000000 ] }" >/dev/null 2>&1 || true
    if [[ "$was_muted" -eq 1 ]]; then
        wpctl set-mute "$master_id" 0 >/dev/null 2>&1 || true
    fi

    echo "Calibrating acoustic delay: $pairs alternating pop pairs (mic=$mic_target, vol=$vol)..."

    # Generate continuous 48 kHz stereo PCM WAV with alternating laptop & sub chirps
    python3 - "$play_wav" "$ref_npz" "$fs" "$pairs" "$warmup_s" "$slot_s" "$tail_s" "$HP_HZ" "$LP_HZ" "$vol" <<'PY'
import sys, wave
import numpy as np

play_wav, ref_npz = sys.argv[1], sys.argv[2]
fs = int(sys.argv[3])
pairs = int(sys.argv[4])
warmup_s, slot_s, tail_s = float(sys.argv[5]), float(sys.argv[6]), float(sys.argv[7])
hp_hz, lp_hz, vol = float(sys.argv[8]), float(sys.argv[9]), float(sys.argv[10])

def make_chirp(dur_s, f0, f1, amp):
    n = int(round(dur_s * fs))
    t = np.arange(n, dtype=np.float64) / fs
    if abs(f1 - f0) < 1e-6:
        phase = 2.0 * np.pi * f0 * t
    else:
        k = (f1 / f0) ** (1.0 / dur_s)
        phase = 2.0 * np.pi * f0 * (k ** t - 1.0) / np.log(k)
    win = np.hanning(n)
    return amp * np.sin(phase) * win

lap_f0 = max(lp_hz * 1.2, 220.0)
lap_f1 = min(max(lp_hz * 2.8, 700.0), 1800.0)
if lap_f1 <= lap_f0 + 50.0:
    lap_f1 = min(lap_f0 + 600.0, 2400.0)
# Keep the sub pop in the 100-150 Hz range: the internal mic rolls off below
# ~100 Hz, and the sub low-pass is at lp_hz, so a higher band gives a much
# better sub SNR without leaving the sub's passband.
sub_f1 = max(120.0, min(lp_hz * 0.95, 320.0))
sub_f0 = max(100.0, min(sub_f1 * 0.85, hp_hz * 1.8))
if sub_f0 >= sub_f1:
    sub_f0 = sub_f1 * 0.8

ref_lap = make_chirp(0.025, lap_f0, lap_f1, 0.35 * vol)
ref_sub = make_chirp(0.030, sub_f0, sub_f1, 0.7 * vol)

total_s = warmup_s + (2 * pairs) * slot_s + tail_s
n_total = int(round(total_s * fs))
rng = np.random.default_rng(42)
# -72 dBFS quiet dither floor keeps ALSA and BlueZ A2DP awake without audible noise
sig = rng.normal(0.0, 10.0 ** (-72.0 / 20.0), n_total)

for k in range(pairs):
    i_lap = int(round((warmup_s + (2 * k) * slot_s) * fs))
    i_sub = int(round((warmup_s + (2 * k + 1) * slot_s) * fs))
    sig[i_lap:i_lap + len(ref_lap)] += ref_lap
    sig[i_sub:i_sub + len(ref_sub)] += ref_sub

sig = np.clip(sig, -0.99, 0.99)
pcm = (sig * 32767.0).astype("<i2")
stereo = np.empty(n_total * 2, dtype="<i2")
stereo[0::2] = pcm
stereo[1::2] = pcm

with wave.open(play_wav, "wb") as wf:
    wf.setnchannels(2)
    wf.setsampwidth(2)
    wf.setframerate(fs)
    wf.writeframes(stereo.tobytes())

np.savez(
    ref_npz,
    ref_lap=ref_lap.astype(np.float64),
    ref_sub=ref_sub.astype(np.float64),
    fs=np.array([fs], dtype=np.int32),
    lap_f0=np.array([lap_f0]),
    lap_f1=np.array([lap_f1]),
    sub_f0=np.array([sub_f0]),
    sub_f1=np.array([sub_f1]),
)
print(f"  Pops:       laptop={lap_f0:.0f}-{lap_f1:.0f} Hz (25ms) | sub={sub_f0:.0f}-{sub_f1:.0f} Hz (30ms)")
PY

    # Record mono s32 (easy, reliable RIFF parsing with numpy)
    pw-record --target "$mic_target" --rate "$fs" --channels 1 --format s32 "$rec_wav" >/dev/null 2>&1 &
    rec_pid=$!
    sleep 0.25
    kill -0 "$rec_pid" 2>/dev/null || die "pw-record failed to start on source '$mic_target'"

    # Play once while soloing laptop vs sub per slot & snapshotting live latencies
    python3 - "$master_id" "$top_id" "$sub_id" "$LAPTOP_SINK" "$ECHO_SINK" "$pairs" "$warmup_s" "$slot_s" "$play_wav" "$snap_json" <<'PY'
import json, subprocess, sys, time

master_id, top_id, sub_id = sys.argv[1], sys.argv[2], sys.argv[3]
lap_sink, sub_sink = sys.argv[4], sys.argv[5]
pairs = int(sys.argv[6])
warmup_s, slot_s = float(sys.argv[7]), float(sys.argv[8])
play_wav, snap_json = sys.argv[9], sys.argv[10]

def set_mute(nid, muted):
    subprocess.run(
        ["wpctl", "set-mute", str(nid), "1" if muted else "0"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )

def sleep_until(target):
    rem = target - time.monotonic()
    if rem > 0:
        time.sleep(rem)

def snapshot_latencies():
    snap = {"lap_raw": None, "sub_raw": None, "rate": 48000, "quantum": 1024}
    try:
        p = subprocess.run(["pw-dump"], capture_output=True, text=True, timeout=2.0)
        objs = json.loads(p.stdout)
        rate, quantum = 48000, 1024
        for o in objs:
            if o.get("type") == "PipeWire:Interface:Metadata" and (o.get("props") or {}).get("metadata.name") == "settings":
                for m in o.get("metadata") or []:
                    if m.get("key") == "clock.rate":
                        rate = int(m.get("value"))
                    elif m.get("key") == "clock.quantum":
                        quantum = int(m.get("value"))
        snap["rate"] = rate
        snap["quantum"] = quantum
        for o in objs:
            if o.get("type") != "PipeWire:Interface:Node":
                continue
            info = o.get("info") or {}
            name = (info.get("props") or {}).get("node.name")
            if name not in (lap_sink, sub_sink):
                continue
            for e in (info.get("params") or {}).get("Latency") or []:
                if e.get("direction") == "Input":
                    q_hi = float(e.get("maxQuantum", 0.0))
                    r_hi = float(e.get("maxRate", 0.0))
                    n_hi = float(e.get("maxNs", 0.0))
                    q_lo = float(e.get("minQuantum", 0.0))
                    r_lo = float(e.get("minRate", 0.0))
                    n_lo = float(e.get("minNs", 0.0))
                    lo = (q_lo * quantum / rate + r_lo / rate) * 1000.0 + n_lo / 1e6
                    hi = (q_hi * quantum / rate + r_hi / rate) * 1000.0 + n_hi / 1e6
                    val = 0.5 * (lo + hi)
                    if name == lap_sink:
                        snap["lap_raw"] = val
                    elif name == sub_sink:
                        snap["sub_raw"] = val
    except Exception:
        pass
    return snap

snap = {"lap_raw": None, "sub_raw": None, "rate": 48000, "quantum": 1024}
try:
    set_mute(sub_id, True)
    set_mute(top_id, False)
    time.sleep(0.05)

    play_proc = subprocess.Popen(
        ["pw-play", "--target", "mbp_echo_21", play_wav],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )

    # Sync t0 to actual PipeWire stream activation so cold A2DP wake-up cannot shift mute windows
    wait_start = time.monotonic()
    master_running_at = None
    is_bt = sub_sink.startswith("bluez_output.")
    while time.monotonic() - wait_start < 5.0:
        if play_proc.poll() is not None:
            break
        try:
            p = subprocess.run(["pw-dump"], capture_output=True, text=True, timeout=1.0)
            objs = json.loads(p.stdout)
            states = {}
            for o in objs:
                if o.get("type") == "PipeWire:Interface:Node":
                    info = o.get("info") or {}
                    nm = (info.get("props") or {}).get("node.name")
                    if nm in ("mbp_echo_21", sub_sink):
                        states[nm] = info.get("state")
            if states.get("mbp_echo_21") == "running":
                if master_running_at is None:
                    master_running_at = time.monotonic()
                if not is_bt or states.get(sub_sink) == "running" or (time.monotonic() - master_running_at) >= 0.3:
                    break
        except Exception:
            pass
        time.sleep(0.05)

    t0 = time.monotonic()
    snap_done = False
    for k in range(pairs):
        # Midpoint after laptop pop -> switch solo to sub
        sleep_until(t0 + warmup_s + (2 * k + 0.5) * slot_s)
        set_mute(top_id, True)
        set_mute(sub_id, False)
        if not snap_done and k == 0:
            sleep_until(t0 + warmup_s + 1.5 * slot_s - 0.15)
            snap = snapshot_latencies()
            snap_done = True
        if k < pairs - 1:
            # Midpoint after sub pop -> switch solo back to laptop
            sleep_until(t0 + warmup_s + (2 * k + 1.5) * slot_s)
            set_mute(sub_id, True)
            set_mute(top_id, False)
    wait_timeout = max(25.0, warmup_s + 2 * pairs * slot_s + 15.0)
    play_proc.wait(timeout=wait_timeout)
    time.sleep(0.20)
finally:
    set_mute(top_id, False)
    set_mute(sub_id, False)
    with open(snap_json, "w", encoding="utf-8") as f:
        json.dump(snap, f)
PY

    if kill -0 "$rec_pid" 2>/dev/null; then
        kill -INT "$rec_pid" 2>/dev/null || true
        wait "$rec_pid" 2>/dev/null || true
    fi
    rec_pid=""

    # Analyze recorded WAV using FFT matched-filter analytic envelopes
    local analyze_rc=0
    python3 - "$rec_wav" "$ref_npz" "$snap_json" "$pairs" "$slot_s" "$result_env" <<'PY' || analyze_rc=$?
import json, struct, sys
import numpy as np

rec_wav, ref_npz, snap_json = sys.argv[1], sys.argv[2], sys.argv[3]
pairs = int(sys.argv[4])
slot_s = float(sys.argv[5])
result_env = sys.argv[6]

def read_wav_mono(path):
    with open(path, "rb") as f:
        raw = f.read()
    if len(raw) < 44 or raw[:4] != b"RIFF" or raw[8:12] != b"WAVE":
        raise ValueError(f"Invalid WAV file: {path}")
    pos = 12
    fmt_tag, nch, fs, bits = 1, 1, 48000, 16
    pcm = b""
    while pos + 8 <= len(raw):
        cid = raw[pos:pos + 4]
        csz = struct.unpack("<I", raw[pos + 4:pos + 8])[0]
        body = raw[pos + 8:pos + 8 + csz]
        if cid == b"fmt " and len(body) >= 16:
            fmt_tag, nch, fs, _br, _ba, bits = struct.unpack("<HHIIHH", body[:16])
        elif cid == b"data":
            pcm = body
            break
        pos += 8 + csz + (csz & 1)
    if not pcm:
        raise ValueError(f"No data chunk in WAV file: {path}")
    if fmt_tag == 3 and bits == 32:
        arr = np.frombuffer(pcm, dtype="<f4").astype(np.float64)
    elif fmt_tag == 1 and bits == 32:
        arr = np.frombuffer(pcm, dtype="<i4").astype(np.float64) / 2147483648.0
    elif fmt_tag == 1 and bits == 16:
        arr = np.frombuffer(pcm, dtype="<i2").astype(np.float64) / 32768.0
    else:
        raise ValueError(f"Unsupported WAV format tag={fmt_tag} bits={bits}")
    if nch > 1:
        arr = arr.reshape(-1, nch)[:, 0]
    return arr, int(fs)

def matched_envelope(y, ref):
    m = len(y)
    ref_zm = ref - np.mean(ref)
    n_fft = 1 << int(np.ceil(np.log2(max(2, m + len(ref_zm)))))
    C = np.fft.rfft(y, n_fft) * np.conj(np.fft.rfft(ref_zm, n_fft))
    H = np.zeros(n_fft, dtype=np.complex128)
    n_r = len(C)
    H[:n_r] = C
    if n_fft % 2 == 0:
        H[1:n_r - 1] *= 2.0
    else:
        H[1:n_r] *= 2.0
    return np.abs(np.fft.ifft(H)[:m])

def parabolic_peak(env, idx):
    if idx <= 0 or idx >= len(env) - 1:
        return float(idx), float(env[idx])
    y0, y1, y2 = float(env[idx - 1]), float(env[idx]), float(env[idx + 1])
    denom = y0 - 2.0 * y1 + y2
    if abs(denom) < 1e-18:
        return float(idx), y1
    delta = 0.5 * (y0 - y2) / denom
    delta = max(-0.5, min(0.5, delta))
    val = y1 - 0.25 * (y0 - y2) * delta
    return float(idx) + delta, val

def compute_offsets(delta_ms, lap_raw, sub_raw, sub_lim_ms=5.0):
    unreported = delta_ms - (sub_raw + sub_lim_ms - lap_raw)
    if unreported >= 0.0:
        return 0.0, round(unreported, 1), unreported
    return round(-unreported, 1), 0.0, unreported

def analyze_recording(y, fs, ref_lap, ref_sub, pairs, slot_s):
    y = y - np.mean(y)
    env_lap = matched_envelope(y, ref_lap)
    env_sub = matched_envelope(y, ref_sub)
    slot_n = int(round(slot_s * fs))
    m = len(y)

    # Lock onto first laptop pop via N-pair periodic comb sum, leaving room for the final sub slot
    t_min = int(0.05 * fs)
    t_max_limit = m - (2 * pairs - 1) * slot_n - int(0.10 * fs)
    t_max = t_max_limit
    if t_max <= t_min:
        raise ValueError("Recording too short to locate laptop calibration pops")

    comb_len = t_max - t_min
    comb_lap = np.zeros(comb_len, dtype=np.float64)
    for k in range(pairs):
        off = t_min + 2 * k * slot_n
        comb_lap += env_lap[off:off + comb_len]
    t_lap_0 = t_min + int(np.argmax(comb_lap))

    # Refine each laptop pop within +/-25 ms
    win_lap = int(0.025 * fs)
    t_lap = []
    lap_peaks = []
    for k in range(pairs):
        c = t_lap_0 + 2 * k * slot_n
        lo = max(0, c - win_lap)
        hi = min(m, c + win_lap + 1)
        rel = int(np.argmax(env_lap[lo:hi]))
        pk_i, pk_v = parabolic_peak(env_lap, lo + rel)
        t_lap.append(pk_i)
        lap_peaks.append(pk_v)

    excl = int(0.060 * fs)
    mask_lap = np.ones(m, dtype=bool)
    for tl in t_lap:
        mask_lap[max(0, int(tl) - excl):min(m, int(tl) + excl)] = False
    floor_lap = float(np.median(env_lap[mask_lap])) if np.any(mask_lap) else 1e-12
    floor_lap = max(floor_lap, 1e-12)
    lap_snrs = [p / floor_lap for p in lap_peaks]

    # Coherent comb sum for sub delay d in [-350 ms, +550 ms] around t_lap[k] + slot_n
    d_lo = -int(0.350 * fs)
    d_hi = int(0.550 * fs)
    for tl in t_lap:
        s0 = int(round(tl)) + slot_n
        d_lo = max(d_lo, -s0)
        d_hi = min(d_hi, m - 1 - s0)
    if d_hi <= d_lo:
        raise ValueError("Recording too short to search subwoofer arrival window")

    comb_sub = np.zeros(d_hi - d_lo + 1, dtype=np.float64)
    for tl in t_lap:
        s0 = int(round(tl)) + slot_n
        comb_sub += env_sub[s0 + d_lo:s0 + d_hi + 1]
    d_comb = d_lo + int(np.argmax(comb_sub))

    # Refine each sub arrival within +/-30 ms of d_comb
    win_sub = int(0.030 * fs)
    deltas_ms = []
    sub_peaks = []
    t_subs = []
    for tl in t_lap:
        s0 = tl + slot_n
        lo = max(0, int(round(s0)) + d_comb - win_sub)
        hi = min(m, int(round(s0)) + d_comb + win_sub + 1)
        rel = int(np.argmax(env_sub[lo:hi]))
        pk_i, pk_v = parabolic_peak(env_sub, lo + rel)
        t_subs.append(pk_i)
        sub_peaks.append(pk_v)
        deltas_ms.append((pk_i - s0) / fs * 1000.0)

    mask_sub = np.ones(m, dtype=bool)
    for tl in t_lap:
        mask_sub[max(0, int(tl) - excl):min(m, int(tl) + excl)] = False
    for ts in t_subs:
        mask_sub[max(0, int(ts) - excl):min(m, int(ts) + excl)] = False
    floor_sub = float(np.median(env_sub[mask_sub])) if np.any(mask_sub) else 1e-12
    floor_sub = max(floor_sub, 1e-12)
    sub_snrs = [p / floor_sub for p in sub_peaks]

    med_all = float(np.median(deltas_ms))
    if pairs >= 2:
        inliers = [d for d in deltas_ms if abs(d - med_all) <= 10.0]
        req = max(1, pairs - 1)
        ok_consistency = len(inliers) >= req
    else:
        inliers = deltas_ms
        ok_consistency = True

    delta_final = float(np.median(inliers)) if inliers else med_all
    spread_ms = (max(inliers) - min(inliers)) if inliers else 0.0
    lap_snr_med = float(np.median(lap_snrs))
    sub_snr_med = float(np.median(sub_snrs))

    return {
        "deltas_ms": deltas_ms,
        "lap_snrs": lap_snrs,
        "sub_snrs": sub_snrs,
        "lap_snr_med": lap_snr_med,
        "sub_snr_med": sub_snr_med,
        "delta_ms": delta_final,
        "spread_ms": spread_ms,
        "inliers": len(inliers),
        "ok": (lap_snr_med >= 6.0 and sub_snr_med >= 4.0 and ok_consistency),
    }

y, fs = read_wav_mono(rec_wav)
npz = np.load(ref_npz)
res = analyze_recording(y, fs, npz["ref_lap"], npz["ref_sub"], pairs, slot_s)
with open(snap_json, "r", encoding="utf-8") as f:
    snap = json.load(f)

print("Calibration measurements:")
for i, (d, ls, ss) in enumerate(zip(res["deltas_ms"], res["lap_snrs"], res["sub_snrs"]), 1):
    print(f"  Pair {i}:     {d:+.2f} ms  (lap_SNR={ls:.1f}x, sub_SNR={ss:.1f}x)")
print(f"  Median:     {res['delta_ms']:+.2f} ms  (spread={res['spread_ms']:.2f} ms, inliers={res['inliers']}/{pairs})")

if not res["ok"]:
    reasons = []
    if res["lap_snr_med"] < 6.0:
        reasons.append(f"low laptop SNR ({res['lap_snr_med']:.1f}x < 6.0x)")
    if res["sub_snr_med"] < 4.0:
        reasons.append(f"low sub SNR ({res['sub_snr_med']:.1f}x < 4.0x)")
    if res["inliers"] < max(1, pairs - 1):
        reasons.append(f"inconsistent pairs ({res['inliers']}/{pairs} within +/-10 ms)")
    print("Calibration rejected: " + ", ".join(reasons), file=sys.stderr)
    print("Try raising volume slightly, reducing room noise, or passing --volume 1.0 --pairs 5.", file=sys.stderr)
    sys.exit(2)

lap_raw = snap.get("lap_raw")
sub_raw = snap.get("sub_raw")
lap_raw_s = "" if lap_raw is None else f"{lap_raw:.3f}"
sub_raw_s = "" if sub_raw is None else f"{sub_raw:.3f}"
with open(result_env, "w", encoding="utf-8") as f:
    f.write(f"CAL_DELTA_MS={res['delta_ms']:.2f}\n")
    f.write(f"CAL_SPREAD_MS={res['spread_ms']:.2f}\n")
    f.write(f"CAL_LAP_RAW={lap_raw_s}\n")
    f.write(f"CAL_SUB_RAW={sub_raw_s}\n")
PY

    if [[ "$analyze_rc" -ne 0 ]]; then
        _cal_cleanup
        trap - EXIT INT TERM
        return "$analyze_rc"
    fi

    # shellcheck disable=SC1090
    source "$result_env"
    if [[ "$dry_run" -eq 1 ]]; then
        echo "Dry run: measured ${CAL_DELTA_MS} ms (no offsets or delays changed)."
        _cal_cleanup
        trap - EXIT INT TERM
        return 0
    fi

    if [[ "${AUTO_SYNC:-0}" -eq 1 ]]; then
        local lap_raw="${CAL_LAP_RAW:-}" sub_raw="${CAL_SUB_RAW:-}"
        if [[ -z "$lap_raw" || -z "$sub_raw" ]]; then
            echo "Warning: live latency snapshot missing; querying pw-dump now." >&2
            read -r lap_raw sub_raw < <(pw-dump 2>/dev/null | python3 -c '
import json, sys
ln, sn = sys.argv[1], sys.argv[2]
objs = json.load(sys.stdin)
rate, quantum = 48000, 1024
for o in objs:
    if o.get("type") == "PipeWire:Interface:Metadata" and (o.get("props") or {}).get("metadata.name") == "settings":
        for m in o.get("metadata") or []:
            if m.get("key") == "clock.rate": rate = int(m.get("value"))
            elif m.get("key") == "clock.quantum": quantum = int(m.get("value"))
lr, sr = 0.0, 0.0
for o in objs:
    if o.get("type") != "PipeWire:Interface:Node": continue
    info = o.get("info") or {}
    nm = (info.get("props") or {}).get("node.name")
    if nm not in (ln, sn): continue
    for e in (info.get("params") or {}).get("Latency") or []:
        if e.get("direction") == "Input":
            lo = (float(e.get("minQuantum",0))*quantum/rate + float(e.get("minRate",0))/rate)*1000.0 + float(e.get("minNs",0))/1e6
            hi = (float(e.get("maxQuantum",0))*quantum/rate + float(e.get("maxRate",0))/rate)*1000.0 + float(e.get("maxNs",0))/1e6
            if nm == ln: lr = 0.5*(lo+hi)
            else: sr = 0.5*(lo+hi)
print(f"{lr:.3f} {sr:.3f}")
' "$LAPTOP_SINK" "$ECHO_SINK")
        fi

        local new_lap_off new_sub_off unrep
        read -r new_lap_off new_sub_off unrep < <(python3 -c '
import sys
delta, lap_raw, sub_raw = float(sys.argv[1]), float(sys.argv[2]), float(sys.argv[3])
mode = sys.argv[4]
extra_lim_ms = 5.0 if sys.argv[5] == "1" else 0.0
sub_lv2_ms = (5.0 + extra_lim_ms) if mode == "crossover" else (lap_raw + extra_lim_ms)
unreported = delta - (sub_raw + sub_lv2_ms - lap_raw)
if unreported >= 0.0:
    print(f"0.0 {unreported:.1f} {unreported:+.1f}")
else:
    print(f"{-unreported:.1f} 0.0 {unreported:+.1f}")
' "$CAL_DELTA_MS" "$lap_raw" "$sub_raw" "$MODE" "${WOOFER_LIMIT_HAS_EXCURSION:-0}")

        LAPTOP_OFFSET_MS="$new_lap_off"
        SUB_OFFSET_MS="$new_sub_off"
        save_state
        cal_applied=1
        echo "Applied auto-sync offsets (measured delta=${CAL_DELTA_MS} ms, unreported BT extra=${unrep} ms):"
        echo "  laptop_offset=${LAPTOP_OFFSET_MS} ms | sub_offset=${SUB_OFFSET_MS} ms"
        start_sync_loop "$(cat "$PID_FILE")"
        sleep 0.6
        print_latency_once || true
    else
        local apply_res
        read -r apply_res < <(python3 -c 'import sys; print("pos" if float(sys.argv[1]) >= 0.0 else "neg")' "$CAL_DELTA_MS")
        if [[ "$apply_res" == "pos" ]]; then
            local delay_s
            DELAY_MS="$(python3 -c 'import sys; print(f"{float(sys.argv[1]):.1f}")' "$CAL_DELTA_MS")"
            delay_s="$(ms_to_sec "$DELAY_MS")"
            pw-cli set-param "$graph_id" Props "{ params = [ \"top_delayW_L:Delay (s)\" $delay_s \"top_delayW_R:Delay (s)\" $delay_s \"top_delayT_L:Delay (s)\" $delay_s \"top_delayT_R:Delay (s)\" $delay_s ] }" >/dev/null
            save_state
            cal_applied=1
            echo "Applied manual laptop delay: ${DELAY_MS} ms (${delay_s}s)"
            echo "Tip: restart with --auto-sync --calibrate to eliminate any wasted combine.latency-compensate delay on the sub."
        else
            local add_lap
            add_lap="$(python3 -c 'import sys; print(f"{float(sys.argv[1]) - float(sys.argv[2]):.1f}")' "${LAPTOP_OFFSET_MS:-0.0}" "$CAL_DELTA_MS")"
            DELAY_MS="0.0"
            LAPTOP_OFFSET_MS="$add_lap"
            pw-cli set-param "$graph_id" Props "{ params = [ \"top_delayW_L:Delay (s)\" 0.000000 \"top_delayW_R:Delay (s)\" 0.000000 \"top_delayT_L:Delay (s)\" 0.000000 \"top_delayT_R:Delay (s)\" 0.000000 ] }" >/dev/null
            apply_branch_offsets
            save_state
            cal_applied=1
            echo "Sub is ahead of laptop by $(python3 -c 'import sys; print(f"{-float(sys.argv[1]):.1f}")' "$CAL_DELTA_MS") ms; cleared laptop delay and set laptop_offset=${LAPTOP_OFFSET_MS} ms."
            echo "Tip: restart with --auto-sync to let the sync loop add symmetric delay on the sub branch."
        fi
    fi

    _cal_cleanup
    trap - EXIT INT TERM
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
        sub-eq)
            shift
            cmd_sub_eq "$@"
            ;;
        woofer-limit|limit)
            shift
            cmd_woofer_limit "$@"
            ;;
        delay)
            shift
            cmd_delay "$@"
            ;;
        polarity)
            cmd_polarity
            ;;
        latency)
            shift
            cmd_latency "$@"
            ;;
        offset-laptop)
            shift
            cmd_offset_laptop "$@"
            ;;
        offset-sub)
            shift
            cmd_offset_sub "$@"
            ;;
        calibrate|cal)
            shift
            cmd_calibrate "$@"
            ;;
        *)
            die "Unknown command '$subcmd' (try --help)"
            ;;
    esac
}

main "$@"
