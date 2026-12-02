-module(otel_db_query_text).

-export([attributes/4, mode/1, truncate/1]).

-define(MAX_BYTES, 2048).
-define(MAX_LEXED_BYTES, 16384).

-spec mode(#{query_sanitization := boolean(), opt_out_attrs := [atom()]}) ->
    disabled | plain | obfuscated.
mode(#{opt_out_attrs := OptOut, query_sanitization := Sanitize}) ->
    case {lists:member('db.query.text', OptOut), Sanitize} of
        {true, _} -> disabled;
        {false, true} -> obfuscated;
        {false, false} -> plain
    end.

%% A SQL statement's attributes for the span and its duration measurement: db.query.summary and
%% db.collection.name, which is Source, since a statement may name several tables; and for the
%% span alone db.query.text, as Mode says. Both are read from the statement's first tokens only.
-spec attributes(iodata(), binary() | nil | undefined, disabled | plain | obfuscated,
                 postgresql | clickhouse) -> {map(), map()}.
attributes(Statement, Source, Mode, Database) ->
    Sql = iolist_to_binary(Statement),
    Tokens = case Database of
                 postgresql -> otel_db_lexer_pg:tokens(Sql, ?MAX_LEXED_BYTES);
                 clickhouse -> otel_db_lexer_ch:tokens(Sql, ?MAX_LEXED_BYTES)
             end,
    {maybe_put('db.query.summary', otel_db_summary:summary(Tokens),
               maybe_put('db.collection.name', Source, #{})),
     case Mode of
         disabled -> #{};
         plain -> #{'db.query.text' => truncate(Sql)};
         obfuscated -> #{'db.query.text' => truncate(iolist_to_binary(emit(Tokens, ?MAX_BYTES)))}
     end}.

maybe_put(_Key, Value, Map) when Value =:= undefined; Value =:= nil -> Map;
maybe_put(Key, Value, Map) -> Map#{Key => Value}.

-spec truncate(binary()) -> binary().
%% Only a character cut at the end is dropped; text that was never valid UTF-8 is kept as it is.
truncate(<<Text:?MAX_BYTES/binary, _/binary>>) ->
    case unicode:characters_to_binary(Text) of
        {incomplete, Valid, _} -> Valid;
        _ -> Text
    end;
truncate(Text) ->
    Text.

emit([{Kind, Text} | Rest], Budget) when Budget > 0 ->
    Out = case Kind of
              literal -> <<"?">>;
              unknown -> <<"?">>;
              _ -> Text
          end,
    [Out | emit(Rest, Budget - byte_size(Out))];
emit(_Tokens, _Budget) ->
    [].
