-module(otel_db_summary).

-export([summary/1]).

-define(MAX_BYTES, 255).

%% A name with its dotted parts unquoted and joined, keyed by its uppercased text when it is one bare
%% word, so that it may be a keyword.
-type item() :: {name, binary(), binary() | quoted} | {punct, binary()} | value.

%% How the next token is read: at the start of a statement, where any operation may come; at the
%% start of a parenthesis, where a query may; after WITH or EXPLAIN, where a query may still come;
%% after CREATE ... INDEX, until ON; after COPY's target, whose FROM names a file; as a target (a
%% list, after FROM, may name several); after a target in such a list, where aliases and a comma
%% may follow; or anywhere else.
-type expect() :: start | open | prefix | index | ignore | {target, list | single | copy} | listed
                | none.

%% The operation that a level of parentheses (or the statement) runs, if any: without one the
%% level is an expression, such as extract(year FROM t), where FROM names no table. A statement
%% that starts with no operation, such as DESCRIBE TABLE t, still names its tables.
-type level() :: {expect(), binary() | unknown | undefined}.

-type previous() :: {binary() | quoted | other, binary() | quoted | other}.

-type part() :: {operation | target, binary()}.

%% A statement's operations, uppercased, and targets, unquoted, in order, cut to whole parts within 255 bytes;
%% and every distinct target it names.
-spec summary([otel_db_lexer:token()]) -> {binary() | undefined, [binary()]}.
summary(Tokens) ->
    Items = items([T || {Kind, _} = T <- Tokens, Kind =/= space, Kind =/= comment]),
    Parts = parts(Items, {start, undefined}, [], {other, other}, []),
    Summary = case fit([Text || {_, Text} <- Parts], 0, []) of
                  [] -> undefined;
                  Fit -> iolist_to_binary(lists:join(<<" ">>, Fit))
              end,
    {Summary, lists:usort([Text || {target, Text} <- Parts])}.

%% Nothing after an unknown token is read: it may be data.
-spec items([otel_db_lexer:token()]) -> [item()].
items([{Kind, Text} | Rest]) when Kind =:= word; Kind =:= quoted ->
    name(Rest, [unquote(Kind, Text)], Kind);
items([{punct, P} | Rest]) ->
    [{punct, P} | items(Rest)];
items([{unknown, _} | _]) ->
    [];
items([_ | Rest]) ->
    [value | items(Rest)];
items([]) ->
    [].

name([{punct, <<".">>}, {Kind, Text} | Rest], Acc, _Kind) when Kind =:= word; Kind =:= quoted ->
    name(Rest, [unquote(Kind, Text) | Acc], quoted);
name(Rest, [Text], word) ->
    [{name, Text, otel_db_lexer:uppercase(Text)} | items(Rest)];
name(Rest, Acc, _Kind) ->
    [{name, iolist_to_binary(lists:join(<<".">>, lists:reverse(Acc))), quoted} | items(Rest)].

unquote(quoted, <<Q, Inside/binary>>) when Q =:= $"; Q =:= $` ->
    binary:replace(binary:part(Inside, 0, byte_size(Inside) - 1), <<Q, Q>>, <<Q>>, [global]);
