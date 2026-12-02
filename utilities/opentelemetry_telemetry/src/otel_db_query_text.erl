-module(otel_db_query_text).

-export([attributes/4, mode/1, sql/3, truncate/1, summary/2]).

-define(MAX_BYTES, 2048).
-define(IS_SPACE(C), (C =:= $\s orelse C =:= $\t orelse C =:= $\n orelse C =:= $\r orelse
                      C =:= $\f orelse C =:= $\v)).
-define(IS_DIGIT(C), (C >= $0 andalso C =< $9)).

-type dialect() :: postgresql | clickhouse.
-type kind() :: space | comment | word | quoted | param | punct | literal | unknown.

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
    Sql = iolist_to_binary(Statement),
    Tokens = tokens(Sql, Dialect),
    {Summary, Tables} = summarize(Tokens),
    Attributes = maybe_put('db.query.summary', Summary, #{}),
    {case Tables of
         [Table] -> Attributes#{'db.collection.name' => Table};
         [] -> maybe_put('db.collection.name', Source, Attributes);
         _ -> Attributes
     end,
     case Mode of
         disabled -> #{};
         plain -> #{'db.query.text' => truncate(Sql)};
         obfuscated -> #{'db.query.text' => obfuscate(Tokens)}
     end}.

maybe_put(_Key, Value, Map) when Value =:= undefined; Value =:= nil -> Map;
maybe_put(Key, Value, Map) -> Map#{Key => Value}.

-spec sql(iodata(), plain | obfuscated, dialect()) -> binary().
sql(Statement, plain, _Dialect) ->
    truncate(iolist_to_binary(Statement));
sql(Statement, obfuscated, Dialect) ->
    obfuscate(tokens(iolist_to_binary(Statement), Dialect)).

-spec truncate(binary()) -> binary().
truncate(<<Text:?MAX_BYTES/binary, _/binary>>) ->
    valid_prefix(Text);
truncate(Text) ->
    Text.

%% Only a character cut at the end is dropped; text that was never valid UTF-8 is kept as it is.
valid_prefix(Text) ->
    case unicode:characters_to_binary(Text) of
        {incomplete, Valid, _} -> Valid;
        _ -> Text
    end.

obfuscate(Tokens) ->
    truncate(iolist_to_binary(emit(Tokens, ?MAX_BYTES))).

emit([{Kind, Text} | Rest], Budget) when Budget > 0 ->
    Out = case Kind of
              literal -> <<"?">>;
              unknown -> <<"?">>;
              _ -> Text
          end,
    [Out | emit(Rest, Budget - byte_size(Out))];
emit(_Tokens, _Budget) ->
    [].

%% Splits a statement as the database's own lexer does. Anything it does not recognise, or whose
%% end it cannot be sure of, is one unknown token running to the end of the statement, since no
%% text after it can be told apart from a literal.
-spec tokens(binary(), dialect()) -> [{kind(), binary()}].
tokens(Sql, Dialect) ->
    tokens(Sql, 0, Dialect, none, []).

tokens(Sql, Pos, Dialect, Previous, Acc) ->
    case Sql of
        <<_:Pos/binary>> ->
            lists:reverse(Acc);
        <<_:Pos/binary, Rest/binary>> ->
            {Kind, Length} = case token(Rest, Dialect, Previous) of
                                 unknown -> {unknown, byte_size(Rest)};
                                 Recognised -> Recognised
                             end,
            Token = {Kind, binary:part(Sql, Pos, Length)},
            tokens(Sql, Pos + Length, Dialect, Token, [Token | Acc])
    end.

token(<<C, _/binary>> = Rest, _Dialect, _Previous) when ?IS_SPACE(C) ->
    {space, span(Rest, 1, fun(B) -> ?IS_SPACE(B) end)};
token(<<"--", _/binary>> = Rest, Dialect, _Previous) ->
    line_comment(Rest, Dialect);
token(<<"/*", _/binary>> = Rest, _Dialect, _Previous) ->
    block_comment(Rest, 2, 1);
token(<<"#", C, _/binary>> = Rest, clickhouse, _Previous) when C =:= $\s; C =:= $! ->
    line_comment(Rest, clickhouse);
token(<<"'", _/binary>> = Rest, postgresql, _Previous) ->
    postgresql_string(Rest);
token(<<E, "'", _/binary>> = Rest, postgresql, _Previous) when E =:= $E; E =:= $e ->
    closed(literal, Rest, 2, $', true);
token(<<"'", _/binary>> = Rest, clickhouse, _Previous) ->
    closed(literal, Rest, 1, $', true);
token(<<"\"", _/binary>> = Rest, postgresql, _Previous) ->
    closed(quoted, Rest, 1, $", false);
token(<<Q, _/binary>> = Rest, clickhouse, _Previous) when Q =:= $"; Q =:= $` ->
    closed(quoted, Rest, 1, Q, true);
token(<<"$", D, _/binary>> = Rest, postgresql, _Previous) when ?IS_DIGIT(D) ->
    {param, span(Rest, 1, fun(B) -> ?IS_DIGIT(B) end)};
token(<<"$", _/binary>> = Rest, postgresql, _Previous) ->
    case span(Rest, 1, fun(B) -> B =/= $$ andalso is_word(B, postgresql) end) of
        End when End < byte_size(Rest), binary_part(Rest, End, 1) =:= <<"$">> ->
            heredoc(Rest, End + 1);
        _ ->
            unknown
    end;
token(<<"$", _/binary>> = Rest, clickhouse, _Previous) ->
    case binary:match(Rest, <<"$">>, [{scope, {1, byte_size(Rest) - 1}}]) of
        {End, 1} ->
            case heredoc(Rest, End + 1) of
                unknown -> clickhouse_dollar_word(Rest);
                Heredoc -> Heredoc
            end;
        nomatch ->
            clickhouse_dollar_word(Rest)
    end;
token(<<".", D, _/binary>> = Rest, _Dialect, Previous) when ?IS_DIGIT(D) ->
    case Previous of
        {Kind, _} when Kind =:= word; Kind =:= quoted -> {punct, 1};
        {punct, Close} when Close =:= <<")">>; Close =:= <<"]">>; Close =:= <<"}">> -> {punct, 1};
        _ -> {literal, number(Rest, 1)}
    end;
token(<<D, _/binary>> = Rest, _Dialect, _Previous) when ?IS_DIGIT(D) ->
    {literal, number(Rest, 1)};
token(<<C, _/binary>> = Rest, Dialect, _Previous) ->
    case {is_word_start(C, Dialect), lists:member(C, punctuation(Dialect))} of
        {true, _} -> {word, span(Rest, 1, fun(B) -> is_word(B, Dialect) end)};
        {false, true} -> {punct, 1};
        {false, false} -> unknown
    end.

punctuation(postgresql) -> ",()[].;:+-*/%^<>=~!@#&|`?";
punctuation(clickhouse) -> ",()[]{}.;:+-*/%^<>=~!@&|?".

is_word_start(C, _Dialect) when C >= $a, C =< $z; C >= $A, C =< $Z; C =:= $_ -> true;
is_word_start(C, postgresql) -> C >= 16#80;
is_word_start(_C, clickhouse) -> false.

is_word(C, Dialect) -> is_word_start(C, Dialect) orelse ?IS_DIGIT(C) orelse C =:= $$.

span(Bin, Pos, Pred) ->
    case Bin of
        <<_:Pos/binary, C, _/binary>> ->
            case Pred(C) of
                true -> span(Bin, Pos + 1, Pred);
                false -> Pos
            end;
        _ ->
            Pos
    end.

%% Takes every byte that may continue a number (a separator, a base prefix, an exponent's sign)
%% and any the database would reject as junk after one.
number(Bin, Pos) ->
    case Bin of
        <<_:(Pos - 1)/binary, E, S, _/binary>> when (E =:= $e orelse E =:= $E),
                                                   (S =:= $+ orelse S =:= $-) ->
            number(Bin, Pos + 1);
        <<_:Pos/binary, C, _/binary>> when ?IS_DIGIT(C); C >= $a, C =< $z; C >= $A, C =< $Z;
                                           C =:= $_; C =:= $.; C >= 16#80 ->
            number(Bin, Pos + 1);
        _ ->
            Pos
    end.

line_comment(Rest, Dialect) ->
    Ends = case Dialect of
               postgresql -> [<<"\n">>, <<"\r">>];
               clickhouse -> [<<"\n">>]
           end,
    case binary:match(Rest, Ends) of
        {End, _} -> {comment, End};
        nomatch -> {comment, byte_size(Rest)}
    end.

block_comment(Rest, Pos, Depth) ->
    case binary:match(Rest, [<<"/*">>, <<"*/">>], [{scope, {Pos, byte_size(Rest) - Pos}}]) of
        {At, 2} when binary_part(Rest, At, 2) =:= <<"/*">> ->
            block_comment(Rest, At + 2, Depth + 1);
        {At, 2} when Depth =:= 1 -> {comment, At + 2};
        {At, 2} -> block_comment(Rest, At + 2, Depth - 1);
        nomatch -> unknown
    end.

heredoc(Rest, TagLength) ->
    Tag = binary:part(Rest, 0, TagLength),
    case binary:match(Rest, Tag, [{scope, {TagLength, byte_size(Rest) - TagLength}}]) of
        {At, _} -> {literal, At + TagLength};
        nomatch -> unknown
    end.

clickhouse_dollar_word(<<"$", C, _/binary>> = Rest) ->
    case is_word(C, clickhouse) of
        true -> {word, span(Rest, 1, fun(B) -> is_word(B, clickhouse) end)};
        false -> unknown
    end;
clickhouse_dollar_word(_Rest) ->
    unknown.

%% With standard_conforming_strings off, Postgres reads a backslash in a plain string as an escape.
%% A string whose end depends on that setting is unknown, so neither reading exposes a literal.
postgresql_string(Rest) ->
    case closed(literal, Rest, 1, $', false) of
        {literal, Length} = Literal ->
            case binary:match(Rest, <<"\\">>, [{scope, {1, Length - 1}}]) =:= nomatch orelse
                 closed(literal, Rest, 1, $', true) =:= Literal of
                true -> Literal;
                false -> unknown
            end;
        unknown ->
            unknown
    end.

%% A doubled quote stays inside; with Escapes, so does any byte after a backslash.
closed(Kind, Rest, Pos, Quote, Escapes) ->
    <<_:Pos/binary, Inside/binary>> = Rest,
    case close(Quote, Escapes, Inside, Pos) of
        unknown -> unknown;
        Length -> {Kind, Length}
    end.

close(Quote, Escapes, <<Quote, Quote, Rest/binary>>, Length) ->
    close(Quote, Escapes, Rest, Length + 2);
close(Quote, _Escapes, <<Quote, _/binary>>, Length) -> Length + 1;
close(Quote, true, <<$\\, _, Rest/binary>>, Length) -> close(Quote, true, Rest, Length + 2);
close(_Quote, true, <<$\\>>, _Length) -> unknown;
close(Quote, Escapes, <<_, Rest/binary>>, Length) -> close(Quote, Escapes, Rest, Length + 1);
close(_Quote, _Escapes, <<>>, _Length) -> unknown.

%% db.query.summary, following the semantic conventions' "Generating a summary": every
%% operation in the order it appears, each followed by the tables it names, cut to 255 bytes.
%% Returns the summary, or undefined when the statement names no operation, and the tables.
-spec summary(iodata(), dialect()) -> {binary() | undefined, [binary()]}.
summary(Statement, Dialect) ->
    summarize(tokens(iolist_to_binary(Statement), Dialect)).

summarize(Tokens) ->
    Parts = parts(names([T || {Kind, _} = T <- Tokens, Kind =/= space, Kind =/= comment]),
                  start, []),
    Tables = lists:usort([P || {table, P} <- Parts]),
    case [P || {_, P} <- Parts] of
        [] -> {undefined, Tables};
        Words -> {truncate_summary(iolist_to_binary(lists:join(<<" ">>, Words))), Tables}
    end.

%% Each name, dotted parts joined, as {Text, Unquoted}; and each of ( ) , ; as {Text, undefined}.
names([{Kind, Name} | Rest]) when Kind =:= word; Kind =:= quoted ->
    name(Rest, [Name]);
names([{punct, P} | Rest]) when P =:= <<"(">>; P =:= <<")">>; P =:= <<",">>; P =:= <<";">> ->
    [{P, undefined} | names(Rest)];
names([_ | Rest]) ->
    names(Rest);
names([]) ->
    [].

name([{punct, <<".">>}, {Kind, Name} | Rest], Acc) when Kind =:= word; Kind =:= quoted ->
    name(Rest, [Name | Acc]);
name(Rest, Acc) ->
    Names = lists:reverse(Acc),
    [{iolist_to_binary(lists:join(<<".">>, Names)),
      iolist_to_binary(lists:join(<<".">>, [unquote(N) || N <- Names]))} | names(Rest)].

%% Expect is what the next token may be: {table, Mode} after FROM, JOIN, INTO, UPDATE, TABLE or
%% COPY, where Mode is list when a comma may name another table (FROM) and single otherwise;
%% {list, Depth} after a table of a FROM list, Depth being the parentheses opened since; or none.
parts([], _Expect, Acc) ->
    lists:reverse(Acc);
parts([{Text, Name} = Token | Rest], Expect, Acc) ->
    Word = << <<(ascii_uppercase(C))>> || <<C>> <= Text >>,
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
            case is_keyword(Word) orelse Name =:= undefined of
                true ->
                    parts([Token | Rest], none, Acc);
                false ->
                    Next = case Mode of list -> {list, 0}; single -> none; rest -> rest end,
                    parts(Rest, Next, [{table, Name} | Acc])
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

unquote(<<"\"", _/binary>> = Name) ->
    binary:replace(binary:part(Name, 1, byte_size(Name) - 2), <<"\"\"">>, <<"\"">>, [global]);
unquote(<<"`", _/binary>> = Name) ->
    binary:replace(binary:part(Name, 1, byte_size(Name) - 2), <<"``">>, <<"`">>, [global]);
unquote(Name) ->
    Name.

truncate_summary(<<Summary:255/binary, _/binary>>) -> valid_prefix(Summary);
truncate_summary(Summary) -> Summary.

ascii_uppercase(C) when C >= $a, C =< $z -> C - 32;
ascii_uppercase(C) -> C.
