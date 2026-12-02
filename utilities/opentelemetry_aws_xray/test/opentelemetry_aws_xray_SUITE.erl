-module(opentelemetry_aws_xray_SUITE).

-compile(export_all).
-compile(nowarn_export_all).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

all() ->
    [generate_trace_id_should_be_xray_compatible, generate_span_id_should_be_default].

generate_trace_id_should_be_xray_compatible(_Config) ->
    MaxAge = 60 * 60 * 24 * 28,
    MaxSkew = 60 * 5,
    EpochNow = os:system_time(second),

    lists:foreach(
        fun(_) ->
            TraceId = otel_aws_xray_id_generator:generate_trace_id(),
            ?assert(TraceId < 1 bsl 128),
            <<Epoch:32, _Random:96>> = <<TraceId:128>>,
            Delta = EpochNow - Epoch,
            ?assertEqual(false, (Delta > MaxAge) or (Delta < -MaxSkew))
        end,
        lists:seq(1, 10000)
    ).

generate_span_id_should_be_default(_Config) ->
    lists:foreach(
        fun(_) ->
            SpanId = otel_aws_xray_id_generator:generate_span_id(),
            ?assert(SpanId > 0 andalso SpanId < 1 bsl 64)
        end,
        lists:seq(1, 10000)
    ).
