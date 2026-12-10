# Security policy

## Supported versions

Security fixes target the latest published `1.x` minor release (see
[Publication scope](docs/publication-scope.md) for the SemVer `1.x`
compatibility policy). There is no separate LTS branch. Old checkouts,
generated outputs and caches are not supported after the release that
supersedes them.

## Reporting a vulnerability

Report suspected vulnerabilities privately through GitHub's security advisory
form:

<https://github.com/0x000000000000000000001/phpurs/security/advisories/new>

Do not open a public issue, discussion or pull request before the maintainers
have had a chance to assess the report.

Please include, when possible:

- affected `phpurs` version or commit;
- host (`native` or `js`) and platform;
- PHP version (and OPcache/JIT settings) plus `mu` / PBO revision;
- a minimal reproduction, generated PHP output, or test case;
- expected and actual impact;
- whether the issue affects the compiler, generated PHP code, runtime helpers,
  FFI bridge, Composer merge, or release artifacts.

## Scope

Examples of in-scope reports:

- arbitrary code execution or unexpected file writes caused by the compiler;
- incorrect FFI bridging, escaping, or runtime behavior with a security impact;
- cache or output publication that can execute stale or attacker-controlled
  code;
- vulnerabilities in the published npm package or release binaries;
- supply-chain issues in the pinned build inputs.

General performance, compatibility and missing-FFI reports are normal bugs and
can use the public issue tracker. Do not include secrets, private keys or
personal data in any report.

## Response

Reports are handled on a best-effort basis. The maintainers will acknowledge the
report, reproduce it, agree on a disclosure timeline where practical and credit
the reporter unless anonymity is requested. No formal response-time SLA is
offered for this open-source project.

## Safe harbor

Good-faith research that respects user privacy, avoids destructive testing and
does not access data beyond what is needed to demonstrate the issue is welcome.
Do not test against systems or data you do not own or have permission to use.
