defmodule LocalLedger.Router do
  use Plug.Router
  import Plug.Conn
  alias LocalLedger.Render

  @guides [
    {"/chase-csv-to-ledger",
     %{
       template: "guides/chase.html.eex",
       title: "Convert a Chase CSV to ledger",
       description:
         "Turn a Chase credit card or checking CSV into a categorized ledger-cli or hledger journal, with sample input and output."
     }},
    {"/schwab-csv-to-ledger",
     %{
       template: "guides/schwab.html.eex",
       title: "Convert a Schwab checking CSV to ledger",
       description:
         "Turn a Schwab checking CSV into a categorized ledger-cli or hledger journal without editing the file first."
     }},
    {"/csv-to-hledger",
     %{
       template: "guides/hledger.html.eex",
       title: "Convert a bank CSV to hledger without a rules file",
       description:
         "Get a categorized hledger journal from a bank CSV without writing import rules, and see when a rules file is the better choice."
     }}
  ]

  # Answers HEAD like GET. Link checkers and some crawlers send HEAD first.
  plug(Plug.Head)

  plug(Plug.Parsers,
    parsers: [:urlencoded, :multipart],
    length: 10_000_000
  )

  plug(Plug.Static, from: :local_ledger, at: "/")
  plug(:match)
  plug(:dispatch)

  get "/" do
    html = Render.render("index.html.eex")
    send_html(conn, html)
  end

  for {path, guide} <- @guides do
    get path do
      guide = unquote(Macro.escape(guide))
      body = Render.render(guide.template)

      assigns = [
        title: guide.title,
        description: guide.description,
        path: unquote(path),
        body: body,
        guides: @guides
      ]

      send_html(conn, Render.render("guide.html.eex", assigns))
    end
  end

  get "/sitemap.xml" do
    urls =
      for path <- ["/" | Enum.map(@guides, &elem(&1, 0))],
          do: "  <url><loc>https://local-ledger.com#{path}</loc></url>\n"

    xml =
      ~s(<?xml version="1.0" encoding="UTF-8"?>\n) <>
        ~s(<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n#{urls}</urlset>\n)

    conn |> put_resp_content_type("application/xml") |> send_resp(200, xml)
  end

  match _ do
    send_resp(conn, 404, "Not Found")
  end

  defp send_html(conn, html),
    do: conn |> put_resp_content_type("text/html") |> send_resp(200, html)
end
