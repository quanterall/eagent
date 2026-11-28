# Contributing

Thank you for helping. eagent is one Erlang/OTP 27 node and one rebar3 project; the README explains how to build
and run it.

## Before you open a pull request

```sh
make ci        # what CI runs: the UTF-8 check, warnings as errors, xref, eunit, Common Test, the smoke test
```

- **Add a test with every change,** and check that it fails without the change.
- **Write like the code around you:** its naming, its comment density, its idioms. Comments say why, not what.
- **One change per pull request,** with a description of what changed and why, and how you checked it.
- **No secrets, internal addresses or private data** in code, tests or documents.

## Reporting a bug

Open an issue with what you did, what you expected, what happened instead, and eagent's version or commit. For
security problems, see [SECURITY.md](SECURITY.md) instead.

## Licence

eagent is licensed under the Apache License 2.0. By contributing, you agree that your contribution is licensed
under it too (section 5 of the licence).
