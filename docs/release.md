# Release

1. Update `lib/vxlan/version.rb` and `CHANGELOG.md`; run `bundle exec rake` and `bundle exec rake build`.
2. Run `ruby script/verify_package.rb pkg/vxlan-VERSION.gem`. This installs and loads the built gem outside Bundler and the checkout.
3. Commit and push `main`; wait for both Linux and macOS CI jobs.
4. Push the matching `vVERSION` tag. The Release workflow repeats CI, then publishes its exact Linux artifact to RubyGems and GitHub with `SHA256SUMS`.
5. Verify the workflow, registry version, tag commit, and downloaded checksums. A local build is not publication evidence.

Configure `RUBYGEMS_API_KEY` as an encrypted secret in the GitHub `release` environment, with noninteractive gem-push permission. Alternatively configure [Trusted Publishing](https://guides.rubygems.org/trusted-publishing/) for `gatework/vxlan`, `release.yml`, environment `release`, and omit that secret. Never commit credentials.

A failed publish is not permission to overwrite an existing version. Rerun the failed publish job to retain the original CI artifact. The script verifies an existing RubyGems version before proceeding and rejects different bytes or yanked versions. `workflow_dispatch` is restricted to version tags by the publish validation.

Raw device `*.log`, local secrets, and build outputs are ignored. Package files use an explicit gemspec allowlist; review both the Git index and gem contents before publishing. Tests and examples must use synthetic or sanitized evidence.

## Candidate and local installs

For source integration, set `CTX_RUNNER_PATH=../ctx_runner CTX_CLI_PATH=../ctx_cli` explicitly when running `bundle exec rake`. Unset both variables for ordinary CLI and package checks. Prepare the required ctx_parser and ctx_driver gems first, followed by ctx_runner and ctx_cli. Keep the compatible transitive dependencies and their cached gems available locally.

The verifier accepts up to seven positional arguments. The last two slots accept distinct ctx_parser and ctx_driver candidates in either order. Pass candidate files for unpublished versions. Any explicit candidate selects offline resolution. To use only installed gems and their local caches for dependencies, set `VXLAN_VERIFY_LOCAL=1`.

```sh
ruby script/verify_package.rb pkg/vxlan-VERSION.gem \
  /path/to/net-connector-VERSION.gem /path/to/expect-pty-VERSION.gem \
  /path/to/ctx_runner-VERSION.gem /path/to/ctx_cli-VERSION.gem \
  /path/to/ctx_parser-VERSION.gem /path/to/ctx_driver-VERSION.gem
VXLAN_VERIFY_LOCAL=1 ruby script/verify_package.rb pkg/vxlan-VERSION.gem
```

The verifier creates an isolated gem home, runs offline commands before installing the optional connector, then checks the installed CLI, initialization and device selection in plan mode. It compares each supplied package and its installed files with the input bytes. An incompatible candidate or missing dependency cache fails the check.
