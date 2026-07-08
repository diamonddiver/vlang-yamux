# vlang-yamux

[![test](https://github.com/diamonddiver/vlang-yamux/actions/workflows/test.yml/badge.svg)](https://github.com/diamonddiver/vlang-yamux/actions)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Un puerto al lenguaje V de [yamux](https://github.com/hashicorp/yamux) de HashiCorp — Yet Another Multiplexer (Aún Otro Multiplexor). Te permite ejecutar muchos flujos lógicos independientes, controlados por flujo, sobre una única conexión ya establecida (por ejemplo, una conexión TCP), cada uno con sus propias operaciones `Open`/`Accept`/`Close`/`Read`/`Write`.

**Estado: v0.1.0 prueba de concepto.** Refleja el protocolo de cable de hashicorp/yamux (diseño de tramas, banderas, control de flujo, keepalive) lo suficientemente cerca como para ser una implementación fiel, no un rediseño, pero no ha recibido endurecimiento para producción. Trátalo como un punto de partida. [Ver CHANGELOG](CHANGELOG.md) para el historial de versiones.

## Por qué V

Este proyecto existe para ver si el diseño central de yamux — una gorrutina leyendo del cable, canales con búfer para cada flujo en los que los lectores pueden bloquearse, gestión de ventana protegida por mutex/condición — se traduce limpiamente a las primitivas de concurrencia de V (`spawn`, `chan`, `sync.Mutex`) sin un bucle de eventos o un tiempo de ejecución asincrónico. Así es: un hilo lector dedicado demultiplexa tramas entrantes en canales por flujo, y las lecturas/escrituras de flujo se bloquean (con tiempos de espera configurables) en lugar de hacer sondeo.

## Instalar / importar

```
git clone https://github.com/diamonddiver/vlang-yamux
```

Este repositorio es el módulo `yamux` (ver `v.mod`). Consúmelo de la misma manera que se consume cualquier módulo de V — a través de dependencias en `v.mod` o poniendo este directorio (o un enlace simbólico llamado `yamux`) en la ruta de búsqueda de módulos de V — entonces:

```v
import yamux
```

## Uso rápido

```v
import net
import yamux

// lado del servidor: envuelve cada conexión aceptada en su propia Session
mut listener := net.listen_tcp(.ip, '127.0.0.1:7777')!
mut conn := listener.accept()!
mut session := yamux.server(conn, yamux.default_config())!

mut stream := session.accept_stream()! // se bloquea hasta que el par abre una
mut buf := []u8{len: 4096}
n := stream.read(mut buf)!
stream.write(buf[..n])!
stream.close()!
session.close()!
```

```v
import net
import yamux

// lado del cliente: conecta, luego abre tantos flujos como desees sobre una conexión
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

Superficie de API pública (tratada como un contrato estable — ver `AGENTS.md`):

- `yamux.client(conn net.TcpConn, cfg Config) !&Session` — lado del cliente, los flujos abiertos localmente obtienen IDs impares
- `yamux.server(conn net.TcpConn, cfg Config) !&Session` — lado del servidor, los flujos abiertos localmente obtienen IDs pares
- `Session.open_stream() !&Stream`, `Session.accept_stream() !&Stream`, `Session.close() !`, `Session.is_closed() bool`
- `Stream.read(mut buf []u8) !int`, `Stream.write(buf []u8) !int`, `Stream.close() !`, `Stream.id() u32`

Un ejemplo completamente ejecutable (conectar/escuchar, abrir/aceptar un flujo, devolver bytes) se encuentra bajo `examples/echo/`. Los comentarios de encabezado en `examples/echo/client.v` y `examples/echo/server.v` contienen los comandos exactos para ejecutarlo.

**Nota:** `AGENTS.md` y `CLAUDE.md` son archivos de configuración para asistentes de codificación IA como Claude Code, Cursor y herramientas similares. Ignóralos si no utilizas alguno de estos.

## Parámetros de configuración (`config.v`)

`yamux.default_config()` devuelve:

| Campo | Predeterminado | Significado |
|---|---|---|
| `accept_backlog` | `256` | máximo de flujos entrantes pendientes almacenados en búfer antes de que `accept_stream()` los extraiga |
| `enable_keepalive` | `true` | envía Ping periódicamente al par y espera una Pong |
| `keepalive_interval` | `30s` | con qué frecuencia se envía un Ping de keepalive |
| `keepalive_timeout` | `15s` | cuánto tiempo esperar por una Pong antes de considerar la sesión como muerta |
| `connection_write_timeout` | `10s` | límite de tiempo para una única escritura a la conexión subyacente |
| `initial_stream_window_size` | `256 * 1024` bytes | tamaño inicial de la ventana de recepción por flujo |
| `max_stream_window_size` | `16 * 1024 * 1024` bytes | tamaño máximo al que puede crecer la ventana de recepción por flujo |

Llama a `yamux.validate_config(cfg)!` para rechazar configuraciones sin sentido (por ejemplo, tiempos de espera no positivos, ventanas por debajo del mínimo razonable) antes de pasar una `Config` personalizada a `client()`/`server()`.

## Patrón de escalado para servidores TCP de alto rendimiento

Este módulo multiplexa *flujos lógicos sobre una única conexión ya abierta* — deliberadamente no reimplementa un bucle de eventos ni multiplexa muchos sockets en bruto (ese es un problema diferente, resuelto por un bucle de aceptación). El patrón de incrustación previsto, tanto en Linux como en Windows:

- Ejecuta **una `yamux.Session` por cada conexión TCP aceptada**, cada una con su propio hilo lector interno demultiplexando tramas en canales por flujo.
- El rendimiento se escala ejecutando **muchas sesiones de forma concurrente** (una por conexión, lanzadas de forma independiente), no haciendo el bucle interno de una única sesión más rápido.
- Dentro de una sesión, los flujos comparten la única conexión subyacente pero por lo demás son independientes: cada uno tiene su propia ventana de control de flujo y se puede leer/escribir de forma concurrente desde diferentes hilos.

Ver `examples/echo/server.v` para este patrón: lanza un manejador por cada conexión aceptada (cada una envolviendo la conexión en su propia `Session`), y dentro de eso, lanza un manejador por cada flujo aceptado.

## Desarrollo

```
make test         # v test .
make vet          # v vet .
make fmt          # v fmt -w .
make build        # v -shared . (esto es una biblioteca sin `main` — una llamada simple a `v build .` falla a propósito)
make docker-test  # v test . + v vet . dentro del contenedor de herramientas V fijado (sin V instalado localmente)
make docker-build # compila yamux_linux.so + yamux_windows.dll de manera cruzada mediante Docker, exportados a ./dist
```

Los objetivos de Docker fijan un commit exacto de herramientas `v` para que las compilaciones sean reproducibles independientemente de qué versión de V (si la hay) esté instalada en el host. Si actualizas ese pin, actualiza `V_VERSION` tanto en el valor predeterminado `ARG V_VERSION` del `Dockerfile` como en la variable `V_VERSION` del Makefile juntos — deben mantenerse sincronizados ya que `make docker-test`/`make docker-build` pasan el valor del Makefile como argumento de compilación del Dockerfile.

## Arquitectura

Para detalles sobre la fundamentación de diseño, el modelo de concurrencia y el protocolo de tramado, ver [docs/design/](docs/design/) — explica por qué las primitivas de concurrencia de V (`spawn`, `chan`, `sync.Mutex`) se asignan limpiamente al yamux de Go original.

## Contribución

Ver [CONTRIBUTING.md](CONTRIBUTING.md) para obtener instrucciones sobre cómo reportar errores, ejecutar pruebas y enviar PRs.

## Licencia

MIT — ver [LICENSE](LICENSE). Este es un puerto independiente; no está afiliado con ni respaldado por HashiCorp.

💎
