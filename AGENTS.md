# Running Hancho

Use the Mac mini under `runner-ci` for app launches and GUI tests. Push the
branch and follow the automatic PR checks or run `mise test`. See
[Mac mini CI](docs/runner-ci.md) for the shared session lock and test images.

Local builds, lint and script tests are fine. Use `mise dev-open` and
`mise test-local` only when the user requests local interaction. If the mini
is unavailable, report the blocker and keep the local desktop undisturbed.

## GitHub repository details

When Hancho’s purpose, supported platforms or main features change, review
the GitHub About description, homepage and topics. Keep the first paragraph
of README.md in plain text and update it to describe the current product.
Once the change is on main, run `scripts/github-description.sh --apply` from
an up-to-date main checkout to publish that paragraph and verify it.
