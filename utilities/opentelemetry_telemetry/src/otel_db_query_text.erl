-module(otel_db_query_text).

-export([attributes/4, mode/1, sql/3, truncate/1, summary/2]).

-define(MAX_BYTES, 2048).

%% Patterns run on bytes, not characters, so a statement that is not valid UTF-8 still matches.
%% Every repeat is possessive and every quoted form may end at the end of the statement, so a
%% long or unterminated literal is matched in one linear pass instead of exposed.
-define(COMMENT, "--[^\\n]*+|/\\*(?:[^*]++|\\*(?!/))*+(?:\\*/|\\z)").
-define(DOLLAR_QUOTED,
        "\\$(?<tag>[A-Za-z_][A-Za-z0-9_]*+|)\\$(?:[^$]++|\\$(?!\\k<tag>\\$))*+(?:\\$\\k<tag>\\$|\\z)").
-define(QUOTED_IDENTIFIER, "\"(?:[^\"]++|\"\")*+\"|`(?:[^`]++|``)*+`").
-define(IDENTIFIER, "[A-Za-z_][A-Za-z0-9_$]*+").

-type dialect() :: postgresql | clickhouse.

%% Postgres strings take backslash escapes only with an E prefix; ClickHouse strings always do.
string_literal(postgresql) ->
    "[Ee]'(?:[^'\\\\]++|''|\\\\[\\s\\S])*+(?:'|\\z)|'(?:[^']++|'')*+(?:'|\\z)";
string_literal(clickhouse) ->
    "'(?:[^'\\\\]++|''|\\\\[\\s\\S])*+(?:'|\\z)".

