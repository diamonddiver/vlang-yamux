# vlang-yamux

[![test](https://github.com/diamonddiver/vlang-yamux/actions/workflows/test.yml/badge.svg)](https://github.com/diamonddiver/vlang-yamux/actions)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

HashiCorpの[yamux](https://github.com/hashicorp/yamux)のV言語版移植です — Yet Another Multiplexer。既に確立されている単一の接続（例えば、1つのTCP接続）上で、多くの独立した、フロー制御された論理ストリームを実行できます。各ストリームは独自の`Open`/`Accept`/`Close`/`Read`/`Write`を備えています。

**ステータス: v0.1.0 概念実証版。** hashicorp/yamuxのワイヤープロトコル（フレームレイアウト、フラグ、フロー制御、キープアライブ）を忠実に反映しており、単なるデザイン変更ではなく真の移植版ですが、本番環境での堅牢化はまだです。これを出発点として考えてください。[CHANGELOG](CHANGELOG.md)でバージョン履歴を確認できます。

## なぜVなのか

このプロジェクトは、yamuxのコア設計——ワイヤを読む専用ゴルーチン、読者がブロックするストリームごとのバッファリングチャネル、ミューテックス/条件変数で保護されたウィンドウ管理——がVの並行処理プリミティブ（`spawn`、`chan`、`sync.Mutex`）にイベントループや非同期ランタイムなしで適切に変換できるかどうかを確認するために存在しています。答えはイエスです：専用のリーダースレッドが受信フレームを各ストリームのチャネルにデマルチプレックス化し、ストリームの読み書きはポーリングではなく（設定可能なタイムアウト付きで）ブロックします。

## インストール・インポート

```
git clone https://github.com/diamonddiver/vlang-yamux
```

このリポジトリはyamuxモジュール（`v.mod`を参照）です。任意のVモジュール——`v.mod`依存関係経由またはこのディレクトリ（またはyamuxという名前のシンボリックリンク）をVのモジュール検索パスに置くことで——と同じ方法で利用します。その後：

```v
import yamux
```

## クイックスタート

```v
import net
import yamux

// サーバー側：受け入れた各接続を独自のセッションでラップする
mut listener := net.listen_tcp(.ip, '127.0.0.1:7777')!
mut conn := listener.accept()!
mut session := yamux.server(conn, yamux.default_config())!

mut stream := session.accept_stream()! // ピアがストリームを開くまでブロック
mut buf := []u8{len: 4096}
n := stream.read(mut buf)!
stream.write(buf[..n])!
stream.close()!
session.close()!
```

```v
import net
import yamux

// クライアント側：ダイアル、その後1つの接続上で好きなだけストリームを開く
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

公開API表面（安定した契約として扱われます — `AGENTS.md`を参照）：

- `yamux.client(conn net.TcpConn, cfg Config) !&Session` — クライアント側。ローカルで開かれたストリームは奇数IDを取得します
- `yamux.server(conn net.TcpConn, cfg Config) !&Session` — サーバー側。ローカルで開かれたストリームは偶数IDを取得します
- `Session.open_stream() !&Stream`、`Session.accept_stream() !&Stream`、`Session.close() !`、`Session.is_closed() bool`
- `Stream.read(mut buf []u8) !int`、`Stream.write(buf []u8) !int`、`Stream.close() !`、`Stream.id() u32`

完全に実行可能な例（ダイアル/リッスン、ストリームの開放/受け入れ、バイトのエコーバック）は`examples/echo/`に存在します — `examples/echo/client.v`と`examples/echo/server.v`のヘッダーコメントを参照して、実行の正確なコマンドを確認してください。

**注記：** `AGENTS.md`と`CLAUDE.md`はClaude Code、Cursor、または同様のツールを使用する開発者向けのAIコーディングアシスタント設定ファイルです。これらのツールを使用していない場合は無視してください。

## 設定オプション（`config.v`）

`yamux.default_config()`は以下を返します：

| フィールド | デフォルト | 説明 |
|---|---|---|
| `accept_backlog` | `256` | `accept_stream()`が排出するまでバッファリングされるインバウンドストリームの最大数 |
| `enable_keepalive` | `true` | キープアライブでピアを定期的にPingし、Pongを期待します |
| `keepalive_interval` | `30s` | キープアライブPingが送信される頻度 |
| `keepalive_timeout` | `15s` | Pongを待機する時間——これを超えるとセッションは停止しているものと見なされます |
| `connection_write_timeout` | `10s` | 基になる接続への単一の書き込みに対する上限 |
| `initial_stream_window_size` | `256 * 1024`バイト | ストリームごとの開始受信ウィンドウ |
| `max_stream_window_size` | `16 * 1024 * 1024`バイト | ストリームの受信ウィンドウが成長できる上限 |

カスタム`Config`を`client()`/`server()`に渡す前に、`yamux.validate_config(cfg)!`を呼び出して、無意味なオーバーライド（例えば、非正のタイムアウト、サニティチェックの下限を下回るウィンドウ）を拒否してください。

## 高性能TCPサーバーのスケーリングパターン

このモジュールは*既に開いている1つの接続上の論理ストリーム*をマルチプレックス化します — イベントループを再実装したり、多くの生ソケットをマルチプレックス化したりすることは意図的にしません（これは別の問題で、受け入れループで解決されます）。Linux と Windows の両方での意図された埋め込みパターンは：

- **受け入れた各TCP接続について1つの`yamux.Session`を実行し**、各セッションはフレームをストリームごとのチャネルにデマルチプレックス化する独自の内部リーダースレッドを持ちます。
- スループットは、単一セッションの内部ループを高速化することではなく、**多くのセッションを同時実行**することでスケーリングします（接続ごとに1つ、独立してスポーン）。
- セッション内では、ストリームは1つの基になる接続を共有していますが、それ以外は独立しています：各ストリームは独自のフロー制御ウィンドウを持ち、異なるスレッドから同時に読み書きできます。

`examples/echo/server.v`でこのパターンを参照してください：受け入れた接続ごとにハンドラーを`spawn`します（各接続を独自の`Session`でラップ）。その中で、受け入れたストリームごとにハンドラーを`spawn`します。

## 開発

```
make test         # v test .
make vet          # v vet .
make fmt          # v fmt -w .
make build        # v -shared . (このモジュールは`main`がない — 通常の`v build .`は意図的に失敗します)
make docker-test  # ピン止めされたVツールチェーンコンテナ内で v test . + v vet . を実行（ローカルVインストール不要）
make docker-build # Dockerを介してyamux_linux.so + yamux_windows.dllをクロスコンパイルし、./distにエクスポート
```

Dockerターゲットは正確なVツールチェーンコミットをピン止めするため、ホストにどのV（またはなし）がインストールされているかに関係なく、ビルドは再現可能です。そのピンをバンプする場合は、Dockerfileの`ARG V_VERSION`デフォルトとMakefileの`V_VERSION`変数の両方を同時に更新してください——`make docker-test`/`make docker-build`がMakefileの値をDockerfileのビルド引数として渡すため、これらは同期を保つ必要があります。

## アーキテクチャ

設計理由、並行処理モデル、フレームプロトコルの詳細については、[docs/design/](docs/design/)を参照してください——Vの並行処理プリミティブ（`spawn`、`chan`、`sync.Mutex`）が元のGo yamuxにどのようにきれいに対応するのかについて説明します。

## 貢献

バグの報告、テストの実行、PRの提出方法については[CONTRIBUTING.md](CONTRIBUTING.md)を参照してください。

## ライセンス

MIT — [LICENSE](LICENSE)を参照してください。これは独立した移植版です。HashiCorpによる提携や承認を受けていません。

💎
