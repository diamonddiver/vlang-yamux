# vlang-yamux

[![test](https://github.com/diamonddiver/vlang-yamux/actions/workflows/test.yml/badge.svg)](https://github.com/diamonddiver/vlang-yamux/actions)
[![Licence : MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Un port en langage V de [yamux](https://github.com/hashicorp/yamux) de HashiCorp — Yet Another
Multiplexer (Encore un autre multiplexeur). Il vous permet d'exécuter de nombreux flux logiques indépendants,
avec contrôle de flux, sur une seule connexion déjà établie (par exemple, une connexion TCP), chacun
avec ses propres opérations `Open`/`Accept`/`Close`/`Read`/`Write`.

**Statut : v0.1.0 preuve de concept.** Il reproduit fidèlement le protocole de transmission
de hashicorp/yamux (structure des trames,
drapeaux, contrôle de flux, keepalive) suffisamment pour être un vrai port plutôt qu'une refonte, mais il
n'a pas subi de renforcement pour la production. Consultez [CHANGELOG](CHANGELOG.md) pour l'historique
des versions.

## Pourquoi V

Ce projet existe pour vérifier si la conception principale de yamux — une goroutine lisant les données de
la connexion, des canaux bufférisés par flux pour que les lecteurs se bloquent,
gestion des fenêtres gardée par mutex/condition — se traduit bien dans les primitives de concurrence de V
(`spawn`, `chan`, `sync.Mutex`) sans boucle d'événements ni runtime asynchrone. C'est le cas : un thread
lecteur dédié démultiplexe les trames entrantes en canaux par flux, et les lectures/écritures de flux se
bloquent (avec des délais d'attente configurables) plutôt que d'utiliser le polling.

## Installation / import

```
git clone https://github.com/diamonddiver/vlang-yamux
```

Ce dépôt est le module `yamux` (voir `v.mod`). Utilisez-le de la même manière que n'importe quel module V
— via les dépendances `v.mod` ou en plaçant ce répertoire (ou un lien symbolique nommé `yamux`) dans le
chemin de recherche des modules de V — ensuite :

```v
import yamux
```

## Utilisation rapide

```v
import net
import yamux

// côté serveur : envelopper chaque connexion acceptée dans sa propre Session
mut listener := net.listen_tcp(.ip, '127.0.0.1:7777')!
mut conn := listener.accept()!
mut session := yamux.server(conn, yamux.default_config())!

mut stream := session.accept_stream()! // se bloque jusqu'à ce que le pair en ouvre une
mut buf := []u8{len: 4096}
n := stream.read(mut buf)!
stream.write(buf[..n])!
stream.close()!
session.close()!
```

```v
import net
import yamux

// côté client : établir une connexion, puis ouvrir autant de flux que vous le souhaitez sur une seule connexion
mut conn := net.dial_tcp('127.0.0.1:7777')!
mut session := yamux.client(conn, yamux.default_config())!

mut stream := session.open_stream()!
stream.write('hello yamux'.bytes())!

mut buf := []u8{len: 4096}
n := stream.read(mut buf)!
println(buf[..n].bytestr())

stream.close()!
session.close()!
```

Surface d'API publique (traitée comme un contrat stable — voir `AGENTS.md`) :

- `yamux.client(conn net.TcpConn, cfg Config) !&Session` — côté client, les flux ouverts localement obtiennent des identifiants impairs
- `yamux.server(conn net.TcpConn, cfg Config) !&Session` — côté serveur, les flux ouverts localement obtiennent des identifiants pairs
- `Session.open_stream() !&Stream`, `Session.accept_stream() !&Stream`, `Session.close() !`,
  `Session.is_closed() bool`
- `Stream.read(mut buf []u8) !int`, `Stream.write(buf []u8) !int`, `Stream.close() !`,
  `Stream.id() u32`

Un exemple complet exécutable (établir/écouter une connexion, ouvrir/accepter un flux, renvoyer les octets)
se trouve sous `examples/echo/` — consultez les commentaires d'en-tête dans `examples/echo/client.v` et
`examples/echo/server.v` pour connaître les commandes exactes pour l'exécuter.

**Remarque :** `AGENTS.md` et `CLAUDE.md` sont des fichiers de configuration pour les assistants de codage
IA pour les développeurs utilisant Claude Code, Cursor ou des outils similaires. Ignorez-les si vous
n'utilisez pas l'un de ces outils.

## Paramètres de configuration (`config.v`)

`yamux.default_config()` retourne :

| Champ | Par défaut | Signification |
|---|---|---|
| `accept_backlog` | `256` | maximum de flux entrants en attente bufférisés avant que `accept_stream()` les vide |
| `enable_keepalive` | `true` | envoyer périodiquement un Ping au pair et attendre un Pong |
| `keepalive_interval` | `30s` | fréquence d'envoi des Ping de maintien de connexion |
| `keepalive_timeout` | `15s` | durée d'attente d'un Pong avant de considérer la session comme morte |
| `connection_write_timeout` | `10s` | limite sur une seule écriture à la connexion sous-jacente |
| `initial_stream_window_size` | `256 * 1024` octets | fenêtre de réception initiale par flux |
| `max_stream_window_size` | `16 * 1024 * 1024` octets | plafond que la fenêtre de réception d'un flux peut atteindre |

Appelez `yamux.validate_config(cfg)!` pour rejeter les remplacements dénués de sens (par exemple, les
délais d'attente non positifs, les fenêtres inférieures au minimum raisonnable) avant de passer une `Config`
personnalisée à `client()`/`server()`.

## Motif d'évolutivité pour les serveurs TCP haute performance

Ce module gère le multiplexage de flux logiques sur une seule connexion déjà ouverte — il n'implémente
délibérément pas de boucle d'événements ni le multiplexage de nombreuses sockets brutes (c'est un problème
différent, résolu par une boucle d'acceptation). Le motif d'intégration prévu, sur Linux et Windows :

- Exécuter **une `yamux.Session` par connexion TCP acceptée**, chacune avec son propre thread lecteur
  interne démultiplexant les trames en canaux par flux.
- Le débit augmente en exécutant **plusieurs sessions concurremment** (une par connexion, créées avec
  `spawn` indépendamment), et non en accélérant la boucle interne d'une seule session.
- Au sein d'une session, les flux partagent la connexion sous-jacente unique mais sont par ailleurs
  indépendants : chacun dispose de sa propre fenêtre de contrôle de flux et peut être lu/écrit
  concurremment depuis différents threads.

Consultez `examples/echo/server.v` pour ce motif : il lance avec `spawn` un gestionnaire
par connexion acceptée (chacun enveloppant la conn dans sa propre `Session`), et au sein de cela, lance
avec `spawn` un gestionnaire par flux accepté.

## Développement

```
make test         # v test .
make vet          # v vet .
make fmt          # v fmt -w .
make build        # v -shared . (c'est une bibliothèque sans `main` — plain `v build .` échoue exprès)
make docker-test  # v test . + v vet . dans le conteneur de la chaîne d'outils V épinglée (pas besoin d'installation locale de V)
make docker-build # construit de manière croisée yamux_linux.so + yamux_windows.dll via Docker, exportés dans ./dist
```

Les cibles Docker épinglent un commit exact de la chaîne d'outils `v` afin que les builds soient
reproductibles indépendamment de la version de V installée (le cas échéant) sur l'hôte. Si vous modifiez
cette épingle, mettez à jour `V_VERSION` à la fois dans la valeur par défaut `ARG V_VERSION` du `Dockerfile`
et dans la variable `V_VERSION` du Makefile — elles doivent rester synchronisées puisque `make docker-test`/
`make docker-build` passent la valeur du Makefile en tant que paramètre de build du Dockerfile.

## Architecture

Pour plus de détails sur la justification du design, le modèle de concurrence et le protocole de trames,
consultez [docs/design/](docs/design/) — cela explique comment les primitives de concurrence de V
(`spawn`, `chan`, `sync.Mutex`) correspondent bien à yamux Go original.

## Contribuer

Consultez [CONTRIBUTING.md](CONTRIBUTING.md) pour savoir comment signaler des bugs, exécuter des tests et
soumettre des PR.

## Licence

MIT — voir [LICENSE](LICENSE). C'est un port indépendant ; il n'est ni affilié à ni approuvé par
HashiCorp.

💎
