-module(opentelemetry_beam_system_monitor).

-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").

-export([child_specs/0, start_link/2, max_heap_size_filter/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(REPEAT_AFTER_MS, 60000).
-define(FILTER, opentelemetry_beam_max_heap_size).

%% The host's max_heap_size is read here, before the server sets ours, so a restarted server
%% does not take ours for the host's.
child_specs() ->
    case opentelemetry_beam_system_monitor_config:watches() of
        [] ->
            [];
        Watches ->
            Host = erlang:system_info(max_heap_size),
            [#{id => ?MODULE, start => {?MODULE, start_link, [Watches, Host]}}]
    end.

start_link(Watches, Host) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, {Watches, Host}, []).

init({Watches, Host}) ->
    process_flag(trap_exit, true),
    _ = logger:remove_primary_filter(?FILTER),
    MaxHeapSize = case lists:keytake(max_heap_size, 1, Watches) of
                      {value, {max_heap_size, Ours}, Events} ->
                          hold_system_monitor(Events),
                          hold_max_heap_size(Ours, Host),
                          _ = logger:add_primary_filter(?FILTER, {fun ?MODULE:max_heap_size_filter/2, self()}),
                          #{ours => Ours, host => Host};
                      false ->
                          hold_system_monitor(Watches),
                          none
                  end,
    erlang:send_after(?REPEAT_AFTER_MS, self(), forget_reported),
    {ok, #{reported => #{}, max_heap_size => MaxHeapSize}}.

%% The VM has one system monitor per node. This takes it only while nobody holds it, and the VM
%% clears it when this process exits if it is still ours, so the host's always wins. A host
%% monitor set between the check and the swap is handed back.
hold_system_monitor([]) ->
    ok;
hold_system_monitor(Options) ->
    case erlang:system_monitor() of
        undefined ->
            hand_back(erlang:system_monitor(self(), Options));
        Host ->
            ?LOG_WARNING("opentelemetry_beam leaves the system monitor ~0p in place and reports no "
                         "system monitor events", [Host])
    end.

%% The VM rejects a monitor whose process has exited.
hand_back(undefined) ->
    ok;
hand_back(Host) ->
    try erlang:system_monitor(Host) of
        _ -> ok
    catch
        error:badarg ->
            _ = erlang:system_monitor(undefined),
            ok
    end.

%% The default applies to processes spawned after it is set. Ours replaces only the host's
%% unlimited default; a host limit stays and its reports become spans too.
hold_max_heap_size(Ours, Host) ->
    case erlang:system_info(max_heap_size) of
        Ours ->
            ok;
        #{size := 0} = Host ->
            swap_max_heap_size(Host, Ours);
        HostLimit ->
            ?LOG_NOTICE("opentelemetry_beam leaves max_heap_size ~0p in place", [HostLimit])
    end.

%% A max_heap_size set between the check and the swap is put back.
swap_max_heap_size(Expected, New) ->
    case erlang:system_info(max_heap_size) of
        Expected ->
            case erlang:system_flag(max_heap_size, New) of
                Expected -> ok;
                Changed -> _ = erlang:system_flag(max_heap_size, Changed), ok
            end;
        _ ->
            ok
    end.

%% The VM reports a process over its max_heap_size through the logger. The filter adds a span and
%% keeps the log line.
max_heap_size_filter(#{meta := #{error_logger := #{emulator := true}}, msg := {Format, Args}}, Server)
  when is_list(Format) ->
    case string:find(Format, "maximum heap size reached") of
        nomatch -> ignore;
        _ -> max_heap_size_reached(Server, Args), ignore
    end;
max_heap_size_filter(_, _) ->
    ignore.

%% On a distributed node the report's arguments carry the node name after the pid.
max_heap_size_reached(Server, [Pid, Node | Rest]) when is_atom(Node) ->
    max_heap_size_reached(Server, [Pid | Rest]);
max_heap_size_reached(Server, [Pid, Limit, _TotalHeapSize, _Kill, _ErrorLogger, _QueueLength, GcInfo | _])
  when is_pid(Pid), is_integer(Limit), is_list(GcInfo) ->
    Server ! {monitor, Pid, max_heap_size, {Limit, GcInfo}};
max_heap_size_reached(_, _) ->
    ok.

terminate(_Reason, #{max_heap_size := #{ours := Ours, host := Host}}) ->
    _ = logger:remove_primary_filter(?FILTER),
    swap_max_heap_size(Ours, Host);
terminate(_Reason, #{max_heap_size := none}) ->
    ok.

handle_call(_Request, _From, State) ->
    {reply, ok, State}.

handle_cast(_Request, State) ->
    {noreply, State}.

%% A process over a threshold can trigger an event on every garbage collection or schedule. Inside
%% the minute a heap event is reported again each time the heap more than doubles, so the spans
%% reach its peak; other events have no heap size, 0, and never more than double.
handle_info({monitor, _Pid, long_message_queue, false}, State) ->
    {noreply, State};
handle_info({monitor, Subject, Event, Info}, #{reported := Reported} = State) ->
    Now = erlang:monotonic_time(millisecond),
    Words = opentelemetry_beam_system_monitor_span:heap_words(Event, Info),
    case Reported of
        #{{Event, Subject} := {At, Last}} when Now - At < ?REPEAT_AFTER_MS, Words =< 2 * Last ->
            {noreply, State};
        _ ->
            opentelemetry_beam_system_monitor_span:report(Event, Subject, Info),
            {noreply, State#{reported := Reported#{{Event, Subject} => {Now, Words}}}}
    end;
handle_info(forget_reported, #{reported := Reported} = State) ->
    Now = erlang:monotonic_time(millisecond),
    erlang:send_after(?REPEAT_AFTER_MS, self(), forget_reported),
    {noreply, State#{reported := maps:filter(fun(_Key, {At, _}) -> Now - At < ?REPEAT_AFTER_MS end, Reported)}};
handle_info(_Info, State) ->
    {noreply, State}.
