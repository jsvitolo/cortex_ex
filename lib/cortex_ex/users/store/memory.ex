defmodule CortexEx.Users.Store.Memory do
  @moduledoc """
  In-memory store (Agent) used in tests and available as an explicit
  `config :cortex_ex, store: CortexEx.Users.Store.Memory` for repo-less
  setups. Not persistent — data is lost on restart.
  """

  @behaviour CortexEx.Users.Store
  alias CortexEx.BreakGlass

  def start_link(_opts \\ []) do
    Agent.start_link(fn -> %{users: %{}, audits: [], grants: %{}} end, name: __MODULE__)
  end

  def reset do
    ensure_started()
    Agent.update(__MODULE__, fn _ -> %{users: %{}, audits: [], grants: %{}} end)
  end

  def audits do
    ensure_started()
    Agent.get(__MODULE__, &Enum.reverse(&1.audits))
  end

  @impl true
  def list_users do
    ensure_started()
    {:ok, Agent.get(__MODULE__, &(&1.users |> Map.values() |> Enum.sort_by(fn u -> u.email end)))}
  end

  @impl true
  def get_user(email) do
    ensure_started()
    {:ok, Agent.get(__MODULE__, &Map.get(&1.users, email))}
  end

  @impl true
  def insert_user(attrs) do
    ensure_started()
    email = attrs |> fetch(:email) |> String.downcase()

    user = %{
      email: email,
      role: fetch(attrs, :role) || "member",
      can_write: fetch(attrs, :can_write) || false,
      can_read_data: fetch(attrs, :can_read_data) || false,
      can_intrusive: fetch(attrs, :can_intrusive) || false,
      inserted_by: fetch(attrs, :inserted_by),
      inserted_at: DateTime.utc_now()
    }

    Agent.get_and_update(__MODULE__, fn state ->
      if Map.has_key?(state.users, email) do
        {{:error, :already_exists}, state}
      else
        {{:ok, user}, put_in(state.users[email], user)}
      end
    end)
  end

  @impl true
  def update_user(email, attrs) do
    ensure_started()

    Agent.get_and_update(__MODULE__, fn state ->
      case Map.get(state.users, email) do
        nil ->
          {{:error, :not_found}, state}

        user ->
          user =
            Enum.reduce([:role, :can_write, :can_read_data, :can_intrusive], user, fn key, acc ->
              case fetch(attrs, key) do
                nil -> acc
                value -> Map.put(acc, key, value)
              end
            end)

          {{:ok, user}, put_in(state.users[email], user)}
      end
    end)
  end

  @impl true
  def delete_user(email) do
    ensure_started()

    Agent.get_and_update(__MODULE__, fn state ->
      if Map.has_key?(state.users, email) do
        {:ok,
         %{
           state
           | users: Map.delete(state.users, email),
             grants: Map.reject(state.grants, fn {_, g} -> g.email == email end)
         }}
      else
        {{:error, :not_found}, state}
      end
    end)
  end

  @impl true
  def break_glass(command) do
    Agent.get_and_update(__MODULE__, fn state ->
      case execute(command, state, DateTime.utc_now()) do
        {:ok, result, updated} -> {{:ok, result}, updated}
        {:error, reason} -> {{:error, reason}, state}
      end
    end)
  end

  defp active(state, email, now) do
    for {_, g} <- state.grants, g.email == email, BreakGlass.active?(g, now), do: g
  end

  defp execute({:active, email}, state, now), do: {:ok, active(state, email, now), state}

  defp execute(:timeline, state, now) do
    events = state.audits |> Stream.filter(&(&1.action in BreakGlass.actions())) |> Enum.take(50)
    {:ok, BreakGlass.timeline(Map.values(state.grants), events, now), state}
  end

  defp execute({:grant, attrs, ttl}, state, now) do
    cond do
      not match?(%{role: "member"}, state.users[attrs.email]) ->
        {:error, :member_required}

      Enum.any?(active(state, attrs.email, now), &(&1.permission == attrs.permission)) ->
        {:error, :already_active}

      true ->
        grant =
          BreakGlass.new(attrs, ttl, now)
          |> Map.put(:id, System.unique_integer([:positive, :monotonic]))

        save(state, grant, BreakGlass.entry(grant, "granted", attrs.approved_by, now))
    end
  end

  defp execute({:revoke, id, actor}, state, now) do
    case state.grants[id] do
      nil ->
        {:error, :inactive}

      g ->
        if BreakGlass.active?(g, now) do
          grant = %{g | revoked_by: actor, revoked_at: now}
          save(state, grant, BreakGlass.entry(grant, "revoked", actor, now))
        else
          {:error, :inactive}
        end
    end
  end

  defp execute({:use, email, permission, tool}, state, now) do
    case Enum.find(active(state, email, now), &(&1.permission == permission)) do
      nil ->
        {:error, :inactive}

      g ->
        {:ok, :authorized,
         %{state | audits: [BreakGlass.entry(g, "used", email, now, tool) | state.audits]}}
    end
  end

  defp save(state, g, event),
    do:
      {:ok, g, %{state | grants: Map.put(state.grants, g.id, g), audits: [event | state.audits]}}

  @impl true
  def insert_audit(entry), do: insert_audit_batch([entry])

  @impl true
  def insert_audit_batch(entries) do
    ensure_started()

    Agent.update(__MODULE__, fn state ->
      %{state | audits: Enum.reverse(entries) ++ state.audits}
    end)

    :ok
  end

  # Map access that distinguishes an explicit `false`/`nil` from a missing key.
  defp fetch(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, to_string(key))
    end
  end

  defp ensure_started do
    case start_link() do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end
  end
end
