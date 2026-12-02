defmodule OpentelemetryOban.SendSpan do
  @moduledoc false

  alias Ecto.Changeset
  alias OpenTelemetry.SemConv.ErrorAttributes
  alias OpenTelemetry.SemConv.Incubating.MessagingAttributes
  alias OpenTelemetry.Span
  alias OpentelemetryOban.Attributes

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

  def start_batch(%{changesets: changesets}), do: start_batch(changesets)

  def start_batch(changesets) when is_list(changesets) do
    {batch_name(Enum.map(changesets, &Changeset.get_field(&1, :worker))),
     Map.put(
       common_attributes(),
       MessagingAttributes.messaging_batch_message_count(),
       length(changesets)
     )}
  end

  # Naming a stream's batch here would evaluate the stream twice; record_insert_all/2 names it.
  def start_batch(_stream_or_fun), do: {"send", common_attributes()}

  def record_insert(ctx, _changeset, %Oban.Job{} = job) do
    attributes = %{
      "oban.job.job_id": job.id,
      "oban.job.priority": job.priority || 0,
      "oban.job.max_attempts": job.max_attempts
    }

    Span.set_attributes(ctx, Attributes.put_message_id(attributes, job.id))
  end

  def record_insert(ctx, %Changeset{valid?: false}, nil),
    do: record_error(ctx, inspect(Ecto.InvalidChangesetError))

  def record_insert(ctx, %Changeset{}, nil),
    do: record_error(ctx, ErrorAttributes.error_type_values().other)

  def record_insert(_ctx, _changeset, _inserted_without_a_job), do: :ok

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
