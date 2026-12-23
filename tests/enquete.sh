#!/bin/sh
# Enquêtes complètes, avec le vrai bac à sable, dans un faux dossier personnel.
# Usage : enquete.sh PROGRAMME DOSSIER_VIDE
set -eu
programme=$(realpath "$1")
mkdir -p "$2"
travail=$(realpath "$2")

unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME DISPLAY WAYLAND_DISPLAY XAUTHORITY

echec() { echo "ÉCHEC ($scenario) : $1" >&2; exit 1; }
contient() { printf '%s\n' "$sortie" | grep -qF -- "$1" || echec "« $1 » attendu, obtenu :
$sortie"; }
bureau() { printf "[org/temoin]\ncouleur='%s'\nautre=%s\n" "$1" "$2" > "$travail/$scenario/cles/a"; dconf compile "$config/dconf/user" "$travail/$scenario/cles"; }
empreinte() { (cd "$config" && find . -type f -exec sha256sum {} \; | sort); }
essais() { printf '%s\n' "$sortie" | grep -c '^Essai '; }

# Un dossier personnel neuf, où 49 réglages sans importance changent après un repère.
preparer() {
    scenario=$1
    export HOME="$travail/$scenario/maison" XDG_RUNTIME_DIR="$travail/$scenario/execution"
    config="$HOME/.config"
    mkdir -p "$config/temoin" "$config/dconf" "$travail/$scenario/cles"
    mkdir -m 700 "$XDG_RUNTIME_DIR"
    echo "taille = 12" > "$config/temoin/reglages.conf"
    echo "utile" > "$config/temoin/utile.conf"
    bureau bleu 1
    for i in $(seq 48); do mkdir -p "$config/app$i"; echo "$i" > "$config/app$i/a.conf"; done
    "$programme" repere "tout va bien" > /dev/null
    for i in $(seq 48); do echo "$i bis" > "$config/app$i/a.conf"; done
    bureau bleu 2
}

# enqueter COMMANDE_DE_TEST [options] : le coupable se cherche tout seul.
enqueter() {
    test=$1; shift
    avant=$(empreinte)
    sortie=$("$programme" enquete "$@" --depuis repere --test "$test" 2>&1) || echec "code $? : $sortie"
    [ "$(empreinte)" = "$avant" ] || echec "les vrais réglages ont changé"
}

fichier_modifie() {
    preparer fichier_modifie
    echo "taille = -1" > "$config/temoin/reglages.conf"
    enqueter 'grep -q "taille = 12" ~/.config/temoin/reglages.conf' outil
    contient "50 changements depuis"
    contient "Coupable : temoin/reglages.conf, modifié"
    contient "- taille = 12"
    contient "+ taille = -1"
    contient "Vérifié :"
    [ "$(essais)" -le 9 ] || echec "$(essais) essais"
    # En nommant l'application, on cherche d'abord parmi ses deux changements (un fichier et une clé).
    # La vérification répète un essai déjà fait : elle ne coûte rien.
    enqueter 'grep -q "taille = 12" ~/.config/temoin/reglages.conf' temoin
    contient "dont 2 pour cette application"
    contient "Coupable : temoin/reglages.conf, modifié"
    [ "$(essais)" -eq 3 ] || echec "$(essais) essais au lieu de 3"
}

fichier_cree() {
    preparer fichier_cree
    echo x > "$config/temoin/intrus.conf"
    enqueter '[ ! -e ~/.config/temoin/intrus.conf ]' outil
    contient "Coupable : temoin/intrus.conf, créé"
}

fichier_supprime() {
    preparer fichier_supprime
    rm "$config/temoin/utile.conf"
    enqueter 'grep -q utile ~/.config/temoin/utile.conf' outil
    contient "Coupable : temoin/utile.conf, supprimé"
}

reglage_du_bureau() {
    preparer reglage_du_bureau
    bureau rouge 2
    enqueter '[ "$(dconf read /org/temoin/couleur)" = "'"'bleu'"'" ]' outil
    contient "Coupable : dconf:/org/temoin/couleur, modifié"
    contient "+ 'rouge'"
}

deux_ensemble() {
    preparer deux_ensemble
    enqueter '! { grep -q bis ~/.config/app7/a.conf && grep -q bis ~/.config/app31/a.conf; }' outil --approfondir
    contient "Coupable : app"
    contient "Il ne casse l'application qu'avec cet autre changement"
    contient "app7/a.conf"
    contient "app31/a.conf"
}

deux_separes() {
    preparer deux_separes
    enqueter '! { grep -q bis ~/.config/app7/a.conf || grep -q bis ~/.config/app31/a.conf; }' outil
    contient "Coupable 1 sur 2"
    contient "Coupable 2 sur 2"
    contient "app7/a.conf, modifié"
    contient "app31/a.conf, modifié"
}

cause_ailleurs() {
    preparer cause_ailleurs
    head -c 2000000 /dev/zero > "$config/temoin/enorme.bin"
    enqueter 'false' temoin
    contient "La cause n'est donc pas dans les réglages suivis"
    contient "temoin/enorme.bin  (plus de 1 Mo)"
    enqueter 'true' temoin
    contient "la panne ne se reproduit pas"
}

# Réponses au clavier, abandon puis reprise. Coupable : le dernier des deux changements.
clavier() {
    preparer clavier
    "$programme" repere "deuxième repère" > /dev/null
    echo a > "$config/app1/a.conf"; "$programme" balayer > /dev/null
    echo b > "$config/app2/a.conf"
    sortie=$(printf 'o\nn\nq\n' | "$programme" enquete --depuis repere -- sleep 60 2>&1)
    contient "2 changements depuis"
    contient "Pour la reprendre : whodunnix enquete --reprendre"
    sortie=$(printf 'peut-être\nr\no\no\n' | "$programme" enquete --reprendre 2>&1)
    contient "Reprise : 2 réponses déjà données."
    contient "Coupable : app2/a.conf, modifié"
    [ "$(essais)" -eq 1 ] || echec "$(essais) essais après la reprise"
    sortie=$("$programme" enquete --reprendre 2>&1) && echec "enquête finie reprise à tort"
    contient "Aucune enquête à reprendre"
    # Une application qui plante est signalée sans attendre la réponse.
    sortie=$( (sleep 1; echo q) | "$programme" enquete --depuis repere -- sh -c 'kill -SEGV $$' 2>&1)
    contient "a planté, signal 11"
    # Une réponse immédiate tombe pendant la préparation de l'essai : rien ne doit y survivre.
    for i in 1 2 3 4 5 6 7 8; do printf 'q\n' | "$programme" enquete --depuis repere -- sleep 97531 > /dev/null 2>&1; done
    sleep 0.3
    ! pgrep -f '__interieur.*sleep 97531' > /dev/null || echec "un essai a survécu à son enquête"
    ! ls -d "$XDG_RUNTIME_DIR"/whodunnix-essai-* > /dev/null 2>&1 || echec "dossier de travail non effacé"
}

# Chaque scénario a son propre dossier : ils avancent en même temps.
suivis=
for s in fichier_modifie fichier_cree fichier_supprime reglage_du_bureau deux_ensemble deux_separes cause_ailleurs clavier; do
    $s & suivis="$suivis $!"
done
code=0
for p in $suivis; do wait "$p" || code=1; done
[ "$code" -eq 0 ] && echo "enquêtes : tout est vérifié"
exit "$code"
