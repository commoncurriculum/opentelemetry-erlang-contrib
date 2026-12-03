-module(opentelemetry_beam_system_monitor_config).

-include_lib("kernel/include/logger.hrl").

-export([watches/0]).

watches() ->
    lists:flatmap(fun setting/1, [large_heap_bytes, long_gc_ms, long_schedule_ms, busy_port,
                                  busy_dist_port, long_message_queue, max_heap_size_bytes]).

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
    case in_range(Bytes, WordSize, max_limit()) of
        true -> {ok, [{large_heap, Bytes div WordSize}]};
        false -> {ignored, expected_range(WordSize, max_limit())}
    end;
watch(long_gc_ms, Ms) ->
    case in_range(Ms, 1, max_limit()) of
        true -> {ok, [{long_gc, Ms}]};
        false -> {ignored, expected_range(1, max_limit())}
    end;
watch(long_schedule_ms, Ms) ->
    case in_range(Ms, 1, max_limit()) of
        true -> {ok, [{long_schedule, Ms}]};
        false -> {ignored, expected_range(1, max_limit())}
    end;
watch(long_message_queue, {Disable, Enable}) when is_integer(Disable), 0 =< Disable, Disable < Enable ->
    case {in_range(Enable, 1, max_limit()), from_otp_27()} of
        {true, true} -> {ok, [{long_message_queue, {Disable, Enable}}]};
        {true, false} -> {ignored, "the VM supports it from OTP 27"};
        {false, _} -> {ignored, expected_lengths()}
    end;
watch(long_message_queue, _) ->
    {ignored, expected_lengths()};
watch(max_heap_size_bytes, Bytes) ->
    WordSize = erlang:system_info(wordsize),
    {min_heap_size, MinWords} = erlang:system_info(min_heap_size),
    Min = MinWords * WordSize,
    Max = max_heap_size_words() * WordSize,
    case {in_range(Bytes, Min, Max), from_otp_27()} of
        {true, true} -> {ok, [{max_heap_size, #{size => Bytes div WordSize, kill => false, error_logger => true,
                                                include_shared_binaries => true}}]};
        {true, false} -> {ignored, "the VM counts off-heap binaries toward it from OTP 27"};
        {false, _} -> {ignored, expected_range(Min, Max)}
    end;
watch(Switch, Enabled) when is_boolean(Enabled) ->
    {ok, [Switch || Enabled]};
watch(_Switch, _) ->
    {ignored, "expected true or false"}.

in_range(Value, Min, Max) ->
    is_integer(Value) andalso Min =< Value andalso Value =< Max.

expected_range(Min, Max) ->
    io_lib:format("expected an integer from ~b to ~b", [Min, Max]).

expected_lengths() ->
    io_lib:format("expected {Disable, Enable} with 0 =< Disable < Enable =< ~b", [max_limit()]).

%% erlang:system_monitor/2 takes limits up to an unsigned word, but on OTP 27 a long_message_queue
%% length only up to a signed word.
max_limit() ->
    (1 bsl (8 * erlang:system_info(wordsize) - 1)) - 1.

%% The VM takes a max_heap_size from the minimum heap size (+h) up to the largest small integer.
max_heap_size_words() ->
    (1 bsl (8 * erlang:system_info(wordsize) - 5)) - 1.

%% erlang:system_monitor/2 documents long_message_queue, and max_heap_size include_shared_binaries,
%% since OTP 27.0; older VMs reject the first and silently drop the second.
from_otp_27() ->
    list_to_integer(erlang:system_info(otp_release)) >= 27.
