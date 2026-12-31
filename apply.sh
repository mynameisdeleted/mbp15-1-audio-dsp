#!/bin/bash
# Apply the MacBook Pro 15,1 audio DSP graph:
# build the effective graph, preflight the prerequisites, install, reload.
#
#   ./apply.sh                 validate + preflight + build + install + reload
#   ./apply.sh -f              skip the preflight checks (JSON validation still runs)
#   ./apply.sh --configs-only  sync user PipeWire/WirePlumber drop-ins & reload (no sudo)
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
CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
SPK_SPLIT_SRC="$SCRIPT_DIR/filter-chain.conf.d/50-t2-151-speaker-split.conf"
SPK_SPLIT_DST="$CONFIG_HOME/pipewire/filter-chain.conf.d/50-t2-151-speaker-split.conf"
WP_CLOCK_SRC="$SCRIPT_DIR/wireplumber.conf.d/52-t2-alsa-clock-priority.conf"
WP_CLOCK_DST="$CONFIG_HOME/wireplumber/wireplumber.conf.d/52-t2-alsa-clock-priority.conf"
BACKUP_ROOT="$CONFIG_HOME/t2-audio-dsp-backups"

FORCE=0
SIMPLE=0
HOT=0
CONFIGS_ONLY=0
PW_CHANGED=0
FC_CHANGED=0
WP_CHANGED=0
for arg in "${@:-}"; do
    case "$arg" in
        -f|--force|--no-check) FORCE=1 ;;
        -b|--bake|--simple) SIMPLE=1 ;;
        -h|--hot|--soft) HOT=1 ;;
        --configs-only) CONFIGS_ONLY=1 ;;
    esac
done

have() { command -v "$1" >/dev/null 2>&1; }
die()  { echo "Error: $*" >&2; exit 1; }

spk_split_present() {
    have pw-dump && have jq || return 1
    pw-dump 2>/dev/null | jq -e 'any(.[]; .type == "PipeWire:Interface:Node" and .info.props["node.name"] == "spk_split")' >/dev/null 2>&1
}

