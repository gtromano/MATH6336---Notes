#!/usr/bin/env bash
# Render the notes, commit, and push to master; GitHub then publishes the site.
#
#   ./publish.sh                    render, commit everything, push (asks before committing)
#   ./publish.sh "Fix typo in 8.2"  the same, with your own commit message
#   ./publish.sh -n                 render and check only: show what would be published
#   ./publish.sh -y                 do not ask before committing
#   ./publish.sh -w                 after pushing, wait until GitHub has rebuilt the site
#
# What happens:
#   1. a full `quarto render` (HTML and PDF) runs the R code of every chapter edited since
#      the last render and saves its results in _freeze/;
#   2. a check that _freeze/ matches every chapter, for both formats (this is what GitHub needs);
#   3. `git add -A`, commit, push to origin master;
#   4. on GitHub, .github/workflows/publish.yml rebuilds the site from _freeze/ (without running the R code)
#      and pushes it to the gh-pages branch, which GitHub Pages serves. If that build fails,
#      GitHub emails you and the site keeps its previous version.
set -euo pipefail
cd "$(dirname "$0")"

dry_run=false yes=false wait=false message=""
while [ $# -gt 0 ]; do
  case $1 in
    -n|--dry-run) dry_run=true ;;
    -y|--yes)     yes=true ;;
    -w|--wait)    wait=true ;;
    -h|--help)    sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*)           echo "Unknown option: $1 (see ./publish.sh --help)" >&2; exit 2 ;;
    *)            message=$1 ;;
  esac
  shift
done

say()  { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
fail() { printf '\n\033[31mStopped: %s\033[0m\n' "$*" >&2; exit 1; }

# --- Quarto: the system-wide install (on PATH), else the copy bundled with RStudio or Positron.
#     Use another one with QUARTO=/path/to/quarto ./publish.sh ----------------------------------
if [ -z "${QUARTO:-}" ]; then
  for q in "$(command -v quarto || true)" \
           /usr/lib/rstudio/resources/app/bin/quarto/bin/quarto \
           /usr/share/positron/resources/app/quarto/bin/quarto; do
    if [ -n "$q" ] && [ -x "$q" ]; then QUARTO=$q; break; fi
  done
fi
[ -n "${QUARTO:-}" ] || fail "Quarto not found: set QUARTO=/path/to/quarto"

# GitHub builds with the version pinned in the workflow; a different local version usually
# works, but say so (RStudio updates bring new Quarto versions).
local_version=$("$QUARTO" --version)
ci_version=$(sed -n 's/^ *version: *\([0-9.]*\).*/\1/p' .github/workflows/publish.yml | head -1)
if [ -n "$ci_version" ] && [ "$local_version" != "$ci_version" ]; then
  echo "Note: local Quarto is $local_version, GitHub uses $ci_version (version: in .github/workflows/publish.yml)."
fi

# --- Git: on master, and not behind GitHub -----------------------------------------------------
branch=$(git symbolic-ref --short HEAD)
[ "$branch" = master ] || fail "you are on branch '$branch': switch to master first."
say "Checking GitHub for changes you do not have"
git fetch --quiet origin master
[ -z "$(git rev-list HEAD..origin/master)" ] ||
  fail "GitHub has commits you do not have (edited on the website or on another computer?).
Run 'git pull' first, then publish again."

# --- 1. Render ---------------------------------------------------------------------------------
say "Rendering the book (HTML and PDF)"
"$QUARTO" render

# --- 2. Check: GitHub has no R, so every chapter with R code needs results in _freeze/ that
#        were computed from its current source (Quarto keeps the source's md5 in "hash"). -------
say "Checking _freeze/ against the chapters"
stale=""
for f in *.qmd; do
  grep -qE '^```\{r|`r ' "$f" || continue          # no R code: nothing to freeze
  for fmt in html tex; do                         # one file per output format (HTML, PDF)
    json=_freeze/${f%.qmd}/execute-results/$fmt.json
    frozen=$(sed -n 's/^ *"hash": *"\([0-9a-f]*\)".*/\1/p' "$json" 2>/dev/null | head -1 || true)
    [ "$frozen" = "$(md5sum < "$f" | cut -d' ' -f1)" ] || stale="$stale $f($fmt)"
  done
done
[ -z "$stale" ] || fail "_freeze/ is out of date for:$stale
Was a file saved while the book was rendering? Run ./publish.sh again."
echo "OK: every chapter is frozen for HTML and PDF."

# --- 3. Commit and push ------------------------------------------------------------------------
changes=$(git status --porcelain --untracked-files=all -- . ':(exclude)_freeze')
n_freeze=$(git status --porcelain --untracked-files=all -- _freeze | wc -l)
unpushed=$(git log --oneline origin/master..HEAD)

if [ -z "$changes" ] && [ "$n_freeze" -eq 0 ] && [ -z "$unpushed" ]; then
  say "Nothing new to publish: GitHub already has this version."
  exit 0
fi

if [ -z "$message" ]; then          # default message: the chapters that changed
  chapters=$(git status --porcelain --untracked-files=all -- '*.qmd' | awk '{print $NF}' |
             sed 's/\.qmd$//' | paste -sd, - | sed 's/,/, /g')
  message="Update ${chapters:-the notes}"
fi

say "To publish"
[ -z "$unpushed" ] || { echo "Commits not yet on GitHub:"; echo "$unpushed" | sed 's/^/  /'; }
if [ -n "$changes" ] || [ "$n_freeze" -gt 0 ]; then
  echo "New commit \"$message\" with:"
  [ -z "$changes" ] || echo "$changes" | sed 's/^/ /'
  [ "$n_freeze" -eq 0 ] || echo "  _freeze/: $n_freeze files (computed results)"
fi

if $dry_run; then
  say "Dry run: nothing committed or pushed."
  exit 0
fi
if ! $yes && [ -t 0 ]; then
  read -r -p $'\nCommit and push? [Y/n] ' answer
  case $answer in [nN]*) echo "Nothing committed."; exit 0 ;; esac
fi

if [ -n "$changes" ] || [ "$n_freeze" -gt 0 ]; then
  git add -A
  git commit --quiet -m "$message"
fi
pages_before=$(git ls-remote origin refs/heads/gh-pages 2>/dev/null | cut -f1 || true)
say "Pushing to GitHub"
git push origin master

# --- 4. GitHub builds and publishes ------------------------------------------------------------
remote=$(git remote get-url origin)
slug=$(echo "$remote" | sed -E 's#^.*github\.com[:/]##; s#\.git$##')
owner=${slug%%/*} repo=${slug#*/}
site="https://$(echo "$owner" | tr '[:upper:]' '[:lower:]').github.io/$repo/"
actions="https://github.com/$slug/actions"

if ! $wait; then
  say "Pushed. GitHub is building the site (2-4 minutes): $actions"
  echo "Then it is live at $site"
  exit 0
fi

say "Pushed. Waiting for GitHub to build the site (usually 2-4 minutes; progress: $actions)"
for _ in $(seq 1 40); do           # up to 40 x 15 s = 10 minutes
  sleep 15
  if [ "$(git ls-remote origin refs/heads/gh-pages 2>/dev/null | cut -f1 || true)" != "$pages_before" ]; then
    say "Site rebuilt. It is live within a minute at $site"
    exit 0
  fi
  printf '.'
done
fail "no new site after 10 minutes: the build probably failed. See $actions"
