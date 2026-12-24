#!/bin/bash

# --- Configuration ---
BASE_DIR="/mnt/usb_data/radio_astronomy/hydrogen/"
TARGET_SN="00000010"

# Radio & FFT Parameters
FREQ="1420.900M"
FFT_BINS=4096
GAIN=445
INTEGRATION_TIME=120

# Midnight Compression & Crop Window (Hz)
CROP_MIN_HZ=1420070000
CROP_MAX_HZ=1420742000

# Timeouts & Cooldowns (seconds)
CAPTURE_TIMEOUT=$((INTEGRATION_TIME * 3))
MIN_VALID_DURATION=$((INTEGRATION_TIME - 20))
SDR_PROBE_TIMEOUT=2
GIT_PUSH_TIMEOUT=60
RETRY_DELAY_FOUND=5
RETRY_DELAY_MISSING=15
LOOP_DELAY=1
# ---------------------

trap 'pkill -x rtl_power_fftw 2>/dev/null; exit 0' SIGINT SIGTERM EXIT

cd "$BASE_DIR" || exit 1
SYS_LOG="${BASE_DIR}/telescope_system.log"

# Ensure *.bak stays ignored locally
grep -qxF "*.bak" .gitignore 2>/dev/null || echo "*.bak" >> .gitignore

get_sdr_index() {
    timeout -s KILL "$SDR_PROBE_TIMEOUT" rtl_test 2>&1 | grep -E "SN:\s*${TARGET_SN}" | awk -F':' '{print $1}' | tr -d ' ' | head -n 1
}

SDR_INDEX=$(get_sdr_index)
if [ -z "$SDR_INDEX" ]; then
    echo "❌ Error: SDR with SN ${TARGET_SN} not found!" >> "$SYS_LOG"
    exit 1
fi

echo "✅ Found Target SDR at Index: ${SDR_INDEX}"

export GIT_SSH_COMMAND="ssh -i ${BASE_DIR}/github_deploy_key -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15"
export GIT_TERMINAL_PROMPT=0

echo "🌌 Initializing Hydrogen Line Automated USB Observatory Control Loop..."

while true; do
    YEAR=$(date -u +"%Y")
    MONTH=$(date -u +"%m")
    DAY=$(date -u +"%d")

    TARGET_DIR="${BASE_DIR}/data/${YEAR}/${MONTH}/${DAY}"
    mkdir -p "$TARGET_DIR"

    DATA_FILE="${TARGET_DIR}/hydrogen.dat"
    LOG_FILE="${TARGET_DIR}/scan.log"

    pkill -x rtl_power_fftw 2>/dev/null || true
    sleep 2

    echo "🛰️ Initiating core background logging loop for ${YEAR}-${MONTH}-${DAY}..."

    while [ "$(date -u +'%d')" == "$DAY" ]; do
        START_TIME=$(date +%s)

        timeout -k 5 "$CAPTURE_TIMEOUT" stdbuf -oL rtl_power_fftw \
            -d "$SDR_INDEX" \
            -f "$FREQ" \
            -b "$FFT_BINS" \
            -g "$GAIN" \
            -t "$INTEGRATION_TIME" \
            >> "$DATA_FILE" 2>> "$LOG_FILE"
        EXIT_CODE=$?

        DURATION=$(( $(date +%s) - START_TIME ))

        # Recover if rtl_power_fftw crashed, hung (timed out), or exited suspiciously early
        if [ $EXIT_CODE -ne 0 ] || [ $DURATION -lt $MIN_VALID_DURATION ]; then
            echo "[$(date -u +'%Y-%m-%d %H:%M:%S UTC')] ⚠️ Abnormal capture end (code=${EXIT_CODE}, duration=${DURATION}s)!" | tee -a "$LOG_FILE" "$SYS_LOG"

            NEW_INDEX=$(get_sdr_index)
            if [ -n "$NEW_INDEX" ]; then
                SDR_INDEX="$NEW_INDEX"
                echo "[$(date -u +'%Y-%m-%d %H:%M:%S UTC')] 🔄 Re-acquired SDR at index ${SDR_INDEX}. Restarting in ${RETRY_DELAY_FOUND}s..." >> "$LOG_FILE"
                sleep "$RETRY_DELAY_FOUND"
            else
                echo "[$(date -u +'%Y-%m-%d %H:%M:%S UTC')] ❌ SDR SN ${TARGET_SN} missing after dropout! Waiting ${RETRY_DELAY_MISSING}s..." >> "$LOG_FILE"
                sleep "$RETRY_DELAY_MISSING"
            fi
        else
            sleep "$LOOP_DELAY"
        fi
    done

    echo "🔔 Midnight reached! Archiving & compressing data for ${YEAR}-${MONTH}-${DAY}..."
    if [ -f "$DATA_FILE" ]; then
        BACKUP_FILE="${DATA_FILE}.gz.uncropped.bak"

        # cropped & rounded file for GitHub to save space
        awk -v min="$CROP_MIN_HZ" -v max="$CROP_MAX_HZ" '
            NF == 0 || /^#/ { print; next }
            $1 >= min && $1 <= max { printf "%.0f %.2f\n", $1, $2 }
        ' "$DATA_FILE" | gzip -9 > "${DATA_FILE}.gz"

        # Compress full uncropped file as local .bak which doesnt eat GitHub space
        if gzip -9 -c "$DATA_FILE" > "$BACKUP_FILE"; then
            rm -f "$DATA_FILE"
            CROPPED_SZ=$(du -h "${DATA_FILE}.gz" | cut -f1)
            BACKUP_SZ=$(du -h "$BACKUP_FILE" | cut -f1)
            echo "[$(date -u +'%Y-%m-%d %H:%M:%S UTC')] 📦 Archived ${YEAR}-${MONTH}-${DAY}: cropped=${CROPPED_SZ} (Git), full_backup=${BACKUP_SZ} (local)" | tee -a "$SYS_LOG"
        else
            echo "[$(date -u +'%Y-%m-%d %H:%M:%S UTC')] ⚠️ Failed to write uncropped backup for ${YEAR}-${MONTH}-${DAY}; kept raw ${DATA_FILE}" | tee -a "$SYS_LOG"
        fi
    fi

    [ -f "$LOG_FILE" ] && gzip -9 -f "$LOG_FILE"

    echo "Committing full day's data and local directory changes for ${YEAR}-${MONTH}-${DAY}..."
    git add .
    git commit -m "Auto daily spectrum upload and updates: ${YEAR}-${MONTH}-${DAY}" || true

    if ! timeout -k 5 "$GIT_PUSH_TIMEOUT" git push origin main; then
        echo "[$(date -u +'%Y-%m-%d %H:%M:%S UTC')] ⚠️ Git push timed out or failed at midnight. Will retry next cycle." | tee -a "$SYS_LOG"
    fi

    echo "Moving to tomorrow's nested calendar directory..."
done
