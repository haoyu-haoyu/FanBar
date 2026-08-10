#!/bin/bash
# Behavioural checks for the config model. Each one is a defect that shipped.
#
# Compiled by hand rather than as an xcodegen target: the app target is a
# GUI bundle and these need to run headless in a couple of seconds.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
swiftc -O App/Model.swift App/Config.swift App/Profiles.swift \
       Tests/behaviour/main.swift -o /tmp/fanbar-behaviour
/tmp/fanbar-behaviour
