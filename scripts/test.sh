#!/bin/bash
# Test entry point. This machine has no Xcode, and the Command Line Tools'
# Testing.framework is incomplete (no _TestingInternals), so tests run as a
# plain executable with a micro-harness instead of `swift test`.
set -euo pipefail
cd "$(dirname "$0")/.."
exec swift run ClaudeMeterTestRunner "$@"
