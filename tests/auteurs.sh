#!/bin/sh
# Vérifie que la veille retient le programme responsable, sans aucun privilège :
# - pour le bureau, avec un vrai service dconf dans une session D-Bus à part ;
# - pour les fichiers, avec un faux service qui envoie les mêmes messages que whodunnix-auteurs.
# Usage : auteurs.sh PROGRAMME DOSSIER_VIDE
set -eu
if [ "${3:-}" = "" ]; then
    mkdir -p "$2"
    programme=$(realpath "$1"); travail=$(realpath "$2")
    mkdir -p "$travail/maison"; mkdir -m 700 "$travail/execution"
    vraie="$(getent passwd "$(id -u)" | cut -d: -f6)/.config/dconf/user"
    avant=$(stat -c '%i %Y %s' "$vraie" 2>/dev/null || true)
    # Le service dconf hérite de l'environnement du bus, pas de celui du script. Le faux dossier
    # personnel doit donc être en place AVANT le bus, sinon le test écrit dans les vrais réglages.
    env -u XDG_DATA_HOME -u XDG_CACHE_HOME -u DISPLAY -u WAYLAND_DISPLAY -u XAUTHORITY \
        HOME="$travail/maison" XDG_CONFIG_HOME="$travail/maison/.config" XDG_RUNTIME_DIR="$travail/execution" \
        dbus-run-session -- sh "$0" "$programme" "$travail" dedans
    [ "$(stat -c '%i %Y %s' "$vraie" 2>/dev/null || true)" = "$avant" ] ||
        { echo "ÉCHEC : la vraie base dconf a changé pendant le test" >&2; exit 1; }
    exit
fi
programme=$1; travail=$2
[ "$HOME" = "$travail/maison" ] && [ "$XDG_CONFIG_HOME" = "$HOME/.config" ] || { echo "environnement non isolé" >&2; exit 1; }
config="$HOME/.config"
mkdir -p "$config/app"
echo 1 > "$config/app/a.conf"; echo 1 > "$config/app/b.conf"
mkdir -p "$config/dconf" "$travail/cles"; printf "[org/gnome/desktop/interface]\ngtk-theme='Avant'\n" > "$travail/cles/a"
dconf compile "$config/dconf/user" "$travail/cles"
# Un chemin de prise est limité à une centaine de caractères : on se place à côté.
cd "$travail"; export WHODUNNIX_AUTEURS=a.sock

python3 - <<'P' &
import socket, time, os
s = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET); s.bind('a.sock'); s.listen(4); s.settimeout(8)
c, _ = s.accept()
while not os.path.exists('envoyer'): time.sleep(.02)
c.send(b'%d\0copyq\0app/a.conf' % time.time_ns())
c.send(b'message incompris'); c.send(b'x\0y\0z')
time.sleep(3)
P
faux=$!
while [ ! -e a.sock ]; do sleep 0.02; done
timeout 6 "$programme" veille 2> veille.txt &
sleep 1.2
echo 2 > "$config/app/a.conf"; echo 2 > "$config/app/b.conf"; touch envoyer

# Un script qui reste ouvert un instant, comme une vraie fenêtre de réglages.
cat > reglages.py <<'P'
import time
from gi.repository import Gio
Gio.Settings.new('org.gnome.desktop.interface').set_string('gtk-theme', 'Essai')
Gio.Settings.sync()
time.sleep(1)
P
python3 reglages.py
wait "$faux" || true
sleep 1.5
sortie=$("$programme" historique)
echec() { echo "ÉCHEC : $1
$sortie
$(cat veille.txt)" >&2; exit 1; }
printf '%s\n' "$sortie" | grep -q 'app/a.conf  par copyq$' || echec "auteur du fichier absent"
printf '%s\n' "$sortie" | grep -q 'app/b.conf$' || echec "auteur inventé pour b.conf"
printf '%s\n' "$sortie" | grep -q "org/gnome/desktop/interface/gtk-theme  par reglages.py  'Avant' → 'Essai'" || echec "auteur du réglage du bureau absent"
echo "auteurs : tout est vérifié"
