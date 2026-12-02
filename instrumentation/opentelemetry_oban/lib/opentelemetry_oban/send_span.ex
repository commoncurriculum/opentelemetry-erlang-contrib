defmodule OpentelemetryOban.SendSpan do
  @moduledoc false

  alias Ecto.Changeset
  alias OpenTelemetry.SemConv.ErrorAttributes
  alias OpenTelemetry.SemConv.Incubating.MessagingAttributes
  alias OpenTelemetry.Span
  alias OpentelemetryOban.Attributes

  require Logger

  defguardp is_stream(value) when is_struct(value, Stream) or is_function(value, 2)

  def start(%Changeset{} = changeset) do
    queue = Changeset.get_field(changeset, :queue)
    worker = Changeset.get_field(changeset, :worker)

    {"send #{worker}",
     Map.merge(common_attributes(), %{
       MessagingAttributes.messaging_client_id() => worker,
       MessagingAttributes.messaging_destination_name() => queue,
       :"oban.job.worker" => worker
     })}
  end

  # Returns how to name the span of anything `Oban.insert_all` takes, and how to map each of its
  # changesets without changing its shape, or `:error` for anything else. A stream or function
  # is named `send` until `record_insert_all/2`, so it is only evaluated once, by Oban.
  def batch(%{changesets: changesets} = wrapper)
      when is_list(changesets) or is_stream(changesets) or is_function(changesets, 1) do
    {:ok, describe, map} = batch(changesets)
    {:ok, describe, &%{wrapper | changesets: map.(&1)}}
  end

  def batch(changesets) when is_list(changesets) do
    if changesets?(changesets) do
      {:ok, fn -> describe_list(changesets) end, &Enum.map(changesets, &1)}
    else
      {:ok, &unnamed/0, fn _fun -> changesets end}
    end
  end

  def batch(fun) when is_function(fun, 1),
    do: {:ok, &unnamed/0, fn map -> fn changes -> map_batch(fun.(changes), map) end end}

  def batch(stream) when is_stream(stream), do: {:ok, &unnamed/0, &Stream.map(stream, &1)}

  def batch(_not_insertable), do: :error

  defp map_batch(changesets, fun) do
    case batch(changesets) do
      {:ok, _describe, map} -> map.(fun)
      :error -> changesets
    end
  end

  defp changesets?([]), do: true
  defp changesets?([%Changeset{} | rest]), do: changesets?(rest)
  defp changesets?(_not_a_changeset_or_improper_tail), do: false

  defp describe_list(changesets) do
    {batch_name(Enum.map(changesets, &Changeset.get_field(&1, :worker))),
     Map.put(
       common_attributes(),
       MessagingAttributes.messaging_batch_message_count(),
       length(changesets)
     )}
  end

  defp unnamed, do: {"send", common_attributes()}

  def record_insert(ctx, %Changeset{} = changeset, job) do
    case job do
      %Oban.Job{} -> record_inserted(ctx, job)
      nil -> record_rejected(ctx, changeset)
    end
  end

  def record_insert_all(ctx, jobs) when is_list(jobs) do
    Span.update_name(ctx, batch_name(Enum.map(jobs, & &1.worker)))
    Span.set_attribute(ctx, MessagingAttributes.messaging_batch_message_count(), length(jobs))
  end

  def record_insert_all(ctx, _not_jobs),
    do: record_error(ctx, ErrorAttributes.error_type_values().other)

  def record_exception(ctx, kind, reason, stacktrace) do
    case OpentelemetryOban.Errors.record_exception(ctx, kind, reason, stacktrace) do
      %struct{} = exception when is_exception(exception) -> record_error(ctx, inspect(struct))
      _not_an_exception -> record_error(ctx, ErrorAttributes.error_type_values().other)
    end
  end

  def guard(fun) do
    {:ok, fun.()}
  catch
    kind, reason ->
      Logger.warning(
        "OpentelemetryOban insert span failed: #{Exception.format_banner(kind, reason, __STACKTRACE__)}"
      )

      :error
  end

  defp record_inserted(ctx, job) do
    attributes =
      Attributes.put_message_id(
        %{
          "oban.job.job_id": job.id,
          "oban.job.priority": job.priority || 0,
          "oban.job.max_attempts": job.max_attempts
        },
        job.id
      )

    Span.set_attributes(ctx, attributes)
  end

  defp record_rejected(ctx, %Changeset{valid?: false}),
    do: record_error(ctx, inspect(Ecto.InvalidChangesetError))

  defp record_rejected(ctx, %Changeset{}),
    do: record_error(ctx, ErrorAttributes.error_type_values().other)

  defp batch_name(workers) do
    case Enum.uniq(workers) do
      [worker] -> "send #{worker}"
      _workers -> "send"
    end
  end

  defp common_attributes do
    %{
      :"messaging.system.name" => :oban,
      MessagingAttributes.messaging_operation_name() => "send",
      MessagingAttributes.messaging_operation_type() =>
        MessagingAttributes.messaging_operation_type_values().create
    }
  end

  defp record_error(ctx, error_type) do
    Span.set_attribute(ctx, ErrorAttributes.error_type(), error_type)
    Span.set_status(ctx, OpenTelemetry.status(:error, ""))
  end
end
