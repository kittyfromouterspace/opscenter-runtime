# One toolchain entry point, pins from package files, PHP helpers shared (B-18)

## Problem

Two services install toolchains for many target repos with this library: the
build agent and the coding agent. They call it differently, and each keeps
code the other needs:

- The build agent calls `ensure_asdf/1`, `ensure_installed/2` and
  `ensure_mix_archives/2`. The coding agent calls only `ensure_installed/2`.
  On a fresh disk, with no asdf yet, every install fails with
  `bin/asdf: :enoent`, and it retries forever.
- Only `.tool-versions` pins a version. A Node or PHP project usually states
  its version in its package files instead (`.nvmrc`, `package.json`
  `engines.node`, `composer.json` `require.php`), so it gets the defaults.
- The PHP knowledge lives in the build agent only: which Alpine packages a
  `composer.lock` needs, the default PHP, and checking the Composer installer.
  The coding agent needs the same to run a PHP project's tests.
- Installing PHP runs `apk add`, which needs root. The coding agent runs as
  an unprivileged user, so it would get an opaque apk failure.

## Change

`OpsCenter.Runtime.Toolchain`:

- `ensure/2`: `ensure_asdf/1`, then `ensure_installed/2`, then
  `ensure_mix_archives/2` when an Elixir is pinned and `:mix_home_base` is
  given. Returns the first error. The one call both services make.
- `read_pins/3` option `package_files: true`: for a tool that
  `.tool-versions` does not pin, read it from the project's package files.
  Order: `.tool-versions`, then package files, then the defaults.
  - Node: `.nvmrc`, then `.node-version`, then `package.json`
    `engines.node`.
  - PHP: `composer.json` `require.php`.
  - Only a constraint that names one version line counts: Node `22`,
    `22.x`, `v22.11.0`; PHP `8.3`, `8.3.*`, `8.3.36`, `~8.3.0`. A range
    (`^8.2`, `>=20`, `^8.2|^8.3`, `~8.3`), `lts/*` or anything unreadable
    gives nothing, so the default applies. (First merged with "a range gives
    its lowest version"; that would have moved a `^8.2` project from the
    default 8.4 to 8.2, so it was changed before the tag.) Only Node and PHP: an Elixir project pins Erlang and
    Elixir in `.tool-versions`, and `mix.exs` cannot name an OTP.
- Option `system_packages: :require` (default `:install`): when the `phpNN`
  binary is missing, return an error naming the packages to add to the
  image, instead of running `apk add`.

New `OpsCenter.Runtime.Toolchain.PHP`, the pure helpers of the build agent's
`BuildAgent.Profiles.Toolchain`, same behaviour, renamed where noted
(`default_php`, `php_packages_for_lock`, `php_extension_packages_for_lock`):

- `default_version/0` (`8.4`), `base_packages/1`,
  `packages_for_lock/2`, `extension_packages_for_lock/2`,
  `ext_package_names/1`;
- `verify_composer_installer/2` (SHA-384 against Composer's published
  signature; deletes the installer on a mismatch).

The build agent then delegates to these; the coding agent uses them for its
preflight. Release 1.1.5.

## Tests first

- `ensure/2`: a fresh `asdf_dir` clones asdf before installing; Hex/rebar run
  only with an Elixir pin and `:mix_home_base`; the first error stops it.
- `read_pins/3` with `package_files: true`: each source, the order between
  them, `.tool-versions` winning, ranges, unreadable values, no files.
  Without the option nothing changes.
- PHP install with `system_packages: :require` and no binary: an error naming
  `phpNN`, and no apk call.
- `PHP`: the build agent's existing tests for these functions, moved here.
