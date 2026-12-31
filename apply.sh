#!/bin/bash
# Apply the MacBook Pro 15,1 audio DSP graph:
# build the effective graph, preflight the prerequisites, install, reload.
#
#   ./apply.sh          validate + preflight + build + install + reload
#   ./apply.sh -f       skip the preflight checks (JSON validation still runs)
#
# If  user_eq.json  exists next to this script, its contents replace the
# "user_eq" node's control block (requires jq) - copy user_eq.example.json to
# user_eq.json and edit. The merged graph is written to ~/.audiograph.json and
# that file is what gets installed.

set -u

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
GRAPH_SRC="$SCRIPT_DIR/graph.json"
OVERRIDE="$SCRIPT_DIR/user_eq.json"
MERGED="$HOME/.audiograph.json"
GRAPH_DST="/usr/share/t2-linux-audio/15_1/graph.json"
DROPIN_SRC="$SCRIPT_DIR/pipewire.conf.d/50-t2-151-speaker-split.conf"
DROPIN_DST="$HOME/.config/pipewire/pipewire.conf.d/50-t2-151-speaker-split.conf"
MAIN_DROPIN_DST="$HOME/.config/pipewire/pipewire.conf.d/50-t2-151-main-graph.conf"
WP_RULE_SRC="$SCRIPT_DIR/wireplumber.conf.d/52-t2-dsp-fix.conf"
WP_RULE_DST="$HOME/.config/wireplumber/wireplumber.conf.d/52-t2-dsp-fix.conf"
DROPIN_CHANGED=0
WP_RULE_CHANGED=0

FORCE=0
SIMPLE=0
HOT=0
for arg in "${@:-}"; do
    case "$arg" in
        -f|--force|--no-check) FORCE=1 ;;
        -b|--bake|--simple) SIMPLE=1 ;;
        -h|--hot|--soft) HOT=1 ;;
    esac
done

have() { command -v "$1" >/dev/null 2>&1; }
die()  { echo "Error: $*" >&2; exit 1; }

if [ "$SIMPLE" -eq 1 ]; then
    echo "==> Baking static DSP stages into single-stage FIR files..."
    python3 "$SCRIPT_DIR/bake-graph.py" || die "bake-graph.py failed"
    GRAPH_SRC="$SCRIPT_DIR/graph_simple.json"
    echo "==> Installing baked FIR files -> /usr/share/t2-linux-audio/15_1/"
    sudo cp "$SCRIPT_DIR/15_1/baked-"*.wav "/usr/share/t2-linux-audio/15_1/" || die "Failed to copy baked FIR files"
fi

# --- json validation helper -------------------------------------------
json_ok() {
    have python3 && { python3 -c 'import json, sys; json.load(open(sys.argv[1]))' "$1" 2>/dev/null && return 0; return 1; }
    have jq      && { jq . "$1" >/dev/null 2>&1 && return 0; return 1; }
    return 2  # cannot check
}

json_ok "$GRAPH_SRC"; rc=$?
[ "$rc" -eq 1 ] && die "graph.json is not valid JSON"
[ "$rc" -eq 2 ] && echo "warn: no python3/jq - skipping JSON validation"
[ "$rc" -eq 0 ] && echo "ok: graph.json is valid JSON"

# --- build the effective graph -> ~/.audiograph.json --------------------
if [ "$SIMPLE" -eq 1 ]; then
    cp "$GRAPH_SRC" "$MERGED"
    echo "ok: baked single-stage graph_simple.json -> $MERGED"
elif [ -f "$OVERRIDE" ]; then
    have jq || die "$OVERRIDE exists but jq is not installed"
    jq -e . "$OVERRIDE" >/dev/null 2>&1 || die "$OVERRIDE is not valid JSON"
    jq -e 'any(.["filter.graph"].nodes[]; .name == "user_eq")' "$GRAPH_SRC" >/dev/null \
        || die "$GRAPH_SRC has no node named user_eq to override"
    jq --slurpfile ov "$OVERRIDE" \
       '(.["filter.graph"].nodes[] | select(.name == "user_eq") | .control) = $ov[0]' \
       "$GRAPH_SRC" > "$MERGED" || die "jq merge failed"
    echo "ok: merged user_eq.json -> $MERGED"
