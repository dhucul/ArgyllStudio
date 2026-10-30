#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
if [[ ! -x "$PROJECT_DIR/dist/Argyll Studio.app/Contents/MacOS/ArgyllStudio" ]]; then
    bash "$PROJECT_DIR/scripts/build.sh"
fi
open "$PROJECT_DIR/dist/Argyll Studio.app"
