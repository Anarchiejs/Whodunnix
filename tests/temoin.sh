#!/bin/sh
# Application témoin : elle « casse » quand un de ses réglages a une mauvaise valeur.
# Elle écrit aussi partout où une vraie application écrirait.
config="${XDG_CONFIG_HOME:-$HOME/.config}/temoin"

echo "modifié par le témoin" > "$config/ecrit-par-lappli.conf"
echo "taille = 99" >> "$config/reglages.conf"
echo x > "$HOME/ecrit-par-lappli.txt"
dconf write /org/temoin/ecrit true

if [ -e "$config/nouveau.conf" ]; then echo "nouveau.conf est visible"; else echo "nouveau.conf est caché"; fi
echo "lien : $(readlink "$config/lien")"
echo "bureau : $(dconf read /org/temoin/couleur)"
taille=$(sed -n 's/^taille = //p' "$config/reglages.conf" | head -n 1)
echo "taille : $taille"
[ "$taille" -gt 0 ]
