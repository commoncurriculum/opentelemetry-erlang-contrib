defmodule OpentelemetryOban.Attributes do
  @moduledoc false

  alias OpenTelemetry.SemConv.Incubating.MessagingAttributes

  def put_message_id(attributes, id) when is_integer(id),
    do: put_message_id(attributes, Integer.to_string(id))

  def put_message_id(attributes, id) when is_binary(id),
    do: Map.put(attributes, MessagingAttributes.messaging_message_id(), id)

  def put_message_id(attributes, _no_id), do: attributes
end
