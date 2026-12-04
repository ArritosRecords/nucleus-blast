#!/bin/sh
# Nucleus Blast: build the server, then put its templates and its menu inventory where it looks for them.
# Nothing else is written. Run it again after a `git pull` to update.
set -eu
cd "$(dirname "$0")"

DATA="${NUCLEUS_BLAST_HOME:-$HOME/Library/Application Support/Nucleus Blast}"

swift build -c release --product nucleus-blast

mkdir -p "$DATA/Templates"
ditto Resources/Templates "$DATA/Templates"
cp Resources/menus-index.json "$DATA/menus-index.json"

echo
echo "Built:     $(pwd)/.build/release/nucleus-blast"
echo "Data in:   $DATA"
echo "Next:      .build/release/nucleus-blast --check"
