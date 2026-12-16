# ztick

A push-driven, time-based job scheduler written in Zig with hexagonal architecture, explicit memory management, and minimal dependencies.

Periodic schedulers (cron, systemd timers) trigger work at fixed intervals regardless of system state. ztick inverts this logic: the application sends a `SET` command over TCP at the moment it sees fit, and ztick faithfully executes it at the requested time.

## Features

- TCP control protocol (`AUTH`, `SET`, `GET`, `QUERY`, `REMOVE`, `RULE SET`, `LISTRULES`, `STAT`) with optional TLS 1.3
- Optional REST/JSON HTTP API with embedded OpenAPI 3.1.1 spec, concurrent request handling (thread-per-connection)
- Rule-based dispatch: shell, direct execve, HTTP webhook, AWF workflow, AMQP publisher, Redis command
- Token-based AUTH with namespace-scoped authorization
- Append-only logfile persistence with binary framing and background compression; in-memory mode for ephemeral runs
- TOML configuration; OpenTelemetry traces and metrics over OTLP/HTTP
- Offline `dump` subcommand to inspect logfiles (text/JSON, compact, follow)

## Quick Start

### Prerequisites

- [Zig](https://ziglang.org/download/) >= 0.17.1
- `libssl-dev` (Debian/Ubuntu) or `openssl-devel` (Fedora/RHEL) for TLS support

### Install

Install the latest pre-built binary with a single command:

```bash
curl -fsSL https://raw.githubusercontent.com/awf-project/ztick/main/scripts/install.sh | sh
```

Supported platforms: Linux (x86_64, arm64), macOS (universal).

### Build from Source

```bash
make build         # build the server and TCP client (Debug)
make release       # optimized build with runtime safety checks
make install       # install release binary to $INSTALL_DIR (default ~/.local/bin)
make test          # unit tests with integration brokers
make test-all      # unit + functional tests
make lint          # check formatting
```

The binaries are located at `zig-out/bin/ztick` and `zig-out/bin/ztick-cli`. Use `zig build ztick-cli` to build only the client.

### Run

```bash
zig build run                         # listens on 127.0.0.1:5678 with defaults
zig build run -- -c /path/to/config   # run with a TOML config file
ztick dump ztick.log --follow         # tail a persistence logfile
```

Schedule a job and inspect the server with the TCP client:

```bash
zig-out/bin/ztick-cli set deploy.daily "2027-01-02 03:00:00"
zig-out/bin/ztick-cli --json list --prefix=deploy.
zig-out/bin/ztick-cli rule list --prefix=deploy.
zig-out/bin/ztick-cli status
```

The client defaults to `127.0.0.1:5678` over plain TCP. Set `ZTICK_HOST`, `ZTICK_PORT`, and `ZTICK_TOKEN` to configure the connection. The global options `--host`, `--port`, and `--token` go before the command and override their environment variables. Put `--json` before the command for machine-readable output.

`health` checks TCP connectivity and authenticates if a token is provided. The existing TCP rule listing uses space-delimited identifiers and patterns and sends runner arguments as display text. Use nonempty identifiers and patterns without whitespace when creating rules with the client. The JSON `arguments` field preserves the server text as a single string. If the client detects unreadable legacy rows, it outputs the readable results, reports the incomplete list on stderr, and exits with status 7.

### Local Development Stack

A `compose.yaml` at the repository root provides RabbitMQ 4.3 and Redis 7 for runner integration tests:

```bash
docker compose up -d
docker compose down
```

## Documentation

The [ztick documentation](https://docs.awf-project.ai/ztick/) covers installation, operation, and development.

- [Tutorials](https://docs.awf-project.ai/ztick/tutorials/) — Build, run, and verify your first instance
- [User Guide](https://docs.awf-project.ai/ztick/user-guide/) — Jobs, rules, authentication, configuration, monitoring
- [Reference](https://docs.awf-project.ai/ztick/reference/) — Configuration schema, HTTP API, native protocol, persistence format
- [Development](https://docs.awf-project.ai/ztick/development/) — Architecture, building, and contributing
- [Architecture Decision Records](https://docs.awf-project.ai/ztick/adr/)

## License

Licensed under the [European Union Public Licence v1.2](LICENSE) (EUPL-1.2).
