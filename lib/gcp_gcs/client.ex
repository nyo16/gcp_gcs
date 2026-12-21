defmodule GcpGcs.Client do
  @moduledoc false
  # HTTP transport for the Google Cloud Storage JSON API (internal).
  #
  # Wraps Finch and handles URL building, authentication, query/body encoding,
  # JSON decoding, response streaming, retries, and error normalization.
  #
  # Three entry points, sharing one response-interpretation path:
  #
  #   * request/3 — JSON operations; success is any 2xx, returns the decoded body
  #   * exchange/3 — success is any status listed in :expect (e.g. 308 for
  #     resumable uploads); returns status, headers and the decoded body
  #   * stream/5 — streams the response body through a reducer (downloads)
  #
  # `path` is either relative to the API root ("/b/bucket/o", resolved against
  # the JSON or upload API with `api: :json | :upload`) or an absolute URL (a
  # resumable session URI).
  #
  # Retries: idempotent requests (GET and HEAD, or any request marked
  # `idempotent: true`) are retried on 408, 429, 500, 502, 503 and 504
  # responses and on closed, timed-out or refused connections, with
  # exponential backoff and full jitter, honouring Retry-After. Streams are
  # retried only while the reducer has not been called. A 401 to a request
  # that carried a bearer token is retried once with a token other than the
  # rejected one (see GcpGcs.Auth.request_headers/2).

  alias GcpGcs.{Auth, Config, Error}

  @json_content_type "application/json; charset=UTF-8"

  # Options domain modules forward from the caller to the transport.
  @transport_opts [:timeout, :pool_timeout, :request_timeout, :finch, :base_url, :goth, :retry]

  @retry_statuses [408, 429, 500, 502, 503, 504]
  @retry_transport_reasons [:closed, :timeout, :econnrefused]

  # Never buffer an entire error response, even for non-streaming calls.
  @max_error_body 64 * 1024

  @type method :: :get | :post | :put | :patch | :delete | :head
  @type body ::
          nil
          | {:json, term()}
          | {:binary, binary(), String.t()}
          | {:stream, Enumerable.t(), String.t()}
  @type headers :: [{String.t(), String.t()}]

  @doc """
  Performs a request and decodes the response body.

  ## Options
  - `:api` — `:json` (default) or `:upload`; which API root a relative path
    is resolved against
  - `:query` — keyword list or map appended as the query string (`nil`
    values are dropped)
  - `:headers` — extra request headers (list of `{name, value}`)
  - `:body` — request body, see `t:body/0` (default `nil`)
  - `:auth` — set `false` to skip authentication (default `true`)
  - `:idempotent` — `true` allows retrying a non-GET/HEAD request
  - `:timeout` — receive timeout in ms (default `GcpGcs.Config.default_timeout/0`)
  - `:request_timeout` — overall deadline in ms (default: `:timeout`)
  - `:pool_timeout` — max wait in ms for a pooled connection (default
    `GcpGcs.Config.pool_timeout/0`); exceeding it returns
    `{:error, %GcpGcs.Error{code: :resource_exhausted}}`
  - `:finch` — Finch instance name (default `GcpGcs.Config.finch_name/0`)
  - `:base_url` — API host, e.g. `"https://storage.googleapis.com"`
    (default: the configured endpoint); never implies emulator mode
  - `:goth` — Goth instance name for this request
  - `:retry` — `false`, or a keyword list overriding `GcpGcs.Config.retry/0`

  Returns `{:ok, decoded}` on a 2xx response (`%{}` when the body is empty),
  or `{:error, %GcpGcs.Error{}}`.
  """
  @spec request(method(), String.t(), keyword()) :: {:ok, term()} | {:error, Error.t()}
  def request(method, path, opts \\ []) do
    with {:ok, _status, _headers, body} <- exchange(method, path, opts) do
      {:ok, body}
    end
  end

  @doc """
  Performs a request and accepts the statuses listed in `:expect` (default:
  any 2xx) as success.

  Takes the options of `request/3` plus `:expect`. Returns
  `{:ok, status, headers, decoded_body}`; any other status becomes
  `{:error, %GcpGcs.Error{}}`, as do transport and authentication failures.
  """
  @spec exchange(method(), String.t(), keyword()) ::
          {:ok, non_neg_integer(), headers(), term()} | {:error, Error.t()}
  def exchange(method, path, opts \\ []) do
    expect = Keyword.get(opts, :expect)

    case perform(method, path, opts, {:buffer, expect}, []) do
      {:response, status, headers, body} ->
        cond do
          not expected?(status, expect) ->
            response_error(status, body)

          body == "" and Keyword.get(opts, :require_body, false) ->
            {:error, Error.new(:protocol_error, "missing response body")}

          true ->
            {:ok, status, headers, decode_body(body)}
        end

      {:transport_error, reason, _touched?} ->
        {:error, Error.from_transport(reason)}

      {:error, %Error{}} = error ->
        error
    end
  end

  @doc """
  Streams a response body through `reducer`, starting from `acc`.

  `reducer` receives `{:headers, headers}` and `{:data, binary}` chunks and
  returns the new accumulator, `{:cont, acc}`, or `{:halt, acc}` to stop
  reading the body. (A plain accumulator that is itself a `{:cont, _}` or
  `{:halt, _}` tuple is read as that instruction.) On a non-2xx status the
  reducer is not called; up to 64 KiB of the body is collected and returned as
  `{:error, %GcpGcs.Error{}}` instead.

  Takes the options of `request/3` except `:body` and `:request_timeout`.
  Returns `{:ok, {status, headers, acc}}` on success.
  """
  @spec stream(method(), String.t(), keyword(), acc, (term(), acc -> term())) ::
          {:ok, {non_neg_integer(), headers(), acc}} | {:error, Error.t()}
        when acc: term()
  def stream(method, path, opts, acc, reducer) when is_function(reducer, 2) do
    case perform(method, path, opts, {:stream, opts[:range], reducer}, acc) do
      {:response, status, headers, user_acc} when status in 200..299 ->
        {:ok, {status, headers, user_acc}}

      {:response, status, _headers, body} ->
        response_error(status, body)

      {:transport_error, reason, _touched?} ->
        {:error, Error.from_transport(reason)}

      {:error, %Error{}} = error ->
        error
    end
  end

  # Encode once. Only authentication can change between attempts. The
  # buffered path uses the same bounded error reader as streamed downloads.
  defp perform(method, path, opts, mode, acc) do
    finch = finch(opts)
    {body, headers} = encode_body(opts[:body])
    headers = headers ++ Keyword.get(opts, :headers, [])
    {build_opts, timeouts} = transport(mode, body, finch, opts)
    request = Finch.build(method, url(path, opts), headers, body, build_opts)
    init = {:status, nil, [], acc}
    step = &stream_step(&1, &2, mode)

    with_retries(method, opts, fn stale_token ->
      with {:ok, auth} <- auth_headers(opts, stale_token) do
        request
        |> authenticate(auth)
        |> checkout_safe(&Finch.stream_while(&1, finch, init, step, timeouts))
        |> stream_outcome()
        |> tag_unauthorized(auth)
      end
    end)
  end

  defp authenticate(request, []), do: request
  defp authenticate(request, headers), do: %{request | headers: headers ++ request.headers}

  # Finch HTTP/2 sends response data to the caller's mailbox without
  # backpressure, and uploads can block waiting for a flow-control window.
  defp transport({:stream, _, _}, _, _, opts), do: {[], stream_opts(opts)}

  defp transport({:buffer, _}, nil, finch, opts),
    do: {Config.metadata_options(finch), request_opts(opts)}

  defp transport({:buffer, _}, _, _, opts), do: {[], request_opts(opts)}

  defp stream_outcome({:ok, {:stream, status, headers, acc}}),
    do: {:response, status, headers, acc}

  defp stream_outcome({:ok, {:buffer, status, headers, body}}),
    do: {:response, status, headers, IO.iodata_to_binary(body)}

  # Keep partial error bodies as iodata until retries are exhausted.
  defp stream_outcome({:ok, {:error, status, headers, {body, _size}}}),
    do: {:response, status, headers, body}

  defp stream_outcome({:ok, {:range, status, headers, {acc, 0}}}),
    do: {:response, status, headers, acc}

  defp stream_outcome({:ok, {:range, _, _, _}}), do: range_error()
  defp stream_outcome({:ok, :invalid_range}), do: range_error()

  defp stream_outcome({:error, %Error{}} = error), do: error

  defp stream_outcome({:error, reason, {phase, _, _, _}}),
    do: {:transport_error, reason, phase in [:stream, :range]}

  # A 401 to a request that carried a bearer token: retry_loop/4 retries once,
  # telling the auth layer which token was rejected.
  defp tag_unauthorized({:response, 401, _headers, _payload} = outcome, auth_headers) do
    case List.keyfind(auth_headers, "authorization", 0) do
      {_, sent_token} -> {:unauthorized, sent_token, outcome}
      nil -> outcome
    end
  end

  defp tag_unauthorized(outcome, _auth_headers), do: outcome

  @doc false
  # The caller options that domain modules forward to the transport.
  @spec transport_opts(keyword()) :: keyword()
  def transport_opts(opts), do: Keyword.take(opts, @transport_opts)

  @doc false
  # The transport option names every public function accepts.
  @spec transport_keys() :: [atom()]
  def transport_keys, do: @transport_opts

  @doc false
  @spec object_path(String.t(), String.t()) :: String.t()
  def object_path(bucket, object), do: "/b/#{bucket}/o/#{encode_object(object)}"

  @doc false
  # Base URL of the API host for this call.
  @spec base_url(keyword()) :: String.t()
  def base_url(opts), do: Keyword.get(opts, :base_url) || Config.base_url()

  @doc """
  Percent-encodes an object name for use in a URL path (encodes `/` as `%2F`).
  """
  @spec encode_object(String.t()) :: String.t()
  def encode_object(name) when is_binary(name) do
    URI.encode(name, &URI.char_unreserved?/1)
  end

  # Retries --------------------------------------------------------------------

  # `attempt` takes the bearer token the previous attempt was rejected with
  # (nil otherwise) and returns an outcome: {:response, status, headers,
  # payload}, {:unauthorized, sent_token, response_outcome},
  # {:transport_error, reason, reducer_touched?} or {:error, %Error{}}.
  #
  # `auth` is `:fresh`, `{:stale, token}` (the attempt right after a 401) or
  # `:reauthed` (later attempts: the token was already replaced once).
  defp with_retries(method, opts, attempt) do
    retry_loop(attempt, retry_policy(method, opts), 1, :fresh)
  end

  defp retry_loop(attempt, policy, n, auth) do
    case attempt.(stale_token(auth)) do
      {:unauthorized, sent_token, outcome} ->
        # The token may have been revoked or rotated: retry once with
        # another one. A second 401 is final.
        if auth == :fresh,
          do: retry_loop(attempt, policy, n, {:stale, sent_token}),
          else: outcome

      outcome ->
        if retryable?(outcome) and policy != nil and n < policy[:max_attempts] do
          Process.sleep(delay(outcome, policy, n))
          retry_loop(attempt, policy, n + 1, after_attempt(auth))
        else
          outcome
        end
    end
  end

  defp stale_token({:stale, token}), do: token
  defp stale_token(_auth), do: nil

  defp after_attempt(:fresh), do: :fresh
  defp after_attempt(_auth), do: :reauthed

  defp retry_policy(method, opts) do
    if method in [:get, :head] or Keyword.get(opts, :idempotent) == true,
      do: retry_policy(opts),
      else: nil
  end

  @doc false
  # The retry settings for a call (`nil` when retries are disabled), for
  # callers that retry at a higher level (resumable uploads).
  @spec retry_policy(keyword()) :: keyword() | nil
  def retry_policy(opts) do
    case Keyword.get(opts, :retry) do
      false -> nil
      overrides when is_list(overrides) -> Keyword.merge(Config.retry(), overrides)
      _ -> Config.retry()
    end
  end

  @doc false
  # Whether a returned error is transient by the same rules as request retries.
  @spec retryable_error?(Error.t()) :: boolean()
  def retryable_error?(%Error{status: status}) when status in @retry_statuses, do: true

  def retryable_error?(%Error{code: :connection_error, details: %{reason: reason}}),
    do: reason in @retry_transport_reasons

  def retryable_error?(%Error{}), do: false

  @doc false
  # Sleeps the backoff before attempt `n + 1`.
  @spec backoff(keyword(), pos_integer()) :: :ok
  def backoff(policy, n), do: Process.sleep(jitter(policy, n))

  defp retryable?({:response, status, _headers, _payload}), do: status in @retry_statuses

  defp retryable?({:transport_error, %{reason: reason}, false}),
    do: reason in @retry_transport_reasons

  defp retryable?(_outcome), do: false

  # Full jitter: uniform in [0, min(max_delay, base_delay * 2^(n-1))].
  defp delay({:response, _status, headers, _payload}, policy, n) do
    case retry_after_ms(headers) do
      nil -> jitter(policy, n)
      ms -> min(ms, policy[:max_delay])
    end
  end

  defp delay(_outcome, policy, n), do: jitter(policy, n)

  defp jitter(policy, n) do
    # Delays fit a 32-bit timer; larger exponents cannot increase the cap.
    cap = min(policy[:max_delay], policy[:base_delay] * Integer.pow(2, min(n - 1, 32)))
    if cap > 0, do: :rand.uniform(cap + 1) - 1, else: 0
  end

  defp retry_after_ms(headers) do
    with {_, value} <- List.keyfind(headers, "retry-after", 0),
         <<first, _::binary>> = digits when first in ?0..?9 and byte_size(digits) <= 10 <-
           String.trim(value),
         {seconds, ""} <- Integer.parse(digits) do
      seconds * 1000
    else
      _ -> nil
    end
  end

  # Transport options ----------------------------------------------------------

  defp finch(opts), do: Keyword.get(opts, :finch) || Config.finch_name()

  # `|| default` (not Keyword.get/3 default) so an explicit `timeout: nil`
  # from callers still resolves to the default rather than reaching Finch.
  defp stream_opts(opts) do
    [
      receive_timeout: Keyword.get(opts, :timeout) || Config.default_timeout(),
      pool_timeout: Keyword.get(opts, :pool_timeout) || Config.pool_timeout()
    ]
  end

  defp request_opts(opts) do
    stream_opts = stream_opts(opts)

    Keyword.put(
      stream_opts,
      :request_timeout,
      Keyword.get(opts, :request_timeout) || stream_opts[:receive_timeout]
    )
  end

  # Finch *raises* when no pooled connection frees up within `:pool_timeout`:
  # its HTTP/1 pool turns NimblePool's checkout exit into a plain RuntimeError
  # with this message (`Finch.HTTP1.Pool.request/6`). Only that
  # error becomes a tuple; anything else is a bug and keeps propagating.
  @checkout_timeout_message "Finch was unable to provide a connection within the timeout"

  defp checkout_safe(request, fun) do
    fun.(request)
  rescue
    e in RuntimeError ->
      if String.starts_with?(e.message, @checkout_timeout_message) do
        {:error,
         Error.new(
           :resource_exhausted,
           "no pooled connection became available within the pool timeout",
           :pool_timeout
         )}
      else
        reraise e, __STACKTRACE__
      end
  end

  # Streaming internals --------------------------------------------------------

  # Decide how to consume the body only after the final status and headers
  # arrive. Only the streaming phases have called an external reducer.
  defp stream_step({:status, status}, {:status, _, _, acc}, _mode),
    do: {:cont, {:status, status, [], acc}}

  defp stream_step({:headers, _}, {:status, status, _, _} = state, _) when status in 100..199,
    do: {:cont, state}

  defp stream_step({:headers, headers}, {:status, status, _, _}, {:buffer, expect}) do
    if expected?(status, expect),
      do: {:cont, {:buffer, status, headers, []}},
      else: error_body(status, headers)
  end

  defp stream_step({:headers, headers}, {:status, status, _, acc}, {:stream, range, reducer})
       when status in 200..299 do
    case stream_length(status, headers, range) do
      :error -> {:halt, :invalid_range}
      length -> reduce(reducer, {:headers, headers}, acc, status, headers, length)
    end
  end

  defp stream_step({:headers, headers}, {:status, status, _, _}, _),
    do: error_body(status, headers)

  defp stream_step({:data, data}, {:buffer, status, headers, body}, _),
    do: {:cont, {:buffer, status, headers, append(body, data)}}

  defp stream_step({:data, data}, {:error, status, headers, {body, size}}, _) do
    room = @max_error_body - size

    if byte_size(data) >= room do
      body = append(body, binary_part(data, 0, room))
      {:halt, {:error, status, headers, {body, @max_error_body}}}
    else
      {:cont, {:error, status, headers, {append(body, data), size + byte_size(data)}}}
    end
  end

  defp stream_step({:data, data}, {:stream, status, headers, acc}, {:stream, _, reducer}),
    do: reduce(reducer, {:data, data}, acc, status, headers, :all)

  defp stream_step({:data, data}, {:range, status, headers, {acc, left}}, {:stream, _, reducer}) do
    if byte_size(data) <= left,
      do: reduce(reducer, {:data, data}, acc, status, headers, left - byte_size(data)),
      else: {:halt, :invalid_range}
  end

  defp stream_step({:trailers, _}, state, _), do: {:cont, state}

  defp error_body(status, headers), do: {:cont, {:error, status, headers, {[], 0}}}

  defp append([], data), do: data
  defp append(body, data), do: [body | data]

  defp reduce(reducer, event, acc, status, headers, length) do
    case reducer.(event, acc) do
      {:halt, acc} -> {:halt, {:stream, status, headers, acc}}
      {:cont, acc} -> continue(status, headers, acc, length)
      acc -> continue(status, headers, acc, length)
    end
  end

  defp continue(status, headers, acc, :all), do: {:cont, {:stream, status, headers, acc}}
  defp continue(status, headers, acc, left), do: {:cont, {:range, status, headers, {acc, left}}}

  @content_range ~r/\Abytes ([0-9]{1,20})-([0-9]{1,20})\/([0-9]{1,20}|\*)\z/i

  defp stream_length(206, headers, {first, last}) do
    with {_, value} <- List.keyfind(headers, "content-range", 0),
         [start, stop, total] <- Regex.run(@content_range, value, capture: :all_but_first),
         ^first <- String.to_integer(start),
         actual when actual >= first <- String.to_integer(stop),
         true <- matches_end?(actual, last, total),
         length = actual - first + 1,
         true <- valid_length?(headers, length) do
      length
    else
      _ -> :error
    end
  end

  defp stream_length(206, _, nil), do: :error
  defp stream_length(_, _, nil), do: :all
  defp stream_length(_, _, _range), do: :error

  defp matches_end?(actual, last, "*"), do: last == nil or actual == last

  defp matches_end?(actual, last, total) do
    final = String.to_integer(total) - 1
    actual == min(last || final, final)
  end

  defp valid_length?(headers, length) do
    case List.keyfind(headers, "content-length", 0) do
      nil -> true
      {_, value} -> Integer.parse(value) == {length, ""}
    end
  end

  defp range_error, do: {:error, Error.new(:protocol_error, "invalid partial content response")}

  # Request building -----------------------------------------------------------

  defp url("/" <> _ = path, opts) do
    root =
      case Keyword.get(opts, :api, :json) do
        :json -> base_url(opts) <> "/storage/v1"
        :upload -> base_url(opts) <> "/upload/storage/v1"
      end

    append_query(root <> path, Keyword.get(opts, :query))
  end

  defp url(absolute, opts), do: append_query(absolute, Keyword.get(opts, :query))

  defp auth_headers(opts, stale_token) do
    if Keyword.get(opts, :auth, true) do
      Auth.request_headers(opts, stale_token)
    else
      {:ok, []}
    end
  end

  defp encode_body(nil), do: {nil, []}

  defp encode_body({:json, term}) do
    {JSON.encode!(term), [{"content-type", @json_content_type}]}
  end

  defp encode_body({:binary, data, content_type}) when is_binary(data) do
    {data, [{"content-type", content_type}]}
  end

  defp encode_body({:stream, enum, content_type}) do
    {{:stream, enum}, [{"content-type", content_type}]}
  end

  defp append_query(url, nil), do: url
  defp append_query(url, []), do: url
  defp append_query(url, query) when is_map(query), do: append_query(url, Map.to_list(query))

  defp append_query(url, query) when is_list(query) do
    encoded =
      query
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Enum.map(fn {k, v} -> {k, to_string(v)} end)
      |> URI.encode_query()

    case encoded do
      "" -> url
      qs -> url <> "?" <> qs
    end
  end

  # Response interpretation ----------------------------------------------------

  defp response_error(status, body) do
    {:error, Error.from_response(status, decode_body(IO.iodata_to_binary(body)))}
  end

  defp expected?(status, nil), do: status in 200..299
  defp expected?(status, expect), do: status in expect

  # An empty body decodes to `%{}`; a non-JSON body is returned as-is.
  defp decode_body(""), do: %{}

  defp decode_body(body) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _} -> body
    end
  end
end
