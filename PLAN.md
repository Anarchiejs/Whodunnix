# Whodunnix : plan de construction

Un outil qui note les changements de réglages, puis retrouve celui qui a cassé une application.

Plan écrit le 22 décembre 2026 à partir de la fiche « Depuis quand c'est cassé ? ». Les constats sur la machine, les versions et les essais techniques datent de ce jour-là. Ce qui n'a pas été essayé est signalé par **À vérifier**.

## 1. Le résultat visé

```text
$ whodunnix enquete xed --depuis "hier 18:00"
50 changements depuis hier 18:00. Environ 9 lancements à prévoir.

Contrôle 1/2 : réglages d'hier      → ça marche ? [o/n/?] o
Contrôle 2/2 : réglages actuels     → ça marche ? [o/n/?] n
Essai 1/6    : changements 1 à 25   → ça marche ? [o/n/?] o
...
Coupable : ~/.config/exemple/reglages.conf, modifié hier à 21:14
  - taille = 12
  + taille = -1
Vérification : réglages actuels, avec seulement ce fichier remis à l'ancien → ça marche.
Remettre l'ancienne version ? [o/N]
```

**La version 1 est réussie si**, sur 50 changements dont un cassé volontairement :

| Critère | Mesure |
|---|---|
| Le coupable est trouvé | 100 % des 50 positions possibles, avec l'application témoin de l'étape 5 |
| Peu d'essais | 6 au maximum, plus 2 contrôles et 1 vérification |
| Rien d'abîmé | empreinte des vrais réglages identique avant et après l'enquête |
| Ça marche en vrai | une enquête complète réussie avec `xed` |

## 2. Point de départ

| Élément | État constaté | Conséquence |
|---|---|---|
| Système | Mint 27, Cinnamon, X11, noyau 7.0, ext4 | conforme à la fiche |
| `~/.config` | **15 Go, 44 693 fichiers**, dont 37 977 modifiés en 24 h | impossible de tout suivre : le filtre passe en premier |
| Sans les caches, ni Claude, ni Discord | 425 fichiers, 22 Mo, 120 dossiers | très facile à suivre |
| Réglages du bureau | 258 clés dans un seul fichier binaire, `dconf/user` | il faut les suivre clé par clé |
| inotify | 251 395 surveillances permises, file de 16 384 événements | largement assez |
| fanotify | activé dans le noyau | utilisable à l'étape 8, avec les droits root |
| Zig | 0.17.1, installé à l'étape 0 | prêt |
| `bwrap`, `dbus-run-session`, `dconf`, `xvfb-run`, `Xephyr`, `xdotool`, `strace`, `git` | présents | rien à installer pour isoler et tester |
| `sqlite3`, `inotifywait`, `fatrace`, `gh` | absents | seul `sqlite3` est conseillé, pour inspecter la base |
| Flatpak | 6 applications, dont Discord et Obsidian | hors version 1 |

### Ce qui a été essayé

| Question | Résultat |
|---|---|
| Peut-on lancer une application avec d'anciens réglages sans toucher aux vrais ? | Oui. `bwrap` superpose les anciens fichiers aux vrais, et toute écriture part en mémoire. |
| Peut-on cacher un fichier qui n'existait pas encore ? | Oui, sans root, avec un « whiteout » (`mknod fichier c 0 0`). |
| Peut-on relire et reconstruire la base dconf ? | Oui. `dconf dump` puis `dconf compile` redonnent les mêmes réglages. |
| Les écritures dconf restent-elles isolées ? | Oui, avec un bus D-Bus privé. |
| Une application graphique s'ouvre-t-elle, disque en lecture seule et réseau coupé ? | Oui. `xed` s'ouvre en 0,3 s environ sur un écran virtuel, et les vrais réglages contrôlés n'ont pas changé. |
| Combien d'essais ? | 6 au maximum pour 50 ou 64 changements, 9 pour 500. Les 50 positions et les 1 225 paires possibles parmi 50 ont été simulées : toutes trouvées. |

## 3. Les choix qui orientent tout

1. **Couper dans l'ordre du temps.** Chaque essai rejoue les réglages tels qu'ils étaient à un moment réel. Deux changements dépendants restent donc cohérents, ce qui règle une bonne partie du premier point difficile de la fiche.
2. **Commencer par deux contrôles.** Les réglages d'hier doivent marcher et ceux d'aujourd'hui doivent casser. Sinon, la cause est ailleurs (paquet, réseau, données) et l'outil le dit au lieu d'accuser un innocent.
3. **Toujours vérifier le coupable.** L'outil relance l'application avec les réglages actuels et ce seul changement annulé.
4. **Isoler complètement chaque essai.** Avec le bus D-Bus habituel, l'application pourrait se rattacher à une fenêtre déjà ouverte ou écrire dans la vraie base dconf.
5. **Couper le réseau par défaut.** Une application connectée avec d'anciens jetons pourrait te déconnecter de ton compte. `--reseau` le réactive au besoin.
6. **Écarter ce qui bouge sans arrêt.** Une application trop bavarde est mise de côté automatiquement, et l'outil l'affiche clairement.

