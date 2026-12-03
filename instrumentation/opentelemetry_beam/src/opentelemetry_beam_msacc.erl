-module(opentelemetry_beam_msacc).

-behaviour(gen_server).

-export([setup/1, start_link/0]).
-export([init/1, handle_call/3, handle_cast/2]).

-export_type([collector/0]).

-ifdef(TEST).
-export([gains/2, observations/1]).
-endif.

-type key() :: {Type :: atom(), Id :: non_neg_integer(), State :: atom()}.
-opaque collector() :: {#{key() => pos_integer()}, PreviousSample :: atomics:atomics_ref(),
                        Totals :: atomics:atomics_ref()}.

setup(Meter) ->
    case msacc:available() of
        true ->
            keep_accounting_on(),
            Instruments = [otel_meter:create_observable_counter(
                             Meter, Name, #{description => Description, unit => 's'})
                           || {_, Name, Description} <- instruments()],
            otel_meter:register_callback(Meter, Instruments, fun observe/1, new_collector()),
            ok;
        false ->
            ok
    end.

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Meter readers can run the callback concurrently. This server holds no state: it is the one
%% writer of every collector's atomics, so no gain is counted twice.
init([]) ->
    {ok, no_state}.

handle_call({advance, Collector}, _From, no_state) ->
    {reply, advance(Collector), no_state}.

handle_cast(_Request, State) ->
    {noreply, State}.

advance({Index, PreviousSample, Totals}) ->
    keep_accounting_on(),
    Sample = maps:with(maps:keys(Index), sample()),
    Previous = maps:map(fun(_, I) -> atomics:get(PreviousSample, I) end, Index),
    Gains = gains(Previous, Sample),
    maps:map(fun(Key, Value) ->
                     I = maps:get(Key, Index),
                     ok = atomics:put(PreviousSample, I, Value),
                     atomics:add_get(Totals, I, maps:get(Key, Gains))
             end, Sample).

keep_accounting_on() ->
    _ = erlang:system_flag(microstate_accounting, true),
    ok.

%% The totals belong to the meter callback that holds them, not to this application, so they
%% never go backwards across a restart of the application.
-spec new_collector() -> collector().
new_collector() ->
    Keys = maps:keys(sample()),
    Index = maps:from_list(lists:zip(Keys, lists:seq(1, length(Keys)))),
    {Index, atomics:new(length(Keys), [{signed, false}]), atomics:new(length(Keys), [{signed, false}])}.

observe(Collector) ->
    observations(totals(Collector)).

%% Empty while the server is down.
-spec totals(collector()) -> #{key() => non_neg_integer()}.
totals(Collector) ->
    try
        gen_server:call(?MODULE, {advance, Collector})
    catch
        exit:_ -> #{}
    end.

%% msacc:start/1 and msacc:reset/0 ask each thread to zero its counters, so a thread's counters
%% restart from zero together but threads restart one after another. One counter of a thread below
%% its previous value means all of that thread's counters restarted.
gains(Previous, Sample) ->
    Reset = maps:fold(fun({Type, Id, _} = Key, Value, Acc) ->
                              case Value < maps:get(Key, Previous, 0) of
                                  true -> Acc#{{Type, Id} => true};
                                  false -> Acc
                              end
                      end, #{}, Sample),
    maps:map(fun({Type, Id, _}, Value) when is_map_key({Type, Id}, Reset) -> Value;
                (Key, Value) -> Value - maps:get(Key, Previous, 0)
             end, Sample).

%% A thread type a later VM adds has no instrument and is skipped.
observations(Totals) ->
    SecondAsPerfCounter = erlang:convert_time_unit(1, second, perf_counter),
    ByName =
        maps:fold(
          fun({Type, Id, State}, Value, Acc) ->
                  case lists:keyfind(Type, 1, instruments()) of
                      false ->
                          Acc;
                      {Type, Name, _} ->
                          Point = {Value / SecondAsPerfCounter,
                                   #{'beam.cpu.logical_number' => Id, 'beam.cpu.work' => State}},
                          maps:update_with(Name, fun(Points) -> [Point | Points] end, [Point], Acc)
                  end
          end, #{}, Totals),
    maps:to_list(ByName).

-spec sample() -> #{key() => non_neg_integer()}.
sample() ->
    maps:from_list([{{Type, Id, State}, Value}
                    || #{type := Type, id := Id, counters := Counters} <- erlang:statistics(microstate_accounting),
                       {State, Value} <- maps:to_list(Counters)]).

instruments() ->
    [{async, 'beam.cpu.async.time',
      <<"Async threads are used by various linked-in drivers (mainly the file drivers) do "
        "offload non-CPU intensive work. See erl +A for more details.">>},
     {aux, 'beam.cpu.aux.time',
      <<"Takes care of any work that is not specifically assigned to a scheduler.">>},
     {dirty_cpu_scheduler, 'beam.cpu.dirty_cpu_scheduler.time',
      <<"The threads for long running cpu intensive work. See erl +SDcpu for more details.">>},
     {dirty_io_scheduler, 'beam.cpu.dirty_io_scheduler.time',
      <<"The threads for long running I/O work. See erl +SDio for more details.">>},
     {poll, 'beam.cpu.poll.time',
      <<"Does the IO polling for the emulator. See erl +IOt for more details.">>},
     {scheduler, 'beam.cpu.scheduler.time',
      <<"The main execution threads that do most of the work. See erl +S for more details.">>}].
