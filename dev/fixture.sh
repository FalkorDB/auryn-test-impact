#!/usr/bin/env bash
# (Re)create a repo the action runs on, under dev/work/<project>:
#   dev/fixture.sh            the small sample: main, a PR branch "feature" that edits area(), and a
#                             later commit on main the PR doesn't have (to exercise the merge base)
#   dev/fixture.sh zap        a real project, cloned from $SOURCES/<project> (the pilot checkouts):
#   dev/fixture.sh networkx   main = the upstream tip minus BACK commits (default 2), feature = the
#                             next real upstream commit; `act.sh pr-sync` then pushes the commit after
#                             it to the PR, until the upstream tip (kept as refs/dev/tip)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
project="${1:-sample}"
repo="$here/work/$project"
rm -rf "$repo"
if [ "$project" != sample ]; then
  src="${SOURCES:-$HOME/Dev/temp/tia-pilot}/$project"
  back="${BACK:-2}"
  git clone -q "$src" "$repo"
  cd "$repo"
  git config user.email dev@example.com && git config user.name dev
  git remote set-url origin "https://github.com/dev/$project.git"   # never fetched; names the repo
  tip=$(git rev-parse HEAD)
  git update-ref refs/dev/tip "$tip"
  git checkout -q -B main "HEAD~$back"
  # as actions/checkout leaves it: origin/<default branch> is the PR's base branch, nothing else
  git for-each-ref --format='%(refname)' refs/remotes | xargs -n1 git update-ref -d
  git update-ref refs/remotes/origin/main main
  git branch -f feature "$(git rev-list --first-parent --reverse main.."$tip" | head -1)"
  if [ -f .gitmodules ]; then  # fill submodules from the source checkout's own, no network
    git submodule init -q
    for sm in $(git config --file .gitmodules --get-regexp 'submodule\..*\.path' | awk '{print $2}'); do
      [ -e "$src/$sm/.git" ] && git config "submodule.$sm.url" "$src/$sm"
    done
    git -c protocol.file.allow=always submodule update -q --recursive
  fi
  echo "$project at $repo"; git log --oneline --first-parent -"$((back + 1))" "$tip"
  echo "main = $(git rev-parse --short main), feature = $(git rev-parse --short feature)"
  exit 0
fi
mkdir -p "$repo/tests"
cd "$repo"
git init -q -b main
git config user.email dev@example.com && git config user.name dev
git remote add origin https://github.com/dev/sample.git   # never fetched; names the repo for act
cat > pyproject.toml <<'P'
[tool.pytest.ini_options]
testpaths = ["tests"]
pythonpath = ["."]
P
cat > calc.py <<'P'
def add(a, b):
    return a + b


def mul(a, b):
    return a * b


def area(w, h):
    return mul(w, h)
P
cat > tests/test_calc.py <<'P'
from calc import add, area, mul


def test_add():
    assert add(2, 3) == 5


def test_mul():
    assert mul(2, 3) == 6


def test_area():
    assert area(2, 5) == 10
P
git add -A && git commit -qm "sample: calc"
git checkout -qb feature
sed -i '' 's/    return mul(w, h)/    return mul(h, w)/' calc.py
git commit -qam "feature: area() edit"
git checkout -q main
sed -i '' 's/    return a + b/    return b + a/' calc.py
git commit -qam "main: add() edit after the branch"
echo "sample repo at $repo"; git log --oneline --all --graph
