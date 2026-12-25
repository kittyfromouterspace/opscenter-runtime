# TEST banner, tab title and mail subject from OPS_CENTER_STAGE

Ops Center (core) gives every app `OPS_CENTER_STAGE`: `production` for a
live or platform project, `test` otherwise. This library turns `test` into
something a person can't miss, on every stack, with as little app code as
possible.

## One rule, four packages

- **Test** when `OPS_CENTER_STAGE` is anything but `production`. Unset counts
  as test: a forgotten setting shows a banner on a real site, which someone
  notices at once; the other way round, a test site would pass for the real
  one.
- **Banner text:** `TEST` by default. `TEST: dati non reali / not real data`
  only when `OPS_CENTER_TEST_DATA=masked`, which the operator sets once an
  anonymised copy has replaced the data. The words never claim more than
  is true.
- **Banner:** inserted right after `<body ...>` in every HTML response,
  login and error pages included. It sticks to the top of the viewport, has
  `role="status"`, white bold text on a dark red background, and the word
  itself (so it doesn't depend on seeing colour). It has no close control.
  Inline styles only, no asset to load.
- **Tab title:** `[TEST] ` before the first `<title>` text.
- **Mail:** `[TEST] ` before the subject. Idempotent everywhere.

| Stack | Where | App code needed |
|---|---|---|
| Laravel / Filament | `RuntimeServiceProvider` pushes a global middleware and listens to `MessageSending` | none (package discovery) |
| Plain PHP | `Stage::startOutputBuffer()` and `Stage::subject()` | one call in the front controller |
| Flask | `OpsCenterRuntime(app)` adds an `after_request` hook; `stage.subject()` | none for pages; one call per mail |
| Phoenix | `OpsCenter.Runtime.StagePlug` in the endpoint; `Stage.subject/1` | one `plug` line; one call per mail |
| Next.js | `stageBanner()` / `stageTitle()` for the root layout; a nodemailer `compile` plugin | a few lines in the layout |

Responses that aren't HTML, are streamed, or are compressed already pass
through untouched.

## Not here

Static sites have no server code; a banner for them would have to come from
the edge. That is a core/host decision, raised separately.

## Tests (red first, per package)

The stage rule (unset/test/production/odd values), the two texts, banner
insertion after `<body>` with attributes, no insertion without `<body>` or
for non-HTML, title prefix once, subject prefix once, and production
leaves everything unchanged.

## Decisions during the build

- The banner is `position:sticky` at the top of `<body>`, not `fixed`, so it
  never covers the page's own header.
- Laravel: `illuminate/http` is not a dev dependency, so the middleware and
  the plain-PHP output buffer share `Stage::rewriteResponse()`, which only
  needs `headers->get()`, `getContent()` and `setContent()`. Streamed and
  file responses return no content and are skipped.
- Next.js has no hook a library can attach to the HTML, so the app adds a
  few lines to its root layout. The README warns that a statically rendered
  layout would bake the build's (unset, so test) stage into production.
- A strict CSP without `'unsafe-inline'` for styles hides the banner's
  styling; documented rather than worked around with an asset.
- Static sites: no server code, so not covered here (raised separately).
