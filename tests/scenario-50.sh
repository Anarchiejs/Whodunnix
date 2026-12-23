#!/bin/sh
# Critère de réussite de la version 1 : un réglage cassé volontairement parmi 50
# changements est trouvé puis réparé, quelle que soit sa position.
# Usage : scenario-50.sh PROGRAMME DOSSIER_VIDE
set -eu
if [ "${3:-}" = "" ]; then
    mkdir -p "$2"
    seq 50 | xargs -P 6 -I{} sh "$0" "$(realpath "$1")" "$(realpath "$2")" {}
    echo "scénario : 50 positions sur 50 trouvées et réparées"
    exit
fi

programme=$1; position=$3
export HOME="$2/$position/maison" XDG_RUNTIME_DIR="$2/$position/execution"
unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME DISPLAY WAYLAND_DISPLAY XAUTHORITY
config="$HOME/.config"
mkdir -p "$config"; mkdir -m 700 "$XDG_RUNTIME_DIR"
echec() { echo "ÉCHEC (position $position) : $1" >&2; exit 255; }
empreinte() { (cd "$config" && find . -type f -exec sha256sum {} \; | sort | sha256sum); }

for i in $(seq 50); do mkdir -p "$config/app$i"; echo "ancien $i" > "$config/app$i/reglages.conf"; done
"$programme" repere "tout va bien" > /dev/null
debut=$(date +%s%N); sleep 0.1
for i in $(seq 50); do
    fichier="$config/app$i/reglages.conf"
    echo "nouveau $i" > "$fichier"
    [ "$i" -ne "$position" ] || echo "casse = oui" >> "$fichier"
    # Une date par changement, à une milliseconde d'écart : la position est exacte.
    t=$((debut + i * 1000000))
    touch -d "@$((t / 1000000000)).$(printf %09d $((t % 1000000000)))" "$fichier"
done
avant=$(empreinte)

test='! grep -qs "casse = oui" ~/.config/app*/reglages.conf'
sortie=$("$programme" enquete temoin --depuis repere --test "$test" 2>&1) || echec "$sortie"
[ "$(empreinte)" = "$avant" ] || echec "l'enquête a modifié les vrais réglages"
printf '%s\n' "$sortie" | grep -q "^50 changements depuis" || echec "$sortie"
printf '%s\n' "$sortie" | grep -q "^Coupable : app$position/reglages.conf, modifié" || echec "$sortie"
printf '%s\n' "$sortie" | grep -q "^Vérifié" || echec "non vérifié : $sortie"
recherches=$(printf '%s\n' "$sortie" | grep -c "Recherche :")
[ "$recherches" -le 6 ] || echec "$recherches essais de recherche"
[ "$(printf '%s\n' "$sortie" | grep -c '^Essai ')" -le 9 ] || echec "trop d'essais : $sortie"

numero=$(printf '%s\n' "$sortie" | sed -n 's/^Pour remettre.* restaurer \([0-9]*\)$/\1/p')
"$programme" restaurer "$numero" --oui > /dev/null 2>&1 || echec "réparation refusée"
sh -c "$test" || echec "toujours cassé après la réparation"
[ "$(cat "$config/app$position/reglages.conf")" = "ancien $position" ] || echec "mauvaise version remise"
[ "$(grep -l nouveau "$config"/app*/reglages.conf | wc -l)" -eq 49 ] || echec "d'autres réglages ont été touchés"
