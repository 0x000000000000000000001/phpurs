# Task list API

**PureScript routing & domain types. Native PHP 8 HTTP. Persistent SQLite storage.**

Create a task, mark it done, restart the server: your data is still there.
This example runs with **only `phpurs` and PHP 8.4+** (zero Node.js, zero Spago dependencies, zero external database server).

- **PureScript application code** ([Task.Types](src/Task/Types.purs), [Task.Router](src/Task/Router.purs), [Main](src/Main.purs)): ADTs, HTTP routing, validation, and request dispatch.
- **SQLite persistence** ([Task.Store](src/Task/Store.php)): built-in PHP `PDO('sqlite:...')` with WAL mode and parameterized SQL queries.
- **Idiomatic PHP 8 FFI** ([Server.Http](src/Server/Http.php)): `declare(strict_types=1);`, `namespace`, typed parameters, zero `$exports`, and graceful `SIGINT`/`SIGTERM` shutdown (`STOPPED`).

## Build and run

```bash
cd examples/task-list-api
phpurs --main Main && php output/Main/main.mod.php
```

Single-file bundle mode:

```bash
phpurs --main Main --bundle-only && php output/Main/main.bundle.php
```

Expected startup line:

```text
LISTENING http://127.0.0.1:8080
```

Configure with `HOST`, `PORT` (`0` picks an ephemeral port), and `DB_PATH` (default `tasks.db`). Press `Ctrl+C` (or send `SIGTERM`) for a graceful shutdown printing `STOPPED`.

## Try the API

```bash
# Health check
curl -s http://127.0.0.1:8080/health

# Create a task
curl -s -X POST http://127.0.0.1:8080/tasks \
  -H 'Content-Type: application/json' \
  -d '{"title":"Ship phpurs 1.0"}'

# List tasks
curl -s http://127.0.0.1:8080/tasks

# Mark task #1 done
curl -s -X PATCH http://127.0.0.1:8080/tasks/1/done

# Delete task #1
curl -i -X DELETE http://127.0.0.1:8080/tasks/1
```

## Run automated end-to-end tests

```bash
node examples/task-list-api/test.mjs
```

The test compiles the API in release modular, `--bundle-only`, and `--dev` modular modes, exercises every endpoint and error case (`400`/`404`), restarts the server to verify SQLite persistence, and verifies graceful `SIGTERM` shutdown.