unquote(quoted, <<16#E2, 16#80, 16#9C, Inside/binary>>) ->
    binary:part(Inside, 0, byte_size(Inside) - 3);
unquote(_Kind, Text) ->
    Text.

-spec parts([item()], level(), [level()], previous(), [part()]) -> [part()].
parts([], _Level, _Stack, _Previous, Acc) ->
    lists:reverse(Acc);
parts([{punct, <<";">>} | Rest], _Level, _Stack, _Previous, Acc) ->
    parts(Rest, {start, undefined}, [], {other, other}, Acc);
parts([{punct, <<"(">>} | Rest], {Expect, Operation}, Stack, Previous, Acc) ->
    parts(Rest, {open, undefined}, [{inside(Expect), Operation} | Stack], next(other, Previous),
          Acc);
parts([{punct, <<")">>} | Rest], _Level, [Outer | Stack], Previous, Acc) ->
    parts(Rest, Outer, Stack, next(other, Previous), Acc);
parts([Item | Rest], Level, Stack, Previous, Acc) ->
    {Next, Parts} = step(Item, Rest, Level, Previous),
    Key = case Item of
              {name, _, K} -> K;
              _ -> other
          end,
    parts(Rest, Next, Stack, next(Key, Previous), lists:reverse(Parts, Acc)).

next(Key, {Last, _}) -> {Key, Last}.

%% What a level resumes as once the parenthesis it opened closes.
inside(Expect) when Expect =:= start; Expect =:= open -> none;
inside({target, Mode}) -> after_target(Mode);
inside(Expect) -> Expect.

after_target(list) -> listed;
after_target(single) -> none;
after_target(copy) -> ignore.

-spec step(item(), [item()], level(), previous()) -> {level(), [part()]}.
step({name, _, Key} = Item, Rest, {start, _}, Previous) when is_binary(Key) ->
    case operation(Key) of
        undefined when Key =:= <<"WITH">>; Key =:= <<"EXPLAIN">> -> {{prefix, Key}, []};
        undefined -> step(Item, Rest, {none, unknown}, Previous);
        Next -> {{Next, Key}, [{operation, Key}]}
    end;
step({name, _, Key} = Item, Rest, {Expect, Operation} = Level, Previous)
  when Expect =:= open; Expect =:= prefix ->
    Query = lists:member(Key, [<<"SELECT">>, <<"INSERT">>, <<"UPDATE">>, <<"DELETE">>, <<"MERGE">>]),
    if
        Query -> {{operation(Key), Key}, [{operation, Key}]};
        Expect =:= open, Key =:= <<"WITH">> -> {{prefix, Key}, []};
        Expect =:= open -> step(Item, Rest, {none, Operation}, Previous);
        true -> {Level, []}
    end;
step(Item, Rest, {Expect, Operation}, Previous) when Expect =:= start; Expect =:= open ->
    step(Item, Rest, {none, Operation}, Previous);
step(_Item, _Rest, {Expect, _} = Level, _Previous) when Expect =:= prefix; Expect =:= ignore ->
    {Level, []};
step({name, _, <<"ON">>}, _Rest, {index, Operation}, _Previous) ->
    {{{target, single}, Operation}, []};
step(_Item, _Rest, {index, _} = Level, _Previous) ->
    {Level, []};
step({name, _, <<"FUNCTION">>}, [{name, _, _}, {punct, <<"(">>} | _], {{target, single}, _} = Level,
     _Previous) ->
    {Level, []};
step({name, _, Key}, _Rest, {{target, _}, _} = Level, _Previous)
  when Key =:= <<"ONLY">>; Key =:= <<"IF">>; Key =:= <<"NOT">>; Key =:= <<"EXISTS">>;
       Key =:= <<"LATERAL">>; Key =:= <<"TABLE">> ->
    {Level, []};
step({name, Text, Key} = Item, Rest, {{target, Mode}, Operation}, Previous) ->
    case is_keyword(Key) of
        true -> step(Item, Rest, {none, Operation}, Previous);
        false -> {{after_target(Mode), Operation}, [{target, Text}]}
    end;
step(Item, Rest, {{target, _}, Operation}, Previous) ->
    step(Item, Rest, {none, Operation}, Previous);
step({punct, <<",">>}, _Rest, {listed, Operation}, _Previous) ->
    {{{target, list}, Operation}, []};
step({name, _, Key} = Item, Rest, {listed, Operation} = Level, Previous) ->
    case is_keyword(Key) of
        true -> step(Item, Rest, {none, Operation}, Previous);
        false -> {Level, []}
    end;
step(_Item, _Rest, {listed, _} = Level, _Previous) ->
    {Level, []};
step({name, _, <<"SELECT">>}, _Rest, {none, Operation}, _Previous) ->
    {{none, case Operation of undefined -> <<"SELECT">>; _ -> Operation end},
     [{operation, <<"SELECT">>}]};
step({name, _, Key}, _Rest, {none, Operation}, Previous) when is_binary(Key), Operation =/= undefined ->
    {{clause(Key, Operation, Previous), Operation}, []};
step(_Item, _Rest, {none, _} = Level, _Previous) ->
    {Level, []}.

%% A keyword of a statement's own clauses, which in an expression mean something else: FROM in
%% IS [NOT] DISTINCT FROM, JOIN in ClickHouse's ARRAY JOIN.
clause(<<"FROM">>, _Operation, {<<"DISTINCT">>, Before}) when Before =:= <<"IS">>;
                                                            Before =:= <<"NOT">> -> none;
clause(<<"FROM">>, _Operation, _Previous) -> {target, list};
clause(<<"JOIN">>, _Operation, {<<"ARRAY">>, _}) -> none;
clause(<<"JOIN">>, _Operation, _Previous) -> {target, list};
clause(<<"USING">>, Operation, _Previous) when Operation =:= <<"DELETE">>;
                                              Operation =:= <<"MERGE">> -> {target, list};
clause(<<"INTO">>, _Operation, _Previous) -> {target, single};
clause(<<"TABLE">>, <<"DROP">>, _Previous) -> {target, list};
clause(<<"TABLE">>, _Operation, _Previous) -> {target, single};
clause(<<"INDEX">>, <<"CREATE">>, _Previous) -> index;
clause(_Key, _Operation, _Previous) -> none.

%% Operations a statement may start with, and how what follows each is read.
-spec operation(binary()) -> expect() | undefined.
operation(Key) ->
    case Key of
        <<"SELECT">> -> none;
        <<"INSERT">> -> none;
        <<"UPDATE">> -> {target, single};
        <<"DELETE">> -> none;
        <<"MERGE">> -> none;
        <<"COPY">> -> {target, copy};
        <<"TRUNCATE">> -> {target, list};
        <<"CREATE">> -> none;
        <<"ALTER">> -> none;
        <<"DROP">> -> none;
        <<"BEGIN">> -> none;
        <<"COMMIT">> -> none;
        <<"ROLLBACK">> -> none;
        <<"SAVEPOINT">> -> none;
        <<"RELEASE">> -> none;
        <<"SET">> -> none;
        <<"SHOW">> -> none;
        <<"LISTEN">> -> none;
        <<"UNLISTEN">> -> none;
        <<"NOTIFY">> -> none;
        <<"CALL">> -> {target, single};
        <<"VACUUM">> -> none;
        <<"ANALYZE">> -> none;
        <<"OPTIMIZE">> -> {target, single};
        <<"EXCHANGE">> -> none;
        <<"SYSTEM">> -> none;
        _ -> undefined
    end.

is_keyword(quoted) ->
    false;
is_keyword(Key) ->
    operation(Key) =/= undefined orelse
        lists:member(Key, [
            <<"FROM">>, <<"JOIN">>, <<"INNER">>, <<"LEFT">>, <<"RIGHT">>, <<"FULL">>,
            <<"OUTER">>, <<"CROSS">>, <<"NATURAL">>, <<"ON">>, <<"WHERE">>, <<"GROUP">>,
            <<"ORDER">>, <<"HAVING">>, <<"LIMIT">>, <<"OFFSET">>, <<"UNION">>,
            <<"INTERSECT">>, <<"EXCEPT">>, <<"RETURNING">>, <<"VALUES">>, <<"FORMAT">>,
            <<"SETTINGS">>, <<"WINDOW">>, <<"FINAL">>, <<"SAMPLE">>, <<"PREWHERE">>,
            <<"ARRAY">>, <<"FOR">>, <<"USING">>, <<"INTO">>, <<"AS">>, <<"WITH">>,
            <<"DEFAULT">>, <<"TABLESAMPLE">>, <<"GLOBAL">>, <<"ANY">>, <<"ALL">>, <<"ASOF">>,
            <<"SEMI">>, <<"ANTI">>, <<"PASTE">>, <<"FETCH">>, <<"QUALIFY">>, <<"WHEN">>
        ]).

fit([Part | Rest], 0, Acc) when byte_size(Part) =< ?MAX_BYTES ->
    fit(Rest, byte_size(Part), [Part | Acc]);
fit([Part | Rest], Size, Acc) when Size > 0, Size + 1 + byte_size(Part) =< ?MAX_BYTES ->
    fit(Rest, Size + 1 + byte_size(Part), [Part | Acc]);
fit(_Parts, _Size, Acc) ->
    lists:reverse(Acc).
