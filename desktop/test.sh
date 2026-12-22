#!/bin/bash
set -euo pipefail
CDPATH='' cd -P -- "$(dirname -- "$0")/.."
# shellcheck source=desktop/native-env.sh
source desktop/native-env.sh
root=$(mktemp -d "${TMPDIR:-/tmp}/print-bridge-tests.XXXXXXXX")
trap 'rm -r -- "$root"' EXIT
export TMPDIR="$root"
swiftc "${swiftFlags[@]}" -typecheck desktop/Sources/*.swift

# Tests inject a fake relay or run a synthetic SSH peer on localhost. None
# read application settings, interpret a print command or contact a printer.
run_suite() {
    local name=$1
    shift
    local inputs=()
    for sourceName in "$@"; do
        inputs+=("desktop/Sources/$sourceName.swift")
    done
    swiftc "${swiftFlags[@]}" -O -whole-module-optimization \
        "${inputs[@]}" "desktop/Tests/$name.swift" -o "$root/$name"
    "$root/$name"
}

run_suite SettingsTests PrintModels SettingsModels SettingsStore
run_suite SelectionTests PageSelection PDFExport
run_suite PageRendererTests PrintModels SettingsModels PageRaster PageRenderer
run_suite SheetComposerTests PrintModels PDFExport PageRaster SheetComposer
run_suite SessionTests PrintModels SettingsModels SettingsStore PageSelection PDFExport PageRaster SheetComposer PrintSession
run_suite WindowsJobTests PrintModels SettingsModels WindowsJob
run_suite JobHistoryTests PrintModels SettingsModels JobHistory
run_suite SSHTransportTests PrintModels SettingsModels RelayTransport SSHTransport
run_suite EngineTests PrintModels SettingsModels SettingsStore PageRaster PageRenderer PDFExport PageSelection \
    RelayTransport SSHTransport JobHistory WindowsJob PrintRelay NativePrintEngine
