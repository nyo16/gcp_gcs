defmodule GcpGcs.Download do
  @moduledoc """
  Downloads object contents from Google Cloud Storage.

  All downloads use the JSON API media endpoint (`?alt=media`). `download/3`
  buffers the whole object in memory; `download_to_file/4` and `stream/5` stream
  the body in chunks for constant-memory transfers of large objects.

  Every function also accepts the transport options `:timeout`,
  `:pool_timeout`, `:retry`, `:finch`, `:goth` and `:base_url` (see
  `GcpGcs.Config`). Unknown options return
  `{:error, %GcpGcs.Error{code: :validation_error}}`.

  Exposed through the top-level `GcpGcs` module.
  """

  alias GcpGcs.{Client, Error, Telemetry, Validation}

  @opts [:generation, :range]
  @batch_bytes 1_048_576

  @doc """
  Downloads an object and returns its full contents as a binary.

  The body is buffered and then flattened into that one binary, so peak
  memory is about twice the object size. For large objects use
  `download_to_file/4` or `stream/5` (`GcpGcs.download_stream/5`), which use
  constant memory.

  ## Options
  - `:generation` — a specific object generation
  - `:range` — only these bytes: `first..last` or `{first, last}` (inclusive,
    0-based; `{first, nil}` reads to the end). Sent as `Range: bytes=first-last`;
    the server must return `206 Partial Content` with a matching `Content-Range`.
    An ignored or mismatched range returns `:protocol_error` before any body
    bytes reach the caller.
  """
  @spec download(String.t(), String.t(), keyword()) :: {:ok, binary()} | {:error, Error.t()}
  def download(bucket, object, opts \\ []) do
    Telemetry.span(:download, %{bucket: bucket, object: object}, fn ->
      reducer = fn
        {:data, chunk}, acc -> [acc, chunk]
        _other, acc -> acc
      end

      with {:ok, request} <- media_request(bucket, object, opts),
           {:ok, {_status, _headers, iodata}} <- stream_media(request, [], reducer) do
        {:ok, IO.iodata_to_binary(iodata)}
      end
    end)
  end

  @doc """
  Streams an object's contents to a local file at `path`, using constant memory.

  Each download writes to its own temporary file in the destination directory.
  It checks the file size against `Content-Length` when present, then closes
  the file before atomically renaming it to `path`. On error the temporary file
  is removed, leaving any previous destination intact. File failures return
  `{:error, %GcpGcs.Error{code: :io_error}}`.

  Takes the options of `download/3`. Returns `:ok`.
  """
  @spec download_to_file(String.t(), String.t(), Path.t(), keyword()) ::
          :ok | {:error, Error.t()}
  def download_to_file(bucket, object, path, opts \\ []) do
    Telemetry.span(
      :download_to_file,
      %{bucket: bucket, object: object, destination: path},
      fn ->
        with {:ok, request} <- media_request(bucket, object, opts),
             :ok <- validate_path(path) do
          do_download_to_file(request, path)
        end
      end
    )
  end

  defp validate_path(path) do
    if is_binary(path) and path != "" and not String.contains?(path, <<0>>),
      do: :ok,
      else: {:error, Error.new(:validation_error, "path must be a non-empty string without NUL")}
  end

  defp do_download_to_file(request, path) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    part = Path.join(Path.dirname(path), ".gcp-gcs-#{suffix}.part")

    case File.open(part, [:raw, :binary, :write, :exclusive]) do
      {:ok, file} -> save_download(request, file, part, path)
      {:error, reason} -> file_error(path, reason)
    end
  end

  # Only the owner of a successfully opened file may remove it. Check close
  # even on a failed transfer, preserving the original failure in that case.
  defp save_download(request, file, part, path) do
    result = write_body(request, file)
    closed = File.close(file)

    with :ok <- result, :ok <- closed do
      File.rename(part, path)
    end
  catch
    kind, reason ->
      _ = File.close(file)
      _ = File.rm(part)
      :erlang.raise(kind, reason, __STACKTRACE__)
  else
    :ok ->
      :ok

    {:error, reason} ->
      _ = File.rm(part)
      file_error(path, reason)
  end

  defp file_error(_path, %Error{} = error), do: {:error, error}

  defp file_error(path, reason),
    do: {:error, Error.new(:io_error, "could not save download at #{path}", reason)}

  defp write_body(request, file) do
    with {:ok, {_status, headers, acc}} <- stream_media(request, {file, [], 0}, &write_chunk/2),
         :ok <- flush(acc) do
      verify_length(file, headers)
    end
  end

  # Keep less than one batch between callbacks. Unlike delayed_write, every
  # flush is synchronous and a failed write stops the response immediately.
  defp write_chunk({:data, chunk}, {file, chunks, size}) when byte_size(chunk) > 0 do
    batch = [chunks, chunk]
    bytes = size + byte_size(chunk)

    if bytes >= @batch_bytes do
      case :file.write(file, batch) do
        :ok -> {file, [], 0}
        {:error, _} = error -> {:halt, error}
      end
    else
      {file, batch, bytes}
    end
  end

  defp write_chunk(_event, acc), do: acc

  defp flush({:error, _} = error), do: error
  defp flush({_file, [], 0}), do: :ok
  defp flush({file, chunks, _size}), do: :file.write(file, chunks)

  defp verify_length(file, headers) do
    with {_, expected} <- List.keyfind(headers, "content-length", 0),
         {:ok, size} <- :file.position(file, :eof) do
      if Integer.parse(expected) == {size, ""} do
        :ok
      else
        {:error,
         Error.new(:io_error, "download size does not match Content-Length", %{
           expected: expected,
           actual: size
         })}
      end
    else
      nil -> :ok
      {:error, _} = error -> error
    end
  end

  @doc """
  Streams an object's contents through `reducer`, folding from `acc`.

  `reducer` receives `{:headers, headers}` once, then `{:data, binary}` for each
  body chunk. It returns the updated accumulator (or `{:cont, acc}`), or
  `{:halt, acc}` to stop reading the body early. Returns `{:ok, acc}`.

  Takes the options of `download/3`, including `:range`.

  ## Example

      # Count bytes without buffering the object
      {:ok, total} =
        GcpGcs.Download.stream("my-bucket", "big.bin", 0, fn
          {:data, chunk}, n -> n + byte_size(chunk)
          _other, n -> n
        end)

  ## Deprecated argument order

  Before 0.3.0 the order was `stream(bucket, object, opts, acc, reducer)`.
  That order is still accepted for one release, with a warning: a call whose
  **fifth** argument is an arity-2 function and whose third is a keyword list
  is read as the old order. In the new order the fifth argument is the
  options list, so it is never a function. (If `acc` is itself an arity-2
  function, pass the new order — `stream(b, o, acc, reducer)` — which is
  never ambiguous.)
  """
  @spec stream(String.t(), String.t(), acc, (term(), acc -> term()), keyword()) ::
          {:ok, acc} | {:error, Error.t()}
        when acc: term()
  def stream(bucket, object, acc, reducer, opts \\ [])

  def stream(bucket, object, opts, acc, reducer)
      when is_list(opts) and is_function(reducer, 2) do
    if Keyword.keyword?(opts) do
      IO.warn(
        "GcpGcs.download_stream(bucket, object, opts, acc, reducer) is deprecated; " <>
          "use download_stream(bucket, object, acc, reducer, opts)"
      )

      stream(bucket, object, acc, reducer, opts)
    else
      do_stream(bucket, object, opts, acc, reducer)
    end
  end

  def stream(bucket, object, acc, reducer, opts),
    do: do_stream(bucket, object, acc, reducer, opts)

  defp do_stream(bucket, object, acc, reducer, opts) do
    Telemetry.span(:download_stream, %{bucket: bucket, object: object}, fn ->
      with {:ok, request} <- media_request(bucket, object, opts),
           {:ok, _} <- Validation.validate_reducer(reducer),
           {:ok, {_status, _headers, final_acc}} <- stream_media(request, acc, reducer) do
        {:ok, final_acc}
      end
    end)
  end

  # Private

  defp media_request(bucket, object, opts) do
    with {:ok, _} <- Validation.validate_opts(opts, @opts ++ Client.transport_keys()),
         {:ok, _} <- Validation.validate_location(bucket, object),
         {:ok, range_opts} <- range_opts(opts[:range]) do
      query = [alt: "media", generation: opts[:generation]]
      request_opts = [query: query] ++ range_opts ++ Client.transport_opts(opts)
      {:ok, {Client.object_path(bucket, object), request_opts}}
    end
  end

  defp stream_media({path, opts}, acc, reducer),
    do: Client.stream(:get, path, opts, acc, reducer)

  defp range_opts(nil), do: {:ok, []}
  defp range_opts(first..last//1), do: range_opts({first, last})

  defp range_opts({first, last} = range)
       when is_integer(first) and first >= 0 and
              (is_nil(last) or (is_integer(last) and last >= first)) do
    {:ok, [range: range, headers: [{"range", "bytes=#{first}-#{last}"}]]}
  end

  defp range_opts(_range) do
    {:error,
     Error.new(
       :validation_error,
       ":range must be first..last or {first, last} with 0 <= first <= last"
     )}
  end
end