else
    cp "$GRAPH_SRC" "$MERGED"
    echo "ok: no user_eq.json - graph as-is -> $MERGED"
fi

json_ok "$MERGED"; rc=$?
[ "$rc" -eq 1 ] && die "merged graph $MERGED is not valid JSON"

# --- preflight (against the merged graph) ------------------------------
if [ "$FORCE" -eq 0 ]; then
    [ -d "$(dirname "$GRAPH_DST")" ] || die \
        "destination directory $(dirname "$GRAPH_DST") does not exist (is t2-linux-audio-15-1 installed?)"

    # check all convolver wav files exist
    if have jq; then
        wav_files=$(jq -r '.. | .filename? | strings' "$MERGED")
        for wav in $wav_files; do
            [ -f "$wav" ] || die "FIR WAV file missing: $wav"
        done
        echo "ok: FIR .wav files present"
    fi

    # check plugin URIs resolve
    if have lv2ls && have jq; then
        installed_lv2=$(lv2ls)
        graph_lv2=$(jq -r '.["filter.graph"].nodes[] | select(.type=="lv2") | .plugin' "$MERGED")
        for uri in $graph_lv2; do
            echo "$installed_lv2" | grep -Fqx "$uri" || die \
                "LV2 plugin URI missing: $uri (check lilv-utils/installed plugins)"
        done
        echo "ok: all LV2 plugins resolve"
    else
        echo "warn: lv2ls not found - cannot verify plugins (install lilv-utils / lilv)"
    fi
fi

# --- preserve master volume (only needed for full WirePlumber restart) --
SAVED_VOL=""
IS_MUTED=0
if [ "$HOT" -eq 0 ] && have wpctl; then
    VOL_OUT="$(wpctl get-volume @DEFAULT_AUDIO_SINK@ 2>/dev/null || true)"
    if [ -n "$VOL_OUT" ]; then
        SAVED_VOL="$(echo "$VOL_OUT" | awk '{print $2}')"
        if echo "$VOL_OUT" | grep -qi "MUTED"; then
            IS_MUTED=1
        fi
    fi
fi

# --- install ----------------------------------------------------------
if [ "$SIMPLE" -eq 1 ]; then
    echo "Installing baked FIR files -> $(dirname "$GRAPH_DST")/"
    for f in "$SCRIPT_DIR/15_1/baked-"*.wav; do
        bn="$(basename "$f")"
        sudo cp "$f" "$(dirname "$GRAPH_DST")/$bn.tmp"
        sudo mv -f "$(dirname "$GRAPH_DST")/$bn.tmp" "$(dirname "$GRAPH_DST")/$bn"
    done
fi

echo "Installing $MERGED -> $GRAPH_DST"
sudo cp "$MERGED" "$GRAPH_DST.tmp"
sudo mv -f "$GRAPH_DST.tmp" "$GRAPH_DST"

# --- install speaker-split drop-in (6-ch graph -> 4-ch RawSpeakers) --------
if [ -f "$DROPIN_SRC" ]; then
    mkdir -p "$(dirname "$DROPIN_DST")"
    if ! cmp -s "$DROPIN_SRC" "$DROPIN_DST"; then
        cp "$DROPIN_SRC" "$DROPIN_DST"
        DROPIN_CHANGED=1
        echo "Installed speaker-split drop-in -> $DROPIN_DST"
    else
        echo "ok: speaker-split drop-in already up to date"
    fi
fi

# --- install main-graph drop-in (generated from graph.json) ---------------
# The stock t2-linux-audio software-dsp rule only matches the ALSA node name
# alsa_output.platform-sound.RawSpeakers. On systems where the sink is named
# alsa_output.hw_Audio_0 the main graph is never created after reboot, so we
# create it directly as a PipeWire module instead.
MAIN_DROPIN_TMP="$(mktemp)"
python3 "$SCRIPT_DIR/gen-main-graph-dropin.py" "$MERGED" > "$MAIN_DROPIN_TMP" || die "gen-main-graph-dropin.py failed"
mkdir -p "$(dirname "$MAIN_DROPIN_DST")"
if ! cmp -s "$MAIN_DROPIN_TMP" "$MAIN_DROPIN_DST"; then
    cp "$MAIN_DROPIN_TMP" "$MAIN_DROPIN_DST"
    DROPIN_CHANGED=1
    echo "Installed main-graph drop-in -> $MAIN_DROPIN_DST"
