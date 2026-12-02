-module(opentelemetry_beam_system_monitor).

-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").

-export([child_specs/0, start_link/1, max_heap_size_filter/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(REPEAT_AFTER_MS, 60000).
-define(FILTER, opentelemetry_beam_max_heap_size).

child_specs() ->
    case lists:flatmap(fun setting/1, [large_heap_bytes, long_gc_ms, long_schedule_ms, busy_port,
                                      busy_dist_port, long_message_queue, max_heap_size]) of
        [] -> [];
        Watches -> [#{id => ?MODULE, start => {?MODULE, start_link, [Watches]}}]
    end.

start_link(Watches) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Watches, []).

setting(Key) ->
    case application:get_env(opentelemetry_beam, Key) of
        undefined ->
            [];
        {ok, Value} ->
            case watch(Key, Value) of
                {ok, Watches} ->
                    Watches;
                {ignored, Why} ->
                    ?LOG_WARNING("opentelemetry_beam ignores ~ts ~0p: ~ts", [Key, Value, Why]),
                    []
            end
    end.

watch(large_heap_bytes, Bytes) ->
    WordSize = erlang:system_info(wordsize),
    case in_range(Bytes, WordSize) of
        true -> {ok, [{large_heap, Bytes div WordSize}]};
        false -> {ignored, expected_range(WordSize)}
    end;
watch(long_gc_ms, Ms) ->
    case in_range(Ms, 1) of
        true -> {ok, [{long_gc, Ms}]};
        false -> {ignored, expected_range(1)}
    end;
watch(long_schedule_ms, Ms) ->
    case in_range(Ms, 1) of
        true -> {ok, [{long_schedule, Ms}]};
        false -> {ignored, expected_range(1)}
    end;
watch(long_message_queue, {Disable, Enable}) when is_integer(Disable), 0 =< Disable, Disable < Enable ->
    case {in_range(Enable, 1), long_message_queue_supported()} of
        {true, true} -> {ok, [{long_message_queue, {Disable, Enable}}]};
        {true, false} -> {ignored, "the VM supports it from OTP 27"};
        {false, _} -> {ignored, expected_lengths()}
    end;
watch(long_message_queue, _) ->
    {ignored, expected_lengths()};
watch(Switch, Enabled) when is_boolean(Enabled) ->
    {ok, [Switch || Enabled]};
watch(_Switch, _) ->
    {ignored, "expected true or false"}.

in_range(Value, Min) ->
    is_integer(Value) andalso Min =< Value andalso Value =< max_limit().

expected_range(Min) ->
    io_lib:format("expected an integer from ~b to ~b", [Min, max_limit()]).

expected_lengths() ->
    io_lib:format("expected {Disable, Enable} with 0 =< Disable < Enable =< ~b", [max_limit()]).

%% erlang:system_monitor/2 takes limits up to an unsigned word, but on OTP 27 a long_message_queue
%% length only up to a signed word.
max_limit() ->
    (1 bsl (8 * erlang:system_info(wordsize) - 1)) - 1.

%% erlang:system_monitor/2 documents long_message_queue since OTP 27.0.
long_message_queue_supported() ->
    list_to_integer(erlang:system_info(otp_release)) >= 27.

init(Watches) ->
    process_flag(trap_exit, true),
    hold_system_monitor(lists:delete(max_heap_size, Watches)),
    _ = logger:remove_primary_filter(?FILTER),
    case lists:member(max_heap_size, Watches) of
        true -> _ = logger:add_primary_filter(?FILTER, {fun ?MODULE:max_heap_size_filter/2, self()});
        false -> ok
    end,
    erlang:send_after(?REPEAT_AFTER_MS, self(), forget_reported),
    {ok, #{reported => #{}}}.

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
max_heap_size_reached(Server, [Pid, Words | _]) when is_pid(Pid), is_integer(Words) ->
    Server ! {monitor, Pid, max_heap_size, Words};
max_heap_size_reached(_, _) ->
    ok.

terminate(_Reason, _State) ->
    _ = logger:remove_primary_filter(?FILTER),
    ok.

handle_call(_Request, _From, State) ->
    {reply, ok, State}.

handle_cast(_Request, State) ->
    {noreply, State}.

%% A process over a threshold can trigger an event on every garbage collection or schedule.
handle_info({monitor, _Pid, long_message_queue, false}, State) ->
    {noreply, State};
handle_info({monitor, Subject, Event, Info}, #{reported := Reported} = State) ->
    Now = erlang:monotonic_time(millisecond),
    case Reported of
        #{{Event, Subject} := At} when Now - At < ?REPEAT_AFTER_MS ->
            {noreply, State};
        _ ->
            opentelemetry_beam_system_monitor_span:report(Event, Subject, Info),
            {noreply, State#{reported := Reported#{{Event, Subject} => Now}}}
    end;
handle_info(forget_reported, #{reported := Reported} = State) ->
    Now = erlang:monotonic_time(millisecond),
    erlang:send_after(?REPEAT_AFTER_MS, self(), forget_reported),
    {noreply, State#{reported := maps:filter(fun(_Key, At) -> Now - At < ?REPEAT_AFTER_MS end, Reported)}};
handle_info(_Info, State) ->
    {noreply, State}.
