#!/bin/sh
# Copyright 2026 Benjamin Saiz
# SPDX-License-Identifier: Apache-2.0
#
# collect-licenses.sh <package> <dest>: copies the licence and notice files of everything compiled
# into <package> to <dest>/<module>@<version>/, including files below a module root that cover
# vendored code. Fails when a module has none.
set -eu
pkg=$1 dest=$2
# Capturé d'abord : un échec de go list doit arrêter le script, pas donner une liste vide.
deps=$(go list -deps -f '{{with .Module}}{{if not .Main}}{{.Path}}@{{.Version}} {{.Dir}}{{end}}{{end}} {{.Dir}}' "$pkg")
mods=$(go list -deps -f '{{with .Module}}{{if not .Main}}{{.Path}}@{{.Version}}{{end}}{{end}}' "$pkg")
echo "$deps" |
	while read -r mod root dir; do
		[ -n "$dir" ] || continue
		# Package directory up to its module root.
		d=$dir
		while :; do
			for f in "$d"/LICENSE* "$d"/NOTICE* "$d"/COPYING*; do
				[ -f "$f" ] || continue
				rel=${f#"$root"/}
				mkdir -p "$dest/$mod/$(dirname "$rel")"
				[ -e "$dest/$mod/$rel" ] || cp "$f" "$dest/$mod/$rel" # several packages share a module
			done
			[ "$d" = "$root" ] && break
			d=$(dirname "$d")
		done
	done
# Affecté d'abord : un échec de sort arrête alors le script (pas dans la liste du for).
mods=$(echo "$mods" | sort -u)
for mod in $mods; do
	ls "$dest/$mod" >/dev/null 2>&1 || { echo "no licence file for $mod" >&2; exit 1; }
done
