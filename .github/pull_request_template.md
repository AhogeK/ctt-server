<!--
PR titles use Conventional Commits, for example `fix(readiness): bound dependency probes`.
Issue titles stay descriptive; Conventional prefixes apply to commits and pull requests only.
Use these headings as written: Summary, Verification, Residual risk.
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

- [ ] My code follows the project's style guidelines (`./gradlew spotlessCheck` passes)
- [ ] I have performed a self-review of my code
- [ ] I have made corresponding changes to the documentation
- [ ] My changes generate no new warnings
- [ ] I have added tests that prove the change works
- [ ] New and existing unit tests pass locally (`./gradlew test`)
- [ ] Test coverage is maintained or improved (`./gradlew jacocoTestReport`)
