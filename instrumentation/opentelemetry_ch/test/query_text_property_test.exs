defmodule OpentelemetryCh.QueryTextPropertyTest do
  use ExUnit.Case

  require OpenTelemetry.Tracer, as: Tracer
  require Record

  for {name, spec} <- Record.extract_all(from_lib: "opentelemetry/include/otel_span.hrl") do
    Record.defrecord(name, spec)
  end

  @database "opentelemetry_ch_test"
  @table "query_text_property"
  @runs 800
  @fragments [
    "'",
    "\"",
    "`",
    "\\",
    "\\'",
    "''",
    "$",
    "$a$",
    "$$",
    "$a",
    "--",
    "//",
    "/*",
    "*/",
    "#",
    "# ",
    "\n",
    " ",
    "\t",
    ".",
    "0x",
    "1",
    "e",
    "-",
    "_",
    "x'",
    "(",
    ")",
    "{",
    "}",
    ",",
    ";",
    "‘",
    "’",
    "“",
    "é",
    "FROM",
    "VALUES",
    "FORMAT",
    "(1)"
  ]

  setup_all do
    hostname = Application.fetch_env!(:opentelemetry_ch, :hostname)
    port = Application.fetch_env!(:opentelemetry_ch, :port)

    {:ok, admin} = Ch.start_link(hostname: hostname, port: port)
    Ch.query!(admin, "CREATE DATABASE IF NOT EXISTS #{@database}")

    Ch.query!(
      admin,
      "CREATE OR REPLACE TABLE #{@database}.#{@table} (a String, b String) ENGINE Memory"
    )

    on_exit(fn ->
      {:ok, admin} = Ch.start_link(hostname: hostname, port: port)
      Ch.query!(admin, "DROP TABLE IF EXISTS #{@database}.#{@table}")
    end)

    {:ok, conn} = Ch.start_link(hostname: hostname, port: port, database: @database)
    {:ok, conn: conn}
  end

  setup do
    :otel_simple_processor.set_exporter(:otel_exporter_pid, self())
    OpentelemetryCh.setup()
    on_exit(fn -> :telemetry.detach(OpentelemetryCh) end)
    :ok
  end

  test "no literal or insert data of a statement ClickHouse accepts reaches db.query.text, db.query.summary or db.collection.name",
       %{conn: conn} do
    :rand.seed(:exsss, ExUnit.configuration()[:seed])

    for _ <- 1..@runs do
      {statement, markers} = statement()

      with {:ok, result} <- run(conn, statement),
           outputs = probe(conn, statement),
           [_ | _] = leaked <-
             Enum.filter(markers, fn marker ->
               Enum.any?(outputs, &String.contains?(&1, marker)) and
                 run(conn, String.replace(statement, marker, "qqqqqqq")) != {:ok, result}
             end) do
        flunk("#{inspect(leaked)} leaked from #{inspect(statement)}: #{inspect(outputs)}")
      end
    end
  end

  defp statement do
    markers = for i <- 1..2, do: "hunt" <> <<?a + i>> <> "r2"
    [first, second] = markers

    statement =
      case :rand.uniform(2) do
        1 ->
          "SELECT " <>
            Enum.join([pick(pieces(first)), noise(), pick(pieces(second))], pick([", ", " || "]))

        2 ->
          Enum.join([pick(heads()), noise(), pick(["", " SETTINGS max_threads = 1 "]), noise()]) <>
            pick(bodies(first, second))
      end

    {statement, markers}
  end

  defp pieces(marker) do
    [
      "'#{marker}'",
      "'it''s #{marker}'",
      "'a\\'#{marker}'",
      "'#{marker}\\\\'",
      "$$#{marker}$$",
      "$a$#{marker}$a$",
      "‘#{marker}’",
      "/* '#{marker}' */ 1",
      "1 -- '#{marker}\n",
      "1 # '#{marker}\n",
      "1 // '#{marker}\n",
      "x'4142'",
      "0x1p-2",
      "1_000"
    ]
  end

  defp heads do
    [
      "INSERT INTO #{@table}",
      "insert into #{@table}",
      "INSERT INTO TABLE #{@table}",
      "INSERT INTO `#{@table}`",
      "INSERT INTO #{@table} (a, b)",
      "INSERT INTO #{@table}(a,b)",
      "INSERT INTO #{@database}.#{@table}"
    ]
  end

  defp bodies(first, second) do
    [
      " VALUES ('#{first}', '#{second}')",
      " values ('a', 'b'); #{first} #{second}",
      " VALUES ('#{first}', 'x'), ('y', $$#{second}$$)",
      " FORMAT TSV\n#{first}\t#{second}\n",
      " FORMAT TSV\nfrom\t#{first}\n",
      " FORMAT CSV\n\"#{first}\",#{second}\n",
      ~s| format JSONEachRow {"a":"#{first}","b":"#{second}"}|,
      " FORMAT Values ('#{first}', 'x'); #{second}",
      " SELECT * FROM values('a String, b String', ('#{first}', '#{second}'))",
      " SELECT * FROM format(CSV, 'a String, b String', '#{first},#{second}')",
      " SELECT * FROM input('a String, b String') FORMAT TSV\n#{first}\t#{second}\n",
      " SELECT $a$#{first}$a$, '#{second}'"
    ]
  end

  defp noise do
    if :rand.uniform(3) == 1,
      do: Enum.map_join(1..:rand.uniform(3), fn _ -> pick(@fragments) end),
      else: ""
  end

  defp pick(list), do: Enum.at(list, :rand.uniform(length(list)) - 1)

  defp run(conn, statement) do
    Ch.query!(conn, "TRUNCATE TABLE #{@table}")

    case Ch.query(conn, statement, [], settings: [async_insert: 0]) do
      {:ok, %{rows: rows}} ->
        %{rows: table} = Ch.query!(conn, "SELECT a, b FROM #{@table} ORDER BY a, b")
        {:ok, {rows, table}}

      {:error, _} ->
        :error
    end
  end

  defp probe(conn, statement) do
    Ch.query!(conn, "TRUNCATE TABLE #{@table}")

    Tracer.with_span "probe" do
      Ch.query(conn, statement, [], settings: [async_insert: 0])
    end

    assert_receive {:span, span(name: "probe", span_id: probe)}
    assert_receive {:span, span(parent_span_id: ^probe, attributes: attributes)}
    flush()

    attributes = :otel_attributes.map(attributes)

    for key <- [:"db.query.text", :"db.query.summary", :"db.collection.name"],
        is_binary(attributes[key]),
        do: attributes[key]
  end

  defp flush do
    receive do
      {:span, _} -> flush()
    after
      0 -> :ok
    end
  end
end
