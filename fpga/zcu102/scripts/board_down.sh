#!/usr/bin/env bash
# Keep hardware access opt-in. Dry runs with --check-board verify ownership and
# idle clients using the same checks as teardown, without touching the CSRs.
set -euo pipefail
HERE="$(cd -- "$(dirname -- "$0")" && pwd -P)"
PYTHON="${PYTHON:-python3}"
EXECUTE=0
CHECK_BOARD=0
ARGS=()
while (($#)); do
    case "$1" in
        --execute) EXECUTE=1; shift ;;
        --dry-run) EXECUTE=0; shift ;;
        --check-board) CHECK_BOARD=1; shift ;;
        --restore-zocl-dtso)
            (($# >= 2)) || exit 2
            ARGS+=("$1" "$2")
            shift 2 ;;
        --help|-h)
            echo "Usage: board_down.sh --dry-run [--check-board] | --execute [--restore-zocl-dtso FILE]"
            exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
done
unset PYTHONOPTIMIZE OPENNPU_HW_LOCK_FD
if (( EXECUTE )); then
    [[ "$(id -u)" == 0 && "${ALLOW_SYNTHETIC_ROOTS_FOR_TEST:-0}" == 0 ]] || {
        echo "Execution requires a root shell on the board." >&2
        exit 1
    }
    ARGS+=(--execute)
elif (( ! CHECK_BOARD )); then
    echo "Would verify ownership and idle DMA, remove the overlay, unload only opennpu_mem, retire firmware and optionally restore the prior overlay."
    exit 0
fi
exec "$PYTHON" -B "$HERE/board_guard.py" "${ARGS[@]}"
