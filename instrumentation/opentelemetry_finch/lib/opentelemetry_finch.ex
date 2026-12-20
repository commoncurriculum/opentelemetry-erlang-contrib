defmodule OpentelemetryFinch do
  @moduledoc """
  OpentelemetryFinch uses [telemetry](https://hexdocs.pm/telemetry/) handlers to
  create `OpenTelemetry` spans.

  Spans need finch 0.15 or later. The `pool_metrics` option needs finch 0.22 or later.

  ## Usage

  In your application start:

      def start(_type, _args) do
        OpentelemetryFinch.setup()

        # ...
      end

  ## Semantic Conventions

  Module follows [Client HTTP Span v1.39](https://github.com/open-telemetry/semantic-conventions/blob/v1.39.0/docs/http/http-spans.md) semantic conventions.
  Otel configuration should be provided as a map in the `:otel` key of the `Finch.Request.private` map.
  See the headings below for examples.

  ### Span name

  The span name can be as follows in order of precedence:

  - `{method}` - default name if no other options are specified
  - `{method} {span_name}` - when `span_name` option is provided
  - `{method} {url_template}` - when `url_template` option is provided

  Example:
  ```elixir
  Finch.build(:get, url)
  |> Finch.Request.put_private(:otel, %{span_name: "custom_span_name"})
  |> Finch.request(HttpFinch)
  ```

  ### Opt-in Semantic Convention Attributes

  Otel SemConv requires users to explicitly opt in for any attribute with a
  requirement level of `opt-in` or `experimental`. To ensure compatibility, always use the
  SemConv attribute.

  Example:
  ```elixir
  Finch.build(:get, url)
  |> Finch.Request.put_private(
    :otel,
    %{opt_in_attrs: [OpenTelemetry.SemConv.Incubating.URLAttributes.url_template()]}
  )
  |> Finch.request(HttpFinch)
  ```

  To record opt-in attributes on every request, pass them to `setup/1` as `opt_in_attrs`.

  Request and response header attributes are opt-in and can be set with the
  `request_header_attrs` and `response_header_attrs` options. Values should be lower-case.

  Example:
  ```elixir
  Finch.build(:get, url)
  |> Finch.Request.put_private(:otel, %{response_header_attrs: ["content-length"]})
  |> Finch.request(HttpFinch)
  ```
  """

  alias OpenTelemetry.SemConv.ErrorAttributes
  alias OpenTelemetry.SemConv.Incubating.HTTPAttributes
  alias OpenTelemetry.SemConv.Incubating.URLAttributes
  alias OpenTelemetry.SemConv.NetworkAttributes
  alias OpenTelemetry.SemConv.ServerAttributes
  alias OpenTelemetry.SemConv.UserAgentAttributes

  require Logger
  require OpenTelemetry.Tracer, as: Tracer

  opt_ins = [
    HTTPAttributes.http_request_body_size(),
    HTTPAttributes.http_response_body_size(),
    NetworkAttributes.network_transport(),
    URLAttributes.url_scheme(),
    URLAttributes.url_template(),
    UserAgentAttributes.user_agent_original()
  ]

  @options_schema NimbleOptions.new!(
                    opt_in_attrs: [
                      type: {:list, {:in, opt_ins}},
                      default: [],
                      type_spec: quote(do: opt_in_attrs()),
                      doc: """
                      Opt-in and experimental attributes.
                      Use semantic conventions library to ensure compatibility, e.g. `[HTTPAttributes.http_request_body_size()]`

                      #{Enum.map_join(opt_ins, "\n\n", &"  * `#{inspect(&1)}`")}
                      """
                    ],
                    request_header_attrs: [
                      type: {:list, :string},
                      default: [],
                      doc: "List of request headers to add as attributes (lowercase)"
                    ],
                    response_header_attrs: [
                      type: {:list, :string},
                      default: [],
                      doc: "List of response headers to add as attributes (lowercase)"
                    ],
                    span_name: [
                      type: {:or, [nil, :string]},
                      default: nil,
                      doc: "User defined span name override"
                    ],
                    url_template: [
                      type: {:or, [nil, :string]},
                      default: nil,
                      doc: "URL template to use for span name and opt-in attribute"
                    ]
                  )

  @type opt_in_attr() ::
          unquote(HTTPAttributes.http_request_body_size())
          | unquote(HTTPAttributes.http_response_body_size())
          | unquote(NetworkAttributes.network_transport())
          | unquote(URLAttributes.url_scheme())
          | unquote(URLAttributes.url_template())
          | unquote(UserAgentAttributes.user_agent_original())

  @type opt_in_attrs() :: [opt_in_attr()]

  @setup_schema NimbleOptions.new!(
                  opt_in_attrs: [
                    type: {:list, {:in, opt_ins}},
                    default: [],
                    type_spec: quote(do: opt_in_attrs()),
                    doc: """
                    Opt-in attributes recorded on every request, in addition to a request's own
                    `opt_in_attrs`.
                    """
                  ],
                  redact_query_values: [
                    type: :boolean,
                    default: false,
                    doc: """
                    Replace every query string value in `url.full` with `REDACTED`, keeping the keys.
                    Use it when query strings can carry credentials or personal data.
                    """
                  ],
                  pool_metrics: [
                    type:
                      {:or,
                       [
                         {:keyword_list,
                          [
                            name: [type: :atom, required: true, doc: "The Finch instance's name."],
                            pools: [
                              type: {:list, {:or, [{:in, [:default]}, :string]}},
                              required: true,
                              doc:
                                "The pools to report: `:default` and the URLs of configured pools."
                            ]
                          ]},
                         {:in, [:disabled]}
                       ]},
                    default: :disabled,
                    doc: """
                    Reports the semconv `http.client.open_connections` metric with
                    `http.connection.state` `active`: connections checked out of each HTTP/1 pool,
                    by `server.address`, `server.port` and `url.scheme`. A Unix socket pool reports its
                    socket path as `server.address`, without `server.port`. The pools must be started
                    with `start_pool_metrics?: true`. HTTP/2 pools are not reported. Requires
                    finch 0.22 or later: on older versions `setup/1` raises `ArgumentError`.
                    """
                  ]
                )

  @typedoc "Setup options"
  @type opts :: [unquote(NimbleOptions.option_typespec(@setup_schema))]

  @doc """
  Initializes and configures the telemetry handlers.

  ## Options

  #{NimbleOptions.docs(@setup_schema)}
  """
  @spec setup(opts()) :: :ok | {:error, :already_exists}
  def setup(opts \\ []) do
    config = opts |> NimbleOptions.validate!(@setup_schema) |> Map.new()

    :otel_telemetry_spans.started() or
      raise "OpentelemetryFinch needs the opentelemetry_telemetry application started"

    if config.pool_metrics != :disabled do
      OpentelemetryFinch.PoolMetrics.setup(config.pool_metrics)
    end

    :telemetry.attach_many(
      {__MODULE__, :request},
      [[:finch, :request, :start], [:finch, :request, :stop], [:finch, :request, :exception]],
      &__MODULE__.handle_request_event/4,
      config
    )
  end

  @doc false
  def handle_request_event([:finch, :request, :start], _measurements, meta, config) do
    otel_config =
      meta.request.private
      |> get_otel_config()
      |> Map.update!(:opt_in_attrs, &Enum.uniq(config.opt_in_attrs ++ &1))

    span =
      Tracer.start_span(span_name(meta.request, otel_config), %{
        attributes: build_req_attrs(meta.request, otel_config, config),
        kind: :client
      })

    :otel_telemetry_spans.put(meta.telemetry_span_context, span, otel_config) or
      OpenTelemetry.Span.end_span(span)
  end

  def handle_request_event([:finch, :request, :stop], _measurements, meta, _config) do
    with {span, otel_config} <- :otel_telemetry_spans.take(meta.telemetry_span_context) do
      {status, response} = decode_result(meta.result)

      attrs =
        status
        |> resp_status_attrs()
        |> maybe_add_error_type(status, meta.result)
        |> add_response_attrs(response, otel_config)

      OpenTelemetry.Span.set_attributes(span, attrs)

      set_span_status(span, meta.result, status)
      OpenTelemetry.Span.end_span(span)
    end
  end

  def handle_request_event([:finch, :request, :exception], _measurements, meta, _config) do
    with {span, _otel_config} <- :otel_telemetry_spans.take(meta.telemetry_span_context) do
      message = format_error(Exception.normalize(meta.kind, meta.reason, meta.stacktrace))
      :otel_span.record_exception(span, meta.kind, meta.reason, message, meta.stacktrace, [])
      OpenTelemetry.Span.set_attribute(span, ErrorAttributes.error_type(), message)
      OpenTelemetry.Span.set_status(span, OpenTelemetry.status(:error, message))
      OpenTelemetry.Span.end_span(span)
    end
  end

  defp get_otel_config(request_private) do
    raw = Map.get(request_private, :otel, %{})

    case NimbleOptions.validate(raw, @options_schema) do
      {:ok, config} ->
        config

      {:error, %NimbleOptions.ValidationError{} = error} ->
        Logger.warning(
          "OpentelemetryFinch: invalid :otel config ignored, using defaults. " <>
            Exception.message(error)
        )

        NimbleOptions.validate!(%{}, @options_schema)
    end
  end

  defp span_name(request, %{span_name: span_name}) when is_binary(span_name),
    do: "#{request.method} #{span_name}"

  defp span_name(request, %{url_template: url_template}) when is_binary(url_template),
    do: "#{request.method} #{url_template}"

  defp span_name(request, _), do: "#{request.method}"

  defp decode_result({:ok, %{status: status, headers: _} = response}) when is_integer(status),
    do: {status, response}

  defp decode_result({:ok, %{status: status}}) when is_integer(status), do: {status, nil}
  defp decode_result({:ok, {status, _, _}}) when is_integer(status), do: {status, nil}
  defp decode_result({:ok, {_, %{status: status}}}) when is_integer(status), do: {status, nil}

  # Req's `into: collectable` accumulator, `{request, {collector, response}}`.
  defp decode_result({:ok, {%{__struct__: Req.Request}, {_, %{status: status}}}})
       when is_integer(status),
       do: {status, nil}

  # Req's own Finch.stream_while accumulator, `{request, {status, headers, body, trailers}}`.
  defp decode_result({:ok, {%{__struct__: Req.Request}, {status, headers, body, _trailers}}})
       when is_integer(status),
       do: {status, %Finch.Response{status: status, headers: headers, body: body}}

  defp decode_result({:ok, {_, {status, _, _, _}}}) when is_integer(status), do: {status, nil}
  defp decode_result(_result), do: {nil, nil}

  defp build_req_attrs(request, otel_config, config) do
    url =
      build_url(
        request.scheme,
        request.host,
        request.port,
        request.path,
        query(request.query, config)
      )

    %{
      HTTPAttributes.http_request_method() => request.method,
      ServerAttributes.server_address() => request.host,
      ServerAttributes.server_port() => request.port,
      URLAttributes.url_full() => url
    }
    |> add_req_header_attrs(request, otel_config)
    |> add_opt_in_req_attrs(request, otel_config)
  end

  defp add_opt_in_req_attrs(attrs, request, %{opt_in_attrs: [_ | _] = opt_in_attrs} = otel_config) do
    %{
      NetworkAttributes.network_transport() => :tcp,
      URLAttributes.url_scheme() => request.scheme
    }
    |> Map.take(opt_in_attrs)
    |> put_body_size(opt_in_attrs, HTTPAttributes.http_request_body_size(), request)
    |> put_url_template(opt_in_attrs, otel_config)
    |> put_user_agent(opt_in_attrs, request)
    |> Map.merge(attrs)
  end

  defp add_opt_in_req_attrs(attrs, _request, _otel_config), do: attrs

  defp add_response_attrs(attrs, nil, _otel_config), do: attrs

  defp add_response_attrs(attrs, response, otel_config) do
    attrs
    |> add_resp_header_attrs(response, otel_config)
    |> add_opt_in_resp_attrs(response, otel_config)
  end

  defp resp_status_attrs(status) when is_integer(status) do
    %{HTTPAttributes.http_response_status_code() => status}
  end

  defp resp_status_attrs(_status), do: %{}

  defp add_opt_in_resp_attrs(attrs, response, %{opt_in_attrs: [_ | _] = opt_in_attrs}) do
    put_body_size(attrs, opt_in_attrs, HTTPAttributes.http_response_body_size(), response)
  end

  defp add_opt_in_resp_attrs(attrs, _response, _otel_config), do: attrs

  defp add_req_header_attrs(attrs, req, otel_config) do
    Map.merge(
      attrs,
      :otel_http.extract_headers_attributes(
        :request,
        req.headers,
        Map.get(otel_config, :request_header_attrs, [])
      )
    )
  end

  defp add_resp_header_attrs(attrs, resp, otel_config) do
    Map.merge(
      attrs,
      :otel_http.extract_headers_attributes(
        :response,
        resp.headers,
        Map.get(otel_config, :response_header_attrs, [])
      )
    )
  end

  defp put_url_template(attrs, opt_in_attrs, %{url_template: url_template})
       when is_binary(url_template) do
    if URLAttributes.url_template() in opt_in_attrs do
      Map.put(attrs, URLAttributes.url_template(), url_template)
    else
      attrs
    end
  end

  defp put_url_template(attrs, _opt_in_attrs, _otel_config), do: attrs

  defp put_user_agent(attrs, opt_in_attrs, request) do
    if UserAgentAttributes.user_agent_original() in opt_in_attrs do
      case get_header(request.headers, "user-agent") do
        [user_agent | _] -> Map.put(attrs, UserAgentAttributes.user_agent_original(), user_agent)
        [] -> attrs
      end
    else
      attrs
    end
  end

  defp put_body_size(attrs, opt_in_attrs, attr_key, message) do
    if attr_key in opt_in_attrs do
      case body_size(message) do
        {:ok, size} -> Map.put(attrs, attr_key, size)
        :error -> attrs
      end
    else
      attrs
    end
  end

  defp body_size(%{body: body}) when is_binary(body) or is_list(body),
    do: {:ok, IO.iodata_length(body)}

  defp body_size(%{headers: headers}), do: parse_content_length(headers)

  defp parse_content_length(headers) do
    case get_header(headers, "content-length") do
      [length_str | _] when is_binary(length_str) ->
        case Integer.parse(length_str) do
          {int, _} -> {:ok, int}
          :error -> :error
        end

      [] ->
        :error
    end
  end

  defp maybe_add_error_type(attrs, status, _result) when is_integer(status) and status >= 400 do
    Map.put(attrs, ErrorAttributes.error_type(), to_string(status))
  end

  defp maybe_add_error_type(attrs, _status, {:error, reason}) do
    Map.put(attrs, ErrorAttributes.error_type(), format_error(reason))
  end

  defp maybe_add_error_type(attrs, _status, _result), do: attrs

  # SemConv: "Don't set the span status description if the reason can be inferred
  # from `http.response.status_code`."
  # https://github.com/open-telemetry/semantic-conventions/blob/v1.39.0/docs/http/http-spans.md#L107
  defp set_span_status(span, _result, status) when is_integer(status) and status >= 400 do
    OpenTelemetry.Span.set_status(span, OpenTelemetry.status(:error, ""))
  end

  defp set_span_status(span, {:error, reason}, _status) do
    OpenTelemetry.Span.set_status(span, OpenTelemetry.status(:error, format_error(reason)))
  end

  defp set_span_status(_span, _result, _status), do: :ok

  defp get_header(headers, header_name) do
    headers
    |> Enum.filter(fn {k, _} -> k == header_name end)
    |> Enum.map(fn {_, v} -> v end)
  end

  defp query(query, %{redact_query_values: true}) when is_binary(query) and query != "" do
    query
    |> String.split("&")
    |> Enum.map_join("&", fn pair ->
      case String.split(pair, "=", parts: 2) do
        [key, _value] -> key <> "=REDACTED"
        [key] -> key
      end
    end)
  end

  defp query(query, _config), do: query

  defp build_url(scheme, host, port, path, query) do
    "#{scheme}://#{host}:#{port}#{path}" |> append_query(query)
  end

  defp append_query(url, nil), do: url
  defp append_query(url, ""), do: url
  defp append_query(url, query), do: "#{url}?#{query}"

  defp format_error(%{__exception__: true} = exception), do: Exception.message(exception)
  defp format_error(reason), do: inspect(reason)
end
