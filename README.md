# Whodunnix

Une application marchait hier et ne marche plus aujourd'hui ? Whodunnix note les changements de réglages, puis retrouve celui qui l'a cassée.

```text
$ whodunnix enquete xed --depuis "hier 18:00"
23 changements depuis le 22/12/2026 à 18:00:00, dont 2 pour cette application.

Essai 1. Contrôle : réglages d'avant pour cette application seulement
Ça marche ? [o]ui, [n]on, [?] je ne sais pas, [r]elancer, [q]uitter : o
...
Coupable : dconf:/org/x/editor/preferences/ui/toolbar-visible, modifié le 23/12/2026 à 13:59:37

- true
+ false

Remettre l'ancienne version ? [o/N]
```

Il lance l'application plusieurs fois, chaque fois avec une partie des changements, et coupe la liste en deux selon tes réponses. Pour 50 changements, 9 lancements suffisent en général.

## Installation

Il faut Linux, [Zig 0.17.1](https://ziglang.org/download/), `bubblewrap`, `dbus` et `dconf`. `xserver-xephyr` est nécessaire pour l'option `--ecran-separe`.

```bash
zig build -Doptimize=safe --prefix ~/.local
```

```bash
install -Dm644 systemd/whodunnix.service ~/.config/systemd/user/whodunnix.service
```

```bash
systemctl --user daemon-reload
```

```bash
systemctl --user enable --now whodunnix.service
```

L'historique commence à ce moment-là. Rien d'antérieur ne peut être retrouvé.

### Facultatif : la fenêtre

Une fenêtre GTK permet de tout faire à la souris : parcourir l'historique, mener une enquête et réparer. Pour la construire, il faut `libgtk-4-dev` et `libadwaita-1-dev`. Depuis le dossier `interface/` :

```bash
zig build -Doptimize=safe --prefix ~/.local
```

Whodunnix apparaît alors dans le menu, sous Accessoires.

### Facultatif : le nom du programme responsable

L'historique indique quel programme a modifié un réglage du bureau. Pour les fichiers, le noyau réserve cette information à root : il faut un petit service système en plus. L'installation est décrite dans [PLAN.md](PLAN.md), étape 8. Sans lui, seul ce nom manque.

## Au quotidien

Quand tout marche, pose un repère. Il servira de point de départ :

```bash
whodunnix repere "tout va bien"
```

Quand une application casse :

```bash
whodunnix enquete NOM --depuis repere
```

| Commande | Rôle |
|---|---|
| `historique [--app NOM] [--depuis DATE]` | liste les changements |
| `historique NUMÉRO` | montre les lignes changées |
| `paquets [--app NOM] [--depuis DATE]` | liste les paquets installés, mis à jour ou supprimés |
| `enquete NOM --depuis DATE` | cherche le coupable |
| `enquete --reprendre` | reprend une enquête interrompue |
| `restaurer NUMÉRO` | annule un changement, après confirmation |
| `essayer NOM --date DATE` | ouvre une application avec ses réglages d'alors |
| `etat` | montre ce qui est suivi, ce qui est écarté, et pourquoi |
| `oublier CHEMIN` | supprime toutes les copies d'un fichier |

Une date s'écrit `"hier 18:00"`, `18:00`, `2026-12-20`, `3j`, `2h` ou `repere`. `whodunnix aide` donne toutes les options.

### Enquête automatique

Avec `--test`, une commande répond à ta place : 0 veut dire « ça marche », 125 « je ne sais pas », le reste « ça casse ».

```bash
whodunnix enquete temoin --depuis 2h --test 'grep -q "taille = 12" ~/.config/temoin/reglages.conf'
```

## Ce qui protège tes réglages

- Pendant une enquête, l'application tourne dans un bac à sable. Ce qu'elle écrit dans ton dossier personnel reste en mémoire et disparaît.
- Seule la commande `restaurer`, ou ton accord à la fin d'une enquête, modifie un vrai réglage. L'état remplacé est enregistré avant, donc l'opération s'annule.
- Le bac à sable évite les accidents. Il n'est pas fait pour contenir un programme malveillant.

## Confidentialité

Tout reste dans `~/.local/share/whodunnix`, lisible par toi seul. Le service n'a aucun accès au réseau.

Les fichiers qui semblent contenir un mot de passe ou un jeton ne sont pas copiés. Cette détection est une estimation : `whodunnix etat --tout` montre ce qui est suivi. Pour écarter ou ajouter un élément, écris dans `~/.config/whodunnix/regles.conf` :

```text
ecarter sticky
suivre  Code/User/*.json
```

L'historique garde 90 jours, dans la limite de 1 Go.

## Limites

- Seuls `~/.config` et les réglages dconf sont suivis, pas les données des applications.
- Les paquets sont affichés, mais une enquête ne peut pas essayer une ancienne version d'un paquet.
- Les applications Flatpak et Snap ne peuvent pas être essayées.
- Sans réseau par défaut. Avec `--reseau`, les applications Electron (VS Code, Discord…) ne démarrent pas.
- Le thème affiché est celui du bureau actuel, sauf avec `--ecran-separe`.

## Développement

```bash
zig build test
```

Cette commande lance les tests et des scénarios complets dans de faux dossiers personnels. Le fonctionnement et les choix sont expliqués dans [PLAN.md](PLAN.md).
