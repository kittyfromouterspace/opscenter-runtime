defmodule OpsCenter.Runtime.InternalNetwork do
  @moduledoc """
  Is a remote IP on the fleet's internal networks? (RFC 1918 + loopback +
  link-local for IPv4; loopback, unique-local and link-local for IPv6.)

  Ported from OpsCenter's `OpsCenterWeb.Plugs.InternalOnly` (B-3251) so every
  app that guards an internal path judges the source the same way. Note this
  says "not the internet" — it does NOT say "a trusted caller": every tenant VM
  is on an internal network too, which is why private data is pushed under a
  capability grant (`OpsCenter.Runtime.MetricsPusher`) rather than guarded by source
  address alone.

  Callers must run after a RemoteIp plug that honours the edge's
  `X-Forwarded-For` (HAProxy `option forwardfor` appends the real client
  rightmost, so a spoofed header from the internet cannot win).
  """

  import Bitwise

  @v4_private [
    {{127, 0, 0, 0}, 8},
    {{10, 0, 0, 0}, 8},
    {{172, 16, 0, 0}, 12},
    {{192, 168, 0, 0}, 16},
    {{169, 254, 0, 0}, 16}
  ]

  @spec internal?(:inet.ip_address() | term()) :: boolean()
  def internal?({a, b, c, d} = ip) when is_integer(a) and is_integer(b) and is_integer(c) and is_integer(d) do
    Enum.any?(@v4_private, fn {base, prefix} -> in_v4_cidr?(ip, base, prefix) end)
  end

  # IPv4-mapped IPv6 (::ffff:a.b.c.d) — judge it as plain v4.
  def internal?({0, 0, 0, 0, 0, 0xFFFF, upper, lower}) do
    internal?({div(upper, 0x100), rem(upper, 0x100), div(lower, 0x100), rem(lower, 0x100)})
  end

  def internal?({first, _, _, _, _, _, _, _} = v6) do
    v6 == {0, 0, 0, 0, 0, 0, 0, 1} or (first &&& 0xFE00) == 0xFC00 or (first >= 0xFE80 and first <= 0xFEBF)
  end

  def internal?(_), do: false

  defp in_v4_cidr?({a, b, c, d}, {x, y, z, w}, prefix) do
    # Parens are load-bearing: &&& binds LOOSER than ==.
    mask = -1 <<< (32 - prefix)

    ((a <<< 24 ||| b <<< 16 ||| c <<< 8 ||| d) &&& mask) ==
      ((x <<< 24 ||| y <<< 16 ||| z <<< 8 ||| w) &&& mask)
  end
end
