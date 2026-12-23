# GoCD 26.1 upgrade review

This upgrades Sentry's production fork from its pre-release 25.2 baseline
(`647a5201b5`) to upstream's stable 26.1.0 tag
(`55b7b460510bb739c1ae6d226ff7fb650596dca2`). The merge retains upstream ancestry
and the production fork's changes. The matching deployment-service changes must
land before building or deploying the upgraded server in that service.

## Release and interface review

Reviewed the release notes for 25.2, 25.3, 25.4 and 26.1 and the corresponding
HTTP API and plugin API changelogs:

- [Release notes](https://www.gocd.org/releases/)
- [HTTP API changelog](https://api.gocd.org/26.1.0/#api-changelog)
- [Plugin API changelog](https://plugin-api.gocd.org/26.1.0/#changes-in-gocd-26-1-0)
- [Upstream source comparison](https://github.com/gocd/gocd/compare/25.2.0...26.1.0)

26.1 includes security fixes and requires Java 21 or later. The build uses JDK 25
and Node 24; bundled server Java is 25.0.5.1+2, not upstream's
25.0.3+9, which has CVE-2026-114938 (Java4Shell). `mise.toml` pins this toolchain. Older agent bootstrappers running Java 21 can download the
matching agent implementation from the server. Pin the elastic bootstrapper and
static image to 26.1 anyway to keep future upgrades predictable.

The historical configuration XML HTTP API was removed and Feeds v1 deprecated.
Searches found no callers of these APIs in deployment-service. Health, pipeline
operations/history, stage operations, users v3 and encryption v1 remain available.
Plugin logging gains an additive overload; no extension API versions were removed
in this upgrade range. `cruise-config.xsd` still fixes `schemaVersion` at 139.
Config generation and disk-based role refresh must still be exercised in staging.

Upstream's image build rejects Debian 12 after its configured support window.
The `Dockerfile` and the Gradle Docker task both use Debian 13.
The deployment layer still explicitly installs PostgreSQL client 16 for AlloyDB.
Upstream container agents changed their working directory to `/go-working-dir`;
the deployment-service elastic image has its own entrypoint which explicitly sets
`wrapper.working.dir=/go`. That custom directory contract can remain in place.
The static agent follows the newer upstream image layout.

LDAP validation became stricter in 25.3 and the bundled LDAP plugin advances to
4.0. Sentry uses the IAP authorization plugin rather than LDAP; no LDAP trust
store migration is needed for the generated deployment configuration.

## Fork patch disposition

| Fork behavior | Disposition |
| --- | --- |
| Git clone/fetch/unshallow retries | Retained against upstream's updated Git command implementation. Clone test now uses an empty directory rather than attempting a second clone into the fixture. |
| Revision required for manual trigger; no one-click trigger | Retained in dashboard widget and modal. Staging must verify the UI behavior. |
| Canonical ZIP destination and artifact containment checks | Retained while adopting upstream filesystem helpers. |
| DOM handler accepts functions only | Retained; no compilation of string event handlers. |
| Sentry logback reporting | Moved existing dependency into upstream's consolidated `build.gradle`; retained jar verification and logback configuration. |
| Debian image loaded as `gocd-server:latest` | Retained using upstream's new Gradle property types; native image is loaded for the deployment layer. |
| Former Bouncy Castle/jruby-rack pins | Superseded by upstream Bouncy Castle 1.84 and jruby-rack 1.3.1. |
| Rack gem pin | Dropped. JRuby 10 and jruby-rack 1.3.1 allow Rack 3.2, which `Gemfile.lock` pins with its SHA-256. |
| svgo resolution | Obsolete: upstream webpack 5 dependency graph no longer contains svgo. |
| Tanuki mirror | Upstream 3.6.5-st replaces 3.5.60-st; new mirror URL returns 404, so use upstream's checksum-verified download. |
| Reverted GoConfigService XXE patch | No manual reapplication of the reverted patch. Adopt upstream code and configuration tests. |

## Plugin inventory

All seven pinned external release jars were downloaded successfully. Their
`plugin.xml` IDs match deployment configuration; declared minimum GoCD versions
are older than 26.1 and maximum base class versions are Java 8 or 11, compatible
with Java 21/25. These checks alone do not establish runtime compatibility.

| Plugin ID | Retained external version | Minimum GoCD |
| --- | --- | --- |
| `cd.go.contrib.elasticagent.kubernetes` | 3.8.2-320 | 20.9.0 |
| `cd.go.contrib.secrets.kubernetes` | 1.2.2-169 | 20.9.0 |
| `net.getsentry.gocd.google-iap-authorization` | v0.0.6 | 20.9.0 |
| `jsonnet.config.plugin` | v0.2.1 | 20.4.0 |
| `script-executor` | 1.0.3-156 | 20.1.0 |
| `net.getsentry.gocd.webhook-notifier` | 1.2.0 | 16.2.1 |
| `cd.go.artifact.docker.registry` | 1.3.1-270 | 20.9.0 |

Upstream updates bundled YAML config to 2.0.0-541, JSON config to 2.0.0-387,
LDAP auth to 4.0.0-535, file auth to 3.0.0-418 and file secrets to 2.0.0-437.
YAML is needed for GoCD's own deployment pipelines; validate an actual YAML
pipeline through the upgraded plugin before promotion. Jsonnet additionally needs
`jsonnet` and `jb`, installed in the deployment layer. External pins remain stable
unless a demonstrated incompatibility requires changing one.

## Rolling back

26.1 has one database migration, `2601.xml`, which drops the unused `versioninfos` table. 25.2 reads
that table at startup and exits without it, so deploying the old image alone does not roll back.
Create the table again first. This is the only step PostgreSQL needs, and it does not get in the way
of a later upgrade:

```sql
CREATE TABLE versioninfos (
  id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  componentname varchar(255) NOT NULL UNIQUE,
  installedversion varchar(100) NOT NULL,
  latestversion varchar(50),
  latestversionupdatedat timestamp
);
```

## Validation and rollout

The operational upgrade playbook is in deployment-service's `gocd_server/README.md`.
Local build/tests and runtime results are recorded below once checks complete.
Live IAP identity, Kubernetes credentials/Workload Identity, secret retrieval,
webhook deliveries, AlloyDB backup/restore, group sync and self-deploy pipelines
require a development or staging environment; local plugin loading cannot prove
those integrations. Keep this PR draft until those environment gates pass.

Completed local checks:

- Built `:installers:serverGenericZip`, including immutable Yarn installation,
  Rails gems with deployment/checksum enforcement, production webpack and launcher
  jar verification. Built the Debian 13 OCI image for amd64 and arm64 and loaded
  the candidate as `gocd-server:latest`. The deployment layer uses linux/amd64.
- Ran `ZipUtilTest`, `GitCommandTest` and the complete plugin-access suite.
  Git: 19 passing; plugin-access: 504 passing.
- Ran agents v7, pipeline operations v1, stage operations v2, users v3 and
  encryption v1 suites: 256 passing tests in total.
- Ran `ArtifactsServiceTest` and `GoConfigServiceTest`: 72 passing, one existing
  disabled test. The artifact retry-limit fixture now supplies its artifact root.
- Started the built server with fresh local H2 storage and all seven external
  release jars. Health returned `OK`; Plugin Info v7 reported all 12 external and
  bundled plugins `active`, with their expected extension metadata.
- Startup logged warnings for plugins without global plugin-settings handlers;
  these plugins expose their extension-specific metadata and remain active. First
  initialization also logged a server-ID config race, followed by successful
  readiness. Staging must use the persistent server ID preserved by autoconfig.

No formatters or pre-commit hooks were run. One webpack invocation inadvertently
ran its integrated lint plugins without making edits. For the other local builds,
webpack's ESLint/Stylelint plugins were temporarily removed and then restored;
production lint configuration remains intact. Browser interaction and live
cloud integrations are still staging gates, not established by these checks.


## Client compatibility and repeatable smoke test

`getsentry/gocd-mcp` uses dashboard v4, pipeline status/history v1, stage-instance
v3 and console artifacts. None of its callers uses the removed historical XML
API or Feeds. Its ten unit tests pass. All eight tool implementations also pass
against a running candidate with a disposable local access token: pipeline listing,
status, history, stage detail, console log, revision lookup, paused pipelines and
failed-run lookup. This establishes response compatibility; Cloud Run OAuth, IAP
identity and production viewer permissions still require staging validation.

`getsentry/gocd-jsonnet` has no direct GoCD HTTP API calls. Its 57 AVA tests pass.
The deployment server's Go Jsonnet 0.20.0 and Jsonnet config plugin v0.2.1 pass
preflight for `region-suffixed-jobs`, `rollback`, `parallel-mode` and
`single-region-multi-cell` library fixtures. The bundled YAML plugin passes all
three deployment-service self-deploy definitions. The isolated preflights remove
job elastic-profile references and YAML encrypted variables because a fresh
server lacks environment profiles and production cipher keys; original files are
unchanged. These tests do not execute those deployment pipelines.

Deployment-service's `src/getsentry_deployment_service/gocd_upgrade_smoke.py` codifies these checks. It reads
external plugin pins from the Helm template, uses fresh storage and a loopback-only
port, registers the custom Java 21 agent, clones a disposable Git material, runs
a script-executor task, checks its uploaded console artifact, enables disposable
file authentication and exercises MCP and config-repo preflight. The pinned
upstream static-agent image also registers and completes a script task. Containers
and the private network are removed on success or failure; failure logs and an
optional JSON result remain locally. The deployment playbook gives the command,
image build order and staging gates.

Deployment validation also includes the builder, custom agent and final server
layer on linux/amd64, PostgreSQL client 16, Jsonnet/jb, 79 root tests with one
existing skip and 100% branch coverage, type checking and 302 agent-tool tests.
Generated XML fixtures validate against upstream's schema using Java's validator.

## Additional dependency findings from PR review

The shared plugin-form renderer vendors AngularJS core. Update it from 1.0.8 to
upstream's final 1.8.3 release, retaining the CommonJS wrapper and license. This
includes the fixes for the SVG-binding and jqLite XSS findings in the review.
Update both js-yaml dependency lines to their patched releases: 4.3.2 and 3.15.2.
Immutable Yarn installation and production asset compilation pass. All 2,757
ChromeHeadless browser tests pass, including the Angular renderer and the fork's
revision-required manual trigger. Obsolete one-click-trigger expectations were
replaced with the retained fork contract; the modal fixture now supplies its
required message stream, and scheduling tests explicitly select a revision.

Three AngularJS findings have no patched AngularJS version. CVE-2022-25869 is an
Internet Explorer page-cache issue; IE is outside GoCD's supported browsers.
CVE-2023-26117 concerns `$resource`, which this vendored core does not include.
CVE-2023-26118 concerns URL-input validation; no such input appears in GoCD source,
but plugins can supply templates, so this is not a complete reachability exclusion.
AngularJS is end of life and replacing the renderer requires a separate plugin UI
migration. Do not report all AngularJS alerts as resolved by this version bump.
See the [AngularJS support policy](https://github.com/angular/angular.js/security/policy),
[js-yaml merge-budget advisory](https://github.com/advisories/GHSA-2883-xcg3-v3hh)
and [ordered-map advisory](https://github.com/advisories/GHSA-5p4m-2wfm-xmqj).


Upstream 26.1 embeds JRuby 9.4 (Ruby 3.1), and the fixed releases of Rails, Nokogiri, Loofah and
rails-html-sanitizer need Ruby 3.2 or newer. The fork therefore takes JRuby 10.0.8.1 (Ruby 3.4),
jruby-rack 1.3.1 and Rack 3.2 from [upstream's JRuby 10 change](https://github.com/gocd/gocd/pull/14536),
which is not in an upstream release yet. It also moves Rails from 7.2 to 8.0.5.2, because Rails 7.2
has no release with the fixes. Upstream stays on Rails 7.2, so check this again at the next merge.

Jackson moves to 2.22.4 and `yarn.lock` is refreshed for the same reason.

These findings stay open:

- Spring 4.3, Spring Security 4.2, Hibernate 3.6 and Jetty 10 have no public fixed release. Upstream
  GoCD 26.2 ships the same versions. Upstream's main branch has moved to Jetty 12.
- H2 1.4 is on the classpath, but we run on PostgreSQL.
- tar, glob, minimatch, css-what, domutils and one ws copy need major versions that their parents
  don't accept. They are build and test tools and don't ship in the server.

The `Dockerfile` installs the JDK, JRE, Node and Yarn with mise. Yarn's SHA-256 is the one declared
in upstream's `package.json`, so Corepack is not needed.
