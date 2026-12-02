-module(opentelemetry_beam_msacc).

-behaviour(gen_server).

-export([start_link/0, want/0, new_totals/0, counters/1]).
-export([init/1, handle_call/3, handle_cast/2, terminate/2]).

-ifdef(TEST).
-export([gains/2]).
-endif.

-define(WANTED, msacc_opt_in).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

want() ->
    ok = application:set_env(opentelemetry_beam, ?WANTED, true),
    try
        gen_server:call(?MODULE, turn_on)
    catch
        exit:_ -> ok
    end.

%% The totals belong to the meter callback that holds them, not to this application, so they
%% never go backwards across a restart of the application.
new_totals() ->
    Keys = maps:keys(sample()),
    Index = maps:from_list(lists:zip(Keys, lists:seq(1, length(Keys)))),
    {Index, atomics:new(length(Keys), [{signed, false}]), atomics:new(length(Keys), [{signed, false}])}.

%% perf_counter time per {Type, Id, State}; empty while the server is down.
counters(Totals) ->
    try
        gen_server:call(?MODULE, {counters, Totals})
    catch
        exit:_ -> #{}
    end.

init([]) ->
    process_flag(trap_exit, true),
    case application:get_env(opentelemetry_beam, ?WANTED, false) of
        true -> {ok, turn_on(false)};
        false -> {ok, false}
    end.

handle_call(turn_on, _From, TurnedOn) ->
    {reply, ok, turn_on(TurnedOn)};
handle_call({counters, {Index, Previous, Totals}}, _From, TurnedOn) ->
    Sample = maps:with(maps:keys(Index), sample()),
    Gains = gains(maps:map(fun(_, I) -> atomics:get(Previous, I) end, Index), Sample),
    Reply = maps:map(fun(Key, Value) ->
                             I = maps:get(Key, Index),
                             ok = atomics:put(Previous, I, Value),
                             atomics:add_get(Totals, I, maps:get(Key, Gains))
                     end, Sample),
    {reply, Reply, TurnedOn}.

handle_cast(_Request, TurnedOn) ->
    {noreply, TurnedOn}.

terminate(_Reason, true) ->
    _ = erlang:system_flag(microstate_accounting, false),
    ok;
terminate(_Reason, false) ->
    ok.

turn_on(true) ->
    true;
turn_on(false) ->
    not erlang:system_flag(microstate_accounting, true).

%% msacc:start/1 and msacc:reset/0 zero every counter at once, so one counter below its previous
%% value means all of them restarted from zero.
gains(Previous, Sample) ->
    Reset = lists:any(fun({Key, Value}) -> Value < maps:get(Key, Previous, 0) end, maps:to_list(Sample)),
    maps:map(fun(_Key, Value) when Reset -> Value;
                (Key, Value) -> Value - maps:get(Key, Previous, 0)
             end, Sample).

sample() ->
    maps:from_list([{{Type, Id, State}, Value}
                    || #{type := Type, id := Id, counters := Counters} <- erlang:statistics(microstate_accounting),
                       {State, Value} <- maps:to_list(Counters)]).
