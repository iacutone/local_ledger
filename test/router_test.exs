defmodule LocalLedger.RouterTest do
  use ExUnit.Case, async: true
  import Plug.Test

  test "index page shows ledger reports instead of a streaming journal" do
    conn = conn(:get, "/")
    conn = LocalLedger.Router.call(conn, LocalLedger.Router.init([]))

    assert conn.status == 200
    assert conn.resp_body =~ "Account balances"
    assert conn.resp_body =~ "type === 'report'"
    refute conn.resp_body =~ "type === 'chunk'"
    assert conn.resp_body =~ "data.download"
    assert conn.resp_body =~ "ledgerFilename"
  end

  defp request(method, path),
    do: method |> Plug.Test.conn(path) |> LocalLedger.Router.call(LocalLedger.Router.init([]))

  test "every page in the sitemap loads, for HEAD too" do
    sitemap = request(:get, "/sitemap.xml").resp_body

    paths =
      Regex.scan(~r{<loc>https://local-ledger.com([^<]*)</loc>}, sitemap, capture: :all_but_first)

    assert length(paths) == 4

    for [path] <- paths do
      page = request(:get, path)
      assert page.status == 200
      assert page.resp_body =~ ~s(<link rel="canonical" href="https://local-ledger.com#{path}">)
      assert length(Regex.scan(~r/<h1/, page.resp_body)) == 1
      assert request(:head, path).status == 200
    end
  end

  test "unknown pages are not found" do
    assert request(:get, "/nope").status == 404
  end
end
