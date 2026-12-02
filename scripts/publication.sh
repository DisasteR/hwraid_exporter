#!/bin/sh
# Copyright 2026 Benjamin Saiz
# SPDX-License-Identifier: Apache-2.0
#
# publication.sh <étape> : étapes de .github/workflows/release.yml, exécutables en local. L'image
# est construite et poussée dans un registre de préparation (STAGE, interne au job), essayée et
# extraite là, et seule cette empreinte est copiée vers le dépôt publié (PUB) : les octets publiés
# sont ceux essayés, et PUB ne reçoit rien qui n'ait été essayé. Un tag publié n'est jamais
# remplacé.
#
# Environnement : STAGE et PUB (dépôts d'image), TAG (tag git vX.Y.Z), REV (commit), PUBLISH
# (true pour une vraie publication : contrôles du tag, de main, du CHANGELOG et de la
# publication GitHub), OUT (répertoire, dist par défaut).
#
# Limites : un registre n'offre pas d'écriture conditionnelle ; un tag écrit par un tiers entre
# la lecture et l'écriture de publish (quelques millisecondes) serait écrasé ; seul ce workflow
# écrit dans PUB. Un brouillon de publication GitHub laissé par un envoi interrompu arrête la
# publication jusqu'à sa suppression à la main. Les images des publications antérieures à ce
# workflow sont refusées, jamais reprises.
#
#   check    format du tag ; en publication : tag sur REV, REV sur main, CHANGELOG, pas de
#            publication GitHub
#   state    new, ou resume si PUB:TAG existe pour REV (refus pour un autre commit)
#   build    construit linux/amd64 avec SBOM et provenance, pousse STAGE par empreinte
#   verify   essai au profil du NAS (sans carte), binaire, licences, unité systemd, SHA256SUMS
#   publish  tague TAG dans PUB sur l'empreinte essayée (idempotent)
#   notes    notes de publication : section du CHANGELOG et empreinte de l'image
#   tagged   le tag git distant désigne toujours REV, et pas de publication GitHub (juste avant
#            la copie vers PUB et juste avant la publication GitHub)
set -eu
step=${1:?usage : publication.sh check|state|build|verify|publish|notes|tagged}
: "${STAGE:?}" "${PUB:?}" "${TAG:?}" "${REV:?}"
PUBLISH=${PUBLISH:-false} OUT=${OUT:-dist}
# Générateur de SBOM épinglé comme l'image BuildKit du constructeur (release.yml) ; hors
# Dependabot, à mettre à jour à la main avec elle.
SBOM_GENERATOR=docker/buildkit-syft-scanner:1.13.0@sha256:a190379321cf51fba8c284a1834555b55e7bf58d577d574db23370461defc430
mkdir -p "$OUT"

die() { echo "publication : $*" >&2; exit 1; }

# lookup REF : affiche l'empreinte de REF et rend 0 ; rend 3 seulement si le registre répond que
# REF n'existe pas. Toute autre réponse échoue avec un autre code (die, depuis un sous-shell
# quand elle est appelée en $(lookup ...)) : tout code autre que 0 et 3 est une erreur.
lookup() {
	if found=$(docker buildx imagetools inspect "$1" --format '{{.Manifest.Digest}}' 2>"$OUT/lookup.err"); then
		echo "$found"
		return 0
	fi
	[ "$(cat "$OUT/lookup.err")" = "ERROR: $1: not found" ] || die "réponse inattendue du registre pour $1 : $(cat "$OUT/lookup.err")"
	return 3
}

# amd64_digest DÉPÔT EMPREINTE : manifeste linux/amd64 d'un index, ou l'empreinte elle-même pour
# une image à manifeste unique (versions publiées avant le passage à buildx).
amd64_digest() {
	raw=$(docker buildx imagetools inspect --raw "$1@$2") || die "lecture impossible de $1@$2"
	mt=$(echo "$raw" | jq -er .mediaType) || die "type de média illisible pour $1@$2"
	case $mt in
	application/vnd.oci.image.index.v1+json | application/vnd.docker.distribution.manifest.list.v2+json)
		echo "$raw" | jq -er '.manifests[] | select(.platform.os == "linux" and .platform.architecture == "amd64") | .digest' ||
			die "pas de manifeste linux/amd64 dans $1@$2" ;;
	application/vnd.oci.image.manifest.v1+json | application/vnd.docker.distribution.manifest.v2+json)
		echo "$2" ;;
	*)
		die "type de média inattendu pour $1@$2 : $mt" ;;
	esac
}

