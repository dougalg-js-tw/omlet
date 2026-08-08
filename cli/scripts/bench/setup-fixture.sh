#!/bin/bash
# Download + git-init a real-world repo to use as an analyze benchmark corpus.
# Idempotent: skips download and git init if already done.
#
# Usage: setup-fixture.sh <name> <github-url> <commit>

set -euo pipefail

name=$1
repo_url=$2
commit=$3

base_repo_dir=${OMLET_BENCH_REPOS:-$HOME/omlet-test-repos}
download_dir=${OMLET_BENCH_DOWNLOADS:-$HOME/omlet-github-downloads}

mkdir -p "$base_repo_dir" "$download_dir"

tarball_path=$download_dir/$name-$commit.tar.gz
repo_parent=$base_repo_dir/$name

if [ ! -f "$tarball_path" ]; then
    echo "[$name] downloading $repo_url@$commit"
    curl -fsSL "$repo_url/archive/$commit.tar.gz" -o "$tarball_path.part"
    mv "$tarball_path.part" "$tarball_path"
else
    echo "[$name] tarball already present"
fi

if [ ! -d "$repo_parent" ]; then
    echo "[$name] extracting"
    mkdir -p "$repo_parent"
    tar -xzf "$tarball_path" -C "$repo_parent"
else
    echo "[$name] already extracted"
fi

# Tarball contains a single top-level dir: <repo>-<commit>
repo_path=$(find "$repo_parent" -mindepth 1 -maxdepth 1 -type d | head -1)

if [ ! -d "$repo_path/.git" ]; then
    echo "[$name] git init + initial commit (needed for file-date lookup)"
    (
        cd "$repo_path"
        git init -q .
        git config core.autocrlf false
        git config core.longpaths true
        git config user.name "Omlet Bench"
        git config user.email "omlet-bench@omlet.local"
        git add -A
        git commit -q -m 'Initial commit'
    )
else
    echo "[$name] git already initialised"
fi

echo "[$name] READY: $repo_path"
echo "$repo_path"