sync_branch_configs() {
    local backup_dir=""
    local rel src dst
    local stale=(
        "wireplumber/wireplumber.conf.d/52-t2-dsp-fix.conf"
        "pipewire/pipewire.conf.d/50-t2-151-main-graph.conf"
        "pipewire/pipewire.conf.d/50-t2-151-speaker-split.conf"
        "pipewire/filter-chain.conf.d/50-t2-151-main-graph.conf"
    )

    for rel in "${stale[@]}"; do
        src="$CONFIG_HOME/$rel"
        if [ -e "$src" ]; then
            if [ -z "$backup_dir" ]; then
                backup_dir="$BACKUP_ROOT/removed-$(date +%Y%m%d-%H%M%S)"
            fi
            dst="$backup_dir/$rel"
            mkdir -p "$(dirname "$dst")"
            cp -a "$src" "$dst"
            rm -f "$src"
            echo "Backed up & removed stale config: $src -> $dst"
            case "$rel" in
                wireplumber/*)             WP_CHANGED=1 ;;
                pipewire/filter-chain.*)   FC_CHANGED=1 ;;
                pipewire/*)                PW_CHANGED=1 ;;
            esac
        fi
    done

    if [ -f "$WP_CLOCK_SRC" ]; then
        mkdir -p "$(dirname "$WP_CLOCK_DST")"
        if ! cmp -s "$WP_CLOCK_SRC" "$WP_CLOCK_DST" 2>/dev/null; then
            cp "$WP_CLOCK_SRC" "$WP_CLOCK_DST"
            WP_CHANGED=1
            echo "Installed WirePlumber clock priority rule -> $WP_CLOCK_DST"
        else
            echo "ok: WirePlumber clock priority rule already up to date"
        fi
    fi

    if [ -f "$SPK_SPLIT_SRC" ]; then
        mkdir -p "$(dirname "$SPK_SPLIT_DST")"
        if ! cmp -s "$SPK_SPLIT_SRC" "$SPK_SPLIT_DST" 2>/dev/null; then
            cp "$SPK_SPLIT_SRC" "$SPK_SPLIT_DST"
            FC_CHANGED=1
            echo "Installed speaker-split filter-chain drop-in -> $SPK_SPLIT_DST"
        else
            echo "ok: speaker-split filter-chain drop-in already up to date"
        fi
    fi
}

if [ "$CONFIGS_ONLY" -eq 0 ]; then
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
fi

# --- preserve master volume (only needed for full WirePlumber restart) --
SAVED_VOL=""
IS_MUTED=0
if [ "$HOT" -eq 0 ] && have wpctl; then
    DEF_NAME="$(wpctl inspect @DEFAULT_AUDIO_SINK@ 2>/dev/null | awk -F'"' '/node\.name =/{print $2; exit}' || true)"
    if [ -n "$DEF_NAME" ] && [ "$DEF_NAME" != "alsa_output.hw_Audio_0" ] && [ "$DEF_NAME" != "spk_split" ]; then
        VOL_OUT="$(wpctl get-volume @DEFAULT_AUDIO_SINK@ 2>/dev/null || true)"
        if [ -n "$VOL_OUT" ]; then
            SAVED_VOL="$(echo "$VOL_OUT" | awk '{print $2}')"
            if echo "$VOL_OUT" | grep -qi "MUTED"; then
                IS_MUTED=1
            fi
        fi
    fi
fi

# --- install ----------------------------------------------------------
if [ "$CONFIGS_ONLY" -eq 0 ]; then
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
fi

sync_branch_configs

if [ "$HOT" -eq 1 ] && [ "$CONFIGS_ONLY" -eq 0 ] && [ "$PW_CHANGED" -eq 0 ] && [ "$FC_CHANGED" -eq 0 ] && [ "$WP_CHANGED" -eq 0 ]; then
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
elif [ "$HOT" -eq 1 ]; then
    echo "User PipeWire/WirePlumber drop-ins changed; performing full restart instead of hot reload."
fi

# --- full PipeWire / filter-chain / WirePlumber restart ---------------
if [ "$PW_CHANGED" -eq 1 ]; then
    echo "Restarting PipeWire to apply drop-in changes"
    systemctl --user restart pipewire pipewire-pulse 2>/dev/null || systemctl --user restart pipewire
    sleep 1.0
fi

NEED_FC_RESTART=0
if [ "$FC_CHANGED" -eq 1 ] || [ "$PW_CHANGED" -eq 1 ]; then
    NEED_FC_RESTART=1
elif have pw-dump && have jq && ! spk_split_present; then
    NEED_FC_RESTART=1
fi

if [ "$NEED_FC_RESTART" -eq 1 ]; then
    echo "Restarting filter-chain to load speaker-split drop-in"
    systemctl --user reset-failed filter-chain 2>/dev/null || true
    systemctl --user restart filter-chain
    for i in $(seq 1 25); do
        if spk_split_present; then
            break
        fi
        sleep 0.2
    done
    if spk_split_present; then
        echo "ok: spk_split 6-ch sink is up"
    else
        echo "warn: spk_split node did not appear; check: journalctl --user -u filter-chain -b -e"
    fi
fi

if [ "$CONFIGS_ONLY" -eq 0 ] || [ "$WP_CHANGED" -eq 1 ] || [ "$PW_CHANGED" -eq 1 ] || [ "$FC_CHANGED" -eq 1 ]; then
    echo "Restarting WirePlumber"
    systemctl --user reset-failed wireplumber 2>/dev/null || true
    systemctl --user restart wireplumber
    sleep 1.2
fi

# --- wait for DSP sink to be active & restore master volume ------------
for i in {1..10}; do
    if have wpctl && wpctl status 2>/dev/null | grep -qi "DSP Speakers"; then
        break
    fi
    sleep 0.5
done

if have wpctl; then
    DSP_ID="$(wpctl status 2>/dev/null | grep -i "DSP Speakers" | grep -oE '[0-9]+\.' | head -n1 | tr -d '.')"
    if [ -n "$DSP_ID" ]; then
        CUR_DEF_NAME="$(wpctl inspect @DEFAULT_AUDIO_SINK@ 2>/dev/null | awk -F'"' '/node\.name =/{print $2; exit}' || true)"
        if [ -z "$CUR_DEF_NAME" ] || [ "$CUR_DEF_NAME" = "alsa_output.hw_Audio_0" ] || [ "$CUR_DEF_NAME" = "spk_split" ]; then
            wpctl set-default "$DSP_ID" 2>/dev/null || true
        fi

        if [ "$IS_MUTED" -eq 1 ]; then
            wpctl set-mute "$DSP_ID" 1 2>/dev/null || true
            wpctl set-mute @DEFAULT_AUDIO_SINK@ 1 2>/dev/null || true
        else
            wpctl set-mute "$DSP_ID" 0 2>/dev/null || true
            wpctl set-mute @DEFAULT_AUDIO_SINK@ 0 2>/dev/null || true
        fi

        if [ -n "$SAVED_VOL" ]; then
            wpctl set-volume "$DSP_ID" "$SAVED_VOL" 2>/dev/null || true
            wpctl set-volume @DEFAULT_AUDIO_SINK@ "$SAVED_VOL" 2>/dev/null || true
            echo "ok: preserved master volume (${SAVED_VOL})"
        fi
    elif [ -n "$SAVED_VOL" ]; then
        wpctl set-mute @DEFAULT_AUDIO_SINK@ 0 2>/dev/null || true
        wpctl set-volume @DEFAULT_AUDIO_SINK@ "$SAVED_VOL" 2>/dev/null || true
        if [ "$IS_MUTED" -eq 1 ]; then
            wpctl set-mute @DEFAULT_AUDIO_SINK@ 1 2>/dev/null || true
        fi
        echo "ok: preserved master volume (${SAVED_VOL})"
    fi
fi

# --- confirm --------------------------------------------------------
if have wpctl && wpctl status 2>/dev/null | grep -qi "DSP Speakers"; then
    echo "Done - 'MacBook Pro 15,1 DSP Speakers' sink is up."
else
    echo "Done - graph installed, WirePlumber reloaded."
    echo "If no 'DSP Speakers' sink shows: journalctl --user -u wireplumber -b -e"
fi
