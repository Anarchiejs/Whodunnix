#!/bin/sh
# Vérifie la remise d'une ancienne version, dans de faux dossiers personnels.
# Usage : restaurer.sh PROGRAMME DOSSIER_VIDE
set -eu
programme=$(realpath "$1")
mkdir -p "$2"
travail=$(realpath "$2")
unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME DISPLAY WAYLAND_DISPLAY XAUTHORITY

echec() { echo "ÉCHEC ($scenario) : $1" >&2; exit 1; }
contient() { printf '%s\n' "$sortie" | grep -qF -- "$1" || echec "« $1 » attendu, obtenu :
$sortie"; }
egal() { [ "$1" = "$2" ] || echec "« $2 » attendu, obtenu « $1 »"; }
w() { sortie=$("$programme" "$@" 2>&1 < /dev/null) && code=0 || code=$?; }
# Numéro du dernier changement d'un élément.
numero() { "$programme" historique | grep -F -- "$1" | awk '{print $1}' | tail -n 1; }
cle() { XDG_CONFIG_HOME="$config" dconf read "$1"; }

preparer() {
    scenario=$1
    export HOME="$travail/$scenario/maison" XDG_RUNTIME_DIR="$travail/$scenario/execution"
    config="$HOME/.config"
    mkdir -p "$config/app" "$travail/$scenario/cles"
    mkdir -m 700 "$XDG_RUNTIME_DIR"
}

fichier() {
    preparer fichier
    printf 'taille = 12\n' > "$config/app/a.conf"; chmod 640 "$config/app/a.conf"
    echo voisin > "$config/app/b.conf"
    w balayer
    printf 'taille = -1\n' > "$config/app/a.conf"; chmod 600 "$config/app/a.conf"
    w balayer
    n=$(numero app/a.conf)

    # Sans oui explicite, rien ne bouge.
    for reponse in "" "n" "peut-être"; do
        sortie=$(echo "$reponse" | "$programme" restaurer "$n" 2>&1)
        contient "- taille = -1"; contient "+ taille = 12"
        contient "Rien n'a été modifié."
        egal "$(cat "$config/app/a.conf")" "taille = -1"
    done
    w restaurer "$n"; contient "Rien n'a été modifié."

    sortie=$(echo o | "$programme" restaurer "$n" 2>&1)
    contient "C'est fait."
    egal "$(cat "$config/app/a.conf")" "taille = 12"
    egal "$(stat -c %a "$config/app/a.conf")" 640
    egal "$(cat "$config/app/b.conf")" voisin
    egal "$(ls -A "$config/app" | xargs)" "a.conf b.conf"
    w restaurer "$n"; contient "Cette version est déjà en place."

    # Et retour en arrière, avec le numéro que l'outil vient de donner.
    w restaurer "$(numero app/a.conf)" --oui
    egal "$(cat "$config/app/a.conf")" "taille = -1"
    egal "$(stat -c %a "$config/app/a.conf")" 600
}

creation_et_suppression() {
    preparer creation_et_suppression
    mkdir -p "$config/app/sous"; echo ancien > "$config/app/sous/x.conf"; ln -s cible1 "$config/app/lien"
    w balayer
    rm -r "$config/app/sous"; echo intrus > "$config/app/intrus.conf"; ln -sfn cible2 "$config/app/lien"
    w balayer
    w restaurer "$(numero sous/x.conf)" --oui; contient "sera recréé"
    egal "$(cat "$config/app/sous/x.conf")" ancien
    w restaurer "$(numero intrus.conf)" --oui; contient "sera supprimé"
    [ ! -e "$config/app/intrus.conf" ] || echec "fichier non supprimé"
    w restaurer "$(numero app/lien)" --oui
    egal "$(readlink "$config/app/lien")" cible1
    # La suppression s'annule aussi.
    w restaurer "$(numero intrus.conf)" --oui
    egal "$(cat "$config/app/intrus.conf")" intrus
}

bureau() {
    preparer bureau
    mkdir -p "$config/dconf"
    base() { printf "[org/temoin]\n$1" > "$travail/$scenario/cles/a"; dconf compile "$config/dconf/user" "$travail/$scenario/cles"; }
    base "couleur='bleu'\nniveau=-5\ngarde=1\n"; w balayer
    base "couleur='rouge'\nniveau=3\ngarde=1\nneuve=true\n"; w balayer
    w restaurer "$(numero temoin/couleur)" --oui; contient "C'est fait."
    w restaurer "$(numero temoin/niveau)" --oui; contient "C'est fait."
    w restaurer "$(numero temoin/neuve)" --oui; contient "sera supprimé"; contient "C'est fait."
    egal "$(cle /org/temoin/couleur)" "'bleu'"
    egal "$(cle /org/temoin/niveau)" "-5"
    egal "$(cle /org/temoin/neuve)" ""
    egal "$(cle /org/temoin/garde)" "1"
}

refus() {
    preparer refus
    echo 1 > "$config/app/a.conf"; w balayer
    w restaurer 9999; contient "Aucun changement numéro 9999."; [ "$code" -ne 0 ] || echec "code 0"
    echo 2 > "$config/app/a.conf"; w balayer; n=$(numero app/a.conf)
    # D'autres changements depuis : ils sont annoncés.
    echo 3 > "$config/app/a.conf"; w balayer; echo 4 > "$config/app/a.conf"; w balayer
    w restaurer "$n"; contient "a encore changé 2 fois depuis"; contient "- 4"; contient "+ 1"
    # Un secret n'est pas enregistré : le remplacer serait sans retour.
    echo 'password=hunter2' > "$config/app/a.conf"
    w restaurer "$n" --oui; contient "sans retour : rien n'a été modifié"; [ "$code" -ne 0 ] || echec "code 0"
    egal "$(cat "$config/app/a.conf")" "password=hunter2"
    # Dossier protégé en écriture.
    echo 5 > "$config/app/a.conf"; chmod 500 "$config/app"
    w restaurer "$n" --oui; contient "Écriture refusée"
    chmod 700 "$config/app"; egal "$(cat "$config/app/a.conf")" 5
    # Un programme du même nom est ouvert.
    mkdir -p "$config/temoinouvert"; cp "$(realpath /bin/sh)" "$travail/$scenario/temoinouvert"
    echo 1 > "$config/temoinouvert/a"; w balayer; echo 2 > "$config/temoinouvert/a"; w balayer
    "$travail/$scenario/temoinouvert" -c "while :; do sleep 0.2; done" & p=$!
    sleep 0.2
    w restaurer "$(numero temoinouvert/a)"; contient "« temoinouvert » est ouvert. Ferme-le d'abord"
    kill "$p"
}

# De la panne à la réparation, au clavier.
apres_enquete() {
    preparer apres_enquete
    echo bon > "$config/app/a.conf"; echo 1 > "$config/app/b.conf"; w repere ok
    echo mauvais > "$config/app/a.conf"
    sortie=$(printf 'o\nn\no\n' | "$programme" enquete --depuis repere -- sleep 60 2>&1)
    contient "Coupable : app/a.conf"
    contient "C'est fait. Pour revenir en arrière"
    egal "$(cat "$config/app/a.conf")" bon
    egal "$(printf '%s\n' "$sortie" | grep -c '^- mauvais\|^+ mauvais')" 1
}

suivis=
for s in fichier creation_et_suppression bureau refus apres_enquete; do $s & suivis="$suivis $!"; done
code=0
for p in $suivis; do wait "$p" || code=1; done
[ "$code" -eq 0 ] && echo "réparations : tout est vérifié"
exit "$code"
