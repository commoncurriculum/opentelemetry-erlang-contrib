defmodule OtelDbQueryTextTest do
  use ExUnit.Case, async: true

  defp outputs(sql, database \\ :postgresql, source \\ nil) do
    {attributes, text} = :otel_db_query_text.attributes(sql, source, :obfuscated, database)

    [
      text[:"db.query.text"],
      attributes[:"db.query.summary"],
      attributes[:"db.collection.name"]
    ]
  end

  defp obfuscated(sql, database \\ :postgresql), do: hd(outputs(sql, database))

  defp summary(sql, database \\ :postgresql), do: Enum.at(outputs(sql, database), 1)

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

  test "a literal of any length is replaced, and so is the text after it" do
    statement = "SELECT '" <> String.duplicate("\\a", 2_000_000) <> "' AND x = hunter2"
    assert obfuscated(statement, :clickhouse) == "SELECT ??"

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
    for {database, sql, text} <- [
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
      assert obfuscated(sql, database) == text
    end
  end

  test "no ClickHouse comment, heredoc tag or number the lexer reads differently exposes a literal" do
    for {database, sql, secret, text} <- [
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
      assert obfuscated(sql, database) == text

      for output <- outputs(sql, database), output != nil do
        refute output =~ secret
      end
    end
  end

  test "a ClickHouse INSERT's data after VALUES or FORMAT is hidden, as its format reader reads it" do
    for {sql, text, summary} <- [
          {"INSERT INTO t FORMAT TSV\nhunter2\tx\n", "INSERT INTO t FORMAT TSV\n?", "INSERT t"},
          {"INSERT INTO t FORMAT TSV\nfrom\thunter2\n", "INSERT INTO t FORMAT TSV\n?",
           "INSERT t"},
          {~s|INSERT INTO t SETTINGS async_insert = 0 FORMAT JSONEachRow {"a":"hunter2","b":"x"}|,
           "INSERT INTO t SETTINGS async_insert = ? FORMAT JSONEachRow ?", "INSERT t"},
          {~s|INSERT INTO t (a, b) format CSV "hunter2",x|, "INSERT INTO t (a, b) format CSV ?",
           "INSERT t"},
          {"insert into t values ('a', 'b'); hunter2 is here", "insert into t values ?",
           "insert t"},
          {"INSERT INTO t SELECT * FROM input('a String, b String') FORMAT TSV\nhunter2\tx\n",
           "INSERT INTO t SELECT * FROM input(?) FORMAT TSV\n?", "INSERT t SELECT input"},
          {"EXPLAIN AST INSERT INTO t FORMAT TSV\nhunter2\tx\n",
           "EXPLAIN AST INSERT INTO t FORMAT TSV\n?", "INSERT t"}
        ] do
      assert outputs(sql, :clickhouse) == [text, summary, nil]
    end
  end

  test "a ClickHouse INSERT ... SELECT may call the values and format table functions" do
    assert obfuscated(
             "INSERT INTO t (a, b) SELECT * FROM values('a String, b String', ('x', 'hunter2'))",
             :clickhouse
           ) == "INSERT INTO t (a, b) SELECT * FROM values(?, (?, ?))"

    assert obfuscated(
             "INSERT INTO t (a, b) SELECT * FROM format(CSV, 'a String, b String', 'y,hunter2')",
             :clickhouse
           ) == "INSERT INTO t (a, b) SELECT * FROM format(CSV, ?, ?)"
  end

  test "a heredoc in a ClickHouse INSERT before its data hides the rest, wherever it closes" do
    rows = String.duplicate("x\tfiller\n", 30_000)
    sql = "INSERT INTO d ($a$b, c) FORMAT TSV\n" <> rows <> "y\t$a$\nhunter2\tFROM secret_tbl\n"

    assert outputs(sql, :clickhouse) == ["INSERT INTO d (?", "INSERT d", nil]
    assert obfuscated("SELECT $a$hunter2$a$ AS b", :clickhouse) == "SELECT ? AS b"
  end

  test "a ClickHouse INSERT INTO FUNCTION names the table function" do
    assert outputs("INSERT INTO FUNCTION null('a String') VALUES ('hunter2')", :clickhouse) ==
             ["INSERT INTO FUNCTION null(?) VALUES ?", "INSERT null", nil]

    assert outputs(
             "INSERT INTO TABLE FUNCTION null('a String, b String') FORMAT TSV\nfrom\thunter2\n",
             :clickhouse
           ) == ["INSERT INTO TABLE FUNCTION null(?) FORMAT TSV\n?", "INSERT null", nil]

    assert summary("INSERT INTO function (a) VALUES (1)", :clickhouse) == "INSERT function"
  end

  test "ClickHouse statements are split as Lexer.cpp splits them" do
    for {sql, text} <- [
          {"SELECT $a$it's$a$, $$x$$, $a, $1, $", "SELECT ?, ?, $a, $1, $"},
          {"SELECT x.1.1, (1, 2).2, 1e5x, 0x1p-2, 1_000.5e+3",
           "SELECT x.?.?, (?, ?).?, 1e5x, ?, ?"},
          {".5 + 1", "? + ?"},
          {"SELECT ‘it’, “a b”, 1 − 2, x", "SELECT ?, “a b”, ? − ?, x"},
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
      assert outputs(sql) == [text, "SELECT", nil]
    end

    assert obfuscated("SELECT E'caf\u00e9\\n', 'hunter2'") == "SELECT ?"
    assert obfuscated("SELECT E'\\n\u00e9', 'hunter2'") == "SELECT ?, ?"
  end

  test "a Postgres configuration parameter's value is hidden, as SET reads a bare name as one" do
    for {sql, text} <- [
          {"SET app.key = hunter2", "SET app.key = ?"},
          {~s|SET LOCAL app.key TO "hunter2"|, "SET LOCAL app.key TO ?"},
          {~s|SET SESSION "app"."key" = 'hunter2'|, ~s|SET SESSION "app"."key" = ?|},
          {"BEGIN; SET app.key = hunter2", "BEGIN; SET app.key = ?"}
        ] do
      assert obfuscated(sql) == text
    end

    assert obfuscated("UPDATE t SET b = 1 WHERE a = 2") == "UPDATE t SET b = ? WHERE a = ?"
  end

  test "SET ROLE, SESSION AUTHORIZATION and TIME ZONE hide their value" do
    for {sql, text} <- [
          {"SET ROLE postgres", "SET ROLE ?"},
          {"SET SESSION AUTHORIZATION postgres", "SET SESSION AUTHORIZATION ?"},
          {"SET TIME ZONE UTC", "SET TIME ?"}
        ] do
      assert obfuscated(sql) == text
    end
  end

  test "a SET after the start of a statement hides everything after the parameter's name" do
    for {sql, text} <- [
          {"ALTER DATABASE d SET ROLE hunter2", "ALTER DATABASE d SET ROLE ?"},
          {"ALTER ROLE r IN DATABASE d SET ROLE hunter2",
           "ALTER ROLE r IN DATABASE d SET ROLE ?"},
          {"ALTER ROLE r SET SESSION AUTHORIZATION hunter2",
           "ALTER ROLE r SET SESSION AUTHORIZATION ?"},
          {"CREATE FUNCTION f() RETURNS int SET ROLE hunter2 AS 'SELECT 1' LANGUAGE sql",
           "CREATE FUNCTION f() RETURNS int SET ROLE ?"},
          {"ALTER FUNCTION f() SET app.key FROM CURRENT", "ALTER FUNCTION f() SET app.key ?"},
          {"ALTER TABLE t ALTER COLUMN c SET DEFAULT hunter2",
           "ALTER TABLE t ALTER COLUMN c SET DEFAULT ?"}
        ] do
      assert obfuscated(sql) == text
    end
  end

  test "a name update is not an UPDATE, so a configuration parameter SET after it is hidden" do
    for {sql, text} <- [
          {"ALTER FUNCTION update SET app.key = hunter2",
           "ALTER FUNCTION update SET app.key = ?"},
          {"ALTER FUNCTION s.update SET app.key = hunter2",
           "ALTER FUNCTION s.update SET app.key = ?"},
          {"ALTER FUNCTION update() SET app.key TO hunter2",
           "ALTER FUNCTION update() SET app.key TO ?"},
          {"ALTER ROLE update SET app.key = hunter2", "ALTER ROLE update SET app.key = ?"},
          {"ALTER DATABASE update SET app.key = hunter2", "ALTER DATABASE update SET app.key = ?"}
        ] do
      assert obfuscated(sql) == text
    end

    for {sql, text} <- [
          {"WITH x AS (UPDATE u SET a = b RETURNING *) UPDATE t SET b = c",
           "WITH x AS (UPDATE u SET a = b RETURNING *) UPDATE t SET b = c"},
          {"INSERT INTO t (a) VALUES (1) ON CONFLICT (a) DO UPDATE SET b = EXCLUDED.b",
           "INSERT INTO t (a) VALUES (?) ON CONFLICT (a) DO UPDATE SET b = EXCLUDED.b"},
          {"MERGE INTO t USING u ON t.a = u.a WHEN MATCHED THEN UPDATE SET b = u.b",
           "MERGE INTO t USING u ON t.a = u.a WHEN MATCHED THEN UPDATE SET b = u.b"}
        ] do
      assert obfuscated(sql) == text
    end
  end

  test "every argument of a ClickHouse table function, engine or dictionary source is a value" do
    for {sql, text} <- [
          {"SELECT * FROM postgresql('localhost:5432', db, rv, postgres, hunter2)",
           "SELECT * FROM postgresql(?, ?, ?, ?, ?)"},
          {"SELECT * FROM t JOIN mysql('localhost:3306', db, t, u, hunter2) USING a",
           "SELECT * FROM t JOIN mysql(?, ?, ?, ?, ?) USING a"},
          {"SELECT * FROM numbers(10) WHERE number IN mysql('localhost:3306', db, t, u, hunter2)",
           "SELECT * FROM numbers(?) WHERE number IN mysql(?, ?, ?, ?, ?)"},
          {"INSERT INTO FUNCTION mysql('localhost:3306', db, t, u, hunter2) VALUES (1)",
           "INSERT INTO FUNCTION mysql(?, ?, ?, ?, ?) VALUES ?"},
          {"DESCRIBE TABLE postgresql('localhost:5432', db, t, u, hunter2)",
           "DESCRIBE TABLE postgresql(?, ?, ?, ?, ?)"},
          {"CREATE TABLE x AS mysql('localhost:3306', db, t, u, hunter2)",
           "CREATE TABLE x AS mysql(?, ?, ?, ?, ?)"},
          {"CREATE TABLE x (a String) ENGINE = PostgreSQL('localhost:5432', db, t, u, hunter2)",
           "CREATE TABLE x (a String) ENGINE = PostgreSQL(?, ?, ?, ?, ?)"},
          {"CREATE DATABASE x ENGINE = PostgreSQL('localhost:5432', db, u, hunter2)",
           "CREATE DATABASE x ENGINE = PostgreSQL(?, ?, ?, ?)"},
          {"CREATE DICTIONARY d (id UInt64) PRIMARY KEY id SOURCE(CLICKHOUSE(HOST 'localhost' PORT 9000 USER default PASSWORD hunter2 DB x TABLE src)) LAYOUT(FLAT()) LIFETIME(0)",
           "CREATE DICTIONARY d (id UInt64) PRIMARY KEY id SOURCE(?(? ? ? ? ? ? ? ? ? ? ? ?)) LAYOUT(FLAT()) LIFETIME(?)"},
          {"BACKUP TABLE t TO S3('http://x/y', keyid, hunter2)", "BACKUP TABLE t TO S3(?, ?, ?)"}
        ] do
      assert obfuscated(sql, :clickhouse) == text
    end

    assert outputs(
             "SELECT * FROM postgresql('localhost:5432', db, rv, postgres, hunter2)",
             :clickhouse
           ) ==
             ["SELECT * FROM postgresql(?, ?, ?, ?, ?)", "SELECT postgresql", nil]

    assert obfuscated("SELECT count(id), a AS b FROM t AS z WHERE a IN (1, b)", :clickhouse) ==
             "SELECT count(id), a AS b FROM t AS z WHERE a IN (?, b)"
  end

  test "a ClickHouse call's arguments are hidden by its name, wherever it is" do
    for {sql, text} <- [
          {"SELECT * FROM numbers(1), postgresql('localhost:5432', db, t, u, hunter2)",
           "SELECT * FROM numbers(?), postgresql(?, ?, ?, ?, ?)"},
          {"SELECT * FROM numbers(1) AS n, s3('http://h/b/x', key, hunter2) AS s",
           "SELECT * FROM numbers(?) AS n, s3(?, ?, ?) AS s"},
          {"SELECT * FROM (SELECT 1), remote('h', db, t, u, hunter2)",
           "SELECT * FROM (SELECT ?), remote(?, ?, ?, ?, ?)"},
          {"CREATE TABLE x ENGINE = Memory AS SELECT * FROM numbers(1) AS a, s3('http://h/b/x', key, hunter2)",
           "CREATE TABLE x ENGINE = Memory AS SELECT * FROM numbers(?) AS a, s3(?, ?, ?)"},
          {"SELECT * FROM `mysql`('h', db, t, u, hunter2), \"S3\"('h', key, hunter2)",
           "SELECT * FROM `mysql`(?, ?, ?, ?, ?), \"S3\"(?, ?, ?)"},
          {"SELECT * FROM `my\\sql`('h', db, t, u, hunter2)",
           "SELECT * FROM `my\\sql`(?, ?, ?, ?, ?)"},
          {"SELECT encrypt('aes-256-ofb', plaintext, hunter2)", "SELECT encrypt(?, ?, ?)"},
          {"SELECT * FROM s3('h', key, hunter2)(hunter3)", "SELECT * FROM s3(?, ?, ?)(?)"},
          {"BACKUP TABLE t TO Disk('backups', 'b2') SETTINGS base_backup = S3('http://h/b/x', key, hunter2)",
           "BACKUP TABLE t TO Disk(?, ?) SETTINGS base_backup = S3(?, ?, ?)"},
          {"CREATE TABLE x (a Int) ENGINE = MergeTree ORDER BY a SETTINGS disk = disk(type = s3, endpoint = 'http://h/b/', access_key_id = key, secret_access_key = hunter2)",
           "CREATE TABLE x (a Int) ENGINE = MergeTree ORDER BY a SETTINGS disk = disk(? = ?, ? = ?, ? = ?, ? = ?)"},
          {"ATTACH TABLE x (a Int) ENGINE = MergeTree ORDER BY a SETTINGS disk = disk(type = s3, secret_access_key = hunter2)",
           "ATTACH TABLE x (a Int) ENGINE = MergeTree ORDER BY a SETTINGS disk = disk(? = ?, ? = ?)"},
          {"ALTER TABLE x MODIFY SETTING disk = disk(type = s3, secret_access_key = hunter2)",
           "ALTER TABLE x MODIFY SETTING disk = disk(? = ?, ? = ?)"}
        ] do
      assert obfuscated(sql, :clickhouse) == text
    end
  end

  test "the arguments of a ClickHouse call that takes no secret keep their names" do
    for sql <- [
          "SELECT CAST(x AS Tuple(a String, b UInt8)) FROM t",
          "SELECT * FROM t WHERE (a, b) IN tuple(c, d)",
          "SELECT trim(BOTH ' ' FROM s) FROM t",
          "SELECT * FROM numbers(n) AS s3, merge(db, regexp)"
        ] do
      assert obfuscated(sql, :clickhouse) == String.replace(sql, "' '", "?")
    end
  end

  test "text the lexer does not recognise hides the rest of the statement" do
    assert obfuscated("SELECT 1 \\ 'it''s' hunter2") == "SELECT ? ?"
    assert obfuscated("SELECT {x} hunter2") == "SELECT ?"
    assert obfuscated("SELECT 1 #x, hunter2", :clickhouse) == "SELECT ? ?"
    assert obfuscated("SELECT caf\u00e9, hunter2", :clickhouse) == "SELECT caf?"
  end

  test "text is cut to its first 2048 bytes without splitting a character" do
    {_, %{"db.query.text": text}} =
      :otel_db_query_text.attributes(String.duplicate("é", 2_000), nil, :plain, :postgresql)

    assert byte_size(text) == 2048
    assert String.valid?(text)
    assert :otel_db_query_text.truncate("short") == "short"
    assert byte_size(:otel_db_query_text.truncate("a" <> String.duplicate("é", 2_000))) == 2047
  end

  test "a summary names every operation and target in order, as written" do
    for {sql, summary} <- [
          {~s|SELECT o0."id" FROM "oban_jobs" AS o0 WHERE o0."state" = $1|,
           ~s|SELECT "oban_jobs"|},
          {"INSERT INTO shipping_details (order_id, address) SELECT order_id, address FROM orders WHERE order_id = 1",
           "INSERT shipping_details SELECT orders"},
          {"SELECT * FROM songs s, artists a WHERE s.artist_id = a.id", "SELECT songs artists"},
          {"select * from songs join public.artists on artists.id = songs.artist_id",
           "select songs public.artists"},
          {~s|SELECT * FROM "song list", "Artists"|, ~s|SELECT "song list" "Artists"|},
          {"UPDATE users SET name = 'FROM x' WHERE id = 1", "UPDATE users"},
          {"DELETE FROM users WHERE id IN (SELECT id FROM banned)", "DELETE users SELECT banned"},
          {"SELECT count(*) FROM (SELECT 1 FROM t) AS sub", "SELECT SELECT t"},
          {"/* FROM a */ SELECT 'FROM b' -- FROM c\n FROM d", "SELECT d"},
          {"SELECT * FROM generate_series(1, 3) g, t", "SELECT generate_series t"},
          {"WITH x AS (DELETE FROM u RETURNING *) INSERT INTO songs SELECT * FROM x",
           "DELETE u INSERT songs SELECT x"},
          {"DELETE FROM u USING songs WHERE u.a = songs.id", "DELETE u songs"},
          {"EXPLAIN (ANALYZE) UPDATE t SET b = 1", "UPDATE t"},
          {"COPY (SELECT * FROM t) TO STDOUT", "COPY SELECT t"},
          {"CALL proc(1)", "CALL proc"}
        ] do
      assert summary(sql) == summary
    end
  end

  test "a summary names no operation for a locking clause, an upsert or a MERGE's actions" do
    oban_fetch =
      ~s|UPDATE "public"."oban_jobs" AS o0 SET "state" = $$executing$$ FROM (SELECT ss0."id" AS "id" | <>
        ~s|FROM "public"."oban_jobs" AS ss0 WHERE (ss0."state" = 'available') AND (ss0."queue" = 'default') | <>
        ~s|ORDER BY ss0."id" LIMIT 5 FOR UPDATE SKIP LOCKED) AS s1 WHERE (o0."id" = s1."id") RETURNING o0."id"|

    for {sql, summary} <- [
          {oban_fetch, ~s|UPDATE "public"."oban_jobs" SELECT "public"."oban_jobs"|},
          {"INSERT INTO t (a) VALUES (1) ON CONFLICT (a) DO UPDATE SET b = EXCLUDED.b",
           "INSERT t"},
          {"MERGE INTO t USING u ON t.a = u.a WHEN MATCHED THEN UPDATE SET b = u.b WHEN NOT MATCHED THEN INSERT (a) VALUES (u.a)",
           "MERGE t u"},
          {"MERGE INTO t USING u ON t.a = u.a WHEN MATCHED THEN DELETE", "MERGE t u"}
        ] do
      assert summary(sql) == summary
    end
  end

  test "a summary names no table for FROM or JOIN inside an expression" do
    assert summary(
             "SELECT extract(year FROM ts), trim(both 'x' FROM s), a IS DISTINCT FROM b, a IS NOT DISTINCT FROM b FROM t"
           ) == "SELECT t"

    assert summary("SELECT trim(BOTH ' ' FROM a) FROM t FORMAT Null", :clickhouse) == "SELECT t"

    assert summary("SELECT s FROM t ARRAY JOIN arr AS s LEFT ARRAY JOIN arr AS s2", :clickhouse) ==
             "SELECT t"
  end

  test "a summary names every table a DDL statement lists, and an index's table" do
    for {database, sql, summary} <- [
          {:postgresql, "TRUNCATE u, songs", "TRUNCATE u songs"},
          {:postgresql, "TRUNCATE TABLE ONLY u, songs RESTART IDENTITY", "TRUNCATE u songs"},
          {:postgresql, "DROP TABLE IF EXISTS u, songs CASCADE", "DROP u songs"},
          {:postgresql, "CREATE UNIQUE INDEX IF NOT EXISTS t_b ON ONLY t (b)", "CREATE t"},
          {:postgresql, "CREATE INDEX ON t (s)", "CREATE t"},
          {:clickhouse, "ALTER TABLE t UPDATE b = 'z' WHERE a = 'x'", "ALTER t"},
          {:clickhouse, "ALTER TABLE t DELETE WHERE a = 'q'", "ALTER t"},
          {:clickhouse, "SELECT * FROM t AS t1 JOIN t AS t2 USING a", "SELECT t t"},
          {:clickhouse, "OPTIMIZE TABLE t FINAL", "OPTIMIZE t"}
        ] do
      assert summary(sql, database) == summary
    end
  end

  test "a summary reads the statement as obfuscation does, so it names no literal as a table" do
    assert summary("SELECT /* /* */ FROM hunter2 */ 1 FROM t") == "SELECT t"
    assert summary("SELECT 'it\\'s FROM hunter2', 1 FROM t") == "SELECT"
    assert summary("SELECT * FROM café") == "SELECT café"
    assert summary("SELECT 1 # FROM hunter2\nFROM t", :clickhouse) == "SELECT t"
    assert summary(~s|SELECT "a\\" FROM hunter2" FROM t|, :clickhouse) == ~s|SELECT t|

    assert :otel_db_query_text.attributes(
             "SELECT 'a\\', 1 FROM hunter2 --'",
             nil,
             :disabled,
             :postgresql
           ) ==
             {%{"db.query.summary": "SELECT"}, %{}}
  end

  test "a summary names statements that touch no table" do
    assert summary("BEGIN") == "BEGIN"
    assert summary("SELECT 1") == "SELECT"
    assert summary("TRUNCATE TABLE events") == "TRUNCATE events"
    assert summary("COPY users FROM STDIN") == "COPY users"
    assert summary("SET app.key = hunter2") == "SET"
    assert summary("WITH x AS (SELECT 1) SELECT * FROM x") == "SELECT SELECT x"
    assert summary("EXPLAIN") == nil
  end

  test "a summary is cut to 255 bytes without cutting a name" do
    tables = Enum.map_join(1..100, ", ", &"table_#{&1}")
    summary = summary("SELECT * FROM " <> tables)

    assert byte_size(summary) <= 255
    assert summary == Enum.join(["SELECT" | Enum.map(1..28, &"table_#{&1}")], " ")
  end

  test "the collection is the source, whatever tables the statement names" do
    assert :otel_db_query_text.attributes(
             "SELECT * FROM users WHERE id = 1",
             "users",
             :obfuscated,
             :postgresql
           ) ==
             {%{"db.query.summary": "SELECT users", "db.collection.name": "users"},
              %{"db.query.text": "SELECT * FROM users WHERE id = ?"}}

    assert outputs(~s(SELECT * FROM "other"."users"), :postgresql, "users") ==
             [~s(SELECT * FROM "other"."users"), ~s(SELECT "other"."users"), "users"]

    assert outputs("SELECT * FROM a JOIN b ON a.id = b.id", :postgresql, "a") ==
             ["SELECT * FROM a JOIN b ON a.id = b.id", "SELECT a b", "a"]

    assert outputs("SELECT * FROM generate_series(1, 3)") ==
             ["SELECT * FROM generate_series(?, ?)", "SELECT generate_series", nil]

    assert :otel_db_query_text.attributes("VALUES (1)", nil, :plain, :postgresql) ==
             {%{}, %{"db.query.text": "VALUES (1)"}}
  end

  test "a statement that is not valid UTF-8 still gets its attributes" do
    statement = <<"SELECT * FROM t WHERE name = '", 0xFF, "'">>
    assert outputs(statement) == ["SELECT * FROM t WHERE name = ?", "SELECT t", nil]
  end

  test "the work for a statement of any length is bounded" do
    for database <- [:postgresql, :clickhouse] do
      statement = fn n ->
        "SELECT * FROM t WHERE id IN (" <> Enum.map_join(1..n, ", ", &"u#{&1}") <> ")"
      end

      small = statement.(3_000)
      large = statement.(300_000)
      assert byte_size(large) > 2_000_000
      small_work = reductions(fn -> outputs(small, database) end)
      large_work = reductions(fn -> outputs(large, database) end)

      assert large_work / small_work < 1.5,
             "#{small_work} reductions for #{byte_size(small)} bytes, #{large_work} for #{byte_size(large)}"

      for statement <- [small, large] do
        assert [text, "SELECT t", nil] = outputs(statement, database)
        assert text == binary_part(statement, 0, 2048)
      end

      assert summary("SELECT " <> Enum.map_join(1..3_000, ", ", &"c#{&1}") <> " FROM t", database) ==
               "SELECT"
    end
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
