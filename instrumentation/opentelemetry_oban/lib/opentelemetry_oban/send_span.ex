defmodule OpentelemetryOban.SendSpan do
  @moduledoc false

  alias Ecto.Changeset
  alias OpenTelemetry.SemConv.ErrorAttributes
  alias OpenTelemetry.SemConv.Incubating.MessagingAttributes
  alias OpenTelemetry.Span
  alias OpentelemetryOban.Attributes

  require Logger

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

  # A stream of changesets would be evaluated twice, so only a list names the batch before insert.
  def start_batch(changesets) when is_list(changesets) do
    if Enum.all?(changesets, &match?(%Changeset{}, &1)) do
      {batch_name(Enum.map(changesets, &Changeset.get_field(&1, :worker))),
       Map.put(
         common_attributes(),
         MessagingAttributes.messaging_batch_message_count(),
         length(changesets)
       )}
    else
      {"send", common_attributes()}
    end
  end

  def start_batch(_changesets), do: {"send", common_attributes()}

  def record_inserted(ctx, %Oban.Job{} = job) do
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

  def record_rejected(ctx, %Changeset{valid?: false}),
    do: record_error(ctx, inspect(Ecto.InvalidChangesetError))

  def record_rejected(ctx, %Changeset{}),
    do: record_error(ctx, ErrorAttributes.error_type_values().other)

  def record_batch_inserted(ctx, jobs) when is_list(jobs) do
    Span.update_name(ctx, batch_name(Enum.map(jobs, & &1.worker)))
    Span.set_attribute(ctx, MessagingAttributes.messaging_batch_message_count(), length(jobs))
  end

  def record_batch_inserted(ctx, _not_jobs),
    do: record_error(ctx, ErrorAttributes.error_type_values().other)

  def record_exception(ctx, kind, reason, stacktrace) do
    case OpentelemetryOban.Errors.record_exception(ctx, kind, reason, stacktrace) do
      %struct{} = exception when is_exception(exception) -> record_error(ctx, inspect(struct))
      _not_an_exception -> record_error(ctx, ErrorAttributes.error_type_values().other)
    end
  end

  def safely(fun) do
    fun.()
  rescue
    exception ->
      Logger.warning("OpentelemetryOban insert span failed: #{Exception.message(exception)}")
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
