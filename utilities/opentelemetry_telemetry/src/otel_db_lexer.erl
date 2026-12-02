-module(otel_db_lexer).

-export([tokens/5, span/3, quoted/5, line_comment/2, block_comment/1, is_digit/1,
         is_hex_digit/1, uppercase/1]).
-export_type([kind/0, token/0, token_result/0, step_result/1]).

-include("otel_db_lexer.hrl").

-type kind() :: space | comment | word | quoted | param | punct | literal | unknown.
-type token() :: {kind(), binary()}.
-type token_result() :: {kind(), pos_integer()} | unknown.
%% hide: what follows this token is not SQL, such as an INSERT's data, so it is one unknown token.
%% hide_this: neither is this token.
%% {value, State}: this token is a value whatever its kind, such as a password written as a name.
-type step_result(State) :: State | {value, State} | hide | hide_this.

%% Splits Sql as a database's lexer does. Lex reads the token at the start of the text it is given.
%% Step follows the statement from one significant token to the next. Whatever Lex rejects or Step
%% hides is one unknown token running to the end of Sql, since no text after it can be told apart
%% from a literal. So is the text from the first token that starts at Limit or later, which bounds
%% the work for a statement of any length.
-spec tokens(binary(), non_neg_integer(),
             fun((binary(), non_neg_integer(), State) -> token_result()),
             fun((token(), State) -> step_result(State)), State) -> [token()].
tokens(Sql, Limit, Lex, Step, State) ->
    tokens(Sql, 0, min(Limit, byte_size(Sql)), Lex, Step, State, []).

tokens(Sql, Pos, Limit, _Lex, _Step, _State, Acc) when Pos >= Limit ->
    finish(Sql, Pos, Acc);
tokens(Sql, Pos, _Limit, _Lex, _Step, hide, Acc) ->
    case span(Sql, Pos, fun(C) -> ?IS_SPACE(C) end) of
        Pos -> finish(Sql, Pos, Acc);
        Spaces -> finish(Sql, Spaces, [{space, binary:part(Sql, Pos, Spaces - Pos)} | Acc])
    end;
tokens(Sql, Pos, Limit, Lex, Step, State, Acc) ->
    <<_:Pos/binary, Rest/binary>> = Sql,
    case Lex(Rest, Pos, State) of
        unknown ->
            finish(Sql, Pos, Acc);
        {Kind, Length} when Kind =:= space; Kind =:= comment ->
            tokens(Sql, Pos + Length, Limit, Lex, Step, State,
                   [{Kind, binary:part(Rest, 0, Length)} | Acc]);
        {Kind, Length} ->
            Text = binary:part(Rest, 0, Length),
            Token = {Kind, Text},
            case Step(Token, State) of
                hide_this ->
                    finish(Sql, Pos, Acc);
                {value, Next} ->
                    tokens(Sql, Pos + Length, Limit, Lex, Step, Next, [{literal, Text} | Acc]);
                Next ->
                    tokens(Sql, Pos + Length, Limit, Lex, Step, Next, [Token | Acc])
            end
    end.

finish(Sql, Pos, Acc) when Pos >= byte_size(Sql) ->
    lists:reverse(Acc);
finish(Sql, Pos, Acc) ->
    lists:reverse([{unknown, binary:part(Sql, Pos, byte_size(Sql) - Pos)} | Acc]).

-spec span(binary(), non_neg_integer(), fun((byte()) -> boolean())) -> non_neg_integer().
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

%% A doubled quote stays inside; with Escapes, so does any byte after a backslash.
-spec quoted(kind(), binary(), pos_integer(), byte(), boolean()) -> token_result().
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

-spec line_comment(binary(), [binary()]) -> token_result().
line_comment(Rest, Ends) ->
    case binary:match(Rest, Ends) of
        {End, _} -> {comment, End};
        nomatch -> {comment, byte_size(Rest)}
    end.

%% A block comment, which nests in both dialects.
-spec block_comment(binary()) -> token_result().
block_comment(Rest) ->
    block_comment(Rest, 2, 1).

block_comment(Rest, Pos, Depth) ->
    case binary:match(Rest, [<<"/*">>, <<"*/">>], [{scope, {Pos, byte_size(Rest) - Pos}}]) of
        {At, 2} when binary_part(Rest, At, 2) =:= <<"/*">> ->
            block_comment(Rest, At + 2, Depth + 1);
        {At, 2} when Depth =:= 1 -> {comment, At + 2};
        {At, 2} -> block_comment(Rest, At + 2, Depth - 1);
        nomatch -> unknown
    end.

-spec uppercase(binary()) -> binary().
uppercase(Text) ->
    << <<(if C >= $a, C =< $z -> C - 32; true -> C end)>> || <<C>> <= Text >>.

-spec is_digit(byte()) -> boolean().
is_digit(C) -> ?IS_DIGIT(C).

-spec is_hex_digit(byte()) -> boolean().
is_hex_digit(C) -> is_digit(C) orelse (C >= $a andalso C =< $f) orelse (C >= $A andalso C =< $F).
