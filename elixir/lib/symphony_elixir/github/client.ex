defmodule SymphonyElixir.GitHub.Client do
  @moduledoc """
  Thin GitHub Issues REST client for polling candidate work and issue updates.
  """

  alias SymphonyElixir.{Config, Linear.Issue}

  @issue_page_size 100
  @api_version "2022-11-28"
  @user_agent "symphony-elixir"
  @max_error_body_log_bytes 1_000

  @type assignee_filter ::
          %{
            configured_assignee: String.t(),
            match_values: MapSet.t(String.t()),
            query_assignee: String.t()
          }
          | nil

  @spec fetch_candidate_issues() :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_candidate_issues do
    with {:ok, assignee_filter} <- routing_assignee_filter(),
         {:ok, issues} <- list_issues(%{"state" => "open"}, assignee_filter) do
      {:ok, Enum.filter(issues, &workflow_state_in?(&1.state, Config.tracker_active_states()))}
    end
  end

  @spec fetch_issues_by_states([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_states(state_names) when is_list(state_names) do
    normalized_states = state_names |> Enum.map(&to_string/1) |> Enum.uniq()

    if normalized_states == [] do
      {:ok, []}
    else
      with {:ok, assignee_filter} <- routing_assignee_filter(),
           {:ok, issues} <- list_issues(%{"state" => "all"}, assignee_filter) do
        {:ok, Enum.filter(issues, &workflow_state_in?(&1.state, normalized_states))}
      end
    end
  end

  @spec fetch_issue_states_by_ids([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issue_states_by_ids(issue_ids) when is_list(issue_ids) do
    case routing_assignee_filter() do
      {:ok, assignee_filter} -> collect_issue_states(Enum.uniq(issue_ids), assignee_filter)
      {:error, reason} -> {:error, reason}
    end
  end

  defp collect_issue_states(issue_ids, assignee_filter) do
    issue_ids
    |> Enum.reduce_while({:ok, []}, &reduce_issue_state_fetch(&1, assignee_filter, &2))
    |> case do
      {:ok, issues} -> {:ok, Enum.reverse(issues)}
      other -> other
    end
  end

  @spec create_comment(String.t(), String.t()) :: :ok | {:error, term()}
  def create_comment(issue_id, body) when is_binary(issue_id) and is_binary(body) do
    with {:ok, issue_number} <- normalize_issue_number(issue_id),
         {:ok, _response} <- request(:post, ["repos", owner(), repo(), "issues", issue_number, "comments"], %{"body" => body}) do
      :ok
    end
  end

  @spec get_issue(String.t()) :: {:ok, map()} | {:error, term()}
  def get_issue(issue_id) when is_binary(issue_id) do
    with {:ok, issue_number} <- normalize_issue_number(issue_id) do
      request(:get, ["repos", owner(), repo(), "issues", issue_number], nil)
    end
  end

  @spec update_issue(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def update_issue(issue_id, attrs) when is_binary(issue_id) and is_map(attrs) do
    with {:ok, issue_number} <- normalize_issue_number(issue_id) do
      request(:patch, ["repos", owner(), repo(), "issues", issue_number], attrs)
    end
  end

  @spec update_issue_state(String.t(), String.t()) :: :ok | {:error, term()}
  def update_issue_state(issue_id, state_name) when is_binary(issue_id) and is_binary(state_name) do
    with {:ok, issue_number} <- normalize_issue_number(issue_id),
         {:ok, current_issue} <- get_issue(issue_number, nil),
         {:ok, _response} <-
           request(:patch, ["repos", owner(), repo(), "issues", issue_number], %{
             "labels" => desired_labels(label_names(current_issue), state_name),
             "state" => desired_issue_state(state_name)
           }) do
      :ok
    end
  end

  @spec label_names(map()) :: [String.t()]
  def label_names(issue) when is_map(issue), do: extract_labels(issue)

  @spec tool_request(String.t(), map(), keyword()) :: {:ok, term()} | {:error, term()}
  def tool_request(operation, params, opts \\ []) when is_binary(operation) and is_map(params) and is_list(opts) do
    request_fun = Keyword.get(opts, :request_fun, &request/3)
    execute_tool_request(operation, params, request_fun)
  end

  @spec request(atom(), [term()], map() | nil) :: {:ok, term()} | {:error, term()}
  def request(method, path_segments, json_body) when is_atom(method) and is_list(path_segments) do
    with {:ok, headers} <- github_headers() do
      url = build_url(path_segments)
      options = [method: method, url: url, headers: headers, connect_options: [timeout: 30_000]]
      options = if is_map(json_body), do: Keyword.put(options, :json, json_body), else: options

      case Req.request(options) do
        {:ok, %{status: status, body: body}} when status in 200..299 ->
          {:ok, body}

        {:ok, response} ->
          {:error, github_error(reason_context(path_segments), response)}

        {:error, reason} ->
          {:error, {:github_api_request, reason}}
      end
    end
  end

  defp list_issues(base_params, assignee_filter) do
    list_issues_page(base_params, assignee_filter, 1, [])
  end

  defp list_issues_page(base_params, assignee_filter, page, acc) do
    params =
      base_params
      |> Map.put("per_page", @issue_page_size)
      |> Map.put("page", page)
      |> maybe_put_assignee_query(assignee_filter)

    case request(:get, ["repos", owner(), repo(), "issues", params], nil) do
      {:ok, issues} when is_list(issues) ->
        normalized =
          issues
          |> Enum.map(&normalize_issue(&1, assignee_filter))
          |> Enum.reject(&is_nil/1)

        updated = acc ++ normalized

        if length(issues) < @issue_page_size do
          {:ok, updated}
        else
          list_issues_page(base_params, assignee_filter, page + 1, updated)
        end

      {:ok, _unexpected} ->
        {:error, :github_unknown_payload}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp get_issue(issue_number, assignee_filter) when is_binary(issue_number) do
    case request(:get, ["repos", owner(), repo(), "issues", issue_number], nil) do
      {:ok, issue} ->
        case normalize_issue(issue, assignee_filter) do
          %Issue{} = normalized -> {:ok, normalized}
          nil -> {:skip, issue_number}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp normalize_issue(%{"pull_request" => _}, _assignee_filter), do: nil

  defp normalize_issue(issue, assignee_filter) when is_map(issue) do
    labels = extract_labels(issue)

    %Issue{
      id: to_string(issue["number"]),
      identifier: "##{issue["number"]}",
      title: issue["title"],
      description: issue["body"],
      priority: nil,
      state: workflow_state(issue["state"], labels),
      branch_name: nil,
      url: issue["html_url"],
      assignee_id: primary_assignee_login(issue),
      blocked_by: [],
      labels: labels,
      assigned_to_worker: assigned_to_worker?(issue, assignee_filter),
      created_at: parse_datetime(issue["created_at"]),
      updated_at: parse_datetime(issue["updated_at"])
    }
  end

  defp normalize_issue(_issue, _assignee_filter), do: nil

  defp extract_labels(%{"labels" => labels}) when is_list(labels) do
    labels
    |> Enum.map(fn
      %{"name" => name} -> name
      name when is_binary(name) -> name
      _ -> nil
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&normalize_label/1)
  end

  defp extract_labels(_), do: []

  defp primary_assignee_login(%{"assignee" => %{"login" => login}}) when is_binary(login), do: login
  defp primary_assignee_login(_issue), do: nil

  defp assigned_to_worker?(_issue, nil), do: true

  defp assigned_to_worker?(issue, %{match_values: match_values}) do
    issue
    |> assignee_logins()
    |> Enum.any?(fn login -> MapSet.member?(match_values, normalize_login(login)) end)
  end

  defp assignee_logins(%{"assignees" => assignees}) when is_list(assignees) do
    assignees
    |> Enum.map(fn
      %{"login" => login} when is_binary(login) -> login
      _ -> nil
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp assignee_logins(issue) do
    case primary_assignee_login(issue) do
      nil -> []
      login -> [login]
    end
  end

  defp routing_assignee_filter do
    case Config.github_assignee() do
      nil -> {:ok, nil}
      assignee -> build_assignee_filter(assignee)
    end
  end

  defp build_assignee_filter(assignee) when is_binary(assignee) do
    case normalize_login(assignee) do
      nil -> {:ok, nil}
      "me" -> resolve_viewer_assignee_filter()
      normalized -> {:ok, %{configured_assignee: assignee, query_assignee: normalized, match_values: MapSet.new([normalized])}}
    end
  end

  defp resolve_viewer_assignee_filter do
    case request(:get, ["user"], nil) do
      {:ok, %{"login" => login}} when is_binary(login) ->
        normalized = normalize_login(login)
        {:ok, %{configured_assignee: "me", query_assignee: normalized, match_values: MapSet.new([normalized])}}

      {:ok, _body} ->
        {:error, :missing_github_viewer_identity}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_put_assignee_query(params, nil), do: params
  defp maybe_put_assignee_query(params, %{query_assignee: query_assignee}), do: Map.put(params, "assignee", query_assignee)

  defp workflow_state(raw_issue_state, labels) do
    label_set = MapSet.new(Enum.map(labels, &normalize_label/1))
    terminal_states = Config.tracker_terminal_states()
    active_states = Config.tracker_active_states()

    matches =
      workflow_state_mappings()
      |> Enum.filter(fn %{label: label} -> MapSet.member?(label_set, label) end)

    raw_issue_state = normalize_issue_state(raw_issue_state)

    cond do
      raw_issue_state == "closed" ->
        preferred_workflow_state(matches, terminal_states, List.first(terminal_states) || "Closed")

      matches != [] ->
        preferred_workflow_state(matches, active_states, matches |> List.first() |> Map.get(:state_name))

      raw_issue_state == "open" ->
        "Open"

      raw_issue_state == "closed" ->
        "Closed"

      true ->
        raw_issue_state || "Unknown"
    end
  end

  defp workflow_state_mappings do
    configured = Config.github_state_labels()

    (Config.tracker_active_states() ++ Config.tracker_terminal_states() ++ Map.keys(configured))
    |> Enum.uniq_by(&normalize_issue_state/1)
    |> Enum.map(fn state_name ->
      %{
        state_name: state_name,
        normalized_state: normalize_issue_state(state_name),
        label: Map.get(configured, state_name, state_name) |> normalize_label()
      }
    end)
  end

  defp desired_labels(current_labels, state_name) do
    state_labels = MapSet.new(Enum.map(workflow_state_mappings(), & &1.label))

    retained_labels = Enum.reject(current_labels || [], &MapSet.member?(state_labels, normalize_label(&1)))

    case desired_state_label(state_name) do
      nil -> retained_labels
      label -> retained_labels ++ [label]
    end
    |> Enum.uniq()
  end

  defp desired_state_label(state_name) do
    normalized_state = normalize_issue_state(state_name)

    workflow_state_mappings()
    |> Enum.find_value(fn mapping -> if mapping.normalized_state == normalized_state, do: mapping.label end)
  end

  defp desired_issue_state(state_name) do
    if workflow_state_in?(state_name, Config.tracker_terminal_states()), do: "closed", else: "open"
  end

  defp workflow_state_in?(state_name, states) when is_binary(state_name) and is_list(states) do
    normalized = normalize_issue_state(state_name)
    Enum.any?(states, &(normalize_issue_state(&1) == normalized))
  end

  defp workflow_state_in?(_state_name, _states), do: false

  defp require_body(params) do
    case Map.get(params, "body") || Map.get(params, :body) do
      body when is_binary(body) ->
        case String.trim(body) do
          "" -> {:error, :missing_comment_body}
          _ -> {:ok, body}
        end

      _ ->
        {:error, :missing_comment_body}
    end
  end

  defp maybe_put_payload(payload, _key, nil), do: payload
  defp maybe_put_payload(payload, _key, []), do: payload
  defp maybe_put_payload(payload, key, value), do: Map.put(payload, key, value)

  defp fetch_issue_state_by_id(issue_id, assignee_filter) do
    case normalize_issue_number(issue_id) do
      {:ok, issue_number} ->
        get_issue(issue_number, assignee_filter)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp reduce_issue_state_fetch(issue_id, assignee_filter, {:ok, acc}) do
    case fetch_issue_state_by_id(issue_id, assignee_filter) do
      {:ok, issue} -> {:cont, {:ok, [issue | acc]}}
      {:skip, _issue_id} -> {:cont, {:ok, acc}}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp execute_tool_request("get_issue", params, request_fun) do
    with {:ok, issue_number} <- normalize_issue_number(Map.get(params, "issue_number") || Map.get(params, :issue_number)) do
      request_fun.(:get, ["repos", owner(), repo(), "issues", issue_number], nil)
    end
  end

  defp execute_tool_request("list_comments", params, request_fun) do
    with {:ok, issue_number} <- normalize_issue_number(Map.get(params, "issue_number") || Map.get(params, :issue_number)) do
      request_fun.(:get, ["repos", owner(), repo(), "issues", issue_number, "comments"], nil)
    end
  end

  defp execute_tool_request("create_comment", params, request_fun) do
    with {:ok, issue_number} <- normalize_issue_number(Map.get(params, "issue_number") || Map.get(params, :issue_number)),
         {:ok, body} <- require_body(params) do
      request_fun.(:post, ["repos", owner(), repo(), "issues", issue_number, "comments"], %{"body" => body})
    end
  end

  defp execute_tool_request("update_comment", params, request_fun) do
    with {:ok, comment_id} <- normalize_numeric_id(Map.get(params, "comment_id") || Map.get(params, :comment_id), :comment_id),
         {:ok, body} <- require_body(params) do
      request_fun.(:patch, ["repos", owner(), repo(), "issues", "comments", comment_id], %{"body" => body})
    end
  end

  defp execute_tool_request("update_issue", params, request_fun) do
    with {:ok, issue_number} <- normalize_issue_number(Map.get(params, "issue_number") || Map.get(params, :issue_number)),
         {:ok, payload} <- tool_issue_update_payload(params) do
      request_fun.(:patch, ["repos", owner(), repo(), "issues", issue_number], payload)
    end
  end

  defp execute_tool_request(operation, _params, _request_fun) do
    {:error, {:unsupported_github_issue_operation, operation}}
  end

  defp tool_issue_update_payload(params) do
    %{}
    |> maybe_put_payload("body", normalize_body_payload(Map.get(params, "body") || Map.get(params, :body)))
    |> maybe_put_payload("state", normalize_state_payload(Map.get(params, "state") || Map.get(params, :state)))
    |> maybe_put_payload("labels", normalize_labels_payload(Map.get(params, "labels") || Map.get(params, :labels)))
    |> case do
      payload when map_size(payload) == 0 -> {:error, :missing_update_fields}
      payload -> {:ok, payload}
    end
  end

  defp preferred_workflow_state(matches, states, fallback) do
    Enum.find_value(matches, fn match ->
      if workflow_state_in?(match.state_name, states), do: match.state_name
    end) || fallback
  end

  defp normalize_state_payload(nil), do: nil

  defp normalize_state_payload(value) when is_binary(value) do
    value = String.trim(value)
    if value == "", do: nil, else: value
  end

  defp normalize_state_payload(_value), do: nil

  defp normalize_labels_payload(labels) when is_list(labels) do
    labels
    |> Enum.map(fn
      value when is_binary(value) -> String.trim(value)
      value -> to_string(value)
    end)
    |> Enum.reject(&(&1 == ""))
  end

  defp normalize_labels_payload(_labels), do: []

  defp normalize_body_payload(nil), do: nil

  defp normalize_body_payload(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      _ -> value
    end
  end

  defp normalize_body_payload(_value), do: nil

  defp github_headers do
    case Config.github_api_token() do
      nil ->
        {:error, :missing_github_api_token}

      token ->
        {:ok,
         [
           {"Authorization", "Bearer #{token}"},
           {"Accept", "application/vnd.github+json"},
           {"X-GitHub-Api-Version", @api_version},
           {"User-Agent", @user_agent}
         ]}
    end
  end

  defp build_url(path_segments) do
    [base | rest] = [String.trim_trailing(Config.github_endpoint(), "/") | path_segments]

    rest
    |> Enum.reduce(base, fn
      %{} = params, url -> url <> "?" <> URI.encode_query(params)
      segment, url -> url <> "/" <> URI.encode(to_string(segment))
    end)
  end

  defp owner, do: Config.github_owner() || raise("missing github owner")
  defp repo, do: Config.github_repo() || raise("missing github repo")

  defp normalize_issue_number(value), do: normalize_numeric_id(value, :issue_number)

  defp normalize_numeric_id(value, _field) when is_integer(value) and value > 0, do: {:ok, Integer.to_string(value)}

  defp normalize_numeric_id(value, field) when is_binary(value) do
    value = String.trim(value)

    with true <- value != "",
         normalized <- String.trim_leading(value, "#"),
         {parsed, ""} <- Integer.parse(normalized),
         true <- parsed > 0 do
      {:ok, Integer.to_string(parsed)}
    else
      _ -> {:error, {:invalid_github_issue_identifier, field, value}}
    end
  end

  defp normalize_numeric_id(value, field), do: {:error, {:invalid_github_issue_identifier, field, value}}

  defp normalize_issue_state(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.downcase()
  end

  defp normalize_issue_state(value), do: value |> to_string() |> normalize_issue_state()

  defp normalize_label(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.downcase()
  end

  defp normalize_label(value), do: value |> to_string() |> normalize_label()

  defp normalize_login(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize_login(_value), do: nil

  defp parse_datetime(nil), do: nil

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> datetime
      _ -> nil
    end
  end

  defp parse_datetime(_value), do: nil

  defp reason_context(path_segments) do
    path_segments
    |> Enum.reject(&is_map/1)
    |> Enum.map_join("/", &to_string/1)
  end

  defp github_error(context, response) do
    status = Map.get(response, :status)
    body = summarize_error_body(Map.get(response, :body))
    {:github_api_status, status, context, body}
  end

  defp summarize_error_body(body) when is_binary(body) do
    body
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> truncate_error_body()
    |> inspect()
  end

  defp summarize_error_body(body) do
    body
    |> inspect(limit: 20, printable_limit: @max_error_body_log_bytes)
    |> truncate_error_body()
  end

  defp truncate_error_body(body) when is_binary(body) do
    if byte_size(body) > @max_error_body_log_bytes do
      binary_part(body, 0, @max_error_body_log_bytes) <> "...<truncated>"
    else
      body
    end
  end
end
