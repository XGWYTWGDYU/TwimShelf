#!/bin/bash
# Swift-side regression checks for logic in Apple/Shared that has no unit-test target: each harness
# is compiled against the real source file, with small stand-ins for Core, the keychain and the
# model engine. Exits non-zero when a check fails.
set -euo pipefail
cd "$(dirname "$0")/../.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

swiftc -module-cache-path "$out/cache" -o "$out/key" scripts/checks/external_key_binding/main.swift Apple/Shared/AI/ExternalModels.swift Apple/Shared/L10n.swift
"$out/key"

swiftc -module-cache-path "$out/cache" -parse-as-library -o "$out/queue" Apple/Shared/L10n.swift scripts/checks/ai_queue_progress/main.swift Apple/Shared/AI/AutoTagger.swift Apple/Shared/LatestWork.swift
SCENARIO=unreadable "$out/queue"
SCENARIO=model "$out/queue"

python3 scripts/checks/frontend_contracts/run.py
python3 scripts/checks/icons.py
# every front end's version can be read, and Cargo.lock has the server's
python3 scripts/apply.py versions --check
# the bindings made from the core's header (core/include/tl_core.h) are current
python3 scripts/windows_bindings.py --check
python3 scripts/gen_web_bindings.py --check

# interface text: each app's catalog is complete, and every key its code uses is in it
python3 scripts/catalog.py check
