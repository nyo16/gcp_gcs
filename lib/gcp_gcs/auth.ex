defmodule GcpGcs.Auth do
  @moduledoc """
  Authentication for Google Cloud Storage.

  Retrieves OAuth2 access tokens using, in order of preference:

  1. **Goth** — a per-call `:goth` option, or `config :gcp_gcs, :goth, MyApp.Goth`.
     Goth caches and refreshes its own tokens.
  2. **gcloud CLI** — `gcloud auth application-default print-access-token`,
     meant for development. Tokens are cached until shortly before their real
     expiry and refreshed once even under concurrent demand; failures are
     cached for 5 seconds. Disable with `config :gcp_gcs, :gcloud_fallback, false`;
     point at a specific binary with `config :gcp_gcs, :gcloud_path, "..."`.
  3. Returns a structured `GcpGcs.Error` if no credentials are available

  When an emulator is configured (see `GcpGcs.Config`), authentication is
  skipped entirely and requests are sent without an `authorization` header.
  A per-call `:base_url` keeps authentication on.

  A `401` response to an authenticated request is retried once with a fresh
  token. With the gcloud fallback only the token that was rejected is
  replaced (a newer one fetched meanwhile is kept); Goth tokens are left to
  Goth.

  ## Using Goth

  Goth is an optional dependency: add `{:goth, "~> 1.4"}` to your deps to use
  it. Without it the gcloud CLI is used.

      children = [
        {Goth, name: MyApp.Goth, source: {:service_account, credentials,
          scopes: ["https://www.googleapis.com/auth/devstorage.read_write"]}}
      ]

      config :gcp_gcs, :goth, MyApp.Goth
  """

  # Goth is an optional dependency; calls are guarded by Code.ensure_loaded?/1.
  @compile {:no_warn_undefined, Goth}

  require Logger

  alias GcpGcs.Auth.Cache
  alias GcpGcs.{Config, Error, Telemetry}

  # Used when gcloud doesn't report an expiry (access tokens last ~60 min).
  @default_ttl_ms 50 * 60 * 1000
  # Stop using a token this long before it expires.
  @expiry_margin_ms 60_000

  @doc """
  Clears the cached access token, forcing a refresh on the next request.

  Useful after rotating credentials.
  """
  @spec clear_cache() :: :ok
  def clear_cache, do: Cache.clear()

  @doc false
  # The headers that authenticate a request: `{:ok, []}` in emulator mode
  # (unless a per-call `:base_url` is set), otherwise the bearer token for
  # `opts[:goth]` or the configured source. `stale` is a bearer value the
  # server rejected with a 401; the gcloud cache won't return it again.
  @spec request_headers(keyword(), String.t() | nil) ::
          {:ok, [{String.t(), String.t()}]} | {:error, Error.t()}
  def request_headers(opts \\ [], stale \\ nil) do
    if is_nil(opts[:base_url]) and Config.emulator?() do
      {:ok, []}
    else
      case get_token(opts, stale) do
        {:ok, token} -> {:ok, [{"authorization", token}]}
        {:error, _} = error -> error
      end
    end
  end

  @doc false
  # A bearer token string (`"Bearer <token>"`) for `opts[:goth]` or the
  # configured source; see request_headers/2 for `stale`. Goth caches and
  # refreshes its own tokens (and reports refreshes in its own telemetry), so
  # `stale` and the `[:gcp_gcs, :auth]` span only apply to gcloud fetches.
  @spec get_token(keyword(), String.t() | nil) :: {:ok, String.t()} | {:error, Error.t()}
  def get_token(opts \\ [], stale \\ nil) do
    case opts[:goth] || Application.get_env(:gcp_gcs, :goth) do
      nil -> gcloud_token(stale)
      goth -> get_token_from_goth(goth)
    end
  end

  @doc false
  # Cache TTL for a token expiring at `expires` (`DateTime`, or integer Unix
  # seconds): until 60 s before expiry, never negative; 50 minutes when the
  # expiry is unknown.
  @spec expiry_ttl_ms(DateTime.t() | integer() | nil) :: non_neg_integer()
  def expiry_ttl_ms(nil), do: @default_ttl_ms

  def expiry_ttl_ms(expires) when is_integer(expires),
    do: expires |> DateTime.from_unix!() |> expiry_ttl_ms()

  def expiry_ttl_ms(%DateTime{} = expires) do
    max(DateTime.diff(expires, DateTime.utc_now(), :millisecond) - @expiry_margin_ms, 0)
  end

  # Goth ----------------------------------------------------------------------

  defp get_token_from_goth(goth_name) do
    if Code.ensure_loaded?(Goth) do
      goth_name |> Goth.fetch() |> handle_goth_result()
    else
      Logger.error("GcpGcs: :goth configured but Goth module not loaded")

      {:error,
       Error.new(
         :unauthenticated,
         "Goth configured but not loaded; add :goth to your deps or remove the :gcp_gcs :goth config"
       )}
    end
  rescue
    e ->
      Logger.error("GcpGcs: Goth.fetch raised: #{inspect(e.__struct__)}")
      {:error, Error.new(:unauthenticated, "Goth authentication crashed", e)}
  catch
    kind, reason ->
      Logger.error("GcpGcs: Goth.fetch exited: #{kind}")
      {:error, Error.new(:unauthenticated, "Goth authentication crashed", {kind, reason})}
  end

  defp handle_goth_result({:ok, %{token: token, type: type}})
       when is_binary(token) and is_binary(type) do
    {:ok, "#{type} #{token}"}
  end

  defp handle_goth_result({:error, reason}) do
    # Goth was explicitly configured — surface the failure rather than silently
    # falling back to the gcloud CLI.
    Logger.warning("GcpGcs: Goth.fetch failed")
    {:error, Error.new(:unauthenticated, "Goth authentication failed", reason)}
  end

  # gcloud --------------------------------------------------------------------

  defp gcloud_token(stale) do
    if Config.gcloud_fallback?() do
      Cache.fetch(fn -> Telemetry.auth_span(%{source: :gcloud}, &fetch_from_gcloud/0) end, stale)
    else
      {:error,
       Error.new(
         :unauthenticated,
         "no credentials: configure :goth (the gcloud fallback is disabled)"
       )}
    end
  end

  # Both streams can contain credentials. Bound them together and never log
  # them. Older gcloud versions ignore the JSON projection and print a bare
  # RFC 6750 bearer token, possibly surrounded by warnings.
  @gcloud_args [
    "auth",
    "application-default",
    "print-access-token",
    "--format=json(token,expiry.datetime)"
  ]
  @token_line ~r/\A[A-Za-z0-9._~+\/-]+=*\z/
  @max_token_bytes 4096
  @max_frame_bytes 64 * 1024 + 4

  # Returns {:ok, bearer, ttl_ms} | {:error, error} for GcpGcs.Auth.Cache.
  defp fetch_from_gcloud do
    timeout = Config.gcloud_timeout()

    case run_gcloud(Config.gcloud_path(), @gcloud_args, timeout) do
      {:ok, output, 0} ->
        case parse_gcloud_output(output) do
          {:ok, token, ttl_ms} ->
            {:ok, "Bearer " <> token, ttl_ms}

          :error ->
            malformed_output()
        end

      {:ok, _output, exit_code} ->
        Logger.error("GcpGcs: gcloud CLI auth failed (exit #{exit_code})")

        {:error,
         Error.new(
           :unauthenticated,
           "gcloud CLI auth failed (exit #{exit_code})",
           {:gcloud_exit, exit_code}
         )}

      :malformed ->
        malformed_output()

      :output_too_large ->
        Logger.error("GcpGcs: gcloud output exceeded the size limit; killed")

        {:error,
         Error.new(
           :unauthenticated,
           "gcloud output exceeded the size limit",
           :gcloud_output_too_large
         )}

      :timeout ->
        Logger.error("GcpGcs: gcloud CLI did not finish within #{timeout} ms; killed")

        {:error,
         Error.new(
           :unauthenticated,
           "gcloud CLI did not finish within #{timeout} ms",
           :gcloud_timeout
         )}
    end
  rescue
    # Port.open/2 raises ErlangError (e.g. `:enoent`) when gcloud can't be run.
    e in ErlangError ->
      Logger.error("GcpGcs: auth unavailable: gcloud could not be run")
      {:error, Error.new(:unauthenticated, "no authentication available", e)}
  end

  defp malformed_output do
    Logger.error("GcpGcs: gcloud returned malformed output")
    {:error, Error.new(:unauthenticated, "gcloud returned malformed output")}
  end

  # A port pushes data even when its owner isn't scheduled. Limit the pipe
  # upstream of the BEAM, including a four-byte trailer for gcloud's exit
  # status (the pipeline's status would be head's). One extra byte signals
  # overflow. Only positional arguments, never shell source, come from config.
  #
  # After EOF keep the group leader alive until we close stdin. Otherwise a
  # fast writer could exit on SIGPIPE before we can kill its remaining children.
  @gcloud_runner """
  { "$@" 2>&1; printf '\\000%03d' "$?"; } | /usr/bin/head -c #{@max_frame_bytes + 1}
  exec 1>&- 2>&-
  read -r _
  """

  defp run_gcloud(path, args, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    argv = ["-c", @gcloud_runner, "gcloud", executable(path) | args]

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [:binary, :eof, :stderr_to_stdout, args: argv])

    case collect_gcloud(port, [], @max_frame_bytes, deadline) do
      {:ok, output} ->
        close_port(port)
        split_status(output)

      {:shutdown, reason} ->
        kill_gcloud(port)
        exit(reason)

      error ->
        kill_gcloud(port)
        error
    end
  end

  defp split_status(data) do
    size = byte_size(data) - 4

    with <<output::binary-size(^size), 0, code::binary-size(3)>> <- data,
         {status, ""} <- Integer.parse(code) do
      {:ok, output, status}
    else
      _ -> :malformed
    end
  end

  # A bare name is looked up on PATH only, like System.cmd/3 (never in the
  # working directory); a path is used as given.
  defp executable(path) do
    cond do
      String.contains?(path, "/") -> path
      found = System.find_executable(path) -> found
      true -> :erlang.error(:enoent)
    end
  end

  defp collect_gcloud(port, output, budget, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    # `after 0` alone would still accept queued output past the deadline.
    if remaining <= 0 do
      :timeout
    else
      receive do
        {^port, {:data, data}} when byte_size(data) <= budget ->
          collect_gcloud(port, [output, data], budget - byte_size(data), deadline)

        {^port, {:data, _}} ->
          :output_too_large

        {^port, :eof} ->
          {:ok, IO.iodata_to_binary(output)}

        {:EXIT, pid, reason} when is_pid(pid) ->
          {:shutdown, reason}
      after
        remaining -> :timeout
      end
    end
  end

  # Port programs lead their own process group, so killing the group also
  # stops processes gcloud started. The shell's builtin `kill` is used, so no
  # `kill` executable is needed; the pid is passed as an argument.
  @kill_group "kill -9 -- -$1 2>/dev/null || kill -9 -$1 2>/dev/null || kill -9 $1 2>/dev/null"

  defp kill_gcloud(port) do
    with {:os_pid, os_pid} <- Port.info(port, :os_pid) do
      System.cmd("/bin/sh", ["-c", @kill_group, "kill_gcloud", Integer.to_string(os_pid)])
    end
  rescue
    ErlangError -> :ok
  after
    close_port(port)
  end

  defp close_port(port) do
    Port.close(port)
  rescue
    # The port closed on its own meanwhile.
    ArgumentError -> :ok
  end

  # Never reinterpret a malformed JSON response (or one of its lines) as
  # a bare token. Warnings may precede either form.
  defp parse_gcloud_output(output) do
    case Regex.run(~r/^[ \t]*([\[{].*)/ms, output, capture: :all_but_first) do
      [json] -> parse_gcloud_json(json)
      nil -> extract_token_line(output)
    end
  end

  # `{"expiry": {"datetime": "2026-10-21 01:04:18.861013"}, "token": "..."}`,
  # possibly surrounded by warning lines; the datetime is UTC.
  defp parse_gcloud_json(output) do
    with [json] <- Regex.run(~r/\A\{.*\}[ \t]*\r?$/ms, output),
         {:ok, %{"token" => token} = decoded} <- JSON.decode(json),
         true <- valid_token?(token) do
      {:ok, token, expiry_ttl_ms(gcloud_expiry(decoded))}
    else
      _ -> :error
    end
  end

  defp gcloud_expiry(%{"expiry" => %{"datetime" => datetime}}) when is_binary(datetime) do
    case NaiveDateTime.from_iso8601(datetime) do
      {:ok, naive} -> DateTime.from_naive!(naive, "Etc/UTC")
      {:error, _} -> nil
    end
  end

  defp gcloud_expiry(_), do: nil

  # Exclude JSON scalars such as `null`, even though they fit the token grammar.
  defp extract_token_line(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.reverse()
    |> Enum.find_value(:error, fn line ->
      token = String.trim(line)

      if valid_token?(token) and match?({:error, _}, JSON.decode(token)) do
        {:ok, token, @default_ttl_ms}
      end
    end)
  end

  defp valid_token?(token) when is_binary(token),
    do: byte_size(token) < @max_token_bytes and Regex.match?(@token_line, token)

  defp valid_token?(_), do: false
end
