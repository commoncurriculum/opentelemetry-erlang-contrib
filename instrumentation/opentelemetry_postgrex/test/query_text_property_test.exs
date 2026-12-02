defmodule OpentelemetryPostgrex.QueryTextPropertyTest do
  use ExUnit.Case

  require OpenTelemetry.Tracer, as: Tracer
  require Record

  for {name, spec} <- Record.extract_all(from_lib: "opentelemetry/include/otel_span.hrl") do
    Record.defrecord(name, spec)
  end

  @runs 500
  @fragments [
    "'",
    "''",
    "\\",
    "\\'",
    "E'",
    "U&'",
    "\"",
    "$",
    "$$",
    "$a$",
    "$1",
    "--",
    "/*",
    "*/",
    "\n",
    " ",
    ".",
    "0x",
    "1",
    "e",
    "-",
    "_",
    "B'",
    "X'",
    "(",
    ")",
    ",",
    "::",
    "||",
    "?",
    "é",
    "\v",
    " AS ",
    "::text",
    "'\n'",
    "\\\\",
    " UESCAPE '!'"
  ]

  setup_all do
    options = [
      hostname: Application.fetch_env!(:opentelemetry_postgrex, :hostname),
      port: Application.fetch_env!(:opentelemetry_postgrex, :port),
      username: "postgres",
      password: "postgres",
      database: "postgres"
    ]

    {:ok, standard} = Postgrex.start_link(options)

    {:ok, escapes} =
      Postgrex.start_link(options ++ [parameters: [standard_conforming_strings: "off"]])

    Postgrex.query!(escapes, "SET escape_string_warning = off", [])
    Postgrex.query!(standard, "DROP TABLE IF EXISTS otel_query_text_property", [])
    Postgrex.query!(standard, "CREATE TABLE otel_query_text_property (v text)", [])

    on_exit(fn ->
      {:ok, conn} = Postgrex.start_link(options)
      Postgrex.query!(conn, "DROP TABLE IF EXISTS otel_query_text_property", [])
    end)

    {:ok, conns: [standard, escapes]}
  end

  setup do
    :otel_simple_processor.set_exporter(:otel_exporter_pid, self())
    OpentelemetryPostgrex.setup()
    on_exit(fn -> :telemetry.detach(OpentelemetryPostgrex) end)
    :ok
  end

  test "no literal of a statement Postgres accepts reaches db.query.text, db.query.summary or db.collection.name",
       %{conns: conns} do
    :rand.seed(:exsss, ExUnit.configuration()[:seed])

    for _ <- 1..@runs, conn <- conns do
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
    {pieces, markers} =
      Enum.map_reduce(1..:rand.uniform(4), [], fn _, markers ->
        marker = "hunt" <> <<?a + length(markers)>> <> "r2"
        {pick(pieces(marker)) <> noise(), [marker | markers]}
      end)

    statement =
      case :rand.uniform(3) do
        1 ->
          "SELECT " <> Enum.join(pieces, pick([", ", " || ", "\n, "]))

        2 ->
          "SET app.query_text_property #{pick(["= ", "TO "])}" <> hd(pieces)

        3 ->
          "INSERT INTO otel_query_text_property (v) VALUES (" <> Enum.join(pieces, " || ") <> ")"
      end

    {statement, markers}
  end

  defp pieces(marker) do
    [
      "'#{marker}'",
      "'it''s #{marker}'",
      "E'#{marker}\\'x'",
      "e'#{marker}\\\\'",
      "$$#{marker}$$",
      "$a$#{marker} $ $a$",
      "$_$#{marker}$_$",
      "U&'#{marker}\\0041'",
      "'#{marker}'\n'cont'",
      "'C:\\' || '#{marker}'",
      "'#{marker}' -- '\n",
      "/* '#{marker}' */ 1",
      ~s|"#{marker}"|,
      marker,
      "B'101'",
      "X'1F'",
      "0x1F",
      "1_000",
      "1e5"
    ]
  end

  defp noise do
    if :rand.uniform(4) == 1,
      do: Enum.map_join(1..:rand.uniform(3), fn _ -> pick(@fragments) end),
      else: ""
  end

  defp pick(list), do: Enum.at(list, :rand.uniform(length(list)) - 1)

  defp run(conn, statement) do
    Postgrex.query!(conn, "DELETE FROM otel_query_text_property", [])
    Postgrex.query!(conn, "RESET app.query_text_property", [])

    case query(conn, statement) do
      {:ok, %{rows: rows}} ->
        %{rows: state} =
          Postgrex.query!(
            conn,
            "SELECT array_agg(v ORDER BY v), current_setting('app.query_text_property', true) FROM otel_query_text_property",
            []
          )

        {:ok, {rows, state}}

      {:error, _} ->
        :error
    end
  end

  defp query(conn, statement) do
    Postgrex.query(conn, statement, [])
  rescue
    error in ArgumentError -> {:error, error}
  end

  defp probe(conn, statement) do
    Tracer.with_span "probe" do
      query(conn, statement)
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
