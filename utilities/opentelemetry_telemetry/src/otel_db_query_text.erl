-module(otel_db_query_text).

-export([attributes/4, mode/1, sql/3, truncate/1, summary/2]).

-define(MAX_BYTES, 2048).
-define(IS_SPACE(C), (C =:= $\s orelse C =:= $\t orelse C =:= $\n orelse C =:= $\r orelse
                      C =:= $\f orelse C =:= $\v)).
-define(IS_DIGIT(C), (C >= $0 andalso C =< $9)).
-define(IS_ALPHA(C), ((C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z))).
-define(IS_PG_IDENT_START(C), (?IS_ALPHA(C) orelse C =:= $_ orelse C >= 16#80)).
-define(IS_PG_IDENT_CONT(C), (?IS_PG_IDENT_START(C) orelse ?IS_DIGIT(C) orelse C =:= $$)).
-define(IS_CH_WORD(C), (?IS_ALPHA(C) orelse ?IS_DIGIT(C) orelse C =:= $_)).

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

%% Splits a statement as the database's own lexer does: Postgres's scan.l, ClickHouse's Lexer.cpp.
%% Anything it does not recognise, or whose end it cannot be sure of, is one unknown token running
%% to the end of the statement, since no text after it can be told apart from a literal.
-spec tokens(binary(), dialect()) -> [{kind(), binary()}].
tokens(Sql, postgresql) ->
    postgresql_tokens(Sql, 0, []);
tokens(Sql, clickhouse) ->
    insert_data(clickhouse_tokens(Sql, 0, other, heredocs(Sql), []), statement, []).

%% ParserInsertQuery hands everything after an INSERT's VALUES or FORMAT <name> to that format's
%% reader, not to Lexer.cpp, so it is one unknown token. A VALUES or FORMAT that is not the INSERT's
%% own, such as a column named format, hides more than it needs to, but never less.
insert_data([{punct, <<";">>} = Token | Rest], _State, Acc) ->
    insert_data(Rest, statement, [Token | Acc]);
insert_data([{word, Word} = Token | Rest], State, Acc) when byte_size(Word) =:= 6 ->
    case {State, << <<(ascii_uppercase(C))>> || <<C>> <= Word >>} of
        {statement, <<"INSERT">>} -> insert_data(Rest, 0, [Token | Acc]);
        {0, <<"VALUES">>} -> insert_rows(Rest, [Token | Acc]);
        {0, <<"FORMAT">>} -> insert_format(Rest, [Token | Acc]);
        _ -> insert_data(Rest, State, [Token | Acc])
    end;
insert_data([{punct, <<C>>} = Token | Rest], Depth, Acc)
  when is_integer(Depth), C =:= $( orelse C =:= $[ orelse C =:= ${ ->
    insert_data(Rest, Depth + 1, [Token | Acc]);
insert_data([{punct, <<C>>} = Token | Rest], Depth, Acc)
  when is_integer(Depth), Depth > 0, C =:= $) orelse C =:= $] orelse C =:= $} ->
    insert_data(Rest, Depth - 1, [Token | Acc]);
insert_data([Token | Rest], State, Acc) ->
    insert_data(Rest, State, [Token | Acc]);
insert_data([], _State, Acc) ->
    lists:reverse(Acc).

insert_format([{Kind, _} = Token | Rest], Acc) when Kind =:= space; Kind =:= comment ->
    insert_format(Rest, [Token | Acc]);
insert_format([{Kind, _} = Token | Rest], Acc) when Kind =:= word; Kind =:= quoted ->
    insert_rows(Rest, [Token | Acc]);
insert_format(Rest, Acc) ->
    insert_rows(Rest, Acc).

insert_rows([{space, _} = Token | Rest], Acc) ->
    insert_rows(Rest, [Token | Acc]);
insert_rows([], Acc) ->
    lists:reverse(Acc);
insert_rows(Rest, Acc) ->
    lists:reverse([{unknown, iolist_to_binary([Text || {_, Text} <- Rest])} | Acc]).

postgresql_tokens(Sql, Pos, Acc) ->
    case Sql of
        <<_:Pos/binary>> ->
            lists:reverse(Acc);
        <<_:Pos/binary, Rest/binary>> ->
            case postgresql_token(Rest) of
                {Kind, Length} ->
                    postgresql_tokens(Sql, Pos + Length, [{Kind, binary:part(Rest, 0, Length)} | Acc]);
                unknown ->
                    lists:reverse([{unknown, Rest} | Acc])
            end
    end.

postgresql_token(<<C, _/binary>> = Rest) when ?IS_SPACE(C) ->
    {space, span(Rest, 1, fun(B) -> ?IS_SPACE(B) end)};
postgresql_token(<<"--", _/binary>> = Rest) ->
    line_comment(Rest, [<<"\n">>, <<"\r">>]);
postgresql_token(<<"/*", _/binary>> = Rest) ->
    block_comment(Rest, 2, 1);
postgresql_token(<<P, "'", _/binary>> = Rest) when P =:= $b; P =:= $B; P =:= $x; P =:= $X ->
    case binary:match(Rest, <<"'">>, [{scope, {2, byte_size(Rest) - 2}}]) of
        {At, 1} -> {literal, At + 1};
        nomatch -> unknown
    end;
postgresql_token(<<E, "'", _/binary>> = Rest) when E =:= $e; E =:= $E ->
    postgresql_escaped(Rest, 2);
postgresql_token(<<U, "&'", _/binary>> = Rest) when U =:= $u; U =:= $U ->
    quoted(literal, Rest, 3, $', false);
postgresql_token(<<"'", _/binary>> = Rest) ->
    postgresql_string(Rest);
postgresql_token(<<"$", D, _/binary>> = Rest) when ?IS_DIGIT(D) ->
    End = span(Rest, 1, fun(B) -> ?IS_DIGIT(B) end),
    case Rest of
        <<_:End/binary, C, _/binary>> when ?IS_PG_IDENT_START(C) -> unknown;
        _ -> {param, End}
    end;
postgresql_token(<<"$", _/binary>> = Rest) ->
    case span(Rest, 1, fun(B) -> ?IS_PG_IDENT_START(B) orelse ?IS_DIGIT(B) end) of
        End when End < byte_size(Rest), binary_part(Rest, End, 1) =:= <<"$">> ->
            heredoc(Rest, End + 1);
        _ ->
            unknown
    end;
postgresql_token(<<"\"", _/binary>> = Rest) ->
    quoted(quoted, Rest, 1, $", false);
postgresql_token(<<U, "&\"", _/binary>> = Rest) when U =:= $u; U =:= $U ->
    quoted(quoted, Rest, 3, $", false);
postgresql_token(<<".", D, _/binary>> = Rest) when ?IS_DIGIT(D) ->
    postgresql_number(Rest);
postgresql_token(<<D, _/binary>> = Rest) when ?IS_DIGIT(D) ->
    postgresql_number(Rest);
postgresql_token(<<C, _/binary>> = Rest) when ?IS_PG_IDENT_START(C) ->
    {word, span(Rest, 1, fun(B) -> ?IS_PG_IDENT_CONT(B) end)};
postgresql_token(<<C, _/binary>>) ->
    case lists:member(C, ",()[].;:+-*/%^<>=~!@#&|`?") of
        true -> {punct, 1};
        false -> unknown
    end.

%% The longest numeric literal; anything that may continue it, such as the junk scan.l rejects
%% after a number, makes it unknown.
postgresql_number(Rest) ->
    Length = max(postgresql_decimal(Rest), postgresql_based(Rest)),
    case Rest of
        <<_:Length/binary, C, _/binary>> when ?IS_PG_IDENT_CONT(C) -> unknown;
        _ -> {literal, Length}
    end.

postgresql_decimal(Rest) ->
    Integer = decimal_digits(Rest, 0),
    case Rest of
        <<_:Integer/binary, "..", _/binary>> when Integer > 0 ->
            Integer;
        <<_:Integer/binary, ".", _/binary>> ->
            postgresql_exponent(Rest, decimal_digits(Rest, Integer + 1));
        _ ->
            postgresql_exponent(Rest, Integer)
    end.

postgresql_exponent(Rest, Pos) ->
    Digits = case Rest of
                 <<_:Pos/binary, E, S, _/binary>> when (E =:= $e orelse E =:= $E),
                                                      (S =:= $+ orelse S =:= $-) ->
                     Pos + 2;
                 <<_:Pos/binary, E, _/binary>> when E =:= $e; E =:= $E ->
                     Pos + 1;
                 _ ->
                     Pos
             end,
    case decimal_digits(Rest, Digits) of
        Digits -> Pos;
        End -> End
    end.

decimal_digits(Rest, Pos) ->
    case Rest of
        <<_:Pos/binary, D, _/binary>> when ?IS_DIGIT(D) -> separated(Rest, Pos + 1, fun is_digit/1);
        _ -> Pos
    end.

postgresql_based(<<"0", B, _/binary>> = Rest) ->
    Digit = if
                B =:= $x; B =:= $X -> fun is_hex_digit/1;
                B =:= $o; B =:= $O -> fun(C) -> C >= $0 andalso C =< $7 end;
                B =:= $b; B =:= $B -> fun(C) -> C =:= $0 orelse C =:= $1 end;
                true -> fun(_) -> false end
            end,
    case separated(Rest, 2, Digit) of
        2 -> 0;
        End -> End
    end;
postgresql_based(_Rest) ->
    0.

separated(Rest, Pos, Digit) ->
    case Rest of
        <<_:Pos/binary, $_, D, _/binary>> ->
            case Digit(D) of
                true -> separated(Rest, Pos + 2, Digit);
                false -> Pos
            end;
        <<_:Pos/binary, D, _/binary>> ->
            case Digit(D) of
                true -> separated(Rest, Pos + 1, Digit);
                false -> Pos
            end;
        _ ->
            Pos
    end.

%% With standard_conforming_strings off, Postgres reads a backslash in a plain string as an escape.
%% A string whose end depends on that setting is unknown, so neither reading exposes a literal.
postgresql_string(Rest) ->
    case quoted(literal, Rest, 1, $', false) of
        {literal, Length} = Literal ->
            case binary:match(Rest, <<"\\">>, [{scope, {1, Length - 1}}]) =:= nomatch orelse
                 postgresql_escaped(Rest, 1) =:= Literal of
                true -> Literal;
                false -> unknown
            end;
        unknown ->
            unknown
    end.

%% A string read with backslash escapes. Postgres converts a client encoding such as SJIS to the
%% server's before scan.l reads it, so a backslash byte after one of 0x80 or above may be the second
%% half of a character rather than an escape, and the string's end is unknown.
postgresql_escaped(Rest, Pos) ->
    case quoted(literal, Rest, Pos, $', true) of
        {literal, Length} = Literal ->
            Backslashes = binary:matches(Rest, <<"\\">>, [{scope, {Pos, Length - Pos}}]),
            case lists:any(fun({At, 1}) -> binary:at(Rest, At - 1) >= 16#80 end, Backslashes) of
                true -> unknown;
                false -> Literal
            end;
        unknown ->
            unknown
    end.

%% Lexer.cpp reads a `.` and the digits after it differently depending on the token before it, so
%% Previous is dot after a `.`, value after a name, number or closing bracket, and other otherwise.
clickhouse_tokens(Sql, Pos, Previous, Heredocs, Acc) ->
    case Sql of
        <<_:Pos/binary>> ->
            lists:reverse(Acc);
        <<_:Pos/binary, Rest/binary>> ->
            Token = case Rest of
                        <<"$", _/binary>> ->
                            clickhouse_dollar(Rest, Pos, Heredocs);
                        <<D, _/binary>> when ?IS_DIGIT(D) ->
                            clickhouse_number(Rest, Previous);
                        <<".", _/binary>> when Pos =:= 0 ->
                            clickhouse_fraction(Rest);
                        <<".", D, _/binary>> when ?IS_DIGIT(D), Previous =/= value ->
                            clickhouse_fraction(Rest);
                        _ ->
                            clickhouse_token(Rest)
                    end,
            case Token of
                unknown ->
                    lists:reverse([{unknown, Rest} | Acc]);
                {Kind, Length} ->
                    Text = binary:part(Rest, 0, Length),
                    clickhouse_tokens(Sql, Pos + Length, previous(Kind, Text, Previous), Heredocs,
                                      [{Kind, Text} | Acc])
            end
    end.

previous(Kind, _Text, Previous) when Kind =:= space; Kind =:= comment -> Previous;
previous(Kind, _Text, _Previous) when Kind =:= word; Kind =:= quoted -> value;
previous(literal, <<C, _/binary>>, _Previous) when ?IS_DIGIT(C); C =:= $. -> value;
previous(punct, <<".">>, _Previous) -> dot;
previous(punct, Close, _Previous) when Close =:= <<")">>; Close =:= <<"]">> -> value;
previous(_Kind, _Text, _Previous) -> other.

clickhouse_token(<<C, _/binary>> = Rest) when ?IS_SPACE(C) ->
    {space, span(Rest, 1, fun(B) -> ?IS_SPACE(B) end)};
clickhouse_token(<<"'", _/binary>> = Rest) ->
    quoted(literal, Rest, 1, $', true);
clickhouse_token(<<Q, _/binary>> = Rest) when Q =:= $"; Q =:= $` ->
    quoted(quoted, Rest, 1, Q, true);
clickhouse_token(<<"--", _/binary>> = Rest) ->
    line_comment(Rest, [<<"\n">>]);
clickhouse_token(<<"//", _/binary>> = Rest) ->
    line_comment(Rest, [<<"\n">>]);
clickhouse_token(<<"/*", _/binary>> = Rest) ->
    block_comment(Rest, 2, 1);
clickhouse_token(<<"#", C, _/binary>> = Rest) when C =:= $\s; C =:= $! ->
    line_comment(Rest, [<<"\n">>]);
clickhouse_token(<<"!", C, _/binary>>) when C =:= $=; C =:= $~ ->
    {punct, 2};
clickhouse_token(<<"\\G", _/binary>>) ->
    {punct, 2};
clickhouse_token(<<C, _/binary>>) when C =:= $(; C =:= $); C =:= $[; C =:= $]; C =:= ${;
                                       C =:= $}; C =:= $,; C =:= $;; C =:= $.; C =:= $+;
                                       C =:= $-; C =:= $*; C =:= $/; C =:= $%; C =:= $=;
                                       C =:= $~; C =:= $<; C =:= $>; C =:= $?; C =:= $^;
                                       C =:= $:; C =:= $|; C =:= $@ ->
    {punct, 1};
clickhouse_token(<<16#E2, 16#88, 16#92, _/binary>>) ->
    {punct, 3};
clickhouse_token(<<16#E2, 16#80, Open, _, _, _, _/binary>> = Rest)
  when Open =:= 16#98; Open =:= 16#9C ->
    case binary:match(Rest, <<16#E2, 16#80, (Open + 1)>>, [{scope, {3, byte_size(Rest) - 3}}]) of
        {At, 3} when Open =:= 16#98 -> {literal, At + 3};
        {At, 3} -> {quoted, At + 3};
        nomatch -> unknown
    end;
clickhouse_token(<<X, "'", _, _/binary>> = Rest) when X =:= $x; X =:= $X ->
    closed_by_quote(Rest, span(Rest, 2, fun is_hex_digit/1));
clickhouse_token(<<B, "'", _, _/binary>> = Rest) when B =:= $b; B =:= $B ->
    closed_by_quote(Rest, span(Rest, 2, fun(C) -> C =:= $0 orelse C =:= $1 end));
clickhouse_token(<<C, _/binary>> = Rest) when ?IS_CH_WORD(C) ->
    {word, span(Rest, 1, fun(B) -> ?IS_CH_WORD(B) orelse B =:= $$ end)};
clickhouse_token(Rest) ->
    case utf8_space(Rest, 0) of
        0 -> unknown;
        Length -> {space, Length}
    end.

closed_by_quote(Rest, End) ->
    case Rest of
        <<_:End/binary, "'", _/binary>> -> {literal, End + 1};
        _ -> unknown
    end.

clickhouse_number(Rest, dot) ->
    clickhouse_number_end(Rest, clickhouse_digits(Rest, 1, false, false));
clickhouse_number(Rest, _Previous) ->
    {Hex, Start, StartOfBlock} =
        case Rest of
            <<"0", X, H, _/binary>> when X =:= $x; X =:= $X ->
                case is_hex_digit(H) of
                    true -> {true, 2, true};
                    false -> {false, 1, false}
                end;
            <<"0", B, D, _/binary>> when (B =:= $b orelse B =:= $B), (D =:= $0 orelse D =:= $1) ->
                {false, 2, true};
            _ ->
                {false, 1, false}
        end,
    Integer = clickhouse_digits(Rest, Start, StartOfBlock, Hex),
    Fraction = case Rest of
                   <<_:Integer/binary, ".", _/binary>> ->
                       clickhouse_digits(Rest, Integer + 1, true, Hex);
                   _ ->
                       Integer
               end,
    clickhouse_number_end(Rest, clickhouse_exponent(Rest, Fraction, Hex)).

clickhouse_fraction(Rest) ->
    {literal, clickhouse_exponent(Rest, clickhouse_digits(Rest, 1, true, false), false)}.

clickhouse_exponent(Rest, Pos, Hex) ->
    case Rest of
        <<_:Pos/binary, E, _, _/binary>> when Hex, E =:= $p orelse E =:= $P;
                                             not Hex, E =:= $e orelse E =:= $E ->
            Sign = case Rest of
                       <<_:(Pos + 1)/binary, S, _, _/binary>> when S =:= $-; S =:= $+ -> Pos + 2;
                       _ -> Pos + 1
                   end,
            clickhouse_digits(Rest, Sign, true, false);
        _ ->
            Pos
    end.

clickhouse_digits(Rest, Pos, StartOfBlock, Hex) ->
    Digit = case Hex of
                true -> fun is_hex_digit/1;
                false -> fun is_digit/1
            end,
    case Rest of
        <<_:Pos/binary, $_, D, _/binary>> when not StartOfBlock ->
            case Digit(D) of
                true -> clickhouse_digits(Rest, Pos + 1, false, Hex);
                false -> Pos
            end;
        <<_:Pos/binary, D, _/binary>> ->
            case Digit(D) of
                true -> clickhouse_digits(Rest, Pos + 1, false, Hex);
                false -> Pos
            end;
        _ ->
            Pos
    end.

clickhouse_number_end(Rest, Pos) ->
    case Rest of
        <<_:Pos/binary, C, _/binary>> when ?IS_CH_WORD(C) ->
            End = span(Rest, Pos + 1, fun(B) -> ?IS_CH_WORD(B) end),
            case span(Rest, 0, fun(B) -> ?IS_CH_WORD(B) orelse B =:= $$ end) >= End of
                true -> {word, End};
                false -> unknown
            end;
        _ ->
            {literal, Pos}
    end.

%% A `$` opens a heredoc when the bytes up to the next `$` are a word and that `$tag$` appears again
%% after it. Each such opener's position maps to where its heredoc ends.
heredocs(Sql) ->
    Dollars = [At || {At, 1} <- binary:matches(Sql, <<"$">>)],
    Pairs = case Dollars of
                [] -> [];
                _ -> lists:zip(lists:droplast(Dollars), tl(Dollars))
            end,
    Tags = lists:foldr(fun({Open, Close} = Pair, Acc) ->
                               Tag = binary:part(Sql, Open + 1, Close - Open - 1),
                               case is_clickhouse_word(Tag) of
                                   true -> maps:update_with(Tag, fun(Same) -> [Pair | Same] end,
                                                            [Pair], Acc);
                                   false -> Acc
                               end
                       end, #{}, Pairs),
    maps:fold(fun(_Tag, Same, Ends) -> heredoc_ends(Same, Ends) end, #{}, Tags).

heredoc_ends([{Open, Close} | Rest], Ends) ->
    case [At || {At, _} <- lists:sublist(Rest, 2), At > Close] of
        [At | _] -> heredoc_ends(Rest, Ends#{Open => At + Close - Open + 1});
        [] -> heredoc_ends(Rest, Ends)
    end;
heredoc_ends([], Ends) ->
    Ends.

clickhouse_dollar(Rest, Pos, Heredocs) ->
    case Heredocs of
        #{Pos := End} -> {literal, End - Pos};
        _ -> clickhouse_dollar_word(Rest)
    end.

clickhouse_dollar_word(<<"$", C, _/binary>> = Rest) when ?IS_CH_WORD(C) ->
    {word, span(Rest, 1, fun(B) -> ?IS_CH_WORD(B) orelse B =:= $$ end)};
clickhouse_dollar_word(_Rest) ->
    {punct, 1}.

is_clickhouse_word(<<C, Rest/binary>>) when ?IS_CH_WORD(C) -> is_clickhouse_word(Rest);
is_clickhouse_word(<<>>) -> true;
is_clickhouse_word(_Tag) -> false.

utf8_space(Rest, Pos) ->
    case Rest of
        <<_:Pos/binary, C, _/binary>> when ?IS_SPACE(C) ->
            utf8_space(Rest, Pos + 1);
        <<_:Pos/binary, 16#C2, C, _/binary>> when C =:= 16#85; C =:= 16#A0 ->
            utf8_space(Rest, Pos + 2);
        <<_:Pos/binary, A, B, C, _/binary>>
          when A =:= 16#E1, B =:= 16#A0, C =:= 16#8E;
               A =:= 16#E2, B =:= 16#80, C >= 16#80, C =< 16#8D;
               A =:= 16#E2, B =:= 16#80, C >= 16#A8, C =< 16#A9;
               A =:= 16#E2, B =:= 16#80, C =:= 16#AF;
               A =:= 16#E2, B =:= 16#81, C =:= 16#9F;
               A =:= 16#E2, B =:= 16#81, C =:= 16#A0;
               A =:= 16#E3, B =:= 16#80, C =:= 16#80;
               A =:= 16#EF, B =:= 16#BB, C =:= 16#BF ->
            utf8_space(Rest, Pos + 3);
        _ ->
            Pos
    end.

is_digit(C) -> ?IS_DIGIT(C).

is_hex_digit(C) -> ?IS_DIGIT(C) orelse (C >= $a andalso C =< $f) orelse (C >= $A andalso C =< $F).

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

line_comment(Rest, Ends) ->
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

%% A doubled quote stays inside; with Escapes, so does any byte after a backslash.
quoted(Kind, Rest, Pos, Quote, Escapes) ->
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
%% COPY, where Mode is list when a comma may name another table (FROM), into after INTO, where
%% ClickHouse's FUNCTION f(...) names table function f, and single otherwise;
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
        {{table, into}, <<"FUNCTION">>} when element(2, hd(Rest)) =/= undefined,
                                         element(1, hd(tl(Rest))) =:= <<"(">> ->
            parts(Rest, Expect, Acc);
        {{table, Mode}, _} ->
            case is_keyword(Word) orelse Name =:= undefined of
                true ->
                    parts([Token | Rest], none, Acc);
                false ->
                    Next = case Mode of list -> {list, 0}; rest -> rest; _ -> none end,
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
                undefined when Word =:= <<"INTO">> ->
                    parts(Rest, {table, into}, Acc);
                undefined when Word =:= <<"TABLE">> ->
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
