-module(otel_db_lexer_pg).

-export([tokens/2]).

-import(otel_db_lexer, [span/3, quoted/5, line_comment/2, block_comment/1, uppercase/1]).

-include("otel_db_lexer.hrl").

-define(IS_PG_IDENT_START(C), (?IS_ALPHA(C) orelse C =:= $_ orelse C >= 16#80)).
-define(IS_PG_IDENT_CONT(C), (?IS_PG_IDENT_START(C) orelse ?IS_DIGIT(C) orelse C =:= $$)).

%% Between statements; where a clause may start with UPDATE, after `(`, DO or THEN; in a WITH
%% before its statement (with the bracket depth); after an UPDATE's target, where SET starts its
%% assignments; or anywhere else, where a word UPDATE is a name, as in ALTER FUNCTION update SET.
-type clause() :: start | clause | {with, non_neg_integer()} | other | update_target.

%% In a SET of a configuration parameter: before its name, where LOCAL or SESSION may come, in
%% the name, after a part of it, or after a dot.
-type set() :: modifiers | name | after_name | dot.

-type statement() :: clause() | {set, set()}.

%% Splits a statement as scan.l does. Everything after a configuration parameter's name is hidden,
%% wherever its SET is: gram.y takes a bare name there as the value, as in SET app.key = hunter2,
%% SET ROLE postgres or ALTER ROLE r SET ROLE postgres.
-spec tokens(binary(), non_neg_integer()) -> [otel_db_lexer:token()].
tokens(Sql, Limit) ->
    otel_db_lexer:tokens(Sql, Limit, fun(Rest, _Pos, _State) -> token(Rest) end,
                         fun statement/2, start).

-spec statement(otel_db_lexer:token(), statement()) -> otel_db_lexer:step_result(statement()).
statement(Token, {set, Set}) ->
    set(Token, Set);
statement({word, Word} = Token, Clause) ->
    case {uppercase(Word), Clause} of
        {<<"SET">>, update_target} -> clause(Token, Clause);
        {<<"SET">>, {with, _}} -> clause(Token, Clause);
        {<<"SET">>, _} -> {set, modifiers};
        _ -> clause(Token, Clause)
    end;
statement(Token, Clause) ->
    clause(Token, Clause).

-spec set(otel_db_lexer:token(), set()) -> otel_db_lexer:step_result(statement()).
set({word, Word}, modifiers) ->
    case uppercase(Word) of
        Modifier when Modifier =:= <<"LOCAL">>; Modifier =:= <<"SESSION">> -> {set, modifiers};
        _ -> {set, after_name}
    end;
set({Kind, _}, Set) when Kind =:= word orelse Kind =:= quoted, Set =/= after_name ->
    {set, after_name};
set({punct, <<".">>}, after_name) ->
    {set, dot};
set({punct, <<"=">>}, after_name) ->
    hide;
set({word, Word}, after_name) ->
    case uppercase(Word) of
        <<"TO">> -> hide;
        _ -> hide_this
    end;
set(_Token, _Set) ->
    hide_this.

-spec clause(otel_db_lexer:token(), clause()) -> clause().
clause({punct, <<";">>}, _Clause) ->
    start;
clause({word, Word}, Clause) ->
    case {Clause, uppercase(Word)} of
        {start, <<"WITH">>} -> {with, 0};
        {{with, 0}, <<"UPDATE">>} -> update_target;
        {{with, 0}, Statement} when Statement =:= <<"SELECT">>; Statement =:= <<"INSERT">>;
                                    Statement =:= <<"DELETE">>; Statement =:= <<"MERGE">> -> other;
        {{with, _}, _} -> Clause;
        {update_target, <<"SET">>} -> other;
        {update_target, _} -> update_target;
        {Start, <<"UPDATE">>} when Start =:= start; Start =:= clause -> update_target;
        {_, Keyword} when Keyword =:= <<"DO">>; Keyword =:= <<"THEN">> -> clause;
        _ -> other
    end;
clause({quoted, _}, update_target) ->
    update_target;
clause({punct, P}, update_target) when P =:= <<".">>; P =:= <<"*">> ->
    update_target;
clause({punct, <<"(">>}, {with, Depth}) ->
    {with, Depth + 1};
clause({punct, <<")">>}, {with, Depth}) when Depth > 0 ->
    {with, Depth - 1};
clause(_Token, {with, _} = Clause) ->
    Clause;
clause({punct, <<"(">>}, _Clause) ->
    clause;
clause(_Token, _Clause) ->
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