%% Comments, quoted identifiers and parameters are matched so that a quote or digit inside them
%% is never taken for a literal; only the `literal' group is replaced.
sql_tokens(Dialect) ->
    [?COMMENT, "|", ?QUOTED_IDENTIFIER, "|\\$\\d++|\\{[^{}']*+\\}|(?<literal>",
     string_literal(Dialect), "|", ?DOLLAR_QUOTED,
     "|0[xX][0-9A-Fa-f]++|(?:\\d++\\.?\\d*+|\\.\\d++)(?:[eE][+-]?\\d++)?)|", ?IDENTIFIER].

-spec mode(#{query_sanitization := boolean(), opt_out_attrs := [atom()]}) ->
    disabled | plain | obfuscated.
mode(#{opt_out_attrs := OptOut, query_sanitization := Sanitize}) ->
    case {lists:member('db.query.text', OptOut), Sanitize} of
        {true, _} -> disabled;
        {false, true} -> obfuscated;
        {false, false} -> plain
    end.

%% A SQL statement's attributes for the span and its duration measurement: db.query.summary, and
%% db.collection.name when the statement names one table, as written there with any database
%% prefix, else Source when it names none; and for the span alone db.query.text, as Mode says.
-spec attributes(iodata(), binary() | nil | undefined, disabled | plain | obfuscated, dialect()) ->
    {map(), map()}.
attributes(Statement, Source, Mode, Dialect) ->
    {Summary, Tables} = summary(Statement, Dialect),
    Attributes = maybe_put('db.query.summary', Summary, #{}),
    {case Tables of
         [Table] -> Attributes#{'db.collection.name' => Table};
         [] -> maybe_put('db.collection.name', Source, Attributes);
         _ -> Attributes
     end,
     case Mode of
         disabled -> #{};
         _ -> #{'db.query.text' => sql(Statement, Mode, Dialect)}
     end}.

maybe_put(_Key, Value, Map) when Value =:= undefined; Value =:= nil -> Map;
maybe_put(Key, Value, Map) -> Map#{Key => Value}.

-spec sql(iodata(), plain | obfuscated, dialect()) -> binary().
sql(Statement, plain, _Dialect) ->
    truncate(iolist_to_binary(Statement));
sql(Statement, obfuscated, Dialect) ->
    Sql = iolist_to_binary(Statement),
    truncate(iolist_to_binary(obfuscate(Sql, mp(sql_tokens, Dialect), 0, ?MAX_BYTES))).

-spec truncate(binary()) -> binary().
truncate(<<Text:?MAX_BYTES/binary, _/binary>>) ->
    valid_prefix(Text);
truncate(Text) ->
    Text.

%% Stops once Budget bytes are written, as truncate keeps no more. Where the regex gives up, the
%% rest of the statement is replaced rather than written raw.
obfuscate(_Sql, _MP, _Offset, Budget) when Budget =< 0 ->
    [];
obfuscate(Sql, MP, Offset, Budget) ->
    case re:run(Sql, MP, [{offset, Offset}, report_errors, {capture, [0, literal], index}]) of
        {match, [{Start, Length}, Literal]} ->
            Before = take(Sql, Offset, Start - Offset, Budget),
            Token = case Literal of
                        {-1, 0} -> take(Sql, Start, Length, Budget - byte_size(Before));
                        _ -> <<"?">>
                    end,
            [Before, Token | obfuscate(Sql, MP, Start + Length,
                                       Budget - byte_size(Before) - byte_size(Token))];
        nomatch ->
            take(Sql, Offset, byte_size(Sql) - Offset, Budget);
        {error, _} ->
            <<"?">>
    end.

take(Sql, Offset, Length, Budget) ->
    binary:part(Sql, Offset, min(Length, Budget)).

%% Only a character cut at the end is dropped; text that was never valid UTF-8 is kept as it is.
valid_prefix(Text) ->
    case unicode:characters_to_binary(Text) of
        {incomplete, Valid, _} -> Valid;
        _ -> Text
    end.

mp(Kind, Dialect) ->
    case persistent_term:get({?MODULE, Kind, Dialect}, undefined) of
        undefined ->
            Pattern = case Kind of
                          sql_tokens -> sql_tokens(Dialect);
                          summary_tokens -> summary_tokens(Dialect)
                      end,
            {ok, MP} = re:compile(Pattern),
            persistent_term:put({?MODULE, Kind, Dialect}, MP),
            MP;
        MP ->
            MP
    end.

%% db.query.summary, following the semantic conventions' "Generating a summary": every
%% operation in the order it appears, each followed by the tables it names, cut to 255 bytes.
%% Returns the summary, or undefined when the statement names no operation, and the tables.
-spec summary(iodata(), dialect()) -> {binary() | undefined, [binary()]}.
summary(Statement, Dialect) ->
    Sql = iolist_to_binary(Statement),
    Tokens =
        case re:run(Sql, mp(summary_tokens, Dialect), [global, {capture, [token], binary}]) of
            {match, Matches} -> [T || [T] <- Matches, T =/= <<>>];
            nomatch -> []
        end,
    Parts = parts(Tokens, start, []),
    Tables = lists:usort([P || {table, P} <- Parts]),
    case [P || {_, P} <- Parts] of
        [] -> {undefined, Tables};
        Words -> {truncate_summary(iolist_to_binary(lists:join(<<" ">>, Words))), Tables}
    end.

summary_tokens(Dialect) ->
    Name = ["(?:", ?QUOTED_IDENTIFIER, "|", ?IDENTIFIER, ")"],
    [?COMMENT, "|", string_literal(Dialect), "|", ?DOLLAR_QUOTED,
     "|(?<token>", Name, "(?:\\s*+\\.\\s*+", Name, ")*+|[(),;])"].

%% Expect is what the next token may be: {table, Mode} after FROM, JOIN, INTO, UPDATE, TABLE or
%% COPY, where Mode is list when a comma may name another table (FROM) and single otherwise;
%% {list, Depth} after a table of a FROM list, Depth being the parentheses opened since; or none.
parts([], _Expect, Acc) ->
    lists:reverse(Acc);
parts([Token | Rest], Expect, Acc) ->
    Word = << <<(ascii_uppercase(C))>> || <<C>> <= Token >>,
    case {Expect, Word} of
        {_, <<";">>} ->
            parts(Rest, start, Acc);
        {{table, _}, <<"(">>} ->
            parts(Rest, none, Acc);
        {{table, _}, _} when Word =:= <<"ONLY">>; Word =:= <<"IF">>; Word =:= <<"NOT">>;
                             Word =:= <<"EXISTS">>; Word =:= <<"LATERAL">>;
                             Word =:= <<"TABLE">> ->
            parts(Rest, Expect, Acc);
        {{table, Mode}, _} ->
            case is_keyword(Word) orelse not is_identifier(Token) of
                true ->
                    parts([Token | Rest], none, Acc);
                false ->
                    Next = case Mode of list -> {list, 0}; single -> none; rest -> rest end,
                    parts(Rest, Next, [{table, unquote(Token)} | Acc])
            end;
        {{list, Depth}, <<"(">>} ->
            parts(Rest, {list, Depth + 1}, Acc);
        {{list, 0}, <<")">>} ->
            parts(Rest, none, Acc);
        {{list, Depth}, <<")">>} ->
            parts(Rest, {list, Depth - 1}, Acc);
        {{list, 0}, <<",">>} ->
            parts(Rest, {table, list}, Acc);
        {{list, 0}, _} ->
            case is_keyword(Word) of
                true -> parts([Token | Rest], none, Acc);
                false -> parts(Rest, Expect, Acc)
            end;
        {{list, _}, _} ->
            parts(Rest, Expect, Acc);
        {rest, _} ->
            parts(Rest, rest, Acc);
        {start, _} ->
            case operation(Word) of
                {Operation, Next} -> parts(Rest, Next, [{operation, Operation} | Acc]);
                undefined -> parts([Token | Rest], none, Acc)
            end;
        {none, _} ->
            case nested_operation(Word) of
                {Operation, Next} ->
                    parts(Rest, Next, [{operation, Operation} | Acc]);
                undefined when Word =:= <<"FROM">>; Word =:= <<"JOIN">>; Word =:= <<"USING">> ->
                    parts(Rest, {table, list}, Acc);
                undefined when Word =:= <<"INTO">>; Word =:= <<"TABLE">> ->
                    parts(Rest, {table, single}, Acc);
                undefined ->
                    parts(Rest, none, Acc)
            end
    end.

%% Operations that may appear inside a statement, such as a subquery's SELECT.
nested_operation(Word) ->
    case Word of
        <<"SELECT">> -> {Word, none};
        <<"INSERT">> -> {Word, none};
        <<"UPDATE">> -> {Word, {table, single}};
        <<"DELETE">> -> {Word, none};
        <<"MERGE">> -> {Word, none};
        _ -> undefined
    end.

%% Operations a statement may start with.
operation(Word) ->
    case Word of
        <<"SELECT">> -> {Word, none};
        <<"INSERT">> -> {Word, none};
        <<"UPDATE">> -> {Word, {table, single}};
        <<"DELETE">> -> {Word, none};
        <<"MERGE">> -> {Word, none};
        <<"COPY">> -> {Word, {table, rest}};
        <<"TRUNCATE">> -> {Word, {table, single}};
        <<"CREATE">> -> {Word, none};
        <<"ALTER">> -> {Word, none};
        <<"DROP">> -> {Word, none};
        <<"BEGIN">> -> {Word, none};
        <<"COMMIT">> -> {Word, none};
        <<"ROLLBACK">> -> {Word, none};
        <<"SAVEPOINT">> -> {Word, none};
        <<"RELEASE">> -> {Word, none};
        <<"SET">> -> {Word, none};
        <<"SHOW">> -> {Word, none};
        <<"LISTEN">> -> {Word, none};
        <<"UNLISTEN">> -> {Word, none};
        <<"NOTIFY">> -> {Word, none};
        <<"CALL">> -> {Word, none};
        <<"VACUUM">> -> {Word, none};
        <<"ANALYZE">> -> {Word, none};
        <<"OPTIMIZE">> -> {Word, {table, single}};
        <<"EXCHANGE">> -> {Word, none};
        <<"SYSTEM">> -> {Word, none};
        _ -> undefined
    end.

is_keyword(Word) ->
    operation(Word) =/= undefined orelse
        lists:member(Word, [
            <<"FROM">>, <<"JOIN">>, <<"INNER">>, <<"LEFT">>, <<"RIGHT">>, <<"FULL">>,
            <<"OUTER">>, <<"CROSS">>, <<"NATURAL">>, <<"ON">>, <<"WHERE">>, <<"GROUP">>,
            <<"ORDER">>, <<"HAVING">>, <<"LIMIT">>, <<"OFFSET">>, <<"UNION">>,
            <<"INTERSECT">>, <<"EXCEPT">>, <<"RETURNING">>, <<"VALUES">>, <<"FORMAT">>,
            <<"SETTINGS">>, <<"WINDOW">>, <<"FINAL">>, <<"SAMPLE">>, <<"PREWHERE">>,
            <<"ARRAY">>, <<"FOR">>, <<"USING">>, <<"INTO">>, <<"AS">>, <<"WITH">>,
            <<"DEFAULT">>, <<"SELECT">>
        ]).

is_identifier(<<C, _/binary>>) when C =:= $"; C =:= $`; C =:= $_ -> true;
is_identifier(<<C, _/binary>>) when C >= $a, C =< $z; C >= $A, C =< $Z -> true;
is_identifier(_) -> false.

unquote(Name) ->
    iolist_to_binary([unquote_part(P) || P <- re:split(Name, <<"\\s*(\\.)\\s*">>, [{return, binary}, trim])]).

unquote_part(<<"\"", _/binary>> = Part) ->
    binary:replace(binary:part(Part, 1, byte_size(Part) - 2), <<"\"\"">>, <<"\"">>, [global]);
unquote_part(<<"`", _/binary>> = Part) ->
    binary:replace(binary:part(Part, 1, byte_size(Part) - 2), <<"``">>, <<"`">>, [global]);
unquote_part(Part) ->
    Part.

truncate_summary(<<Summary:255/binary, _/binary>>) -> valid_prefix(Summary);
truncate_summary(Summary) -> Summary.

ascii_uppercase(C) when C >= $a, C =< $z -> C - 32;
ascii_uppercase(C) -> C.
