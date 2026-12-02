-module(opentelemetry_beam_sup).

-behaviour(supervisor).

-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    {ok, {#{strategy => one_for_one},
          [#{id => opentelemetry_beam_scheduler,
             start => {opentelemetry_beam_scheduler, start_link, []}},
           #{id => opentelemetry_beam_msacc,
             start => {opentelemetry_beam_msacc, start_link, []}}
           | opentelemetry_beam_system_monitor:child_specs()]}}.
