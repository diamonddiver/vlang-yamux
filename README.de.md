# vlang-yamux

[![test](https://github.com/diamonddiver/vlang-yamux/actions/workflows/test.yml/badge.svg)](https://github.com/diamonddiver/vlang-yamux/actions)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Ein V-Sprachport von HashiCorp's [yamux](https://github.com/hashicorp/yamux) — Yet Another
Multiplexer. Damit können Sie viele unabhängige, durchsatzgesteuerte logische Ströme über eine
einzelne bereits etablierte Verbindung (z. B. eine TCP-Verbindung) ausführen, jeder mit eigenem
`Open`/`Accept`/`Close`/`Read`/`Write`.

**Status: v0.1.0 Proof-of-Concept.** Es spiegelt das Wire-Protokoll von hashicorp/yamux (Frame-Layout,
Flags, Durchsatzsteuerung, Keepalive) eng genug wider, um ein treuer Port und keine Neugestaltung zu sein,
es hat aber noch keine produktive Härtung durchlaufen. Behandeln Sie es als Ausgangspunkt. [Siehe CHANGELOG](CHANGELOG.md) für die Versionshistorie.

## Warum V

Dieses Projekt existiert, um zu sehen, ob yamux's Kerndesign — ein Thread, der den Wire liest,
gepufferte Kanäle pro Stream für blockierende Reader, Mutex/Condition-geschützte Fensterabrechnung —
sich sauber in V's Parallelisierungsprimitive (`spawn`, `chan`, `sync.Mutex`) übersetzt,
ohne eine Event-Schleife oder asynchrone Laufzeit. Das ist der Fall: ein dedizierter Reader-Thread
demultiplext eingehende Frames in Pro-Stream-Kanäle, und Stream-Lese-/Schreibvorgänge blockieren
(mit konfigurierbaren Timeouts) statt zu polling.

## Installation / Import

```
git clone https://github.com/diamonddiver/vlang-yamux
```

Dieses Repository ist das `yamux`-Modul (siehe `v.mod`). Verwenden Sie es wie jedes andere V-Modul
— über `v.mod`-Abhängigkeiten oder indem Sie dieses Verzeichnis (oder einen symbolischen Link namens `yamux`)
auf V's Modulsuchpfad platzieren — dann:

```v
import yamux
```

## Schnelle Verwendung

```v
import net
import yamux

// server side: wrap each accepted connection in its own Session
mut listener := net.listen_tcp(.ip, '127.0.0.1:7777')!
mut conn := listener.accept()!
mut session := yamux.server(conn, yamux.default_config())!

mut stream := session.accept_stream()! // blocks until the peer opens one
mut buf := []u8{len: 4096}
n := stream.read(mut buf)!
stream.write(buf[..n])!
stream.close()!
session.close()!
```

```v
import net
import yamux

// client side: dial, then open as many streams as you like over one conn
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

Öffentliche API-Oberfläche (wird als stabiler Vertrag behandelt — siehe `AGENTS.md`):

- `yamux.client(conn net.TcpConn, cfg Config) !&Session` — Client-Seite, lokal geöffnete Ströme
  erhalten ungerade IDs
- `yamux.server(conn net.TcpConn, cfg Config) !&Session` — Server-Seite, lokal geöffnete Ströme
  erhalten gerade IDs
- `Session.open_stream() !&Stream`, `Session.accept_stream() !&Stream`, `Session.close() !`,
  `Session.is_closed() bool`
- `Stream.read(mut buf []u8) !int`, `Stream.write(buf []u8) !int`, `Stream.close() !`,
  `Stream.id() u32`

Ein vollständiges ausführbares Beispiel (Dial/Listen, einen Stream öffnen/akzeptieren, Bytes zurück echoen)
befindet sich unter `examples/echo/` — siehe die Header-Kommentare in `examples/echo/client.v` und
`examples/echo/server.v` für die genauen Befehle zum Ausführen.

**Hinweis:** `AGENTS.md` und `CLAUDE.md` sind Konfigurationsdateien für KI-Coding-Assistenten für Entwickler,
die Claude Code, Cursor oder ähnliche Tools verwenden. Ignorieren Sie sie, wenn Sie eines dieser Tools nicht verwenden.

## Konfigurationsparameter (`config.v`)

`yamux.default_config()` gibt zurück:

| Feld | Standard | Bedeutung |
|---|---|---|
| `accept_backlog` | `256` | max. ausstehende eingehende Ströme gepuffert, bevor `accept_stream()` sie verarbeitet |
| `enable_keepalive` | `true` | regelmäßig den Peer Ping senden und Pong erwarten |
| `keepalive_interval` | `30s` | wie oft ein Keepalive-Ping gesendet wird |
| `keepalive_timeout` | `15s` | wie lange auf einen Pong gewartet wird, bevor die Sitzung als tot behandelt wird |
| `connection_write_timeout` | `10s` | Obergrenze für einen einzelnen Schreibvorgang auf die zugrunde liegende Verbindung |
| `initial_stream_window_size` | `256 * 1024` Bytes | startierendes Empfangsfenster pro Stream |
| `max_stream_window_size` | `16 * 1024 * 1024` Bytes | Obergrenze, zu der das Empfangsfenster eines Streams wachsen darf |

Rufen Sie `yamux.validate_config(cfg)!` auf, um unsinnige Überschreibungen (z. B. nicht-positive
Timeouts, Fenster unter der sinnvollen Untergrenze) abzulehnen, bevor Sie eine benutzerdefinierte `Config`
an `client()`/`server()` übergeben.

## Skalierungsmuster für leistungsstarke TCP-Server

Dieses Modul multiplext *logische Ströme über eine bereits offene Verbindung* — es implementiert
absichtlich keine Event-Schleife und multiplext nicht viele Raw-Sockets neu (das ist ein anderes Problem,
gelöst durch eine Accept-Schleife). Das beabsichtigte Einbettungsmuster auf Linux und Windows:

- Führen Sie **eine `yamux.Session` pro akzeptierte TCP-Verbindung** aus, jede mit ihrem eigenen
  internen Reader-Thread, der Frames in Pro-Stream-Kanäle demultiplext.
- Der Durchsatz skaliert durch die Ausführung **vieler Sitzungen gleichzeitig** (eine pro Verbindung,
  unabhängig `spawn`t), nicht durch schnellere interne Schleifen einer einzelnen Sitzung.
- Innerhalb einer Sitzung teilen Ströme die eine zugrunde liegende Verbindung, sind aber sonst unabhängig:
  jeder hat sein eigenes Durchsatzsteuerungsfenster und kann von verschiedenen Threads aus gleichzeitig
  gelesen/geschrieben werden.

Siehe `examples/echo/server.v` für dieses Muster: es `spawn`t einen Handler pro akzeptierte Verbindung
(jeder die Verbindung in seine eigene `Session` wickelt), und darin `spawn`t einen Handler pro
akzeptierten Stream.

## Entwicklung

```
make test         # v test .
make vet          # v vet .
make fmt          # v fmt -w .
make build        # v -shared . (this is a library with no `main` — plain `v build .` fails on purpose)
make docker-test  # v test . + v vet . inside the pinned V toolchain container (no local V install needed)
make docker-build # cross-builds yamux_linux.so + yamux_windows.dll via Docker, exported into ./dist
```

Die Docker-Ziele fixieren einen genauen `v`-Toolchain-Commit, sodass Builds reproduzierbar sind, unabhängig davon,
welche (falls überhaupt) V-Version auf dem Host installiert ist. Wenn Sie diesen Pin aktualisieren, aktualisieren Sie
`V_VERSION` sowohl im Standard-`ARG V_VERSION` des `Dockerfile` als auch in der `V_VERSION`-Variable des Makefile
zusammen — sie müssen synchron bleiben, da `make docker-test`/`make docker-build` den Wert des Makefile als Build-Arg
an das Dockerfile übergeben.

## Architektur

Für Details zur Designbegründung, zum Parallelisierungsmodell und zum Frame-Protokoll siehe
[docs/design/](docs/design/) — es erklärt, warum V's Parallelisierungsprimitive (`spawn`, `chan`,
`sync.Mutex`) sich sauber zum ursprünglichen Go yamux abbilden.

## Beitragen

Siehe [CONTRIBUTING.md](CONTRIBUTING.md) für Anleitungen zum Melden von Bugs, zum Ausführen von Tests
und zum Einreichen von PRs.

## Lizenz

MIT — siehe [LICENSE](LICENSE). Dies ist ein unabhängiger Port; er steht in keiner Verbindung zu HashiCorp
und wird von HashiCorp nicht unterstützt.

💎
