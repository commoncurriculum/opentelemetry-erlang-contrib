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
        large_heap,
        long_gc,
        long_schedule,
        busy_port,
        long_message_queue,
        max_heap_size,
        max_heap_size_on_named_node,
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
        max_heap_size_check_accepts_exactly_what_the_vm_accepts,
        a_max_heap_size_outside_the_vm_range_is_ignored_with_a_warning,
        a_max_heap_size_under_one_word_is_ignored_and_keeps_the_vm_limit,
        the_host_system_monitor_is_untouched_by_max_heap_size_alone_and_restored_after_events,
        a_killed_monitor_still_restores_the_host_max_heap_size
    ].

init_per_suite(Config) ->
    application:set_env(opentelemetry_experimental, readers, [
        #{module => otel_metric_reader,
          config => #{exporter => {otel_metric_exporter_pid, self()}}}
    ]),
    {ok, _} = application:ensure_all_started(opentelemetry_experimental),
    {ok, _} = application:ensure_all_started(opentelemetry_beam),
    Config.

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

end_per_testcase(_, _Config) ->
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
    {Attributes, Links} = receive_span(<<"beam.process.large_heap">>),
    Pid ! stop,
    stop_system_monitor(large_heap_bytes),
    ?assertEqual([{Parent#span_ctx.trace_id, Parent#span_ctx.span_id}],
                 [{TraceId, SpanId} || #link{trace_id = TraceId, span_id = SpanId} <- Links]),
    ?assertMatch(#{'beam.process.registered_name' := <<"opentelemetry_beam_large">>,
                   'beam.process.initial_call' := <<"erlang:apply/2">>,
                   'beam.process.message_queue.length' := 0},
                 Attributes),
    ?assert(maps:get('beam.process.memory', Attributes) > 20000000),
    ?assertEqual(list_to_binary(pid_to_list(Pid)), maps:get('beam.process.pid', Attributes)),
    ?assertMatch(<<_/binary>>, maps:get('code.stacktrace', Attributes)),
    ok.

long_gc(_Config) ->
    start_system_monitor(long_gc_ms, 1),
    Pid = spawn_link(fun() -> collect_large_heap(opentelemetry_beam_long_gc) end),
    {Attributes, _} = receive_span(<<"beam.process.long_gc">>),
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
    {Attributes, _} = receive_span(<<"beam.process.long_schedule">>),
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
    {Attributes, _} = receive_span(<<"beam.process.busy_port">>),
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
            {Attributes, _} = receive_span(<<"beam.process.long_message_queue">>),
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
    {ok, _} = net_kernel:start([opentelemetry_beam_max_heap_size, shortnames]),
    try
        assert_max_heap_size_span()
    after
        net_kernel:stop()
    end.

assert_max_heap_size_span() ->
    case opentelemetry_beam_system_monitor:check_max_heap_size(10000000 div erlang:system_info(wordsize)) of
        unsupported ->
            {skip, include_shared_binaries_unsupported};
        ok ->
            Before = erlang:system_info(max_heap_size),
            ok = logger:add_handler(max_heap_size_test, ?MODULE, #{config => #{pid => self()}}),
            start_system_monitor(max_heap_size_bytes, 10000000),
            Self = self(),
            Pid = spawn_link(fun() ->
                                     true = register(opentelemetry_beam_binaries, self()),
                                     Parent = otel_tracer:start_span(opentelemetry:get_tracer(), <<"parent">>, #{}),
                                     otel_tracer:set_current_span(Parent),
                                     Self ! {parent, Parent},
                                     Binaries = [binary:copy(<<1>>, 1000000) || _ <- lists:seq(1, 20)],
                                     erlang:garbage_collect(),
                                     receive stop -> length(Binaries) end
                             end),
            Parent = receive {parent, P} -> P end,
            {Attributes, Links} = receive_span(<<"beam.process.max_heap_size">>),
            receive
                {logged, {Format, [Pid | _]}} ->
                    ?assertNotEqual(nomatch, string:find(Format, "maximum heap size reached"))
            after 5000 ->
                    ct:fail(max_heap_size_not_logged)
            end,
            ok = logger:remove_handler(max_heap_size_test),
            Pid ! stop,
            stop_system_monitor(max_heap_size_bytes),
            ?assertEqual([{Parent#span_ctx.trace_id, Parent#span_ctx.span_id}],
                         [{TraceId, SpanId} || #link{trace_id = TraceId, span_id = SpanId} <- Links]),
            ?assertMatch(#{'beam.process.registered_name' := <<"opentelemetry_beam_binaries">>,
                           'beam.process.max_heap_size' := 10000000},
                         Attributes),
            ?assert(maps:get('beam.process.binary.memory', Attributes) + maps:get('beam.process.memory', Attributes) > 10000000),
            ?assertEqual(Before, erlang:system_info(max_heap_size)),
            #{filters := Filters} = logger:get_primary_config(),
            ?assertNot(lists:keymember(opentelemetry_beam_max_heap_size, 1, Filters)),
            ok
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

receive_span(Name) ->
    receive
        {span, #span{name = Name, attributes = Attributes, links = Links}} ->
            {otel_attributes:map(Attributes), otel_links:list(Links)}
    after 5000 ->
            ct:fail({no_span, Name})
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
        Pid when is_pid(Pid), Pid =/= Old -> ok;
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

max_heap_size_check_accepts_exactly_what_the_vm_accepts(_Config) ->
    {MinWords, MaxWords} = vm_max_heap_size_range(),
    ?assertEqual(rejected, opentelemetry_beam_system_monitor:check_max_heap_size(MinWords - 1)),
    ?assertEqual(ok, opentelemetry_beam_system_monitor:check_max_heap_size(MinWords)),
    ?assertEqual(ok, opentelemetry_beam_system_monitor:check_max_heap_size(MaxWords)),
    ?assertEqual(rejected, opentelemetry_beam_system_monitor:check_max_heap_size(MaxWords + 1)).

a_max_heap_size_outside_the_vm_range_is_ignored_with_a_warning(_Config) ->
    {MinWords, MaxWords} = vm_max_heap_size_range(),
    WordSize = erlang:system_info(wordsize),
    lists:foreach(
      fun(Bytes) ->
              assert_max_heap_size_ignored(Bytes, []),
              assert_max_heap_size_ignored(Bytes, [{long_gc_ms, 1000}])
      end,
      [(MinWords - 1) * WordSize, (MaxWords + 1) * WordSize]).

a_max_heap_size_under_one_word_is_ignored_and_keeps_the_vm_limit(_Config) ->
    Before = erlang:system_flag(max_heap_size, #{size => 100000000, kill => false}),
    try
        ?assertEqual(rejected, opentelemetry_beam_system_monitor:check_max_heap_size(0)),
        lists:foreach(fun(Bytes) -> assert_max_heap_size_ignored(Bytes, []) end,
                      [1, erlang:system_info(wordsize) - 1]),
        ?assertMatch(#{size := 100000000}, erlang:system_info(max_heap_size))
    after
        erlang:system_flag(max_heap_size, Before)
    end.

vm_max_heap_size_range() ->
    Before = erlang:system_info(max_heap_size),
    Accepted = 1 bsl 24,
    try
        true = system_accepts_max_heap_size(Accepted),
        {first_system_max_heap_size(0, Accepted), last_system_max_heap_size(Accepted, 1 bsl 64)}
    after
        erlang:system_flag(max_heap_size, Before)
    end.

first_system_max_heap_size(Rejected, Accepted) when Accepted - Rejected =:= 1 ->
    Accepted;
first_system_max_heap_size(Rejected, Accepted) ->
    Size = (Accepted + Rejected) div 2,
    case system_accepts_max_heap_size(Size) of
        true -> first_system_max_heap_size(Rejected, Size);
        false -> first_system_max_heap_size(Size, Accepted)
    end.

last_system_max_heap_size(Accepted, Rejected) when Rejected - Accepted =:= 1 ->
    Accepted;
last_system_max_heap_size(Accepted, Rejected) ->
    Size = (Accepted + Rejected) div 2,
    case system_accepts_max_heap_size(Size) of
        true -> last_system_max_heap_size(Size, Rejected);
        false -> last_system_max_heap_size(Accepted, Size)
    end.

system_accepts_max_heap_size(Size) ->
    try erlang:system_flag(max_heap_size, #{size => Size, kill => false}) of
        _ -> true
    catch
        error:badarg -> false
    end.

assert_max_heap_size_ignored(Bytes, OtherOptions) ->
    Before = erlang:system_info(max_heap_size),
    ok = application:stop(opentelemetry_beam),
    ok = logger:add_handler(max_heap_size_test, ?MODULE, #{config => #{pid => self()}}),
    application:set_env(opentelemetry_beam, max_heap_size_bytes, Bytes),
    [application:set_env(opentelemetry_beam, Key, Value) || {Key, Value} <- OtherOptions],
    try
        {ok, _} = application:ensure_all_started(opentelemetry_beam),
        Warning = receive_log("max_heap_size_bytes " ++ integer_to_list(Bytes)),
        ?assertNotEqual(nomatch, string:find(Warning, "the VM rejects it"), Warning),
        ?assertEqual(Before, erlang:system_info(max_heap_size)),
        case OtherOptions of
            [] ->
                ?assertEqual(undefined, whereis(opentelemetry_beam_system_monitor));
            [{long_gc_ms, Ms}] ->
                ?assertEqual({whereis(opentelemetry_beam_system_monitor), [{long_gc, Ms}]},
                             erlang:system_monitor())
        end
    after
        ok = logger:remove_handler(max_heap_size_test),
        ok = application:stop(opentelemetry_beam),
        [application:unset_env(opentelemetry_beam, Key)
         || Key <- [max_heap_size_bytes | proplists:get_keys(OtherOptions)]],
        {ok, _} = application:ensure_all_started(opentelemetry_beam)
    end.

receive_log(Text) ->
    receive
        {logged, {Format, Args}} when is_list(Args) ->
            Logged = lists:flatten(io_lib:format(Format, Args)),
            case string:find(Logged, Text) of
                nomatch -> receive_log(Text);
                _ -> Logged
            end;
        {logged, _} ->
            receive_log(Text)
    after 5000 ->
            ct:fail({not_logged, Text})
    end.

the_host_system_monitor_is_untouched_by_max_heap_size_alone_and_restored_after_events(_Config) ->
    Host = spawn_link(fun() -> receive stop -> ok end end),
    HostMonitor = {Host, [{long_gc, 5000}]},
    Before = erlang:system_monitor(HostMonitor),
    try
        restart_with_monitor_options([{max_heap_size_bytes, 10000000}]),
        ?assertEqual(HostMonitor, erlang:system_monitor()),
        ok = application:stop(opentelemetry_beam),
        ?assertEqual(HostMonitor, erlang:system_monitor()),
        restart_with_monitor_options([{long_gc_ms, 1000}]),
        Monitor = whereis(opentelemetry_beam_system_monitor),
        ?assertEqual({Monitor, [{long_gc, 1000}]}, erlang:system_monitor()),
        exit(Monitor, kill),
        wait_for_restart(opentelemetry_beam_system_monitor, Monitor),
        ?assertEqual({whereis(opentelemetry_beam_system_monitor), [{long_gc, 1000}]}, erlang:system_monitor()),
        ok = application:stop(opentelemetry_beam),
        ?assertEqual(HostMonitor, erlang:system_monitor())
    after
        erlang:system_monitor(Before),
        unlink(Host),
        Host ! stop,
        restart_with_monitor_options([])
    end.

a_killed_monitor_still_restores_the_host_max_heap_size(_Config) ->
    Bytes = 10000000,
    case opentelemetry_beam_system_monitor:check_max_heap_size(Bytes div erlang:system_info(wordsize)) of
        unsupported ->
            {skip, include_shared_binaries_unsupported};
        ok ->
            Before = erlang:system_flag(max_heap_size, #{size => 100000000, kill => false}),
            Host = erlang:system_info(max_heap_size),
            try
                restart_with_monitor_options([{max_heap_size_bytes, Bytes}]),
                ?assertMatch(#{size := 1250000}, erlang:system_info(max_heap_size)),
                Monitor = whereis(opentelemetry_beam_system_monitor),
                exit(Monitor, kill),
                wait_for_restart(opentelemetry_beam_system_monitor, Monitor),
                ?assertMatch(#{size := 1250000}, erlang:system_info(max_heap_size)),
                ok = application:stop(opentelemetry_beam),
                ?assertEqual(Host, erlang:system_info(max_heap_size)),
                #{filters := Filters} = logger:get_primary_config(),
                ?assertNot(lists:keymember(opentelemetry_beam_max_heap_size, 1, Filters))
            after
                erlang:system_flag(max_heap_size, Before),
                restart_with_monitor_options([])
            end
    end.

restart_with_monitor_options(Options) ->
    _ = application:stop(opentelemetry_beam),
    [application:unset_env(opentelemetry_beam, Key) || Key <- [max_heap_size_bytes, long_gc_ms]],
    [application:set_env(opentelemetry_beam, Key, Value) || {Key, Value} <- Options],
    {ok, _} = application:ensure_all_started(opentelemetry_beam).