### Quand il y a plusieurs coupables

| Cas | Ce que fait l'outil |
|---|---|
| Un seul coupable | dichotomie, puis vérification |
| Deux changements qui cassent ensemble | la dichotomie trouve le plus récent, et l'annuler suffit à réparer. Une deuxième recherche, facultative, trouve l'autre (12 essais au maximum pour 50 changements, hors contrôles) |
| Deux coupables indépendants | la vérification échoue. L'outil garde le premier annulé et recommence |
| Réponse « je ne sais pas » | il essaie un point voisin, puis annonce une zone suspecte s'il n'arrive pas à trancher |

L'algorithme classique `ddmin` de Zeller demande 66 essais en moyenne pour une paire parmi 50 changements. C'est trop pour un humain qui répond à chaque fois.

## 4. Architecture

```text
~/.config ──► filtre ──► veille (inotify) ──┐
dconf ─────► comparaison clé par clé ───────┤
                                            ▼
                               dépôt : SQLite + copies
                                            │
        historique ◄────────────────────────┤
                                            ▼
              enquete : recherche ◄──► bac à sable (bwrap)
                                            │
                                            ▼
                                        restaurer
```

Un seul programme, `whodunnix`, avec des sous-commandes :

| Commande | Rôle |
|---|---|
| `veille` | suit les changements, lancée par systemd |
| `balayer` | enregistre les changements depuis la dernière fois |
| `etat` | montre ce qui est suivi, écarté, et la place occupée |
| `historique [--app X] [--depuis D]` | affiche les changements par date et par application |
| `historique NUMÉRO` | montre les lignes changées |
| `essayer APP --date D` | lance une application avec ses réglages d'alors, sans rien modifier |
| `repere "tout va bien"` | marque un moment où tout marchait |
| `enquete APP --depuis D` | cherche le coupable |
| `enquete --reprendre` | reprend la dernière enquête interrompue |
| `restaurer NUMÉRO` | annule un changement, après confirmation |
| `oublier CHEMIN` | supprime toutes les copies d'un fichier |

### Fichiers du projet

```text
Whodunnix/
├── build.zig, build.zig.zon
├── PLAN.md, README.md
├── src/
│   ├── main.zig         sous-commandes et arguments
│   ├── filtre.zig       quoi suivre, quoi écarter
│   ├── balayage.zig     parcours complet et comparaison
│   ├── etat.zig         affichage de ce qui est suivi ou écarté
│   ├── veille.zig       inotify et regroupement
│   ├── dconf.zig        lecture et reconstruction de la base dconf
│   ├── depot.zig        SQLite et copies des fichiers
│   ├── historique.zig   affichage des changements et des lignes
│   ├── dates.zig        « hier 18:00 », « 3j », heure locale
│   ├── apps.zig         recherche dans les fichiers .desktop
│   ├── bac.zig          préparation et lancement de bwrap
│   ├── recherche.zig    dichotomie, sans aucun accès au disque
│   ├── conduite.zig     conduite de l'enquête, commune aux deux interfaces
│   ├── enquete.zig      dialogue dans le terminal
│   ├── clavier.zig      questions posées dans le terminal
│   ├── paquets.zig      lecture du journal de dpkg
│   ├── auteurs.zig      programme responsable, côté utilisateur
│   ├── auteurs_service.zig  service root, programme séparé
│   ├── programme.zig    nom d'un programme d'après son numéro
│   ├── noyau.zig        ce que l'interface graphique utilise
│   └── restaurer.zig    retour à une ancienne version
├── interface/           fenêtre GTK, projet Zig séparé
│   └── src/
│       ├── main.zig         fenêtre et navigation
│       ├── historique.zig   écran Historique
│       ├── enquete.zig      écran Enquête et coupable
│       ├── travail.zig      l'enquête, dans son propre fil
│       ├── comparaison.zig  avant et après, lignes changées
│       ├── reparation.zig   confirmation, réparation, retour en arrière
│       └── outils.zig       briques communes
├── tests/
│   ├── temoin.sh        application factice qui casse sur commande
│   ├── isolation.sh     vérification du bac à sable
│   ├── enquete.sh       huit enquêtes complètes
│   ├── restaurer.sh     réparations, annulations et refus
│   ├── auteurs.sh       programme responsable, sans privilège
│   ├── auteurs-root.sh  essai du service root, à lancer à la main
│   └── scenario-50.sh   critère de réussite de la version 1
└── systemd/
    ├── whodunnix.service          veille, sans privilège
    └── whodunnix-auteurs.service  service root facultatif
```

### Stockage

Dans `~/.local/share/whodunnix/`, dossier en `0700` et fichiers en `0600` :

- `copies/ab/cdef…` : contenu des fichiers, nommé par son empreinte BLAKE3. Un contenu identique n'est stocké qu'une fois.
- `journal.db` : base SQLite.

