defmodule SymphonyElixir.Codex.DynamicTool do
  @moduledoc """
  Executes client-side tool calls requested by Codex app-server turns.
  """

  alias SymphonyElixir.Config
  alias SymphonyElixir.GitHub.Client, as: GitHubClient
  alias SymphonyElixir.Linear.Client, as: LinearClient

  @linear_graphql_tool "linear_graphql"
  @github_rest_tool "github_rest"
  @legacy_github_issue_api_tool "github_issue_api"
  @linear_graphql_description """
  Execute a raw GraphQL query or mutation against Linear using Symphony's configured auth.
  """
  @github_rest_description """
  Execute repo-scoped GitHub Issues operations using Symphony's configured GitHub auth.
  """
  @linear_graphql_input_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["query"],
    "properties" => %{
      "query" => %{
        "type" => "string",
        "description" => "GraphQL query or mutation document to execute against Linear."
      },
      "variables" => %{
        "type" => ["object", "null"],
        "description" => "Optional GraphQL variables object.",
        "additionalProperties" => true
      }
    }
  }
  @github_rest_input_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["operation"],
    "properties" => %{
      "operation" => %{
        "type" => "string",
        "enum" => ["get_issue", "list_comments", "create_comment", "update_comment", "update_issue"],
        "description" => "GitHub Issues operation to execute for the configured repository."
      },
      "issue_number" => %{
        "type" => ["integer", "string"],
        "description" => "Issue number for issue-scoped operations."
      },
      "comment_id" => %{
        "type" => ["integer", "string"],
        "description" => "GitHub issue comment id for comment update operations."
      },
      "body" => %{
        "type" => "string",
        "description" => "Issue or comment body payload."
      },
      "state" => %{
        "type" => "string",
        "description" => "GitHub issue state (`open` or `closed`) when using `update_issue`."
      },
      "labels" => %{
        "type" => ["array", "null"],
        "items" => %{"type" => "string"},
        "description" => "Replacement label set for `update_issue`."
      }
    }
  }

  @spec execute(String.t() | nil, term(), keyword()) :: map()
  def execute(tool, arguments, opts \\ []) do
    case tool do
      @linear_graphql_tool ->
        execute_linear_graphql(arguments, opts)

      @github_rest_tool ->
        execute_github_rest(arguments, opts)

      @legacy_github_issue_api_tool ->
        execute_github_rest(arguments, opts)

      other ->
        failure_response(%{
          "error" => %{
            "message" => "Unsupported dynamic tool: #{inspect(other)}.",
            "supportedTools" => supported_tool_names()
          }
        })
    end
  end

  @spec tool_specs() :: [map()]
  def tool_specs do
    case Config.tracker_kind() do
      "github" ->
        [
          %{
            "name" => @github_rest_tool,
            "description" => @github_rest_description,
            "inputSchema" => @github_rest_input_schema
          }
        ]

      _ ->
        [
          %{
            "name" => @linear_graphql_tool,
            "description" => @linear_graphql_description,
            "inputSchema" => @linear_graphql_input_schema
          }
        ]
    end
  end

  defp execute_linear_graphql(arguments, opts) do
    linear_client = Keyword.get(opts, :linear_client, &LinearClient.graphql/3)

    with {:ok, query, variables} <- normalize_linear_graphql_arguments(arguments),
         {:ok, response} <- linear_client.(query, variables, []) do
      tool_response(response)
    else
      {:error, reason} -> failure_response(tool_error_payload(reason))
    end
  end

  defp execute_github_rest(arguments, opts) do
    github_client = Keyword.get(opts, :github_client, &GitHubClient.tool_request/3)

    with {:ok, operation, params} <- normalize_github_rest_arguments(arguments),
         {:ok, response} <- call_github_client(github_client, operation, params) do
      tool_response(response)
    else
      {:error, reason} -> failure_response(tool_error_payload(reason))
    end
  end

  defp normalize_linear_graphql_arguments(arguments) when is_binary(arguments) do
    case String.trim(arguments) do
      "" -> {:error, :missing_query}
      query -> {:ok, query, %{}}
    end
  end

  defp normalize_linear_graphql_arguments(arguments) when is_map(arguments) do
    case normalize_query(arguments) do
      {:ok, query} ->
        case normalize_variables(arguments) do
          {:ok, variables} -> {:ok, query, variables}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp normalize_linear_graphql_arguments(_arguments), do: {:error, :invalid_arguments}

  defp normalize_github_rest_arguments(arguments) when is_map(arguments) do
    with {:ok, operation} <- github_operation(arguments),
         {:ok, params} <- github_operation_params(arguments, operation) do
      {:ok, operation, params}
    end
  end

  defp normalize_github_rest_arguments(_arguments), do: {:error, :invalid_github_rest_arguments}

  defp github_operation(arguments) do
    arguments
    |> github_operation_value()
    |> normalize_github_operation_value()
  end

  defp github_operation_value(arguments), do: Map.get(arguments, "operation") || Map.get(arguments, :operation)

  defp normalize_github_operation_value(operation) when is_binary(operation) do
    case String.trim(operation) do
      "" -> {:error, :missing_github_rest_operation}
      trimmed_operation -> {:ok, trimmed_operation}
    end
  end

  defp normalize_github_operation_value(_operation), do: {:error, :missing_github_rest_operation}

  defp github_operation_params(arguments, operation) do
    params = Map.delete(Map.delete(arguments, "operation"), :operation)

    params
    |> require_issue_number_if_needed(operation)
    |> continue_github_params(fn params -> require_comment_id_if_needed(operation, params) end)
    |> continue_github_params(fn params -> require_update_fields_if_needed(operation, params) end)
    |> continue_github_params(fn params -> require_body_if_needed(operation, params) end)
  end

  defp continue_github_params({:ok, params}, next_fun), do: next_fun.(params)
  defp continue_github_params(error, _next_fun), do: error

  defp normalize_query(arguments) do
    case Map.get(arguments, "query") || Map.get(arguments, :query) do
      query when is_binary(query) ->
        case String.trim(query) do
          "" -> {:error, :missing_query}
          trimmed -> {:ok, trimmed}
        end

      _ ->
        {:error, :missing_query}
    end
  end

  defp normalize_variables(arguments) do
    case Map.get(arguments, "variables") || Map.get(arguments, :variables) || %{} do
      variables when is_map(variables) -> {:ok, variables}
      _ -> {:error, :invalid_variables}
    end
  end

  defp require_issue_number_if_needed(params, operation)
       when operation in ["get_issue", "list_comments", "create_comment", "update_issue"] do
    case normalize_numeric_string(Map.get(params, "issue_number") || Map.get(params, :issue_number)) do
      {:ok, issue_number} -> {:ok, Map.put(params, :issue_number, issue_number)}
      :error -> {:error, :missing_issue_number}
    end
  end

  defp require_issue_number_if_needed(params, _operation), do: {:ok, params}

  defp require_comment_id_if_needed("update_comment", params) do
    case normalize_numeric_string(Map.get(params, "comment_id") || Map.get(params, :comment_id)) do
      {:ok, comment_id} -> {:ok, Map.put(params, :comment_id, comment_id)}
      :error -> {:error, :missing_comment_id}
    end
  end

  defp require_comment_id_if_needed(_operation, params), do: {:ok, params}

  defp require_update_fields_if_needed("update_issue", params) do
    payload =
      %{}
      |> maybe_put_param(:body, normalize_body(Map.get(params, "body") || Map.get(params, :body)))
      |> maybe_put_param(:state, normalize_state(Map.get(params, "state") || Map.get(params, :state)))
      |> maybe_put_param(:labels, normalize_labels(Map.get(params, "labels") || Map.get(params, :labels)))

    if map_size(payload) == 0 do
      {:error, :missing_update_fields}
    else
      {:ok, Map.merge(params, payload)}
    end
  end

  defp require_update_fields_if_needed(_operation, params), do: {:ok, params}

  defp require_body_if_needed(operation, params) when operation in ["create_comment", "update_comment"] do
    case normalize_body(Map.get(params, "body") || Map.get(params, :body)) do
      nil -> {:error, :missing_comment_body}
      body -> {:ok, Map.put(params, :body, body)}
    end
  end

  defp require_body_if_needed(_operation, params), do: {:ok, params}

  defp maybe_put_param(payload, _key, nil), do: payload
  defp maybe_put_param(payload, _key, []), do: payload
  defp maybe_put_param(payload, key, value), do: Map.put(payload, key, value)

  defp call_github_client(github_client, operation, params) when is_function(github_client, 3) do
    github_client.(operation, compact_github_params(params, :string_keys), [])
  end

  defp call_github_client(github_client, operation, params) when is_function(github_client, 2) do
    github_client.(String.to_atom(operation), compact_github_params(params, :atom_keys))
  end

  defp compact_github_params(params, key_format) do
    Enum.reduce(params, %{}, fn
      {_key, nil}, acc ->
        acc

      {key, value}, acc ->
        Map.put(acc, format_github_param_key(key, key_format), value)
    end)
  end

  defp format_github_param_key(key, :string_keys), do: to_string(key)
  defp format_github_param_key(key, _key_format) when is_atom(key), do: key
  defp format_github_param_key(key, _key_format), do: String.to_atom(to_string(key))

  defp normalize_numeric_string(value) when is_integer(value) and value > 0, do: {:ok, Integer.to_string(value)}

  defp normalize_numeric_string(value) when is_binary(value) do
    trimmed = String.trim(value)
    normalized = String.trim_leading(trimmed, "#")

    if normalized != "" and String.match?(normalized, ~r/^\d+$/) do
      {:ok, normalized}
    else
      :error
    end
  end

  defp normalize_numeric_string(_value), do: :error

  defp normalize_body(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_body(_value), do: nil

  defp normalize_state(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_state(_value), do: nil

  defp normalize_labels(values) when is_list(values) do
    values
    |> Enum.map(fn
      value when is_binary(value) -> String.trim(value)
      value -> to_string(value)
    end)
    |> Enum.reject(&(&1 == ""))
  end

  defp normalize_labels(_values), do: []

  defp tool_response(response) do
    success =
      case response do
        %{"errors" => errors} when is_list(errors) and errors != [] -> false
        %{errors: errors} when is_list(errors) and errors != [] -> false
        _ -> true
      end

    %{
      "success" => success,
      "contentItems" => [
        %{
          "type" => "inputText",
          "text" => encode_payload(response)
        }
      ]
    }
  end

  defp failure_response(payload) do
    %{
      "success" => false,
      "contentItems" => [
        %{
          "type" => "inputText",
          "text" => encode_payload(payload)
        }
      ]
    }
  end

  defp encode_payload(payload) when is_map(payload) or is_list(payload) do
    Jason.encode!(payload, pretty: true)
  end

  defp encode_payload(payload), do: inspect(payload)

  defp tool_error_payload(:missing_query) do
    %{"error" => %{"message" => "`linear_graphql` requires a non-empty `query` string."}}
  end

  defp tool_error_payload(:invalid_arguments) do
    %{
      "error" => %{
        "message" => "`linear_graphql` expects either a GraphQL query string or an object with `query` and optional `variables`."
      }
    }
  end

  defp tool_error_payload(:invalid_variables) do
    %{"error" => %{"message" => "`linear_graphql.variables` must be a JSON object when provided."}}
  end

  defp tool_error_payload(:missing_github_rest_operation) do
    %{"error" => %{"message" => "`github_rest` requires a non-empty `operation`."}}
  end

  defp tool_error_payload(:invalid_github_rest_arguments) do
    %{
      "error" => %{
        "message" => "`github_rest` expects an object with `operation` and operation-specific fields."
      }
    }
  end

  defp tool_error_payload(:missing_issue_number) do
    %{"error" => %{"message" => "`github_rest` requires `issue_number` for this operation."}}
  end

  defp tool_error_payload(:missing_comment_id) do
    %{"error" => %{"message" => "`github_rest` requires `comment_id` for this operation."}}
  end

  defp tool_error_payload(:missing_comment_body) do
    %{"error" => %{"message" => "`github_rest` requires a non-empty `body` for comment operations."}}
  end

  defp tool_error_payload(:missing_update_fields) do
    %{
      "error" => %{
        "message" => "`github_rest.update_issue` requires at least one of `body`, `state`, or `labels`."
      }
    }
  end

  defp tool_error_payload(:missing_github_api_token) do
    %{
      "error" => %{
        "message" => "Symphony is missing GitHub auth. Set `tracker.api_key` in `WORKFLOW.md` or export `GITHUB_TOKEN`."
      }
    }
  end

  defp tool_error_payload({:github_api_status, status}) do
    %{
      "error" => %{
        "message" => "GitHub Issues request failed with HTTP #{status}.",
        "status" => status
      }
    }
  end

  defp tool_error_payload({:github_api_status, status, _context, _body}) do
    tool_error_payload({:github_api_status, status})
  end

  defp tool_error_payload({:github_api_request, reason}) do
    %{
      "error" => %{
        "message" => "GitHub Issues API request failed before receiving a successful response.",
        "reason" => inspect(reason)
      }
    }
  end

  defp tool_error_payload({:invalid_github_issue_identifier, _field, _value}) do
    tool_error_payload(:missing_issue_number)
  end

  defp tool_error_payload(:missing_linear_api_token) do
    %{
      "error" => %{
        "message" => "Symphony is missing Linear auth. Set `linear.api_key` in `WORKFLOW.md` or export `LINEAR_API_KEY`."
      }
    }
  end

  defp tool_error_payload({:linear_api_status, status}) do
    %{
      "error" => %{
        "message" => "Linear GraphQL request failed with HTTP #{status}.",
        "status" => status
      }
    }
  end

  defp tool_error_payload({:linear_api_request, reason}) do
    %{
      "error" => %{
        "message" => "Linear GraphQL request failed before receiving a successful response.",
        "reason" => inspect(reason)
      }
    }
  end

  defp tool_error_payload(reason) do
    %{
      "error" => %{
        "message" => "Dynamic tool execution failed.",
        "reason" => inspect(reason)
      }
    }
  end

  defp supported_tool_names do
    case Config.tracker_kind() do
      "github" -> [@github_rest_tool]
      _ -> [@linear_graphql_tool]
    end
  end
end
