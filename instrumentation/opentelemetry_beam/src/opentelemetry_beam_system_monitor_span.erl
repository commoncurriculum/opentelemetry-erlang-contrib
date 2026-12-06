-module(opentelemetry_beam_system_monitor_span).

-export([report/3, heap_words/2]).

%% The heap a garbage collection left: heap, old heap and heap fragments. Under max_heap_size the VM
%% adds the off-heap binaries the process references, which its report's Total Heap Size leaves out.
heap_words(large_heap, GcInfo) ->
    lists:sum([proplists:get_value(Key, GcInfo, 0) || Key <- [heap_block_size, old_heap_block_size, mbuf_size]]);
heap_words(max_heap_size, {_Limit, GcInfo}) ->
    heap_words(large_heap, GcInfo) + binary_words(GcInfo);
heap_words(_Event, _Info) ->
    0.

binary_words(GcInfo) ->
    proplists:get_value(bin_vheap_size, GcInfo, 0) + proplists:get_value(bin_old_vheap_size, GcInfo, 0).

report(Event, Subject, Info) ->
    try
        case subject_attributes(Subject) of
            {Attributes, Links} ->
                Tracer = opentelemetry:get_application_tracer(?MODULE),
                SpanCtx = otel_tracer:start_span(otel_ctx:new(), Tracer,
                                                 <<"beam.process.", (atom_to_binary(Event))/binary>>,
                                                 #{attributes => maps:merge(Attributes, event_attributes(Event, Info)),
                                                   links => Links}),
                _ = otel_span:end_span(SpanCtx),
                ok;
            undefined ->
                ok
        end
    catch
        _:_ -> ok
    end.

subject_attributes(Pid) when is_pid(Pid) ->
    case erlang:process_info(Pid, [registered_name, initial_call, dictionary, memory, binary,
                                   message_queue_len, current_stacktrace]) of
        [{registered_name, Name}, {initial_call, InitialCall}, {dictionary, Dictionary},
         {memory, Memory}, {binary, Binaries}, {message_queue_len, QueueLen},
         {current_stacktrace, Stacktrace}] ->
            {(process_attributes(Name, InitialCall, Dictionary))#{
                'beam.process.pid' => list_to_binary(pid_to_list(Pid)),
                'beam.process.memory' => Memory,
                'beam.process.binary.memory' => lists:sum([Size || {_, Size, _} <- lists:ukeysort(1, Binaries)]),
                'beam.process.message_queue.length' => QueueLen,
                'code.stacktrace' => format_stacktrace(Stacktrace)},
             opentelemetry:links([process_span_ctx(Dictionary)])};
        undefined ->
            undefined
    end;
subject_attributes(Port) when is_port(Port) ->
    {port_attributes(Port), []}.

%% proc_lib processes all start in proc_lib:init_p/5 and keep their real
%% initial call in the process dictionary.
process_attributes(Name, InitialCall, Dictionary) ->
    {M, F, A} = proplists:get_value('$initial_call', Dictionary, InitialCall),
    Attributes = #{'beam.process.initial_call' =>
                       iolist_to_binary(io_lib:format("~ts:~ts/~b", [M, F, A]))},
    case Name of
        [] -> Attributes;
        _ -> Attributes#{'beam.process.registered_name' => atom_to_binary(Name)}
    end.

%% The process can shrink between the event and the report, so the heap comes from the event.
event_attributes(large_heap, Info) ->
    #{'beam.process.heap.memory' => heap_words(large_heap, Info) * erlang:system_info(wordsize)};
event_attributes(long_gc, Info) ->
    #{'beam.process.gc.duration' => proplists:get_value(timeout, Info) / 1000};
event_attributes(long_schedule, Info) ->
    maps:merge(#{'beam.process.schedule.duration' => proplists:get_value(timeout, Info) / 1000},
               maps:from_list([{Key, format_location_mfa(Location)}
                               || {Key, Location} <- [{'beam.process.schedule.in', proplists:get_value(in, Info)},
                                                      {'beam.process.schedule.out', proplists:get_value(out, Info)}],
                                  Location =/= undefined]));
event_attributes(max_heap_size, {Limit, GcInfo}) ->
    WordSize = erlang:system_info(wordsize),
    #{'beam.process.max_heap_size' => Limit * WordSize,
      'beam.process.heap.memory' => heap_words(large_heap, GcInfo) * WordSize,
      'beam.process.heap.binary.memory' => binary_words(GcInfo) * WordSize};
event_attributes(Busy, Port) when Busy =:= busy_port; Busy =:= busy_dist_port ->
    port_attributes(Port);
event_attributes(_, _) ->
    #{}.

port_attributes(Port) ->
    Attributes = #{'beam.port.id' => list_to_binary(erlang:port_to_list(Port))},
    case erlang:port_info(Port, name) of
        {name, Name} -> Attributes#{'beam.port.name' => list_to_binary(Name)};
        undefined -> Attributes
    end.

process_span_ctx(Dictionary) ->
    case proplists:get_value('$__current_otel_ctx', Dictionary) of
        undefined -> undefined;
        Ctx -> otel_tracer:current_span_ctx(Ctx)
    end.

format_location_mfa({M, F, A}) ->
    iolist_to_binary(io_lib:format("~ts:~ts/~b", [M, F, A]));
format_location_mfa(Other) ->
    iolist_to_binary(io_lib:format("~0p", [Other])).

format_stacktrace(Stacktrace) ->
    iolist_to_binary(lists:join($\n, [format_frame(Frame) || Frame <- Stacktrace])).

format_frame({M, F, A, Location}) ->
    Arity = case A of
                N when is_integer(N) -> N;
                Args -> length(Args)
            end,
    io_lib:format("~ts:~ts/~b~ts", [M, F, Arity, format_location(Location)]).

format_location(Location) ->
    case {proplists:get_value(file, Location), proplists:get_value(line, Location)} of
        {File, Line} when File =/= undefined, Line =/= undefined -> io_lib:format(" (~ts:~b)", [File, Line]);
        _ -> ""
    end.
