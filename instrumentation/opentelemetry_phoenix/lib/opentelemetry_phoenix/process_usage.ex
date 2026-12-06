defmodule OpentelemetryPhoenix.ProcessUsage do
  @moduledoc false

  # What the calling process used for one piece of work: `start/0` when it begins, `stop/0` for the
  # span's attributes when it ends, both in the process doing it. Starts are a stack, so work nested
  # in the same process, such as a request forwarded to a second endpoint, pairs with its own start.
  # A stop with no start leaves the reductions out rather than raise, since telemetry detaches a
  # handler that raises. The heap and binary sizes are the process's at the end: BEAM keeps no
  # peak, and a long-lived process such as a channel also holds what earlier work left behind.

  @starts_key {__MODULE__, :reductions}

  def start do
    {:reductions, reductions} = Process.info(self(), :reductions)
    Process.put(@starts_key, [reductions | Process.get(@starts_key, [])])
  end

  def stop do
    [reductions: reductions, garbage_collection_info: gc] =
      Process.info(self(), [:reductions, :garbage_collection_info])

    word_size = :erlang.system_info(:wordsize)

    attributes = %{
      "beam.process.heap.memory": (gc[:heap_block_size] + gc[:old_heap_block_size] + gc[:mbuf_size]) * word_size,
      "beam.process.heap.binary.memory": (gc[:bin_vheap_size] + gc[:bin_old_vheap_size]) * word_size
    }

    case Process.get(@starts_key, []) do
      [start | starts] ->
        Process.put(@starts_key, starts)
        Map.put(attributes, :"beam.process.reductions", reductions - start)

      [] ->
        attributes
    end
  end
end