else
    echo "ok: main-graph drop-in already up to date"
fi
chmod 644 "$MAIN_DROPIN_DST" 2>/dev/null || true
rm -f "$MAIN_DROPIN_TMP"

# --- install WirePlumber DSP fix rule ------------------------------------
if [ -f "$WP_RULE_SRC" ]; then
    mkdir -p "$(dirname "$WP_RULE_DST")"
    if ! cmp -s "$WP_RULE_SRC" "$WP_RULE_DST"; then
        cp "$WP_RULE_SRC" "$WP_RULE_DST"
        WP_RULE_CHANGED=1
        echo "Installed WirePlumber DSP fix rule -> $WP_RULE_DST"
    else
        echo "ok: WirePlumber DSP fix rule already up to date"
    fi
fi

if [ "$HOT" -eq 1 ]; then
    echo "Hot-reloading WirePlumber graph (zero audio drop)..."
    if systemctl --user reload wireplumber 2>/dev/null || pkill -HUP -f wireplumber 2>/dev/null; then
        echo "ok: sent SIGHUP live reload to WirePlumber"
        sleep 0.4
    else
        echo "warn: SIGHUP failed - restarting WirePlumber fallback"
        systemctl --user reset-failed wireplumber 2>/dev/null || true
        systemctl --user restart wireplumber
        sleep 1.2
    fi

    # Ensure output is unmuted after live reload
    if [ -n "$SAVED_VOL" ] && have wpctl; then
        wpctl set-mute @DEFAULT_AUDIO_SINK@ 0 2>/dev/null || true
        wpctl set-volume @DEFAULT_AUDIO_SINK@ "$SAVED_VOL" 2>/dev/null || true
    fi
    echo "Done - FIR graph reloaded live."
    exit 0
fi

# --- full PipeWire + WirePlumber restart ------------------------------
# The drop-ins are PipeWire modules, so they need a PipeWire restart (not just
# WirePlumber) to load. Only do it when a drop-in changed.
if [ "$DROPIN_CHANGED" -eq 1 ]; then
    echo "Restarting PipeWire to load DSP drop-ins"
    systemctl --user restart pipewire 2>/dev/null || true
    sleep 1.0
fi
echo "Restarting WirePlumber"
systemctl --user reset-failed wireplumber 2>/dev/null || true
systemctl --user restart wireplumber
sleep 1.2

# --- wait for DSP sink to be active & restore master volume ------------
for i in {1..6}; do
    if have wpctl && wpctl status 2>/dev/null | grep -qi "DSP Speakers"; then
        break
    fi
    sleep 0.5
done

if [ -n "$SAVED_VOL" ] && have wpctl; then
    # Force unmute on default sink + explicit DSP Speakers sink ID
    wpctl set-mute @DEFAULT_AUDIO_SINK@ 0 2>/dev/null || true

    DSP_ID="$(wpctl status 2>/dev/null | grep -i "DSP Speakers" | grep -oE '[0-9]+\.' | head -n1 | tr -d '.')"
    if [ -n "$DSP_ID" ]; then
        wpctl set-mute "$DSP_ID" 0 2>/dev/null || true
        wpctl set-volume "$DSP_ID" "$SAVED_VOL" 2>/dev/null || true
    fi
    wpctl set-volume @DEFAULT_AUDIO_SINK@ "$SAVED_VOL" 2>/dev/null || true

    if [ "$IS_MUTED" -eq 1 ]; then
        wpctl set-mute @DEFAULT_AUDIO_SINK@ 1 2>/dev/null || true
        [ -n "$DSP_ID" ] && wpctl set-mute "$DSP_ID" 1 2>/dev/null || true
    fi
    echo "ok: preserved master volume (${SAVED_VOL})"
fi

# --- confirm --------------------------------------------------------
if have wpctl && wpctl status 2>/dev/null | grep -qi "DSP Speakers"; then
    echo "Done - 'MacBook Pro 15,1 DSP Speakers' sink is up."
else
    echo "Done - graph installed, WirePlumber reloaded."
    echo "If no 'DSP Speakers' sink shows: journalctl --user -u wireplumber -b -e"
fi
