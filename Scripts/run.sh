#!/usr/bin/env zsh
set -euo pipefail

ROOT_DIR="${0:A:h:h}"
cd "$ROOT_DIR"

BUILD_CONFIG="${BUILD_CONFIG:-debug}" ./Scripts/build.sh
open "build/Leash.app"
