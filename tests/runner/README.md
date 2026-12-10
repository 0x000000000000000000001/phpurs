# Language-Suite Runner Workspace

This directory holds the pinned Spago workspace manifest (`spago.yaml` and
`spago.lock`) used by the PureScript language test runner (`npm run test:passing`
and `bin/test`).

Generated build artifacts (`.spago/`, `.purmeta/`, `output-test/`, and temporary
copied `src/` fixtures) are gitignored; only `spago.yaml`, `spago.lock`, and
this README are tracked.
