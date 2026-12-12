<!--
The pull request title is a descriptive sentence: capitalize it, and do not use
a Conventional `type(scope):` prefix. `release:` and `hotfix:` are allowed only
when this pull request itself is one, from a `release/*` or `hotfix/*` branch in
this repository. Commit messages use Conventional Commits; issue titles stay
descriptive, with type/area/priority labels.

Use these headings as written: Summary, Verification, Residual risk, Checklist.
`.github/workflows/pr-contract.yml` checks the title, the headings and the
checklist; `./scripts/tests/check-pr-contract-test.sh` tests that checker.
-->

## Summary

<!-- What changed, why, and the issue it closes. Write in English. -->

Closes #

## Verification

<!-- Exact commands and their outcomes, plus manual evidence from the target environment. -->

```text
./gradlew spotlessCheck test
```

## Residual risk

<!-- Unverified paths, rollout and rollback steps, database or API contract changes, and follow-ups. Write "None" when there is nothing. -->

## Checklist

Every item must be checked: `- [x]`. When an item genuinely does not apply, check it and append
`N/A — <reason>`; an unchecked item means the pull request is not ready to merge. "Not run" is not
the same as "not applicable": for a scripts-only or docs-only change, name the Java gates this
change intentionally skips in Verification and give the reason on the item it affects.

- [ ] My code follows the project's style guidelines (`./gradlew spotlessCheck` passes)
- [ ] I have performed a self-review of my code
- [ ] I have made corresponding changes to the documentation
- [ ] My changes generate no new warnings
- [ ] I have added tests that prove the change works
- [ ] New and existing unit tests pass locally (`./gradlew test`)
- [ ] Test coverage is maintained or improved (`./gradlew jacocoTestReport`)
