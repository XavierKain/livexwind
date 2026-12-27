# LiveXWind

Le vent de tes spots sur iPhone et Apple Watch : app, carte, widgets, complication et activité en direct (Dynamic Island).

## Ce que ça fait

- **Plusieurs balises, cinq sources** : FFVL (balisemeteo.com, France), Wind Morbihan (baie de
  Quiberon), Windguru (le monde entier, dont Tarifa / Campo de Futbol), Meteo.cat (réseau XEMA de
  Catalogne, dont Àger) et KWind (stations de la communauté kite, relevé à la minute).
  Le serveur relève toutes les balises suivies et surveille les seuils de chacune.
- **Mes spots** : les balises suivies et leur vent, celles qui ne disent rien rangées à part. Toucher
  une ligne ouvre le spot, toucher son épingle le met en activité en direct : deux gestes séparés.
- **Carte** : toutes les balises connues autour d'un point, relues toutes les minutes à l'écran.
- **Relevé live** : vent moyen, rafales, mini, direction (rose des vents + degrés), température.
- **Graphe d'évolution** : force moyenne, rafales, et flèches de direction sur 3 / 6 / 12 / 24 h,
  avec un curseur au doigt (glissement horizontal ; le glissement vertical laisse défiler la page).
- **km/h ⇄ nœuds** : bascule instantanée dans l'app, et paramètre par widget (appui long → *Modifier le widget*).
- **Widgets** : petit, moyen, grand, plus rectangulaire / circulaire / inline sur l'écran verrouillé.
- **Activité en direct** : le vent d'**un** spot épinglé à la main, sur l'écran verrouillé et l'île
  dynamique. Consulter un autre spot n'y change rien.
- **Alertes de seuil** : notification quand le vent franchit un seuil haut (ça monte) ou retombe sous
  un seuil bas, au choix sur le vent moyen ou les rafales, avec plage horaire et anti-spam.
  Les seuils sont comparés sur la valeur **affichée** (13 nds réglés = 13 nds lus), sinon un arrondi
  suffit à rater une alerte.
- **Alerte de direction** : notification au moment où le vent bascule dans un secteur choisi
  (relèvement ± ouverture), pour ne pas surveiller une rotation attendue.
  Elles sont évaluées à chaque relevé lu par l'app et à chaque réveil `BGAppRefreshTask` —
  iOS fixe la cadence de ces réveils, une alerte peut donc arriver au relevé suivant.

## Ce que vaut un relevé

Quatre états, une seule règle, écrite deux fois à l'identique (`feed/freshness.py` pour le serveur,
`Shared/Freshness.swift` pour l'app, le widget et la montre) :

| État | Ce que ça veut dire | À l'écran |
|---|---|---|
| en direct | relevé plus jeune que le silence normal de la balise | plein, coloré |
| pas actualisé | notre copie a vieilli, personne n'a relu la balise depuis | contour, horloge |
| hors ligne | on vient de la relire, elle ne publie plus | gris, sans chiffre |
| aucun relevé | rien n'a jamais été lu | point creux |

« Hors ligne » accuse la balise : il n'est dit qu'après l'avoir relue, et ne tient qu'un quart
d'heure. Les deux heures (celle du relevé, `t`, et celle de la dernière lecture réussie, `checkedAt`)
voyagent donc toujours ensemble.

App ouverte, `Shared/RefreshPolicy.swift` relit chaque balise à l'heure où son prochain relevé est
attendu, et de moins en moins souvent quand elle s'avère muette. Les sources (lecture directe,
serveur, miroir public) sont interrogées **ensemble** et fondues au fur et à mesure par
`Shared/SnapshotAssembly.swift` : l'écran n'attend pas la plus lente.

## Rythme de mise à jour

