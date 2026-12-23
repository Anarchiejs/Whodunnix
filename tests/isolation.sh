#!/bin/sh
# Vérifie le bac à sable avec l'application témoin, dans un faux dossier personnel.
# Usage : isolation.sh PROGRAMME DOSSIER_VIDE
set -eu
programme=$(realpath "$1")
ici=$(dirname "$(realpath "$0")")
mkdir -p "$2"
travail=$(realpath "$2")

export HOME="$travail/maison" XDG_RUNTIME_DIR="$travail/execution"
unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME DISPLAY WAYLAND_DISPLAY XAUTHORITY
config="$HOME/.config"
mkdir -p "$config/temoin" "$config/dconf" "$travail/cles"
mkdir -m 700 "$XDG_RUNTIME_DIR"

echec() { echo "ÉCHEC : $1" >&2; exit 1; }
attendre() { printf '%s\n' "$sortie" | grep -qxF -- "$1" || echec "« $1 » attendu, obtenu :
$sortie"; }
bureau() { printf "[org/temoin]\ncouleur='%s'\n" "$1" > "$travail/cles/a"; dconf compile "$config/dconf/user" "$travail/cles"; }
empreinte() { (cd "$HOME" && find . -path ./.local/share/whodunnix -prune -o \( -type f -o -type l \) -printf '%p %m %l ' -exec sha256sum {} \; 2>/dev/null | sort); }
sans_reste() { ! ls -d "$XDG_RUNTIME_DIR"/whodunnix-essai-* > /dev/null 2>&1 || echec "dossier de travail non effacé"; }
essayer() { sortie=$("$programme" essayer "$@" 2>&1) && code=0 || code=$?; }

# Hier : tout marche.
echo "taille = 12" > "$config/temoin/reglages.conf"
echo "ancien" > "$config/temoin/disparu.conf"
ln -s ancienne-cible "$config/temoin/lien"
bureau bleu
"$programme" repere "tout va bien" > /dev/null

# Aujourd'hui : un réglage est cassé.
echo "taille = -1" > "$config/temoin/reglages.conf"
echo "x" > "$config/temoin/nouveau.conf"
rm "$config/temoin/disparu.conf"
ln -sfn nouvelle-cible "$config/temoin/lien"
bureau rouge
"$programme" balayer > /dev/null
avant=$(empreinte)

essayer -- "$ici/temoin.sh"
[ "$code" -ne 0 ] || echec "les réglages actuels auraient dû casser le témoin"
attendre "taille : -1"
attendre "nouveau.conf est visible"
attendre "bureau : 'rouge'"

essayer --date repere -- "$ici/temoin.sh"
[ "$code" -eq 0 ] || echec "les anciens réglages auraient dû marcher : $sortie"
attendre "taille : 12"
attendre "nouveau.conf est caché"
attendre "lien : ancienne-cible"
attendre "bureau : 'bleu'"

essayer --date repere -- cat "$config/temoin/disparu.conf"
attendre "ancien"

[ "$(empreinte)" = "$avant" ] || echec "les vrais réglages ont changé"

# Le reste du disque est en lecture seule, le réseau est coupé, le travail est effacé.
essayer -- sh -c "echo x > '$travail/interdit'"
[ ! -e "$travail/interdit" ] || echec "écriture possible hors du dossier personnel"
essayer -- sh -c 'cut -d: -f1 /proc/net/dev | tail -n +3 | tr -d " "'
attendre "lo"
[ "$(printf '%s\n' "$sortie" | grep -c '^[a-z0-9]*$')" -eq 1 ] || echec "réseau visible : $sortie"
sans_reste

# Des variables vides ne doivent rien relier de plus.
echo secret > "$XDG_RUNTIME_DIR/bus"
export WAYLAND_DISPLAY= XAUTHORITY= DISPLAY=
essayer -- sh -c '[ ! -e "$XDG_RUNTIME_DIR/bus" ] && echo "bus caché"'
attendre "bus caché"
unset WAYLAND_DISPLAY XAUTHORITY DISPLAY

# Un lanceur qui rend la main aussitôt : l'essai dure autant que l'application.
essayer -- sh -c '(sleep 1; echo "fenêtre fermée") & exit 0'
attendre "fenêtre fermée"

# Codes de sortie, plantage et commande absente.
essayer -- sh -c 'exit 7'; attendre "Terminé avec le code 7."
essayer -- sh -c 'kill -SEGV $$'; attendre "L'application a planté (signal 11)."
essayer -- /nulle/part; attendre "Impossible de lancer « /nulle/part »."

# Interrompu : tout ce qui a été lancé s'arrête et le travail est effacé.
"$programme" essayer -- sh -c 'sleep 98765 & sleep 98765' > "$travail/interrompu.txt" 2>&1 &
essai=$!
sleep 1
pgrep -f 'sleep 98765' > /dev/null || echec "l'essai à interrompre n'a pas démarré"
kill -TERM "$essai"
wait "$essai" || true
sleep 0.3
! pgrep -f '^sleep 98765' > /dev/null || echec "des processus ont survécu à l'essai"
grep -q "Essai interrompu" "$travail/interrompu.txt" || echec "interruption non signalée : $(cat "$travail/interrompu.txt")"
sans_reste
echo "isolation : tout est vérifié"
