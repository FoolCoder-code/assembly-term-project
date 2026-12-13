# Contributing

## Branches

Start from `main` and use one branch per issue, named `<type>/<slug>`, for example `feat/history-buffer`. The types are `feat`, `fix`, `refactor`, `test`, `docs`, `perf` and `chore`.

## Commits

Write each commit message as `<type>(scope): <one thing>`, for example `fix(relay): say malformed request for a bad history`. Commit each small working part.

Tests come first for a feature or a fix: commit the failing test, then the code that makes it pass. Every other commit builds and passes the tests.

## Merging

Changes go straight to `main` with a fast-forward merge, without a pull request:

```bash
git switch main
```

```bash
git merge --ff-only <branch>
```

If the merge is refused, rebase the branch on `main` and run the tests again. Do not rewrite a branch that is already pushed, and do not force-push. A pull request is welcome when you want a second pair of eyes.

## Tests

```bash
make test
```

This builds everything and runs pytest. [The README](README.md#build-and-test) shows how to set up Python, and [ADR 0009](docs/adr/0009-test-strategy.md) explains how the tests work.

## Words and decisions

Use the terms in [GLOSSARY.md](GLOSSARY.md). Record a design decision as a new file in [docs/adr/](docs/adr/).
