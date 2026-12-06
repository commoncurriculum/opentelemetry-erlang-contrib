-module(opentelemetry_beam_SUITE).

-compile(export_all).
-compile(nowarn_export_all).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").
-include_lib("opentelemetry_experimental/include/otel_metrics.hrl").
-include_lib("opentelemetry_api/include/opentelemetry.hrl").
-include_lib("opentelemetry/include/otel_span.hrl").

all() ->
    [
        counts_against_limits,
        memory_by_type_and_state,
        scheduler_utilization,
        scheduler_counts,
        port_io_by_network_direction,
        cpu_time_opt_in,
        persistent_terms,
        dets_count_never_starts_the_dets_server,
        large_heap,
        large_heap_memory_counts_the_off_heap_message_queue,
        long_gc,
        long_schedule,
        busy_port,
        long_message_queue,
        max_heap_size,
        max_heap_size_on_named_node,
        max_heap_size_counts_each_binary_once,
        max_heap_size_reports_the_heap_and_off_heap_binaries_it_counted,
        large_heap_is_reported_again_inside_the_minute_only_when_the_heap_more_than_doubles,
        context_switches,
        msacc_opt_in_reports_cpu_time,
        msacc_setup_turns_accounting_on_and_stopping_the_app_leaves_it_on,
        msacc_collection_after_an_external_stop_turns_accounting_back_on,
        msacc_counters_never_go_backwards_across_a_reset_or_a_restart,
        msacc_restarting_the_app_after_a_reset_keeps_totals_and_turns_accounting_back_on,
        msacc_a_reset_restarts_every_counter_of_a_thread_from_zero,
        msacc_a_sample_can_see_some_threads_reset_and_others_not,
        depends_on_runtime_tools,
        metrics_survive_the_scheduler_server_being_down,
        metrics_survive_the_msacc_server_being_down,
        msacc_skips_thread_types_it_has_no_instrument_for,
        monitor_work_per_subject_does_not_grow_with_the_subjects_reported,
        a_host_max_heap_size_limit_is_left_in_place,
        a_host_max_heap_size_set_while_running_survives_a_restart_and_the_stop,
        a_restarted_server_keeps_its_max_heap_size_and_the_stop_restores_the_host_default,
        the_v4_configuration_keeps_every_behaviour,
        settings_at_the_limit_are_installed,
        settings_out_of_range_are_ignored_with_a_warning_and_the_app_starts,
        a_host_system_monitor_at_start_is_left_in_place,
        a_host_system_monitor_set_while_running_survives_a_restart_and_the_stop,
        a_restarted_monitor_takes_the_free_system_monitor_again_and_the_stop_frees_it
    ].

init_per_suite(Config) ->
    application:set_env(opentelemetry_experimental, readers, [
        #{module => otel_metric_reader,
          config => #{exporter => {otel_metric_exporter_pid, self()}}}
    ]),
    {ok, _} = application:ensure_all_started(opentelemetry_experimental),
    {ok, _} = application:ensure_all_started(opentelemetry_beam),
    [{max_heap_size, erlang:system_info(max_heap_size)} | Config].

end_per_suite(_Config) ->
    application:stop(opentelemetry_beam),
    application:stop(opentelemetry_experimental).

init_per_testcase(_, Config) ->
    ok = application:stop(opentelemetry_experimental),
    application:set_env(opentelemetry_experimental, readers, [
        #{module => otel_metric_reader,
          config => #{exporter => {otel_metric_exporter_pid, self()}}}
    ]),
    {ok, _} = application:ensure_all_started(opentelemetry_experimental),
    ok = opentelemetry_beam_metrics:setup(),
    Config.

