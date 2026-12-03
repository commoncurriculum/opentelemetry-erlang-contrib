-module(otel_db_lexer_ch).

-export([tokens/1]).

-import(otel_db_lexer, [span/3, quoted/5, line_comment/2, block_comment/1, uppercase/1]).

-include("otel_db_lexer.hrl").

-define(IS_CH_WORD(C), (?IS_ALPHA(C) orelse ?IS_DIGIT(C) orelse C =:= $_)).

%% Lexer.cpp reads a `.` and the digits after it differently depending on the token before it:
%% dot after a `.`, value after a name, number or closing bracket, and other otherwise.
-type previous() :: other | value | dot.

%% Where an INSERT is, as ParserInsertQuery reads it, up to the point where its data starts:
%% after INSERT, after INTO, at the target (TABLE already read or not), in a table function, in a
%% {name:Identifier} parameter, in the header before VALUES, FORMAT or a SELECT (with the
%% bracket depth), after FROM, after FORMAT, or in the SELECT.
-type insert() :: none | into | {target, boolean()} | function_name | function_open
                | {function_args, pos_integer()} | target_dot | target_name | {param, insert()}
                | {header, non_neg_integer()} | from | {format, header | select, non_neg_integer()}
                | {select, non_neg_integer()}.

%% After the name of a call whose arguments ClickHouse hides, or after those arguments, where a
%% parameter list may follow; or in them (with the bracket depth). The server reads a name among
%% them as a string, so that a password may be written as one, as in
%% postgresql('host:5432', db, t, user, hunter2): every argument is a value.
-type call() :: none | secret | {args, pos_integer()}.

-type state() :: {previous(), insert(), call()}.

%% Splits a statement as Lexer.cpp does, up to where an INSERT's data starts, which
%% ParserInsertQuery hands to the format's reader instead.
-spec tokens(binary()) -> [otel_db_lexer:token()].
tokens(Sql) ->
    Heredocs = heredocs(Sql),
    otel_db_lexer:tokens(Sql,
                         fun(Rest, Pos, {Previous, _Insert, _Call}) ->
                                 token(Rest, Pos, Previous, Heredocs)
                         end,
                         fun step/2, {other, none, none}).

token(<<"$", _/binary>> = Rest, Pos, _Previous, Heredocs) ->
    dollar(Rest, Pos, Heredocs);
token(<<D, _/binary>> = Rest, _Pos, Previous, _Heredocs) when ?IS_DIGIT(D) ->
    number(Rest, Previous);
token(<<".", _/binary>> = Rest, 0, _Previous, _Heredocs) ->
    fraction(Rest);
token(<<".", D, _/binary>> = Rest, _Pos, Previous, _Heredocs) when ?IS_DIGIT(D), Previous =/= value ->
    fraction(Rest);
token(Rest, _Pos, _Previous, _Heredocs) ->
    token(Rest).

-spec step(otel_db_lexer:token(), state()) -> otel_db_lexer:step_result(state()).
%% Lexer.cpp looks for a heredoc's closing tag only in the bytes the server has read so far, at
%% least max_query_size of them. Past that it reads the opening tag as a name and goes on reading
%% SQL, so in an INSERT, whose data may start after it, the rest is hidden.
step({literal, <<"$", _/binary>>}, {_Previous, Insert, _Call})
  when Insert =/= none, Insert =/= into ->
    hide_this;
step(Token, {Previous, Insert, Call}) ->
    case {insert(Token, Insert), call(Token, Call)} of
        {hide, _} -> hide;
        {Next, {args, _} = Args} when element(1, Token) =/= punct ->
            {value, {previous(Token, Previous), Next, Args}};
        {Next, NextCall} -> {previous(Token, Previous), Next, NextCall}
    end.

