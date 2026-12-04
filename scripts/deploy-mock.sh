#!/usr/bin/env bash
# deploy-mock.sh [--new] [--list] <name> <folder>
#
# Copies a design mock into the mock pod (apps/mock), which serves it on https://mock.gemberkoekje.nl/<name>/.
# The volume isn't in Git; this script is how a mock gets there (docs/mock-site-plan.md).
#
# - Web files only (EXTS below), from <folder> and its subfolders. Everything else (notes, build scripts,
#   source photos in other formats) stays behind and is listed as skipped. Files and folders whose name
#   starts with a dot are left out without a word.
# - In a Git checkout, files that Git ignores never go, and are listed apart. A mock's .gitignore is how
#   private files beside it stay private: Kris/.gitignore keeps Kristoffer's own photos out of mock/img/,
#   and they must not reach the site either. New files that aren't committed yet do go.
# - The copy goes into /srv/.<name>.new first and then takes the place of /srv/<name>, so a file deleted
#   from <folder> disappears too, and nobody sees half an update.
# - A name that isn't on the volume yet needs --new: a new mock goes public, so the user says yes first
#   (docs/mock-site-plan.md, D5). An update to a mock that is already there needs no flag.
# - --list shows what would be copied and skipped, and copies nothing.
#
# Runs from Git Bash (or any bash) with kubectl pointed at the cluster.
set -euo pipefail
# Git Bash would turn the pod paths (/srv/...) into Windows paths
export MSYS_NO_PATHCONV=1

EXTS="html css js json webp jpg jpeg png gif svg ico woff woff2"

new=0
list=0
while [ $# -gt 0 ]; do
    case "$1" in
        --new) new=1; shift ;;
        --list) list=1; shift ;;
        -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
        -*) echo "unknown option: $1" >&2; exit 2 ;;
        *) break ;;
    esac
done
if [ $# -ne 2 ]; then
    echo "usage: $0 [--new] [--list] <name> <folder>" >&2
    exit 2
fi
name="$1"
folder="$2"
# The name becomes the folder and the first part of the address. /ready is Caddy's health check.
if ! [[ "$name" =~ ^[a-z0-9][a-z0-9-]*$ ]] || [ "$name" = ready ]; then
    echo "a name is lower-case letters, digits and dashes, and not 'ready': $name" >&2
    exit 2
fi
if [ ! -d "$folder" ]; then
    echo "no folder: $folder" >&2
    exit 2
fi
cd "$folder"

# The candidates: in a Git checkout, what Git tracks plus new files it doesn't ignore (paths relative to
# here, as ls-files gives them inside a subfolder); elsewhere, every file. Dot-files and dot-folders go
# out in both cases.
ignored=()
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    list_candidates() { git ls-files -z --cached --others --exclude-standard -- . | LC_ALL=C sort -zu; }
    while IFS= read -r -d '' f; do
        ignored+=("$f")
    done < <(git ls-files -z --others --ignored --exclude-standard -- . | LC_ALL=C sort -z)
else
    list_candidates() { find . -name '.?*' -prune -o -type f -print0 | LC_ALL=C sort -z; }
fi

files=()
skipped=()
while IFS= read -r -d '' f; do
    f="${f#./}"
    # A tracked file deleted from the folder is still in Git's list
    [ -f "$f" ] || continue
    case "/$f" in */.*) continue ;; esac
    ext="${f##*.}"
    ext="${ext,,}"
    if [[ "$f" == *.* && " $EXTS " == *" $ext "* ]]; then
        files+=("$f")
    else
        skipped+=("$f")
    fi
done < <(list_candidates)

if [ ${#files[@]} -eq 0 ]; then
    echo "no web files in $folder" >&2
    exit 1
fi
echo "copies ${#files[@]} file(s):"
printf '  %s\n' "${files[@]}"
if [ ${#skipped[@]} -gt 0 ]; then
    echo "skips:"
    printf '  %s\n' "${skipped[@]}"
fi
if [ ${#ignored[@]} -gt 0 ]; then
    echo "leaves out, ignored by Git:"
    printf '  %s\n' "${ignored[@]}"
fi
if [ "$list" = 1 ]; then
    exit 0
fi

pod="$(kubectl -n mock get pod -l app=mock --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')"
if [ -z "$pod" ]; then
    echo "no running mock pod" >&2
    exit 1
fi

# Answers "yes" or "no" on stdout. A failing `test -d` straight through kubectl would make kubectl print
# "command terminated with exit code 1", and couldn't be told apart from kubectl failing to reach the pod.
there="$(kubectl -n mock exec "$pod" -c caddy -- sh -c 'if [ -d "$1" ]; then echo yes; else echo no; fi' sh "/srv/$name")"
if [ "$there" = yes ]; then
    echo "updates https://mock.gemberkoekje.nl/$name/"
elif [ "$there" != no ]; then
    echo "couldn't tell whether '$name' is on the volume: $there" >&2
    exit 1
elif [ "$new" = 1 ]; then
    echo "adds a new mock: https://mock.gemberkoekje.nl/$name/"
else
    echo "'$name' isn't on mock.gemberkoekje.nl yet. A new mock goes public: ask first, then run with --new." >&2
    exit 1
fi

# Through tar rather than kubectl cp: kubectl cp reads "C:/..." as a pod name, copies one file at a
# time, and can't replace a folder in one step.
printf '%s\0' "${files[@]}" \
    | tar --null -T - --owner=0 --group=0 -cf - \
    | kubectl -n mock exec -i "$pod" -c caddy -- sh -c '
        set -e
        cd /srv
        rm -rf ".$1.new" ".$1.old"
        mkdir ".$1.new"
        tar -xf - -C ".$1.new"
        if [ -e "$1" ]; then mv "$1" ".$1.old"; fi
        mv ".$1.new" "$1"
        rm -rf ".$1.old"
    ' sh "$name"

echo "done: https://mock.gemberkoekje.nl/$name/"
