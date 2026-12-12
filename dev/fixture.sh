#!/usr/bin/env bash
# (Re)create the sample repo the action runs on: main, a PR branch "feature" that edits area(),
# and a later commit on main that the PR doesn't have (to exercise the merge base).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$here/work/sample"
rm -rf "$repo" && mkdir -p "$repo/tests" "$repo/.github/workflows"
cd "$repo"
git init -q -b main
git config user.email dev@example.com && git config user.name dev
git remote add origin https://github.com/dev/sample.git   # never fetched; names the repo for act
cp "$here/sample-workflow.yml" .github/workflows/tests.yml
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