end_per_testcase(_, Config) ->
    _ = [logger:remove_handler(Id) || #{id := Id, module := ?MODULE} <- logger:get_handler_config()],
    restart_with_monitor_options([]),
    _ = erlang:system_monitor(undefined),
    _ = erlang:system_flag(max_heap_size, proplists:get_value(max_heap_size, Config)),
    case erlang:system_flag(microstate_accounting, false) of
        false -> ok;
        true -> {fail, microstate_accounting_left_on}
    end.

counts_against_limits(_Config) ->
    Metrics = collect(),
    lists:foreach(
      fun({Count, Limit}) ->
              CountValue = single_value(Count, Metrics),
              LimitValue = single_value(Limit, Metrics),
              ?assert(CountValue >= 1 andalso CountValue =< LimitValue, {Count, CountValue, LimitValue})
      end,
      [{'beam.atom.count', 'beam.atom.limit'},
       {'beam.ets.count', 'beam.ets.limit'},
       {'beam.port.count', 'beam.port.limit'},
       {'beam.process.count', 'beam.process.limit'}]),
    ?assertEqual(1, single_value('beam.node.count', Metrics)),
    ok.

memory_by_type_and_state(_Config) ->
    Metrics = collect(),
    ?assertEqual([atom, binary, code, ets, other],
                 lists:sort([maps:get('beam.memory.type', A) || {_, A} <- points('beam.memory.system', Metrics)])),
    ?assertEqual([processes, system],
                 lists:sort([maps:get('beam.memory.type', A) || {_, A} <- points('beam.memory.allocated', Metrics)])),
    ?assertEqual([free, used],
                 lists:sort([maps:get('beam.memory.state', A) || {_, A} <- points('beam.memory.processes', Metrics)])),
    ok.

scheduler_utilization(_Config) ->
    Utilization = single_value('beam.cpu.scheduler.utilization', collect()),
    ?assert(Utilization >= 0 andalso Utilization =< 1, Utilization),
    ok.

scheduler_counts(_Config) ->
    Metrics = collect(),
    ?assertEqual(erlang:system_info(dirty_io_schedulers),
                 single_value('beam.cpu.dirty_io_scheduler.count', Metrics)),
    ok.

port_io_by_network_direction(_Config) ->
    ?assertEqual(['receive', transmit],
                 lists:sort([maps:get('network.io.direction', A) || {_, A} <- points('beam.port.io', collect())])),
    ok.

cpu_time_opt_in(_Config) ->
    ok = opentelemetry_beam_metrics:setup(#{opt_in => #{'beam.cpu.time' => true}}),
    [{Seconds, Attributes}] = points('beam.cpu.time', collect()),
    ?assertEqual(#{}, Attributes),
    ?assert(Seconds > 0, Seconds),
    ok.

persistent_terms(_Config) ->
    persistent_term:put({?MODULE, persistent_terms}, lists:seq(1, 1000)),
    Metrics = collect(),
    persistent_term:erase({?MODULE, persistent_terms}),
    ?assert(single_value('beam.persistent_term.count', Metrics) >= 1),
    ?assert(single_value('beam.persistent_term.memory', Metrics) > 1000),
    ok.

dets_count_never_starts_the_dets_server(Config) ->
    %% dets restarts its server with start_child, which fails while a terminated spec is present.
    [begin
         _ = supervisor:terminate_child(kernel_safe_sup, Id),
         _ = supervisor:delete_child(kernel_safe_sup, Id)
     end || Id <- [dets, dets_sup]],
    ?assertEqual(undefined, whereis(dets)),
    ?assertEqual(0, single_value('beam.dets.count', collect())),
    ?assertEqual(undefined, whereis(dets)),
    File = filename:join(proplists:get_value(priv_dir, Config), "count.dets"),
    {ok, Table} = dets:open_file(?MODULE, [{file, File}]),
    try
        ?assertEqual(1, single_value('beam.dets.count', collect()))
    after
        ok = dets:close(Table)
    end.

large_heap(_Config) ->
    start_system_monitor(large_heap_bytes, 20000000),
    Self = self(),
    Pid = spawn_link(fun() ->
                             true = register(opentelemetry_beam_large, self()),
                             Parent = otel_tracer:start_span(opentelemetry:get_tracer(), <<"parent">>, #{}),
                             otel_tracer:set_current_span(Parent),
                             Self ! {parent, Parent},
                             Big = lists:seq(1, 4000000),
                             receive stop -> length(Big) end
                     end),
    Parent = receive {parent, P} -> P end,
    {Attributes, Links} = receive_span(<<"beam.process.large_heap">>, Pid),
    Pid ! stop,
    stop_system_monitor(large_heap_bytes),
    ?assertEqual([{Parent#span_ctx.trace_id, Parent#span_ctx.span_id}],
                 [{TraceId, SpanId} || #link{trace_id = TraceId, span_id = SpanId} <- Links]),
    ?assertMatch(#{'beam.process.registered_name' := <<"opentelemetry_beam_large">>,
                   'beam.process.initial_call' := <<"erlang:apply/2">>,
                   'beam.process.message_queue.length' := 0},
                 Attributes),
    ?assert(maps:get('beam.process.heap.memory', Attributes) >= 20000000),
    ?assert(is_integer(maps:get('beam.process.memory', Attributes))),
    ?assertEqual(list_to_binary(pid_to_list(Pid)), maps:get('beam.process.pid', Attributes)),
    ?assertMatch(<<_/binary>>, maps:get('code.stacktrace', Attributes)),
    ok.

large_heap_memory_counts_the_off_heap_message_queue(_Config) ->
    start_system_monitor(large_heap_bytes, 20000000),
    Self = self(),
    %% A minimum heap over the threshold makes the one collection report large_heap, without the
    %% seconds a loaded host can spend growing a heap that large.
    Pid = spawn_opt(fun() ->
                            _ = process_flag(message_queue_data, off_heap),
                            Self ! queue_off_heap,
                            receive collect -> ok end,
                            erlang:garbage_collect(),
                            receive stop -> ok end
                    end, [link, {min_heap_size, 20000000 div erlang:system_info(wordsize)}]),
    receive queue_off_heap -> ok end,
    Message = lists:seq(1, 25000),
    [Pid ! {filler, Message} || _ <- lists:seq(1, 200)],
    QueuedBytes = 200 * erts_debug:flat_size(Message) * erlang:system_info(wordsize),
    Pid ! collect,
    {Attributes, _} = receive_span(<<"beam.process.large_heap">>, Pid),
    unlink(Pid),
    exit(Pid, kill),
    stop_system_monitor(large_heap_bytes),
    ?assert(maps:get('beam.process.heap.memory', Attributes) >= 20000000),
    ?assert(maps:get('beam.process.memory', Attributes) >= QueuedBytes,
            {maps:get('beam.process.memory', Attributes), QueuedBytes}),
    ?assert(maps:get('beam.process.heap.memory', Attributes) < QueuedBytes,
            {maps:get('beam.process.heap.memory', Attributes), QueuedBytes}).

long_gc(_Config) ->
    start_system_monitor(long_gc_ms, 1),
    Pid = spawn_link(fun() -> collect_large_heap(opentelemetry_beam_long_gc) end),
    {Attributes, _} = receive_span(<<"beam.process.long_gc">>, Pid),
    Pid ! stop,
    stop_system_monitor(long_gc_ms),
    ?assertMatch(#{'beam.process.registered_name' := <<"opentelemetry_beam_long_gc">>}, Attributes),
    ?assert(maps:get('beam.process.gc.duration', Attributes) >= 0.001),
    ok.

long_schedule(_Config) ->
    start_system_monitor(long_schedule_ms, 1),
    Pid = spawn_link(fun() ->
                             true = register(opentelemetry_beam_long_schedule, self()),
                             Table = ets:new(?MODULE, []),
                             true = ets:insert(Table, [{N} || N <- lists:seq(1, 3000000)]),
                             receive stop -> ok end
                     end),
    {Attributes, _} = receive_span(<<"beam.process.long_schedule">>, Pid),
    Pid ! stop,
    stop_system_monitor(long_schedule_ms),
    ?assertMatch(#{'beam.process.registered_name' := <<"opentelemetry_beam_long_schedule">>}, Attributes),
    ?assert(maps:get('beam.process.schedule.duration', Attributes) >= 0.001),
    ok.

busy_port(_Config) ->
    start_system_monitor(busy_port, true),
    Self = self(),
    Pid = spawn(fun() ->
                        true = register(opentelemetry_beam_busy_port, self()),
                        Port = open_port({spawn, "sleep 30"}, [binary, {busy_limits_port, {1024, 2048}}]),
                        Self ! {port, Port},
                        [port_command(Port, binary:copy(<<1>>, 100000)) || _ <- lists:seq(1, 10)]
                end),
    Port = receive {port, P} -> P end,
    {Attributes, _} = receive_span(<<"beam.process.busy_port">>, Pid),
    exit(Pid, kill),
    try port_close(Port) catch error:badarg -> ok end,
    stop_system_monitor(busy_port),
    ?assertMatch(#{'beam.process.registered_name' := <<"opentelemetry_beam_busy_port">>,
                   'beam.port.name' := <<"sleep 30">>},
                 Attributes),
    ?assertEqual(list_to_binary(erlang:port_to_list(Port)), maps:get('beam.port.id', Attributes)),
    ok.

long_message_queue(_Config) ->
    case try erlang:system_monitor(self(), [{long_message_queue, {1, 2}}]) catch error:badarg -> unsupported end of
        unsupported ->
            {skip, long_message_queue_unsupported};
        _ ->
            erlang:system_monitor(undefined),
            start_system_monitor(long_message_queue, {100, 1000}),
            Pid = spawn_link(fun() ->
                                     true = register(opentelemetry_beam_long_queue, self()),
                                     receive stop -> ok end
                             end),
            [Pid ! {filler, N} || N <- lists:seq(1, 2000)],
            {Attributes, _} = receive_span(<<"beam.process.long_message_queue">>, Pid),
            Pid ! stop,
            stop_system_monitor(long_message_queue),
            ?assertMatch(#{'beam.process.registered_name' := <<"opentelemetry_beam_long_queue">>}, Attributes),
            ?assert(maps:get('beam.process.message_queue.length', Attributes) >= 1000),
            ok
    end.

max_heap_size(_Config) ->
    assert_max_heap_size_span().

max_heap_size_on_named_node(_Config) ->
    _ = os:cmd(os:find_executable("epmd") ++ " -daemon"),
    wait_for_epmd(erlang:monotonic_time(millisecond) + 10000),
    {ok, _} = net_kernel:start([opentelemetry_beam_max_heap_size, shortnames]),
    try
        assert_max_heap_size_span()
    after
        net_kernel:stop()
    end.

%% epmd -daemon returns before the new daemon listens.
wait_for_epmd(Deadline) ->
    case erl_epmd:names() of
        {ok, _} ->
            ok;
        {error, Reason} ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> receive after 10 -> wait_for_epmd(Deadline) end;
                false -> ct:fail({epmd_not_listening, Reason})
            end
    end.

assert_max_heap_size_span() ->
    Before = erlang:system_info(max_heap_size),
    Words = 10000000 div erlang:system_info(wordsize),
    ok = logger:add_handler(max_heap_size_test, ?MODULE, #{config => #{pid => self()}}),
    try
        start_system_monitor(max_heap_size_bytes, 10000000),
        ?assertEqual(undefined, erlang:system_monitor()),
        ?assertEqual(#{size => Words, kill => false, error_logger => true, include_shared_binaries => true},
                     erlang:system_info(max_heap_size)),
        Self = self(),
        Pid = spawn_link(fun() ->
                                 true = register(opentelemetry_beam_max_heap, self()),
                                 Parent = otel_tracer:start_span(opentelemetry:get_tracer(), <<"parent">>, #{}),
                                 otel_tracer:set_current_span(Parent),
                                 Self ! {parent, Parent},
                                 Big = lists:seq(1, Words),
                                 erlang:garbage_collect(),
                                 receive stop -> length(Big) end
                         end),
        Parent = receive {parent, P} -> P end,
        {Attributes, Links} = receive_span(<<"beam.process.max_heap_size">>, Pid),
        receive
            {logged, {Format, [Pid | _]}} ->
                ?assertNotEqual(nomatch, string:find(Format, "maximum heap size reached"))
        after 5000 ->
                ct:fail(max_heap_size_not_logged)
        end,
        ?assert(is_process_alive(Pid)),
        Pid ! stop,
        stop_system_monitor(max_heap_size_bytes),
        ?assertEqual([{Parent#span_ctx.trace_id, Parent#span_ctx.span_id}],
                     [{TraceId, SpanId} || #link{trace_id = TraceId, span_id = SpanId} <- Links]),
        ?assertMatch(#{'beam.process.registered_name' := <<"opentelemetry_beam_max_heap">>},
                     Attributes),
        ?assertEqual(Words * erlang:system_info(wordsize), maps:get('beam.process.max_heap_size', Attributes)),
        ?assert(maps:get('beam.process.heap.memory', Attributes) >= Words * erlang:system_info(wordsize)),
        ?assert(is_integer(maps:get('beam.process.heap.binary.memory', Attributes))),
        ?assertEqual(Before, erlang:system_info(max_heap_size)),
        #{filters := Filters} = logger:get_primary_config(),
        ?assertNot(lists:keymember(opentelemetry_beam_max_heap_size, 1, Filters))
    after
        _ = logger:remove_handler(max_heap_size_test)
    end.

max_heap_size_counts_each_binary_once(_Config) ->
    start_system_monitor(max_heap_size_bytes, 10000000),
    Pid = spawn_link(fun() ->
                             receive {slices, Slices} -> ok end,
                             erlang:garbage_collect(),
                             receive stop -> length(Slices) end
                     end),
    Shared = binary:copy(<<1>>, 1000000),
    Pid ! {slices, [binary:part(Shared, Offset, 200) || Offset <- lists:seq(0, 999999, 10000)]},
    {Attributes, _} = receive_span(<<"beam.process.max_heap_size">>, Pid),
    Pid ! stop,
    stop_system_monitor(max_heap_size_bytes),
    ?assertEqual(byte_size(Shared), maps:get('beam.process.binary.memory', Attributes)).

max_heap_size_reports_the_heap_and_off_heap_binaries_it_counted(_Config) ->
    start_system_monitor(max_heap_size_bytes, 10000000),
    Pid = spawn_link(fun() ->
                             receive {binary, Binary} -> ok end,
                             erlang:garbage_collect(),
                             receive stop -> byte_size(Binary) end
                     end),
    Pid ! {binary, binary:copy(<<1>>, 16000000)},
    {Attributes, _} = receive_span(<<"beam.process.max_heap_size">>, Pid),
    Pid ! stop,
    stop_system_monitor(max_heap_size_bytes),
    ?assert(maps:get('beam.process.heap.binary.memory', Attributes) >= 16000000),
    ?assert(maps:get('beam.process.heap.memory', Attributes) < 1000000).

large_heap_is_reported_again_inside_the_minute_only_when_the_heap_more_than_doubles(_Config) ->
    start_system_monitor(large_heap_bytes, 20000000),
    Self = self(),
    Pid = spawn_link(fun() -> grow_on_request(Self, []) end),
    Pid ! {grow, 3000000},
    receive {grown, Pid} -> ok end,
    Largest = lists:max([maps:get('beam.process.heap.memory', Attributes)
                         || Attributes <- spans(<<"beam.process.large_heap">>, Pid, 1000)]),
    Pid ! {grow, 0},
    receive {grown, Pid} -> ok end,
    ?assertEqual([], spans(<<"beam.process.large_heap">>, Pid, 1000)),
    Pid ! {grow, 12000000},
    {Grown, _} = receive_span(<<"beam.process.large_heap">>, Pid),
    Pid ! stop,
    stop_system_monitor(large_heap_bytes),
    ?assert(maps:get('beam.process.heap.memory', Grown) > 2 * Largest,
            {Largest, maps:get('beam.process.heap.memory', Grown)}).

grow_on_request(Parent, Held) ->
    receive
        {grow, Length} ->
            More = [lists:seq(1, Length) | Held],
            erlang:garbage_collect(),
            Parent ! {grown, self()},
            grow_on_request(Parent, More);
        stop ->
            length(Held)
    end.

spans(Name, Pid, Ms) ->
    PidBinary = list_to_binary(pid_to_list(Pid)),
    receive
        {span, #span{name = Name, attributes = Attributes}} ->
            case otel_attributes:map(Attributes) of
                #{'beam.process.pid' := PidBinary} = Map -> [Map | spans(Name, Pid, Ms)];
                _ -> spans(Name, Pid, Ms)
            end
    after Ms ->
            []
    end.

log(#{msg := Msg}, #{config := #{pid := Pid}}) ->
    Pid ! {logged, Msg}.

collect_large_heap(Name) ->
    true = register(Name, self()),
    Big = lists:seq(1, 4000000),
    erlang:garbage_collect(),
    receive stop -> length(Big) end.

start_system_monitor(Key, Value) ->
    ok = application:stop(opentelemetry_beam),
    ok = application:stop(opentelemetry_experimental),
    ok = application:stop(opentelemetry),
    application:set_env(opentelemetry_beam, Key, Value),
    application:set_env(opentelemetry, processors,
                        [{otel_simple_processor, #{exporter => {otel_exporter_pid, self()}}}]),
    {ok, _} = application:ensure_all_started(opentelemetry_experimental),
    {ok, _} = application:ensure_all_started(opentelemetry_beam).

stop_system_monitor(Key) ->
    ok = application:stop(opentelemetry_beam),
    application:unset_env(opentelemetry_beam, Key),
    {ok, _} = application:ensure_all_started(opentelemetry_beam).

receive_span(Name, Pid) ->
    receive_span(Name, list_to_binary(pid_to_list(Pid)), erlang:monotonic_time(millisecond) + 30000).

receive_span(Name, Pid, Deadline) ->
    receive
        {span, #span{name = Name, attributes = Attributes, links = Links}} ->
            case otel_attributes:map(Attributes) of
                #{'beam.process.pid' := Pid} = Map -> {Map, otel_links:list(Links)};
                _ -> receive_span(Name, Pid, Deadline)
            end
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
            ct:fail({no_span, Name, Pid})
    end.

collect() ->
    otel_meter_server:force_flush(),
    collect(#{}).

collect(Acc) ->
    receive
        {otel_metric, #metric{name = Name, data = Data}} ->
            collect(Acc#{Name => datapoints(Data)})
    after 500 ->
            Acc
    end.

datapoints(#sum{datapoints = Points}) -> [{V, A} || #datapoint{value = V, attributes = A} <- Points];
datapoints(#gauge{datapoints = Points}) -> [{V, A} || #datapoint{value = V, attributes = A} <- Points];
datapoints(_) -> [].

points(Name, Metrics) ->
    case maps:find(Name, Metrics) of
        {ok, Points} -> Points;
        error -> ct:fail({missing_metric, Name, maps:keys(Metrics)})
    end.

single_value(Name, Metrics) ->
    [{Value, #{}}] = points(Name, Metrics),
    Value.

context_switches(_Config) ->
    ?assert(single_value('beam.process.context_switches', collect()) > 0).

msacc_opt_in_reports_cpu_time(_Config) ->
    ok = opentelemetry_beam_metrics:setup(#{opt_in => #{msacc => true}}),
    try
        _ = [erlang:phash2(lists:seq(1, 100000)) || _ <- lists:seq(1, 50)],
        Points = points('beam.cpu.scheduler.time', collect()),
        ?assert(lists:sum([V || {V, _} <- Points]) > 0, Points)
    after
        erlang:system_flag(microstate_accounting, false)
    end.

msacc_setup_turns_accounting_on_and_stopping_the_app_leaves_it_on(_Config) ->
    _ = erlang:system_flag(microstate_accounting, false),
    ok = opentelemetry_beam_metrics:setup(#{opt_in => #{msacc => true}}),
    ?assert(accounting_on()),
    ok = application:stop(opentelemetry_beam),
    try
        ?assert(accounting_on())
    after
        erlang:system_flag(microstate_accounting, false),
        {ok, _} = application:ensure_all_started(opentelemetry_beam)
    end.

msacc_collection_after_an_external_stop_turns_accounting_back_on(_Config) ->
    ok = opentelemetry_beam_metrics:setup(#{opt_in => #{msacc => true}}),
    try
        timer:sleep(100),
        Before = scheduler_time(),
        true = msacc:stop(),
        ?assertNot(accounting_on()),
        Stopped = scheduler_time(),
        ?assert(accounting_on()),
        _ = [erlang:phash2(lists:seq(1, 100000)) || _ <- lists:seq(1, 50)],
        Later = scheduler_time(),
        assert_no_decrease(Before, Stopped),
        assert_no_decrease(Stopped, Later),
        ?assert(lists:sum(maps:values(Later)) > lists:sum(maps:values(Stopped)))
    after
        erlang:system_flag(microstate_accounting, false)
    end.

msacc_counters_never_go_backwards_across_a_reset_or_a_restart(_Config) ->
    ok = opentelemetry_beam_metrics:setup(#{opt_in => #{msacc => true}}),
    try
        timer:sleep(300),
        Before = scheduler_time(),
        true = msacc:start(50),
        AfterReset = scheduler_time(),
        Old = whereis(opentelemetry_beam_msacc),
        exit(Old, kill),
        wait_for_restart(opentelemetry_beam_msacc, Old),
        AfterRestart = scheduler_time(),
        assert_no_decrease(Before, AfterReset),
        assert_no_decrease(AfterReset, AfterRestart)
    after
        erlang:system_flag(microstate_accounting, false)
    end.

msacc_restarting_the_app_after_a_reset_keeps_totals_and_turns_accounting_back_on(_Config) ->
    ok = opentelemetry_beam_metrics:setup(#{opt_in => #{msacc => true}}),
    try
        timer:sleep(300),
        Before = scheduler_time(),
        _ = msacc:reset(),
        timer:sleep(50),
        AfterReset = scheduler_time(),
        ok = application:stop(opentelemetry_beam),
        true = erlang:system_flag(microstate_accounting, false),
        {ok, _} = application:ensure_all_started(opentelemetry_beam),
        AfterRestart = scheduler_time(),
        ?assert(accounting_on()),
        _ = [erlang:phash2(lists:seq(1, 100000)) || _ <- lists:seq(1, 50)],
        timer:sleep(50),
        Later = scheduler_time(),
        assert_no_decrease(Before, AfterReset),
        assert_no_decrease(AfterReset, AfterRestart),
        assert_no_decrease(AfterRestart, Later),
        ?assert(lists:sum(maps:values(Later)) > lists:sum(maps:values(AfterRestart)))
    after
        erlang:system_flag(microstate_accounting, false)
    end.

msacc_a_reset_restarts_every_counter_of_a_thread_from_zero(_Config) ->
    ?assertEqual(#{{scheduler, 1, emulator} => 10, {scheduler, 1, gc} => 7},
                 opentelemetry_beam_msacc:gains(#{{scheduler, 1, emulator} => 100, {scheduler, 1, gc} => 5},
                                                #{{scheduler, 1, emulator} => 10, {scheduler, 1, gc} => 7})),
    ?assertEqual(#{{scheduler, 1, emulator} => 50, {scheduler, 1, gc} => 2},
                 opentelemetry_beam_msacc:gains(#{{scheduler, 1, emulator} => 100, {scheduler, 1, gc} => 5},
                                                #{{scheduler, 1, emulator} => 150, {scheduler, 1, gc} => 7})).

msacc_a_sample_can_see_some_threads_reset_and_others_not(_Config) ->
    Previous = #{{scheduler, 1, emulator} => 100, {scheduler, 1, gc} => 5,
                 {scheduler, 2, emulator} => 100, {scheduler, 2, gc} => 5,
                 {aux, 1, aux} => 40},
    Sample = #{{scheduler, 1, emulator} => 10, {scheduler, 1, gc} => 7,
               {scheduler, 2, emulator} => 130, {scheduler, 2, gc} => 6,
               {aux, 1, aux} => 45},
    ?assertEqual(#{{scheduler, 1, emulator} => 10, {scheduler, 1, gc} => 7,
                   {scheduler, 2, emulator} => 30, {scheduler, 2, gc} => 1,
                   {aux, 1, aux} => 5},
                 opentelemetry_beam_msacc:gains(Previous, Sample)).

accounting_on() ->
    Before = lists:sort(erlang:statistics(microstate_accounting)),
    timer:sleep(20),
    Before =/= lists:sort(erlang:statistics(microstate_accounting)).

assert_no_decrease(Earlier, Later) ->
    maps:foreach(fun(Attributes, Value) ->
                         ?assert(maps:get(Attributes, Later) >= Value,
                                 {Attributes, Value, maps:get(Attributes, Later)})
                 end, Earlier).

wait_for_restart(Name, Old) ->
    case whereis(Name) of
        Pid when is_pid(Pid), Pid =/= Old ->
            _ = sys:get_state(Pid),
            Pid;
        _ -> timer:sleep(10), wait_for_restart(Name, Old)
    end.

scheduler_time() ->
    maps:from_list([{Attributes, Value} || {Value, Attributes} <- points('beam.cpu.scheduler.time', collect())]).

metrics_survive_the_msacc_server_being_down(_Config) ->
    ok = supervisor:terminate_child(opentelemetry_beam_sup, opentelemetry_beam_msacc),
    try
        ok = opentelemetry_beam_metrics:setup(#{opt_in => #{msacc => true}}),
        Metrics = collect(),
        ?assert(single_value('beam.process.count', Metrics) > 0)
    after
        erlang:system_flag(microstate_accounting, false),
        {ok, _} = supervisor:restart_child(opentelemetry_beam_sup, opentelemetry_beam_msacc)
    end.

msacc_skips_thread_types_it_has_no_instrument_for(_Config) ->
    Second = erlang:convert_time_unit(1, second, perf_counter),
    ?assertEqual([{'beam.cpu.scheduler.time',
                   [{2.0, #{'beam.cpu.logical_number' => 1, 'beam.cpu.work' => emulator}}]}],
                 opentelemetry_beam_msacc:observations(
                   #{{scheduler, 1, emulator} => 2 * Second,
                     {opentelemetry_beam_future_thread_type, 1, emulator} => Second})).

depends_on_runtime_tools(_Config) ->
    {ok, Apps} = application:get_key(opentelemetry_beam, applications),
    _ = application:load(runtime_tools),
    {ok, RuntimeToolsModules} = application:get_key(runtime_tools, modules),
    ?assert(lists:member(scheduler, RuntimeToolsModules)),
    ?assert(lists:member(msacc, RuntimeToolsModules)),
    ?assert(lists:member(runtime_tools, Apps), Apps).

metrics_survive_the_scheduler_server_being_down(_Config) ->
    ok = supervisor:terminate_child(opentelemetry_beam_sup, opentelemetry_beam_scheduler),
    try
        Metrics = collect(),
        ?assert(single_value('beam.process.count', Metrics) > 0)
    after
        {ok, _} = supervisor:restart_child(opentelemetry_beam_sup, opentelemetry_beam_scheduler)
    end.

monitor_work_per_subject_does_not_grow_with_the_subjects_reported(_Config) ->
    start_system_monitor(long_gc_ms, 1000),
    Monitor = whereis(opentelemetry_beam_system_monitor),
    Few = monitor_reductions(Monitor, 2000),
    Many = monitor_reductions(Monitor, 8000),
    stop_system_monitor(long_gc_ms),
    flush_spans(),
    ct:pal("monitor reductions: ~b for 2000 live subjects, ~b for 8000", [Few, Many]),
    ?assert(Many / Few < 6, {Few, Many}).

monitor_reductions(Monitor, Count) ->
    Pids = [spawn(fun() -> receive stop -> ok end end) || _ <- lists:seq(1, Count)],
    {reductions, Before} = erlang:process_info(Monitor, reductions),
    [Monitor ! {monitor, Pid, long_gc, [{timeout, 2000}]} || Pid <- Pids],
    _ = sys:get_state(Monitor, 300000),
    {reductions, After} = erlang:process_info(Monitor, reductions),
    [Pid ! stop || Pid <- Pids],
    After - Before.

flush_spans() ->
    receive
        {span, _} -> flush_spans()
    after 0 -> ok
    end.

a_host_max_heap_size_limit_is_left_in_place(_Config) ->
    Before = erlang:system_flag(max_heap_size, #{size => 1000000, kill => true, error_logger => false}),
    Host = erlang:system_info(max_heap_size),
    ok = logger:add_handler(host_limit_test, ?MODULE, #{config => #{pid => self()}}),
    try
        restart_with_monitor_options([{max_heap_size_bytes, 80000000}, {long_gc_ms, 1000}]),
        receive_logs(["leaves max_heap_size"]),
        ?assertEqual(Host, erlang:system_info(max_heap_size)),
        {Pid, Ref} = spawn_monitor(fun() ->
                                           Big = lists:seq(1, 1000000),
                                           erlang:garbage_collect(),
                                           receive stop -> length(Big) end
                                   end),
        receive
            {'DOWN', Ref, process, Pid, Reason} -> ?assertEqual(killed, Reason)
        after 5000 ->
                ct:fail(not_killed_by_the_host_max_heap_size)
        end,
        Monitor = whereis(opentelemetry_beam_system_monitor),
        exit(Monitor, kill),
        wait_for_restart(opentelemetry_beam_system_monitor, Monitor),
        ?assertEqual(Host, erlang:system_info(max_heap_size)),
        ok = application:stop(opentelemetry_beam),
        ?assertEqual(Host, erlang:system_info(max_heap_size))
    after
        ok = logger:remove_handler(host_limit_test),
        erlang:system_flag(max_heap_size, Before),
        restart_with_monitor_options([])
    end.

a_host_max_heap_size_set_while_running_survives_a_restart_and_the_stop(_Config) ->
    Before = erlang:system_info(max_heap_size),
    HostLimit = #{size => 2000000, kill => false, error_logger => true, include_shared_binaries => false},
    try
        restart_with_monitor_options([{max_heap_size_bytes, 10000000}]),
        ?assertMatch(#{size := 1250000}, erlang:system_info(max_heap_size)),
        _ = erlang:system_flag(max_heap_size, HostLimit),
        Monitor = whereis(opentelemetry_beam_system_monitor),
        exit(Monitor, kill),
        wait_for_restart(opentelemetry_beam_system_monitor, Monitor),
        ?assertEqual(HostLimit, erlang:system_info(max_heap_size)),
        ok = application:stop(opentelemetry_beam),
        ?assertEqual(HostLimit, erlang:system_info(max_heap_size))
    after
        erlang:system_flag(max_heap_size, Before),
        restart_with_monitor_options([])
    end.

a_restarted_server_keeps_its_max_heap_size_and_the_stop_restores_the_host_default(_Config) ->
    Host = erlang:system_info(max_heap_size),
    try
        restart_with_monitor_options([{max_heap_size_bytes, 10000000}]),
        Ours = erlang:system_info(max_heap_size),
        ?assertMatch(#{size := 1250000, kill := false}, Ours),
        Monitor = whereis(opentelemetry_beam_system_monitor),
        exit(Monitor, kill),
        wait_for_restart(opentelemetry_beam_system_monitor, Monitor),
        ?assertEqual(Ours, erlang:system_info(max_heap_size)),
        ok = application:stop(opentelemetry_beam),
        ?assertEqual(Host, erlang:system_info(max_heap_size)),
        #{filters := Filters} = logger:get_primary_config(),
        ?assertNot(lists:keymember(opentelemetry_beam_max_heap_size, 1, Filters))
    after
        restart_with_monitor_options([])
    end.

the_v4_configuration_keeps_every_behaviour(_Config) ->
    Host = erlang:system_info(max_heap_size),
    try
        start_system_monitor(large_heap_bytes, 250000000),
        restart_with_monitor_options([{large_heap_bytes, 250000000}, {long_gc_ms, 200}, {long_schedule_ms, 200},
                                      {busy_port, true}, {busy_dist_port, true},
                                      {long_message_queue, {1000, 10000}}, {max_heap_size_bytes, 250000000}]),
        Words = 250000000 div erlang:system_info(wordsize),
        Monitor = whereis(opentelemetry_beam_system_monitor),
        {Monitor, Options} = erlang:system_monitor(),
        ?assertEqual(lists:sort([{large_heap, Words}, {long_gc, 200}, {long_schedule, 200}, busy_port,
                                 busy_dist_port, {long_message_queue, {1000, 10000}}]),
                     lists:sort(Options)),
        ?assertEqual(#{size => Words, kill => false, error_logger => true, include_shared_binaries => true},
                     erlang:system_info(max_heap_size)),
        Pid = spawn_link(fun() ->
                                 true = register(opentelemetry_beam_v4, self()),
                                 Big = lists:seq(1, Words div 2 + 1000000),
                                 erlang:garbage_collect(),
                                 receive stop -> length(Big) end
                         end),
        {LargeHeap, _} = receive_span(<<"beam.process.large_heap">>, Pid),
        {MaxHeapSize, _} = receive_span(<<"beam.process.max_heap_size">>, Pid),
        ?assert(is_process_alive(Pid)),
        unlink(Pid),
        Pid ! stop,
        ?assertMatch(#{'beam.process.registered_name' := <<"opentelemetry_beam_v4">>}, LargeHeap),
        ?assert(maps:get('beam.process.heap.memory', LargeHeap) >= 250000000),
        ?assertMatch(#{'beam.process.registered_name' := <<"opentelemetry_beam_v4">>,
                       'beam.process.max_heap_size' := 250000000}, MaxHeapSize),
        ok = application:stop(opentelemetry_beam),
        ?assertEqual(undefined, erlang:system_monitor()),
        ?assertEqual(Host, erlang:system_info(max_heap_size))
    after
        restart_with_monitor_options([]),
        flush_spans()
    end.

settings_at_the_limit_are_installed(_Config) ->
    Max = max_limit(),
    try
        restart_with_monitor_options([{large_heap_bytes, Max}, {long_gc_ms, Max}, {long_schedule_ms, Max},
                                      {busy_port, true}, {busy_dist_port, true}
                                      | [{long_message_queue, {0, Max}} || long_message_queue_supported()]]),
        {Monitor, Options} = erlang:system_monitor(),
        ?assertEqual(whereis(opentelemetry_beam_system_monitor), Monitor),
        ?assertEqual(lists:sort([{large_heap, Max div erlang:system_info(wordsize)}, {long_gc, Max},
                                 {long_schedule, Max}, busy_port, busy_dist_port
                                 | [{long_message_queue, {0, Max}} || long_message_queue_supported()]]),
                     lists:sort(Options)),
        {MinBytes, MaxBytes} = max_heap_size_bytes_range(),
        lists:foreach(fun(Bytes) ->
                              restart_with_monitor_options([{max_heap_size_bytes, Bytes}]),
                              Words = Bytes div erlang:system_info(wordsize),
                              ?assertMatch(#{size := Words}, erlang:system_info(max_heap_size))
                      end, [MinBytes, MaxBytes])
    after
        restart_with_monitor_options([])
    end.

settings_out_of_range_are_ignored_with_a_warning_and_the_app_starts(_Config) ->
    Max = max_limit(),
    Ignored = [{large_heap_bytes, 1 bsl 70}, {long_gc_ms, Max + 1}, {long_schedule_ms, 0},
               {long_message_queue, {0, Max + 1}}, {busy_dist_port, yes}, {max_heap_size_bytes, 1 bsl 70}],
    Host = erlang:system_info(max_heap_size),
    ok = logger:add_handler(settings_test, ?MODULE, #{config => #{pid => self()}}),
    try
        restart_with_monitor_options([{busy_port, true} | Ignored]),
        receive_logs([ignored_warning(Key, Value) || {Key, Value} <- Ignored]),
        ?assertEqual({whereis(opentelemetry_beam_system_monitor), [busy_port]}, erlang:system_monitor()),
        UnderOneWord = erlang:system_info(wordsize) - 1,
        restart_with_monitor_options([{large_heap_bytes, UnderOneWord}]),
        receive_logs([ignored_warning(large_heap_bytes, UnderOneWord)]),
        ?assertEqual(undefined, whereis(opentelemetry_beam_system_monitor)),
        ?assertEqual(undefined, erlang:system_monitor()),
        {MinBytes, MaxBytes} = max_heap_size_bytes_range(),
        lists:foreach(fun(Bytes) ->
                              restart_with_monitor_options([{max_heap_size_bytes, Bytes}]),
                              receive_logs([ignored_warning(max_heap_size_bytes, Bytes)]),
                              ?assertEqual(undefined, whereis(opentelemetry_beam_system_monitor)),
                              ?assertEqual(Host, erlang:system_info(max_heap_size))
                      end, [0, MinBytes - 1, MaxBytes + 1, ten])
    after
        ok = logger:remove_handler(settings_test),
        restart_with_monitor_options([])
    end.

ignored_warning(Key, Value) ->
    lists:flatten(io_lib:format("opentelemetry_beam ignores ~ts ~0p: expected", [Key, Value])).

max_limit() ->
    (1 bsl (8 * erlang:system_info(wordsize) - 1)) - 1.

max_heap_size_bytes_range() ->
    WordSize = erlang:system_info(wordsize),
    {min_heap_size, MinWords} = erlang:system_info(min_heap_size),
    {MinWords * WordSize, ((1 bsl (8 * WordSize - 5)) - 1) * WordSize}.

long_message_queue_supported() ->
    list_to_integer(erlang:system_info(otp_release)) >= 27.

receive_logs([]) ->
    ok;
receive_logs(Texts) ->
    receive
        {logged, {Format, Args}} when is_list(Args) ->
            Logged = lists:flatten(io_lib:format(Format, Args)),
            receive_logs([Text || Text <- Texts, string:find(Logged, Text) =:= nomatch]);
        {logged, _} ->
            receive_logs(Texts)
    after 5000 ->
            ct:fail({not_logged, Texts})
    end.

a_host_system_monitor_at_start_is_left_in_place(_Config) ->
    Host = spawn_link(fun() -> receive stop -> ok end end),
    HostMonitor = {Host, [{long_gc, 5000}]},
    undefined = erlang:system_monitor(HostMonitor),
    ok = logger:add_handler(host_monitor_test, ?MODULE, #{config => #{pid => self()}}),
    try
        restart_with_monitor_options([{long_gc_ms, 1000}]),
        receive_logs(["leaves the system monitor"]),
        ?assertEqual(HostMonitor, erlang:system_monitor()),
        Monitor = whereis(opentelemetry_beam_system_monitor),
        exit(Monitor, kill),
        wait_for_restart(opentelemetry_beam_system_monitor, Monitor),
        ?assertEqual(HostMonitor, erlang:system_monitor()),
        ok = application:stop(opentelemetry_beam),
        ?assertEqual(HostMonitor, erlang:system_monitor())
    after
        ok = logger:remove_handler(host_monitor_test),
        stop_host_monitor(Host)
    end.

a_host_system_monitor_set_while_running_survives_a_restart_and_the_stop(_Config) ->
    Host = spawn_link(fun() -> receive stop -> ok end end),
    HostMonitor = {Host, [{long_gc, 5000}]},
    try
        restart_with_monitor_options([{long_gc_ms, 1000}]),
        Monitor = whereis(opentelemetry_beam_system_monitor),
        ?assertEqual({Monitor, [{long_gc, 1000}]}, erlang:system_monitor(HostMonitor)),
        exit(Monitor, kill),
        wait_for_restart(opentelemetry_beam_system_monitor, Monitor),
        ?assertEqual(HostMonitor, erlang:system_monitor()),
        ok = application:stop(opentelemetry_beam),
        ?assertEqual(HostMonitor, erlang:system_monitor())
    after
        stop_host_monitor(Host)
    end.

a_restarted_monitor_takes_the_free_system_monitor_again_and_the_stop_frees_it(_Config) ->
    try
        restart_with_monitor_options([{long_gc_ms, 1000}]),
        Monitor = whereis(opentelemetry_beam_system_monitor),
        exit(Monitor, kill),
        Restarted = wait_for_restart(opentelemetry_beam_system_monitor, Monitor),
        ?assertEqual({Restarted, [{long_gc, 1000}]}, erlang:system_monitor()),
        ok = application:stop(opentelemetry_beam),
        ?assertEqual(undefined, erlang:system_monitor())
    after
        restart_with_monitor_options([])
    end.

stop_host_monitor(Host) ->
    _ = erlang:system_monitor(undefined),
    unlink(Host),
    Host ! stop,
    restart_with_monitor_options([]).

restart_with_monitor_options(Options) ->
    _ = application:stop(opentelemetry_beam),
    [application:unset_env(opentelemetry_beam, Key)
     || Key <- [large_heap_bytes, long_gc_ms, long_schedule_ms, busy_port, busy_dist_port,
                long_message_queue, max_heap_size_bytes]],
    [application:set_env(opentelemetry_beam, Key, Value) || {Key, Value} <- Options],
    {ok, _} = application:ensure_all_started(opentelemetry_beam).
