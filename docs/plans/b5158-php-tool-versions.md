# PHP from `.tool-versions` (B-5158)

## Problem

Phoenix projects pin Erlang, Elixir and Node in `.tool-versions`; PHP
projects cannot pin PHP. The build agent and the guest image use Alpine's
`php84` package set, whatever the project wants.

Alpine 3.21 and 3.22 ship `php82`, `php83` and `php84` side by side, so a
minor-version pin can select real software. The asdf-php plugin compiles PHP
and every extension from source, which does not fit a musl build host or an
apk-based guest image.

The Node override has a gap of its own: it stages
`installs/nodejs/<version>` but never creates a plugin, so `asdf reshim
nodejs` fails ("No such plugin") and no `node` shim exists. Builds find the
system `npm` on the PATH by accident.

## Change

`OpsCenter.Runtime.Toolchain`:

- `php` joins the managed tools (`read_pins/3`, `env/2` sets
  `ASDF_PHP_VERSION`, `missing/2`, `ensure_installed/2`).
- `php_package/1`: `"8.3"` or `"8.3.36"` -> `{:ok, "php83"}`; anything that
  is not `<major>.<minor>[.<patch>]` -> `{:error, ...}`.
- Installing `php <version>`: `apk add --no-cache phpNN` when
  `/usr/bin/phpNN` is missing, then `installs/php/<version>/bin/php` ->
  `/usr/bin/phpNN`. Alpine decides the patch level; a pinned patch that
  differs is logged, not refused.
- `ensure_local_plugin/2`: asdf only shims tools that have a plugin. When
  `plugins/<tool>` does not exist, write a minimal one (`bin/list-all`,
  and `bin/install` that refuses, because this module installs). Used for
  `php` and `nodejs`, so both get real shims; a plugin that is already
  there (for example the upstream nodejs plugin) is left alone.

Checked in `alpine:3.21` with asdf v0.15.0: with the minimal plugin,
`ASDF_PHP_VERSION` and a `.tool-versions` line select php83 or php84.

Callers (build agent, fusebox, core) follow in their own repos. Version
1.1.4 (PHP and Python: version only).

## Tests

- `php_package/1` mapping and refusal.
- `parse`/`read_pins`/`env` carry `php`.
- Installing php: apk only when the binary is missing; staged link; plugin
  files; `reshim php`.
- nodejs gets the local plugin when none exists; an existing plugin dir is
  untouched.
