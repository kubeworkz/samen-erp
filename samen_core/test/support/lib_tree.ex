defmodule SamenCore.Support.LibTree do
  @moduledoc """
  One-pass reader for `samen_core/lib`'s sources, shared by the ADR-038 §8.3
  vendor-free (INV-4) grep probes in `Samen.Delivery.VendorFreeTest` and
  `Samen.Billing.VendorFreeTest`.

  Those probes assert that NO file under `lib` contains a vendor string
  (`postmark`, `SamenPostmark`, `stripe`, `SamenStripe`, the Resend/SES
  identifiers), so they genuinely must read every `.ex` file there. Each probe
  used to walk the tree and `File.read!/1` it itself; delivery carries four such
  probes and billing two, i.e. SIX full tree reads per suite run. Under a full
  parallel run (24 `max_cases`, the per-file open going through the single file
  server) one such walk has repeatedly blown ExUnit's 60s per-test limit inside
  `File.read!/2` — a timeout that measured filesystem contention, not the
  invariant, and made a full-suite result untrustworthy.

  This module reads the tree ONCE per BEAM and memoizes it in
  `:persistent_term` (a handful of MB of immutable binaries, exactly the shape
  `:persistent_term` is for: read-only after the first write). Every probe then
  pays only its matching cost.

  Two properties this must keep:

    * **Read at RUN time, never baked in at compile time.** A compile-time copy
      (`File.read!` inside a module attribute) would be frozen at compile and
      the probe would silently certify yesterday's tree; the probes must see the
      tree the run is actually testing.
    * **Identical semantics.** The returned list is every `*.ex` under the root
      as `{path_relative_to_root, source}`, in `Path.wildcard/1`'s (sorted)
      order — the same enumeration and the same `File.read!/1` the probes did
      inline, so `relative/2` path shapes in failure messages are unchanged.
  """

  @doc """
  `[{relative_path, source}]` for every `*.ex` under `lib_root`, read once per
  run and memoized per `lib_root`.
  """
  def sources(lib_root) do
    key = {__MODULE__, lib_root}

    case :persistent_term.get(key, nil) do
      nil ->
        sources = read_tree(lib_root)
        :persistent_term.put(key, sources)
        sources

      sources ->
        sources
    end
  end

  defp read_tree(lib_root) do
    lib_root
    |> Path.join("**/*.ex")
    |> Path.wildcard()
    |> Enum.map(fn path -> {Path.relative_to(path, lib_root), File.read!(path)} end)
  end
end
