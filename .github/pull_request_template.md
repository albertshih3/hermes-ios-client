## Summary

<!-- What changed and why. Keep it scoped. -->

## Scope and safety

- [ ] Changes are limited to the intended scope; no commits were pushed directly to `main`.
- [ ] No live services, credentials, private hosts, personal data, copied assets, or reference/sample content are included.
- [ ] No credentials, private data, environment dumps, DerivedData, captures, or Xcode user state are present in the diff.

## Test evidence

Required CI check: **iOS build and tests** (pull requests, no skip gates).

Commands run locally or in CI:

```sh
scripts/pre-pr.sh
# or exact commands:
xcodebuild test -project Hermes.xcodeproj -scheme Hermes \
  -destination 'platform=iOS Simulator,name=iPhone 17e' \
  -derivedDataPath /tmp/hermes-dd \
  -resultBundlePath /tmp/hermes-tests-17e.xcresult \
  CODE_SIGNING_ALLOWED=NO
xcodebuild build -project Hermes.xcodeproj -scheme Hermes \
  -configuration Release \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro Max' \
  -derivedDataPath /tmp/hermes-release-dd \
  CODE_SIGNING_ALLOWED=NO
scripts/check-release-fixtures.sh /tmp/hermes-release-dd/Build/Products/Release-iphonesimulator/Hermes.app
```

Evidence:

- Tested commit SHA:
- Simulators tested (e.g. iPhone 17e, iPhone 18 Pro Max):
- Test count and result:
- Release fixture exclusion output:
- Build warnings/errors:

## Claude review

- [ ] Claude review completed against the intended scope and acceptance criteria.
- Reviewer / review command:
- Findings and resolutions:
- Open review questions:

## Design and accessibility

- [ ] Production starts disconnected and never simulates live calls or live delivery.
- [ ] Fixture mode is DEBUG-only, requires explicit launch arguments, and shows a visible debug indicator.
- [ ] Light/dark contrast, Dynamic Type, VoiceOver labels, 44pt hit targets, Reduce Motion, safe areas, and scroll preservation were checked.
- [ ] Original SwiftUI artwork; no copied branding, reference assets, or sample data.

## Limitations and follow-ups

<!-- Known limitations, deferred work, and what remains for the next slice. -->
