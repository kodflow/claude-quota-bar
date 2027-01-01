# claude-quota-bar

Application de barre de menus macOS qui suit en même temps les quotas Claude
(session 5 h et semaine, resets) de plusieurs comptes. Les jetons viennent de
1Password, et de 1Password seulement.

## En bref

- **Prérequis** : macOS 13+, Swift 6, l'app 1Password et sa CLI `op` avec l'intégration
  « Intégrer avec la CLI 1Password » activée (1Password > Réglages > Développeur).
- **Compilation** : `swift test` pour les tests, `make app` pour assembler `QuotaBar.app`.
- **Secrets** : le jeton d'un an (`claude setup-token`) de chaque compte est lu dans 1Password
  par `op`, déverrouillé par Touch ID, et gardé **en mémoire seulement**. Il n'est jamais écrit
  sur disque, ni dans `status.json`, ni dans un journal.
- **Trousseau** : QuotaBar ne lit ni n'écrit jamais le trousseau macOS. Aucun appel à
  Security.framework ni à `/usr/bin/security`, aucune lecture des entrées
  `Claude Code-credentials*` de Claude Code, aucun élément propre à l'app.
- **Comptes** : rangés dans `~/Library/Application Support/QuotaBar/accounts.json` (e-mail, nom,
  slug, dossier de session pour la bascule ; aucun secret).

## Architecture

Deux cibles SwiftPM :

- `QuotaCore` : Swift pur, Foundation seulement. Modèles, décodage, lecture des quotas par
  jeton d'un an, lecture 1Password (`OnePasswordReader`, `TokenVault`, `ReloadQueue`),
  planificateur, alertes. Compile et se teste sous Linux ; les tests remplacent `op` par un
  double et ne touchent ni au trousseau ni au réseau.
- `QuotaBar` : application AppKit + SwiftUI (`LSUIElement`), macOS 13+. Un
  `NSStatusItem` ouvre un `NSPanel` sans bordure qui héberge la vue SwiftUI et suit
  sa taille. Tout le code AppKit/SwiftUI est sous `#if os(macOS)`.

## Développement

```sh
swift build
swift test            # teste QuotaCore (aussi sous Linux, conteneur swift:6.0)
make app              # assemble QuotaBar.app (macOS)
```

