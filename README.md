# claude-quota-bar

Application de barre de menus macOS qui suit en même temps les quotas Claude
(session 5 h, hebdomadaire, par modèle, resets) de plusieurs comptes, chacun lu par
sa propre connexion Claude, privée à l'app et vérifiée par e-mail.

## En bref

QuotaBar affiche dans la barre de menus macOS les quotas Claude (session 5 h,
hebdomadaire, par modèle) de plusieurs comptes à la fois. Chaque compte a une connexion
Claude propre à l'app, séparée des sessions de travail : un incident de l'app ne
déconnecte plus jamais une session.

- **Prérequis** : macOS 13+ et Swift 6.
- **Compilation** : `swift test` pour les tests, `make app` pour assembler `QuotaBar.app`.
- **Données lues** : les identifiants de l'emplacement privé de chaque compte, écrits par
  `claude` seul et relus via `/usr/bin/security`. L'app n'écrit jamais elle-même dans un
  emplacement de session de Claude Code (seul « Réparer », sur clic, y lance `claude auth login`)
  et n'appelle jamais l'endpoint de jetons OAuth. Les comptes sont
  rangés dans `~/Library/Application Support/QuotaBar/`.
- **Invites du trousseau** : aucune hors geste explicite. Toute lecture passe d'abord par
  `/usr/bin/security` ; s'il échoue hors geste, Security.framework n'est pas appelé et le compte
  affiche « Autoriser l'accès ». Chaque échec de `security` et chaque accès framework ajoutent
  une ligne sans secret à `~/Library/Logs/QuotaBar/keychain.log` (horodatage, service, voie
  `tool` ou `framework`, code de sortie ou OSStatus, geste), 256 Ko au plus puis `keychain.log.1`.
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
- **Connexion privée (une par compte)** : chaque compte a son emplacement
  `~/Library/Application Support/QuotaBar/slots/<id>`, passé à `claude` dans
  `CLAUDE_CONFIG_DIR` et `CLAUDE_SECURESTORAGE_CONFIG_DIR` (entrée trousseau
  `Claude Code-credentials-<sha256(dossier)[:8]>`, écrite par `claude` seul).
  « Ajouter un compte » demande l'e-mail, cherche d'abord un jeton d'un an dans 1Password
  (voir [1Password](#1password)) et, s'il n'y en a pas, lance d'elle-même le login privé, une
  fois ; « Connecter » lance
  `claude auth login --claudeai --email <e-mail>` dans cet emplacement, lien ouvert en
  [fenêtre privée](#fenêtre-privée) : on s'y connecte avec cet e-mail, puis on autorise. Ensuite `GET /api/oauth/profile` doit renvoyer cet
  e-mail ; sinon `claude auth logout` dans l'emplacement privé, refus affiché, rien n'est gardé.
- **Lecture** : `GET /api/oauth/usage` avec le jeton de l'emplacement privé (5 h, semaine,
  semaine par modèle). Les emplacements des sessions ne servent jamais à l'usage.
- **Renouvellement délégué** : quand `expiresAt` approche, est dépassé, ou après un 401,
  `claude -p "/usage" --no-session-persistence --strict-mcp-config --settings
  '{"disableAllHooks":true,"remoteControlAtStartup":false}'` tourne dans l'emplacement privé
  (sans variable `ANTHROPIC_*` ni `CLAUDE_CODE_OAUTH_TOKEN`, E/S sur `/dev/null`, cwd
  `QuotaBar/probe`). Gardes : rien pendant la veille ni dans les 60 s après `didWake` ; délai
  de 45 s mesuré sur une horloge monotone qui ne compte pas la veille ; à son terme SIGTERM
  au groupe, jamais SIGKILL (un refresh token ne sert qu'une fois) ; un seul `claude` à la
  fois, renouvellements et logins confondus. Chaque renouvellement ajoute une ligne sans
  secret à `QuotaBar/refresh.log` (id du compte, `expiresAt` et `refreshTokenExpiresAt` avant
  et après). Backoff 1 min, 5 min, puis 15 min.
- **États** : « Connecter » (aucune connexion privée, cas des comptes existants après la
  migration) ; « Reconnexion requise » avec le bouton (jeton vide, refresh token absent, 401
  persistant) ; refus si le profil n'est pas le bon. La fin de la connexion privée
  (`refreshTokenExpiresAt`) est affichée, en orange 7 jours avant.
- **Filet d'un an** : Réglages > « Coller un jeton d'un an » range un jeton `claude
  setup-token` dans l'élément de trousseau de l'app `io.github.kodflow.claude-quota-bar.token`
  (compte = e-mail). Ce jeton n'a que `user:inference` : usage et profil lui sont refusés. Quand
  l'emplacement privé ne donne rien, l'app lit 5 h et semaine dans les en-têtes
  `anthropic-ratelimit-unified-*` d'un `POST /v1/messages` minimal (Haiku, `max_tokens: 0`, aucun jeton de sortie),
  au plus une fois toutes les 15 min par compte, et affiche « détail par modèle indisponible ».
- **Identité** : le libellé d'un compte est son e-mail. Un instantané n'est affiché que lié à
  l'e-mail du compte ; il n'est écrit dans `status.json` (champ `verifiedEmail`) et ne sert
  aux alertes que s'il vient de l'emplacement privé vérifié.
- **Compte actif réel** : pour chaque dossier `~/.claude-usage/<slug>`, l'app lit (lecture
  seule) le profil du compte présent dans son emplacement de session, avec un cache
  {service, date de modification}, et écrit `identity.json` (e-mail, uuid, date, rien de
  secret) dans le dossier. L'emplacement nommé par `active` est diagnostiqué (voir
  [Réparer l'emplacement de session](#réparer-lemplacement-de-session)). Un jeton de session
  expiré n'est jamais renouvelé par l'app. La carte « actif dans Claude Code » montre le compte
  réellement connecté ; s'il vient d'un autre emplacement que le sien, elle l'indique
  (« via l'emplacement <slug> »).
- **Bascule** : « Basculer » écrit `~/.claude-usage/active` (sessions lancées ensuite) ; menu
  `…` : « Connecter / Reconnecter… », « Modifier l'e-mail… », « Retirer… » (la connexion
  privée est fermée par `claude auth logout`). Importer un dossier existant reste possible
  depuis l'engrenage.
- Les comptes sont rangés dans `~/Library/Application Support/QuotaBar/accounts.json`
  (version 3, champ `email` ; un nom qui est une adresse devient l'e-mail à la migration) ;
  `status.json`, à côté, reprend les % et erreurs de chaque compte (jamais de jeton).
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

## Réparer l'emplacement de session

`super-claude` lance Claude Code avec `CLAUDE_SECURESTORAGE_CONFIG_DIR=~/.claude-usage/<slug>`,
le slug étant celui de `~/.claude-usage/active`. Un `/login` fait pendant que le navigateur était
connecté à un autre compte range cet autre compte dans l'emplacement. L'app diagnostique
l'emplacement actif (`SessionSlotDiagnosis`, testé) au lancement, à chaque bascule, puis toutes les
minutes, et affiche sous la liste :

| État | Message | Geste |
|------|---------|-------|
| autre compte suivi | « L'emplacement actif « slug » contient X, pas Y. » | Réparer |
| compte non suivi | « … contient X, compte non suivi, pas Y. » | Réparer, Suivre ce compte |
| dossier absent | « … n'existe pas encore : connectez Y pour le créer. » | Connecter |
| aucune connexion | « … n'a aucune connexion Claude (jamais connecté ou déconnecté). » | Connecter |
| connexion expirée | `refreshTokenExpiresAt` passé : « … a expiré : reconnectez Y. » | Connecter |

Un emplacement dont l'identité ne peut pas être lue (jeton d'accès expiré, réseau) ne déclenche
aucun message, sauf si `identity.json` a été écrit après la dernière modification de l'entrée.
Basculer vers un compte dont l'emplacement est faux reste possible : le message s'affiche aussitôt.

« Réparer » / « Connecter » lance, par le même sérialiseur que les logins privés,
`claude auth login --claudeai --email <Y>` avec `CLAUDE_SECURESTORAGE_CONFIG_DIR=~/.claude-usage/<slug>`
seul (pas de `CLAUDE_CONFIG_DIR`, comme `super-claude`), sans `ANTHROPIC_*` ni
`CLAUDE_CODE_OAUTH_TOKEN`. C'est `claude` qui écrit son emplacement ; l'app relit ensuite l'entrée
`Claude Code-credentials-<sha256(dossier)[:8]>` et le profil :

- **Y** : réussite, `identity.json` réécrit, message effacé. Les sessions déjà ouvertes gardent
  l'ancien compte : il faut les relancer.
- **un autre compte** (vrai login) : échec explicite, l'emplacement est laissé tel quel (jamais
  de déconnexion automatique d'une session), « Réessayer » relance.
- **un simple renouvellement** par une session ouverte sur l'emplacement : l'attente continue.
- **annulation ou 5 min sans login** : `claude` est arrêté, rien n'est modifié par l'app.

## Fenêtre privée

claude.ai connecte le compte du navigateur : dans une fenêtre normale, le compte déjà connecté
remplacerait celui demandé. Les deux logins (privé et « Réparer ») donnent donc à `claude` un
navigateur qui n'ouvre rien : le script `QuotaBar/bin/authorize-browser.sh` range le lien du flux
automatique (retour sur `localhost`) dans un fichier temporaire privé (`QUOTABAR_AUTHORIZE_FILE`),
et l'app l'ouvre en fenêtre privée (`PrivateBrowser`, testé) : le navigateur par défaut s'il sait
le faire, sinon Chrome (`--incognito`), Firefox (`--private-window`), Brave, Edge (`--inprivate`)
ou Chromium, via `open -n -b <id> --args <option> <lien>`. Sans aucun d'eux (Safari seul), le lien
s'ouvre dans le navigateur par défaut avec la consigne de se connecter avec le bon e-mail. La
fenêtre de connexion garde « Ouvrir à nouveau » et « Copier le lien ». Si le script n'a rien
rangé, le lien affiché par `claude` (flux manuel, extrait de la sortie malgré l'OSC 8 et les
couleurs ANSI) est ouvert à la place, avec un champ pour coller le code donné par la page.

## Réglages

Engrenage du popover > « Réglages… » : une petite section repliable s'affiche au-dessus du pied.

- **Lancer au démarrage** : interrupteur branché sur `SMAppService.mainApp`. L'état est relu
  du service à chaque affichage (jamais un booléen stocké). Si `register()` échoue, l'erreur
  s'affiche dans la section. Si macOS demande l'approbation (`requiresApproval`), une phrase
  l'explique et un bouton ouvre Réglages Système > Ouverture.
- **Rafraîchissement** : 1, 2, 5 (défaut), 10 ou 15 min, gardé dans `UserDefaults` et appliqué
  tout de suite aux boucles de lecture. Seul l'intervalle de base change ; le backoff 429 et
  le renouvellement délégué gardent leur logique.
- **Coller un jeton d'un an** : choix du compte, champ masqué, « Ranger » : remplace le jeton
  d'un an de ce compte dans l'élément de trousseau de l'app. Le jeton n'est jamais affiché.
  « Importer depuis 1Password » fait la même chose depuis 1Password, pour le compte choisi ou,
  sans choix, pour tous les comptes qui ont un e-mail.
- **Jeton de compte de service 1Password** : champ masqué, « Tester et ranger » (voir
  [1Password](#1password)).
- **Notifier à 80 % et 95 %** : désactivé par défaut. Notification macOS locale (aucun
  réseau, aucun courriel), une seule fois par fenêtre et par reset ; si les deux seuils sont
  franchis d'un coup, seul le plus haut part. La permission n'est demandée qu'à l'activation.
  Le calcul est pur (`UsageAlerts` dans `QuotaCore`, testé) ; les alertes déjà vues sont
  gardées entre deux lancements. Les notifications exigent `QuotaBar.app` (pas `swift run`).

## 1Password

Le jeton d'un an d'un compte peut venir de 1Password au lieu d'être collé. L'app passe par la CLI
`op` (cherchée dans `/opt/homebrew/bin/op`, `/usr/local/bin/op`, puis le PATH du shell de login) et
par un **compte de service 1Password** : ni Touch ID, ni intégration de l'app 1Password, ni
autorisation qui expire.

### Mise en place

1. Créer un coffre dédié (par exemple « QuotaBar ») et y ranger les jetons (voir la convention).
2. Créer un compte de service qui ne lit que ce coffre :

   ```sh
   op service-account create QuotaBar --vault QuotaBar:read_items
   ```

3. Coller le jeton affiché (`ops_…`) dans Réglages > « Jeton de compte de service 1Password », puis
   « Tester et ranger ». L'app le teste avant de le ranger : `op whoami` doit répondre
   `SERVICE_ACCOUNT`, puis `op vault list` et la recherche des jetons. En cas de réussite, le jeton
   est rangé dans l'élément de trousseau de l'app `io.github.kodflow.claude-quota-bar.op-service-account`
   (compte `QuotaBar`, même ACL que le jeton d'un an ; il remplace l'ancien), un compte-rendu sans
   secret s'affiche (coffres visibles, nombre de jetons trouvés, comptes associés, comptes sans
   jeton, e-mails non suivis avec « Ajouter ce compte », jamais d'ajout silencieux), et l'import
   repart aussitôt pour tous les comptes. En cas d'échec, rien n'est remplacé. Même geste pour une
   rotation du jeton.

Le jeton du compte de service n'est passé à `op` que dans `OP_SERVICE_ACCOUNT_TOKEN`, dans
l'environnement du processus (jamais en argument), sans `OP_ACCOUNT` ni `OP_SESSION_*`. Sans
jeton rangé, l'app n'appelle jamais `op` : l'ajout d'un compte passe au login privé et les
réglages l'indiquent.

### Convention de l'élément

Catégorie API Credential, tag `quotabar`, champ texte `email` = e-mail du compte Claude, jeton
`claude setup-token` (`sk-ant-oat…`, scope `user:inference`) dans le champ `credential`. Le titre
est libre. Un élément API Credential sans tag est aussi retenu si son champ `email` est présent et
que son `credential` est un jeton `sk-ant-oat…`. Un élément API Credential standard, créé à la main
dans l'app 1Password (dans n'importe quelle langue), convient donc : « Nom d'utilisateur » (id
`username`) = e-mail du compte, jeton dans le champ `credential`. Les champs sont reconnus par leur
id, pas par leur libellé : e-mail = libellé `email`, sinon `username`, sinon un champ de type e-mail,
pourvu que la valeur ressemble à une adresse. Si plusieurs éléments portent le même e-mail, le
plus récemment modifié (`updated_at`) l'emporte.

### Recherche

Aucun chemin en dur : `op vault list`, puis `op item list --vault <id>` pour chaque coffre visible,
puis `op item get <id> --vault <coffre> --format json` (seul l'e-mail est extrait de cette sortie ;
la valeur du jeton n'en est jamais lue), jusqu'à trouver chaque e-mail cherché (comparé sans casse) ; enfin l'app construit
`op://<coffre>/<élément>/credential` pour `op read`. Les sorties d'`op` ne sont lues qu'en
mémoire, jamais journalisées, affichées ni écrites. Le jeton est rangé dans l'élément de trousseau
de l'app (`io.github.kodflow.claude-quota-bar.token`, compte = e-mail), comme un jeton collé.

### Quand l'app appelle `op`

Les comptes de service ont des quotas de requêtes horaires et journaliers : jamais dans la boucle
de lecture des quotas, seulement

- à l'ajout d'un compte : jeton trouvé, il est importé et les quotas 5 h et semaine s'affichent
  aussitôt ; sinon le login privé part, une fois ;
- au lancement, en un seul passage pour tous les comptes ;
- au plus toutes les 6 h, pour capter un jeton remplacé dans 1Password ;
- sur « Importer depuis 1Password » (Réglages, ou menu `…` du compte) ;
- quand le jeton d'un an rangé reçoit un 401 : un seul passage par compte, jusqu'à la prochaine
  lecture réussie ou au prochain jeton rangé ;
- à la validation d'un jeton de compte de service.

Un passage automatique ne réécrit jamais un jeton identique dans le trousseau, ni un jeton rangé
qu'il n'a pas pu lire, et n'ouvre jamais d'invite. Chaque appel a 60 s,
puis `op` reçoit SIGTERM. `op` absent ou en échec : aucun message bloquant.

### Identité

Un jeton d'un an n'a pas le scope profil. La correspondance repose sur le champ `email` de
l'élément ; le compte affiche « Jeton 1Password, identité non vérifiée ». La connexion privée,
quand elle existe, reste prioritaire (détail par modèle, identité vérifiée) ; le jeton sert de
source sans elle, et de filet ensuite.
