defmodule SymphonyElixir.GitHub.Adapter do
  @moduledoc """
  GitHub Issues-backed tracker adapter.
  """

  @behaviour SymphonyElixir.Tracker

  alias SymphonyElixir.{Config, GitHub.Client}

  @spec fetch_candidate_issues() :: {:ok, [term()]} | {:error, term()}
  def fetch_candidate_issues, do: client_module().fetch_candidate_issues()

  @spec fetch_issues_by_states([String.t()]) :: {:ok, [term()]} | {:error, term()}
  def fetch_issues_by_states(states), do: client_module().fetch_issues_by_states(states)

  @spec fetch_issue_states_by_ids([String.t()]) :: {:ok, [term()]} | {:error, term()}
  def fetch_issue_states_by_ids(issue_ids), do: client_module().fetch_issue_states_by_ids(issue_ids)

  @spec create_comment(String.t(), String.t()) :: :ok | {:error, term()}
  def create_comment(issue_id, body) when is_binary(issue_id) and is_binary(body) do
    case client_module().create_comment(issue_id, body) do
      :ok -> :ok
      {:ok, _response} -> :ok
      {:error, reason} -> {:error, reason}
      other -> {:error, {:github_comment_failed, other}}
    end
  end

  @spec update_issue_state(String.t(), String.t()) :: :ok | {:error, term()}
  def update_issue_state(issue_id, state_name)
      when is_binary(issue_id) and is_binary(state_name) do
    with {:ok, issue} <- client_module().get_issue(issue_id),
         attrs <- %{
           "labels" => desired_labels(client_module().label_names(issue), state_name),
           "state" => desired_issue_state(state_name)
         },
         {:ok, _response} <- client_module().update_issue(issue_id, attrs) do
      :ok
    else
      {:error, reason} -> {:error, reason}
      other -> {:error, {:github_issue_update_failed, other}}
    end
  end

  defp client_module do
    Application.get_env(:symphony_elixir, :github_client_module, Client)
  end

  defp desired_labels(current_labels, state_name) do
    state_labels =
      Config.github_state_labels()
      |> Enum.reduce(%{}, fn {workflow_state, label}, acc ->
        Map.put(acc, normalize_state(workflow_state), String.trim(label))
      end)

    state_labels =
      if map_size(state_labels) == 0 do
        (Config.tracker_active_states() ++ Config.tracker_terminal_states())
        |> Enum.uniq_by(&normalize_state/1)
        |> Enum.reduce(%{}, fn workflow_state, acc ->
          Map.put(acc, normalize_state(workflow_state), workflow_state)
        end)
      else
        state_labels
      end

    known_labels = MapSet.new(Map.values(state_labels))

    retained_labels =
      current_labels
      |> Enum.reject(&MapSet.member?(known_labels, normalize_label(&1)))

    case Map.get(state_labels, normalize_state(state_name)) do
      nil -> retained_labels
      label -> retained_labels ++ [label]
    end
    |> Enum.uniq()
  end

  defp desired_issue_state(state_name) do
    if state_name |> normalize_state() |> then(&MapSet.member?(MapSet.new(Enum.map(Config.tracker_terminal_states(), fn state -> normalize_state(state) end)), &1)) do
      "closed"
    else
      "open"
    end
  end

  defp normalize_state(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.downcase()
  end

  defp normalize_state(value), do: value |> to_string() |> normalize_state()

  defp normalize_label(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.downcase()
  end

  defp normalize_label(value), do: value |> to_string() |> normalize_label()
end
