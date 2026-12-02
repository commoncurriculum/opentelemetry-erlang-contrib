defmodule OpentelemetryOban.Attributes do
  @moduledoc false

  alias OpenTelemetry.SemConv.Incubating.MessagingAttributes

  def put_message_id(attributes, nil), do: attributes

  def put_message_id(attributes, id),
    do: Map.put(attributes, MessagingAttributes.messaging_message_id(), Integer.to_string(id))
end
