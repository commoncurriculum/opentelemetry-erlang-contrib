defmodule OpentelemetryCh.QueryTextPropertyTest do
  use ExUnit.Case

  require OpenTelemetry.Tracer, as: Tracer
  require Record

  for {name, spec} <- Record.extract_all(from_lib: "opentelemetry/include/otel_span.hrl") do
    Record.defrecord(name, spec)
  end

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

    database =
      "otel_query_text_property_#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}"

    {:ok, admin} = Ch.start_link(hostname: hostname, port: port)
    Ch.query!(admin, "CREATE DATABASE #{database}")
    Ch.query!(admin, "CREATE TABLE #{database}.t (a String, b String) ENGINE Memory")

    on_exit(fn ->
      {:ok, admin} = Ch.start_link(hostname: hostname, port: port)
      Ch.query!(admin, "DROP DATABASE #{database}")
    end)

    {:ok, conn} = Ch.start_link(hostname: hostname, port: port, database: database)
    {:ok, conn: conn, database: database}
  end

  setup do
    :otel_simple_processor.set_exporter(:otel_exporter_pid, self())
    OpentelemetryCh.setup()
    on_exit(fn -> :telemetry.detach(OpentelemetryCh) end)
    :ok
  end

  test "no literal or insert data of a statement ClickHouse accepts reaches db.query.text, db.query.summary or db.collection.name",
       %{conn: conn, database: database} do
    :rand.seed(:exsss, ExUnit.configuration()[:seed])

    for _ <- 1..@runs do
      {statement, markers, oracle} = statement(database)

      with {:ok, result} <- run(conn, statement),
           outputs = probe(conn, statement),
           [_ | _] = leaked <-
             Enum.filter(markers, fn marker ->
               Enum.any?(outputs, &String.contains?(&1, marker)) and
                 (oracle == :secret or
                    run(conn, String.replace(statement, marker, "qqqqqqq")) != {:ok, result})
             end) do
        flunk("#{inspect(leaked)} leaked from #{inspect(statement)}: #{inspect(outputs)}")
      end
    end
  end

  test "every argument of a table function or engine whose arguments ClickHouse hides is hidden" do
    {:ok, pool} =
      Ch.start_link(
        hostname: Application.fetch_env!(:opentelemetry_ch, :hostname),
        port: Application.fetch_env!(:opentelemetry_ch, :port),
        pool_size: 8
      )

    calls =
      for {table, form} <- [
            {"table_functions", &"SELECT * FROM numbers(1), #{&1}(#{&2})"},
            {"table_engines", &"CREATE TABLE x (a Int) ENGINE = #{&1}(#{&2})"},
            {"database_engines", &"CREATE DATABASE x ENGINE = #{&1}(#{&2})"}
          ],
          [name] <- Ch.query!(pool, "SELECT name FROM system.#{table}").rows,
          do: {name, form}

    secret =
      calls
      |> Task.async_stream(
        fn {name, form} ->
          {name, form, Enum.any?(argument_shapes(), &hidden_by_server?(pool, form.(name, &1)))}
        end,
        max_concurrency: 8,
        timeout: :infinity
      )
      |> Enum.flat_map(fn
        {:ok, {name, form, true}} -> [{name, form}]
        {:ok, {_name, _form, false}} -> []
      end)

    assert ["mysql", "postgresql", "remote", "s3", "url"] --
             Enum.map(secret, &elem(&1, 0)) == []

    names = Enum.map_join(1..8, ", ", &"hunt#{&1}r2")

    for {name, form} <- secret do
      statement = form.(name, names)

      {_, %{"db.query.text": text}} =
        :otel_db_query_text.attributes(statement, nil, :obfuscated, :clickhouse)

      refute text =~ "hunt", "#{inspect(statement)} became #{inspect(text)}"
    end
  end

  defp argument_shapes do
    named =
      "a = 'v', password = 'p', secret_access_key = 's', account_key = 'k', " <>
        "kafka_sasl_password = 'x'"

    [named, "nc, " <> named | for(arity <- 1..8, do: Enum.map_join(1..arity, ", ", &"'v#{&1}'"))]
  end

  defp hidden_by_server?(conn, statement) do
    Enum.any?(["EXPLAIN AST ", "EXPLAIN SYNTAX "], fn explain ->
      case Ch.query(conn, explain <> statement) do
        {:ok, %{rows: rows}} -> Enum.any?(rows, fn [line] -> line =~ "[HIDDEN]" end)
        {:error, _} -> false
      end
    end)
  end

  defp statement(database) do
    markers = for i <- 1..2, do: "hunt" <> <<?a + i>> <> "r2"
    [first, second] = markers

    case :rand.uniform(3) do
      1 ->
        {"SELECT " <>
           Enum.join([pick(pieces(first)), noise(), pick(pieces(second))], pick([", ", " || "])),
         markers, :data}

      2 ->
        {Enum.join([
           pick(heads(database)),
           noise(),
           pick(["", " SETTINGS max_threads = 1 "]),
           noise()
         ]) <> pick(bodies(first, second)), markers, :data}

      3 ->
        {"EXPLAIN AST " <> pick(credentials(first)) <> noise(), [first], :secret}
    end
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

  defp credentials(password) do
    [
      "SELECT * FROM postgresql('localhost:5432', db, t, u, #{password})",
      "SELECT * FROM numbers(1), postgresql('localhost:5432', db, t, u, #{password})",
      "SELECT * FROM numbers(1) AS n, s3('http://localhost/x', key, #{password}) AS s",
      "SELECT * FROM (SELECT 1) AS a, remote('localhost', db, t, u, #{password})",
      "SELECT * FROM `postgresql`('localhost:5432', db, t, u, #{password})",
      "CREATE TABLE x ENGINE = Memory AS SELECT * FROM numbers(1) AS a, s3('http://localhost/x', key, #{password})",
      "BACKUP TABLE t TO Disk('backups', 'b') SETTINGS base_backup = S3('http://localhost/x', key, #{password})",
      "CREATE TABLE x (a Int) ENGINE = MergeTree ORDER BY a SETTINGS #{disk(password)}",
      "ATTACH TABLE x (a Int) ENGINE = MergeTree ORDER BY a SETTINGS #{disk(password)}",
      "ALTER TABLE x MODIFY SETTING #{disk(password)}",
      "SELECT * FROM t JOIN mysql('localhost:3306', db, t, u, #{password}) USING a",
      "SELECT 1 WHERE 1 IN mysql('localhost:3306', db, t, u, #{password})",
      "SELECT * FROM s3('http://localhost/x', key, #{password})",
      "SELECT * FROM mongodb('localhost:27017', db, c, u, #{password}, 'a String')",
      "DESCRIBE TABLE postgresql('localhost:5432', db, t, u, #{password})",
      "INSERT INTO FUNCTION mysql('localhost:3306', db, t, u, #{password}) VALUES (1)",
      "CREATE TABLE x AS mysql('localhost:3306', db, t, u, #{password})",
      "CREATE TABLE x (a String) ENGINE = PostgreSQL('localhost:5432', db, t, u, #{password})",
      "CREATE TABLE x (a String) ENGINE MySQL('localhost:3306', db, t, u, #{password})",
      "CREATE DATABASE x ENGINE = PostgreSQL('localhost:5432', db, u, #{password})",
      "BACKUP TABLE t TO S3('http://localhost/x', key, #{password})",
      dictionary(
        "CLICKHOUSE(HOST 'localhost' PORT 9000 USER u PASSWORD #{password} DB d TABLE t)"
      ),
      dictionary("MYSQL(HOST 'localhost' PORT 3306 USER u PASSWORD #{password} DB d TABLE t)"),
      dictionary(
        "POSTGRESQL(HOST 'localhost' PORT 5432 USER u PASSWORD #{password} DB d TABLE t)"
      ),
      dictionary(
        "MONGODB(HOST 'localhost' PORT 27017 USER u PASSWORD #{password} DB d COLLECTION c)"
      ),
      dictionary("REDIS(HOST 'localhost' PORT 6379 PASSWORD #{password} STORAGE_TYPE 'simple')"),
      dictionary(
        "HTTP(URL 'http://localhost' FORMAT TSV CREDENTIALS(USER u PASSWORD #{password}))"
      )
    ]
  end

  defp disk(password) do
    "disk = disk(type = s3, endpoint = 'http://localhost/b/', access_key_id = key, secret_access_key = #{password})"
  end

  defp dictionary(source) do
    "CREATE DICTIONARY d (id UInt64) PRIMARY KEY id SOURCE(#{source}) LAYOUT(FLAT()) LIFETIME(0)"
  end

  defp heads(database) do
    [
      "INSERT INTO t",
      "insert into t",
      "INSERT INTO TABLE t",
      "INSERT INTO `t`",
      "INSERT INTO t (a, b)",
      "INSERT INTO t(a,b)",
      "INSERT INTO #{database}.t"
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
    Ch.query!(conn, "TRUNCATE TABLE t")

    case Ch.query(conn, statement, [], settings: [async_insert: 0]) do
      {:ok, %{rows: rows}} ->
        %{rows: table} = Ch.query!(conn, "SELECT a, b FROM t ORDER BY a, b")
        {:ok, {rows, table}}

      {:error, _} ->
        :error
    end
  end

  defp probe(conn, statement) do
    Ch.query!(conn, "TRUNCATE TABLE t")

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
