#!/bin/bash
# Deliberately not a builder any more.
#
# This used to compile the four root-level *.swift files by hand. Those files are
# no longer part of the project — project.yml globs App/ and Widget/ — but the
# script still succeeded, because that stale set was self-consistent, and wrote
# to the same /Applications path deploy.sh uses. Running it silently reverted the
# installed app by a whole feature generation.
echo "build.sh 已停用 —— 请使用 ./deploy.sh(基于 Xcode 工程)" >&2
exit 1