# no_release : échoue si une publication GitHub, brouillon compris, existe pour TAG, ou si une
# des trois sources ne répond pas. La liste REST des publications est servie depuis un cache
# (plus de 9 min de retard observées le 2026-12-02 après une publication) : la lecture directe
# du tag (publiée seulement) et la liste GraphQL triée par date de création (brouillons
# compris ; à jour le 2026-12-02, alors que la même liste sans tri explicite était aussi en
# retard) la complètent. Une source qui voit TAG suffit ; une erreur n'est jamais prise pour
# une absence (pas de gh release view, qui peut changer une erreur du serveur en « release not
# found »).
no_release() {
	if gh api "repos/{owner}/{repo}/releases/tags/$TAG" --jq .tag_name >/dev/null 2>"$OUT/release.err"; then
		die "la publication GitHub $TAG existe déjà"
	fi
	grep -q '(HTTP 404)' "$OUT/release.err" ||
		die "lecture impossible de la publication GitHub $TAG : $(cat "$OUT/release.err")"
	repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner) || die "dépôt GitHub illisible"
	# shellcheck disable=SC2016 # variables GraphQL, pas du shell
	gql=$(gh api graphql --paginate -f owner="${repo%%/*}" -f name="${repo#*/}" -f query='
query($owner: String!, $name: String!, $endCursor: String) {
  repository(owner: $owner, name: $name) {
    releases(first: 100, after: $endCursor, orderBy: {field: CREATED_AT, direction: DESC}) {
      nodes { tagName isDraft }
      pageInfo { hasNextPage endCursor }
    }
  }
}' --jq ".data.repository.releases.nodes[] | select(.tagName == \"$TAG\") | .isDraft") ||
		die "lecture impossible des publications GitHub (GraphQL)"
	rest=$(gh api --paginate 'repos/{owner}/{repo}/releases' --jq ".[] | select(.tag_name == \"$TAG\") | .draft") ||
		die "lecture impossible des publications GitHub"
	case "$gql $rest" in
	*true*) die "un brouillon de publication GitHub $TAG existe (envoi interrompu) : le supprimer, puis relancer" ;;
	*false*) die "la publication GitHub $TAG existe déjà" ;;
	esac
	[ -z "$gql$rest" ] || die "réponse inattendue sur les publications GitHub $TAG : $gql $rest"
}

# revision DÉPÔT EMPREINTE : label org.opencontainers.image.revision d'un manifeste.
revision() {
	docker pull -q "$1@$2" >/dev/null || die "téléchargement impossible de $1@$2"
	docker inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$1@$2" ||
		die "inspection impossible de $1@$2"
}

case $step in
check)
	echo "$TAG" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$' || die "le tag $TAG n'est pas vX.Y.Z"
	[ "$PUBLISH" = true ] || { echo "répétition : contrôles du tag, de main, du CHANGELOG et de la publication sautés"; exit 0; }
	tagrev=$(git rev-parse "$TAG^{commit}") || die "pas de tag $TAG dans la copie"
	[ "$tagrev" = "$REV" ] || die "le tag $TAG désigne $tagrev, pas $REV"
	git merge-base --is-ancestor "$REV" origin/main || die "$REV n'est pas sur main"
	grep -q "^## $TAG " CHANGELOG.md || die "pas d'entrée ## $TAG dans CHANGELOG.md"
	no_release
	;;
state)
	rc=0
	d=$(lookup "$PUB:$TAG") || rc=$?
	if [ "$rc" = 0 ]; then
		m=$(amd64_digest "$PUB" "$d")
		rev=$(revision "$PUB" "$m")
		[ "$rev" = "$REV" ] || die "$PUB:$TAG existe pour le commit $rev, pas $REV : refus"
		echo "$d" >"$OUT/digest"
		echo "$PUB" >"$OUT/source"
		echo resume
	elif [ "$rc" = 3 ]; then
		echo new
	else
		exit 1
	fi
	;;
build)
	docker buildx build --platform linux/amd64 \
		--build-arg VERSION="$TAG" --build-arg REVISION="$REV" --sbom="generator=$SBOM_GENERATOR" --provenance=mode=max \
		--output "type=image,name=$STAGE,push-by-digest=true,name-canonical=true,push=true" \
		--metadata-file "$OUT/build.json" .
	jq -er '."containerimage.digest"' "$OUT/build.json" >"$OUT/digest"
	echo "$STAGE" >"$OUT/source"
	echo "préparée par empreinte : $STAGE@$(cat "$OUT/digest")"
	;;
