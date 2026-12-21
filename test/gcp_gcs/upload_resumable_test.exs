defmodule GcpGcs.UploadResumableTest do
  @moduledoc """
  Resumable-upload chunking against a fake session on `GcpGcs.FakeServer`
  (`GcpGcs.FakeResumable`), asserting what goes over the wire.

  `async: false` — the tests point the global emulator endpoint at the fake server.
  """
  use ExUnit.Case, async: false

  import GcpGcs.EnvHelper

  alias GcpGcs.{Error, FakeResumable, FakeServer, Upload}

  @bucket "test-bucket"
  @chunk 262_144

  setup do
    fake = FakeServer.open()
    put_emulator_for_test(fake.port)
    {:ok, fake: fake}
  end

  defp input(size), do: :crypto.strong_rand_bytes(size)

  defp md5_header(data), do: {"x-goog-hash", "md5=" <> Base.encode64(:crypto.hash(:md5, data))}

  # Splits `data` into `size`-byte pieces (the last one may be shorter).
  defp split(data, size) when byte_size(data) > size do
    <<piece::binary-size(^size), rest::binary>> = data
    [piece | split(rest, size)]
  end

  defp split(data, _size), do: [data]

  test "invalid chunk sizes and checksum flags fail before session initiation" do
    # With no handler registered, FakeServer fails the test on any request.
    for opts <- [
          [chunk_size: 0],
          [chunk_size: -1],
          [chunk_size: nil],
          [chunk_size: 1.5],
          [checksum: nil],
          [checksum: :md5]
        ] do
      assert {:error, %Error{code: :validation_error}} =
               Upload.upload_stream(@bucket, "object.bin", ["abc"], opts)

      assert {:error, %Error{code: :validation_error}} =
               Upload.upload_file(@bucket, "object.bin", __ENV__.file, opts)
    end

    assert {:error, %Error{code: :validation_error}} =
             Upload.put_object(@bucket, "object.bin", "abc", attrs: %{}, checksum: "false")
  end

  describe "upload_file/4 progress" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "payload.bin")
      File.write!(path, input(2 * @chunk + 1))
      {:ok, path: path}
    end

    test "replaying old offsets does not allow repeated rewinds", %{fake: fake, path: path} do
      # Bound the script so a regression finishes rather than hanging the test.
      FakeResumable.start(fake, fn
        i, _req when i in [1, 3] -> :forget
        _i, _req -> :all
      end)

      assert {:error,
              %Error{
                code: :protocol_error,
                details: %{cause: %{offset: @chunk, persisted: 0}}
              }} = Upload.upload_file(@bucket, "object.bin", path, chunk_size: @chunk)
    end

    test "a 200 on an intermediate PUT cannot complete a file", %{fake: fake, path: path} do
      FakeResumable.start(fake, fn _i, _req -> {:status, 200} end)

      assert {:error, %Error{code: :protocol_error}} =
               Upload.upload_file(@bucket, "object.bin", path, chunk_size: @chunk)
    end

    test "a 201 on recovery cannot complete an intermediate PUT", %{fake: fake, path: path} do
      FakeResumable.start(fake, fn
        0, _req -> {:status, 503}
        _i, _req -> {:status, 201}
      end)

      assert {:error, %Error{code: :protocol_error}} =
               Upload.upload_file(@bucket, "object.bin", path,
                 chunk_size: @chunk,
                 retry: [base_delay: 0]
               )
    end
  end

  describe "upload_stream/4 partial persistence" do
    test "a 308 persisting only part of a chunk resends from the persisted offset", %{
      fake: fake
    } do
      server =
        FakeResumable.start(fake, fn
          0, _req -> {:partial, 100}
          _i, _req -> :all
        end)

      data = input(2 * @chunk + 1000)

      assert {:ok, %{"name" => "object.bin"}} =
               Upload.upload_stream(@bucket, "object.bin", split(data, 1000), chunk_size: @chunk)

      [first, second | _] = FakeResumable.puts(server)
      assert first.content_range == "bytes 0-#{@chunk - 1}/*"
      assert second.content_range == "bytes 100-#{100 + @chunk - 1}/*"
      assert binary_part(second.body, 0, 16) == binary_part(data, 100, 16)

      assert FakeResumable.data(server) == data
    end

    test "partial acknowledgements cross from a residual into a large element", %{fake: fake} do
      server =
        FakeResumable.start(fake, fn
          0, _req -> {:partial, 400}
          1, _req -> {:partial, 800}
          2, _req -> {:partial, 17}
          _i, _req -> :all
        end)

      data = input(4 * @chunk + 37)
      <<prefix::binary-size(1000), large::binary>> = data

      assert {:ok, _} =
               Upload.upload_stream(@bucket, "object.bin", [prefix, large], chunk_size: @chunk)

      [_, second, third, fourth | _] = puts = FakeResumable.puts(server)
      assert second.body == binary_part(data, 400, @chunk)
      assert third.body == binary_part(data, 1200, @chunk)
      assert fourth.body == binary_part(data, 1217, @chunk)
      assert FakeResumable.data(server) == data
      assert md5_header(data) in List.last(puts).headers
    end

    test "a 308 without Range on the first chunk resends the whole chunk", %{fake: fake} do
      server =
        FakeResumable.start(fake, fn
          0, _req -> :none
          _i, _req -> :all
        end)

      data = input(@chunk + 10)

      assert {:ok, _} = Upload.upload_stream(@bucket, "object.bin", [data], chunk_size: @chunk)

      assert [first, second, final] = FakeResumable.puts(server)
      assert first.content_range == "bytes 0-#{@chunk - 1}/*"
      assert second.content_range == first.content_range
      assert second.body == first.body
      assert final.content_range == "bytes #{@chunk}-#{@chunk + 9}/#{@chunk + 10}"
      assert FakeResumable.data(server) == data
    end

    test "a 308 without Range after the first chunk is data loss", %{fake: fake} do
      FakeResumable.start(fake, fn
        1, _req -> :forget
        _i, _req -> :all
      end)

      assert {:error, %Error{code: :data_loss}} =
               Upload.upload_stream(@bucket, "object.bin", [input(3 * @chunk)],
                 chunk_size: @chunk
               )
    end

    test "repeated no-progress 308s stop with an error instead of looping", %{fake: fake} do
      server = FakeResumable.start(fake, fn _i, _req -> :none end)

      assert {:error, %Error{message: "resumable upload made no progress" <> _}} =
               Upload.upload_stream(@bucket, "object.bin", [input(@chunk)], chunk_size: @chunk)

      assert length(FakeResumable.puts(server)) == 2
    end
  end

  describe "upload_stream/4 finalize" do
    test "one full chunk with trailing empty elements is a single final PUT", %{fake: fake} do
      server = FakeResumable.start(fake)
      data = input(@chunk)
      <<head::binary-size(7), tail::binary>> = data
      {:monitors, before_upload} = Process.info(self(), :monitors)

      # No helper is needed while the data still fits in one request.
      enum =
        Stream.map([head, tail, ""], fn part ->
          assert {:monitors, ^before_upload} = Process.info(self(), :monitors)
          part
        end)

      assert {:ok, _} = Upload.upload_stream(@bucket, "object.bin", enum, chunk_size: @chunk)

      assert [put] = FakeResumable.puts(server)
      assert put.content_range == "bytes 0-#{@chunk - 1}/#{@chunk}"
      assert put.body == data
      assert md5_header(data) in put.headers
    end

    test "an aligned stream carries its digest on the last nonempty PUT", %{fake: fake} do
      server = FakeResumable.start(fake)
      data = input(2 * @chunk)
      [first, last] = split(data, @chunk)

      assert {:ok, _} =
               Upload.upload_stream(@bucket, "object.bin", [first, "", last], chunk_size: @chunk)

      assert [sent, final] = FakeResumable.puts(server)
      assert sent.content_range == "bytes 0-#{@chunk - 1}/*"
      assert final.content_range == "bytes #{@chunk}-#{2 * @chunk - 1}/#{2 * @chunk}"
      assert final.body == last
      assert md5_header(data) in final.headers
    end

    test "an empty stream still sends a zero-length final PUT", %{fake: fake} do
      server = FakeResumable.start(fake)

      assert {:ok, _} = Upload.upload_stream(@bucket, "object.bin", [])
      assert [put] = FakeResumable.puts(server)
      assert put.content_range == "bytes */0"
      assert put.body == ""
      assert md5_header("") in put.headers
    end

    test "a 308 on the final request resends the unsent tail", %{fake: fake} do
      server =
        FakeResumable.start(fake, fn
          0, _req -> {:partial, 40}
          _i, _req -> :all
        end)

      data = input(100)

      assert {:ok, _} = Upload.upload_stream(@bucket, "object.bin", [data], chunk_size: @chunk)

      assert [first, second] = FakeResumable.puts(server)
      assert first.content_range == "bytes 0-99/100"
      assert second.content_range == "bytes 40-99/100"
      assert second.body == binary_part(data, 40, 60)
      assert FakeResumable.data(server) == data

      # Both reach the total, so both carry the (once computed) digest.
      md5 = md5_header(data)
      assert md5 in first.headers
      assert md5 in second.headers
    end
  end

  describe "resume after a transient failure" do
    # PUT 0: chunk 1 persisted; PUT 1: chunk 2 fails with 503; PUT 2: the
    # status query (reports bytes=0-262143); then the upload continues.
    defp failing_second_put(fake) do
      FakeResumable.start(fake, fn
        1, _req -> {:status, 503}
        _i, _req -> :all
      end)
    end

    test "upload_stream/4 queries the status and resends the held chunk", %{fake: fake} do
      server = failing_second_put(fake)
      data = input(3 * @chunk + 7)

      assert {:ok, _} =
               Upload.upload_stream(@bucket, "object.bin", split(data, 4096), chunk_size: @chunk)

      [_first, failed, status, resent | _] = puts = FakeResumable.puts(server)
      assert failed.content_range == "bytes #{@chunk}-#{2 * @chunk - 1}/*"
      assert status.content_range == "bytes */*"
      assert status.body == ""
      assert resent.content_range == failed.content_range
      assert FakeResumable.data(server) == data

      # Hashing survives the failed PUT and the recovery.
      assert md5_header(data) in List.last(puts).headers
    end

    @tag :tmp_dir
    test "upload_file/4 sends chunks and resumes from the persisted offset", %{
      fake: fake,
      tmp_dir: tmp_dir
    } do
      server = failing_second_put(fake)
      data = input(3 * @chunk + 7)
      path = Path.join(tmp_dir, "payload.bin")
      File.write!(path, data)

      assert {:ok, _} = Upload.upload_file(@bucket, "object.bin", path, chunk_size: @chunk)

      [first, failed, status, resent | _] = puts = FakeResumable.puts(server)
      assert first.content_range == "bytes 0-#{@chunk - 1}/#{byte_size(data)}"
      assert {"content-length", Integer.to_string(@chunk)} in first.headers
      assert status.content_range == "bytes */#{byte_size(data)}"
      assert resent.content_range == failed.content_range

      assert List.last(puts).content_range ==
               "bytes #{3 * @chunk}-#{3 * @chunk + 6}/#{byte_size(data)}"

      assert FakeResumable.data(server) == data
    end

    test "with retries disabled the error carries the session URI", %{fake: fake} do
      failing_second_put(fake)

      assert {:error, %Error{code: :unavailable, details: %{session_uri: uri, cause: _}}} =
               Upload.upload_stream(@bucket, "object.bin", [input(3 * @chunk)],
                 chunk_size: @chunk,
                 retry: false
               )

      assert uri == FakeResumable.session_uri(fake)
    end
  end

  describe "integrity hash" do
    test "the final request carries the MD5 of the whole object", %{fake: fake} do
      server = FakeResumable.start(fake)
      data = input(2 * @chunk + 5)

      assert {:ok, _} =
               Upload.upload_stream(@bucket, "object.bin", split(data, 1000), chunk_size: @chunk)

      [first, second, final] = FakeResumable.puts(server)
      assert List.keyfind(first.headers, "x-goog-hash", 0) == nil
      assert List.keyfind(second.headers, "x-goog-hash", 0) == nil
      assert md5_header(data) in final.headers
    end

    test "resent bytes are hashed once", %{fake: fake} do
      server =
        FakeResumable.start(fake, fn
          0, _req -> {:partial, 100}
          _i, _req -> :all
        end)

      data = input(@chunk + 300)

      assert {:ok, _} = Upload.upload_stream(@bucket, "object.bin", [data], chunk_size: @chunk)

      final = server |> FakeResumable.puts() |> List.last()
      assert md5_header(data) in final.headers
    end

    @tag :tmp_dir
    test "a range re-read after the final one reached the server carries no hash", %{
      fake: fake,
      tmp_dir: tmp_dir
    } do
      # Replaying a full rewind can take many PUTs below the high-water mark.
      chunks = 5

      server =
        FakeResumable.start(fake, fn
          ^chunks, _req -> :forget
          _i, _req -> :all
        end)

      data = input(chunks * @chunk + 5)
      path = Path.join(tmp_dir, "payload.bin")
      File.write!(path, data)

      assert {:ok, _} = Upload.upload_file(@bucket, "object.bin", path, chunk_size: @chunk)

      puts = FakeResumable.puts(server)
      [forgotten, reread | _] = Enum.drop(puts, chunks)

      assert forgotten.content_range ==
               "bytes #{chunks * @chunk}-#{byte_size(data) - 1}/#{byte_size(data)}"

      assert reread.content_range == "bytes 0-#{@chunk - 1}/#{byte_size(data)}"
      assert List.keyfind(reread.headers, "x-goog-hash", 0) == nil

      md5 = md5_header(data)
      assert md5 in forgotten.headers
      assert md5 in List.last(puts).headers
      assert FakeResumable.data(server) == data
    end

    test "a failed upload leaves no hasher replies or monitors behind", %{fake: fake} do
      FakeResumable.start(fake, fn
        1, _req -> :forget
        _i, _req -> :all
      end)

      {:monitors, monitors} = Process.info(self(), :monitors)

      assert {:error, %Error{code: :data_loss}} =
               Upload.upload_stream(@bucket, "object.bin", [input(3 * @chunk)],
                 chunk_size: @chunk
               )

      refute_hasher_messages()
      assert {:monitors, ^monitors} = Process.info(self(), :monitors)
    end

    test "a raising enumerable stops the hasher and leaves nothing behind", %{fake: fake} do
      FakeResumable.start(fake)
      {:monitors, monitors} = Process.info(self(), :monitors)
      {:monitored_by, monitored_by} = Process.info(self(), :monitored_by)

      # A full chunk is handed to the hasher before the enumerable raises.
      enum = Stream.concat([input(@chunk + 1)], Stream.map([1], fn _ -> raise "boom" end))

      assert_raise RuntimeError, "boom", fn ->
        Upload.upload_stream(@bucket, "object.bin", enum, chunk_size: @chunk)
      end

      refute_hasher_messages()
      assert {:monitors, ^monitors} = Process.info(self(), :monitors)
      # The hasher (which monitors the uploader) is gone.
      assert {:monitored_by, ^monitored_by} = Process.info(self(), :monitored_by)
    end

    test "an upload whose hasher dies exits instead of hanging", %{fake: fake} do
      FakeResumable.start(fake)

      uploader =
        Task.async(fn ->
          {:monitors, before_upload} = Process.info(self(), :monitors)

          # The extra byte forces an intermediate PUT. The uploader's
          # monitor is installed synchronously by spawn_monitor.
          enum =
            Stream.map([1, 2], fn
              1 ->
                input(@chunk + 1)

              2 ->
                {:monitors, now} = Process.info(self(), :monitors)
                [{:process, hasher}] = now -- before_upload
                Process.exit(hasher, :kill)
                ""
            end)

          catch_exit(Upload.upload_stream(@bucket, "object.bin", enum, chunk_size: @chunk))
        end)

      assert {:ok, {:hasher_down, :killed}} = Task.yield(uploader, 5_000)
    end

    test "checksum: false sends no hash", %{fake: fake} do
      server = FakeResumable.start(fake)

      assert {:ok, _} =
               Upload.upload_stream(@bucket, "object.bin", ["abc"], checksum: false)

      assert [put] = FakeResumable.puts(server)
      assert List.keyfind(put.headers, "x-goog-hash", 0) == nil
    end

    # Messages tagged by an upload's hasher: `{ref, :hashed}` / `{ref, :digest, _}`.
    defp refute_hasher_messages do
      refute_received {_tag, :hashed}
      refute_received {_tag, :digest, _}
    end
  end

  describe ":attrs on in-memory and empty uploads" do
    @attrs %{"metadata" => %{"k" => "v"}, "cacheControl" => "no-cache"}

    test "put_object/4 with :attrs uses a session and one PUT", %{fake: fake} do
      server = FakeResumable.start(fake)

      assert {:ok, _} = GcpGcs.put_object(@bucket, "object.bin", "data", attrs: @attrs)

      assert [%{body: body}] = FakeResumable.posts(server)
      assert JSON.decode!(body) == @attrs
      assert [put] = FakeResumable.puts(server)
      assert put.content_range == "bytes 0-3/4"
      assert md5_header("data") in put.headers
      assert FakeResumable.data(server) == "data"
    end

    @tag :tmp_dir
    test "an empty file with :attrs or :origin finalizes with bytes */0", %{
      fake: fake,
      tmp_dir: tmp_dir
    } do
      server = FakeResumable.start(fake)
      path = Path.join(tmp_dir, "empty.bin")
      File.write!(path, "")

      assert {:ok, _} = GcpGcs.upload_file(@bucket, "a.bin", path, attrs: @attrs)
      assert {:ok, _} = GcpGcs.upload_file(@bucket, "b.bin", path, origin: "https://app.example")

      assert [first, second] = FakeResumable.posts(server)
      assert JSON.decode!(first.body) == @attrs
      assert {"origin", "https://app.example"} in second.headers

      assert Enum.map(FakeResumable.puts(server), & &1.content_range) == [
               "bytes */0",
               "bytes */0"
             ]
    end
  end

  describe "upload_chunk/3 session URI validation" do
    # `other` has no expectations: any request reaching it fails the test.
    setup %{fake: fake} do
      {:ok,
       other: FakeServer.open(),
       path: "/upload/storage/v1/b/#{@bucket}/o?upload_id=x",
       port: fake.port}
    end

    test "rejects a foreign host", %{other: other, path: path} do
      uri = "http://127.0.0.1:#{other.port}#{path}"

      assert {:error, %Error{code: :validation_error}} =
               Upload.upload_chunk(uri, "data", offset: 0, total: 4)
    end

    test "rejects a wrong port", %{other: other, path: path} do
      uri = "http://localhost:#{other.port}#{path}"

      assert {:error, %Error{code: :validation_error}} =
               Upload.upload_chunk(uri, "data", offset: 0, total: 4)
    end

    test "rejects http:// when the endpoint is https", %{other: other, path: path} do
      put_env_for_test(:gcp_gcs, :emulator, scheme: "https", host: "localhost", port: other.port)
      uri = "http://localhost:#{other.port}#{path}"

      assert {:error, %Error{code: :validation_error}} =
               Upload.upload_chunk(uri, "data", offset: 0, total: 4)
    end

    test "rejects a path outside the upload API", %{port: port} do
      uri = "http://localhost:#{port}/storage/v1/b/#{@bucket}/o/x"

      assert {:error, %Error{code: :validation_error}} =
               Upload.upload_chunk(uri, "data", offset: 0, total: 4)
    end

    test "rejects a server-returned Location on another host", %{fake: fake, other: other} do
      FakeServer.expect_once(fake, "POST", "/upload/storage/v1/b/#{@bucket}/o", fn conn ->
        conn
        |> Plug.Conn.put_resp_header(
          "location",
          "http://127.0.0.1:#{other.port}/upload/storage/v1/b/x"
        )
        |> Plug.Conn.resp(200, "")
      end)

      assert {:error, %Error{code: :validation_error}} =
               Upload.upload_stream(@bucket, "object.bin", ["data"])
    end
  end
end
