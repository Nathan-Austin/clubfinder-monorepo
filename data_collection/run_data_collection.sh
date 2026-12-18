#!/bin/bash

LOG_DIR="/home/nathan/clubfinder/data_collection/logs"
LOG_FILE="$LOG_DIR/cron.log"
DETAIL_LOG_FILE="$LOG_DIR/cron_details.log"
SCRIPT_PATH="/home/nathan/clubfinder/data_collection/data_collection.py"
LOCKFILE="/tmp/data_col.lock"
# The venv in data_collection/.venv (python3 -m venv, see constraints.txt)
VENV="/home/nathan/clubfinder/data_collection/.venv"

mkdir -p "$LOG_DIR"

# Exit if already running
if [ -e "$LOCKFILE" ]; then
  echo "[WARN] $(date): Job already running. Exiting." >> "$LOG_FILE"
  exit 1
fi

touch "$LOCKFILE"
trap "rm -f $LOCKFILE" EXIT

echo "[INFO] === Run started at $(date) ===" >> "$LOG_FILE"

# Check the venv exists
if [ ! -x "$VENV/bin/python" ]; then
  echo "[ERROR] No Python venv at $VENV. Build it: see data_collection/constraints.txt." >> "$LOG_FILE"
  exit 1
fi

# Put the venv first on PATH, as activating it would
export PATH="$VENV/bin:$PATH"

# Run the Python script
echo "[INFO] Running Python script: $SCRIPT_PATH" >> "$DETAIL_LOG_FILE"
"$VENV/bin/python" "$SCRIPT_PATH" >> "$DETAIL_LOG_FILE" 2>&1
STATUS=$?

# Log completion status
if [ $STATUS -eq 0 ]; then
  echo "[INFO] Script completed successfully at $(date)" >> "$LOG_FILE"
else
  echo "[ERROR] Script failed with exit code $STATUS at $(date)" >> "$LOG_FILE"
  # Show recent errors from the detailed log
  echo "[ERROR] Recent error messages:" >> "$LOG_FILE"
  grep -i "error\|exception\|failed" "$DETAIL_LOG_FILE" | tail -n 10 >> "$LOG_FILE"
fi

echo "[INFO] === Run finished ===" >> "$LOG_FILE"