defmodule GcpGcs.Result do
  @moduledoc false
  # Shared helpers for shaping `GcpGcs.Client` results. Keeps response handling
  # consistent across `GcpGcs.Bucket` and `GcpGcs.Object`.

  alias GcpGcs.Error

  @type t :: {:ok, term()} | {:error, Error.t()}

  @type bucket_page :: GcpGcs.bucket_page()
  @type object_page :: GcpGcs.object_page()

  @doc "Discards a successful body, returning `:ok`. Passes errors through."
  @spec as_ok(t()) :: :ok | {:error, Error.t()}
  def as_ok({:ok, _}), do: :ok
  def as_ok({:error, %Error{}} = error), do: error

  @doc """
  Shapes a paginated list response: `%{items: [...], next_page_token: token}`,
  plus `prefixes: [...]` for object listings. Missing keys default to `[]` /
  `nil`.
  """
  @spec list(t(), :buckets, String.t() | nil) :: {:ok, bucket_page()} | {:error, Error.t()}
  @spec list(t(), :objects, String.t() | nil) :: {:ok, object_page()} | {:error, Error.t()}
  def list(result, kind, current \\ nil)

  def list({:ok, body}, kind, current) when is_map(body) do
    items = Map.get(body, "items", [])
    prefixes = Map.get(body, "prefixes", [])
    next = Map.get(body, "nextPageToken")

    with true <- is_list(items) and Enum.all?(items, &is_map/1),
         true <- kind == :buckets or (is_list(prefixes) and Enum.all?(prefixes, &is_binary/1)),
         true <- not Map.has_key?(body, "nextPageToken") or valid_token?(next, current) do
      page = %{items: items, next_page_token: next}
      if kind == :objects, do: {:ok, Map.put(page, :prefixes, prefixes)}, else: {:ok, page}
    else
      false -> invalid_page(body)
    end
  end

  def list({:ok, body}, _, _), do: invalid_page(body)
  def list({:error, %Error{}} = error, _, _), do: error

  defp invalid_page(body), do: {:error, Error.new(:protocol_error, "invalid list response", body)}

  @spec validate_page_token(term()) :: :ok | {:error, Error.t()}
  def validate_page_token(nil), do: :ok

  def validate_page_token(token) do
    if valid_token?(token, nil),
      do: :ok,
      else: {:error, Error.new(:validation_error, ":page_token must be a non-empty string")}
  end

  defp valid_token?(token, current),
    do: is_binary(token) and token != "" and token != current and String.valid?(token)

  # Brent's cycle detector: compare against one checkpoint, doubling the
  # interval between checkpoints. No token history or limit on page count.
  @type cycle :: {String.t(), pos_integer(), pos_integer()} | nil
  @spec advance_token(term(), String.t() | nil, cycle()) :: {:ok, cycle()} | {:error, Error.t()}
  def advance_token(next, current, cycle) do
    if valid_token?(next, current) do
      checkpoint(next, cycle || {current, 2, 2})
    else
      {:error, Error.new(:protocol_error, "invalid or repeated continuation token")}
    end
  end

  defp checkpoint(next, {nil, _, _}), do: {:ok, {next, 2, 2}}

  defp checkpoint(token, {token, _, _}),
    do: {:error, Error.new(:protocol_error, "cyclic continuation token")}

  defp checkpoint(next, {_, span, 1}), do: {:ok, {next, span * 2, span * 2}}
  defp checkpoint(_, {token, span, remaining}), do: {:ok, {token, span, remaining - 1}}

  @doc """
  A lazy stream of list items, fetching a page with `fetch.(page_token)` only
  when needed, starting from `first_token` (`nil` for the first page). Raises
  the `GcpGcs.Error` of a failed page.
  """
  @spec stream_pages(String.t() | nil, (String.t() | nil -> {:ok, map()} | {:error, Error.t()})) ::
          Enumerable.t()
  def stream_pages(first_token, fetch) do
    Stream.resource(
      fn -> {first_token, nil} end,
      fn
        :done -> {:halt, :done}
        {token, cycle} -> next_page(fetch.(token), token, cycle)
      end,
      fn _ -> :ok end
    )
  end

  defp next_page({:ok, %{items: items, next_page_token: nil}}, _, _), do: {items, :done}

  defp next_page({:ok, %{items: items, next_page_token: next}}, token, cycle) do
    case advance_token(next, token, cycle) do
      {:ok, cycle} -> {items, {next, cycle}}
      {:error, error} -> raise error
    end
  end

  defp next_page({:error, %Error{} = error}, _, _), do: raise(error)
end
