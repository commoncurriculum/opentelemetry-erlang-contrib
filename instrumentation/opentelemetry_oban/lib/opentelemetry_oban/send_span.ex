defmodule OpentelemetryOban.SendSpan do
  @moduledoc false

  alias Ecto.Changeset
  alias OpenTelemetry.SemConv.ErrorAttributes
  alias OpenTelemetry.SemConv.Incubating.MessagingAttributes
  alias OpenTelemetry.Span

  def name(%Changeset{} = changeset), do: "send #{Changeset.get_field(changeset, :worker)}"

  def name(workers) when is_list(workers) do
    case Enum.uniq(workers) do
      [worker] -> "send #{worker}"
      _workers -> "send"
    end
  end

  def attributes(%Changeset{} = changeset) do
    queue = Changeset.get_field(changeset, :queue)
    worker = Changeset.get_field(changeset, :worker)

    Map.merge(batch_attributes(), %{
      MessagingAttributes.messaging_client_id() => worker,
      MessagingAttributes.messaging_destination_name() => queue,
      :"oban.job.worker" => worker
    })
  end

  # A stream of changesets would be evaluated twice, so only a list names the batch before insert.
  def batch(changesets) when is_list(changesets) do
    if Enum.all?(changesets, &match?(%Changeset{}, &1)) do
      {name(Enum.map(changesets, &Changeset.get_field(&1, :worker))),
       Map.put(
         batch_attributes(),
         MessagingAttributes.messaging_batch_message_count(),
         length(changesets)
       )}
    else
      {"send", batch_attributes()}
    end
  end

  def batch(_changesets), do: {"send", batch_attributes()}

  defp batch_attributes do
    %{
      :"messaging.system.name" => :oban,
      MessagingAttributes.messaging_operation_name() => "send",
      MessagingAttributes.messaging_operation_type() =>
        MessagingAttributes.messaging_operation_type_values().create
    }
  end

  def put_message_id(attributes, nil), do: attributes

  def put_message_id(attributes, id),
    do: Map.put(attributes, MessagingAttributes.messaging_message_id(), Integer.to_string(id))

  def record_result(ctx, {:ok, %Oban.Job{} = job}) do
    attributes =
      put_message_id(
        %{
          "oban.job.job_id": job.id,
          "oban.job.priority": job.priority || 0,
          "oban.job.max_attempts": job.max_attempts
        },
        job.id
      )

    Span.set_attributes(ctx, attributes)
  end

  def record_result(ctx, jobs) when is_list(jobs) do
    Span.update_name(ctx, name(Enum.map(jobs, & &1.worker)))
    Span.set_attribute(ctx, MessagingAttributes.messaging_batch_message_count(), length(jobs))
  end

  def record_result(ctx, {:error, %Changeset{}}),
    do: record_error(ctx, inspect(Ecto.InvalidChangesetError))

  def record_result(ctx, {:error, _reason}),
    do: record_error(ctx, ErrorAttributes.error_type_values().other)

  # The exception's message carries the job's args, so an invalid changeset records no event, the
  # same as an Oban.insert/3 that returns it.
  def record_exception(
        ctx,
        :error,
        %Ecto.InvalidChangesetError{changeset: changeset},
        _stacktrace
      ),
      do: record_result(ctx, {:error, changeset})

  def record_exception(ctx, kind, reason, stacktrace) do
    case OpentelemetryOban.Errors.record_exception(ctx, kind, reason, stacktrace) do
      %struct{} = exception when is_exception(exception) -> record_error(ctx, inspect(struct))
      _not_an_exception -> record_error(ctx, ErrorAttributes.error_type_values().other)
    end
  end

  # No description: an exception banner can carry the job's args or the SQL.
  defp record_error(ctx, error_type) do
    Span.set_attribute(ctx, ErrorAttributes.error_type(), error_type)
    Span.set_status(ctx, OpenTelemetry.status(:error, ""))
  end
end
