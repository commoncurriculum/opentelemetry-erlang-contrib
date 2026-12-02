-module(opentelemetry_beam_msacc).

-behaviour(gen_server).

-export([new_table/0, start_link/0, enable/0, counters/0]).
-export([init/1, handle_call/3, handle_cast/2, terminate/2]).

-define(TABLE, ?MODULE).

%% Called by the supervisor, which owns the table, so the totals survive this server restarting.
new_table() ->
    ?TABLE = ets:new(?TABLE, [named_table, public]),
    true = ets:insert(?TABLE, [{previous, #{}}, {totals, #{}}, {enabled_here, false}]),
    ok.

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

enable() ->
    try
        gen_server:call(?MODULE, enable)
    catch
        exit:_ -> ok
    end.

%% perf_counter time per {Type, Id, State}; empty while the server is down.
counters() ->
    try
        gen_server:call(?MODULE, counters)
    catch
        exit:_ -> #{}
    end.

init([]) ->
    process_flag(trap_exit, true),
    {ok, undefined}.

handle_call(enable, _From, State) ->
    case erlang:system_flag(microstate_accounting, true) of
        false -> true = ets:insert(?TABLE, {enabled_here, true});
        true -> ok
    end,
    {reply, ok, State};
%% msacc:start/1 and msacc:reset/0 zero the VM's counters, so only what each counter gained
%% since the previous call is added, or all of it after a reset.
handle_call(counters, _From, State) ->
    [{previous, Previous}] = ets:lookup(?TABLE, previous),
    [{totals, Totals}] = ets:lookup(?TABLE, totals),
    Sample = sample(),
    NewTotals = maps:fold(
                  fun(Key, Value, Acc) ->
                          Gain = case Previous of
                                     #{Key := Before} when Value >= Before -> Value - Before;
                                     _ -> Value
                                 end,
                          maps:update_with(Key, fun(Total) -> Total + Gain end, Gain, Acc)
                  end, Totals, Sample),
    true = ets:insert(?TABLE, [{previous, Sample}, {totals, NewTotals}]),
    {reply, NewTotals, State}.

handle_cast(_Request, State) ->
    {noreply, State}.

%% Only on the supervisor's shutdown: after a crash the restarted server still owns accounting.
terminate(shutdown, _State) ->
    case ets:lookup(?TABLE, enabled_here) of
        [{enabled_here, true}] ->
            _ = erlang:system_flag(microstate_accounting, false),
            true = ets:insert(?TABLE, {enabled_here, false}),
            ok;
        _ ->
            ok
    end;
terminate(_Reason, _State) ->
    ok.

sample() ->
    maps:from_list([{{Type, Id, State}, Value}
                    || #{type := Type, id := Id, counters := Counters} <- erlang:statistics(microstate_accounting),
                       {State, Value} <- maps:to_list(Counters)]).
