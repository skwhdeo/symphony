defmodule SymphonyElixir.CommandRunner do
  @moduledoc """
  Resolves a suitable shell for workspace hooks and Codex app-server launches.
  """

  @type shell_spec :: %{executable: String.t(), args: [String.t()]}

  @windows_shells [
    {"pwsh", ["-NoLogo", "-NoProfile", "-Command"]},
    {"pwsh.exe", ["-NoLogo", "-NoProfile", "-Command"]},
    {"powershell", ["-NoLogo", "-NoProfile", "-Command"]},
    {"powershell.exe", ["-NoLogo", "-NoProfile", "-Command"]}
  ]
  @posix_shells [
    {"bash", ["-lc"]},
    {"sh", ["-lc"]}
  ]

  @spec shell_spec(keyword()) :: {:ok, shell_spec()} | {:error, :shell_not_found}
  def shell_spec(opts \\ []) do
    os_type = Keyword.get(opts, :os_type, :os.type())
    find_executable = Keyword.get(opts, :find_executable, &System.find_executable/1)

    os_type
    |> shell_candidates()
    |> find_shell(find_executable)
  end

  @spec system_cmd(String.t(), keyword()) ::
          {:ok, {String.t(), non_neg_integer()}} | {:error, :shell_not_found}
  def system_cmd(command, opts \\ []) when is_binary(command) do
    with {:ok, %{executable: executable, args: args}} <- shell_spec(opts) do
      cmd_opts =
        [stderr_to_stdout: true]
        |> maybe_put_cd(Keyword.get(opts, :cd))

      {:ok, System.cmd(executable, args ++ [command], cmd_opts)}
    end
  end

  @spec open_port(String.t(), keyword()) :: {:ok, port()} | {:error, :shell_not_found}
  def open_port(command, opts \\ []) when is_binary(command) do
    with {:ok, %{executable: executable, args: args}} <- shell_spec(opts) do
      line_bytes = Keyword.fetch!(opts, :line)
      cd = Keyword.fetch!(opts, :cd)

      port =
        Port.open(
          {:spawn_executable, String.to_charlist(executable)},
          [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            args: Enum.map(args ++ [command], &String.to_charlist/1),
            cd: String.to_charlist(cd),
            line: line_bytes
          ]
        )

      {:ok, port}
    end
  end

  defp shell_candidates({:win32, _}), do: @windows_shells
  defp shell_candidates(_), do: @posix_shells

  defp find_shell(candidates, find_executable) do
    Enum.find_value(candidates, {:error, :shell_not_found}, fn {command, args} ->
      case find_executable.(command) do
        path when is_binary(path) ->
          {:ok, %{executable: path, args: args}}

        _ ->
          false
      end
    end)
  end

  defp maybe_put_cd(opts, nil), do: opts
  defp maybe_put_cd(opts, cd), do: Keyword.put(opts, :cd, cd)
end
