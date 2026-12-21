defmodule GcpGcs.ResultTest do
  use ExUnit.Case, async: true

  alias GcpGcs.{Error, Result}

  describe "list/2" do
    test "object pages carry prefixes, bucket pages don't" do
      body = %{"items" => [%{"name" => "a"}], "prefixes" => ["p/"], "nextPageToken" => "t"}

      assert {:ok, %{items: [%{"name" => "a"}], prefixes: ["p/"], next_page_token: "t"}} =
               Result.list({:ok, body}, :objects)

      assert {:ok, page} = Result.list({:ok, body}, :buckets)
      assert page == %{items: [%{"name" => "a"}], next_page_token: "t"}
    end

    test "missing keys are an empty page" do
      assert {:ok, %{items: [], prefixes: [], next_page_token: nil}} =
               Result.list({:ok, %{}}, :objects)

      assert {:ok, %{items: [], next_page_token: nil}} = Result.list({:ok, %{}}, :buckets)
    end

    test "malformed pages and tokens are protocol errors" do
      for kind <- [:objects, :buckets],
          body <- ["unexpected", nil, [], %{"items" => nil}, %{"items" => [1]}, %{"items" => %{}}] do
        assert {:error, %Error{code: :protocol_error}} = Result.list({:ok, body}, kind)
      end

      for {key, value} <- [
            {"prefixes", "p/"},
            {"prefixes", [nil]},
            {"nextPageToken", nil},
            {"nextPageToken", ""},
            {"nextPageToken", 42}
          ] do
        assert {:error, %Error{code: :protocol_error}} =
                 Result.list({:ok, %{key => value}}, :objects)
      end
    end

    test "passes errors through" do
      error = {:error, Error.new(:not_found, "nope")}
      assert Result.list(error, :objects) == error
    end
  end

  describe "as_ok/1" do
    test "discards a successful body and passes errors through" do
      assert Result.as_ok({:ok, %{}}) == :ok
      error = {:error, Error.new(:not_found, "nope")}
      assert Result.as_ok(error) == error
    end
  end

  describe "stream_pages/2" do
    test "advances through empty pages without a page count limit" do
      fetch = fn
        "10000" -> {:ok, %{items: [:last], next_page_token: nil}}
        token -> {:ok, %{items: [], next_page_token: to_string(String.to_integer(token) + 1)}}
      end

      assert Enum.to_list(Result.stream_pages("0", fetch)) == [:last]
    end

    test "stops a cycle longer than the initial checkpoint interval" do
      fetch = fn token ->
        next = rem(String.to_integer(token) + 1, 11)
        {:ok, %{items: [token], next_page_token: to_string(next)}}
      end

      error = assert_raise Error, fn -> Enum.take(Result.stream_pages("0", fetch), 50) end
      assert error.code == :protocol_error
    end

    test "fetches pages lazily and raises a failed page's error" do
      test_pid = self()

      fetch = fn
        nil ->
          send(test_pid, :page1)
          {:ok, %{items: [1, 2], next_page_token: "t2"}}

        "t2" ->
          send(test_pid, :page2)
          {:error, Error.new(:unavailable, "down")}
      end

      assert Enum.take(Result.stream_pages(nil, fetch), 2) == [1, 2]
      assert_received :page1
      refute_received :page2

      assert_raise Error, "down", fn -> nil |> Result.stream_pages(fetch) |> Enum.to_list() end
    end
  end
end
