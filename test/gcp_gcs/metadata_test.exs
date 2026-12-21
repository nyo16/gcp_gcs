defmodule GcpGcs.MetadataTest do
  use ExUnit.Case, async: false

  import GcpGcs.EnvHelper

  alias GcpGcs.{Error, FakeServer}

  setup do
    fake = FakeServer.open()
    put_emulator_for_test(fake.port)
    {:ok, fake: fake}
  end

  describe "list and stream" do
    test "rejects invalid starting tokens before sending requests" do
      for token <- ["", 42, %{}, <<255>>] do
        assert {:error, %Error{code: :validation_error}} =
                 GcpGcs.list_objects("bucket", page_token: token)

        assert {:error, %Error{code: :validation_error}} =
                 GcpGcs.list_buckets("project", page_token: token)
      end
    end

    test "empty and non-JSON 200 responses are not empty pages", %{fake: fake} do
      FakeServer.expect_once(fake, "GET", "/storage/v1/b", &Plug.Conn.resp(&1, 200, ""))

      FakeServer.expect_once(fake, "GET", "/storage/v1/b/bucket/o", fn conn ->
        Plug.Conn.resp(conn, 200, "<html>unexpected</html>")
      end)

      assert {:error, %Error{code: :protocol_error}} = GcpGcs.list_buckets("project")
      assert {:error, %Error{code: :protocol_error}} = GcpGcs.list_objects("bucket")
    end

    test "rejects a repeated starting token on the first page", %{fake: fake} do
      expect_pages(fake, [{"start", %{"nextPageToken" => "start"}}])

      assert {:error, %Error{code: :protocol_error}} =
               GcpGcs.list_objects("bucket", page_token: "start")
    end

    test "follows empty and prefixes-only pages and stops on demand", %{fake: fake} do
      expect_pages(fake, [
        {nil, %{"nextPageToken" => "a"}},
        {"a", %{"prefixes" => ["dir/"], "nextPageToken" => "b"}},
        {"b", %{"items" => [%{"name" => "found"}], "nextPageToken" => "c"}}
      ])

      assert Enum.take(GcpGcs.stream_objects!("bucket"), 1) == [%{"name" => "found"}]
    end

    test "raises on a token cycle without requesting the repeated page", %{fake: fake} do
      expect_pages(fake, [
        {nil, %{"nextPageToken" => "a"}},
        {"a", %{"nextPageToken" => "b"}},
        {"b", %{"nextPageToken" => "a"}}
      ])

      error = assert_raise Error, fn -> Enum.to_list(GcpGcs.stream_buckets!("project")) end
      assert error.code == :protocol_error
    end
  end

  describe "rewrite" do
    test "only done with a resource map can complete a rewrite", %{fake: fake} do
      bodies = [
        %{"resource" => %{}},
        %{"done" => false, "resource" => %{}},
        %{"done" => true, "resource" => [], "rewriteToken" => "ignored"},
        %{"done" => true, "rewriteToken" => "ignored"},
        %{"done" => false, "rewriteToken" => ""},
        %{"done" => false, "rewriteToken" => 42}
      ]

      expect_rewrites(fake, Enum.map(bodies, &{nil, &1}))

      for _ <- bodies do
        assert {:error, %Error{code: :protocol_error}} = rewrite()
      end
    end

    test "a token may repeat while the byte count increases", %{fake: fake} do
      expect_rewrites(fake, [
        {nil, progress("a", "9")},
        {"a", progress("a", "10")},
        {"a", %{"done" => true, "resource" => %{"name" => "c"}, "totalBytesRewritten" => "10"}}
      ])

      assert {:ok, %{"name" => "c"}} = rewrite()
    end

    test "rejects malformed, stalled and regressing progress even with fresh tokens", %{
      fake: fake
    } do
      totals = [nil, -1, "3x", "", 1.5, "10", "9"]

      steps = for total <- totals, do: [{nil, progress("a", 10)}, {"a", progress("b", total)}]
      expect_rewrites(fake, List.flatten(steps))

      for _ <- totals do
        assert {:error, %Error{code: :protocol_error}} = rewrite()
      end
    end

    test "without byte counts, rejects stalled tokens and token cycles", %{fake: fake} do
      a = %{"done" => false, "rewriteToken" => "a"}
      b = %{"done" => false, "rewriteToken" => "b"}
      expect_rewrites(fake, [{nil, a}, {"a", a}, {nil, a}, {"a", b}, {"b", a}])

      assert {:error, %Error{code: :protocol_error}} = rewrite()
      assert {:error, %Error{code: :protocol_error}} = rewrite()
    end
  end

  defp progress(token, total),
    do: %{"done" => false, "rewriteToken" => token, "totalBytesRewritten" => total}

  defp rewrite, do: GcpGcs.rewrite_object("src", "a", "dst", "c")

  defp expect_pages(fake, steps), do: expect_sequence(fake, "pageToken", steps)
  defp expect_rewrites(fake, steps), do: expect_sequence(fake, "rewriteToken", steps)

  defp expect_sequence(fake, param, steps) do
    counter = :atomics.new(1, [])
    on_exit(fn -> assert :atomics.get(counter, 1) == length(steps) end)

    FakeServer.expect(fake, fn conn ->
      index = :atomics.add_get(counter, 1, 1) - 1
      {token, body} = Enum.fetch!(steps, index)
      assert URI.decode_query(conn.query_string)[param] == token
      Plug.Conn.resp(conn, 200, JSON.encode!(body))
    end)
  end
end