**La cadence n'est pas la même d'une station à l'autre** — mesuré : windguru Tarifa publie toutes
les 60 s, le capteur windmorbihan de l'Isthme toutes les 120 s, la balise FFVL du Pyla toutes les
10 min. Elle n'est donc jamais supposée : le serveur la déduit des relevés eux-mêmes
(`observed_period`, le plus petit écart récent — un trou de transmission allonge un écart, jamais
l'inverse) et la publie dans le flux sous `period`.

L'app et le widget s'y calent. Côté serveur, la balise affichée est guettée toutes les 25 s quand la
source est une API JSON bon marché (windguru, windmorbihan) — c'est aussi ce qui permet de *mesurer*
une cadence rapide ; pour la FFVL, dont chaque lecture coûte deux requêtes HTML et qui publie de
toute façon toutes les 10 min, le réveil est programmé juste après le relevé attendu.

Le widget, lui, est plafonné à 5 min : iOS ne rafraîchit un widget que quelques dizaines de fois par
jour, viser la minute ne ferait que gaspiller ce budget.

## Les cinq sources

**FFVL / balisemeteo.com** masque les valeurs (`!!! WARNING !!!`) tant que le client n'a pas de
session PHP : on fait une requête d'amorçage sur l'accueil pour obtenir le cookie, puis on lit la
fiche balise et on parse le tableau HTML.

**windmorbihan.com** est une SPA sans URL par balise, mais expose une vraie API JSON (repérée en
écoutant le réseau avec `tools/probe_windmorbihan.py`) :

```
backend.windmorbihan.com/capteurs/list.json            30 capteurs de vent
private2.windmorbihan.com/mesures/getlastalljson.json  dernier relevé de tous (15 Ko)
private2.windmorbihan.com/mesures/history.json         historique 48 h (~6 Mo)
```

Les vitesses y sont en nœuds, converties en km/h (l'unité interne). Le téléphone ne télécharge que
les deux premiers fichiers ; `history.json` n'est lu qu'une fois par le serveur, au premier suivi
d'un capteur, puis l'historique s'accumule à partir des relevés courants.

**windguru.cz** expose trois points d'entrée publics, sans authentification :

```
int/iapi.php?q=station&id_station=N&weather=false     fiche de la station
int/iapi.php?q=station_data_current&id_station=N      relevé courant
int/iapi.php?q=station_data&id_station=N&from=&to=    historique
```

Vitesses en nœuds là aussi (vérifié : la page affiche « 0.8 knots / max 2.5 » quand l'API renvoie
`wind_avg 0.8 / wind_max 2.5`). Leur **recherche**, en revanche, exige un compte : le serveur tient
donc son propre index (`feed/windguru.py`, balayage lent et repris des fiches `q=station`,
~13 500 identifiants), qui alimente `/api/sensors?provider=wg&q=…`. En attendant que l'index soit
complet, coller un lien `windguru.cz/station/…` fonctionne immédiatement.

**meteo.cat** (réseau XEMA de Catalogne) rend ses pages côté serveur : le tableau semi-horaire de
`observacions/xema/dades?codi=WQ` donne VVM (vent moyen), DVM (direction) et VVX (rafale), déjà en
km/h et en heures TU — donc en UTC, sans conversion. C'est la source d'Àger, station « Montsec
d'Ares ». Ses stations sont identifiées par un **code alphabétique** et non par un nombre : c'est
pour elles que `Balise` porte un `code` distinct de son identifiant numérique interne.

**kwind.app** est la seule source sans page lisible ni API REST : son serveur HTTP ne fait qu'écho,
tout passe par une **WebSocket** à la racine de `api.kwind.app`, sous-protocole `2.11.0`, avec un
protocole applicatif en JSON simple (`identify` puis `subscribe` sur les canaux `station`,
`winddata` et `stations`). Vitesses en nœuds, converties. Chaque station peut porter une correction
d'étalonnage de son propriétaire (`windspeedAdjusted`) : on affiche la valeur corrigée, comme le
site, sinon on n'afficherait pas la même chose que lui.

Comme ce protocole n'a rien de standard, il n'est implémenté que côté serveur : l'app, le widget et
la montre lisent le relevé publié plutôt que d'embarquer un client WebSocket. La fraîcheur est la
même — le serveur interroge la station toutes les 25 s.

> Windfinder a été écarté : son API exige un en-tête `WF-AUTH` qu'il faudrait extraire de leur
> client web, ce qui serait fragile autant que discutable.

## Comment la donnée est récupérée

`balisemeteo.com` masque les valeurs (`!!! WARNING !!!`) tant que le client n'a pas de session PHP.
`BaliseClient` fait donc une requête d'amorçage sur l'accueil pour obtenir le cookie, puis lit la fiche
balise et parse le tableau HTML. Le site ne publiant l'historique qu'en images PNG,
le serveur publie `docs/balise-64.json`
(48 h d'historique) sur GitHub Pages à chaque relevé. L'app lit l'historique du serveur en direct
quand elle est sur Tailscale, et retombe sur GitHub Pages sinon.

> Le cron `schedule` de GitHub Actions ne s'est jamais déclenché sur `*/10` — les horaires ne sont
> pas garantis. `feed.yml` ne sert plus qu'au dépannage manuel.

## Push APNs (serveur)

`server/livexwind_server.py` tourne en systemd sur le serveur Hetzner (`livexwind.service`,
port 7110, joint depuis l'iPhone par Tailscale : `http://100.117.213.59:7110`). Il fait deux choses :

- **API d'enregistrement** — l'app y dépose son token d'activité en direct, son token
  *push-to-start* (iOS 17.2+), son token d'appareil et ses seuils d'alerte.
- **Pousseur** : dès qu'un relevé tombe, il met à jour l'activité en direct du spot épinglé
  (`feed/activity.py`), la relance avant la limite de 8 h d'iOS, et envoie les alertes de seuil. Une
  activité balayée à la main n'est pas relancée.
- **Relève à la demande** : `/api/wind` relit la balise si un relevé est attendu, `/api/overview`
  donne tous les spots d'un coup, `/api/map` toutes les balises autour d'un point.

windguru refuse une adresse qui l'interroge en rafale. Tous les appels passent donc par
`feed/windguru.py`, qui les espace, les compte, et se tait de plus en plus longtemps après un refus.

Résultat : l'activité en direct et les alertes ne dépendent plus des réveils en arrière-plan
d'iOS. Hors Tailscale, l'app le détecte et repasse en notifications locales.

Config : `~/xklip/config/livexwind.json` (team ID, key ID APNs, chemin du `.p8`, bundle ID).
Le JWT ES256 est signé directement avec `cryptography` — pas de dépendance PyJWT.

## Structure

```
App/        app SwiftUI (dial, graphe, activité en direct, réveil BGTask)
Widget/     extension WidgetKit + activité en direct
Shared/     modèles, client balise, vues partagées, intent de configuration
feed/       sources de données Python (une par site), cadence, fraîcheur, planning des relèves
tests/      Python (parseurs, serveur), Swift (règles de fraîcheur), captures d'écran en simulateur
server/     API d'enregistrement + pousseur APNs (systemd)
fastlane/   build signé + upload TestFlight
docs/       flux JSON publié sur GitHub Pages
```

Le projet Xcode est généré par [XcodeGen](https://github.com/yonaskolb/XcodeGen) depuis `project.yml` — il n'est pas versionné.

## Build & livraison

- `Build (contrôle sans signature)` : compile à chaque push sur `main`. Sur une pull request, lance
  aussi l'app en démonstration (`App/Demo.swift`) et publie une capture de chaque écran.
- `TestFlight` : lancement manuel (`Actions > TestFlight > Run workflow`), build signé via `match` + upload.

Secrets requis : `APPLE_TEAM_ID`, `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8_BASE64`, `MATCH_PASSWORD`.

Les bundle IDs sont créés automatiquement par la lane. Seule étape manuelle, une seule fois :
créer la fiche de l'app dans App Store Connect (Apps > + > Nouvelle app, iOS, nom *LiveXWind*,
bundle ID `com.xavierkain.livexwind`, SKU `livexwind`) — l'API Apple n'expose pas `POST /v1/apps`.

Données : balisemeteo.com / FFVL.
