#!/usr/bin/env bash
# Check dependency-aware verification (ueber-deps.pl) against a full run.
#
# Runs on the CI runner (needs git and docker). BASEDIR may hold the
# dependency map of an earlier commit (deps.pl.gz and commit, restored from
# the Actions cache). If that commit is an ancestor of HEAD, the files changed
# since are selected on and compared with a full run (shadow mode: the full
# run of the verify jobs stays the gate; this job tests the selection and
# fails if it missed a check whose outcome changed). Otherwise it only
# records a map. Either way OUTDIR receives this commit's map for the cache.
#
# Usage: ueber-incremental.sh IMAGE BASEDIR OUTDIR
set -u
image=$1; base=$2; out=$3
mkdir -p "$out"
git rev-parse HEAD > "$out/commit"

have_base=no
if [ -s "$base/deps.pl.gz" ] && [ -s "$base/commit" ]; then
  b=$(cat "$base/commit")
  if git cat-file -e "$b^{commit}" 2>/dev/null && git merge-base --is-ancestor "$b" HEAD; then
    have_base=yes
    git diff --name-only --no-renames "$b" HEAD > "$out/changed.txt"
    gunzip -c "$base/deps.pl.gz" > "$out/base.pl"
    echo "Earlier map: commit ${b:0:7}; $(wc -l < "$out/changed.txt") files changed since."
  fi
fi

if [ "$have_base" = yes ]; then
  goal="ueberDeps:shadow('/out/base.pl','/out/changed.txt','/out/deps.pl','/out/incremental.md')"
else
  goal="ueberDeps:trace('/out/deps.pl')"
  printf '## Incremental verification\n\nNo dependency map of an ancestor commit was available, so this run only recorded one for the next push.\n' > "$out/incremental.md"
fi
docker run --rm -v "$PWD/$out:/out" "$image" swipl -q \
  -g "['.github/ci/ueber-deps.pl'],ueberDeps:load('main.pro'),$goal,halt" \
  -- session < /dev/null > "$out/incremental.log" 2>&1   # a failing goal exits 1
status=$?
sudo chown -R "$(id -u)" "$out" 2>/dev/null || true
[ -s "$out/deps.pl" ] && gzip -f "$out/deps.pl"
rm -f "$out/base.pl"
cat "$out/incremental.md" 2>/dev/null || echo "no report; see incremental.log"
exit $status
