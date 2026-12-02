-module(opentelemetry_beam_msacc).

-behaviour(gen_server).

-export([start_link/0, start/0, counters/0]).
-export([init/1, handle_call/3, handle_cast/2]).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

start() ->
    _ = counters(),
    ok.

%% perf_counter time per {Type, Id, State}; empty while the server is down.
counters() ->
    try
        gen_server:call(?MODULE, counters)
    catch
        exit:_ -> #{}
    end.

init([]) ->
    {ok, #{previous => #{}, totals => #{}}}.

%% Anything can turn microstate accounting off or reset its counters, as msacc:start/1 does, so
%% every call turns it back on and adds only what each counter gained since the previous call.
handle_call(counters, _From, #{previous := Previous, totals := Totals}) ->
    _ = erlang:system_flag(microstate_accounting, true),
    Sample = sample(),
    NewTotals = maps:fold(
                  fun(Key, Value, Acc) ->
                          Gain = case Previous of
                                     #{Key := Before} when Value >= Before -> Value - Before;
                                     _ -> Value
                                 end,
                          maps:update_with(Key, fun(Total) -> Total + Gain end, Gain, Acc)
                  end, Totals, Sample),
    {reply, NewTotals, #{previous => maps:merge(Previous, Sample), totals => NewTotals}}.

handle_cast(_Request, State) ->
    {noreply, State}.

sample() ->
    case erlang:statistics(microstate_accounting) of
        undefined ->
            #{};
        Threads ->
            maps:from_list([{{Type, Id, State}, Value}
                            || #{type := Type, id := Id, counters := Counters} <- Threads,
                               {State, Value} <- maps:to_list(Counters)])
    end.
