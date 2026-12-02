-module(otel_db_lexer_pg).

-export([tokens/1]).

-import(otel_db_lexer, [span/3, quoted/5, line_comment/2, block_comment/1, uppercase/1]).

-define(IS_SPACE(C), (C =:= $\s orelse C =:= $\t orelse C =:= $\n orelse C =:= $\r orelse
                      C =:= $\f orelse C =:= $\v)).
-define(IS_DIGIT(C), (C >= $0 andalso C =< $9)).
-define(IS_ALPHA(C), ((C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z))).
-define(IS_PG_IDENT_START(C), (?IS_ALPHA(C) orelse C =:= $_ orelse C >= 16#80)).
-define(IS_PG_IDENT_CONT(C), (?IS_PG_IDENT_START(C) orelse ?IS_DIGIT(C) orelse C =:= $$)).

%% Between statements; where a clause may start with UPDATE, after `(`, DO or THEN; in a WITH
%% before its statement (with the bracket depth); after an UPDATE's target, where SET starts its
%% assignments; inside a SET of a configuration parameter (Leading when SET starts the
%% statement); or anywhere else, where a word UPDATE is a name, as in ALTER FUNCTION update SET.
-type statement() :: start | clause | {with, non_neg_integer()} | other | update_target
                   | {set, leading | trailing, modifiers | name | after_name | dot}.

%% Splits a statement as scan.l does. A configuration parameter's value after SET name = or TO,
%% or after SET name when SET starts the statement, is hidden: gram.y takes a bare name there as
%% the value, as in SET app.key = hunter2.
-spec tokens(binary()) -> [otel_db_lexer:token()].
tokens(Sql) ->
    otel_db_lexer:tokens(Sql, fun(Rest, _Pos, _State) -> token(Rest) end,
                         fun statement/2, start).

-spec statement(otel_db_lexer:token(), statement()) -> otel_db_lexer:step_result(statement()).
statement({punct, <<";">>}, _State) ->
    start;
statement({word, Word}, State) ->
    case {State, uppercase(Word)} of
        {start, <<"SET">>} -> {set, leading, modifiers};
        {{set, leading, modifiers}, Modifier} when Modifier =:= <<"LOCAL">>;
                                                    Modifier =:= <<"SESSION">> -> State;
        {{set, Mode, Step}, _} when Step =/= after_name -> {set, Mode, after_name};
        {{set, _, after_name}, <<"TO">>} -> hide;
        {{set, leading, after_name}, _} -> hide_this;
        {start, <<"WITH">>} -> {with, 0};
        {{with, 0}, <<"UPDATE">>} -> update_target;
        {{with, 0}, Statement} when Statement =:= <<"SELECT">>; Statement =:= <<"INSERT">>;
                                    Statement =:= <<"DELETE">>; Statement =:= <<"MERGE">> -> other;
        {{with, _}, _} -> State;
        {update_target, <<"SET">>} -> other;
        {update_target, _} -> update_target;
        {Clause, <<"UPDATE">>} when Clause =:= start; Clause =:= clause -> update_target;
        {_, Keyword} when Keyword =:= <<"DO">>; Keyword =:= <<"THEN">> -> clause;
        {_, <<"SET">>} -> {set, trailing, name};
        _ -> other
    end;
statement({quoted, _}, {set, Mode, Step}) when Step =/= after_name ->
    {set, Mode, after_name};
statement({quoted, _}, update_target) ->
    update_target;
statement({punct, <<".">>}, {set, Mode, after_name}) ->
    {set, Mode, dot};
statement({punct, <<"=">>}, {set, _, after_name}) ->
    hide;
statement({punct, P}, update_target) when P =:= <<".">>; P =:= <<"*">> ->
    update_target;
statement(_Token, {set, leading, _}) ->
    hide_this;
statement({punct, <<"(">>}, {with, Depth}) ->
    {with, Depth + 1};
statement({punct, <<")">>}, {with, Depth}) when Depth > 0 ->
    {with, Depth - 1};
statement(_Token, {with, _} = State) ->
    State;
statement({punct, <<"(">>}, _State) ->
    clause;
statement(_Token, _State) ->
    other.

token(<<C, _/binary>> = Rest) when ?IS_SPACE(C) ->
    {space, span(Rest, 1, fun(B) -> ?IS_SPACE(B) end)};
token(<<"--", _/binary>> = Rest) ->
    line_comment(Rest, [<<"\n">>, <<"\r">>]);
token(<<"/*", _/binary>> = Rest) ->
    block_comment(Rest);
token(<<P, "'", _/binary>> = Rest) when P =:= $b; P =:= $B; P =:= $x; P =:= $X ->
    case binary:match(Rest, <<"'">>, [{scope, {2, byte_size(Rest) - 2}}]) of
        {At, 1} -> {literal, At + 1};
        nomatch -> unknown
    end;
token(<<E, "'", _/binary>> = Rest) when E =:= $e; E =:= $E ->
    escaped(Rest, 2);
token(<<U, "&'", _/binary>> = Rest) when U =:= $u; U =:= $U ->
    quoted(literal, Rest, 3, $', false);
token(<<"'", _/binary>> = Rest) ->
    string(Rest);
token(<<"$", D, _/binary>> = Rest) when ?IS_DIGIT(D) ->
    End = span(Rest, 1, fun(B) -> ?IS_DIGIT(B) end),
    case Rest of
        <<_:End/binary, C, _/binary>> when ?IS_PG_IDENT_START(C) -> unknown;
        _ -> {param, End}
    end;
token(<<"$", _/binary>> = Rest) ->
    case span(Rest, 1, fun(B) -> ?IS_PG_IDENT_START(B) orelse ?IS_DIGIT(B) end) of
        End when End < byte_size(Rest), binary_part(Rest, End, 1) =:= <<"$">> ->
            heredoc(Rest, End + 1);
        _ ->
            unknown
    end;
token(<<"\"", _/binary>> = Rest) ->
    quoted(quoted, Rest, 1, $", false);
token(<<U, "&\"", _/binary>> = Rest) when U =:= $u; U =:= $U ->
    quoted(quoted, Rest, 3, $", false);
token(<<".", D, _/binary>> = Rest) when ?IS_DIGIT(D) ->
    number(Rest);
token(<<D, _/binary>> = Rest) when ?IS_DIGIT(D) ->
    number(Rest);
token(<<C, _/binary>> = Rest) when ?IS_PG_IDENT_START(C) ->
    {word, span(Rest, 1, fun(B) -> ?IS_PG_IDENT_CONT(B) end)};
token(<<C, _/binary>>) ->
    case lists:member(C, ",()[].;:+-*/%^<>=~!@#&|`?") of
        true -> {punct, 1};
        false -> unknown
    end.

%% The longest numeric literal; anything that may continue it, such as the junk scan.l rejects
%% after a number, makes it unknown.
number(Rest) ->
    Length = max(decimal(Rest), based(Rest)),
    case Rest of
        <<_:Length/binary, C, _/binary>> when ?IS_PG_IDENT_CONT(C) -> unknown;
        _ -> {literal, Length}
    end.

decimal(Rest) ->
    Integer = decimal_digits(Rest, 0),
    case Rest of
        <<_:Integer/binary, "..", _/binary>> when Integer > 0 ->
            Integer;
        <<_:Integer/binary, ".", _/binary>> ->
            exponent(Rest, decimal_digits(Rest, Integer + 1));
        _ ->
            exponent(Rest, Integer)
    end.

exponent(Rest, Pos) ->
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
        <<_:Pos/binary, D, _/binary>> when ?IS_DIGIT(D) -> separated(Rest, Pos + 1, fun otel_db_lexer:is_digit/1);
        _ -> Pos
    end.

based(<<"0", B, _/binary>> = Rest) ->
    Digit = if
                B =:= $x; B =:= $X -> fun otel_db_lexer:is_hex_digit/1;
                B =:= $o; B =:= $O -> fun(C) -> C >= $0 andalso C =< $7 end;
                B =:= $b; B =:= $B -> fun(C) -> C =:= $0 orelse C =:= $1 end;
                true -> fun(_) -> false end
            end,
    case separated(Rest, 2, Digit) of
        2 -> 0;
        End -> End
    end;
based(_Rest) ->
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
string(Rest) ->
    case quoted(literal, Rest, 1, $', false) of
        {literal, Length} = Literal ->
            case binary:match(Rest, <<"\\">>, [{scope, {1, Length - 1}}]) =:= nomatch orelse
                 escaped(Rest, 1) =:= Literal of
                true -> Literal;
                false -> unknown
            end;
        unknown ->
            unknown
    end.

%% A string read with backslash escapes. Postgres converts a client encoding such as SJIS to the
%% server's before scan.l reads the statement, so a backslash byte right after one of 0x80 or
%% above may be the second half of a character rather than an escape, and the string's end is
%% unknown.
escaped(Rest, Pos) ->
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

heredoc(Rest, TagLength) ->
    Tag = binary:part(Rest, 0, TagLength),
    case binary:match(Rest, Tag, [{scope, {TagLength, byte_size(Rest) - TagLength}}]) of
        {At, _} -> {literal, At + TagLength};
        nomatch -> unknown
    end.

