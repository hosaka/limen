## Limen

Limine entry and snapshot management.

## Commit Conventions
Always use Conventional Commits:

- `feat:` - New features
- `fix:` - Bug fixes
- `chore:` - Maintenance tasks
- `test:` - Tests
- `refactor:` - Code refactoring
- `ci:` - CI/CD changes
- `docs:` - Documentation
- `style:` - Code style changes

## Comment Conventions
Keep comments to a minimum — prefer code that explains itself through naming and structure.

- No comment is needed when the definition name or the logic already makes the intent obvious.
- A comment is **not** the fix for these cases — fix the code instead:
  - The definition name diverges from what the code actually does → rename it.
  - Simple logic is written in a needlessly complex way → simplify it.
- Write a comment when it adds non-obvious value:
  - Complex logic where the *why* is not intuitive even after following the code.
  - Intentional deviations from convention — when something is done against the usual approach on purpose to achieve a goal, explain why.
  - Do not document what the code "did before" you change something, keep it in the present, discard history. We do not need to document how the code changed in the comments.

When you do write comments, describe *why* the code does something, not *what* it is doing. Comments are in English. Do not decorate comments them with symbols or try to make them "pretty".

## Docs and Notes

- Go easy on the semicolons, they are ugly as fuck. Use a comma or a full stop instead to break up parts of a sentence.

## Linting
Run `just init` once: it installs the linters pinned in `mise.toml` and the git hook. Every commit runs the checks (shellcheck, shfmt, jactionlint, `zig fmt`, the distribution-name check, the recipe lint), and `just lint` runs them all on the whole tree. Fix what they report. Never bypass the hook with `--no-verify`.

## Release Notes
A user-facing change gets a release note, written with `changie new` (for example `changie new --kind Fixed --body "..."`) and committed with the change. Harness, CI and docs-only changes need none. See `.forgejo/README.md`.
