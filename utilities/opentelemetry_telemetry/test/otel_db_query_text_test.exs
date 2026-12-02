defmodule OtelDbQueryTextTest do
  use ExUnit.Case, async: true

  defp obfuscated(sql, dialect \\ :postgresql),
    do: :otel_db_query_text.sql(sql, :obfuscated, dialect)

  test "the mode follows opt_out_attrs, then query_sanitization" do
    assert :otel_db_query_text.mode(%{opt_out_attrs: [], query_sanitization: true}) == :obfuscated
    assert :otel_db_query_text.mode(%{opt_out_attrs: [], query_sanitization: false}) == :plain

    assert :otel_db_query_text.mode(%{
             opt_out_attrs: [:"db.query.text"],
             query_sanitization: false
           }) ==
             :disabled
  end

  test "obfuscated SQL replaces each literal with ?" do
    assert obfuscated("SELECT * FROM users WHERE email = 'ada@example.com' AND age > 42") ==
             "SELECT * FROM users WHERE email = ? AND age > ?"

    assert obfuscated("SELECT 'it''s', E'a\\'b', 2.5, .5, 1e10, 0xFF, $tag$ x $ y $tag$, $$z$$") ==
             "SELECT ?, ?, ?, ?, ?, ?, ?, ?"
  end

  test "ClickHouse strings take backslash escapes, including an escaped newline" do
    assert obfuscated("SELECT 'it''s', 'a\\'b', 'c\\\nd' AND x = 'hunter2'", :clickhouse) ==
             "SELECT ?, ?, ? AND x = ?"
  end

  test "an unterminated literal hides the rest of the statement" do
    assert obfuscated("SELECT * FROM t WHERE a = 'secret AND b = 1") ==
             "SELECT * FROM t WHERE a = ?"

    assert obfuscated("SELECT $q$ secret") == "SELECT ?"
  end

  test "a literal of any length is replaced" do
    statement = "SELECT '" <> String.duplicate("\\a", 2_000_000) <> "' AND x = 'hunter2'"
    assert obfuscated(statement, :clickhouse) == "SELECT ? AND x = ?"

    statement = "SELECT * FROM t WHERE doc = '" <> String.duplicate("secret ", 750_000) <> "'"
    assert obfuscated(statement) == "SELECT * FROM t WHERE doc = ?"
  end

  test "obfuscated SQL keeps identifiers, parameters and comments" do
    sql =
      ~s|SELECT "col 1", "a""b", t2.x, $1, caf\u00e9, a$b FROM t2 /* it's /* 1 */ */ -- don't 2\n| <>
        "WHERE x = $2"

    assert obfuscated(sql) == sql

    sql =
      ~s|SELECT "col 1", `col 2`, `a\\`b`, "a\\"b", t2.x, {id:UInt64}, {$0:String} FROM t2 | <>
        "/* it's /* 1 */ */ -- don't 2\n# it's 3\n#! it's 4\nWHERE x = 1"

    assert obfuscated(sql, :clickhouse) == String.replace_suffix(sql, "1", "?")
  end

  test "no comment, quoted identifier or number the database reads differently exposes a literal" do
    for {dialect, sql, text} <- [
          {:postgresql, "SELECT /* /* */ ' */ 1 FROM t WHERE pw = 'FROM hunter2'",
           "SELECT /* /* */ ' */ ? FROM t WHERE pw = ?"},
          {:clickhouse, "SELECT /* /* */ ' */ 1 FROM t WHERE pw = 'FROM hunter2'",
           "SELECT /* /* */ ' */ ? FROM t WHERE pw = ?"},
          {:clickhouse, "SELECT 1 # it's a note\nFROM t WHERE pw = 'FROM hunter2'",
           "SELECT ? # it's a note\nFROM t WHERE pw = ?"},
          {:clickhouse, "SELECT 1 #! it's a note\nFROM t WHERE pw = 'FROM hunter2'",
           "SELECT ? #! it's a note\nFROM t WHERE pw = ?"},
          {:clickhouse, ~s|SELECT 1 AS "a\\"b", 'hunter2' AS "c"|,
           ~s|SELECT ? AS "a\\"b", ? AS "c"|},
          {:clickhouse, "SELECT 1 AS `a\\`b`, 'hunter2' AS `c`", "SELECT ? AS `a\\`b`, ? AS `c`"},
          {:postgresql, "SELECT * FROM t WHERE x = $\u00e9$ FROM hunter2 $\u00e9$",
           "SELECT * FROM t WHERE x = ?"},
          {:postgresql, "SELECT * FROM t WHERE ssn = 123_45_6789",
           "SELECT * FROM t WHERE ssn = ?"},
          {:postgresql, "SELECT 0b1011, 0o777, 0x_FF, 1e-5, .5", "SELECT ?, ?, ?, ?, ?"},
          {:clickhouse, "SELECT 1_000_000, 0b1011", "SELECT ?, ?"}
        ] do
      assert obfuscated(sql, dialect) == text
    end
  end

  defp outputs(sql, dialect) do
    {attributes, text} = :otel_db_query_text.attributes(sql, nil, :obfuscated, dialect)

    [
      text[:"db.query.text"],
      attributes[:"db.query.summary"],
      attributes[:"db.collection.name"]
    ]
  end

  test "no ClickHouse comment, heredoc tag or number the lexer reads differently exposes a literal" do
    for {dialect, sql, secret, text} <- [
          {:clickhouse, "SELECT 1 // '\n, 'FROM hunter2'", "hunter2", "SELECT ? // '\n, ?"},
          {:clickhouse, "SELECT 1 // it's a comment\n, 'secret'", "secret",
           "SELECT ? // it's a comment\n, ?"},
          {:clickhouse,
           "SELECT $a, $b, '$a, $' AS c, 'FROM hunter2' AS d FROM (SELECT 1 AS $a, 2 AS $b)",
           "hunter2", "SELECT $a, $b, ? AS c, ? AS d FROM (SELECT ? AS $a, ? AS $b)"},
          {:clickhouse, "SELECT 0x1e--'\n, 'hunter2' AS c", "hunter2", "SELECT ?--'\n, ? AS c"},
          {:postgresql, "SELECT 0x1e--'\n, 'hunter2' AS c", "hunter2", "SELECT ?--'\n, ? AS c"},
          {:clickhouse, "SELECT x'4\\' , 'hunter2' --'", "hunter2", "SELECT ?"}
        ] do
      assert obfuscated(sql, dialect) == text

      for output <- outputs(sql, dialect), output != nil do
        refute output =~ secret
      end
    end
  end

  test "a ClickHouse INSERT's data after VALUES or FORMAT is hidden, as its format reader reads it" do
    for {sql, text, summary, collection} <- [
          {"INSERT INTO t FORMAT TSV\nhunter2\tx\n", "INSERT INTO t FORMAT TSV\n?", "INSERT t",
           "t"},
          {"INSERT INTO t FORMAT TSV\nfrom\thunter2\n", "INSERT INTO t FORMAT TSV\n?", "INSERT t",
           "t"},
          {~s|INSERT INTO t SETTINGS async_insert = 0 FORMAT JSONEachRow {"a":"hunter2","b":"x"}|,
           "INSERT INTO t SETTINGS async_insert = ? FORMAT JSONEachRow ?", "INSERT t", "t"},
          {~s|INSERT INTO t (a, b) format CSV "hunter2",x|, "INSERT INTO t (a, b) format CSV ?",
           "INSERT t", "t"},
          {"insert into t values ('a', 'b'); hunter2 is here", "insert into t values ?",
           "INSERT t", "t"},
          {"INSERT INTO t SELECT * FROM input('a String, b String') FORMAT TSV\nhunter2\tx\n",
           "INSERT INTO t SELECT * FROM input(?) FORMAT TSV\n?", "INSERT t SELECT input", nil},
          {"EXPLAIN AST INSERT INTO t FORMAT TSV\nhunter2\tx\n",
           "EXPLAIN AST INSERT INTO t FORMAT TSV\n?", "INSERT t", "t"}
        ] do
      assert outputs(sql, :clickhouse) == [text, summary, collection]
    end
  end

  test "a ClickHouse INSERT INTO FUNCTION names the table function" do
    assert outputs("INSERT INTO FUNCTION null('a String') VALUES ('hunter2')", :clickhouse) ==
             ["INSERT INTO FUNCTION null(?) VALUES ?", "INSERT null", "null"]

    assert outputs(
             "INSERT INTO TABLE FUNCTION null('a String, b String') FORMAT TSV\nfrom\thunter2\n",
             :clickhouse
           ) == ["INSERT INTO TABLE FUNCTION null(?) FORMAT TSV\n?", "INSERT null", "null"]

    assert summary("INSERT INTO function (a) VALUES (1)") == {"INSERT function", ["function"]}
  end

  test "ClickHouse statements are split as Lexer.cpp splits them" do
    for {sql, text} <- [
          {"SELECT $a$it's$a$, $$x$$, $a, $1, $", "SELECT ?, ?, $a, $1, $"},
          {"SELECT x.1.1, (1, 2).2, 1e5x, 0x1p-2, 1_000.5e+3",
           "SELECT x.?.?, (?, ?).?, 1e5x, ?, ?"},
          {".5 + 1", "? + ?"},
          {"SELECT ‘it’, “a b”, 1 − 2, x", "SELECT ?, “a b”, ? − ?, x"},
          {"SELECT 1 & hunter2", "SELECT ? ?"},
          {"SELECT 1 ! hunter2", "SELECT ? ?"}
        ] do
      assert obfuscated(sql, :clickhouse) == text
    end
  end

  test "Postgres bit, hex and Unicode strings are one literal, and junk after a number hides the rest" do
    assert obfuscated("SELECT B'1\\' , X'1F', U&'d\\0061t', E'a\\nb', t.1") ==
             "SELECT ? , ?, ?, ?, t?"

    assert obfuscated("SELECT 0x1g, 'hunter2'") == "SELECT ?"
    assert obfuscated("SELECT $1abc, 'hunter2'") == "SELECT ?"
    assert obfuscated("SELECT 1$a$ hunter2 $a$") == "SELECT ?"
  end

  test "a literal running to the end of the statement is replaced, even after a backslash" do
    assert obfuscated("SELECT * FROM t WHERE pw = 'hunter2\\", :clickhouse) ==
             "SELECT * FROM t WHERE pw = ?"

    assert obfuscated("SELECT * FROM t WHERE pw = E'hunter2\\") == "SELECT * FROM t WHERE pw = ?"
    assert obfuscated("SELECT * FROM t WHERE pw = \"hunter2") == "SELECT * FROM t WHERE pw = ?"
    assert obfuscated("SELECT 1 /* hunter2 /* */", :clickhouse) == "SELECT ? ?"
  end

  test "Postgres strings expose no literal whether or not standard_conforming_strings is on" do
    assert obfuscated("SELECT 'it\\'s', 'hunter2'") == "SELECT ?"
    assert obfuscated("SELECT 'C:\\' AND password = 'hunter2'") == "SELECT ?"

    assert obfuscated("SELECT 'C:\\\\', 'a\\b' AND password = 'hunter2'") ==
             "SELECT ?, ? AND password = ?"
  end

  test "a backslash byte that may end a client-encoded character, as in SJIS, hides the rest" do
    for {sql, text} <- [
          {<<"SELECT length(E'", 0x83, 0x5C, "') AS a, 'hunter2' AS b, 'x' AS c">>,
           "SELECT length(?"},
          {<<"SELECT '", 0x83, 0x5C, 0x5C, "' AS a, hunter2 --'">>, "SELECT ?"}
        ] do
      assert {%{"db.query.summary": "SELECT"}, %{"db.query.text": ^text}} =
               :otel_db_query_text.attributes(sql, nil, :obfuscated, :postgresql)
    end

    assert obfuscated("SELECT E'caf\u00e9\\n', 'hunter2'") == "SELECT ?"
    assert obfuscated("SELECT E'\\n\u00e9', 'hunter2'") == "SELECT ?, ?"
  end

  test "text the lexer does not recognise hides the rest of the statement" do
    assert obfuscated("SELECT 1 \\ 'it''s' hunter2") == "SELECT ? ?"
    assert obfuscated("SELECT {x} hunter2") == "SELECT ?"
    assert obfuscated("SELECT 1 #x, hunter2", :clickhouse) == "SELECT ? ?"
    assert obfuscated("SELECT caf\u00e9, hunter2", :clickhouse) == "SELECT caf?"
  end

  test "text is cut to its first 2048 bytes without splitting a character" do
    text = :otel_db_query_text.sql(String.duplicate("é", 2_000), :plain, :postgresql)

    assert byte_size(text) == 2048
    assert String.valid?(text)
    assert :otel_db_query_text.truncate("short") == "short"
    assert byte_size(:otel_db_query_text.truncate("a" <> String.duplicate("é", 2_000))) == 2047
  end

  defp summary(sql), do: :otel_db_query_text.summary(sql, :postgresql)

  test "a summary names every operation and the tables it touches, in order" do
    assert summary(~s|SELECT o0."id" FROM "oban_jobs" AS o0 WHERE o0."state" = $1|) ==
             {"SELECT oban_jobs", ["oban_jobs"]}

    assert summary(
             "INSERT INTO shipping_details (order_id, address) SELECT order_id, address FROM orders WHERE order_id = 1"
           ) ==
             {"INSERT shipping_details SELECT orders", ["orders", "shipping_details"]}

    assert summary("SELECT * FROM songs s, artists a WHERE s.artist_id = a.id") ==
             {"SELECT songs artists", ["artists", "songs"]}

    assert summary("select * from songs join public.artists on artists.id = songs.artist_id") ==
             {"SELECT songs public.artists", ["public.artists", "songs"]}

    assert summary("UPDATE users SET name = 'FROM x' WHERE id = 1") == {"UPDATE users", ["users"]}

    assert summary("DELETE FROM users WHERE id IN (SELECT id FROM banned)") ==
             {"DELETE users SELECT banned", ["banned", "users"]}
  end

  test "a summary skips subqueries, comments and literals that look like tables" do
    assert summary("SELECT count(*) FROM (SELECT 1 FROM t) AS sub") == {"SELECT SELECT t", ["t"]}
    assert summary("/* FROM a */ SELECT 'FROM b' -- FROM c\n FROM d") == {"SELECT d", ["d"]}

    assert summary("SELECT * FROM generate_series(1, 10)") ==
             {"SELECT generate_series", ["generate_series"]}
  end

  test "a summary reads the statement as obfuscation does, so it names no literal as a table" do
    assert summary("SELECT /* /* */ FROM hunter2 */ 1 FROM t") == {"SELECT t", ["t"]}
    assert summary("SELECT 'it\\'s FROM hunter2', 1 FROM t") == {"SELECT", []}
    assert summary("SELECT * FROM café") == {"SELECT café", ["café"]}

    assert :otel_db_query_text.summary("SELECT 1 # FROM hunter2\nFROM t", :clickhouse) ==
             {"SELECT t", ["t"]}

    assert :otel_db_query_text.summary(~s|SELECT "a\\" FROM hunter2" FROM t|, :clickhouse) ==
             {"SELECT t", ["t"]}

    assert :otel_db_query_text.attributes(
             "SELECT 'a\\', 1 FROM hunter2 --'",
             nil,
             :disabled,
             :postgresql
           ) ==
             {%{"db.query.summary": "SELECT"}, %{}}
  end

  test "a summary names statements that touch no table" do
    assert summary("BEGIN") == {"BEGIN", []}
    assert summary("SELECT 1") == {"SELECT", []}
    assert summary("TRUNCATE TABLE events") == {"TRUNCATE events", ["events"]}
    assert summary("COPY users FROM STDIN") == {"COPY users", ["users"]}
    assert summary("WITH x AS (SELECT 1) SELECT * FROM x") == {"SELECT SELECT x", ["x"]}
    assert summary("EXPLAIN") == {:undefined, []}
  end

  test "a summary is cut to 255 bytes" do
    tables = Enum.map_join(1..100, ", ", &"table_#{&1}")
    assert {summary, _tables} = summary("SELECT * FROM " <> tables)
    assert byte_size(summary) == 255
  end

  test "attributes name the collection only when the statement names one table, as written there" do
    assert :otel_db_query_text.attributes(
             "SELECT * FROM users WHERE id = 1",
             "users",
             :obfuscated,
             :postgresql
           ) ==
             {%{"db.query.summary": "SELECT users", "db.collection.name": "users"},
              %{"db.query.text": "SELECT * FROM users WHERE id = ?"}}

    assert :otel_db_query_text.attributes(
             ~s(SELECT * FROM "other"."users"),
             "users",
             :disabled,
             :postgresql
           ) ==
             {%{"db.query.summary": "SELECT other.users", "db.collection.name": "other.users"},
              %{}}

    assert :otel_db_query_text.attributes("SELECT 1", "users", :disabled, :postgresql) ==
             {%{"db.query.summary": "SELECT", "db.collection.name": "users"}, %{}}

    assert :otel_db_query_text.attributes(
             "SELECT * FROM a JOIN b ON a.id = b.id",
             "a",
             :disabled,
             :postgresql
           ) ==
             {%{"db.query.summary": "SELECT a b"}, %{}}

    assert :otel_db_query_text.attributes("VALUES (1)", nil, :plain, :postgresql) ==
             {%{}, %{"db.query.text": "VALUES (1)"}}
  end

  test "a statement that is not valid UTF-8 still gets its attributes" do
    statement = <<"SELECT * FROM t WHERE name = '", 0xFF, "'">>

    assert {%{"db.query.summary": "SELECT t"}, %{"db.query.text": text}} =
             :otel_db_query_text.attributes(statement, nil, :obfuscated, :postgresql)

    assert text == "SELECT * FROM t WHERE name = ?"
  end

  test "obfuscation time grows linearly with the number of literals" do
    in_list = fn n ->
      "SELECT * FROM t WHERE id IN (" <> Enum.map_join(1..n, ",", &"#{&1}") <> ")"
    end

    small = in_list.(10_000)
    large = in_list.(160_000)
    small_work = reductions(fn -> obfuscated(small) end)
    large_work = reductions(fn -> obfuscated(large) end)

    assert large_work / small_work < 2 * 16,
           "#{small_work} reductions for 10k literals, #{large_work} for 160k"
  end

  test "ClickHouse time grows linearly with the number of dollar signs" do
    for word <- [&"$a#{&1}", &"$a#{&1}$"] do
      statement = fn n -> "SELECT " <> Enum.map_join(1..n, " ", word) end

      small_work = reductions(fn -> obfuscated(statement.(4_000), :clickhouse) end)
      large_work = reductions(fn -> obfuscated(statement.(64_000), :clickhouse) end)

      assert large_work / small_work < 2 * 16,
             "#{small_work} reductions for 4k, #{large_work} for 64k"
    end
  end

  defp reductions(fun) do
    {:reductions, before} = Process.info(self(), :reductions)
    fun.()
    {:reductions, after_call} = Process.info(self(), :reductions)
    after_call - before
  end
end
