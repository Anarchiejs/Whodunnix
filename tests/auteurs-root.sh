#!/bin/sh
# Essaie le vrai service whodunnix-auteurs pendant quelques secondes, avec les restrictions
# de son fichier systemd, sur un dossier provisoire. N'installe rien. À lancer à la main :
#   zig build -Doptimize=safe && zig build auteurs -Doptimize=safe && sh tests/auteurs-root.sh
# sudo sert à démarrer l'unité provisoire « whodunnix-essai-auteurs », puis à l'arrêter.
set -eu
racine=$(realpath "$(dirname "$0")/..")
programme="$racine/zig-out/bin/whodunnix"; service="$racine/zig-out/bin/whodunnix-auteurs"
mkdir -p "$racine/.zig-cache"
travail=$(mktemp -d "$racine/.zig-cache/auteurs-root.XXXX")
config="$travail/config"
mkdir -p "$config/app/sous" "$travail/donnees"
for f in a b suppr sous/s; do echo 1 > "$config/app/$f.conf"; done

set --
while IFS= read -r ligne; do
    case $ligne in
        RuntimeDirectory=*) set -- "$@" -p RuntimeDirectory=whodunnix-essai ;;
        MemoryMax=*|Capability*|NoNew*|Protect*|Private*|Restrict*|MemoryDeny*|Lock*|SystemCall*) set -- "$@" -p "$ligne" ;;
    esac
done < "$racine/systemd/whodunnix-auteurs.service"
sudo systemd-run --collect -q --unit whodunnix-essai-auteurs -p RuntimeMaxSec=20 "$@" \
    "$service" /run/whodunnix-essai/auteurs.sock "$config"
veille=
trap '[ -z "$veille" ] || kill "$veille" 2>/dev/null || true; sudo systemctl stop whodunnix-essai-auteurs 2>/dev/null || true' EXIT
sleep 1

w() { env -u DBUS_SESSION_BUS_ADDRESS XDG_CONFIG_HOME="$config" XDG_DATA_HOME="$travail/donnees" \
    WHODUNNIX_AUTEURS=/run/whodunnix-essai/auteurs.sock "$programme" "$@"; }
w balayer; w etat | grep '^Programmes responsables'
# Sans passer par w : une fonction lancée en arrière-plan donnerait le numéro d'un shell
# intermédiaire, et la veille survivrait au test.
env -u DBUS_SESSION_BUS_ADDRESS XDG_CONFIG_HOME="$config" XDG_DATA_HOME="$travail/donnees" \
    WHODUNNIX_AUTEURS=/run/whodunnix-essai/auteurs.sock "$programme" veille > /dev/null 2> "$travail/veille.txt" & veille=$!
sleep 1.5
cat > "$travail/monscript.py" <<P
import os, time
open('$config/app/b.conf.tmp', 'w').write('2'); os.rename('$config/app/b.conf.tmp', '$config/app/b.conf'); time.sleep(.1)
P
echo 2 | tee "$config/app/a.conf" > /dev/null
python3 "$travail/monscript.py"
cp "$config/app/a.conf" "$config/app/copie.conf"
rm "$config/app/suppr.conf"
# Une rafale, avec des noms de toutes les longueurs : plusieurs événements par lecture.
cat > "$travail/rafale.py" <<P
import os
os.mkdir('$config/rafale')
for i in range(400):
    f = '$config/rafale/' + 'x' * (i % 23 + 1) + str(i)
    open(f, 'w').write('1'); os.chmod(f, 0o600)
    if i % 3 == 0: os.rename(f, f + '.r')
import time; time.sleep(1)
P
python3 "$travail/rafale.py"
sleep 3
kill "$veille"; wait "$veille" 2>/dev/null || true; veille=
sortie=$(w historique); printf '%s\n' "$sortie" | grep -v rafale/
systemctl show whodunnix-essai-auteurs -p MemoryCurrent -p CPUUsageNSec
code=0
systemctl is-active -q whodunnix-essai-auteurs || { echo "ÉCHEC : le service ne tourne plus" >&2; code=1; }
rafale=$(printf '%s\n' "$sortie" | grep -c 'rafale/.*  par rafale.py$' || true)
echo "rafale : $rafale fichiers sur 400 avec le bon nom"
[ "$rafale" -eq 400 ] || code=1
for attendu in "app/b.conf  par monscript.py"; do
    printf '%s\n' "$sortie" | grep -qF "$attendu" || { echo "ÉCHEC : « $attendu » attendu" >&2; code=1; }
done
# tee, cp et rm se terminent en une fraction de milliseconde : leur nom peut manquer, sans être faux.
printf '%s\n' "$sortie" | grep "app/[a-z/]*.conf  par " | grep -vE "par (tee|cp|rm|mv|coreutils|monscript.py|rafale.py)$" && { echo "ÉCHEC : mauvais nom" >&2; code=1; }
[ "$code" -eq 0 ] && echo "service root : tout est vérifié"
exit "$code"
