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
  Seules les fenêtres renvoyées par l'API sont affichées : un compte sans quota de session
  5 h (ni entrée `session` dans `limits[]`, ni `five_hour`) n'a ni barre ni puce de session,
  et elle ne compte pas dans le pire rythme. Une fenêtre présente reste affichée telle
  quelle, même à 0 %, sans reset ou avec `is_active` faux.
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
- **Renouvellement délégué des jetons** : l'app n'appelle jamais l'endpoint OAuth et
  n'écrit jamais dans le trousseau (le refresh tourne avec rotation : fait hors de Claude
  Code, il ferait perdre le login). Quand `expiresAt` est à moins de 5 min, dépassé, ou
  après un 401, et que le refresh token n'est pas vide, elle lance en arrière-plan, sans
  navigateur, `claude -p "/usage" --no-session-persistence --strict-mcp-config --settings
  '{"disableAllHooks":true,"remoteControlAtStartup":false}'` avec la variable du compte
  (`CLAUDE_SECURESTORAGE_CONFIG_DIR` ou `CLAUDE_CONFIG_DIR`), `DISABLE_AUTOUPDATER=1`, sans
  aucune variable `ANTHROPIC_*` ni `CLAUDE_CODE_OAUTH_TOKEN`, entrée et sorties sur
  `/dev/null`, dans un dossier vide `~/Library/Application Support/QuotaBar/probe`. `/usage`
  est local et ne consomme pas de quota ; Claude Code renouvelle sous ses propres verrous.
  Au bout de 45 s, le groupe de processus est tué. Succès = `expiresAt` qui avance, relu
  dans le trousseau (le code de sortie ne compte pas), puis l'usage est relu. Un seul
  renouvellement à la fois par compte ; après un échec, nouvel essai après 1 min, 5 min,
  puis 15 min. Une relecture est planifiée vers `expiresAt - 4 min` : tant que l'app
  tourne, le jeton n'expire pas. Pendant le renouvellement, le dernier bon instantané reste
  affiché avec « Renouvellement du jeton… ».
- **Reconnecter** (bouton et menu `…`) n'apparaît que pour un login vraiment mort :
  refresh token vide, aucun identifiant, ou renouvellement délégué en échec définitif
  (3 essais sans que `expiresAt` avance, ou 401 juste après un renouvellement réussi).
  Si, au lancement du login, `claude` renouvelle seulement un jeton encore valide, la
  fenêtre l'indique (« Jeton renouvelé, pas besoin de reconnexion ») au lieu de
  « Connecté ».
- Diagnostic : `QUOTABAR_SNAPSHOT=/tmp/popover.png QuotaBar.app/Contents/MacOS/QuotaBar`
  rend le popover en image après chaque lecture (rendu hors écran, sans flou).
- Capture de la vraie fenêtre : `QUOTABAR_DEBUG=1 QUOTABAR_DEBUG_FILE=/tmp/qb.txt` active
  la notification distribuée `quotabar.debug` (`open`, `close`, `hover:<slug>`, `unhover`, `scroll:<y>`,
  `import:<dossier>|<nom>`, `remove:<n>`) ; le fichier reçoit le numéro et le cadre de la
  fenêtre et de l'item, pour `screencapture -o -l <numéro>`. `hover:` passe par les mêmes
  délais que le vrai survol, sans toucher au pointeur.
- `QUOTABAR_DEMO_ACCOUNTS=n` (1 à 10, ou `QUOTABAR_DEMO=1` pour 5) charge des comptes fictifs,
  sans appel ni écriture ; `QUOTABAR_FORCE_HOVER=<slug>` ouvre d'office la ligne de ce compte.

## Réglages

Engrenage du popover > « Réglages… » : une petite section repliable s'affiche au-dessus du pied.

- **Lancer au démarrage** : interrupteur branché sur `SMAppService.mainApp`. L'état est relu
  du service à chaque affichage (jamais un booléen stocké). Si `register()` échoue, l'erreur
  s'affiche dans la section. Si macOS demande l'approbation (`requiresApproval`), une phrase
  l'explique et un bouton ouvre Réglages Système > Ouverture.
- **Rafraîchissement** : 1, 2, 5 (défaut), 10 ou 15 min, gardé dans `UserDefaults` et appliqué
  tout de suite aux boucles de lecture. Seul l'intervalle de base change ; le backoff 429 et
  le renouvellement délégué gardent leur logique.
- **Notifier à 80 % et 95 %** : désactivé par défaut. Notification macOS locale (aucun
  réseau, aucun courriel), une seule fois par fenêtre et par reset ; si les deux seuils sont
  franchis d'un coup, seul le plus haut part. La permission n'est demandée qu'à l'activation.
  Le calcul est pur (`UsageAlerts` dans `QuotaCore`, testé) ; les alertes déjà vues sont
  gardées entre deux lancements. Les notifications exigent `QuotaBar.app` (pas `swift run`).
