# Plan: the Laravel TEST banner keeps the response's view (1.4.1)

Ticket: B-26 part B.

## Problem

1.4.0's `Stage::rewriteResponse()` calls `setContent()` on every HTML
response. In Laravel, `Response::setContent()` also replaces the public
`$original` (the View) with the string. Anything that reads the view after
the middleware breaks: `TestResponse` view data (`$response['key']`,
`assertViewHas`) fails with "Invalid JSON was returned from the route".
Found by Space's gate when it moved to 1.4.0: 7 BookOfMembersPrintTest
cases failed, and passed with the fix applied to the vendored copy.

## Fix

- Call `setContent()` only when `inject()` changed the page.
- Save `$original` before and put it back after.

## Tests (first)

`packages/php/tests/run.php`, with a fake that behaves like Laravel's
response (setContent overwrites `$original`):
- a rewritten response keeps its original view;
- an unchanged response is not touched (no setContent call).

## Release

1.4.1: mix.exs, pyproject.toml, packages/node/package.json, the Node README
pin, CHANGELOG. Only the PHP code changes; the other packages carry the
version for one runtime version across the monorepo.
