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
The Sync GitHub description workflow publishes that paragraph when README.md
changes on main. Run it manually on main to retry after rotating credentials.

Set the Actions secret `HANCHO_DESCRIPTION_TOKEN` to a fine-grained token
limited to this repository with Administration read and write access.
The default Actions token cannot edit repository settings.
