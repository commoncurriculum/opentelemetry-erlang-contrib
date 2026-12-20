defmodule OpentelemetryFinchTest do
  use ExUnit.Case, async: false

  doctest OpentelemetryFinch

  require OpenTelemetry.Tracer
  require Record

  alias OpenTelemetry.SemConv.ErrorAttributes
  alias OpenTelemetry.SemConv.Incubating.HTTPAttributes
  alias OpenTelemetry.SemConv.Incubating.URLAttributes
  alias OpenTelemetry.SemConv.NetworkAttributes
  alias OpenTelemetry.SemConv.ServerAttributes
  alias OpenTelemetry.SemConv.UserAgentAttributes

  for {name, spec} <- Record.extract_all(from_lib: "opentelemetry/include/otel_span.hrl") do
    Record.defrecord(name, spec)
  end

  for {name, spec} <- Record.extract_all(from_lib: "opentelemetry_api/include/opentelemetry.hrl") do
    Record.defrecord(name, spec)
  end

  setup do
    OpentelemetryFinch.setup()

    _conn = start_supervised!({Finch, name: HttpFinch})

    :otel_simple_processor.set_exporter(:otel_exporter_pid, self())

    OpenTelemetry.Tracer.start_span("test")

    on_exit(fn ->
      OpenTelemetry.Tracer.end_span()
    end)

    {:ok, bypass: Bypass.open()}
  end

  test "records span on requests", %{bypass: bypass} do
    Bypass.expect(bypass, fn conn -> Plug.Conn.resp(conn, 200, "") end)

    url = "#{endpoint_url(bypass.port)}/users/2?token=some-token&array=foo&array=bar"
    {:ok, _} = Finch.build(:get, url) |> Finch.request(HttpFinch)

    assert_receive {:span,
                    span(
                      name: "GET",
                      kind: :client,
                      attributes: attributes
                    )}

    attrs = :otel_attributes.map(attributes)

    expected_attrs = [
      {ServerAttributes.server_address(), "localhost"},
      {ServerAttributes.server_port(), bypass.port},
      {HTTPAttributes.http_request_method(), "GET"},
      {URLAttributes.url_full(), url},
      {HTTPAttributes.http_response_status_code(), 200}
    ]

    for {attr, val} <- expected_attrs do
      assert Map.get(attrs, attr) == val, " expected #{attr} to equal #{val}"
    end
  end

  test "redacts query values when set up with redact_query_values", %{bypass: bypass} do
    :telemetry.detach({OpentelemetryFinch, :request})
    OpentelemetryFinch.setup(redact_query_values: true)
    on_exit(fn -> :telemetry.detach({OpentelemetryFinch, :request}) end)

    Bypass.expect(bypass, fn conn -> Plug.Conn.resp(conn, 200, "") end)

    {:ok, _} =
      Finch.build(
        :get,
        "#{endpoint_url(bypass.port)}/users/2?email=a%40b.com&flag&array=foo&array=bar"
      )
      |> Finch.request(HttpFinch)

    assert_receive {:span, span(name: "GET", attributes: attributes)}

    assert :otel_attributes.map(attributes)[URLAttributes.url_full()] ==
             "#{endpoint_url(bypass.port)}/users/2?email=REDACTED&flag&array=REDACTED&array=REDACTED"
  end

  test "records the body sizes set up for every request, measured from the bodies", %{
    bypass: bypass
  } do
    :telemetry.detach({OpentelemetryFinch, :request})

    OpentelemetryFinch.setup(
      opt_in_attrs: [
        HTTPAttributes.http_request_body_size(),
        HTTPAttributes.http_response_body_size()
      ]
    )

    on_exit(fn -> :telemetry.detach({OpentelemetryFinch, :request}) end)

    Bypass.expect(bypass, fn conn ->
      conn
      |> Plug.Conn.send_chunked(200)
      |> Plug.Conn.chunk("Hello, ")
      |> elem(1)
      |> Plug.Conn.chunk("World!")
      |> elem(1)
    end)

    {:ok, %Finch.Response{headers: headers}} =
      Finch.build(:post, endpoint_url(bypass.port), [], ["request", " ", "body"])
      |> Finch.request(HttpFinch)

    refute List.keymember?(headers, "content-length", 0)

    assert_receive {:span, span(name: "POST", attributes: attributes)}

    attrs = :otel_attributes.map(attributes)
    assert attrs[HTTPAttributes.http_request_body_size()] == byte_size("request body")
    assert attrs[HTTPAttributes.http_response_body_size()] == byte_size("Hello, World!")
  end

  test "adds a request's own opt-in attrs to the ones set up for every request", %{
    bypass: bypass
  } do
    :telemetry.detach({OpentelemetryFinch, :request})
    OpentelemetryFinch.setup(opt_in_attrs: [HTTPAttributes.http_response_body_size()])
    on_exit(fn -> :telemetry.detach({OpentelemetryFinch, :request}) end)

    Bypass.expect(bypass, fn conn -> Plug.Conn.resp(conn, 200, "ok") end)

    {:ok, _} =
      Finch.build(:get, endpoint_url(bypass.port))
      |> Finch.Request.put_private(:otel, %{opt_in_attrs: [URLAttributes.url_scheme()]})
      |> Finch.request(HttpFinch)

    assert_receive {:span, span(name: "GET", attributes: attributes)}

    attrs = :otel_attributes.map(attributes)
    assert attrs[HTTPAttributes.http_response_body_size()] == 2
    assert attrs[URLAttributes.url_scheme()] == :http
  end

  test "records a streamed request body's size from its content-length header", %{
    bypass: bypass
  } do
    Bypass.expect(bypass, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      Plug.Conn.resp(conn, 200, body)
    end)

    {:ok, _} =
      Finch.build(
        :post,
        endpoint_url(bypass.port),
        [{"content-length", "6"}],
        {:stream, ["abc", "def"]}
      )
      |> Finch.Request.put_private(:otel, %{
        opt_in_attrs: [HTTPAttributes.http_request_body_size()]
      })
      |> Finch.request(HttpFinch)

    assert_receive {:span, span(name: "POST", attributes: attributes)}

    assert :otel_attributes.map(attributes)[HTTPAttributes.http_request_body_size()] == 6
  end

  test "setup raises when the opentelemetry_telemetry application isn't started" do
    :ok = Application.stop(:opentelemetry_telemetry)
    on_exit(fn -> {:ok, _} = Application.ensure_all_started(:opentelemetry_telemetry) end)

    assert_raise RuntimeError,
                 "OpentelemetryFinch needs the opentelemetry_telemetry application started",
                 fn -> OpentelemetryFinch.setup() end
  end

  test "rejects unknown setup options" do
    assert_raise NimbleOptions.ValidationError, fn -> OpentelemetryFinch.setup(redact: true) end
  end

  test "records span on requests with custom span name", %{bypass: bypass} do
    Bypass.expect(bypass, fn conn -> Plug.Conn.resp(conn, 200, "") end)

    otel_config = %{span_name: "/users/:user_id"}

    {:ok, _} =
      Finch.build(:get, endpoint_url(bypass.port))
      |> Finch.Request.put_private(:otel, otel_config)
      |> Finch.request(HttpFinch)

    assert_receive {:span, span(name: "GET /users/:user_id", kind: :client)}
  end

  test "records span on requests with url template", %{bypass: bypass} do
    Bypass.expect(bypass, fn conn -> Plug.Conn.resp(conn, 200, "") end)

    otel_config = %{url_template: "/users/:user_id"}

    {:ok, _} =
      Finch.build(:get, endpoint_url(bypass.port))
      |> Finch.Request.put_private(:otel, otel_config)
      |> Finch.request(HttpFinch)

    assert_receive {:span, span(name: "GET /users/:user_id", kind: :client)}
  end

  test "adds opt-in attrs to span when opt_in_attrs is set", %{bypass: bypass} do
    Bypass.expect(bypass, fn conn -> Plug.Conn.resp(conn, 200, "") end)

    otel_config = %{
      opt_in_attrs: [
        HTTPAttributes.http_request_body_size(),
        HTTPAttributes.http_response_body_size(),
        NetworkAttributes.network_transport(),
        URLAttributes.url_scheme(),
        URLAttributes.url_template(),
        UserAgentAttributes.user_agent_original()
      ],
      url_template: "/users/:user_id"
    }

    {:ok, _} =
      Finch.build(:get, endpoint_url(bypass.port))
      |> Finch.Request.put_private(:otel, otel_config)
      |> Finch.request(HttpFinch)

    assert_receive {:span,
                    span(
                      name: "GET /users/:user_id",
                      kind: :client,
                      attributes: attributes
                    )}

    attrs = :otel_attributes.map(attributes)

    expected_attrs = [
      {ServerAttributes.server_address(), "localhost"},
      {ServerAttributes.server_port(), bypass.port},
      {HTTPAttributes.http_request_method(), "GET"},
      {URLAttributes.url_full(), endpoint_url(bypass.port)},
      {HTTPAttributes.http_response_status_code(), 200},
      {HTTPAttributes.http_response_body_size(), 0},
      {NetworkAttributes.network_transport(), :tcp},
      {URLAttributes.url_scheme(), :http},
      {URLAttributes.url_template(), "/users/:user_id"}
    ]

    for {attr, val} <- expected_attrs do
      assert Map.get(attrs, attr) == val, " expected #{attr} to equal #{val}"
    end

    refute Map.has_key?(attrs, HTTPAttributes.http_request_body_size())
    refute Map.has_key?(attrs, UserAgentAttributes.user_agent_original())
  end

  test "adds request and response headers to span when request_header_attrs and response_header_attrs are set",
       %{bypass: bypass} do
    Bypass.expect(bypass, fn conn -> Plug.Conn.resp(conn, 200, "") end)

    otel_config = %{
      request_header_attrs: ["authorization"],
      response_header_attrs: ["content-length", "server"]
    }

    {:ok, _} =
      Finch.build(:get, endpoint_url(bypass.port), [{"authorization", "Bearer token"}])
      |> Finch.Request.put_private(:otel, otel_config)
      |> Finch.request(HttpFinch)

    assert_receive {:span,
                    span(
                      name: "GET",
                      kind: :client,
                      attributes: attributes
                    )}

    attrs = :otel_attributes.map(attributes)

    expected_attrs = [
      {ServerAttributes.server_address(), "localhost"},
      {ServerAttributes.server_port(), bypass.port},
      {HTTPAttributes.http_request_method(), "GET"},
      {URLAttributes.url_full(), endpoint_url(bypass.port)},
      {HTTPAttributes.http_response_status_code(), 200},
      {String.to_atom("#{HTTPAttributes.http_response_header()}.content-length"), ["0"]},
      {String.to_atom("#{HTTPAttributes.http_response_header()}.server"), ["Cowboy"]},
      {String.to_atom("#{HTTPAttributes.http_request_header()}.authorization"), ["Bearer token"]}
    ]

    for {attr, val} <- expected_attrs do
      assert Map.get(attrs, attr) == val, " expected #{attr} to equal #{val}"
    end
  end

  test "records span for a Req request that collects the response into a collectable", %{
    bypass: bypass
  } do
    Bypass.expect_once(bypass, "GET", "/", fn conn ->
      Plug.Conn.resp(conn, 403, ~s({"error": "forbidden"}))
    end)

    response =
      Req.get!(endpoint_url(bypass.port),
        finch: HttpFinch,
        into: "",
        retry: false
      )

    assert response.status == 403
    assert response.body == ~s({"error": "forbidden"})

    assert_receive {:span, span(name: "GET", kind: :client, attributes: attributes)}

    attrs = :otel_attributes.map(attributes)
    assert attrs[HTTPAttributes.http_request_method()] == "GET"
    assert attrs[HTTPAttributes.http_response_status_code()] == 403
  end

  test "records the status of a plain Req request", %{bypass: bypass} do
    Bypass.expect_once(bypass, "GET", "/", fn conn -> Plug.Conn.resp(conn, 404, "") end)

    assert %{status: 404} = Req.get!(endpoint_url(bypass.port), finch: HttpFinch, retry: false)

    assert_receive {:span,
                    span(name: "GET", kind: :client, attributes: attributes, status: status)}

    assert :otel_attributes.map(attributes)[HTTPAttributes.http_response_status_code()] == 404
    assert status == OpenTelemetry.status(:error, "")
  end

  test "records a plain Req request's response body size and response headers", %{
    bypass: bypass
  } do
    :telemetry.detach({OpentelemetryFinch, :request})

    OpentelemetryFinch.setup(
      opt_in_attrs: [
        HTTPAttributes.http_request_body_size(),
        HTTPAttributes.http_response_body_size()
      ]
    )

    on_exit(fn -> :telemetry.detach({OpentelemetryFinch, :request}) end)

    Bypass.expect_once(bypass, "POST", "/", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("x-request-id", "abc")
      |> Plug.Conn.resp(200, "Hello, World!")
    end)

    assert %{status: 200} =
             Req.post!(endpoint_url(bypass.port),
               finch: HttpFinch,
               retry: false,
               body: "request body",
               finch_private: %{otel: %{response_header_attrs: ["x-request-id"]}}
             )

    assert_receive {:span, span(name: "POST", attributes: attributes)}

    attrs = :otel_attributes.map(attributes)
    assert attrs[HTTPAttributes.http_request_body_size()] == byte_size("request body")
    assert attrs[HTTPAttributes.http_response_body_size()] == byte_size("Hello, World!")
    assert attrs[:"http.response.header.x-request-id"] == ["abc"]
  end

  test "records span on streamed requests where the acc is a 3 elements tuple", %{
    bypass: bypass,
    test: finch_name
  } do
    Bypass.expect_once(bypass, "GET", "/", fn conn ->
      Plug.Conn.send_resp(conn, 200, "OK")
    end)

    _conn = start_supervised!({Finch, name: finch_name})

    acc = {nil, [], ""}

    fun = fn
      {:status, value}, {_, headers, body} -> {:cont, {value, headers, body}}
      {:headers, value}, {status, headers, body} -> {:cont, {status, headers ++ value, body}}
      {:data, value}, {status, headers, body} -> {:cont, {status, headers, body <> value}}
    end

    assert {:ok, {200, [_ | _], "OK"}} =
             Finch.build(:get, endpoint_url(bypass.port))
             |> Finch.stream_while(finch_name, acc, fun)

    assert_receive {:span,
                    span(
                      name: "GET",
                      kind: :client,
                      attributes: attributes
                    )}

    assert :otel_attributes.map(attributes) == %{
             ServerAttributes.server_address() => "localhost",
             ServerAttributes.server_port() => bypass.port,
             HTTPAttributes.http_request_method() => "GET",
             URLAttributes.url_full() => endpoint_url(bypass.port),
             HTTPAttributes.http_response_status_code() => 200
           }
  end

  test "records the status from a map acc without headers", %{
    bypass: bypass,
    test: finch_name
  } do
    Bypass.expect_once(bypass, "GET", "/", fn conn -> Plug.Conn.send_resp(conn, 503, "") end)

    _conn = start_supervised!({Finch, name: finch_name})

    fun = fn
      {:status, status}, acc -> {:cont, %{acc | status: status}}
      _, acc -> {:cont, acc}
    end

    assert {:ok, %{status: 503}} =
             Finch.build(:get, endpoint_url(bypass.port))
             |> Finch.stream_while(finch_name, %{status: nil}, fun)

    assert_receive {:span, span(name: "GET", attributes: attributes, status: status)}

    attrs = :otel_attributes.map(attributes)
    assert attrs[HTTPAttributes.http_response_status_code()] == 503
    assert attrs[ErrorAttributes.error_type()] == "503"
    assert status == OpenTelemetry.status(:error, "")
  end

  test "records only the status from a caller's own acc shaped like Req's", %{
    bypass: bypass,
    test: finch_name
  } do
    :telemetry.detach({OpentelemetryFinch, :request})
    OpentelemetryFinch.setup(opt_in_attrs: [HTTPAttributes.http_response_body_size()])
    on_exit(fn -> :telemetry.detach({OpentelemetryFinch, :request}) end)

    Bypass.expect_once(bypass, "GET", "/", fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end)

    _conn = start_supervised!({Finch, name: finch_name})

    fun = fn
      {:status, status}, {tag, {_, events, rows, trailers}} ->
        {:cont, {tag, {status, events, rows, trailers}}}

      {:headers, _}, {tag, {status, events, rows, trailers}} ->
        {:cont, {tag, {status, [:headers | events], rows, trailers}}}

      {:data, _}, {tag, {status, events, rows, trailers}} ->
        {:cont, {tag, {status, events, [%{row: 1} | rows], trailers}}}
    end

    assert {:ok, {:mine, {200, [:headers], [%{row: 1}], []}}} =
             Finch.build(:get, endpoint_url(bypass.port))
             |> Finch.stream_while(finch_name, {:mine, {nil, [], [], []}}, fun)

    assert_receive {:span, span(name: "GET", attributes: attributes)}

    attrs = :otel_attributes.map(attributes)
    assert attrs[HTTPAttributes.http_response_status_code()] == 200
    refute Map.has_key?(attrs, HTTPAttributes.http_response_body_size())
  end

  test "records span on streamed requests where the acc is a 2 elements tuple", %{
    bypass: bypass,
    test: finch_name
  } do
    Bypass.expect_once(bypass, "GET", "/", fn conn ->
      Plug.Conn.send_resp(conn, 200, "OK")
    end)

    _conn = start_supervised!({Finch, name: finch_name})

    acc = {nil, %{body: "", headers: %{}, trailers: [], status: 200}}

    fun = fn
      {:status, status}, {req, resp} ->
        {:cont, {req, %{resp | status: status}}}

      {:headers, fields}, {req, resp} ->
        fields = finch_fields_to_map(fields)
        resp = update_in(resp.headers, &Map.merge(&1, fields))
        {:cont, {req, resp}}

      {:data, _data}, acc ->
        {:cont, acc}

      {:trailers, fields}, {req, resp} ->
        fields = finch_fields_to_map(fields)
        resp = update_in(resp.trailers, &Map.merge(&1, fields))
        {:cont, {req, resp}}
    end

    assert {:ok,
            {_request,
             %{
               status: 200,
               body: "",
               headers: %{
                 "cache-control" => _,
                 "content-length" => ["2"],
                 "date" => [_],
                 "server" => _
               },
               trailers: []
             }}} =
             Finch.build(:get, endpoint_url(bypass.port))
             |> Finch.stream_while(finch_name, acc, fun)

    assert_receive {:span,
                    span(
                      name: "GET",
                      kind: :client,
                      attributes: attributes
                    )}

    assert :otel_attributes.map(attributes) == %{
             ServerAttributes.server_address() => "localhost",
             ServerAttributes.server_port() => bypass.port,
             HTTPAttributes.http_request_method() => "GET",
             URLAttributes.url_full() => endpoint_url(bypass.port),
             HTTPAttributes.http_response_status_code() => 200
           }
  end

  test "parents the span on the span that was current when the request started", %{
    bypass: bypass
  } do
    Bypass.expect_once(bypass, "GET", "/", fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end)

    caller_span = set_caller_span()
    span_ctx(span_id: caller_span_id) = caller_span
    later_span = OpenTelemetry.Tracer.start_span("later")

    {:ok, _} =
      Finch.build(:get, endpoint_url(bypass.port))
      |> Finch.stream(HttpFinch, nil, fn
        {:status, _}, acc ->
          OpenTelemetry.Tracer.set_current_span(later_span)
          acc

        _, acc ->
          acc
      end)

    OpenTelemetry.Tracer.set_current_span(caller_span)
    OpenTelemetry.Span.end_span(later_span)

    assert_receive {:span, span(name: "GET", parent_span_id: ^caller_span_id)}
  end

  test "keeps requests that overlap in one process apart", %{bypass: bypass} do
    Bypass.expect_once(bypass, "GET", "/outer", fn conn -> Plug.Conn.send_resp(conn, 200, "") end)
    Bypass.expect_once(bypass, "GET", "/inner", fn conn -> Plug.Conn.send_resp(conn, 201, "") end)

    span_ctx(span_id: caller_span_id) = set_caller_span()

    {:ok, _} =
      Finch.build(:get, "http://localhost:#{bypass.port}/outer")
      |> Finch.stream(HttpFinch, {nil, [], ""}, fn
        {:status, status}, {_, headers, body} ->
          {:ok, %{status: 201}} =
            Finch.build(:get, "http://localhost:#{bypass.port}/inner")
            |> Finch.request(HttpFinch)

          {status, headers, body}

        _, acc ->
          acc
      end)

    assert_receive {:span, span(name: "GET", parent_span_id: ^caller_span_id, attributes: first)}
    assert_receive {:span, span(name: "GET", parent_span_id: ^caller_span_id, attributes: second)}

    assert [
             {"http://localhost:#{bypass.port}/inner", 201},
             {"http://localhost:#{bypass.port}/outer", 200}
           ] ==
             Enum.map([first, second], fn attributes ->
               attrs = :otel_attributes.map(attributes)

               {attrs[URLAttributes.url_full()],
                attrs[HTTPAttributes.http_response_status_code()]}
             end)
  end

  test "ends the span with the exception when the request raises", %{bypass: bypass} do
    Bypass.stub(bypass, "GET", "/", fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end)

    assert_raise RuntimeError, "boom", fn ->
      Finch.build(:get, endpoint_url(bypass.port))
      |> Finch.stream(HttpFinch, nil, fn _, _ -> raise "boom" end)
    end

    assert_receive {:span,
                    span(name: "GET", status: status, attributes: attributes, events: events)}

    assert status == OpenTelemetry.status(:error, "boom")

    attrs = :otel_attributes.map(attributes)
    assert attrs[ErrorAttributes.error_type()] == "boom"
    assert attrs[URLAttributes.url_full()] == endpoint_url(bypass.port)
    assert attrs[HTTPAttributes.http_request_method()] == "GET"

    assert [event(name: :exception, attributes: event_attributes)] = :otel_events.list(events)
    assert :otel_attributes.map(event_attributes)[:"exception.message"] == "boom"
  end

  test "ends the span when the requesting process exits before the request ends", %{
    bypass: bypass
  } do
    Bypass.expect_once(bypass, "GET", "/", fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end)

    test_pid = self()
    span_ctx(span_id: caller_span_id) = set_caller_span()
    caller_ctx = OpenTelemetry.Ctx.get_current()

    {:ok, requester} =
      Task.start(fn ->
        OpenTelemetry.Ctx.attach(caller_ctx)

        Finch.build(:get, endpoint_url(bypass.port))
        |> Finch.stream(HttpFinch, nil, fn _, _ ->
          send(test_pid, :streaming)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :streaming
    refute_received {:span, span(name: "GET")}
    Process.exit(requester, :kill)

    assert_receive {:span,
                    span(
                      name: "GET",
                      parent_span_id: ^caller_span_id,
                      status: status,
                      attributes: attributes
                    )}

    assert status == OpenTelemetry.status(:error, "_OTHER")

    attrs = :otel_attributes.map(attributes)
    assert attrs[ErrorAttributes.error_type()] == "_OTHER"
    assert attrs[URLAttributes.url_full()] == endpoint_url(bypass.port)
  end

  test "records span on requests failed", %{bypass: _} do
    {:error, _} = Finch.build(:get, endpoint_url(3333)) |> Finch.request(HttpFinch)

    assert_receive {:span,
                    span(
                      name: "GET",
                      kind: :client,
                      status: {:status, :error, "connection refused"},
                      attributes: attributes
                    )}

    attrs = :otel_attributes.map(attributes)

    expected_attrs = [
      {ServerAttributes.server_address(), "localhost"},
      {ServerAttributes.server_port(), 3333},
      {HTTPAttributes.http_request_method(), "GET"},
      {URLAttributes.url_full(), "http://localhost:3333/"},
      {ErrorAttributes.error_type(), "connection refused"}
    ]

    for {attr, val} <- expected_attrs do
      assert Map.get(attrs, attr) == val, " expected #{attr} to equal #{val}"
    end
  end

  test "records span on request response with 4xx status code", %{bypass: bypass} do
    Bypass.expect(bypass, fn conn -> Plug.Conn.resp(conn, 404, "") end)

    {:ok, _} = Finch.build(:get, endpoint_url(bypass.port)) |> Finch.request(HttpFinch)

    assert_receive {:span,
                    span(
                      name: "GET",
                      kind: :client,
                      status: {:status, :error, ""},
                      attributes: attributes
                    )}

    attrs = :otel_attributes.map(attributes)

    expected_attrs = [
      {ServerAttributes.server_address(), "localhost"},
      {ServerAttributes.server_port(), bypass.port},
      {HTTPAttributes.http_request_method(), "GET"},
      {URLAttributes.url_full(), endpoint_url(bypass.port)},
      {HTTPAttributes.http_response_status_code(), 404},
      {ErrorAttributes.error_type(), "404"}
    ]

    for {attr, val} <- expected_attrs do
      assert Map.get(attrs, attr) == val, " expected #{attr} to equal #{val}"
    end
  end

  test "logs warning and records span with defaults when invalid otel option is passed",
       %{bypass: bypass} do
    Bypass.expect(bypass, fn conn -> Plug.Conn.resp(conn, 200, "") end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        Finch.build(:get, endpoint_url(bypass.port))
        |> Finch.Request.put_private(:otel, %{invalid_option: "invalid_value"})
        |> Finch.request(HttpFinch)
      end)

    assert log =~ "OpentelemetryFinch: invalid :otel config ignored, using defaults."
    assert log =~ "unknown options [:invalid_option]"

    assert_receive {:span,
                    span(
                      name: "GET",
                      kind: :client,
                      attributes: attributes
                    )}

    attrs = :otel_attributes.map(attributes)

    expected_attrs = [
      {ServerAttributes.server_address(), "localhost"},
      {ServerAttributes.server_port(), bypass.port},
      {HTTPAttributes.http_request_method(), "GET"},
      {URLAttributes.url_full(), endpoint_url(bypass.port)},
      {HTTPAttributes.http_response_status_code(), 200}
    ]

    for {attr, val} <- expected_attrs do
      assert Map.get(attrs, attr) == val, " expected #{attr} to equal #{val}"
    end
  end

  test "records span on request response with 5xx status code", %{bypass: bypass} do
    Bypass.expect(bypass, fn conn -> Plug.Conn.resp(conn, 503, "") end)

    {:ok, _} = Finch.build(:get, endpoint_url(bypass.port)) |> Finch.request(HttpFinch)

    assert_receive {:span,
                    span(
                      name: "GET",
                      kind: :client,
                      status: {:status, :error, ""},
                      attributes: attributes
                    )}

    attrs = :otel_attributes.map(attributes)

    expected_attrs = [
      {ServerAttributes.server_address(), "localhost"},
      {ServerAttributes.server_port(), bypass.port},
      {HTTPAttributes.http_request_method(), "GET"},
      {URLAttributes.url_full(), endpoint_url(bypass.port)},
      {HTTPAttributes.http_response_status_code(), 503},
      {ErrorAttributes.error_type(), "503"}
    ]

    for {attr, val} <- expected_attrs do
      assert Map.get(attrs, attr) == val, " expected #{attr} to equal #{val}"
    end
  end

  test "omits body size attribute when content-length header is absent", %{bypass: bypass} do
    Bypass.expect(bypass, fn conn -> Plug.Conn.resp(conn, 200, "") end)

    otel_config = %{
      opt_in_attrs: [
        HTTPAttributes.http_request_body_size()
      ]
    }

    {:ok, _} =
      Finch.build(:get, endpoint_url(bypass.port))
      |> Finch.Request.put_private(:otel, otel_config)
      |> Finch.request(HttpFinch)

    assert_receive {:span,
                    span(
                      name: "GET",
                      kind: :client,
                      attributes: attributes
                    )}

    attrs = :otel_attributes.map(attributes)

    refute Map.has_key?(attrs, HTTPAttributes.http_request_body_size())
  end

  test "records body size when content-length header is present", %{bypass: bypass} do
    body = "Hello, World!"

    Bypass.expect(bypass, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("content-length", "#{byte_size(body)}")
      |> Plug.Conn.resp(200, body)
    end)

    otel_config = %{
      opt_in_attrs: [
        HTTPAttributes.http_request_body_size(),
        HTTPAttributes.http_response_body_size()
      ]
    }

    request_body = "request body"

    {:ok, _} =
      Finch.build(
        :post,
        endpoint_url(bypass.port),
        [{"content-length", "#{byte_size(request_body)}"}],
        request_body
      )
      |> Finch.Request.put_private(:otel, otel_config)
      |> Finch.request(HttpFinch)

    assert_receive {:span,
                    span(
                      name: "POST",
                      kind: :client,
                      attributes: attributes
                    )}

    attrs = :otel_attributes.map(attributes)

    assert Map.get(attrs, HTTPAttributes.http_request_body_size()) == byte_size(request_body)
    assert Map.get(attrs, HTTPAttributes.http_response_body_size()) == byte_size(body)
  end

  defp endpoint_url(port), do: "http://localhost:#{port}/"

  defp set_caller_span do
    span = OpenTelemetry.Tracer.start_span("caller")
    OpenTelemetry.Tracer.set_current_span(span)
    on_exit(fn -> OpenTelemetry.Span.end_span(span) end)
    span
  end

  defp finch_fields_to_map(fields) do
    Enum.reduce(fields, %{}, fn {name, value}, acc ->
      Map.update(acc, name, [value], &(&1 ++ [value]))
    end)
  end
end
