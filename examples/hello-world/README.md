# hello-world

Minimal PureScript program compiled to typed PHP 8 with `phpurs`. Uses zero Spago dependencies and zero Composer packages.

## Run

```bash
phpurs --main Main && php output/Main/main.mod.php
```

Or as a single self-contained PHP file:

```bash
phpurs --main Main --bundle-only && php output/Main/main.bundle.php
```

Expected output:

```text
Hello from phpurs!
fib(35) = 9227465
```
