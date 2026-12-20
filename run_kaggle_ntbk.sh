#!/usr/bin/env bash
set -euo pipefail

FOLDER_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KAGGLE="$(command -v kaggle)"
KERNEL="grouped-gemm"
KERNEL_PATH="$FOLDER_PATH/$KERNEL"


usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Args:
    -k, --kernel NAME       Kernel id (default: grouped-gemm)
                            Available options: grouped-gemm
    -p, --poll SECONDS      Status polling interval in seconds (default: 30)
    -h, --help              Show this help message and exit
EOF
    exit 0
}

# parse args
while [[ $# -gt 0 ]]; do
    case "$1" in
        -k|--kernel)
            KERNEL="$2"
            shift 2
            ;;
        -p|--poll)
            POLL_SECONDS="$2"
            shift 2
            ;;
        -h|--help)
            usage
            ;;
        -*)
            echo "Error: unknown option '$1'" >$2
            usage
            ;;
    esac
done

METADATA_FILE="$KERNEL_PATH/kernel-metadata.json"

# Validate metadata isn't empty before parsing
if [[ ! -s "$METADATA_FILE" ]]; then
    echo "Error: $METADATA_FILE is missing or empty."
    exit 1
fi

KERNEL_ID=$(jq -r '.id' "$METADATA_FILE")

OUTPUT_DIR="$KERNEL_PATH/kaggle-output"
RUN_ID="$(date '+%Y.%m.%d-%H.%M.%S')"
RUN_DIR="$OUTPUT_DIR/$RUN_ID"

mkdir -p "$RUN_DIR"

POLL_SECONDS=10
LOG_FILE="$RUN_DIR/kaggle_run.log"

# Patch the notebookwith metadata.kernelspec block because
# Kaggle's papermill runner requires to know which Jupyter kernel (python3) to execute
NOTEBOOK_FILE="$KERNEL_PATH/$(jq -r '.code_file' "$KERNEL_PATH/kernel-metadata.json")"

python3 - "$NOTEBOOK_FILE" <<'EOF'
import json, sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    nb = json.load(f)

meta = nb.setdefault("metadata", {})
if "kernelspec" not in meta or "name" not in meta["kernelspec"]:
    meta["kernelspec"] = {
        "display_name": "Python 3",
        "language": "python",
        "name": "python3",
    }
    meta.setdefault("language_info", {"name": "python"})
    with open(path, "w", encoding="utf-8") as f:
        json.dump(nb, f, indent=1)
EOF

if [[ -z "${KAGGLE_API_TOKEN:-}" ]]; then
    echo "KAGGLE_API_TOKEN is missing"
    exit 1
fi

# submit the notebook to kaggle
$KAGGLE kernels push -p "$KERNEL_PATH" | tee -a "$LOG_FILE"

# Give Kaggle's API time to register the new run before polling
sleep 10

while true; do
    # Prevent transient Kaggle API JSON errors from killing the script under set -e
    STATUS=$($KAGGLE kernels status "$KERNEL_ID" 2>&1 || true)
    TIMESTAMP=$(date '+%Y-%m-%d %H-%M-%S')
    echo "[$TIMESTAMP] $STATUS" | tee -a "$LOG_FILE"

    if [[ "${STATUS,,}" == *"complete"* ]]; then
        echo "[$TIMESTAMP] Run complete. Pulling notebook and outputs..." | tee -a "$LOG_FILE"
        $KAGGLE kernels pull "$KERNEL_ID" -p "$RUN_DIR" | tee -a "$LOG_FILE"
        $KAGGLE kernels output "$KERNEL_ID" -p "$RUN_DIR" | tee -a "$LOG_FILE"
        break
    elif [[ "${STATUS,,}" == *"error"* ]]; then
        echo "[$TIMESTAMP] Run failed. Pulling logs..." | tee -a "$LOG_FILE"
        $KAGGLE kernels output "$KERNEL_ID" -p "$RUN_DIR" | tee -a "$LOG_FILE"
        exit 1
    elif [[ "${STATUS,,}" == *"cancel"* ]]; then
        echo "[$TIMESTAMP] Run cancelled. Pulling logs..." | tee -a "$LOG_FILE"
        $KAGGLE kernels output "$KERNEL_ID" -p "$RUN_DIR" | tee -a "$LOG_FILE"
        exit 1
    fi

    sleep "$POLL_SECONDS"
done

