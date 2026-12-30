#!/bin/sh
# The version, from `git describe`: the last tag v1.1.0 and 163 commits since make 1.1.163.
# Three numbers, because the App Store takes nothing else.
#
#   tools/version.sh           prints it
#   tools/version.sh --write   puts it into Config/version.xcconfig, which the build reads,
#                              with the commit and, unless it is main, the branch.
#                              The scheme does that before every build.
cd "$(dirname "$0")/.." || exit 1
version=$(git describe --tags --long --match 'v[0-9]*.[0-9]*.[0-9]*' 2>/dev/null |
  sed -nE 's/^v([0-9]+\.[0-9]+)\.([0-9]+)-([0-9]+)-g[0-9a-f]+$/\1 \2 \3/p' |
  awk '{ print $1 "." $2 + $3 }')
# Without git or its tags, MARKETING_VERSION in project.yml counts.
[ -n "$version" ] || version=$(sed -nE 's/^ *MARKETING_VERSION: *([0-9.]+).*/\1/p' project.yml)
[ "$1" = --write ] || { echo "$version"; exit; }
branch=$(git symbolic-ref --quiet --short HEAD 2>/dev/null)
[ "$branch" = main ] && branch=
line="MARKETING_VERSION = $version
SCREC_BRANCH = $branch
SCREC_COMMIT = $(git rev-parse --verify --quiet HEAD 2>/dev/null)"
file=Config/version.xcconfig
[ "$(cat $file 2>/dev/null)" = "$line" ] || echo "$line" > $file
