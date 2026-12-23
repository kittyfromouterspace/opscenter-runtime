# One SSH key handling for every repo (B-5143)

## Problem

A private key pasted into a single-line form field loses its line breaks;
a textarea sends CRLF. OpenSSH refuses both (`Load key ...: error in
libcrypto`). Only the build agent repairs such keys. Every other place that
writes a key from a secret to a file does its own thing, so the same stored
key works for builds and fails elsewhere (first seen: OpsCenter's `latest`
tag listing, which could not read a project's deploy key).

## Change

`OpsCenter.Runtime.SshKey`, one implementation for every repo that embeds
this library:

- `private_key?/1`: the value holds a `-----BEGIN ... PRIVATE KEY-----` block.
- `normalize/1`: CRLF and CR become LF; the value ends in exactly one
  newline; a PEM block whose body lost its line breaks (collapsed, or spaces
  in their place) is re-wrapped, 70 columns for `OPENSSH PRIVATE KEY`, 64
  for the rest. A well-formed key comes out byte for byte the same.
- `write!/2`: writes the normalized key so that it is 0600 before it holds
  the key, through a temp file in the same directory and a rename (a symlink
  at the target is replaced, not followed).
- `with_key_file/2`: a private 0700 directory under the system temp dir,
  the key written there with `write!/2`, the function called with its path,
  and the directory removed afterwards whatever happens. Callers may put
  companion files (known_hosts) in `Path.dirname/1` of the key path.

Consumers (each in its own repo, after this is tagged): OpsCenter's tag
listing, SSH certificate signer and secret store (repair on save), the
build agent's deploy keys, and the agents add-on's git auth.

## Tests

The build agent's normalize cases move here; plus `private_key?/1`,
`write!/2` (mode, replacing a symlink, overwrite), `with_key_file/2`
(mode, removal after return and after a raise).

## Release

1.1.3, Elixir only. Consumers pin `tag: "v1.1.3"`.