| Table | Contenu |
|---|---|
| `suivi` | dossier suivi, début de l'historique, dernier balayage |
| `element` | chemin et application |
| `changement` | date, élément, type (départ, créé, modifié, supprimé, suivi arrêté, suivi repris), empreinte, droits, raison |
| `copie` | empreinte et taille de chaque contenu stocké |
| `ecarte` | chemins écartés et raison, sans leur contenu |
| `repere` | date et texte |
| `bavard` | ce qui change trop souvent, et jusqu'à quand c'est mis de côté |
| `enquete`, `essai` | progression et réponses, pour reprendre après une interruption |

## 5. Outils et dépôts

### Utilisés dans le projet

| Outil | Rôle | Note |
|---|---|---|
| [Zig 0.17.1](https://ziglang.org/download/) | langage | version à figer : la syntaxe et la bibliothèque standard changent souvent |
| [ZLS](https://github.com/zigtools/zls), étiquette `0.17.1` | aide dans l'éditeur | doit correspondre à la version de Zig |
| [vrischmann/zig-sqlite](https://github.com/vrischmann/zig-sqlite) | base SQLite | MIT, demande Zig 0.17.0 ou plus. Sans version étiquetée : figer un commit |
| [bubblewrap](https://github.com/containers/bubblewrap) | bac à sable | 0.11.1 déjà installé, lancé comme programme externe |
| [dconf](https://github.com/GNOME/dconf) | réglages du bureau | commandes `dump`, `compile` et `write` |
| inotify, fanotify | suivi des fichiers | déjà déclarés dans `std.os.linux` de Zig 0.17.1 |

**Une seule bibliothèque externe en version 1.** Si zig-sqlite pose problème, le remplaçant est [nDimensional/zig-sqlite](https://github.com/nDimensional/zig-sqlite), étiquette `v0.5.0-3550000`. Les arguments sont lus à la main, car [zig-clap](https://github.com/Hejsil/zig-clap) exige déjà Zig 0.18 en développement.

### À lire pour s'inspirer

| Projet | Intérêt |
|---|---|
| [Article de Zeller, 1999](https://www.st.cs.uni-saarland.de/publications/files/zeller-esec-1999.pdf) | la recherche du changement fautif, expliquée par son auteur |
| [debbisect](https://manpages.debian.org/testing/devscripts/debbisect.1) | la même méthode sur les paquets Debian |
| [inotify-tools](https://github.com/inotify-tools/inotify-tools) | surveillance récursive (GPL-2.0) |
| [fatrace](https://github.com/martinpitt/fatrace) | fanotify et nom du programme (GPL-3.0) |
| [etckeeper](https://etckeeper.branchable.com) | historique de `/etc` avec git |

Lire ces codes ne pose pas de problème. En copier imposerait leur licence à ton projet.

### Pour plus tard

| Outil | Usage |
|---|---|
| [libvaxis](https://github.com/rockorager/libvaxis) | interface dans le terminal |
| [zig-gobject](https://github.com/ianprime0509/zig-gobject) | fenêtre GTK |

## 6. Les étapes

Chaque étape donne quelque chose d'utilisable et se termine par un contrôle. Les étapes 0 à 7 forment la version 1.

| Étape | Résultat | Taille | Dépend de |
|---|---|---|---|
| 0. Préparer | un projet Zig qui compile | petite | rien |
| 1. Filtrer | la liste de ce qui mérite d'être suivi | petite | 0 |
| 2. Enregistrer | une copie de départ et un historique | moyenne | 1 |
| 3. Suivre dconf | les réglages du bureau clé par clé | moyenne | 2 |
| 4. Veiller | un suivi en continu | grosse | 2, 3 |
| 5. Isoler | une application lancée avec d'anciens réglages | grosse | 2, 3 |
| 6. Enquêter | le coupable désigné | moyenne | 5 |
| 7. Réparer et valider | l'ancienne version remise, version 1 finie | moyenne | 4, 6 |
| 8. Étendre | paquets, programme responsable, Flatpak, interface | grosse | 7 |

### Étape 0 : préparer le projet (terminée le 22 décembre 2026)

- [x] Télécharger Zig 0.17.1 depuis le site officiel, vérifier son empreinte, l'installer dans `~/.local/opt`
- [x] Installer ZLS 0.17.1 et l'extension Zig de VS Code
- [x] `git init`, puis `.gitignore` avec `.zig-cache/`, `zig-out/`, `zig-pkg/` et `*.db`
- [x] `zig init`, puis `minimum_zig_version = "0.17.1"` dans `build.zig.zon`
- [x] Ajouter zig-sqlite avec `zig fetch --save`, en figeant un commit
- [x] Écrire un test qui crée une base, y écrit une ligne et la relit

zig-sqlite compile bien avec Zig 0.17.1. Une première construction prend une dizaine de secondes.

**Fini quand** `zig build test` réussit.

### Étape 1 : filtrer (terminée le 22 décembre 2026)

- [x] Écarter les dossiers de cache par leur nom : `Cache`, `Code Cache`, `GPUCache`, `IndexedDB`, `Service Worker`, `blob_storage`, `logs`, `node_modules`…
- [x] Écarter les fichiers de plus de 1 Mo, les sockets et les tubes. Garder les liens symboliques sans les suivre
- [x] Écarter les bases de données internes, journaux, verrous, images et sons, qui ne sont pas des réglages
- [x] Écarter les fichiers et dossiers sensibles d'après leur nom : `Cookies*`, `key4.db`, `*token*`, `*-auth.*`, `credentials/`, `hoptodesk/`…
- [x] Repérer aussi les secrets dans le contenu (mots de passe, jetons, clés privées) et écarter le fichier
- [x] Au-delà de 500 fichiers retenus, ne suivre que le premier niveau de l'application. Cela garde par exemple `discord/settings.json`
- [x] Permettre des exceptions dans `~/.config/whodunnix/regles.conf`. Un fichier sensible n'est suivi que si une règle donne son chemin exact
- [x] Écrire `whodunnix etat`, avec la raison de chaque mise à l'écart

Le fichier écarté est noté par son nom et sa date, jamais par son contenu. Si une enquête échoue, l'outil peut ainsi dire : « ce fichier a changé, mais je ne le suis pas ». Pour les caches, seul le dossier est noté.

**Résultat :** moins de 200 fichiers suivis dans le vrai `~/.config`, en 0,2 s environ et sans aucune écriture.

**Limites connues**

- La détection des secrets est une estimation. Un secret sous un nom inhabituel peut passer. Une vérification séparée en a trouvé deux au premier essai (`oauth:tokenCache` et `autologin.blob`), corrigés depuis. À refaire avant l'étape 2 si de nouvelles applications apparaissent.
- Un fichier est écarté en entier dès qu'il contient un secret. `CoolerControl.conf`, `spotify/prefs` et `Claude/config.json` ne sont donc pas suivis. Une piste pour plus tard : garder le fichier en masquant la valeur.

**Fini quand** `etat` retient quelques centaines de fichiers, et qu'aucun fichier sensible d'un dossier de test n'est retenu.

### Étape 2 : enregistrer (terminée le 22 décembre 2026)

- [x] Créer la base et le dossier de copies, avec leurs droits restreints
- [x] Faire la copie de départ de tous les fichiers retenus
- [x] Comparer un nouveau parcours au dernier état connu : créé, modifié, supprimé
- [x] Relire un fichier modifié pendant sa copie, pour ne jamais garder une moitié de fichier
- [x] Écrire `historique`, avec les filtres par date et par application, et les lignes changées pour les fichiers texte
- [x] Écrire `repere` et `oublier`
- [x] Limiter la place : 90 jours ou 1 Go. L'état le plus ancien conservé devient la nouvelle copie de départ

Il n'y a pas encore de veille : on lance `whodunnix balayer` à la main. Cette commande sert ensuite de filet de sécurité.

**Choix faits en construisant**

- Un fichier qui devient sensible, illisible ou écarté n'est pas noté « supprimé » mais « suivi arrêté ». L'enquête saura ainsi qu'elle ne connaît pas son contenu à ce moment-là.
- Le contrôle des secrets porte sur les octets mêmes qui sont copiés. Un secret ajouté juste après un premier contrôle ne peut donc pas passer.
- La date d'un changement est celle du fichier si elle tombe entre deux balayages, sinon celle du constat. Une suppression porte toujours la date du constat, jusqu'à la veille de l'étape 4.
- Linux peut dater une écriture environ 1 ms trop tôt. Les repères en tiennent compte.
- Un dépôt ne suit qu'un seul dossier, et un seul balayage écrit à la fois.

**Limites connues**

- Entre deux balayages, seule la dernière version d'un fichier est vue.
- Les dossiers vides ne sont pas suivis.

**Résultat :** copie de départ réelle faite le 22 décembre 2026 à 23:54, 161 fichiers, 1,1 Mo de copies. Un balayage prend ensuite 0,2 s environ.

**Fini quand** on peut reconstruire tout le dossier de test à n'importe quelle date, à l'octet près. Vérifié sur 60 états successifs tirés au hasard, avant et après une purge.

### Étape 3 : suivre dconf (terminée le 23 décembre 2026)

- [x] Sortir `dconf/user` du suivi normal des fichiers
- [x] Lire la base avec `XDG_CONFIG_HOME=<dossier> dconf dump /`, limitée à la base de l'utilisateur. La lecture est directe : aucune copie provisoire n'est nécessaire
- [x] Enregistrer chaque clé séparément, par exemple `dconf:/org/cinnamon/theme/name`
- [x] Reconstruire une base à une date donnée avec `dconf compile`
- [x] Écarter les clés qui changent toutes seules : taille de fenêtre, fichiers récents
- [x] Écarter les clés sensibles, avec les mêmes règles que pour les fichiers
- [x] Migrer le journal existant vers la version 2 de la base

**Choix faits en construisant**

- `dconf dump` renvoie une liste vide, sans erreur, sur une base abîmée. L'outil contrôle donc l'en-tête du fichier, et garde le dernier état connu en cas de doute, au lieu de noter des centaines de suppressions.
- Les clés déjà présentes au début du suivi ne sont pas notées « créées ».
- Pour reconstruire une base, une clé écartée ou inconnue garde sa valeur actuelle.
- Les règles acceptent aussi les clés : `ecarter dconf:/org/mate`.

**Limites connues**

- dconf ne date pas ses clés. Si plusieurs ont changé entre deux balayages, elles portent toutes la date de la dernière écriture.
- La position et la taille des fenêtres sont écartées. Une fenêtre ouverte hors de l'écran ne serait donc pas expliquée, sauf avec une règle `suivre`.

**Résultat :** 231 réglages du bureau suivis et 27 écartés sur la vraie machine. Un balayage complet prend toujours 0,2 s environ.

**Fini quand** changer le thème de Cinnamon ajoute une ou quelques lignes lisibles à l'historique, et non « `dconf/user` a changé ». Vérifié sur une fausse base, sans modifier le vrai thème : `dconf:/org/cinnamon/theme/name  'Mint-Y-Dark' → 'Mint-X'`.

### Étape 4 : veiller en continu (service activé le 23 décembre 2026)

- [x] Poser une surveillance inotify par dossier, car inotify n'est pas récursif
- [x] Suivre `CLOSE_WRITE`, `MOVED_FROM`, `MOVED_TO`, `CREATE`, `DELETE` et `ATTRIB` (droits). Beaucoup d'applications écrivent un fichier temporaire puis le renomment
- [x] À la création d'un dossier : poser la surveillance, puis relire son contenu, sinon des fichiers sont manqués
- [x] Attendre 2 secondes de calme avant d'enregistrer, 15 au maximum, application par application
- [x] Sur `Q_OVERFLOW` (événements perdus) : relancer un parcours complet
- [x] Faire un parcours complet au démarrage, puis toutes les 30 minutes, pour rattraper ce qui aurait échappé
- [x] Mettre de côté ce qui change trop souvent, et le signaler dans `etat`
- [x] Écrire un service systemd utilisateur, sans root, avec une limite de mémoire : `systemd/whodunnix.service`
- [x] Activer le service sur la machine (23 décembre 2026, 13:41)
- [ ] Vérifier la consommation après une journée complète

**Choix faits en construisant**

- Seuls les chemins signalés sont relus, pas tout le dossier.
- Les bavards sont jugés fichier par fichier : plus de 200 changements en 24 h, mis de côté 7 jours. Une application entière ne l'est, pour un jour, qu'au-delà de 200 changements par heure répartis sur au moins 20 minutes. Une installation, brève, n'est donc pas pénalisée.
- Une suppression porte l'heure du signal, à la seconde près.
- Modifier `regles.conf` prend effet tout seul. Si une ligne est fausse, les anciennes règles restent en vigueur.
- Une seule veille à la fois. `etat` indique si elle est en cours.
- Le service n'écrit que dans son dépôt et n'a pas accès au réseau.
- Le regroupement des changements d'une application se déduit de leurs dates. Il sera calculé à l'étape 6, sans table supplémentaire.

**Mesures**

| Situation | Processeur | Mémoire |
|---|---|---|
| Vrai dossier, 42 s sans changement | non mesurable | 9 Mo, 35 Mo au plus fort du démarrage |
| Dossier de test, 10 écritures par seconde pendant 45 s | 0,24 % d'un cœur | 6 Mo |

**Fini quand** 1 000 fichiers créés, renommés et supprimés dans un dossier de test sont tous retrouvés (vérifié), et que la veille tourne une journée sous 50 Mo de mémoire et 1 % d'un cœur (à vérifier à partir du 24 décembre 2026 après 13:41).

Pour ce contrôle, regarder la mémoire propre du programme (`VmRSS`) et non celle qu'affiche `systemctl status` : celle-ci compte aussi le cache du système, récupérable à tout moment.

**Activer le service, ou le mettre à jour après une modification du code** (dans ce cas, finir par `systemctl --user restart whodunnix.service`)

```bash
zig build -Doptimize=safe --prefix ~/.local
install -Dm644 systemd/whodunnix.service ~/.config/systemd/user/whodunnix.service
systemctl --user daemon-reload
systemctl --user enable --now whodunnix.service
```

Pour l'arrêter et le retirer du démarrage : `systemctl --user disable --now whodunnix.service`.

### Étape 5 : isoler (terminée le 23 décembre 2026)

- [x] Générer les anciens réglages : chaque fichier suivi dans sa version d'alors, plus un « whiteout » par fichier à cacher
- [x] Y placer la base dconf reconstruite
- [x] Fournir `bus.conf` : la configuration de session habituelle avec `<apparmor mode="disabled"/>`
- [x] Transmettre l'accès à l'écran, à la carte graphique et au son
- [x] Retrouver la commande de l'application dans son fichier `.desktop`
- [x] Refuser clairement les applications Flatpak et Snap, avec une explication
- [x] Fermer tous les processus de l'essai, même après Ctrl+C
- [x] Écrire `temoin.sh`, qui échoue quand un réglage précis a une mauvaise valeur, et `isolation.sh`, lancé par `zig build test`

La commande est `whodunnix essayer APP --date DATE`. Sans `--date`, elle utilise les réglages actuels.

**Choix faits en construisant**

- Tout le dossier personnel est simulé en mémoire, pas seulement `~/.config` : une application ne peut donc modifier aucun document. Le reste du disque est en lecture seule.
- Un essai dure tant qu'un processus de l'application existe, car beaucoup de lanceurs se terminent aussitôt.
- Le bus de session, le trousseau de mots de passe et l'agent SSH restent cachés.
- Un essai n'est coupé qu'une fois vraiment démarré. Coupé pendant sa préparation, `bwrap` laissait parfois l'application lui survivre : 22 fois sur 576 sous forte charge, 0 depuis la correction du 23 décembre 2026. Ctrl+C passe par le même chemin.
- Les applications Electron renoncent à leur propre bac à sable, impossible dans le nôtre. C'est réservé aux essais sans réseau. Avec `--reseau`, elles ne démarrent pas.
- Les AppImage se décompressent au lieu de se monter.

**Vérifié**

| Point | Résultat |
|---|---|
| xed, Nemo, Firefox, VS Code, Calculatrice, xreader, CopyQ | s'ouvrent sur un écran virtuel |
| xed sur le vrai écran, et avec `--ecran-separe` | s'ouvre |
| Accélération graphique | active |
| Thème affiché | celui du **vrai bureau**, pas des anciens réglages. Avec `--ecran-separe` (Xephyr et le service de thème de Cinnamon), l'ancien thème s'applique |

**Limites connues**

- OpenRGB (AppImage) a planté lors du seul essai, avant une correction du bus d'accessibilité. À réessayer.
- Le son est relié, mais n'a pas été écouté.
- Sur l'écran séparé, il n'y a pas de gestionnaire de fenêtres : ni barre de titre, ni déplacement.
- Le bac à sable évite les accidents. Il n'est pas conçu pour contenir un programme malveillant, qui pourrait lire les fichiers personnels.

**Fini quand** `temoin.sh` marche avec d'anciens réglages, échoue avec les nouveaux, et que l'empreinte de `~/.config` de test ne change pas. Vérifié à chaque lancement des tests.

### Étape 6 : enquêter (terminée le 23 décembre 2026)

- [x] Écrire la dichotomie dans `recherche.zig` sans accès au disque, donc testable à fond
- [x] Ajouter les deux contrôles de départ et la vérification finale
- [x] Accepter `oui`, `non`, `je ne sais pas`, `relancer` et `quitter`
- [x] Enregistrer chaque réponse, pour reprendre plus tard avec `--reprendre`
- [x] Chercher d'abord dans les changements de l'application visée, puis dans tous si les contrôles ne concordent pas
- [x] Garder ensemble les changements d'un même groupe, tant que cela ne coûte pas un essai de plus
- [x] Ajouter `--test COMMANDE` : le code de sortie répond à la place de l'utilisateur (0 : ça marche, 125 : on ne sait pas, le reste : ça casse)
- [x] Traiter les cas à plusieurs coupables du chapitre 3, avec `--approfondir` pour trouver un complice

**Choix faits en construisant**

- Un essai identique à un précédent n'est jamais refait. La vérification finale est donc souvent gratuite.
- Annuler un changement annule aussi les suivants sur le même fichier, écrits par-dessus.
- Si la cause n'est pas dans les réglages suivis, l'outil le dit et liste les fichiers écartés qui ont changé pendant la période.
- Après 5 réponses « je ne sais pas », il annonce les suspects restants.
- Un test automatique est arrêté au bout de 2 minutes.

**Vérifié**

| Contrôle | Résultat |
|---|---|
| Un coupable, toutes les positions parmi 50 | trouvé en 6 essais de recherche au plus |
| Deux changements qui cassent ensemble, 1 225 paires | les deux trouvés |
| Deux coupables indépendants, 1 225 paires | les deux trouvés |
| Une réponse sur deux manquante | 4 suspects restants au plus |
| 8 enquêtes complètes dans le bac à sable | fichier modifié, créé, supprimé, réglage du bureau, deux coupables ensemble ou séparés, cause ailleurs, clavier et reprise |
| Vrai xed, barre d'outils masquée parmi 23 changements | trouvée en 3 réponses, dans un faux dossier personnel |

**Limite connue :** le nom de l'application et celui de son dossier de réglages peuvent différer (Firefox range les siens dans `mozilla`). L'outil cherche alors dans tous les changements, ce qui peut coûter quelques essais de plus.

**Fini quand** les 50 positions possibles sont trouvées en 6 essais au maximum, et que toutes les paires parmi 50 (1 225) sont trouvées par simulation. Vérifié à chaque lancement des tests.

### Étape 7 : réparer et valider (terminée le 23 décembre 2026)

- [x] Montrer la différence, puis demander confirmation. La réponse par défaut est non
- [x] Enregistrer la version actuelle avant de la remplacer, pour pouvoir annuler
- [x] Signaler si l'application est ouverte, car elle risque de réécrire son réglage
- [x] Remplacer le fichier d'un seul coup (fichier temporaire puis renommage), avec ses droits d'origine
- [x] Remettre une clé du bureau avec `dconf write` ou `dconf reset`
- [x] Automatiser `scenario-50.sh` : 50 changements, un cassé, enquête, réparation, contrôle, pour chacune des 50 positions
- [x] Faire une enquête complète avec les vrais xed et Nemo, réparation comprise, dans un faux dossier personnel
- [x] Écrire le `README.md` : installation, exemple, limites, confidentialité
- [ ] Une première enquête sur une vraie panne du quotidien, quand il y en aura une

**Choix faits en construisant**

- `restaurer NUMÉRO` annule un changement : l'élément reprend la version d'avant. Pour annuler une réparation, on restaure le numéro qu'elle a reçu.
- Refus dans quatre cas : version d'avant inconnue, version actuelle non enregistrée (elle serait perdue), copie abîmée, ou réglage modifié pendant que la question était posée.
- Si le fichier a encore changé depuis, l'outil prévient que ces changements seront annulés aussi.
- Le résultat est relu après l'écriture. Si l'ancienne version n'est pas restée en place, il le dit.
- Pour un autre dossier que le vrai `~/.config`, les clés passent par un service dconf séparé. Sans cela, un test modifierait le vrai bureau.
- Avec `--test`, l'enquête indique la commande de réparation mais ne modifie rien.

**Critères du chapitre 1**

| Critère | Résultat |
|---|---|
| Le coupable est trouvé | 50 positions sur 50, puis réparées |
| Peu d'essais | 6 essais de recherche et 9 lancements au plus |
| Rien d'abîmé | empreinte identique avant et après chaque enquête ; les 49 autres réglages intacts après la réparation |
| Ça marche en vrai | enquête réussie avec xed, et avec Nemo |

**Fini quand** les quatre critères du chapitre 1 sont remplis. Vérifié à chaque lancement des tests, sauf xed et Nemo, essayés à la main.

### Étape 8 : étendre (en cours)

À prendre dans l'ordre, un ajout à la fois.

#### 1. Paquets (terminé le 23 décembre 2026)

- [x] Lire `/var/log/dpkg.log` et ses archives compressées, sans rien stocker de plus
- [x] Les afficher dans `historique`, regroupés par installation, et en détail avec `whodunnix paquets`
- [x] Les signaler quand une enquête conclut que la cause n'est pas dans les réglages, en commençant par le paquet de l'application

Ils sont affichés, pas rejoués : revenir à un ancien paquet demande de le retrouver avec ses dépendances. Les mises à jour Flatpak ne sont pas lues.

#### 2. Programme responsable (terminé et installé le 23 décembre 2026)

- [x] Réglages du bureau : lire sur le bus de session qui demande la modification à dconf. Aucun droit spécial n'est requis
- [x] Fichiers : un service séparé, `whodunnix-auteurs`, utilise fanotify, que le noyau réserve à root
- [x] Enregistrer le nom avec le changement, et l'afficher dans `historique` et à la fin d'une enquête
- [x] Essayer le service root : `sh tests/auteurs-root.sh`. Il n'est pas lancé par `zig build test`, car il demande sudo
- [x] L'installer sur la machine (23 décembre 2026, 14:28)

**Choix faits en construisant**

- Le service root est un programme à part, de moins de 300 lignes. Il ne lit aucun contenu, n'écrit aucun fichier et n'accepte aucune demande. Chaque utilisateur ne reçoit que les événements de son propre `~/.config`.
- Il s'installe dans `/usr/local/libexec`, qui appartient à root. Le lancer depuis le dossier personnel permettrait à n'importe quel programme de l'utilisateur de le remplacer.
- Pour `python3` ou `sh`, c'est le nom du script qui est retenu, jamais le code passé avec `-c`.
- Sans ce service, tout continue de marcher : le nom manque, c'est tout.

**Mesures**

| Situation | Processeur | Mémoire |
|---|---|---|
| Usage courant de la machine, 10 s | 0,6 % d'un cœur | 1,3 Mo |
| 20 000 écritures d'affilée sur le disque | 18 µs par écriture | 1,3 Mo |

Le service voit passer les événements de tout le disque, puis ne garde que ceux de `~/.config`. S'il devenait gênant, mémoriser les dossiers déjà écartés réduirait ce coût.

Le premier essai a révélé un plantage : le noyau aligne ses événements sur 4 octets et non 8. L'essai envoie maintenant une rafale de 400 fichiers et vérifie que le service y survit.

**Limite connue :** une commande très brève, comme `cp` ou `gsettings set`, peut se terminer avant que son nom soit lu. Il manque alors, mais il n'est jamais inventé.

**Installer le service root**

```bash
zig build auteurs -Doptimize=safe
sudo install -Dm755 zig-out/bin/whodunnix-auteurs /usr/local/libexec/whodunnix-auteurs
sudo install -Dm644 systemd/whodunnix-auteurs.service /etc/systemd/system/whodunnix-auteurs.service
sudo systemctl daemon-reload
sudo systemctl enable --now whodunnix-auteurs.service
systemctl --user restart whodunnix.service
```

Pour le retirer : `sudo systemctl disable --now whodunnix-auteurs.service`, puis supprimer ces deux fichiers.

#### 3. Flatpak

Suivre `~/.var/app/*/config`, puis trouver comment lancer ces applications avec d'anciens réglages. **À vérifier :** Flatpak utilise déjà `bwrap`, et l'imbrication peut être refusée.

#### 4. Bureau entier

Rejouer Cinnamon dans une fenêtre `Xephyr` pour enquêter sur un tableau de bord ou une extension. **À vérifier.** Pour l'instant, les réglages du bureau sont suivis et testés seulement à travers une application.

#### 5. Interface

Une fenêtre GTK 4 avec libadwaita, écrite en Zig avec [zig-gobject](https://github.com/ianprime0509/zig-gobject), dans `interface/`. Elle utilise directement le code de Whodunnix par `src/noyau.zig`, et reste un programme séparé pour que la veille garde sa légèreté.

**Essai de faisabilité réussi le 23 décembre 2026.** L'écran Historique s'ouvre avec les vraies données, et un clic affiche le détail.

| Mesure | Résultat |
|---|---|
| Première construction | 5,5 s |
| Ouverture | 0,3 s |
| Au repos, sur le vrai écran | 1 % d'un cœur au plus, 130 Mo de mémoire |
| Taille du programme | 10 Mo |

- [x] Dessiner la maquette des trois écrans
- [x] Vérifier que Zig, GTK et libadwaita fonctionnent ensemble
- [x] Installer `libgtk-4-dev` et `libadwaita-1-dev`, nécessaires pour construire l'interface, pas pour l'utiliser
- [x] Écran Historique : filtres, repères, paquets, vraies lignes changées, réparation avec confirmation et retour en arrière
- [x] Écran Enquête : choix de l'application et de la date, essais, pause et reprise
- [x] Écran Coupable, avec réparation et retour en arrière
- [x] Icône et entrée dans le menu des applications (`interface/donnees/`)
- [ ] Test automatique de la fenêtre. Pour l'instant, le parcours est vérifié à la main dans un faux dossier personnel

La réparation est la même que dans le terminal : `restaurer.zig` prépare et vérifie, chaque interface se charge seulement de l'affichage. La fenêtre s'adapte à toutes les largeurs et suit le thème du système.

Construire et installer, avec l'icône et l'entrée de menu, depuis le dossier `interface/` :

```bash
zig build -Doptimize=safe --prefix ~/.local
```

**Comment l'enquête reste fluide :** elle tourne dans un fil à part (`travail.zig`), avec sa propre connexion à l'historique. Ce fil ne touche à aucun élément de la fenêtre : il lui envoie des messages, et elle lui répond par une simple valeur. Fermer la fenêtre arrête l'application essayée et met l'enquête en pause.

La conduite de l'enquête (`conduite.zig`) est la même pour le terminal et la fenêtre. Une enquête commencée dans l'un se reprend dans l'autre, sauf avec `--test` ou une commande précise, réservés au terminal.

**Vérifié à la souris**, dans un faux dossier personnel : la barre d'outils masquée de xed trouvée en deux réponses parmi 22 changements, puis réparée et remise ; recherche longue, pause, reprise, xed fermé avant la réponse, fenêtre fermée en plein essai (0,2 s, aucun processus restant), cause extérieure aux réglages.

## 7. Les risques

| Risque | Réponse |
|---|---|
| Zig change et casse le code | version figée ; mise à jour volontaire, entre deux étapes |
| L'application marche dans le bac à sable alors qu'elle casse en vrai | les contrôles le détectent. Essayer `--reseau`, puis chercher hors de `~/.config` |
| Le coupable est dans un fichier écarté | l'outil liste les fichiers écartés qui ont changé pendant la période |
| Une panne qui n'arrive qu'une fois sur deux | `relancer`, ou `--test` avec plusieurs passages |
| Le thème affiché vient du vrai bureau et non des anciens réglages | confirmé sous X11 : utiliser `--ecran-separe` quand un réglage d'apparence est suspect |
| Un secret copié par erreur | double filtre, stockage local en `0700`, commande `oublier` |
| Aucun historique avant l'installation | impossible à rattraper : mettre la veille en service dès la fin de l'étape 4 |

## 8. Règles de travail

- Les tests utilisent un faux dossier personnel créé pour l'occasion, jamais `~/.config`. Ce dossier est mis en place **avant** de démarrer un bus D-Bus : le service dconf hérite de l'environnement du bus. Le 23 décembre 2026, un test qui faisait l'inverse a modifié deux clés de la vraie base. Elles ont été remises à l'identique, et le test contrôle maintenant la vraie base avant et après.
- Seul `restaurer.zig` écrit dans les vrais réglages, après un accord explicite.
- Rien ne sort de la machine.
- Un commit par case cochée, et `zig build test` réussi avant chaque commit.

## 9. Où on en est

**La version 1 est terminée** (étapes 0 à 7). La veille tourne depuis le 23 décembre 2026 à 13:41.

Il reste deux contrôles, qui demandent du temps plutôt que du code :

- la consommation de la veille après une journée complète ;
- une enquête sur une vraie panne du quotidien.

L'étape 8 a commencé : les paquets sont faits. Le programme responsable l'est aussi, avec le service root installé le 23 décembre 2026 à 14:28. La suite serait Flatpak, dont il faut d'abord vérifier la faisabilité.