La CI exécute `swift build && swift test` dans `swift:6.0` sur Linux, puis
`swift build`, `swift test` et `make app` sur macOS (runners GitHub). Une pull request va sur
`develop` : ces contrôles partent quand elle est marquée prête. `main` n'avance que par une
promotion, qui les rejoue ([kodflow/post-commit](https://github.com/kodflow/post-commit/blob/main/flow/README.md)).

## 1Password

### Convention de l'élément

Catégorie API Credential, tag `quotabar`, champ `email` = e-mail du compte Claude, jeton
`claude setup-token` (`sk-ant-oat…`, scope `user:inference`) dans le champ `credential`. Le titre
et le coffre sont libres. Un élément API Credential sans tag est aussi retenu si son `credential`
est un jeton `sk-ant-oat…`. Un élément API Credential standard créé à la main, dans n'importe
quelle langue, convient donc : « Nom d'utilisateur » (id `username`) = e-mail du compte, jeton
dans `credential`. Les champs sont reconnus par leur id : e-mail = libellé `email`, sinon
`username`, sinon un champ de type e-mail, pourvu que la valeur ressemble à une adresse. Si
plusieurs éléments portent le même e-mail, le plus récemment modifié (`updated_at`) l'emporte.

### Authentification

`op` (cherché dans `/opt/homebrew/bin/op`, `/usr/local/bin/op`, puis le PATH du shell de login)
passe par l'**intégration de l'app 1Password** : 1Password demande Touch ID (ou le mot de passe)
à la première lecture. Il n'y a plus de compte de service : `OP_SERVICE_ACCOUNT_TOKEN`,
`OP_CONNECT_*`, `OP_SESSION_*` et `OP_BIOMETRIC_UNLOCK_ENABLED` sont retirés de l'environnement
d'`op` ; `OP_ACCOUNT` est gardé pour choisir le compte 1Password quand il y en a plusieurs.

### Quand l'app appelle `op`

Les appels sont regroupés pour ne demander qu'une autorisation :

- **au lancement**, une lecture groupée pour tous les comptes : `op item list --format json`,
  puis un seul `op item get - --reveal --format json` qui reçoit sur son entrée standard la liste
  des éléments retenus. Deux appels, un Touch ID. Sans aucun compte suivi, aucun appel ;
- **plus aucune relecture tant que l'app tourne**, sauf :
  - un **401** sur le jeton d'un compte : ce seul compte est relu (un `op item get` de son
    élément déjà connu), une fois jusqu'à la prochaine lecture réussie ;
  - un **geste explicite** : « Recharger depuis 1Password » (menu `…` du compte, carte du compte,
    engrenage pour tous les comptes), « Réessayer » sous la liste, ajout d'un compte dont le
    jeton n'est pas déjà en mémoire, changement d'e-mail.

Une seule lecture à la fois : une demande déjà couverte par la lecture en cours n'en provoque
aucune, les autres sont regroupées en une seule lecture suivante (`ReloadQueue`, testé). Chaque
appel a 120 s (le temps du Touch ID), puis `op` reçoit SIGTERM.

### États affichés

- **Lecture 1Password… (Touch ID)** pendant une lecture.
- Sous la liste, en cas d'échec, une phrase claire et **Réessayer** : `op` introuvable,
  intégration de l'app 1Password désactivée ou aucun compte connecté, autorisation refusée,
  délai dépassé, autre échec. Les jetons déjà en mémoire restent utilisés.
- Sur la carte d'un compte : **Sans jeton (1Password)** quand aucun élément ne porte son e-mail,
  ou « Élément 1Password sans jeton claude setup-token valable », avec **Recharger**.
- Réglages : les e-mails trouvés dans 1Password sans être suivis, avec **Ajouter ce compte**
  (jamais d'ajout silencieux).

Chaque lecture ajoute une ligne sans secret à `~/Library/Logs/QuotaBar/onepassword.log`
(horodatage, déclencheur `startup`/`gesture`/`unauthorized`, commande, nombre de jetons trouvés,
issue), 256 Ko au plus puis `onepassword.log.1`. Ni jeton, ni adresse, ni identifiant d'élément.

## Utilisation

```sh
make app && open QuotaBar.app
```

- **Ajouter un compte** : l'e-mail du compte Claude. Si son jeton est déjà en mémoire, les
  quotas s'affichent aussitôt ; sinon ce compte est cherché dans 1Password.
- **Lecture** : un jeton d'un an n'a que le scope `user:inference` (usage et profil lui sont
  refusés). L'app lit la session 5 h et la semaine dans les en-têtes
  `anthropic-ratelimit-unified-*` d'un `POST /v1/messages` minimal (Haiku, `max_tokens: 0`, aucun
  jeton de sortie), au plus une fois toutes les 15 min par compte. Pas de détail par modèle.
- **Identité** : le compte est associé à son jeton par le champ e-mail de l'élément 1Password ;
  elle n'est pas vérifiable par l'API. Un instantané n'est affiché, écrit dans `status.json` et
  utilisé pour les alertes que lié à l'e-mail du compte.
- **Barre de menus** : une puce par fenêtre du compte actif (session 5 h et semaine), dans l'ordre des barres du popover et de la même couleur qu'elles
  (`MenuBarSelection`, testé), grise sans données. Elles suivent toujours le compte actif.
  Seules les fenêtres renvoyées par l'API sont affichées.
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
- **Bascule** : « Basculer » écrit `~/.claude-usage/active` (sessions lancées ensuite par
  `super-claude`) ; le compte importé `~/.claude` est le compte par défaut (fichier retiré).
  Menu `…` : « Recharger depuis 1Password », « Modifier l'e-mail… », « Retirer… ». Importer un
  dossier existant reste possible depuis l'engrenage ; ses identifiants ne sont jamais lus.
- `status.json`, à côté de `accounts.json`, reprend pour chaque compte l'état de son jeton
  (`present`, `missing`, `invalid`…), les % et l'erreur éventuelle (jamais de jeton).
- Lecture toutes les 5 min (15 min au plus souvent par compte), comptes décalés, backoff
  exponentiel sur 429 ; le dernier bon état reste affiché avec « vu il y a X ».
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
  tout de suite aux boucles de lecture. Seul l'intervalle de base change ; le backoff 429 garde
  sa logique.
- **1Password** : « Recharger depuis 1Password (tous les comptes) », dernier échec éventuel, et
  les e-mails trouvés sans être suivis.
- **Notifier à 80 % et 95 %** : désactivé par défaut. Notification macOS locale (aucun
  réseau, aucun courriel), une seule fois par fenêtre et par reset ; si les deux seuils sont
  franchis d'un coup, seul le plus haut part. La permission n'est demandée qu'à l'activation.
  Le calcul est pur (`UsageAlerts` dans `QuotaCore`, testé) ; les alertes déjà vues sont
  gardées entre deux lancements. Les notifications exigent `QuotaBar.app` (pas `swift run`).

## Migration depuis une version qui utilisait le trousseau

Les versions précédentes rangeaient des jetons dans le trousseau (`io.github.kodflow.claude-quota-bar.token`,
`io.github.kodflow.claude-quota-bar.op-service-account`) et des connexions privées par compte
(`~/Library/Application Support/QuotaBar/slots/`, entrées `Claude Code-credentials-*` écrites par
`claude`). Cette version ne les lit plus et ne les supprime pas : retirez-les à la main dans
Trousseaux d'accès si vous le souhaitez, ainsi que le dossier `slots/`. `keychain.log` et
`refresh.log` ne sont plus écrits.