call({punct, <<"(">>}, {args, Depth}) -> {args, Depth + 1};
call({punct, <<")">>}, {args, 1}) -> secret;
call({punct, <<")">>}, {args, Depth}) -> {args, Depth - 1};
call(_Token, {args, _} = Args) -> Args;
call({punct, <<"(">>}, secret) -> {args, 1};
call({word, Word}, _Call) -> secret_call(Word);
call({quoted, <<16#E2, 16#80, 16#9C, Name/binary>>}, _Call) ->
    secret_call(binary:part(Name, 0, byte_size(Name) - 3));
call({quoted, <<_, Name/binary>>}, _Call) ->
    case binary:match(Name, <<"\\">>) of
        nomatch -> secret_call(binary:part(Name, 0, byte_size(Name) - 1));
        _ -> secret
    end;
call(_Token, _Call) -> none.

%% Whatever the case, the names of the table functions, table, database and backup engines and
%% functions whose arguments FunctionSecretArgumentsFinder may hide, a dictionary's SOURCE and a
%% setting's disk().
secret_call(Name) ->
    case maps:is_key(uppercase(Name), #{
        <<"AES_DECRYPT_MYSQL">> => [], <<"AES_ENCRYPT_MYSQL">> => [], <<"ARROWFLIGHT">> => [],
        <<"AZUREBLOBSTORAGE">> => [], <<"AZUREBLOBSTORAGECLUSTER">> => [], <<"AZUREQUEUE">> => [],
        <<"BACKUP">> => [], <<"BIGQUERY">> => [], <<"COSN">> => [], <<"DATALAKECATALOG">> => [],
        <<"DECRYPT">> => [], <<"DELTALAKE">> => [], <<"DELTALAKEAZURE">> => [],
        <<"DELTALAKEAZURECLUSTER">> => [], <<"DELTALAKECLUSTER">> => [], <<"DELTALAKES3">> => [],
        <<"DELTALAKES3CLUSTER">> => [], <<"DISK">> => [], <<"ELASTICSEARCH">> => [],
        <<"ENCRYPT">> => [], <<"EXTERNALDISTRIBUTED">> => [], <<"FILE">> => [], <<"GCS">> => [],
        <<"HMAC">> => [], <<"HUDI">> => [], <<"HUDICLUSTER">> => [], <<"ICEBERG">> => [],
        <<"ICEBERGAZURE">> => [], <<"ICEBERGAZURECLUSTER">> => [], <<"ICEBERGCLUSTER">> => [],
        <<"ICEBERGS3">> => [], <<"ICEBERGS3CLUSTER">> => [], <<"IPCRYPTDECRYPT">> => [],
        <<"IPCRYPTENCRYPT">> => [], <<"IPCRYPTPREFIXDECRYPT">> => [],
        <<"IPCRYPTPREFIXENCRYPT">> => [], <<"JDBC">> => [], <<"KAFKA">> => [],
        <<"MATERIALIZEDPOSTGRESQL">> => [], <<"MEMORY">> => [], <<"MONGODB">> => [],
        <<"MYSQL">> => [], <<"NATS">> => [], <<"NULL">> => [], <<"ODBC">> => [], <<"OSS">> => [],
        <<"PAIMON">> => [], <<"PAIMONAZURE">> => [], <<"PAIMONAZURECLUSTER">> => [],
        <<"PAIMONCLUSTER">> => [], <<"PAIMONS3">> => [], <<"PAIMONS3CLUSTER">> => [],
        <<"POSTGRESQL">> => [], <<"RABBITMQ">> => [], <<"REDIS">> => [], <<"REMOTE">> => [],
        <<"REMOTESECURE">> => [], <<"S3">> => [], <<"S3CLUSTER">> => [], <<"S3QUEUE">> => [],
        <<"SIPHASH128KEYED">> => [], <<"SIPHASH128REFERENCEKEYED">> => [],
        <<"SIPHASH64KEYED">> => [], <<"SOURCE">> => [], <<"TRYDECRYPT">> => [], <<"URL">> => [],
        <<"URLCLUSTER">> => [], <<"YTSAURUS">> => []
    }) of
        true -> secret;
        false -> none
    end.

insert({punct, <<";">>}, _Insert) ->
    none;
insert({word, Word} = Token, Insert) when Insert =:= none; Insert =:= into ->
    case {Insert, uppercase(Word)} of
        {none, <<"INSERT">>} -> into;
        {into, <<"INTO">>} -> {target, false};
        {into, _} -> insert(Token, none);
        _ -> none
    end;
insert(_Token, Insert) when Insert =:= none; Insert =:= into ->
    none;
insert({word, Word} = Token, {target, Table}) ->
    case uppercase(Word) of
        <<"TABLE">> when not Table -> {target, true};
        <<"FUNCTION">> -> function_name;
        _ -> insert(Token, target_name)
    end;
insert(Token, {target, _}) ->
    insert(Token, target_name);
insert({Kind, _}, function_name) when Kind =:= word; Kind =:= quoted ->
    function_open;
insert({punct, <<"(">>}, function_open) ->
    {function_args, 1};
insert({punct, <<"(">>}, {function_args, Depth}) ->
    {function_args, Depth + 1};
insert({punct, <<")">>}, {function_args, 1}) ->
    {header, 0};
insert({punct, <<")">>}, {function_args, Depth}) ->
    {function_args, Depth - 1};
insert(_Token, {function_args, _} = Insert) ->
    Insert;
insert({Kind, _}, target_name) when Kind =:= word; Kind =:= quoted ->
    target_dot;
insert({punct, <<"{">>}, target_name) ->
    {param, target_dot};
insert({punct, <<".">>}, target_dot) ->
    target_name;
insert(Token, target_dot) ->
    insert(Token, {header, 0});
insert({punct, <<"}">>}, {param, Next}) ->
    Next;
insert(_Token, {param, _} = Insert) ->
    Insert;
insert({word, Word} = Token, {header, 0}) ->
    case uppercase(Word) of
        <<"VALUES">> -> hide;
        <<"FORMAT">> -> {format, header, 0};
        <<"SELECT">> -> {select, 0};
        <<"WITH">> -> {select, 0};
        <<"FROM">> -> from;
        _ -> bracket(Token, {header, 0})
    end;
insert({word, <<_/binary>> = Word}, from) ->
    case uppercase(Word) of
        <<"INFILE">> -> {header, 0};
        _ -> {select, 0}
    end;
insert(Token, from) ->
    insert(Token, {select, 0});
insert({word, Word}, {select, 0}) ->
    case uppercase(Word) of
        <<"FORMAT">> -> {format, select, 0};
        _ -> {select, 0}
    end;
insert({Kind, _}, {format, _, _}) when Kind =:= word; Kind =:= quoted ->
    hide;
insert({punct, <<"(">>}, {format, Clause, Depth}) ->
    {Clause, Depth + 1};
insert(Token, {format, Clause, Depth}) ->
    insert(Token, {Clause, Depth});
insert(Token, {Clause, _} = Insert) when Clause =:= header; Clause =:= select ->
    bracket(Token, Insert);
insert(_Token, _Insert) ->
    none.

bracket({punct, <<C>>}, {Clause, Depth}) when C =:= $(; C =:= $[; C =:= ${ ->
    {Clause, Depth + 1};
bracket({punct, <<C>>}, {Clause, Depth}) when Depth > 0, C =:= $) orelse C =:= $] orelse C =:= $} ->
    {Clause, Depth - 1};
bracket(_Token, Insert) ->
    Insert.

previous({Kind, _Text}, _Previous) when Kind =:= word; Kind =:= quoted -> value;
previous({literal, <<C, _/binary>>}, _Previous) when ?IS_DIGIT(C); C =:= $. -> value;
previous({punct, <<".">>}, _Previous) -> dot;
previous({punct, Close}, _Previous) when Close =:= <<")">>; Close =:= <<"]">> -> value;
previous(_Token, _Previous) -> other.

token(<<C, _/binary>> = Rest) when ?IS_SPACE(C) ->
    {space, span(Rest, 1, fun(B) -> ?IS_SPACE(B) end)};
token(<<"'", _/binary>> = Rest) ->
    quoted(literal, Rest, 1, $', true);
token(<<Q, _/binary>> = Rest) when Q =:= $"; Q =:= $` ->
    quoted(quoted, Rest, 1, Q, true);
token(<<"--", _/binary>> = Rest) ->
    line_comment(Rest, [<<"\n">>]);
token(<<"//", _/binary>> = Rest) ->
    line_comment(Rest, [<<"\n">>]);
token(<<"/*", _/binary>> = Rest) ->
    block_comment(Rest);
token(<<"#", C, _/binary>> = Rest) when C =:= $\s; C =:= $! ->
    line_comment(Rest, [<<"\n">>]);
token(<<"!", C, _/binary>>) when C =:= $=; C =:= $~ ->
    {punct, 2};
token(<<"\\G", _/binary>>) ->
    {punct, 2};
token(<<"{", _/binary>> = Rest) ->
    case placeholder(Rest) of
        nomatch -> {punct, 1};
        Length -> {param, Length}
    end;
token(<<C, _/binary>>) when C =:= $(; C =:= $); C =:= $[; C =:= $]; C =:= ${;
                                       C =:= $}; C =:= $,; C =:= $;; C =:= $.; C =:= $+;
                                       C =:= $-; C =:= $*; C =:= $/; C =:= $%; C =:= $=;
                                       C =:= $~; C =:= $<; C =:= $>; C =:= $?; C =:= $^;
                                       C =:= $:; C =:= $|; C =:= $@ ->
    {punct, 1};
token(<<16#E2, 16#88, 16#92, _/binary>>) ->
    {punct, 3};
token(<<16#E2, 16#80, Open, _, _, _, _/binary>> = Rest)
  when Open =:= 16#98; Open =:= 16#9C ->
    case binary:match(Rest, <<16#E2, 16#80, (Open + 1)>>, [{scope, {3, byte_size(Rest) - 3}}]) of
        {At, 3} when Open =:= 16#98 -> {literal, At + 3};
        {At, 3} -> {quoted, At + 3};
        nomatch -> unknown
    end;
token(<<X, "'", _, _/binary>> = Rest) when X =:= $x; X =:= $X ->
    closed_by_quote(Rest, span(Rest, 2, fun otel_db_lexer:is_hex_digit/1));
token(<<B, "'", _, _/binary>> = Rest) when B =:= $b; B =:= $B ->
    closed_by_quote(Rest, span(Rest, 2, fun(C) -> C =:= $0 orelse C =:= $1 end));
token(<<C, _/binary>> = Rest) when ?IS_CH_WORD(C) ->
    {word, span(Rest, 1, fun(B) -> ?IS_CH_WORD(B) orelse B =:= $$ end)};
token(Rest) ->
    case utf8_space(Rest, 0) of
        0 -> unknown;
        Length -> {space, Length}
    end.

%% A query parameter, {name:Type}, names a type and never holds a value, so it is one token. A type
%% with a quote in it, such as DateTime64(3, 'UTC'), is read token by token instead.
placeholder(Rest) ->
    Name = span(Rest, 1, fun(C) -> ?IS_CH_WORD(C) orelse C =:= $$ end),
    case Rest of
        <<_:Name/binary, ":", _/binary>> when Name > 1 ->
            Scope = {Name + 1, byte_size(Rest) - Name - 1},
            case binary:match(Rest, [<<"}">>, <<"{">>, <<"'">>], [{scope, Scope}]) of
                {End, 1} when End > Name + 1, binary_part(Rest, End, 1) =:= <<"}">> -> End + 1;
                _ -> nomatch
            end;
        _ ->
            nomatch
    end.

closed_by_quote(Rest, End) ->
    case Rest of
        <<_:End/binary, "'", _/binary>> -> {literal, End + 1};
        _ -> unknown
    end.

number(Rest, dot) ->
    number_end(Rest, digits(Rest, 1, false, false));
number(Rest, _Previous) ->
    {Hex, Start, StartOfBlock} =
        case Rest of
            <<"0", X, H, _/binary>> when X =:= $x; X =:= $X ->
                case otel_db_lexer:is_hex_digit(H) of
                    true -> {true, 2, true};
                    false -> {false, 1, false}
                end;
            <<"0", B, D, _/binary>> when (B =:= $b orelse B =:= $B), (D =:= $0 orelse D =:= $1) ->
                {false, 2, true};
            _ ->
                {false, 1, false}
        end,
    Integer = digits(Rest, Start, StartOfBlock, Hex),
    Fraction = case Rest of
                   <<_:Integer/binary, ".", _/binary>> ->
                       digits(Rest, Integer + 1, true, Hex);
                   _ ->
                       Integer
               end,
    number_end(Rest, exponent(Rest, Fraction, Hex)).

fraction(Rest) ->
    {literal, exponent(Rest, digits(Rest, 1, true, false), false)}.

exponent(Rest, Pos, Hex) ->
    case Rest of
        <<_:Pos/binary, E, _, _/binary>> when Hex, E =:= $p orelse E =:= $P;
                                             not Hex, E =:= $e orelse E =:= $E ->
            Sign = case Rest of
                       <<_:(Pos + 1)/binary, S, _, _/binary>> when S =:= $-; S =:= $+ -> Pos + 2;
                       _ -> Pos + 1
                   end,
            digits(Rest, Sign, true, false);
        _ ->
            Pos
    end.

digits(Rest, Pos, StartOfBlock, Hex) ->
    Digit = case Hex of
                true -> fun otel_db_lexer:is_hex_digit/1;
                false -> fun otel_db_lexer:is_digit/1
            end,
    case Rest of
        <<_:Pos/binary, $_, D, _/binary>> when not StartOfBlock ->
            case Digit(D) of
                true -> digits(Rest, Pos + 1, false, Hex);
                false -> Pos
            end;
        <<_:Pos/binary, D, _/binary>> ->
            case Digit(D) of
                true -> digits(Rest, Pos + 1, false, Hex);
                false -> Pos
            end;
        _ ->
            Pos
    end.

number_end(Rest, Pos) ->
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
                               case is_word(Tag) of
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

dollar(Rest, Pos, Heredocs) ->
    case Heredocs of
        #{Pos := End} -> {literal, End - Pos};
        _ -> dollar_word(Rest)
    end.

dollar_word(<<"$", C, _/binary>> = Rest) when ?IS_CH_WORD(C) ->
    {word, span(Rest, 1, fun(B) -> ?IS_CH_WORD(B) orelse B =:= $$ end)};
dollar_word(_Rest) ->
    {punct, 1}.

is_word(<<C, Rest/binary>>) when ?IS_CH_WORD(C) -> is_word(Rest);
is_word(<<>>) -> true;
is_word(_Tag) -> false.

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

