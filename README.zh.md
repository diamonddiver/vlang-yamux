# vlang-yamux

[![test](https://github.com/diamonddiver/vlang-yamux/actions/workflows/test.yml/badge.svg)](https://github.com/diamonddiver/vlang-yamux/actions)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

HashiCorp [yamux](https://github.com/hashicorp/yamux) 的 V 语言实现 — Yet Another Multiplexer（又一个多路复用器）。它让你在单个已建立的连接（如一个 TCP 连接）上运行许多独立的、受流量控制的逻辑流，每个流都有自己的 `Open`/`Accept`/`Close`/`Read`/`Write` 操作。

**状态：v0.1.0 概念验证版本。** 其线路协议（帧布局、标志、流量控制、保活机制）与 hashicorp/yamux 的实现在细节上紧密对应，是一个忠实的移植而非重新设计，但还未经过生产环境的强化测试。将其视为一个起点即可。[参见 CHANGELOG](CHANGELOG.md) 了解版本历史。

## 为什么选择 V

本项目的目的是探索 yamux 的核心设计——一个 goroutine 读取线路、供读取器阻塞的按流缓冲通道、互斥锁/条件变量保护的窗口计数——能否清晰地转换为 V 的并发原语（`spawn`、`chan`、`sync.Mutex`），无需事件循环或异步运行时。事实证明是可以的：一个专用读取线程将传入的帧解复用到按流的通道中，流的读写操作使用可配置的超时进行阻塞，而不是轮询。

## 安装 / 导入

```
git clone https://github.com/diamonddiver/vlang-yamux
```

此仓库是 `yamux` 模块（见 `v.mod`）。使用方式与任何 V 模块相同——通过 `v.mod` 依赖或将此目录（或名为 `yamux` 的符号链接）放在 V 的模块搜索路径上——然后：

```v
import yamux
```

## 快速使用

```v
import net
import yamux

// 服务器端：将每个接受的连接包装在自己的 Session 中
mut listener := net.listen_tcp(.ip, '127.0.0.1:7777')!
mut conn := listener.accept()!
mut session := yamux.server(conn, yamux.default_config())!

mut stream := session.accept_stream()! // 阻塞直到对端打开一个流
mut buf := []u8{len: 4096}
n := stream.read(mut buf)!
stream.write(buf[..n])!
stream.close()!
session.close()!
```

```v
import net
import yamux

// 客户端：拨号连接，然后在单个连接上打开尽可能多的流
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

公开 API 接口（视为稳定契约 — 参见 `AGENTS.md`）：

- `yamux.client(conn net.TcpConn, cfg Config) !&Session` — 客户端，本地打开的流获得奇数 ID
- `yamux.server(conn net.TcpConn, cfg Config) !&Session` — 服务器端，本地打开的流获得偶数 ID
- `Session.open_stream() !&Stream`、`Session.accept_stream() !&Stream`、`Session.close() !`、`Session.is_closed() bool`
- `Stream.read(mut buf []u8) !int`、`Stream.write(buf []u8) !int`、`Stream.close() !`、`Stream.id() u32`

完整的可运行示例（拨号/监听、打开/接受流、回显字节）位于 `examples/echo/` 下 — 查看 `examples/echo/client.v` 和 `examples/echo/server.v` 中的头部注释以获取确切的运行命令。

**注意：** `AGENTS.md` 和 `CLAUDE.md` 是为使用 Claude Code、Cursor 或类似工具的开发者配置的 AI 编码助手配置文件。如果不使用这些工具，可以忽略它们。

## 配置选项 (`config.v`)

`yamux.default_config()` 返回：

| 字段 | 默认值 | 含义 |
|---|---|---|
| `accept_backlog` | `256` | `accept_stream()` 消耗之前缓冲的最大待处理入站流数 |
| `enable_keepalive` | `true` | 定期向对端发送 Ping 并期望收到 Pong 回复 |
| `keepalive_interval` | `30s` | 保活 Ping 的发送间隔 |
| `keepalive_timeout` | `15s` | 等待 Pong 回复的时间；超时后视会话为已断开 |
| `connection_write_timeout` | `10s` | 单个写操作到底层连接的时间限制 |
| `initial_stream_window_size` | `256 * 1024` 字节 | 每个流的初始接收窗口大小 |
| `max_stream_window_size` | `16 * 1024 * 1024` 字节 | 流的接收窗口可增长到的上限 |

在将自定义 `Config` 传递给 `client()`/`server()` 之前，调用 `yamux.validate_config(cfg)!` 来拒绝不合理的配置（例如非正数的超时、低于合理下限的窗口大小）。

## 高性能 TCP 服务器的扩展模式

本模块在单个已打开的连接上多路复用**逻辑流** — 它故意不重新实现事件循环或多路复用多个原始套接字（那是另一个问题，通过接受循环来解决）。预期的嵌入模式在 Linux 和 Windows 上都适用：

- 为每个接受的 TCP 连接运行**一个 `yamux.Session`**，每个都有自己的内部读取线程将帧解复用到按流的通道中。
- 吞吐量通过并发运行**许多会话**（每个连接一个，各自被启动）来扩展，而不是通过加快单个会话的内部循环。
- 在一个会话中，流共享底层连接但在其他方面是独立的：每个流都有自己的流量控制窗口，可以从不同的线程并发读写。

参见 `examples/echo/server.v` 了解此模式：它为每个接受的连接 `spawn` 一个处理程序（每个都将连接包装在自己的 `Session` 中），在此基础上，为每个接受的流再 `spawn` 一个处理程序。

## 开发

```
make test         # v test .
make vet          # v vet .
make fmt          # v fmt -w .
make build        # v -shared . （这是没有 `main` 的库 — 纯 `v build .` 会故意失败）
make docker-test  # v test . + v vet . 在固定的 V 工具链容器内执行（无需本地 V 安装）
make docker-build # 通过 Docker 交叉编译 yamux_linux.so + yamux_windows.dll，导出到 ./dist
```

Docker 目标会固定一个特定的 `v` 工具链提交，以确保无论主机上安装了什么版本的 V（或根本没有安装），构建都是可重现的。如果你更新该固定值，请同时更新 `Dockerfile` 的 `ARG V_VERSION` 默认值和 Makefile 的 `V_VERSION` 变量 — 它们必须保持同步，因为 `make docker-test`/`make docker-build` 会将 Makefile 的值作为 Dockerfile 的构建参数传递。

## 架构

有关设计原理、并发模型和帧协议的详细信息，请参见 [docs/design/](docs/design/) — 它解释了为什么 V 的并发原语（`spawn`、`chan`、`sync.Mutex`）能够清晰地映射到原始的 Go yamux 实现。

## 贡献

参见 [CONTRIBUTING.md](CONTRIBUTING.md) 了解如何报告错误、运行测试和提交 PR。

## 许可证

MIT — 见 [LICENSE](LICENSE)。这是一个独立的移植版本；与 HashiCorp 无关，也未得到其认可。

💎
