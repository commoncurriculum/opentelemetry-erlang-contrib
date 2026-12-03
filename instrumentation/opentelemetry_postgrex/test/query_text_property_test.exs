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

    run_id = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    schema = "otel_query_text_property_#{run_id}"
    roles = for letter <- ?a..?d, do: "hunt#{<<letter>>}r#{run_id}"

    Postgrex.query!(standard, "CREATE SCHEMA #{schema}", [])
    Postgrex.query!(standard, "CREATE TABLE #{schema}.t (v text)", [])

    Postgrex.query!(
      standard,
      "CREATE FUNCTION #{schema}.update() RETURNS int LANGUAGE sql AS 'SELECT 1'",
      []
    )

    for role <- roles, do: Postgrex.query!(standard, "CREATE ROLE #{role}", [])

    on_exit(fn ->
      {:ok, conn} = Postgrex.start_link(options)
      Postgrex.query!(conn, "DROP SCHEMA #{schema} CASCADE", [])
      for role <- roles, do: Postgrex.query!(conn, "DROP ROLE #{role}", [])
    end)

    {:ok, conns: [standard, escapes], schema: schema, roles: roles}
  end

  setup do
    :otel_simple_processor.set_exporter(:otel_exporter_pid, self())
    OpentelemetryPostgrex.setup()
    on_exit(fn -> :telemetry.detach(OpentelemetryPostgrex) end)
    :ok
  end

  test "no literal of a statement Postgres accepts reaches db.query.text, db.query.summary or db.collection.name",
       %{conns: conns, schema: schema, roles: roles} do
    :rand.seed(:exsss, ExUnit.configuration()[:seed])

    for _ <- 1..@runs, conn <- conns do
      {statement, markers} = statement(schema, roles)

      with {:ok, result} <- run(conn, schema, statement),
           outputs = probe(conn, statement),
           [_ | _] = leaked <-
             Enum.filter(markers, fn marker ->
               Enum.any?(outputs, &String.contains?(&1, marker)) and
                 run(
                   conn,
                   schema,
                   String.replace(statement, marker, String.duplicate("q", byte_size(marker)))
                 ) != {:ok, result}
             end) do
        flunk("#{inspect(leaked)} leaked from #{inspect(statement)}: #{inspect(outputs)}")
      end
    end

    for conn <- conns, do: reset(conn)
  end

  defp statement(schema, roles) do
    {pieces, markers} =
      roles
      |> Enum.take(:rand.uniform(length(roles)))
      |> Enum.map_reduce([], fn marker, markers ->
        {pick(pieces(marker)) <> noise(), [marker | markers]}
      end)

    statement =
      case :rand.uniform(6) do
        1 ->
          "SELECT " <> Enum.join(pieces, pick([", ", " || ", "\n, "]))

        2 ->
          "SET app.query_text_property #{pick(["= ", "TO "])}" <> hd(pieces)

        3 ->
          "INSERT INTO #{schema}.t (v) VALUES (" <> Enum.join(pieces, " || ") <> ")"

        4 ->
          "ALTER FUNCTION #{schema}.update SET app.query_text_property #{pick(["= ", "TO "])}" <>
            hd(pieces)

        5 ->
          pick(["SET ROLE ", "SET SESSION AUTHORIZATION ", "SET LOCAL ROLE "]) <>
            hd(markers) <> noise()

        6 ->
          "ALTER FUNCTION #{schema}.update " <>
            pick(["SET ROLE ", "SET SESSION AUTHORIZATION "]) <> hd(markers) <> noise()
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

  defp run(conn, schema, statement) do
    reset(conn)
    Postgrex.query!(conn, "DELETE FROM #{schema}.t", [])
    Postgrex.query!(conn, "ALTER FUNCTION #{schema}.update RESET ALL", [])

    case query(conn, statement) do
      {:ok, %{rows: rows}} ->
        %{rows: session} =
          Postgrex.query!(
            conn,
            "SELECT current_user::text, session_user::text, current_setting('app.query_text_property', true)",
            []
          )

        reset(conn)

        %{rows: state} =
          Postgrex.query!(
            conn,
            "SELECT array_agg(v ORDER BY v), (SELECT proconfig FROM pg_proc WHERE oid = '#{schema}.update'::regproc) FROM #{schema}.t",
            []
          )

        {:ok, {rows, session, state}}

      {:error, _} ->
        :error
    end
  end

  defp reset(conn) do
    Postgrex.query!(conn, "RESET SESSION AUTHORIZATION", [])
    Postgrex.query!(conn, "RESET ROLE", [])
    Postgrex.query!(conn, "RESET app.query_text_property", [])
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