verify)
	src=$(cat "$OUT/source") && d=$(cat "$OUT/digest")
	m=$(amd64_digest "$src" "$d")
	rev=$(revision "$src" "$m")
	[ "$rev" = "$REV" ] || die "l'image est construite depuis $rev, pas $REV"
	rm -f "$OUT/m.txt"
	docker run -d --name publication-essai --read-only \
		--cap-drop ALL --cap-add MKNOD --cap-add CHOWN --cap-add SETUID --cap-add SETGID --cap-add SETPCAP --cap-add SYS_RAWIO \
		--device-cgroup-rule 'c *:* r' --security-opt no-new-privileges \
		-p 127.0.0.1:9800:9799 "$src@$m" >/dev/null
	trap 'docker rm -f publication-essai >/dev/null 2>&1' EXIT
	# Seule une réponse complète compte : un téléchargement en échec ou tronqué laisse got vide.
	got=""
	for _ in $(seq 1 20); do
		if curl -fsS http://127.0.0.1:9800/metrics >"$OUT/m.txt" 2>/dev/null && grep -q '^hwraid_snapshot_ready 1$' "$OUT/m.txt"; then
			got=1
			break
		fi
		sleep 0.5
	done
	[ -n "$got" ] || die "essai : /metrics sans réponse complète prête"
	docker logs publication-essai
	grep -qx 'hwraid_snapshot_ready 1' "$OUT/m.txt" || die "essai : snapshot non prêt"
	grep -q "^hwraid_exporter_build_info{version=\"$TAG\",revision=\"$REV\"," "$OUT/m.txt" || die "essai : build_info"
	pid=$(docker inspect -f '{{.State.Pid}}' publication-essai) || die "essai : PID introuvable"
	grep -qE '^Uid:\s+65534\s+65534\s+65534\s+65534$' "/proc/$pid/status" || die "essai : UID"
	grep -qE '^NoNewPrivs:\s+1$' "/proc/$pid/status" || die "essai : NoNewPrivs"
	id=$(docker create "$src@$m") || die "création impossible du conteneur"
	docker cp "$id:/hwraid-exporter" "$OUT/hwraid-exporter-$TAG-linux-amd64" || die "pas de binaire dans l'image"
	# Licences de ce qui est compilé dans le binaire (mêmes fichiers que /licenses dans l'image).
	rm -rf "$OUT/licenses"
	docker cp "$id:/licenses" "$OUT/licenses" || die "pas de /licenses dans l'image"
	docker rm "$id" >/dev/null
	test -f "$OUT/licenses/hwraid_exporter/LICENSE" || die "pas de licence du projet dans l'image"
	test -f "$OUT/licenses/go/LICENSE" || die "pas de licence de Go dans l'image"
	tar -C "$OUT" -czf "$OUT/hwraid-exporter-$TAG-licenses.tar.gz" licenses
	ver=$("$OUT/hwraid-exporter-$TAG-linux-amd64" version) || die "binaire : version en échec"
	[ "$ver" = "$TAG" ] || die "le binaire annonce $ver, pas $TAG"
	# Unité systemd du tag, pour une installation sans les sources.
	cp deploy/systemd/hwraid-exporter.service "$OUT/hwraid-exporter.service"
	(cd "$OUT" && sha256sum hwraid-exporter-*-linux-amd64 hwraid-exporter-*-licenses.tar.gz hwraid-exporter.service >SHA256SUMS && cat SHA256SUMS)
	;;
publish)
	src=$(cat "$OUT/source") && d=$(cat "$OUT/digest")
	rc=0
	cur=$(lookup "$PUB:$TAG") || rc=$?
	if [ "$rc" = 0 ]; then
		[ "$cur" = "$d" ] || die "$PUB:$TAG vaut $cur, pas l'empreinte essayée $d : refus"
		echo "$PUB:$TAG déjà sur $d"
		exit 0
	fi
	[ "$rc" = 3 ] || exit 1
	docker buildx imagetools create -t "$PUB:$TAG" "$src@$d" || die "pose du tag $PUB:$TAG impossible"
	cur=$(lookup "$PUB:$TAG") || die "$PUB:$TAG absent après la pose du tag"
	[ "$cur" = "$d" ] || die "$PUB:$TAG vaut $cur après la pose du tag, pas $d"
	;;
notes)
	sect=$TAG
	# Répétition : la première section, quelle qu'elle soit.
	[ "$PUBLISH" = true ] || sect=$(grep -m1 '^## v' CHANGELOG.md | awk '{print $2}')
	awk -v t="## $sect " 'index($0, t) == 1 {f = 1; next} /^## / {f = 0} f' CHANGELOG.md >"$OUT/notes.md"
	[ -s "$OUT/notes.md" ] || die "notes vides pour $sect"
	d=$(cat "$OUT/digest")
	raw=$(docker buildx imagetools inspect --raw "$PUB@$d") || die "lecture impossible de $PUB@$d"
	att=$(echo "$raw" | jq '[.manifests[]? | select(.annotations["vnd.docker.reference.type"] == "attestation-manifest")] | length')
	extra=""
	[ "$att" -gt 0 ] && extra=" ; SBOM et provenance jointes"
	printf '\nImage : `%s@%s` (linux/amd64%s)\n' "$PUB" "$d" "$extra" >>"$OUT/notes.md"
	cat "$OUT/notes.md"
	;;
tagged)
	refs=$(git ls-remote --exit-code origin "refs/tags/$TAG" "refs/tags/$TAG^{}") || die "lecture impossible du tag distant $TAG"
	# Un tag annoté donne son commit en <tag>^{} ; un tag léger le désigne directement.
	remote=$(echo "$refs" | awk -v p="refs/tags/$TAG^{}" '$2 == p {print $1}')
	[ -n "$remote" ] || remote=$(echo "$refs" | awk -v p="refs/tags/$TAG" '$2 == p {print $1}')
	[ "$remote" = "$REV" ] || die "le tag distant $TAG désigne maintenant $remote, pas $REV"
	no_release
	;;
*)
	die "étape inconnue : $step"
	;;
esac
