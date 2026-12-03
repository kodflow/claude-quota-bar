# claude-quota-bar

Application de barre de menus macOS qui suit en même temps les quotas Claude
(session 5 h, hebdomadaire, par modèle, resets) de plusieurs comptes locaux,
chacun défini par son `CLAUDE_CONFIG_DIR`.

## En bref

QuotaBar affiche dans la barre de menus macOS les quotas Claude (session 5 h,
hebdomadaire, par modèle) de plusieurs comptes à la fois, chaque compte étant défini
par son dossier `CLAUDE_CONFIG_DIR`.

- **Prérequis** : macOS 13+ et Swift 6.
- **Compilation** : `swift test` pour les tests, `make app` pour assembler `QuotaBar.app`.
- **Données lues** : les identifiants Claude Code du trousseau, en lecture seule, via
  `/usr/bin/security` ; l'app n'y écrit jamais. Les comptes ajoutés sont rangés dans
  `~/Library/Application Support/QuotaBar/`.
- **Avertissement** : l'app interroge un endpoint non documenté, qui peut changer
  sans préavis.

## Architecture

Deux cibles SwiftPM :

- `QuotaCore` : Swift pur, Foundation seulement. Modèles, décodage, client usage,
  planificateur. Compile et se teste sous Linux.
- `QuotaBar` : application AppKit + SwiftUI (`LSUIElement`), macOS 13+. Un
  `NSStatusItem` ouvre un `NSPanel` sans bordure qui héberge la vue SwiftUI et suit
  sa taille (`MenuBarExtra(.window)` ne rétrécissait pas). Adaptateur trousseau et
  interface ; tout le code AppKit/SwiftUI est sous `#if os(macOS)`.

## Développement

```sh
swift build
swift test            # teste QuotaCore (aussi sous Linux, conteneur swift:6.0)
make app              # assemble QuotaBar.app (macOS)
```

La CI exécute `swift build && swift test` dans `swift:6.0` sur Linux, puis
`swift build`, `swift test` et `make app` sur macOS (runners GitHub).

## Utilisation (prototype)

```sh
make app && open QuotaBar.app
```

- **Barre de menus** : une puce par fenêtre du compte actif (session 5 h, semaine, semaine
  par modèle), dans l'ordre des barres du popover et de la même couleur qu'elles
  (`MenuBarSelection`, testé), grise sans données. Elles suivent toujours le compte actif.
  La session 5 h est toujours la première barre : absente de la réponse, elle reste une
  piste vide grise « aucune session en cours » (ou « bloquée par la semaine »), puce grise,
  hors du pire rythme. `is_active` ne change rien à l'affichage.
- **Popover** : le compte actif en grand, les autres en lignes réduites (point, nom, mini-barre
  de la pire fenêtre, %), dans un ordre figé tant que le pointeur est dans le popover. Une
  ligne survolée s'ouvre sur place (120 ms d'entrée, 200 ms de sortie) en carte compacte
  avec exactement la même mise en page de fenêtre que la carte active (`WindowBarView` :
  libellé, écart au rythme et % ; barre `QuotaProgressBar` sur toute la largeur ; début,
  projection et reset). Une seule barre partout, jetons dans `BarTokens` (8 pt, rayon 4,
  curseur de 2 pt) ; « Basculer » et « … » remplacent la
  mini-barre dans l'en-tête ; une erreur tient sur une ligne, détail en infobulle. Le
  popover grandit avec son contenu jusqu'à la hauteur visible de l'écran de l'item (moins
  12 pt en bas) : au-delà seulement, la liste défile (NSScrollView natif, barre système masquée), avec à droite une
  colonne de points de pagination (`PaginationDots`, Scroller.swift) : un point par compte,
  coloré à son pire rythme quand il est visible, gris sinon ; clic = aller au compte,
  survol = son nom. Carte active en haut et pied en bas restent fixes. Sous le plafond, la liste prend
  la hauteur de son contenu ; au-delà, la zone est faite de lignes entières (`RowSnap`).
  Le défilement manuel est à l'utilisateur : aucun recentrage, la ligne ouverte se replie au
  premier mouvement et rien ne s'ouvre pendant le défilement et 300 ms après. Seul
  ajustement automatique : le bas d'une ligne ouverte hors défilement, ramené en vue.
- **Ajouter un compte** : bouton du popover, puis choisir le dossier `CLAUDE_CONFIG_DIR`
  du compte (fichiers cachés visibles) et lui donner un libellé (« Pro 200 », « Perso 20 »).
  Les dossiers `~/.claude` et `~/.claude-*` qui ont des identifiants sont proposés
  sous « Dossiers détectés ». Renommer et retirer : menu `…` de chaque carte.
- Les comptes sont rangés dans `~/Library/Application Support/QuotaBar/accounts.json` ;
  `status.json`, à côté, reprend les % et erreurs de chaque compte (jamais de jeton).
- **Trousseau, lecture seule** : l'app lit l'entrée `Claude Code-credentials[-<hash>]`
  de chaque dossier (repli `<dir>/.credentials.json`) et n'y écrit jamais. Les lectures
  périodiques sont silencieuses ; si l'ACL demande une autorisation, la carte affiche
  « Autorisation du trousseau requise » et le bouton « Autoriser l'accès » ouvre l'invite
  système (choisir « Toujours autoriser »). La signature ad hoc de `make app` change à
  chaque build : l'autorisation est à redonner après une reconstruction.
- Lecture toutes les 5 min, comptes décalés, backoff exponentiel sur 429 ; le dernier
  bon état reste affiché avec « vu il y a X ».
- Diagnostic : `QUOTABAR_SNAPSHOT=/tmp/popover.png QuotaBar.app/Contents/MacOS/QuotaBar`
  rend le popover en image après chaque lecture (rendu hors écran, sans flou).
- Capture de la vraie fenêtre : `QUOTABAR_DEBUG=1 QUOTABAR_DEBUG_FILE=/tmp/qb.txt` active
  la notification distribuée `quotabar.debug` (`open`, `close`, `hover:<slug>`, `unhover`, `scroll:<y>`,
  `import:<dossier>|<nom>`, `remove:<n>`) ; le fichier reçoit le numéro et le cadre de la
  fenêtre et de l'item, pour `screencapture -o -l <numéro>`. `hover:` passe par les mêmes
  délais que le vrai survol, sans toucher au pointeur.
- `QUOTABAR_DEMO_ACCOUNTS=n` (1 à 10, ou `QUOTABAR_DEMO=1` pour 5) charge des comptes fictifs,
  sans appel ni écriture ; `QUOTABAR_FORCE_HOVER=<slug>` ouvre d'office la ligne de ce compte.

Pas encore fait : renouvellement délégué des jetons (T5), notifications 80/95 %,
lancement au démarrage, réglage de l'intervalle (T6).
