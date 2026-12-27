#!/bin/bash
# Run after Scripts/zig.sh test. Uses only generated photographs.
set -euo pipefail
cd "$(dirname "$0")/.."
exec .build/release/Checks --brush-timing
