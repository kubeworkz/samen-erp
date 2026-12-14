defmodule Samen.Web.Live do
  @moduledoc """
  Shared plumbing for the framework LiveViews: reading the `Samen.Web.Mount` out of the
  `live_session` session and assigning it (ADR-009 §3.5).

  The router macro (`Samen.Web.Router.samen_module_routes/3`) threads the mount through
  `live_session session: %{"samen_mount" => Samen.Web.Mount.to_session(mount)}`, so it is
  present on BOTH the initial dead render and the websocket reconnect. Every framework
  LiveView calls `assign_mount/2` first thing in `mount/3` to rebuild the struct once.
  """

  import Phoenix.Component, only: [assign: 3]

  @doc """
  Read the `"samen_mount"` value from the session, rebuild the `Samen.Web.Mount` struct,
  and assign it as `:samen_mount`. A missing/blank session (e.g. an isolated component
  test that mounts without the router) is tolerated by leaving `:samen_mount` unset — but
  the framework routes always populate it.
  """
  def assign_mount(socket, %{"samen_mount" => raw} = session) when is_map(raw) do
    mount = Samen.Web.Mount.from_session(raw)

    mount =
      mount
      |> stash_principal(socket.assigns[:samen_tenant_principal])
      |> stash_seat(socket.assigns[:samen_operator_seat])
      |> stash_act_as_orgs(session)

    socket
    |> assign(:samen_mount, mount)
    |> assign(:samen_acting_as, Samen.Web.CurrentOrg.acting_as?(session))
  end

  def assign_mount(socket, _session), do: socket

  # ADR-045 §4.4 (S1a) — stash the request's authenticated principal (pinned in assigns by
  # `Samen.Web.TenantAuthz`'s `on_mount`, which runs before this) onto the mount, so the 2-arity
  # tenant `write_scope(mount, org_id)` helpers derive the REAL `Identity.Membership` role on an
  # armed host with no per-call-site threading. Runtime-only: this mount is assigned, never
  # re-serialized into the session (`Mount.to_session/1` runs only at router-compile time). A nil
  # principal (the disarmed dev posture) leaves the write scope at its byte-identical `:admin`.
  defp stash_principal(%Samen.Web.Mount{} = mount, principal) do
    labels = Map.put(mount.labels || %{}, Samen.Web.TenantRole.principal_label(), principal)
    %{mount | labels: labels}
  end

  # P18 — stash the SESSION's operator seat (resolved once by `Samen.Web.TenantAuthz`'s on_mount,
  # which runs before this) onto the mount, the same runtime-only, never-re-serialized way the
  # principal above is stashed. It is what lets the page's SIDEBAR — a component that only ever
  # receives `mount` — offer the operator console to an operator and withhold it from a plain
  # tenant, with no per-page threading. `nil` (the ordinary tenant session) leaves the mount
  # byte-identical, so every existing sidebar renders exactly as before.
  defp stash_seat(%Samen.Web.Mount{} = mount, nil), do: mount

  defp stash_seat(%Samen.Web.Mount{} = mount, seat) do
    labels = Map.put(mount.labels || %{}, :operator_seat, seat)
    %{mount | labels: labels}
  end

  # The orgs the operator footer's "Act as a tenant →" switcher may OFFER, stashed the same
  # runtime-only way as the seat above. `POST /session/org/<id>` refuses a non-member org on an
  # ARMED host (`Samen.Web.SessionController`), so an entry for one is a door that always
  # answers 403; the switcher lists only the session's authorized set instead.
  #
  # Two rules, both load-bearing:
  #   * only an OPERATOR/aggregate mount is asked — a tenant mount's switcher is its own
  #     workspace list and stays byte-identical (no extra query on every tenant page);
  #   * only an ARMED host is asked — a disarmed dev/dogfood host keeps the documented `?org=`
  #     convenience, where nothing is refused.
  #
  # The stash carries the EMPTY list too: "holds no membership anywhere" must hide every entry,
  # which an ABSENT label (no filter at all) would not do.
  defp stash_act_as_orgs(%Samen.Web.Mount{} = mount, session) do
    if act_as_plane?(mount) and Samen.Web.CurrentOrg.tenant_gate_armed?(mount) do
      members = Samen.Web.CurrentOrg.authorized_orgs(mount, session)
      %{mount | labels: Map.put(mount.labels || %{}, :act_as_orgs, members)}
    else
      mount
    end
  end

  defp act_as_plane?(%Samen.Web.Mount{plane: %{kind: :operator}}), do: true
  defp act_as_plane?(%Samen.Web.Mount{scope_kind: k}) when k in [:operator, :aggregate], do: true
  defp act_as_plane?(_), do: false

  @doc """
  The client IP for a LiveView surface, for per-IP rate limiting (ADR-038 §6.3; T103).

  Reads `:peer_data` from `get_connect_info/2` — available on the CONNECTED socket when
  the host endpoint declares `connect_info: [:peer_data]` on its live socket (the submit
  that a rate limit guards fires over the connected socket). When it is unavailable
  (disconnected dead render, or a host that did not opt into `:peer_data`), it returns
  `"unknown"`: the per-IP limit then degrades to a single shared bucket — a STRICTER
  (global) bound, never a weaker one, so the brute-force control fails safe.
  """
  def client_ip(socket) do
    case peer_data(socket) do
      %{address: address} when is_tuple(address) -> address |> :inet.ntoa() |> to_string()
      _ -> "unknown"
    end
  end

  # `get_connect_info/2` raises outside the mount lifecycle (e.g. a unit test that calls
  # `mount/3` on a synthetic socket) and returns nil on a disconnected dead render or a
  # host that did not opt into `:peer_data`. Either way we want the safe `"unknown"`
  # fallback (a stricter, global per-IP bucket), never a crash.
  defp peer_data(socket) do
    Phoenix.LiveView.get_connect_info(socket, :peer_data)
  rescue
    _ -> nil
  end
end
